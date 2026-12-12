#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

constexpr UINT kTrayCallbackMsg = WM_APP + 101;
constexpr UINT kTrayIconId = 1;
constexpr UINT_PTR kCmdTrayOpen = 1001;
constexpr UINT_PTR kCmdTrayExit = 1002;

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  int size_needed = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (size_needed <= 0) return {};
  std::wstring wide(size_needed, 0);
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      &wide[0], size_needed);
  return wide;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  taskbar_created_msg_ = RegisterWindowMessageW(L"TaskbarCreated");
  SetupBackgroundChannel();
  if (background_mode_enabled_) {
    EnsureTrayIcon();
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::SetupBackgroundChannel() {
  bg_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.example.swarmdrop/background",
          &flutter::StandardMethodCodec::GetInstance());

  bg_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "syncBackgroundState") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto bg_it =
                args->find(flutter::EncodableValue("backgroundEnabled"));
            if (bg_it != args->end() &&
                std::holds_alternative<bool>(bg_it->second)) {
              background_mode_enabled_ = std::get<bool>(bg_it->second);
            }
            auto active_it =
                args->find(flutter::EncodableValue("hasActiveTransfers"));
            if (active_it != args->end() &&
                std::holds_alternative<bool>(active_it->second)) {
              has_active_transfers_ = std::get<bool>(active_it->second);
            }
            std::string summary;
            auto sum_it = args->find(flutter::EncodableValue("summary"));
            if (sum_it != args->end() &&
                std::holds_alternative<std::string>(sum_it->second)) {
              summary = std::get<std::string>(sum_it->second);
            }

            if (background_mode_enabled_ || has_active_transfers_) {
              EnsureTrayIcon();
              if (!summary.empty()) {
                UpdateTrayTooltip(L"SwarmDrop \u2014 " + Utf8ToWide(summary));
              } else {
                UpdateTrayTooltip(L"SwarmDrop");
              }
            } else {
              RemoveTrayIcon();
            }
          }
          result->Success();
        } else if (call.method_name() == "requestNotificationPermission") {
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::EnsureTrayIcon() {
  HWND hwnd = GetHandle();
  if (tray_added_ || hwnd == nullptr) return;

  ZeroMemory(&tray_icon_data_, sizeof(tray_icon_data_));
  tray_icon_data_.cbSize = sizeof(NOTIFYICONDATAW);
  tray_icon_data_.hWnd = hwnd;
  tray_icon_data_.uID = kTrayIconId;
  tray_icon_data_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  tray_icon_data_.uCallbackMessage = kTrayCallbackMsg;
  tray_icon_data_.hIcon =
      LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  wcscpy_s(tray_icon_data_.szTip, L"SwarmDrop \u2014 Background active");

  tray_added_ = Shell_NotifyIconW(NIM_ADD, &tray_icon_data_) == TRUE;
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_added_) return;
  Shell_NotifyIconW(NIM_DELETE, &tray_icon_data_);
  tray_added_ = false;
}

void FlutterWindow::UpdateTrayTooltip(const std::wstring& tooltip) {
  if (!tray_added_) return;
  NOTIFYICONDATAW update{};
  update.cbSize = sizeof(NOTIFYICONDATAW);
  update.hWnd = tray_icon_data_.hWnd;
  update.uID = kTrayIconId;
  update.uFlags = NIF_TIP;
  wcsncpy_s(update.szTip, tooltip.c_str(), _TRUNCATE);
  Shell_NotifyIconW(NIM_MODIFY, &update);
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  ShowWindow(hwnd, SW_SHOW);
  ShowWindow(hwnd, SW_RESTORE);
  SetForegroundWindow(hwnd);
}

void FlutterWindow::ShowTrayMenu() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  POINT pt{};
  GetCursorPos(&pt);

  HMENU menu = CreatePopupMenu();
  if (menu == nullptr) return;
  AppendMenuW(menu, MF_STRING, kCmdTrayOpen, L"Open SwarmDrop");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kCmdTrayExit, L"Exit SwarmDrop");
  SetMenuDefaultItem(menu, kCmdTrayOpen, FALSE);

  SetForegroundWindow(hwnd);
  TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_LEFTALIGN, pt.x,
                 pt.y, 0, hwnd, nullptr);
  PostMessage(hwnd, WM_NULL, 0, 0);
  DestroyMenu(menu);
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  bg_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    if (background_mode_enabled_ || has_active_transfers_) {
      tray_added_ = false;
      EnsureTrayIcon();
    }
    return 0;
  }

  switch (message) {
    case kTrayCallbackMsg: {
      UINT event_msg = LOWORD(lparam);
      if (event_msg == WM_LBUTTONUP || event_msg == WM_LBUTTONDBLCLK) {
        RestoreFromTray();
        return 0;
      }
      if (event_msg == WM_RBUTTONUP || event_msg == WM_CONTEXTMENU) {
        ShowTrayMenu();
        return 0;
      }
      break;
    }

    case WM_COMMAND: {
      UINT_PTR cmd = LOWORD(wparam);
      if (cmd == kCmdTrayOpen) {
        RestoreFromTray();
        return 0;
      }
      if (cmd == kCmdTrayExit) {
        RemoveTrayIcon();
        DestroyWindow(hwnd);
        return 0;
      }
      break;
    }

    case WM_CLOSE:
      RemoveTrayIcon();
      break;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

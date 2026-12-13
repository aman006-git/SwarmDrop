enum DevicePlatform { windows, android, unknown }

/// A discovered device on the LAN, or a swarm member relayed to us via
/// peer-exchange during an active transfer.
class PeerInfo {
  final String deviceId;
  final String deviceName;
  final DevicePlatform platform;
  final String ip;
  final int tcpPort;
  final int fastPort;
  final String certFingerprint;
  DateTime lastSeen;

  PeerInfo({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.ip,
    required this.tcpPort,
    this.fastPort = 0,
    this.certFingerprint = '',
    DateTime? lastSeen,
  }) : lastSeen = lastSeen ?? DateTime.now();

  bool get isStale =>
      DateTime.now().difference(lastSeen) > const Duration(seconds: 8);

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'ip': ip,
        'tcpPort': tcpPort,
        if (fastPort > 0) 'fastPort': fastPort,
        if (certFingerprint.isNotEmpty) 'certFp': certFingerprint,
      };

  factory PeerInfo.fromJson(Map<String, dynamic> json, {String? ipOverride}) {
    return PeerInfo(
      deviceId: json['deviceId'] as String,
      deviceName: json['deviceName'] as String,
      platform: DevicePlatform.values.firstWhere(
        (p) => p.name == json['platform'],
        orElse: () => DevicePlatform.unknown,
      ),
      ip: ipOverride ?? (json['ip'] as String? ?? ''),
      tcpPort: (json['tcpPort'] as num?)?.toInt() ?? 51821,
      fastPort: (json['fastPort'] as num?)?.toInt() ?? 0,
      certFingerprint: json['certFp'] as String? ?? '',
    );
  }
}

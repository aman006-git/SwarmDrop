import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'services/transfer_service.dart';
import 'ui/screens/home_screen.dart';
import 'ui/theme/app_theme.dart';

void main() {
  runApp(const SwarmDropApp());
}

class SwarmDropApp extends StatefulWidget {
  const SwarmDropApp({super.key});

  @override
  State<SwarmDropApp> createState() => _SwarmDropAppState();
}

class _SwarmDropAppState extends State<SwarmDropApp> {
  final TransferService _service = TransferService();

  @override
  void initState() {
    super.initState();
    _service.initialize();
    // Large transfers can take a while — don't let the screen sleep
    // mid-swarm on the sending device.
    WakelockPlus.enable();
  }

  @override
  void dispose() {
    WakelockPlus.disable();
    _service.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: _service,
      child: MaterialApp(
        title: 'SwarmDrop',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.dark,
        home: const HomeScreen(),
      ),
    );
  }
}

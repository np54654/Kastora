import 'package:flutter/material.dart';
import 'package:kastora_engine/kastora_engine.dart';

import 'app/theme.dart';
import 'features/home/home_screen.dart';
import 'state/cast_controller.dart';
import 'widgets/status_banner.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(KastoraApp(controller: CastController(const KastoraEngine())..listen()));
}

class KastoraApp extends StatelessWidget {
  const KastoraApp({super.key, required this.controller});

  final CastController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Kastora',
      theme: buildTheme(),
      debugShowCheckedModeBanner: false,
      // The banner sits above the navigator, so Stop is one tap away on every screen.
      builder: (context, child) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final showBanner = controller.status.state != 'idle';
          return Column(
            children: [
              if (showBanner) StatusBanner(controller: controller),
              Expanded(
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: showBanner,
                  child: child!,
                ),
              ),
            ],
          );
        },
      ),
      home: HomeScreen(controller: controller),
    );
  }
}

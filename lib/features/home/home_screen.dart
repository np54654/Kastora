import 'package:flutter/material.dart';
import 'package:kastora_engine/kastora_engine.dart';

import '../../state/cast_controller.dart';
import '../cast/hdmi_screen.dart';
import '../cast/wireless_screen.dart';
import '../settings/settings_sheet.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key, required this.controller});

  final CastController controller;

  @override
  Widget build(BuildContext context) {
    void open(Widget screen) =>
        Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));

    return Scaffold(
      appBar: AppBar(
        title: const Text('Kastora'),
        actions: [
          IconButton(
            tooltip: 'Picture and sound',
            icon: const Icon(Icons.tune),
            onPressed: () => showSettingsSheet(context, controller),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _ModeCard(
            icon: Icons.settings_input_hdmi,
            title: 'HDMI Cable',
            subtitle: 'Wired, no delay. Needs an adapter.',
            onTap: () => open(HdmiScreen(controller: controller)),
          ),
          _ModeCard(
            icon: Icons.wifi,
            title: 'Wi-Fi Cast',
            subtitle: 'TV and phone on the same network.',
            onTap: () => open(WirelessScreen(controller: controller, mode: CastMode.wifi)),
          ),
          _ModeCard(
            icon: Icons.wifi_tethering,
            title: 'Hotspot Cast',
            subtitle: 'TV joins your phone. No router or internet.',
            onTap: () => open(WirelessScreen(controller: controller, mode: CastMode.hotspot)),
          ),
        ],
      ),
    );
  }
}

class _ModeCard extends StatelessWidget {
  const _ModeCard({required this.icon, required this.title, required this.subtitle, required this.onTap});

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Row(
            children: [
              Icon(icon, size: 40, color: theme.colorScheme.primary),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: theme.textTheme.titleLarge),
                    const SizedBox(height: 4),
                    Text(subtitle, style: theme.textTheme.bodyMedium),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right),
            ],
          ),
        ),
      ),
    );
  }
}

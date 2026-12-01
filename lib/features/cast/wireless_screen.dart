import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:kastora_engine/kastora_engine.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../state/cast_controller.dart';
import '../settings/settings_sheet.dart';

/// Wi-Fi Cast and Hotspot Cast share one flow; only the network differs.
class WirelessScreen extends StatefulWidget {
  const WirelessScreen({super.key, required this.controller, required this.mode});

  final CastController controller;
  final CastMode mode;

  @override
  State<WirelessScreen> createState() => _WirelessScreenState();
}

class _WirelessScreenState extends State<WirelessScreen> {
  LocalNetwork? _network;
  Timer? _timer;
  bool _checking = false;

  bool get _hotspot => widget.mode == CastMode.hotspot;

  @override
  void initState() {
    super.initState();
    _refresh();
    // The user may switch the hotspot on while this screen is open.
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
    // Also raises the iOS local network prompt before the broadcast starts.
    widget.controller.engine.startDiscovery(widget.mode);
  }

  @override
  void dispose() {
    _timer?.cancel();
    widget.controller.engine.stopDiscovery();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_checking) return;
    _checking = true;
    try {
      final network = await widget.controller.engine.getNetwork(widget.mode);
      if (!mounted) return;
      final changed = network?.ip != _network?.ip;
      setState(() => _network = network);
      // Discovery is tied to an interface, so restart it when the address changes.
      if (changed && network != null) await widget.controller.engine.startDiscovery(widget.mode);
    } finally {
      _checking = false;
    }
  }

  Future<void> _report(Future<String?> action) async {
    final error = await action;
    if (error != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_hotspot ? 'Hotspot Cast' : 'Wi-Fi Cast'),
        actions: [
          IconButton(
            tooltip: 'Picture and sound',
            icon: const Icon(Icons.tune),
            onPressed: () => showSettingsSheet(context, widget.controller),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final status = widget.controller.status;
          final casting = status.isActive && status.mode == widget.mode.name;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (casting && status.url != null)
                _ConnectCard(url: status.url!, pin: status.pin ?? '')
              else ...[
                _networkCard(context),
                const SizedBox(height: 8),
                FilledButton.icon(
                  // iOS may only create the hotspot interface after the TV joins.
                  onPressed: status.isActive || _network == null
                      ? null
                      : () => _report(widget.controller.start(widget.mode)),
                  icon: const Icon(Icons.cast),
                  label: const Text('Start casting'),
                ),
              ],
              const SizedBox(height: 24),
              _devices(context),
            ],
          );
        },
      ),
    );
  }

  Widget _networkCard(BuildContext context) {
    final network = _network;
    final isIOS = defaultTargetPlatform == TargetPlatform.iOS;
    final help = _hotspot
        ? (isIOS
            ? 'Turn on Settings › Personal Hotspot and "Maximize Compatibility", connect the TV to it, '
                'then return here.'
            : 'Turn on the mobile hotspot, then connect the TV to it. Mobile data can stay off.')
        : 'Connect the phone and the TV to the same Wi-Fi network.';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              network == null
                  ? (_hotspot ? 'Hotspot not detected' : 'Wi-Fi not detected')
                  : 'Ready on ${network.ip} (${network.interfaceName})',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(help),
            if (_hotspot && !isIOS) ...[
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: () => _report(widget.controller.openHotspotSettings()),
                child: const Text('Open hotspot settings'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _devices(BuildContext context) {
    final devices = widget.controller.devices;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Screens seen on this network', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        if (devices.isEmpty)
          const Text('None yet. Any TV with a web browser can still connect using the address.')
        else
          for (final device in devices)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.tv),
              title: Text(device.name),
              subtitle: Text([device.kind, if (device.address != null) device.address!].join(' · ')),
            ),
      ],
    );
  }
}

class _ConnectCard extends StatelessWidget {
  const _ConnectCard({required this.url, required this.pin});

  final String url;
  final String pin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            const Text('On the TV, open the web browser and type'),
            const SizedBox(height: 8),
            FittedBox(
              child: SelectableText(
                url,
                style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: 16),
            const Text('then enter this PIN'),
            Text(
              pin,
              style: theme.textTheme.displayMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: 8),
            ),
            const SizedBox(height: 16),
            QrImageView(data: '$url/#pin=$pin', size: 180),
            const Text('Or scan with a tablet or laptop'),
          ],
        ),
      ),
    );
  }
}

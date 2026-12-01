import 'package:flutter/material.dart';

import '../../state/cast_controller.dart';

class HdmiScreen extends StatefulWidget {
  const HdmiScreen({super.key, required this.controller});

  final CastController controller;

  @override
  State<HdmiScreen> createState() => _HdmiScreenState();
}

class _HdmiScreenState extends State<HdmiScreen> {
  bool _testCard = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_forgetCardOnUnplug);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_forgetCardOnUnplug);
    if (_testCard) widget.controller.engine.showTestCard(false);
    super.dispose();
  }

  /// The system removes the test card along with its display.
  void _forgetCardOnUnplug() {
    if (_testCard && !widget.controller.display.connected) {
      setState(() => _testCard = false);
    }
  }

  Future<void> _toggleTestCard() async {
    final shown = await widget.controller.engine.showTestCard(!_testCard);
    if (!mounted) return;
    if (!_testCard && !shown) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('This display does not allow a test card.')),
      );
    }
    setState(() => _testCard = shown);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('HDMI Cable')),
      body: ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final report = widget.controller.display;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                child: ListTile(
                  contentPadding: const EdgeInsets.all(20),
                  leading: Icon(report.connected ? Icons.check_circle : Icons.cable, size: 36),
                  title: Text(report.connected ? 'Display connected' : 'Waiting for a display'),
                  subtitle: Text(report.advice),
                ),
              ),
              for (final display in report.displays)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.tv),
                    title: Text(display.name),
                    subtitle: Text(
                      '${display.width}×${display.height} at ${display.refreshHz.round()} Hz',
                    ),
                  ),
                ),
              if (report.connected)
                FilledButton(
                  onPressed: _toggleTestCard,
                  child: Text(_testCard ? 'Hide test card' : 'Show test card on TV'),
                ),
            ],
          );
        },
      ),
    );
  }
}

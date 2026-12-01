import 'package:flutter/material.dart';

import '../../state/cast_controller.dart';

Future<void> showSettingsSheet(BuildContext context, CastController controller) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final settings = controller.settings;
        // Settings are read when casting starts.
        final locked = controller.status.isActive;
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (locked)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 12),
                    child: Text('Stop casting to change these settings.'),
                  ),
                const Text('Resolution'),
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 720, label: Text('720p')),
                    ButtonSegment(value: 1080, label: Text('1080p')),
                  ],
                  selected: {settings.shortSide},
                  onSelectionChanged: locked
                      ? null
                      : (value) => controller.updateSettings(settings.copyWith(shortSide: value.first)),
                ),
                const SizedBox(height: 16),
                const Text('Frame rate'),
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 30, label: Text('30 fps')),
                    ButtonSegment(value: 60, label: Text('60 fps')),
                  ],
                  selected: {settings.fps},
                  onSelectionChanged: locked
                      ? null
                      : (value) => controller.updateSettings(settings.copyWith(fps: value.first)),
                ),
                const SizedBox(height: 16),
                Text('Maximum bitrate: ${(settings.bitrateKbps / 1000).round()} Mbps'),
                Slider(
                  min: 1,
                  max: 20,
                  divisions: 19,
                  value: settings.bitrateKbps / 1000,
                  onChanged: locked
                      ? null
                      : (value) => controller
                          .updateSettings(settings.copyWith(bitrateKbps: value.round() * 1000)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Phone audio'),
                  subtitle: const Text('Some apps and all calls cannot be captured.'),
                  value: settings.internalAudio,
                  onChanged: locked
                      ? null
                      : (value) => controller.updateSettings(settings.copyWith(internalAudio: value)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Microphone'),
                  value: settings.mic,
                  onChanged: locked
                      ? null
                      : (value) => controller.updateSettings(settings.copyWith(mic: value)),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

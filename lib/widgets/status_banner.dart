import 'package:flutter/material.dart';

import '../state/cast_controller.dart';

/// Connection state, estimated latency, resolution and a one-tap stop.
class StatusBanner extends StatelessWidget {
  const StatusBanner({super.key, required this.controller});

  final CastController controller;

  @override
  Widget build(BuildContext context) {
    final status = controller.status;
    final isError = status.state == 'error';
    final title = switch (status.state) {
      'starting' => 'Starting…',
      'waiting' => 'Waiting for a TV',
      'streaming' => 'Casting to ${status.viewer ?? 'TV'}',
      _ => status.message ?? 'Casting failed',
    };
    final details = [
      if (status.latencyMs != null) '≈ ${status.latencyMs} ms',
      if (status.width > 0) '${status.width}×${status.height}',
      if (status.fps > 0) '${status.fps} fps',
    ].join('  ·  ');
    final background = isError ? const Color(0xFFFDECEA) : const Color(0xFFE8F1FD);

    return Material(
      color: background,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              Icon(isError ? Icons.error_outline : Icons.cast_connected),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title, style: Theme.of(context).textTheme.titleSmall),
                    if (!isError && details.isNotEmpty)
                      Text(details, style: Theme.of(context).textTheme.bodySmall),
                  ],
                ),
              ),
              if (isError)
                TextButton(onPressed: controller.dismissError, child: const Text('Dismiss'))
              else
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFB3261E),
                    minimumSize: const Size(0, 40),
                  ),
                  onPressed: controller.stop,
                  child: const Text('Stop casting'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dart side of the native engine. Only commands and status cross this boundary;
/// video and audio stay in Kotlin and Swift.
library;

import 'package:flutter/services.dart';

enum CastMode { hdmi, wifi, hotspot }

class CastSettings {
  const CastSettings({
    this.shortSide = 720,
    this.fps = 30,
    this.bitrateKbps = 6000,
    this.internalAudio = true,
    this.mic = false,
  });

  final int shortSide;
  final int fps;
  final int bitrateKbps;
  final bool internalAudio;
  final bool mic;

  CastSettings copyWith({int? shortSide, int? fps, int? bitrateKbps, bool? internalAudio, bool? mic}) =>
      CastSettings(
        shortSide: shortSide ?? this.shortSide,
        fps: fps ?? this.fps,
        bitrateKbps: bitrateKbps ?? this.bitrateKbps,
        internalAudio: internalAudio ?? this.internalAudio,
        mic: mic ?? this.mic,
      );

  Map<String, Object> toMap(CastMode mode) => {
        'mode': mode.name,
        'shortSide': shortSide,
        'fps': fps,
        'bitrateKbps': bitrateKbps,
        'internalAudio': internalAudio,
        'mic': mic,
      };
}

class CastStatus {
  const CastStatus({
    this.state = 'idle',
    this.mode,
    this.url,
    this.pin,
    this.interfaceName,
    this.width = 0,
    this.height = 0,
    this.fps = 0,
    this.latencyMs,
    this.viewer,
    this.message,
  });

  factory CastStatus.fromMap(Map<Object?, Object?> map) => CastStatus(
        state: map['state'] as String? ?? 'idle',
        mode: map['mode'] as String?,
        url: map['url'] as String?,
        pin: map['pin'] as String?,
        interfaceName: map['interfaceName'] as String?,
        width: (map['width'] as num?)?.toInt() ?? 0,
        height: (map['height'] as num?)?.toInt() ?? 0,
        fps: (map['fps'] as num?)?.toInt() ?? 0,
        latencyMs: (map['latencyMs'] as num?)?.toInt(),
        viewer: map['viewer'] as String?,
        message: map['message'] as String?,
      );

  /// idle, starting, waiting, streaming or error.
  final String state;
  final String? mode;
  final String? url;
  final String? pin;
  final String? interfaceName;
  final int width;
  final int height;
  final int fps;

  /// Estimated by the TV; null until it reports.
  final int? latencyMs;
  final String? viewer;
  final String? message;

  bool get isActive => state == 'starting' || state == 'waiting' || state == 'streaming';
}

class LocalNetwork {
  const LocalNetwork(this.ip, this.interfaceName);

  final String ip;
  final String interfaceName;
}

class ExternalDisplay {
  const ExternalDisplay(this.name, this.width, this.height, this.refreshHz);

  final String name;
  final int width;
  final int height;
  final double refreshHz;
}

class DisplayReport {
  const DisplayReport({this.support = 'unknown', this.advice = '', this.displays = const []});

  factory DisplayReport.fromMap(Map<Object?, Object?> map) => DisplayReport(
        support: map['support'] as String? ?? 'unknown',
        advice: map['advice'] as String? ?? '',
        displays: [
          for (final item in (map['displays'] as List<Object?>? ?? const []))
            if (item is Map)
              ExternalDisplay(
                item['name'] as String? ?? 'Display',
                (item['width'] as num?)?.toInt() ?? 0,
                (item['height'] as num?)?.toInt() ?? 0,
                (item['refreshHz'] as num?)?.toDouble() ?? 0,
              ),
        ],
      );

  final String support;
  final String advice;
  final List<ExternalDisplay> displays;

  bool get connected => displays.isNotEmpty;
}

class FoundDevice {
  const FoundDevice(this.name, this.kind, this.address);

  final String name;
  final String kind;
  final String? address;
}

class KastoraEngine {
  const KastoraEngine();

  static const _methods = MethodChannel('kastora/engine');
  static const _events = EventChannel('kastora/events');

  /// Maps with a `type` of `status`, `display` or `devices`.
  Stream<Map<Object?, Object?>> get events =>
      _events.receiveBroadcastStream().map((event) => event as Map<Object?, Object?>);

  Future<LocalNetwork?> getNetwork(CastMode mode) async {
    final map = await _methods.invokeMapMethod<String, Object?>('getNetwork', {'mode': mode.name});
    if (map == null) return null;
    return LocalNetwork(map['ip']! as String, map['interfaceName']! as String);
  }

  /// Completes once the system prompt has been handled (Android) or shown (iOS).
  /// Progress then arrives as status events.
  Future<void> startCast(CastMode mode, CastSettings settings) =>
      _methods.invokeMethod('startCast', settings.toMap(mode));

  Future<void> stopCast() => _methods.invokeMethod('stopCast');

  Future<void> openHotspotSettings() => _methods.invokeMethod('openHotspotSettings');

  Future<bool> showTestCard(bool show) async =>
      await _methods.invokeMethod<bool>('showTestCard', {'show': show}) ?? false;

  Future<void> startDiscovery(CastMode mode) =>
      _methods.invokeMethod('startDiscovery', {'mode': mode.name});

  Future<void> stopDiscovery() => _methods.invokeMethod('stopDiscovery');
}

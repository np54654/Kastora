import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:kastora_engine/kastora_engine.dart';

/// Single source of truth for the UI.
class CastController extends ChangeNotifier {
  CastController(this.engine);

  final KastoraEngine engine;

  CastStatus status = const CastStatus();
  DisplayReport display = const DisplayReport();
  List<FoundDevice> devices = const [];
  CastSettings settings = const CastSettings();

  StreamSubscription<Map<Object?, Object?>>? _subscription;
  String? _dismissedError;

  void listen() {
    _subscription = engine.events.listen((event) {
      switch (event['type']) {
        case 'status':
          final next = CastStatus.fromMap(event);
          // iOS repeats the stored status, so a dismissed error must stay dismissed.
          if (next.isActive) _dismissedError = null;
          if (next.state == 'error' && next.message == _dismissedError) return;
          status = next;
        case 'display':
          display = DisplayReport.fromMap(event);
        case 'devices':
          devices = [
            for (final item in (event['devices'] as List<Object?>? ?? const []))
              if (item is Map)
                FoundDevice(
                  item['name'] as String? ?? 'Device',
                  item['kind'] as String? ?? '',
                  item['address'] as String?,
                ),
          ];
      }
      notifyListeners();
    });
  }

  void updateSettings(CastSettings next) {
    settings = next;
    notifyListeners();
  }

  /// Returns a message to show the user, or null on success.
  Future<String?> start(CastMode mode) => _run(() => engine.startCast(mode, settings));

  Future<String?> stop() => _run(engine.stopCast);

  Future<String?> openHotspotSettings() => _run(engine.openHotspotSettings);

  void dismissError() {
    _dismissedError = status.message;
    status = const CastStatus();
    notifyListeners();
  }

  Future<String?> _run(Future<void> Function() action) async {
    try {
      await action();
      return null;
    } on PlatformException catch (error) {
      return error.message ?? 'Something went wrong.';
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }
}

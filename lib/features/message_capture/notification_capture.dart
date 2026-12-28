import 'dart:async';

import 'package:flutter/services.dart';

import '../../data/tables.dart';
import 'parser/bank_message.dart';

/// Dart bridge to the opt-in Android `NotificationListenerService`
/// (`NotificationCaptureService.kt`). Works even on builds without `READ_SMS`.
class NotificationCapture {
  NotificationCapture._();

  static const _channel = MethodChannel('money_manager/notifications');
  static final _controller = StreamController<RawMessage>.broadcast();
  static bool _handlerInstalled = false;

  /// Stream of payment/UPI/bank notifications parsed on-device.
  static Stream<RawMessage> get stream {
    _installHandler();
    return _controller.stream;
  }

  static void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'onNotification') return;
      final map = call.arguments as Map<dynamic, dynamic>?;
      if (map == null) return;
      final sender = (map['sender'] as String?)?.trim() ?? '';
      final body = (map['body'] as String?)?.trim() ?? '';
      final millis = (map['receivedAtMillis'] as num?)?.toInt();
      if (body.isEmpty) return;
      _controller.add(
        RawMessage(
          sender: sender.isEmpty ? 'Notification' : sender,
          body: body,
          receivedAt: millis != null
              ? DateTime.fromMillisecondsSinceEpoch(millis)
              : DateTime.now(),
          source: MessageSourceKind.notification,
        ),
      );
    });
  }

  /// Returns whether Android Notification Access is granted for XPENC.
  static Future<bool> isEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('isEnabled') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Opens Android's Notification Access settings screen.
  static Future<bool> openSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}

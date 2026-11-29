import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

class NotificationService {
  static final NotificationService _instance = NotificationService._internal();
  factory NotificationService() => _instance;
  NotificationService._internal();

  static const MethodChannel _channel = MethodChannel('com.cholokolkata/live_notification');
  static final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  Function(Map<String, dynamic>)? onNotificationClicked;
  final Map<int, String> _lastSentKeyById = {};

  Future<void> init() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onNotificationOpened') {
        final data = Map<String, dynamic>.from(call.arguments as Map);
        onNotificationClicked?.call(data);
      }
    });
  }

  Future<Map<String, dynamic>?> checkInitialNotification() async {
    try {
      if (Platform.isAndroid) {
        final res = await _channel.invokeMethod('getInitialNotificationPayload');
        if (res != null) {
          return Map<String, dynamic>.from(res as Map);
        }
      }
    } catch (_) {}
    return null;
  }

  /// Formats distance cleanly in stable steps (50m below 1km, 0.1km above) to prevent jitter flicker.
  static String formatDistance(double km) {
    if (km <= 0.1) return '<100 m';
    if (km < 1.0) {
      final roundedM = ((km * 1000.0) / 50.0).round() * 50;
      return roundedM >= 1000 ? '1.0 km' : '$roundedM m';
    }
    return '${km.toStringAsFixed(1)} km';
  }

  static String formatSpeedBadge(double speedKmh) {
    if (speedKmh.isNaN || speedKmh < 2.0) return 'Stopped';
    return '${speedKmh.round()} km/h';
  }

  /// Builds quantized payload + deduplication key (also unit-testable without platform channels).
  static Map<String, dynamic> buildNotificationPayload({
    required int id,
    required String routeNo,
    required String origin,
    required String destination,
    required String nextStop,
    required double distanceToStopKm,
    required double speedKmh,
    required int etaMinutes,
    double remainingJourneyKm = 0.0,
    bool isArrived = false,
    double progress = 0.25,
    DateTime? nowOverride,
  }) {
    final distStr = isArrived ? 'Arrived' : formatDistance(distanceToStopKm);
    final speedBadge = formatSpeedBadge(speedKmh);
    final remKmRounded = remainingJourneyKm > 0 ? remainingJourneyKm.toStringAsFixed(1) : distStr;

    final titleText = isArrived ? 'Arrived at $destination' : '$distStr to $nextStop';
    final speedStr = isArrived
        ? 'Destination reached • $speedBadge'
        : 'Speed: $speedBadge • ${remainingJourneyKm > 0 ? "$remKmRounded km left" : "On Route"}';

    final String etaStr;
    if (isArrived) {
      etaStr = 'Arrived • $destination';
    } else if (etaMinutes > 60) {
      etaStr = '${etaMinutes ~/ 60}h ${etaMinutes % 60}m left • $speedBadge';
    } else {
      etaStr = '$etaMinutes mins left • $speedBadge';
    }

    final now = nowOverride ?? DateTime.now();
    final arrivalTime = now.add(Duration(minutes: etaMinutes));
    final arrivalTimeStr = isArrived ? 'ARRIVED' : DateFormat('hh:mm a').format(arrivalTime);

    final double qProgress = isArrived ? 1.0 : ((progress.clamp(0.02, 0.99) * 50.0).round() / 50.0);
    final key = '$routeNo|$origin|$destination|$titleText|$speedStr|$etaStr|$arrivalTimeStr|$qProgress|$isArrived';

    return {
      'id': id,
      'routeNo': routeNo,
      'origin': origin,
      'destination': destination,
      'nextStop': nextStop,
      'titleText': titleText,
      'distStr': distStr,
      'speedStr': speedStr,
      'etaStr': etaStr,
      'arrivalTimeStr': arrivalTimeStr,
      'progress': qProgress,
      'isArrived': isArrived,
      'dedupeKey': key,
    };
  }

  /// Show or silently update ongoing Live Bus Notification only when visible fields change.
  Future<bool> showLiveBusTrackingNotification({
    required int id,
    required String routeNo,
    required String origin,
    required String destination,
    required String nextStop,
    required double distanceToStopKm,
    required double speedKmh,
    required int etaMinutes,
    double remainingJourneyKm = 0.0,
    bool isArrived = false,
    double progress = 0.25,
    bool forceUpdate = false,
  }) async {
    final payload = buildNotificationPayload(
      id: id,
      routeNo: routeNo,
      origin: origin,
      destination: destination,
      nextStop: nextStop,
      distanceToStopKm: distanceToStopKm,
      speedKmh: speedKmh,
      etaMinutes: etaMinutes,
      remainingJourneyKm: remainingJourneyKm,
      isArrived: isArrived,
      progress: progress,
    );

    final key = payload['dedupeKey'] as String;
    if (!forceUpdate && _lastSentKeyById[id] == key) {
      return false; // No visible change -> skip redundant bitmap/notification redraw
    }
    _lastSentKeyById[id] = key;

    try {
      if (Platform.isAndroid) {
        final args = Map<String, dynamic>.from(payload)..remove('dedupeKey');
        await _channel.invokeMethod('showCustomLiveNotification', args);
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<void> cancelNotification(int id) async {
    _lastSentKeyById.remove(id);
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod('cancelCustomLiveNotification', {'id': id});
      }
    } catch (_) {}
  }

  Future<void> cancelAll() async {
    _lastSentKeyById.clear();
    await cancelNotification(818);
  }
}

import 'dart:math';
import 'package:latlong2/latlong.dart';

class TripTrackingSnapshot {
  final int currentStopIdx;
  final int upcomingStopIdx;
  final double distanceToUpcomingKm;
  final double distanceToDestinationKm;
  final double remainingJourneyKm;
  final double smoothedSpeedKmh;
  final int etaMinutes;
  final double progress;
  final bool isArrived;
  final bool isAtStop;

  const TripTrackingSnapshot({
    required this.currentStopIdx,
    required this.upcomingStopIdx,
    required this.distanceToUpcomingKm,
    required this.distanceToDestinationKm,
    required this.remainingJourneyKm,
    required this.smoothedSpeedKmh,
    required this.etaMinutes,
    required this.progress,
    required this.isArrived,
    required this.isAtStop,
  });
}

/// Computes segment-projected route progress, exact km to upcoming stop,
/// smoothed speed, ETA, and destination arrival detection.
class LiveTripTracker {
  static double haversineKm(LatLng a, LatLng b) {
    const p = 0.017453292519943295;
    final v = 0.5 -
        cos((b.latitude - a.latitude) * p) / 2 +
        cos(a.latitude * p) * cos(b.latitude * p) * (1 - cos((b.longitude - a.longitude) * p)) / 2;
    return 12742.0 * asin(sqrt(v.clamp(0.0, 1.0)));
  }

  static double smoothSpeed(double rawSpeedKmh, double? previousSmoothed) {
    if (rawSpeedKmh.isNaN || rawSpeedKmh < 0) {
      return previousSmoothed ?? 0.0;
    }
    if (rawSpeedKmh < 1.8) return 0.0;
    final clamped = rawSpeedKmh.clamp(0.0, 110.0);
    if (previousSmoothed == null || previousSmoothed <= 0.1) {
      return clamped;
    }
    return previousSmoothed * 0.55 + clamped * 0.45;
  }

  static TripTrackingSnapshot evaluate({
    required LatLng userPos,
    required List<LatLng> stopCoords,
    required int boardIdx,
    required int destIdx,
    required double rawSpeedKmh,
    double? previousSmoothedSpeed,
  }) {
    if (stopCoords.isEmpty) {
      return const TripTrackingSnapshot(
        currentStopIdx: 0,
        upcomingStopIdx: 0,
        distanceToUpcomingKm: 0.0,
        distanceToDestinationKm: 0.0,
        remainingJourneyKm: 0.0,
        smoothedSpeedKmh: 0.0,
        etaMinutes: 0,
        progress: 0.1,
        isArrived: false,
        isAtStop: false,
      );
    }

    final n = stopCoords.length;
    final safeBoard = boardIdx.clamp(0, n - 1);
    final safeDest = destIdx.clamp(safeBoard, n - 1);
    final smoothedSpeed = smoothSpeed(rawSpeedKmh, previousSmoothedSpeed);

    // Check arrival at selected destination stop (within 250m)
    final distToDest = haversineKm(userPos, stopCoords[safeDest]);
    if (distToDest <= 0.25 || n == 1) {
      return TripTrackingSnapshot(
        currentStopIdx: safeDest,
        upcomingStopIdx: safeDest,
        distanceToUpcomingKm: distToDest,
        distanceToDestinationKm: distToDest,
        remainingJourneyKm: distToDest,
        smoothedSpeedKmh: smoothedSpeed,
        etaMinutes: 0,
        progress: 1.0,
        isArrived: true,
        isAtStop: true,
      );
    }

    // Find nearest point projection onto consecutive stop segments [i -> i+1]
    int bestSeg = 0;
    double bestT = 0.0;
    double bestSegDist = double.infinity;
    const cosLat = 0.92;

    for (int i = 0; i < n - 1; i++) {
      final a = stopCoords[i];
      final b = stopCoords[i + 1];
      final ax = a.longitude * cosLat;
      final ay = a.latitude;
      final bx = b.longitude * cosLat;
      final by = b.latitude;
      final px = userPos.longitude * cosLat;
      final py = userPos.latitude;

      final dx = bx - ax;
      final dy = by - ay;
      final lenSq = dx * dx + dy * dy;
      double t = 0.0;
      if (lenSq > 1e-14) {
        t = (((px - ax) * dx + (py - ay) * dy) / lenSq).clamp(0.0, 1.0);
      }
      final proj = LatLng(ay + t * dy, (ax + t * dx) / cosLat);
      final d = haversineKm(userPos, proj);
      if (d < bestSegDist) {
        bestSegDist = d;
        bestSeg = i;
        bestT = t;
      }
    }

    // Determine passed stop vs upcoming stop along the active segment
    final distSegStart = haversineKm(userPos, stopCoords[bestSeg]);
    final distSegEnd = haversineKm(userPos, stopCoords[bestSeg + 1]);

    // Check if user has effectively reached/is past safeDest along the path
    if (bestSeg > safeDest || (bestSeg == safeDest && distToDest <= 0.45)) {
      return TripTrackingSnapshot(
        currentStopIdx: safeDest,
        upcomingStopIdx: safeDest,
        distanceToUpcomingKm: distToDest,
        distanceToDestinationKm: distToDest,
        remainingJourneyKm: distToDest,
        smoothedSpeedKmh: smoothedSpeed,
        etaMinutes: 0,
        progress: 1.0,
        isArrived: true,
        isAtStop: distToDest <= 0.35,
      );
    }

    final currentIdx = distSegEnd < distSegStart && bestT > 0.85 ? bestSeg + 1 : bestSeg;
    int upcomingIdx;
    if (bestT >= 0.08 && bestSeg + 1 <= safeDest) {
      upcomingIdx = bestSeg + 1;
    } else if (distSegStart <= 0.15 && bestSeg + 1 <= safeDest) {
      upcomingIdx = bestSeg + 1;
    } else {
      upcomingIdx = bestSeg <= safeDest ? bestSeg : safeDest;
    }

    final distToUpcoming = haversineKm(userPos, stopCoords[upcomingIdx]);
    final isAtStop = min(distSegStart, distSegEnd) <= 0.15;

    // Sum remaining km from userPos -> upcomingIdx -> ... -> safeDest
    double remainingKm = distToUpcoming;
    for (int i = upcomingIdx; i < safeDest; i++) {
      remainingKm += haversineKm(stopCoords[i], stopCoords[i + 1]);
    }

    // Compute realistic average gap to select city vs highway default speed when paused
    double totalGap = 0.0;
    for (int i = 0; i < n - 1; i++) {
      totalGap += haversineKm(stopCoords[i], stopCoords[i + 1]);
    }
    final avgGap = n > 1 ? totalGap / (n - 1) : 1.0;
    final fallbackSpeed = avgGap > 4.0 ? 38.0 : 20.0;
    final effectiveSpeed = smoothedSpeed >= 8.0 ? smoothedSpeed : fallbackSpeed;
    final etaMins = max(1, ((remainingKm / effectiveSpeed) * 60.0).round());

    final spanStops = max(1, safeDest - safeBoard);
    final fractionalStop = bestSeg + bestT;
    final rawProg = (fractionalStop - safeBoard) / spanStops;
    final progress = rawProg.clamp(0.03, 0.98);

    return TripTrackingSnapshot(
      currentStopIdx: currentIdx,
      upcomingStopIdx: upcomingIdx,
      distanceToUpcomingKm: distToUpcoming,
      distanceToDestinationKm: distToDest,
      remainingJourneyKm: remainingKm,
      smoothedSpeedKmh: smoothedSpeed,
      etaMinutes: etaMins,
      progress: progress,
      isArrived: false,
      isAtStop: isAtStop,
    );
  }
}

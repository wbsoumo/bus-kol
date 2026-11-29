import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cholo_kolkata/services/kolkata_geo.dart';
import 'package:cholo_kolkata/services/live_trip_tracker.dart';
import 'package:cholo_kolkata/services/multi_transit_service.dart';
import 'package:cholo_kolkata/services/notification_service.dart';
import 'package:cholo_kolkata/services/route_polyline_service.dart';
import 'package:latlong2/latlong.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('KolkataGeo.applyOtaCoords persists and reloads OTA stop coordinates', () async {
    SharedPreferences.setMockInitialValues({});

    final payload = json.encode({
      'Test Metro Gate (New)': [22.6123, 88.4123],
      'Dakshineswar': [22.6534, 88.3582],
    });

    final ok = await KolkataGeo.applyOtaCoords(
      version: '2.5.1',
      coordsJson: payload,
    );
    expect(ok, isTrue);
    expect(KolkataGeo.coordsVersion, '2.5.1');
    expect(KolkataGeo.totalCoordsCount, 2);

    final resolved = KolkataGeo.lookupExactCoord('Test Metro Gate');
    expect(resolved, isNotNull);
    expect(resolved!.latitude, closeTo(22.6123, 0.0001));
    expect(resolved.longitude, closeTo(88.4123, 0.0001));

    // Empty OTA map should be rejected safely without wiping existing data
    final emptyOk = await KolkataGeo.applyOtaCoords(version: '2.5.2', coordsJson: '{}');
    expect(emptyOk, isFalse);
    expect(KolkataGeo.totalCoordsCount, 2);
  });

  test('MultiTransitService.applyOtaAutoRoutes persists gzipped auto routes offline', () async {
    SharedPreferences.setMockInitialValues({});
    final multi = MultiTransitService();

    final autoPayload = json.encode([
      {
        'id': 99001,
        'rid': 'auto_ota_test_corridor',
        'r': 'A-99',
        'rn': 'TestOrigin - TestDest',
        'f': 'TestOrigin',
        't': 'TestDest',
        'hwP': 4,
        'hwO': 8,
        'fs': '06:00',
        'ls': '22:00',
        'fMin': 12,
        'fMax': 18,
        'km': 4.2,
        'dur': 14,
        'nt': 'OTA dynamic auto corridor test',
        'stops': [
          {'n': 'TestOrigin', 'lat': 22.58, 'lng': 88.40},
          {'n': 'MidPoint', 'lat': 22.585, 'lng': 88.41},
          {'n': 'TestDest', 'lat': 22.59, 'lng': 88.42},
        ],
      }
    ]);

    final applied = await multi.applyOtaAutoRoutes(
      version: '2.5.1',
      autoJson: autoPayload,
    );
    expect(applied, isTrue);
    expect(multi.autoVersion, '2.5.1');
    expect(multi.totalAutoRoutesCount, 1);

    final hits = multi.searchAutoRoutes('TestOrigin', 'TestDest');
    expect(hits.length, 1);
    expect(hits.first.code, 'A-99');
    expect(hits.first.fareMin, 12);

    // Empty OTA list should be rejected safely
    final emptyApplied = await multi.applyOtaAutoRoutes(version: '2.5.2', autoJson: '[]');
    expect(emptyApplied, isFalse);
    expect(multi.totalAutoRoutesCount, 1);

    // Verify compressed key stored in SharedPreferences
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('ota_auto_routes_gz_v1'), isNotNull);
    expect(prefs.getString('ota_auto_version'), '2.5.1');
  });

  test('RoutePolylineService decodes Google polyline and computes highway segment distance', () async {
    SharedPreferences.setMockInitialValues({});
    // Standard Google polyline: _p~iF~ps|U_ulLnnqC_mqNvxq`@ => [(38.5,-120.2),(40.7,-120.95),(43.252,-126.453)]
    final pts = RoutePolylineService.decodeEncodedPolyline('_p~iF~ps|U_ulLnnqC_mqNvxq`@');
    expect(pts.length, 3);
    expect(pts[0].latitude, closeTo(38.5, 0.001));
    expect(pts[0].longitude, closeTo(-120.2, 0.001));
    expect(pts[2].latitude, closeTo(43.252, 0.001));

    // Midpoint on highway between Bethuadahari (23.61, 88.39) & Debagram (23.68865, 88.30935)
    // User sitting along the corridor (~23.65, 88.35) should be <1km from segment even when >5km from stops!
    final highwayPath = [
      const LatLng(23.61, 88.39),
      const LatLng(23.68865, 88.30935),
    ];
    final midDist = RoutePolylineService.minDistanceToPathKm(
      const LatLng(23.649, 88.350),
      highwayPath,
    );
    expect(midDist, lessThan(1.0));

    final svc = RoutePolylineService();
    final ok = await svc.applyOtaPolylines(
      version: '2.5.1',
      polylinesJson: json.encode({'b:1': '_p~iF~ps|U_ulLnnqC_mqNvxq`@'}),
    );
    expect(ok, isTrue);
    expect(svc.getBusPolyline(1)?.length, 3);
    expect(svc.getBusPolyline(1, reversed: true)?.first.latitude, closeTo(43.252, 0.001));

    // Verify full precomputed bundled route_polylines.json asset parses cleanly
    final rawAsset = File('assets/route_polylines.json').readAsStringSync();
    svc.loadFromJsonString(rawAsset);
    expect(svc.totalPolylinesCount, greaterThan(4000));
    expect(svc.getBusPolyline(1)?.length ?? 0, greaterThan(2));
  });

  test('LiveTripTracker calculates actual km to upcoming stop, Arrived state, speed & zero-flicker notification key', () {
    // 3-stop highway corridor: Krishnanagar -> Bethuadahari -> Debagram
    final stops = [
      const LatLng(23.4059, 88.4959), // 0: Krishnanagar
      const LatLng(23.6100, 88.3900), // 1: Bethuadahari
      const LatLng(23.68865, 88.30935), // 2: Debagram
    ];

    // User just passed Bethuadahari (~3.8 km north towards Debagram, ~8.2 km before Debagram)
    final midUser = const LatLng(23.635, 88.363);
    final snap = LiveTripTracker.evaluate(
      userPos: midUser,
      stopCoords: stops,
      boardIdx: 0,
      destIdx: 2,
      rawSpeedKmh: 44.0,
      previousSmoothedSpeed: 40.0,
    );

    expect(snap.isArrived, isFalse);
    expect(snap.upcomingStopIdx, 2); // Upcoming stop MUST be Debagram, not Bethuadahari!
    expect(snap.distanceToUpcomingKm, greaterThan(6.5));
    expect(snap.distanceToUpcomingKm, lessThan(9.5));
    expect(snap.smoothedSpeedKmh, closeTo(41.8, 0.2));
    expect(snap.progress, greaterThan(0.5));

    // User arrives within 120m of Debagram -> Arrived state
    final arrivedSnap = LiveTripTracker.evaluate(
      userPos: const LatLng(23.6892, 88.3098),
      stopCoords: stops,
      boardIdx: 0,
      destIdx: 2,
      rawSpeedKmh: 4.0,
    );
    expect(arrivedSnap.isArrived, isTrue);
    expect(arrivedSnap.etaMinutes, 0);
    expect(arrivedSnap.progress, 1.0);

    // Notification diff key stays identical under 5m / 0.3km/h jitter (zero flicker!)
    final fixedNow = DateTime(2026, 11, 29, 20, 40);
    final p1 = NotificationService.buildNotificationPayload(
      id: 1,
      routeNo: 'BE-7',
      origin: 'Esplanade',
      destination: 'Debagram',
      nextStop: 'Debagram',
      distanceToStopKm: 0.412,
      speedKmh: 36.1,
      etaMinutes: 2,
      remainingJourneyKm: 0.412,
      progress: 0.902,
      nowOverride: fixedNow,
    );
    final p2 = NotificationService.buildNotificationPayload(
      id: 1,
      routeNo: 'BE-7',
      origin: 'Esplanade',
      destination: 'Debagram',
      nextStop: 'Debagram',
      distanceToStopKm: 0.408,
      speedKmh: 36.4,
      etaMinutes: 2,
      remainingJourneyKm: 0.408,
      progress: 0.905,
      nowOverride: fixedNow,
    );
    expect(p1['dedupeKey'], equals(p2['dedupeKey']));
    expect(p1['titleText'], '400 m to Debagram');
    expect(p1['etaStr'], contains('36 km/h'));

    // Arrived notification payload
    final pArr = NotificationService.buildNotificationPayload(
      id: 1,
      routeNo: 'BE-7',
      origin: 'Esplanade',
      destination: 'Debagram',
      nextStop: 'Debagram',
      distanceToStopKm: 0.08,
      speedKmh: 0.0,
      etaMinutes: 0,
      isArrived: true,
      progress: 1.0,
      nowOverride: fixedNow,
    );
    expect(pArr['titleText'], 'Arrived at Debagram');
    expect(pArr['arrivalTimeStr'], 'ARRIVED');
  });
}

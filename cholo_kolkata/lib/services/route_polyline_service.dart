import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stores and decodes precomputed Google Encoded Polylines for Bus, Auto, Metro, Ferry & Rail.
/// Zero live Routes API cost per user: polylines are precomputed once and cached via OTA.
class RoutePolylineService {
  static final RoutePolylineService _instance = RoutePolylineService._internal();
  factory RoutePolylineService() => _instance;
  RoutePolylineService._internal();

  static const String _prefPolylinesGzKey = 'ota_route_polylines_gz_v1';
  static const String _prefPolylinesVersionKey = 'ota_polylines_version';

  bool _isInitialized = false;
  String _version = '2.4.0';
  Map<String, String> _encodedByKey = {};
  final Map<String, List<LatLng>> _decodedCache = {};

  bool get isInitialized => _isInitialized;
  int get totalPolylinesCount => _encodedByKey.length;
  String get version => _version;

  Future<void> init() async {
    if (_isInitialized) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final gz = prefs.getString(_prefPolylinesGzKey);
      if (gz != null && gz.isNotEmpty) {
        final rawJson = utf8.decode(gzip.decode(base64.decode(gz)));
        loadFromJsonString(rawJson);
        if (_encodedByKey.isNotEmpty) {
          _version = prefs.getString(_prefPolylinesVersionKey) ?? _version;
          return;
        }
      }
    } catch (_) {
      // Fall back to bundled asset polylines
    }

    try {
      final rawJson = await rootBundle.loadString('assets/route_polylines.json');
      loadFromJsonString(rawJson);
    } catch (_) {
      _isInitialized = true;
    }
  }

  void loadFromJsonString(String jsonStr) {
    final decoded = json.decode(jsonStr);
    if (decoded is Map<String, dynamic>) {
      final map = <String, String>{};
      for (final entry in decoded.entries) {
        final val = entry.value?.toString() ?? '';
        if (val.isNotEmpty) {
          map[entry.key] = val;
        }
      }
      _encodedByKey = map;
      _decodedCache.clear();
    }
    _isInitialized = true;
  }

  Future<bool> applyOtaPolylines({
    required String version,
    required String polylinesJson,
  }) async {
    try {
      final decoded = json.decode(polylinesJson);
      if (decoded is! Map<String, dynamic> || decoded.isEmpty) {
        return false;
      }
      loadFromJsonString(polylinesJson);
      _version = version;

      final prefs = await SharedPreferences.getInstance();
      final gz = base64.encode(gzip.encode(utf8.encode(polylinesJson)));
      await prefs.setString(_prefPolylinesGzKey, gz);
      await prefs.setString(_prefPolylinesVersionKey, version);
      return true;
    } catch (_) {
      return false;
    }
  }

  List<LatLng>? getPolyline(String key, {bool reversed = false}) {
    if (key.isEmpty) return null;
    final enc = _encodedByKey[key];
    if (enc == null || enc.isEmpty) return null;
    final base = _decodedCache.putIfAbsent(key, () => decodeEncodedPolyline(enc));
    if (base.isEmpty) return null;
    return reversed ? base.reversed.toList() : base;
  }

  List<LatLng>? getBusPolyline(int routeId, {bool reversed = false}) =>
      getPolyline('b:$routeId', reversed: reversed);

  List<LatLng>? getAutoPolyline(String routeId, {bool reversed = false}) =>
      getPolyline('a:$routeId', reversed: reversed);

  List<LatLng>? getFerryPolyline(String routeId, {bool reversed = false}) =>
      getPolyline('f:$routeId', reversed: reversed);

  List<LatLng>? getRailPolyline(String routeId, {bool reversed = false}) =>
      getPolyline('t:$routeId', reversed: reversed);

  /// Decodes a standard Google Encoded Polyline Algorithm string (1e5 precision).
  static List<LatLng> decodeEncodedPolyline(String encoded) {
    final List<LatLng> points = [];
    int index = 0;
    final int len = encoded.length;
    int lat = 0;
    int lng = 0;

    while (index < len) {
      int b;
      int shift = 0;
      int result = 0;
      do {
        if (index >= len) return points;
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final dLat = ((result & 1) != 0) ? ~(result >> 1) : (result >> 1);
      lat += dLat;

      shift = 0;
      result = 0;
      do {
        if (index >= len) return points;
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final dLng = ((result & 1) != 0) ? ~(result >> 1) : (result >> 1);
      lng += dLng;

      points.add(LatLng(lat / 1e5, lng / 1e5));
    }
    return points;
  }

  /// Minimum distance in km from a GPS point to any segment of a polyline.
  static double minDistanceToPathKm(LatLng pt, List<LatLng> path) {
    if (path.isEmpty) return double.infinity;
    if (path.length == 1) return _haversineKm(pt, path.first);

    double best = double.infinity;
    // Fast equirectangular segment projection at West Bengal latitude (~23 deg)
    const cosLat = 0.92;
    for (int i = 0; i < path.length - 1; i++) {
      final a = path[i];
      final b = path[i + 1];
      final ax = a.longitude * cosLat;
      final ay = a.latitude;
      final bx = b.longitude * cosLat;
      final by = b.latitude;
      final px = pt.longitude * cosLat;
      final py = pt.latitude;

      final dx = bx - ax;
      final dy = by - ay;
      final lenSq = dx * dx + dy * dy;
      double t = 0.0;
      if (lenSq > 1e-14) {
        t = (((px - ax) * dx + (py - ay) * dy) / lenSq).clamp(0.0, 1.0);
      }
      final projLng = (ax + t * dx) / cosLat;
      final projLat = ay + t * dy;
      final d = _haversineKm(pt, LatLng(projLat, projLng));
      if (d < best) best = d;
    }
    return best;
  }

  static double _haversineKm(LatLng a, LatLng b) {
    const p = 0.017453292519943295;
    final v = 0.5 -
        cos((b.latitude - a.latitude) * p) / 2 +
        cos(a.latitude * p) * cos(b.latitude * p) * (1 - cos((b.longitude - a.longitude) * p)) / 2;
    return 12742.0 * asin(sqrt(v.clamp(0.0, 1.0)));
  }
}

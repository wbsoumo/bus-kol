import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import 'package:latlong2/latlong.dart' hide Path;
import 'package:geolocator/geolocator.dart';
import '../services/api_service.dart';
import '../services/bus_data_service.dart';
import '../services/kolkata_geo.dart';
import '../services/live_trip_tracker.dart';
import '../services/notification_service.dart';
import '../services/route_polyline_service.dart';
import '../services/settings_service.dart';
import '../widgets/bus_photo_viewer.dart';

class LiveTrackScreen extends StatefulWidget {
  final int routeId;
  final String routeNo;
  final String busType;
  final String initialFrom;
  final String initialTo;

  const LiveTrackScreen({
    super.key,
    required this.routeId,
    required this.routeNo,
    required this.busType,
    this.initialFrom = '',
    this.initialTo = '',
  });

  @override
  State<LiveTrackScreen> createState() => _LiveTrackScreenState();
}

// Backward-compatible alias
typedef LiveTrackSheet = LiveTrackScreen;

class _LiveTrackScreenState extends State<LiveTrackScreen> {
  final ApiService _api = ApiService();
  final NotificationService _notifications = NotificationService();
  final ScrollController _scrollController = ScrollController();
  gmaps.GoogleMapController? _gMapController;
  AppThemeOption get theme => SettingsService().currentTheme;

  bool _isLoading = true;
  String _error = '';
  Map<String, dynamic>? _routeData;
  List<dynamic> _stops = [];
  bool _isReversed = false;
  bool _isMapView = false; // Toggle between Timeline and Map View

  int _fromIdx = 0;
  int _toIdx = 0;

  // "Inside The Bus" Live Tracking & Snapping State
  bool _isInsideBus = false;
  int? _nearestStopIdx;
  double _currentSpeed = 0.0;
  double? _smoothedSpeed;
  String _insideBusSubtext = 'Show live stop, speed & arrival notification';

  Timer? _liveFetchTimer;
  Timer? _trackingTimer;
  List<Map<String, dynamic>> _liveBuses = [];
  final String _sessionId = 'Passenger_${Random().nextInt(9000) + 1000}';

  @override
  void initState() {
    super.initState();
    _preloadLocalDetails();
    _fetchDetails();
    _fetchLiveBuses();
    _liveFetchTimer = Timer.periodic(const Duration(seconds: 10), (_) => _fetchLiveBuses());
  }

  void _preloadLocalDetails() {
    final localData = BusDataService().getRouteDetails(
      widget.routeNo,
      routeId: widget.routeId,
      from: widget.initialFrom,
      to: widget.initialTo,
      busType: widget.busType,
    );
    if (localData != null) {
      _routeData = localData['route'];
      _stops = (localData['stops'] as List? ?? []);
      _isLoading = false;
      _error = '';
      _updateIndices();
    }
  }

  void _updateIndices() {
    _fromIdx = 0;
    _toIdx = _stops.isNotEmpty ? _stops.length - 1 : 0;

    if (widget.initialFrom.isNotEmpty) {
      final fIdx = _stops.indexWhere((s) =>
          s['stop_name'].toString().toLowerCase().contains(widget.initialFrom.toLowerCase()));
      if (fIdx != -1) _fromIdx = fIdx;
    }
    if (widget.initialTo.isNotEmpty) {
      final tIdx = _stops.indexWhere((s) =>
          s['stop_name'].toString().toLowerCase().contains(widget.initialTo.toLowerCase()));
      if (tIdx != -1) _toIdx = tIdx;
    }

    if (_fromIdx > _toIdx) {
      final temp = _fromIdx;
      _fromIdx = _toIdx;
      _toIdx = temp;
    }
  }

  @override
  void dispose() {
    _liveFetchTimer?.cancel();
    _trackingTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  double _haversineKm(double lat1, double lon1, double lat2, double lon2) {
    const p = 0.017453292519943295;
    final a = 0.5 -
        cos((lat2 - lat1) * p) / 2 +
        cos(lat1 * p) * cos(lat2 * p) * (1 - cos((lon2 - lon1) * p)) / 2;
    return 12742 * asin(sqrt(a));
  }

  void _fetchLiveBuses() async {
    try {
      final buses = await _api.getLiveBuses(widget.routeNo);
      if (mounted) {
        setState(() {
          _liveBuses = buses;
        });
      }
    } catch (_) {}
  }

  void _tryLocalFallback() {
    final localData = BusDataService().getRouteDetails(
      widget.routeNo,
      routeId: widget.routeId,
      from: widget.initialFrom,
      to: widget.initialTo,
      busType: widget.busType,
    );
    if (localData != null && (localData['stops'] as List).isNotEmpty) {
      setState(() {
        _routeData = localData['route'] ?? _routeData;
        _stops = (localData['stops'] as List? ?? []);
        _isLoading = false;
        _error = '';
        _updateIndices();
      });
    } else {
      setState(() {
        _error = 'Could not load stop timeline';
        _isLoading = false;
      });
    }
  }

  void _fetchDetails() async {
    try {
      final data = await _api.getRouteDetails(widget.routeId);
      if (!mounted) return;

      final netStops = (data['stops'] as List? ?? data['route']?['stops'] as List? ?? []);
      if (netStops.isNotEmpty) {
        setState(() {
          _routeData = data['route'] ?? _routeData;
          _stops = netStops;
          _isLoading = false;
          _error = '';
          _updateIndices();
        });
      } else if (_stops.isEmpty) {
        _tryLocalFallback();
      }
    } catch (e) {
      if (mounted && _stops.isEmpty) {
        _tryLocalFallback();
      }
    }
  }

  /// Where Is My Train: "Inside The Bus?" Switch Handler
  void _toggleInsideBus(bool enable) async {
    if (!enable) {
      _trackingTimer?.cancel();
      await _notifications.cancelNotification(widget.routeId);
      if (mounted) {
        setState(() {
          _isInsideBus = false;
          _nearestStopIdx = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('⏹️ Live bus tracking & notification stopped.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    // Checking GPS permissions
    LocationPermission perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.deniedForever) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Please enable location permission in app settings.')),
        );
      }
      return;
    }

    setState(() {
      _isInsideBus = true;
    });

    if (mounted) {
      final theme = SettingsService().currentTheme;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: theme.primary,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          content: const Row(
            children: [
              Icon(Icons.directions_bus, color: Colors.white, size: 20),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  '🟢 "Inside the Bus" ON: Snapping nearest stop & showing ongoing live notification!',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                ),
              ),
            ],
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    }

    // Run first sync immediately
    await _syncLocationAndNotification();

    // Start periodic GPS tracker every 8 seconds (notification diffs prevent UI flicker)
    _trackingTimer?.cancel();
    _trackingTimer = Timer.periodic(const Duration(seconds: 8), (_) => _syncLocationAndNotification());
  }

  /// Live GPS polling, Nearest Stop Snapping, and Foreground Notification update
  Future<void> _syncLocationAndNotification() async {
    if (!_isInsideBus) return;

    final activeStops = _isReversed ? _stops.reversed.toList() : _stops;
    if (activeStops.isEmpty) return;

    // Fallback stop coordinates & accurate segment projection for upcoming stop + arrival
    final stopCoords = KolkataGeo.resolveRouteCoordinates(activeStops);
    double lat = 22.5850;
    double lng = 88.3426;
    double speedKmh = 24.0;

    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 5),
        ),
      );

      // Check distance from user's current GPS position to full route path & stops
      final userPt = LatLng(pos.latitude, pos.longitude);
      final prePoly = RoutePolylineService().getBusPolyline(
        (_routeData?['id'] as num?)?.toInt() ?? widget.routeId,
        reversed: _isReversed,
      );
      final pathPts = (prePoly != null && prePoly.length >= 2) ? prePoly : stopCoords;
      final realDistance = RoutePolylineService.minDistanceToPathKm(userPt, pathPts);

      // Compute average inter-stop gap to allow wider GPS tolerance on express highways
      double avgStopGapKm = 1.0;
      if (stopCoords.length >= 2) {
        double totalGap = 0.0;
        for (int i = 0; i < stopCoords.length - 1; i++) {
          totalGap += _haversineKm(
            stopCoords[i].latitude,
            stopCoords[i].longitude,
            stopCoords[i + 1].latitude,
            stopCoords[i + 1].longitude,
          );
        }
        avgStopGapKm = totalGap / (stopCoords.length - 1);
      }
      final maxAllowedKm = avgStopGapKm > 5.0 ? 4.5 : 2.0;

      // If user's location is far away from the bus corridor, auto turn off & alert
      if (realDistance > maxAllowedKm) {
        _trackingTimer?.cancel();
        await _notifications.cancelNotification(widget.routeId);
        if (mounted) {
          setState(() {
            _isInsideBus = false;
            _nearestStopIdx = null;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: const Color(0xFFD32F2F),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              content: Row(
                children: [
                  const Icon(Icons.location_off, color: Colors.white, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Looks like you are not on Bus ${widget.routeNo} right now (${realDistance.toStringAsFixed(1)} km away). Live tracking turned off.',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                  ),
                ],
              ),
              duration: const Duration(seconds: 4),
            ),
          );
        }
        return;
      }

      lat = pos.latitude;
      lng = pos.longitude;
      speedKmh = pos.speed * 3.6;
      if (speedKmh.isNaN || speedKmh < 0) speedKmh = 0.0;
    } catch (_) {
      // Fallback if GPS disabled/indoor
      final baseIdx = _nearestStopIdx ?? _fromIdx;
      final pt = stopCoords.isNotEmpty
          ? stopCoords[baseIdx < stopCoords.length ? baseIdx : 0]
          : const LatLng(22.5850, 88.3426);
      lat = pt.latitude;
      lng = pt.longitude;
      speedKmh = 0.0;
    }

    final snapshot = LiveTripTracker.evaluate(
      userPos: LatLng(lat, lng),
      stopCoords: stopCoords,
      boardIdx: _fromIdx,
      destIdx: _toIdx,
      rawSpeedKmh: speedKmh,
      previousSmoothedSpeed: _smoothedSpeed,
    );
    _smoothedSpeed = snapshot.smoothedSpeedKmh;

    final closestIdx = snapshot.currentStopIdx;
    final nextStopName = activeStops[snapshot.upcomingStopIdx]['stop_name']?.toString() ?? 'Destination';
    final originName = activeStops.first['stop_name']?.toString() ?? widget.initialFrom;
    final destStopName = activeStops[_toIdx < activeStops.length ? _toIdx : activeStops.length - 1]['stop_name']?.toString() ??
        (activeStops.last['stop_name']?.toString() ?? widget.initialTo);

    if (mounted) {
      final dTxt = NotificationService.formatDistance(snapshot.distanceToUpcomingKm);
      final spdTxt = NotificationService.formatSpeedBadge(snapshot.smoothedSpeedKmh);
      setState(() {
        _nearestStopIdx = closestIdx;
        _currentSpeed = snapshot.smoothedSpeedKmh;
        _insideBusSubtext = snapshot.isArrived
            ? 'Arrived at $destStopName • $spdTxt'
            : '$dTxt to $nextStopName • $spdTxt';
      });

      // Auto-scroll timeline to keep current bus stop in view
      if (_scrollController.hasClients && !_isMapView) {
        final targetOffset = (closestIdx * 64.0) - 100.0;
        _scrollController.animateTo(
          targetOffset.clamp(0.0, _scrollController.position.maxScrollExtent),
          duration: const Duration(milliseconds: 600),
          curve: Curves.easeOutCubic,
        );
      }
    }

    // Send anonymous crowdsourced ping to backend
    try {
      await _api.sendBusPing(
        routeId: widget.routeId,
        routeNo: widget.routeNo,
        lat: lat,
        lng: lng,
        speedKmh: snapshot.smoothedSpeedKmh,
        sessionId: _sessionId,
      );
      _fetchLiveBuses();
    } catch (_) {}

    // Dispatch / silently update ongoing WIMT-style notification (diffed to avoid flicker)
    await _notifications.showLiveBusTrackingNotification(
      id: widget.routeId,
      routeNo: widget.routeNo,
      origin: originName,
      destination: destStopName,
      nextStop: nextStopName,
      distanceToStopKm: snapshot.distanceToUpcomingKm,
      speedKmh: snapshot.smoothedSpeedKmh,
      etaMinutes: snapshot.etaMinutes,
      remainingJourneyKm: snapshot.remainingJourneyKm,
      isArrived: snapshot.isArrived,
      progress: snapshot.progress,
    );
  }

  void _showBusInfoModal() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _buildBusDetailsModal(),
    );
  }

  Widget _buildBusDetailsModal() {
    final route = _routeData ?? {};
    final isAc = widget.busType.toLowerCase().contains('ac');
    final stopsCount = _stops.length;
    final estKm = (stopsCount * 1.3).toStringAsFixed(1);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(color: SettingsService().currentTheme.primary, borderRadius: BorderRadius.circular(6)),
                    child: Text(widget.routeNo, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 16)),
                  ),
                  const SizedBox(width: 8),
                  Text(widget.busType, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                ],
              ),
              IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
            ],
          ),
          const SizedBox(height: 10),

          // Bus Route Real Fleet Photo Gallery (busrepository.github.io/busrepo)
          BusPhotoGallery(
            routeNo: widget.routeNo,
            isAc: isAc,
            category: widget.busType,
            height: 195,
          ),
          const SizedBox(height: 14),

          // Specifications Table
          const Text('ROUTE SPECIFICATIONS', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 11, color: Color(0xFF546E7A), letterSpacing: 0.5)),
          const SizedBox(height: 8),
          _buildInfoRow('Terminal Route', '${route['origin'] ?? ""} ➔ ${route['destination'] ?? ""}'),
          _buildInfoRow('Operating Hours', '05:30 AM - 10:15 PM (Daily)'),
          _buildInfoRow('Average Frequency', 'Every 8 - 12 mins'),
          _buildInfoRow('Total Distance', '~$estKm km ($stopsCount Stops)'),
          _buildInfoRow('Estimated Fare Slab', isAc ? '₹20 - ₹45' : '₹10 - ₹25 (Official WB Govt)'),
          const SizedBox(height: 14),

          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: SettingsService().currentTheme.primary, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
              onPressed: () => Navigator.pop(context),
              child: const Text('DONE', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: 12, color: Colors.grey[600])),
          Text(value, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeStops = _isReversed ? _stops.reversed.toList() : _stops;
    final stopsBetween = (_toIdx - _fromIdx).abs();
    final estMinutes = (stopsBetween * 3.5).round();
    final estKm = (stopsBetween * 1.3).toStringAsFixed(1);

    final originTitle = activeStops.isNotEmpty ? activeStops.first['stop_name'] : widget.initialFrom;
    final destTitle = activeStops.isNotEmpty ? activeStops.last['stop_name'] : widget.initialTo;

    final theme = SettingsService().currentTheme;

    return Scaffold(
      backgroundColor: const Color(0xFFF4F6F9),
      appBar: AppBar(
        backgroundColor: theme.primary,
        elevation: 2,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    widget.routeNo,
                    style: TextStyle(
                      color: theme.primary,
                      fontWeight: FontWeight.w900,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.busType,
                    style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w500),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              '$originTitle ➔ $destTitle',
              style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold),
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(_isMapView ? Icons.format_list_bulleted : Icons.map_outlined, color: Colors.white),
            tooltip: _isMapView ? 'Timeline View' : 'Map View',
            onPressed: () => setState(() => _isMapView = !_isMapView),
          ),
          IconButton(
            icon: const Icon(Icons.swap_vert, color: Colors.white),
            tooltip: 'Reverse Direction',
            onPressed: () {
              setState(() {
                _isReversed = !_isReversed;
                final temp = _fromIdx;
                _fromIdx = _toIdx;
                _toIdx = temp;
                _nearestStopIdx = null;
              });
              if (_isInsideBus) {
                _syncLocationAndNotification();
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.info_outline, color: Colors.white),
            tooltip: 'Bus Specs & Photo',
            onPressed: _showBusInfoModal,
          ),
        ],
      ),
      body: Column(
        children: [
          // Live Status Banner
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: _isInsideBus
                ? const Color(0xFF1B5E20)
                : _liveBuses.isNotEmpty
                    ? const Color(0xFFDCFCE7)
                    : const Color(0xFFE0F2F1),
            child: Row(
              children: [
                Icon(
                  _isInsideBus
                      ? Icons.sensors
                      : _liveBuses.isNotEmpty
                          ? Icons.radar
                          : Icons.check_circle,
                  color: _isInsideBus
                      ? Colors.white
                      : _liveBuses.isNotEmpty
                          ? const Color(0xFF15803D)
                          : const Color(0xFF00796B),
                  size: 16,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _isInsideBus
                        ? '🟢 LIVE TRACKING: Snapped to ${_nearestStopIdx != null && _nearestStopIdx! < activeStops.length ? activeStops[_nearestStopIdx!]['stop_name'] : "Route"} • Speed: ${_currentSpeed.toStringAsFixed(0)} km/h'
                        : _liveBuses.isNotEmpty
                            ? '${_liveBuses.length} Live Bus${_liveBuses.length > 1 ? "es" : ""} tracked via Commuter GPS'
                            : 'Kolkata Transit Regular Service • Runs Daily',
                    style: TextStyle(
                      color: _isInsideBus
                          ? Colors.white
                          : _liveBuses.isNotEmpty
                              ? const Color(0xFF14532D)
                              : const Color(0xFF004D40),
                      fontWeight: FontWeight.w800,
                      fontSize: 11,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_isInsideBus)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.white.withAlpha(50),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      'NOTIFICATION ACTIVE',
                      style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold),
                    ),
                  ),
              ],
            ),
          ),

          // Journey Summary Metrics Bar
          Container(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(bottom: BorderSide(color: Colors.grey.shade300)),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildMetric('$stopsBetween', 'Stops Between'),
                _buildMetric('~$estMinutes m', 'Est. Time'),
                _buildMetric('~$estKm km', 'Est. Distance'),
                _buildMetric(widget.busType.toLowerCase().contains('ac') ? '₹20-₹45' : '₹10-₹25', 'WB Govt Fare'),
              ],
            ),
          ),

          // Main Content: Rail Track Timeline or OpenStreetMap
          Expanded(
            child: _isLoading
                ? Center(child: CircularProgressIndicator(color: theme.primary))
                : _error.isNotEmpty
                    ? Center(child: Text(_error))
                    : _isMapView
                        ? _buildInteractiveMapView(activeStops)
                        : _buildTimelineView(activeStops),
          ),
        ],
      ),

      // WHERE IS MY TRAIN STYLE "INSIDE THE BUS?" BOTTOM BAR
      bottomNavigationBar: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.white,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withAlpha(20),
              blurRadius: 8,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        child: SafeArea(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              gradient: _isInsideBus
                  ? LinearGradient(colors: [theme.secondary, theme.primary])
                  : LinearGradient(colors: [Colors.grey.shade50, Colors.grey.shade100]),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: _isInsideBus ? theme.primary : Colors.grey.shade300,
                width: 1.5,
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: _isInsideBus ? Colors.white.withAlpha(50) : theme.lightBg,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.directions_bus_rounded,
                    color: _isInsideBus ? Colors.white : theme.primary,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            'Inside the bus?',
                            style: TextStyle(
                              color: _isInsideBus ? Colors.white : Colors.black87,
                              fontWeight: FontWeight.w900,
                              fontSize: 14,
                            ),
                          ),
                          if (_isInsideBus) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFF4CAF50),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Text(
                                'LIVE ON',
                                style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.bold),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _isInsideBus
                            ? _insideBusSubtext
                            : 'Show live stop, speed & arrival notification',
                        style: TextStyle(
                          color: _isInsideBus ? Colors.white70 : Colors.grey.shade600,
                          fontSize: 11,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Transform.scale(
                  scale: 0.9,
                  child: Switch(
                    value: _isInsideBus,
                    onChanged: (val) => _toggleInsideBus(val),
                    activeThumbColor: Colors.white,
                    activeTrackColor: const Color(0xFF26A69A),
                    inactiveThumbColor: Colors.grey.shade400,
                    inactiveTrackColor: Colors.grey.shade200,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Vertical Rail Track Timeline View (Where Is My Train style)
  Widget _buildTimelineView(List<dynamic> activeStops) {
    return ListView.builder(
      controller: _scrollController,
      itemCount: activeStops.length,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemBuilder: (context, idx) {
        final stn = activeStops[idx];
        final isStart = idx == _fromIdx;
        final isEnd = idx == _toIdx;
        final inJourney = idx >= min(_fromIdx, _toIdx) && idx <= max(_fromIdx, _toIdx);

        // Does the user's bus or crowdsourced bus sit at this stop?
        final isUserBusHere = _isInsideBus && _nearestStopIdx == idx;

        final hasOtherBus = _liveBuses.any((b) {
          final bLat = (b['lat'] as num).toDouble();
          final bLng = (b['lng'] as num).toDouble();
          final stopCoord = KolkataGeo.resolveCoordinate(stn['stop_name'] ?? '', idx, activeStops.length);
          return (bLat - stopCoord.latitude).abs() < 0.007 && (bLng - stopCoord.longitude).abs() < 0.007;
        });

        return InkWell(
          onTap: () {
            setState(() {
              if (idx < _fromIdx) {
                _fromIdx = idx;
              } else {
                _toIdx = idx;
              }
            });
          },
          child: Container(
            color: isUserBusHere ? const Color(0xFFE0F2F1).withAlpha(120) : Colors.transparent,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Left Distance & Timing label (high-contrast & theme-matched)
                SizedBox(
                  width: 56,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                    decoration: BoxDecoration(
                      color: isUserBusHere
                          ? theme.primary.withAlpha(28)
                          : inJourney
                              ? theme.lightBg
                              : const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(
                        color: inJourney ? theme.badgeBg : const Color(0xFFE2E8F0),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '${(idx * 1.3).toStringAsFixed(1)} km',
                          style: TextStyle(
                            color: inJourney || isUserBusHere ? theme.primary : const Color(0xFF334155),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          '+${(idx * 3 + 5)} min',
                          style: TextStyle(
                            color: inJourney || isUserBusHere ? theme.secondary : const Color(0xFF475569),
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // Center continuous rail track spine
                SizedBox(
                  width: 38,
                  height: isUserBusHere ? 68 : 52,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      // Vertical track line
                      Positioned(
                        top: idx == 0 ? 26 : 0,
                        bottom: idx == activeStops.length - 1 ? 26 : 0,
                        child: Container(
                          width: inJourney ? 4 : 2,
                          color: inJourney ? theme.primary : Colors.grey[300],
                        ),
                      ),
                      // Stop node dot
                      Container(
                        width: isStart || isEnd ? 14 : 10,
                        height: isStart || isEnd ? 14 : 10,
                        decoration: BoxDecoration(
                          color: isStart
                              ? const Color(0xFF2E7D32)
                              : isEnd
                                  ? const Color(0xFFD32F2F)
                                  : inJourney
                                      ? theme.primary
                                      : Colors.white,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: inJourney ? theme.primary : Colors.grey[400]!,
                            width: 2,
                          ),
                        ),
                      ),
                      // Glowing Bus Marker on the Track if user is in bus
                      if (isUserBusHere)
                        Positioned(
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: theme.primary,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: theme.primary.withAlpha(150),
                                  blurRadius: 10,
                                  spreadRadius: 2,
                                ),
                              ],
                            ),
                            child: const Icon(Icons.directions_bus, size: 16, color: Colors.white),
                          ),
                        ),
                    ],
                  ),
                ),

                // Right stop details & WIMT Bus Marker
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              stn['stop_name'] ?? '',
                              style: TextStyle(
                                fontSize: isUserBusHere ? 14 : 13,
                                fontWeight: (inJourney || isUserBusHere) ? FontWeight.w800 : FontWeight.w500,
                                color: isUserBusHere
                                    ? const Color(0xFF004D40)
                                    : inJourney
                                        ? Colors.black87
                                        : Colors.grey[600],
                              ),
                            ),
                          ),
                          if (isStart)
                            const Chip(
                              label: Text('BOARDING', style: TextStyle(fontSize: 8, color: Colors.white, fontWeight: FontWeight.bold)),
                              backgroundColor: Color(0xFF2E7D32),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                            ),
                          if (isEnd)
                            const Chip(
                              label: Text('DESTINATION', style: TextStyle(fontSize: 8, color: Colors.white, fontWeight: FontWeight.bold)),
                              backgroundColor: Color(0xFFD32F2F),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                            ),
                        ],
                      ),

                      // WIMT "YOU ARE HERE" Prominent Bus Marker
                      if (isUserBusHere) ...[
                        const SizedBox(height: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFF004D40),
                            borderRadius: BorderRadius.circular(6),
                            boxShadow: const [
                              BoxShadow(color: Colors.black26, blurRadius: 4, offset: Offset(0, 1)),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.navigation, size: 12, color: Color(0xFF80CBC4)),
                              const SizedBox(width: 4),
                              Text(
                                'YOU ARE HERE • ${_currentSpeed.toStringAsFixed(0)} km/h',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w900,
                                  fontSize: 10,
                                  letterSpacing: 0.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],

                      // Other commuters' live bus mark
                      if (!isUserBusHere && hasOtherBus) ...[
                        const SizedBox(height: 2),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: const Color(0xFF86EFAC)),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.directions_bus, size: 10, color: Color(0xFF15803D)),
                              SizedBox(width: 3),
                              Text('LIVE COMMUTER BUS', style: TextStyle(fontSize: 8, fontWeight: FontWeight.w900, color: Color(0xFF14532D))),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Google Maps Interactive Route Map View
  Widget _buildInteractiveMapView(List<dynamic> activeStops) {
    if (activeStops.isEmpty) {
      return const Center(child: Text('No stop coordinates available'));
    }

    final stopPoints = KolkataGeo.resolveRouteCoordinates(activeStops);
    final prePoly = RoutePolylineService().getBusPolyline(
      (_routeData?['id'] as num?)?.toInt() ?? widget.routeId,
      reversed: _isReversed,
    );
    final roadPoints = (prePoly != null && prePoly.length >= 2) ? prePoly : stopPoints;

    final startPt = stopPoints.isNotEmpty ? stopPoints[_fromIdx < stopPoints.length ? _fromIdx : 0] : const LatLng(22.5850, 88.3426);
    final endPt = stopPoints.isNotEmpty ? stopPoints[_toIdx < stopPoints.length ? _toIdx : stopPoints.length - 1] : const LatLng(22.5804, 88.4378);
    final center = gmaps.LatLng((startPt.latitude + endPt.latitude) / 2, (startPt.longitude + endPt.longitude) / 2);

    final gRoadPts = roadPoints.map((p) => gmaps.LatLng(p.latitude, p.longitude)).toList();

    final polylines = <gmaps.Polyline>{
      gmaps.Polyline(
        polylineId: const gmaps.PolylineId('bus_casing'),
        points: gRoadPts,
        width: 8,
        color: theme.secondary.withAlpha(140),
      ),
      gmaps.Polyline(
        polylineId: const gmaps.PolylineId('bus_route'),
        points: gRoadPts,
        width: 5,
        color: theme.primary,
      ),
    };

    final markers = <gmaps.Marker>{};
    for (int i = 0; i < stopPoints.length; i++) {
      if (i == _fromIdx || i == _toIdx) continue;
      if (i % 3 != 0 && i != 0 && i != stopPoints.length - 1) continue;
      final name = activeStops[i]['stop_name']?.toString() ?? 'Stop #${i + 1}';
      markers.add(
        gmaps.Marker(
          markerId: gmaps.MarkerId('stop_$i'),
          position: gmaps.LatLng(stopPoints[i].latitude, stopPoints[i].longitude),
          icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(gmaps.BitmapDescriptor.hueAzure),
          infoWindow: gmaps.InfoWindow(title: name, snippet: 'Stop #${i + 1}'),
        ),
      );
    }

    markers.add(
      gmaps.Marker(
        markerId: const gmaps.MarkerId('boarding'),
        position: gmaps.LatLng(startPt.latitude, startPt.longitude),
        icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(gmaps.BitmapDescriptor.hueGreen),
        infoWindow: gmaps.InfoWindow(
          title: activeStops.isNotEmpty ? activeStops[_fromIdx]['stop_name'] : 'Boarding',
          snippet: 'Boarding Stop',
        ),
      ),
    );

    markers.add(
      gmaps.Marker(
        markerId: const gmaps.MarkerId('destination'),
        position: gmaps.LatLng(endPt.latitude, endPt.longitude),
        icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(gmaps.BitmapDescriptor.hueRed),
        infoWindow: gmaps.InfoWindow(
          title: activeStops.isNotEmpty ? activeStops[_toIdx]['stop_name'] : 'Destination',
          snippet: 'Destination Stop',
        ),
      ),
    );

    if (_isInsideBus && _nearestStopIdx != null && _nearestStopIdx! < stopPoints.length) {
      final mePt = stopPoints[_nearestStopIdx!];
      markers.add(
        gmaps.Marker(
          markerId: const gmaps.MarkerId('inside_bus_me'),
          position: gmaps.LatLng(mePt.latitude, mePt.longitude),
          icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(gmaps.BitmapDescriptor.hueOrange),
          infoWindow: gmaps.InfoWindow(
            title: 'YOU ARE HERE • ${_currentSpeed.toStringAsFixed(0)} km/h',
            snippet: activeStops[_nearestStopIdx!]['stop_name']?.toString() ?? '',
          ),
        ),
      );
    }

    for (int bIdx = 0; bIdx < _liveBuses.length; bIdx++) {
      final bus = _liveBuses[bIdx];
      markers.add(
        gmaps.Marker(
          markerId: gmaps.MarkerId('live_bus_$bIdx'),
          position: gmaps.LatLng((bus['lat'] as num).toDouble(), (bus['lng'] as num).toDouble()),
          icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(gmaps.BitmapDescriptor.hueViolet),
          infoWindow: gmaps.InfoWindow(
            title: 'Bus ${bus['route_no']} • ${bus['speed_kmh']} km/h',
            snippet: 'Live commuter report',
          ),
        ),
      );
    }

    return Stack(
      children: [
        gmaps.GoogleMap(
          initialCameraPosition: gmaps.CameraPosition(target: center, zoom: 12.2),
          onMapCreated: (controller) => _gMapController = controller,
          polylines: polylines,
          markers: markers,
          myLocationEnabled: _isInsideBus,
          myLocationButtonEnabled: false,
          zoomControlsEnabled: false,
          mapToolbarEnabled: true,
        ),

        // Zoom Controls
        Positioned(
          right: 12,
          bottom: 24,
          child: Column(
            children: [
              FloatingActionButton.small(
                heroTag: 'map_zoom_in',
                backgroundColor: Colors.white,
                onPressed: () => _gMapController?.animateCamera(gmaps.CameraUpdate.zoomIn()),
                child: Icon(Icons.add, color: theme.primary),
              ),
              const SizedBox(height: 6),
              FloatingActionButton.small(
                heroTag: 'map_zoom_out',
                backgroundColor: Colors.white,
                onPressed: () => _gMapController?.animateCamera(gmaps.CameraUpdate.zoomOut()),
                child: Icon(Icons.remove, color: theme.primary),
              ),
              const SizedBox(height: 6),
              FloatingActionButton.small(
                heroTag: 'map_recenter',
                backgroundColor: Colors.white,
                onPressed: () => _gMapController?.animateCamera(
                  gmaps.CameraUpdate.newLatLngZoom(center, 12.2),
                ),
                child: Icon(Icons.my_location, color: theme.primary),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMetric(String value, String label) {
    final theme = SettingsService().currentTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: theme.lightBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.badgeBg),
      ),
      child: Column(
        children: [
          Text(value, style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14, color: theme.primary)),
          Text(label, style: TextStyle(fontSize: 10, color: theme.secondary, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }
}

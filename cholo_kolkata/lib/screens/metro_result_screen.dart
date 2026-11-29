import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import '../models/models.dart';
import '../services/external_app_launcher.dart';
import '../services/kolkata_geo.dart';
import '../services/settings_service.dart';

class MetroResultScreen extends StatefulWidget {
  final MetroPlan plan;

  const MetroResultScreen({super.key, required this.plan});

  @override
  State<MetroResultScreen> createState() => _MetroResultScreenState();
}

class _MetroResultScreenState extends State<MetroResultScreen> {
  bool _expandLeg1 = false;
  bool _expandLeg2 = false;
  bool _expandDirect = false;
  bool _isMapView = false;
  gmaps.GoogleMapController? _gMapController;

  Color _hexToColor(String? hex) {
    if (hex == null || hex.isEmpty) return const Color(0xFF00897B);
    hex = hex.replaceAll('#', '');
    if (hex.length == 6) hex = 'FF$hex';
    return Color(int.tryParse(hex, radix: 16) ?? 0xFF00897B);
  }

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final isInterchange = plan.type == 'INTERCHANGE';

    return Scaffold(
      backgroundColor: const Color(0xFFF1F5F9),
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Metro Route & Fare',
              style: TextStyle(fontWeight: FontWeight.w900, fontSize: 17, color: Colors.white),
            ),
            Text(
              '${plan.fromStation} ➔ ${plan.toStation}',
              style: TextStyle(fontSize: 12, color: SettingsService().currentTheme.lightBg),
            ),
          ],
        ),
        backgroundColor: SettingsService().currentTheme.primary,
        elevation: 0,
        iconTheme: const IconThemeData(color: Colors.white),
        actions: [
          TextButton.icon(
            onPressed: () => setState(() => _isMapView = !_isMapView),
            icon: Icon(_isMapView ? Icons.view_list : Icons.map, color: Colors.white, size: 18),
            label: Text(
              _isMapView ? 'TIMELINE' : 'MAP VIEW',
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 11),
            ),
          ),
        ],
      ),
      body: _isMapView
          ? _buildMetroGoogleMapView(plan)
          : SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. TOP SUMMARY CARD
            Card(
              elevation: 2,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              color: Colors.white,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: isInterchange ? const Color(0xFFFFF3E0) : const Color(0xFFE0F2F1),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: isInterchange ? const Color(0xFFFFB74D) : const Color(0xFF80CBC4),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                isInterchange ? Icons.alt_route : Icons.straight,
                                size: 14,
                                color: isInterchange ? const Color(0xFFE65100) : const Color(0xFF00796B),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                isInterchange ? '1 LINE INTERCHANGE' : 'DIRECT TRAIN (NO CHANGE)',
                                style: TextStyle(
                                  fontWeight: FontWeight.w900,
                                  fontSize: 11,
                                  color: isInterchange ? const Color(0xFFE65100) : const Color(0xFF00796B),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xFFE8F5E9),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFFA5D6A7)),
                          ),
                          child: Row(
                            children: [
                              Text(
                                plan.fareText,
                                style: const TextStyle(color: Color(0xFF1B5E20), fontWeight: FontWeight.w900, fontSize: 20),
                              ),
                              const SizedBox(width: 4),
                              const Text('FARE', style: TextStyle(color: Color(0xFF2E7D32), fontSize: 10, fontWeight: FontWeight.bold)),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _buildStatItem(Icons.timer_outlined, '${plan.durationMins} mins', 'DURATION'),
                        Container(width: 1, height: 30, color: Colors.grey[200]),
                        _buildStatItem(Icons.apartment, '${plan.stationsCount} Stations', 'TOTAL STOPS'),
                        Container(width: 1, height: 30, color: Colors.grey[200]),
                        _buildStatItem(Icons.straighten, '${plan.distanceKm} km', 'DISTANCE'),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // 2. DETAILED ROUTE & INTERCHANGE STATIONS
            if (isInterchange) ...[
              // --- LEG 1 ---
              _buildCorridorHeader(
                corridorName: plan.leg1LineName ?? 'Line 1',
                lineColor: _hexToColor(plan.leg1LineColor ?? '#1976D2'),
                instruction: 'Board at ${plan.fromStation} towards ${plan.interchangeStation ?? "Transfer"}',
                badgeText: 'LEG 1',
              ),
              const SizedBox(height: 8),
              _buildStationsTimeline(
                stations: plan.leg1Stations.isNotEmpty ? plan.leg1Stations : plan.stations,
                lineColor: _hexToColor(plan.leg1LineColor ?? '#1976D2'),
                isExpanded: _expandLeg1,
                onToggleExpand: () => setState(() => _expandLeg1 = !_expandLeg1),
              ),
              const SizedBox(height: 14),

              // --- INTERCHANGE TRANSFER CARD (Clear Line-to-Line Switch Visual) ---
              Builder(builder: (_) {
                final l1Color = _hexToColor(plan.leg1LineColor ?? '#1976D2');
                final l2Color = _hexToColor(plan.leg2LineColor ?? '#2E7D32');
                final l1Short = (plan.leg1LineName ?? 'Line 1').split('(').first.trim();
                final l2Short = (plan.leg2LineName ?? 'Line 2').split('(').first.trim();
                final stationLabel = plan.interchangeStation ?? 'Esplanade';

                return Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF8E1),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFFFB300), width: 1.5),
                    boxShadow: [
                      BoxShadow(color: Colors.amber.withValues(alpha: 0.14), blurRadius: 6, offset: const Offset(0, 3)),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(7),
                            decoration: const BoxDecoration(
                              color: Color(0xFFE65100),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.transfer_within_a_station, color: Colors.white, size: 18),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'CHANGE METRO LINE AT ${stationLabel.toUpperCase()}',
                              style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: Color(0xFFE65100)),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                            decoration: BoxDecoration(color: l1Color, borderRadius: BorderRadius.circular(6)),
                            child: Text(
                              l1Short,
                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 11.5),
                            ),
                          ),
                          const Icon(Icons.arrow_forward_rounded, size: 18, color: Color(0xFFE65100)),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: const Color(0xFFFFB300)),
                            ),
                            child: Text(
                              'Switch at $stationLabel',
                              style: const TextStyle(color: Color(0xFFBF360C), fontWeight: FontWeight.w800, fontSize: 11),
                            ),
                          ),
                          const Icon(Icons.arrow_forward_rounded, size: 18, color: Color(0xFFE65100)),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                            decoration: BoxDecoration(color: l2Color, borderRadius: BorderRadius.circular(6)),
                            child: Text(
                              l2Short,
                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 11.5),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Get down from $l1Short at $stationLabel and board $l2Short towards ${plan.toStation} (2–3 mins subway walk).',
                        style: const TextStyle(fontSize: 12, color: Color(0xFF334155), fontWeight: FontWeight.w600, height: 1.35),
                      ),
                    ],
                  ),
                );
              }),
              const SizedBox(height: 14),

              // --- LEG 2 ---
              _buildCorridorHeader(
                corridorName: plan.leg2LineName ?? 'Line 2',
                lineColor: _hexToColor(plan.leg2LineColor ?? '#2E7D32'),
                instruction: 'Board train at ${plan.interchangeStation ?? "Transfer"} towards ${plan.toStation}',
                badgeText: 'LEG 2',
              ),
              const SizedBox(height: 8),
              _buildStationsTimeline(
                stations: plan.leg2Stations.isNotEmpty ? plan.leg2Stations : [],
                lineColor: _hexToColor(plan.leg2LineColor ?? '#2E7D32'),
                isExpanded: _expandLeg2,
                onToggleExpand: () => setState(() => _expandLeg2 = !_expandLeg2),
              ),
            ] else ...[
              // --- DIRECT SINGLE-LINE ROUTE ---
              _buildCorridorHeader(
                corridorName: plan.lineName ?? 'Direct Metro Corridor',
                lineColor: _hexToColor(plan.lineColor ?? '#00897B'),
                instruction: 'Direct train on ${plan.lineName}. No interchange needed.',
                badgeText: 'DIRECT',
              ),
              const SizedBox(height: 8),
              _buildStationsTimeline(
                stations: plan.stations,
                lineColor: _hexToColor(plan.lineColor ?? '#00897B'),
                isExpanded: _expandDirect,
                onToggleExpand: () => setState(() => _expandDirect = !_expandDirect),
              ),
            ],

            const SizedBox(height: 20),
            // Official Aamar Kolkata Metro Online Ticket Booking Banner
            Card(
              elevation: 2,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: SettingsService().currentTheme.badgeBg),
              ),
              color: Colors.white,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Image.asset(
                            'assets/icons/aamar_kolkata_metro.png',
                            width: 44,
                            height: 44,
                            fit: BoxFit.cover,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Book Metro Ticket Directly Online',
                                style: TextStyle(
                                  fontWeight: FontWeight.w900,
                                  fontSize: 14,
                                  color: SettingsService().currentTheme.primary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              const Text(
                                'Skip ticket queues — book QR tickets via the official Aamar Kolkata Metro app.',
                                style: TextStyle(fontSize: 11.5, color: Color(0xFF475569), height: 1.3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: () => ExternalAppLauncher.openAamarKolkataMetro(),
                        icon: const Icon(Icons.qr_code_2, color: Colors.white, size: 18),
                        label: const Text(
                          'Open Aamar Kolkata Metro App',
                          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: SettingsService().currentTheme.primary,
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatItem(IconData icon, String val, String label) {
    return Column(
      children: [
        Icon(icon, size: 18, color: SettingsService().currentTheme.primary),
        const SizedBox(height: 4),
        Text(val, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: Color(0xFF1E293B))),
        Text(label, style: const TextStyle(fontSize: 9, fontWeight: FontWeight.bold, color: Colors.grey)),
      ],
    );
  }

  Widget _buildCorridorHeader({
    required String corridorName,
    required Color lineColor,
    required String instruction,
    required String badgeText,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: lineColor, width: 6)),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 4)],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(color: lineColor, borderRadius: BorderRadius.circular(4)),
                child: Text(badgeText, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 10)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  corridorName,
                  style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14, color: lineColor),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(instruction, style: const TextStyle(fontSize: 12, color: Color(0xFF475569), fontWeight: FontWeight.w500)),
        ],
      ),
    );
  }

  Widget _buildStationsTimeline({
    required List<MetroStation> stations,
    required Color lineColor,
    required bool isExpanded,
    required VoidCallback onToggleExpand,
  }) {
    if (stations.isEmpty) return const SizedBox.shrink();

    final first = stations.first;
    final last = stations.last;
    final intermediate = stations.length > 2 ? stations.sublist(1, stations.length - 1) : <MetroStation>[];

    return Card(
      elevation: 1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      color: Colors.white,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        child: Column(
          children: [
            // Boarding Station
            _buildStationRow(first, lineColor, isStart: true),

            // Intermediate Stations Dropdown/Collapsible
            if (intermediate.isNotEmpty) ...[
              InkWell(
                onTap: onToggleExpand,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 22),
                  child: Row(
                    children: [
                      Container(width: 2, height: 24, color: lineColor.withOpacity(0.4)),
                      const SizedBox(width: 14),
                      Text(
                        isExpanded ? 'Hide ${intermediate.length} intermediate stops' : '${intermediate.length} stops between (Tap to view)',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: lineColor),
                      ),
                      Icon(isExpanded ? Icons.expand_less : Icons.expand_more, size: 16, color: lineColor),
                    ],
                  ),
                ),
              ),
              if (isExpanded)
                ...intermediate.map((s) => _buildStationRow(s, lineColor, isIntermediate: true)),
            ],

            // Alight / Terminal Station
            if (stations.length > 1)
              _buildStationRow(last, lineColor, isEnd: true),
          ],
        ),
      ),
    );
  }

  Widget _buildStationRow(MetroStation s, Color lineColor, {bool isStart = false, bool isEnd = false, bool isIntermediate = false}) {
    final bn = s.stationBengali != null ? ' (${s.stationBengali})' : '';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Column(
            children: [
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: isStart || isEnd ? lineColor : Colors.white,
                  shape: BoxShape.circle,
                  border: Border.all(color: lineColor, width: 2.5),
                ),
              ),
            ],
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${s.stationName}$bn',
                        style: TextStyle(
                          fontWeight: isStart || isEnd ? FontWeight.w900 : FontWeight.w600,
                          fontSize: isStart || isEnd ? 13 : 12,
                          color: isStart || isEnd ? const Color(0xFF0F172A) : const Color(0xFF475569),
                        ),
                      ),
                    ),
                    if (isStart)
                      _buildTag('BOARD', lineColor),
                    if (isEnd)
                      _buildTag('ALIGHT', Colors.red[700]!),
                  ],
                ),
                if (s.interchangeInfo != null && s.interchangeInfo!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      s.interchangeInfo!,
                      style: const TextStyle(fontSize: 10, color: Colors.grey, fontStyle: FontStyle.italic),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetroGoogleMapView(MetroPlan plan) {
    final isInterchange = plan.type == 'INTERCHANGE';
    final leg1Raw = (isInterchange && plan.leg1Stations.isNotEmpty)
        ? plan.leg1Stations
        : plan.stations;
    final leg2Raw = (isInterchange && plan.leg2Stations.isNotEmpty)
        ? plan.leg2Stations
        : <MetroStation>[];

    final leg1Pts = KolkataGeo.resolveRouteCoordinates(
      leg1Raw.map((s) => {'stop_name': s.stationName}).toList(),
    ).map((p) => gmaps.LatLng(p.latitude, p.longitude)).toList();

    final leg2Pts = leg2Raw.isNotEmpty
        ? KolkataGeo.resolveRouteCoordinates(
            leg2Raw.map((s) => {'stop_name': s.stationName}).toList(),
          ).map((p) => gmaps.LatLng(p.latitude, p.longitude)).toList()
        : <gmaps.LatLng>[];

    final allPts = [...leg1Pts, ...leg2Pts];
    if (allPts.isEmpty) {
      return const Center(child: Text('No station coordinates available.'));
    }

    final c1 = _hexToColor(isInterchange ? (plan.leg1LineColor ?? '#1976D2') : (plan.lineColor ?? '#00897B'));
    final c2 = _hexToColor(plan.leg2LineColor ?? '#2E7D32');
    final center = allPts[allPts.length ~/ 2];

    final polylines = <gmaps.Polyline>{
      if (leg1Pts.length >= 2)
        gmaps.Polyline(
          polylineId: const gmaps.PolylineId('metro_leg1'),
          points: leg1Pts,
          color: c1,
          width: 6,
        ),
      if (leg2Pts.length >= 2)
        gmaps.Polyline(
          polylineId: const gmaps.PolylineId('metro_leg2'),
          points: leg2Pts,
          color: c2,
          width: 6,
        ),
    };

    final markers = <gmaps.Marker>{};
    for (int i = 0; i < leg1Pts.length; i++) {
      final isFirst = i == 0;
      final isXfer = isInterchange && i == leg1Pts.length - 1;
      markers.add(
        gmaps.Marker(
          markerId: gmaps.MarkerId('m1_$i'),
          position: leg1Pts[i],
          icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(
            isFirst
                ? gmaps.BitmapDescriptor.hueGreen
                : isXfer
                    ? gmaps.BitmapDescriptor.hueOrange
                    : (!isInterchange && i == leg1Pts.length - 1)
                        ? gmaps.BitmapDescriptor.hueRed
                        : gmaps.BitmapDescriptor.hueAzure,
          ),
          infoWindow: gmaps.InfoWindow(
            title: leg1Raw[i].stationName,
            snippet: isFirst ? 'Board here' : (isXfer ? 'Switch Metro Line here' : 'Metro Station'),
          ),
        ),
      );
    }
    for (int i = 0; i < leg2Pts.length; i++) {
      final isLast = i == leg2Pts.length - 1;
      markers.add(
        gmaps.Marker(
          markerId: gmaps.MarkerId('m2_$i'),
          position: leg2Pts[i],
          icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(
            isLast
                ? gmaps.BitmapDescriptor.hueRed
                : i == 0
                    ? gmaps.BitmapDescriptor.hueOrange
                    : gmaps.BitmapDescriptor.hueAzure,
          ),
          infoWindow: gmaps.InfoWindow(
            title: leg2Raw[i].stationName,
            snippet: isLast ? 'Alight here' : 'Leg 2 Station',
          ),
        ),
      );
    }

    return Stack(
      children: [
        gmaps.GoogleMap(
          initialCameraPosition: gmaps.CameraPosition(target: center, zoom: 12.2),
          onMapCreated: (c) => _gMapController = c,
          polylines: polylines,
          markers: markers,
          zoomControlsEnabled: false,
          mapToolbarEnabled: true,
        ),
        Positioned(
          right: 12,
          bottom: 20,
          child: Column(
            children: [
              FloatingActionButton.small(
                heroTag: 'metro_zoom_in',
                backgroundColor: Colors.white,
                onPressed: () => _gMapController?.animateCamera(gmaps.CameraUpdate.zoomIn()),
                child: Icon(Icons.add, color: c1),
              ),
              const SizedBox(height: 6),
              FloatingActionButton.small(
                heroTag: 'metro_zoom_out',
                backgroundColor: Colors.white,
                onPressed: () => _gMapController?.animateCamera(gmaps.CameraUpdate.zoomOut()),
                child: Icon(Icons.remove, color: c1),
              ),
              const SizedBox(height: 6),
              FloatingActionButton.small(
                heroTag: 'metro_recenter',
                backgroundColor: Colors.white,
                onPressed: () => _gMapController?.animateCamera(gmaps.CameraUpdate.newLatLngZoom(center, 12.2)),
                child: Icon(Icons.my_location, color: c1),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTag(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
      child: Text(text, style: TextStyle(color: color, fontWeight: FontWeight.bold, fontSize: 9)),
    );
  }
}


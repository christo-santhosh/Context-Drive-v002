import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../models/hazard_record.dart';
import '../../models/road_hazard.dart';
import '../../services/route_recommendation_service.dart';
import 'road_hazard_painter.dart';

/// Interactive route-comparison map built on the app's existing `flutter_map`
/// dependency. Renders alternative polylines, highlights recommended/selected
/// routes, and displays matched real road hazards along the selected path.
class TripRouteMapView extends StatefulWidget {
  const TripRouteMapView({
    super.key,
    required this.origin,
    required this.destination,
    required this.plans,
    required this.selectedRouteId,
    required this.onSelectRoute,
    this.enableNetworkTiles = true,
  });

  final LatLng origin;
  final LatLng destination;
  final List<TripRoutePlan> plans;
  final String selectedRouteId;
  final ValueChanged<String> onSelectRoute;
  final bool enableNetworkTiles;

  @override
  State<TripRouteMapView> createState() => _TripRouteMapViewState();
}

class _TripRouteMapViewState extends State<TripRouteMapView> {
  final MapController _mapController = MapController();

  LatLngBounds _computeBounds() {
    final pts = <LatLng>[widget.origin, widget.destination];
    for (final p in widget.plans) {
      pts.addAll(p.route.geometry);
    }
    var minLat = pts.first.latitude;
    var maxLat = pts.first.latitude;
    var minLon = pts.first.longitude;
    var maxLon = pts.first.longitude;
    for (final pt in pts) {
      if (pt.latitude < minLat) minLat = pt.latitude;
      if (pt.latitude > maxLat) maxLat = pt.latitude;
      if (pt.longitude < minLon) minLon = pt.longitude;
      if (pt.longitude > maxLon) maxLon = pt.longitude;
    }
    // Avoid degenerate zero-area bounds when origin == destination
    if ((maxLat - minLat).abs() < 0.002) {
      minLat -= 0.004;
      maxLat += 0.004;
    }
    if ((maxLon - minLon).abs() < 0.002) {
      minLon -= 0.004;
      maxLon += 0.004;
    }
    return LatLngBounds(LatLng(minLat, minLon), LatLng(maxLat, maxLon));
  }

  @override
  Widget build(BuildContext context) {
    final selectedPlan = widget.plans.firstWhere(
      (p) => p.route.routeId == widget.selectedRouteId,
      orElse: () => widget.plans.first,
    );

    // Draw non-selected polylines underneath, selected & recommended on top
    final sortedPlans = [...widget.plans]..sort((a, b) {
        final aSel = a.route.routeId == widget.selectedRouteId ? 2 : (a.isRecommended ? 1 : 0);
        final bSel = b.route.routeId == widget.selectedRouteId ? 2 : (b.isRecommended ? 1 : 0);
        return aSel.compareTo(bSel);
      });

    // Collect distinct hazards from the selected route (avoid visual noise)
    final visibleHazards = <String, HazardRecord>{};
    for (final hit in selectedPlan.matchedHazards) {
      visibleHazards[hit.hazard.dedupKey] = hit.hazard;
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: Stack(
        children: [
          FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              initialCameraFit: CameraFit.bounds(
                bounds: _computeBounds(),
                padding: const EdgeInsets.all(38),
              ),
              interactionOptions: const InteractionOptions(
                flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
              ),
            ),
            children: [
              if (widget.enableNetworkTiles)
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.contextdrive.app',
                )
              else
                const ColoredBox(color: Color(0xFF0E131B)),
              PolylineLayer(
                polylines: sortedPlans.map((plan) {
                  final isSelected = plan.route.routeId == widget.selectedRouteId;
                  final isRec = plan.isRecommended;
                  final color = isRec
                      ? (isSelected ? const Color(0xFF00E676) : const Color(0xAA00E676))
                      : (isSelected ? Colors.cyanAccent : Colors.blueGrey.withValues(alpha: 0.72));
                  return Polyline(
                    points: plan.route.geometry,
                    color: color,
                    strokeWidth: isSelected ? 6.0 : (isRec ? 4.5 : 3.5),
                  );
                }).toList(),
              ),
              MarkerLayer(
                markers: [
                  Marker(
                    point: widget.origin,
                    width: 34,
                    height: 34,
                    child: Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFF0D1B2A),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.greenAccent, width: 2.5),
                      ),
                      child: const Icon(Icons.trip_origin, color: Colors.greenAccent, size: 18),
                    ),
                  ),
                  Marker(
                    point: widget.destination,
                    width: 34,
                    height: 34,
                    child: Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFF0D1B2A),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.cyanAccent, width: 2.5),
                      ),
                      child: const Icon(Icons.flag, color: Colors.cyanAccent, size: 18),
                    ),
                  ),
                  ...visibleHazards.values.map((h) {
                    final isDemo = h.isSimulated || h.origin == HazardOrigin.demo;
                    final color = isDemo
                        ? Colors.purpleAccent
                        : RoadHazardOverlayPainter.colorForHazardClass(h.hazardClass);
                    return Marker(
                      point: LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
                      width: 24,
                      height: 24,
                      child: Tooltip(
                        message: '${isDemo ? "DEMO • " : ""}${h.hazardClass.displayName} (sev ${h.severity})',
                        child: Container(
                          decoration: BoxDecoration(
                            color: isDemo ? const Color(0xEE22112B) : const Color(0xDD141820),
                            shape: BoxShape.circle,
                            border: Border.all(color: color, width: 2),
                          ),
                          child: Icon(
                            isDemo ? Icons.science_outlined : Icons.warning_amber_rounded,
                            color: color,
                            size: 13,
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ],
          ),
          // Quick route selector chips along bottom of map
          if (widget.plans.length > 1)
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: widget.plans.map((plan) {
                    final sel = plan.route.routeId == widget.selectedRouteId;
                    final accent = plan.isRecommended
                        ? const Color(0xFF00E676)
                        : Colors.cyanAccent;
                    return Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () => widget.onSelectRoute(plan.route.routeId),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                            decoration: BoxDecoration(
                              color: sel
                                  ? accent.withValues(alpha: 0.25)
                                  : const Color(0xDD10151E),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: sel ? accent : Colors.white24,
                              ),
                            ),
                            child: Text(
                              '${plan.isRecommended ? "★ " : ""}${plan.route.name} • ${plan.safetyScore.round()}',
                              style: TextStyle(
                                color: sel ? accent : Colors.white,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

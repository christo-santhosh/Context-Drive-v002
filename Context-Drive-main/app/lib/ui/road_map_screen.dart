import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../managers/risk_manager.dart';
import '../models/hazard_record.dart';
import '../models/road_hazard.dart';
import '../services/carla_demo_service.dart';
import '../services/demo_replay_sync_service.dart';
import '../services/gps_service.dart';
import '../services/hazard_proximity_monitor.dart';
import '../services/route_recommendation_service.dart';
import 'widgets/demo_hazard_sheet.dart';
import 'widgets/road_hazard_painter.dart';

enum _MapTapAction {
  setDestination,
  addDemoHazard,
  setSimStart,
  setSimEnd,
  moveSimVehicle,
}

/// Interactive road-hazard map with:
/// - Distinct Physical, Community, and Simulated Demo hazard layers + filters
/// - Two-way Supabase sync (upload physical-only; download bounded community)
/// - Dedicated Demo Mode for manual hazard placement & simulated driver movement
/// - Proximity-based early warnings reusing [RiskAlertService] cooldown logic
/// - Heatmap, observed coverage, offline grid, current-location & route comparison
class RoadMapScreen extends StatefulWidget {
  const RoadMapScreen({
    super.key,
    this.enableNetworkTiles = true,
    this.simRouteProvider,
  });

  final bool enableNetworkTiles;
  final RouteProvider? simRouteProvider;

  @override
  State<RoadMapScreen> createState() => _RoadMapScreenState();
}

class _RoadMapScreenState extends State<RoadMapScreen> {
  final MapController _mapController = MapController();
  late final RouteRecommendationService _routeService;
  late final RouteProvider _simRouteProvider;
  final HazardProximityMonitor _proximityMonitor = HazardProximityMonitor();

  List<HazardRecord> _hazards = const [];
  List<({double lat, double lon, String source, DateTime observedAt})> _coverage =
      const [];
  HazardRecord? _selectedHazard;
  LatLng? _destination;
  LatLng? _currentUserLocation;
  double? _currentUserAccuracyMeters;
  RouteQueryResult? _routeResult;

  bool _isLoadingData = false;
  bool _isLoadingRoutes = false;
  bool _isLocating = false;
  bool _isSyncing = false;
  bool _showHeatmap = true;
  bool _showOsmTiles = true;
  bool _showClassFilters = false;
  bool _loadScheduled = false;

  // Origin & class filters
  bool _showPhysical = true;
  bool _showCommunity = true;
  bool _showDemo = true;
  final Set<RoadHazardClass> _enabledClasses = Set.of(RoadHazardClass.values);

  // Demo Mode & simulated vehicle movement
  bool _demoMode = false;
  _MapTapAction _tapAction = _MapTapAction.setDestination;
  LatLng? _simStart;
  LatLng? _simEnd;
  List<LatLng> _simPolyline = const [];
  LatLng? _simVehicle;
  double? _simHeadingDeg;
  bool _simPlaying = false;
  bool _isResolvingSimRoute = false;
  int _simRouteFetchSeq = 0;
  Timer? _simTimer;
  ProximityHazardAlert? _activeProximityAlert;
  DemoReplaySyncService? _replaySync;
  int _lastSeenReplayRev = -1;

  @override
  void initState() {
    super.initState();
    _routeService = RouteRecommendationService();
    _simRouteProvider = widget.simRouteProvider ?? OsrmRouteProvider();
    _showOsmTiles = widget.enableNetworkTiles;
  }

  @override
  void dispose() {
    _replaySync?.removeListener(_onReplaySyncChanged);
    _simTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loadScheduled) {
      _loadScheduled = true;
      _replaySync = context.read<RiskManager>().demoReplaySync;
      _lastSeenReplayRev = _replaySync!.hazardRevision;
      _replaySync!.addListener(_onReplaySyncChanged);
      _syncLocalStateFromReplay(_replaySync!);
      _refreshStoreData();
    }
  }

  void _syncLocalStateFromReplay(DemoReplaySyncService sync) {
    if (sync.isEnabled) {
      _simVehicle = sync.activeVehiclePosition ?? sync.currentPosition;
      _simHeadingDeg = sync.currentHeadingDeg;
      _simStart = (sync.hasLocalRoute || sync.destinationLocation != null)
          ? sync.startLocation
          : _simStart;
      _simEnd = sync.destinationLocation;
      _simPolyline = sync.routePolyline;
      _activeProximityAlert = sync.activeProximityAlert;
    } else {
      _simVehicle = sync.activeVehiclePosition;
      _simHeadingDeg = sync.currentHeadingDeg;
      _simStart = sync.hasLocalRoute ? sync.startLocation : null;
      _simEnd = sync.destinationLocation;
      _simPolyline = sync.routePolyline;
      _activeProximityAlert = sync.activeProximityAlert;
    }
  }

  void _onReplaySyncChanged() {
    final sync = _replaySync;
    if (sync == null || !mounted) return;
    if (sync.hazardRevision != _lastSeenReplayRev) {
      _lastSeenReplayRev = sync.hazardRevision;
      _refreshStoreData();
    }
    setState(() {
      _syncLocalStateFromReplay(sync);
    });
  }

  List<HazardRecord> get _visibleHazards => _hazards.where((h) {
        if (h.origin == HazardOrigin.physical && !_showPhysical) return false;
        if (h.origin == HazardOrigin.community && !_showCommunity) return false;
        if (h.origin == HazardOrigin.demo && !_showDemo) return false;
        return _enabledClasses.contains(h.hazardClass);
      }).toList();

  Map<HazardOrigin, int> get _originCounts {
    var phys = 0;
    var comm = 0;
    var demo = 0;
    for (final h in _hazards) {
      switch (h.origin) {
        case HazardOrigin.physical:
          phys++;
          break;
        case HazardOrigin.community:
          comm++;
          break;
        case HazardOrigin.demo:
          demo++;
          break;
      }
    }
    return {
      HazardOrigin.physical: phys,
      HazardOrigin.community: comm,
      HazardOrigin.demo: demo,
    };
  }

  Future<void> _refreshStoreData() async {
    if (!mounted) return;
    setState(() => _isLoadingData = true);
    try {
      final rm = context.read<RiskManager>();
      final hazards = await rm.hazardStore.fetchAllHazards();
      final cov = await rm.hazardStore.fetchObservedCoverage();
      if (!mounted) return;
      setState(() {
        _hazards = hazards;
        _coverage = cov;
        if (_selectedHazard != null &&
            !hazards.any((h) => h.dedupKey == _selectedHazard!.dedupKey)) {
          _selectedHazard = null;
        }
      });
      rm.demoReplaySync.setKnownHazards(hazards);
      if (!rm.demoReplaySync.isEnabled && _simVehicle != null) {
        _checkProximity(_simVehicle!, _simHeadingDeg);
      }
    } catch (_) {
      // Persistence may be disabled in desktop test VM
    } finally {
      if (mounted) setState(() => _isLoadingData = false);
    }
  }

  Future<void> _syncCommunity({bool configureIfNeeded = true}) async {
    if (_isSyncing || !mounted) return;
    final rm = context.read<RiskManager>();
    final sync = rm.cloudSyncService;
    if (!sync.isConfigured) {
      if (!configureIfNeeded) return;
      final saved = await showCloudConfigDialog(context, sync);
      if (!saved || !sync.isConfigured || !mounted) return;
    }

    setState(() => _isSyncing = true);
    try {
      final anchor = _currentAnchor(context);
      final result = await sync.syncAll(
        centerLat: anchor.latitude,
        centerLon: anchor.longitude,
        radiusKm: 15.0,
        includeDemoFeed: _demoMode,
        force: true,
      );
      await _refreshStoreData();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result.statusMessage)),
      );
    } finally {
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  LatLng _currentAnchor(BuildContext context) {
    final carla = context.read<CarlaDemoService>();
    final gps = context.read<GpsService>();
    final t = carla.latestTelemetry;
    if (carla.isCarlaActive && t != null) {
      return LatLng(t.latitude, t.longitude);
    }
    final p = gps.lastAcceptedPosition;
    if (p != null) {
      return LatLng(p.latitude, p.longitude);
    }
    if (_currentUserLocation != null) {
      return _currentUserLocation!;
    }
    if (_hazards.isNotEmpty) {
      return LatLng(_hazards.first.estimatedHazardLat, _hazards.first.estimatedHazardLon);
    }
    return const LatLng(12.9716, 77.5946);
  }

  bool _hasValidCoordinate(BuildContext context) {
    final carla = context.read<CarlaDemoService>();
    final gps = context.read<GpsService>();
    final t = carla.latestTelemetry;
    return (carla.isCarlaActive && t?.latitude != null && t?.longitude != null) ||
        gps.lastAcceptedPosition != null ||
        _currentUserLocation != null ||
        _hazards.isNotEmpty;
  }

  Future<void> _goToCurrentLocation() async {
    if (_isLocating || !mounted) return;
    setState(() => _isLocating = true);
    try {
      final carla = context.read<CarlaDemoService>();
      final t = carla.latestTelemetry;
      if (carla.isCarlaActive && t != null) {
        final target = LatLng(t.latitude, t.longitude);
        if (!mounted) return;
        setState(() {
          _currentUserLocation = target;
          _currentUserAccuracyMeters = t.gpsAccuracyM;
        });
        _mapController.move(target, 16.0);
        return;
      }

      final gps = context.read<GpsService>();
      final accepted = gps.lastAcceptedPosition;
      if (accepted != null) {
        final target = LatLng(accepted.latitude, accepted.longitude);
        if (!mounted) return;
        setState(() {
          _currentUserLocation = target;
          _currentUserAccuracyMeters = accepted.accuracy;
        });
        _mapController.move(target, 16.0);
        return;
      }

      final allowed = await gps.requestPermission();
      if (!mounted) return;
      if (!allowed) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Enable location services and permission to center on your location.'),
          ),
        );
        return;
      }

      Position? pos;
      try {
        pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            timeLimit: Duration(seconds: 6),
          ),
        );
      } catch (_) {
        pos = await Geolocator.getLastKnownPosition();
      }

      if (!mounted) return;
      if (pos == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Unable to get current location right now. Move outdoors or retry.'),
          ),
        );
        return;
      }

      final target = LatLng(pos.latitude, pos.longitude);
      setState(() {
        _currentUserLocation = target;
        _currentUserAccuracyMeters = pos!.accuracy;
      });
      _mapController.move(target, 16.0);
      unawaited(_syncCommunity(configureIfNeeded: false));
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  Future<void> _handleMapTap(LatLng latLng) async {
    if (!_demoMode || _tapAction == _MapTapAction.setDestination) {
      setState(() {
        _destination = latLng;
        _selectedHazard = null;
      });
      return;
    }

    switch (_tapAction) {
      case _MapTapAction.addDemoHazard:
        await _openAddDemoHazard(latLng);
        break;
      case _MapTapAction.setSimStart:
        _simRouteFetchSeq++;
        final existingDest = _simEnd;
        context.read<RiskManager>().demoReplaySync.configure(
              enabled: true,
              startLocation: latLng,
              markLocalRoute: true,
              manualProgress: existingDest != null ? 0.0 : null,
            );
        setState(() {
          _simStart = latLng;
          _simVehicle = latLng;
          _simPolyline = existingDest != null ? [latLng, existingDest] : const [];
          _tapAction =
              existingDest == null ? _MapTapAction.setSimEnd : _MapTapAction.setDestination;
        });
        if (existingDest != null) {
          unawaited(_resolveSimRoadRoute(latLng, existingDest));
        }
        break;
      case _MapTapAction.setSimEnd:
        final start = _simStart;
        if (start != null) {
          setState(() {
            _simEnd = latLng;
            _tapAction = _MapTapAction.setDestination;
          });
          unawaited(_resolveSimRoadRoute(start, latLng));
        } else {
          context.read<RiskManager>().demoReplaySync.configure(
                enabled: true,
                destinationLocation: latLng,
                markLocalRoute: true,
              );
          setState(() {
            _simEnd = latLng;
            _tapAction = _MapTapAction.setSimStart;
          });
        }
        break;
      case _MapTapAction.moveSimVehicle:
        context.read<RiskManager>().demoReplaySync.setManualVehiclePosition(latLng);
        break;
      case _MapTapAction.setDestination:
        break;
    }
  }

  Future<void> _openAddDemoHazard(LatLng initialLocation) async {
    final rm = context.read<RiskManager>();
    final draft = await showAddDemoHazardDialog(
      context,
      initialLocation: initialLocation,
      cloudConfigured: rm.cloudSyncService.isConfigured,
    );
    if (draft == null || !mounted) return;

    await rm.hazardStore.insertDemoHazard(
      hazardClass: draft.hazardClass,
      lat: draft.location.latitude,
      lon: draft.location.longitude,
      severity: draft.severity,
      confidence: draft.confidence,
      description: draft.description,
      reporterId: rm.cloudSyncService.reporterId,
      source: draft.shareToDemoFeed ? 'demo' : 'demo',
      syncStatus: draft.shareToDemoFeed ? SyncStatus.pending : SyncStatus.localOnly,
    );

    if (draft.shareToDemoFeed && rm.cloudSyncService.isConfigured) {
      await rm.cloudSyncService.syncPendingDemoHazards();
    }

    await _refreshStoreData();
    if (!mounted) return;
    setState(() {
      _showDemo = true;
      _tapAction = _MapTapAction.setDestination;
    });
    _mapController.move(draft.location, 16.5);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Saved simulated ${draft.hazardClass.displayName} (DEMO)'
          '${draft.shareToDemoFeed ? ' • queued for isolated demo feed' : ''}.',
        ),
      ),
    );
  }

  Future<void> _confirmClearDemoHazards() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141820),
        title: const Text('Clear Demo Hazards?', style: TextStyle(color: Colors.white)),
        content: const Text(
          'Deletes ONLY simulated DEMO hazards. Real physical and community records are preserved.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Clear Demo'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final rm = context.read<RiskManager>();
    await rm.demoReplaySync.clearCurrentSessionHazards();
    final deleted = await rm.hazardStore.clearDemoHazards();
    _stopSim();
    _proximityMonitor.reset();
    if (!mounted) return;
    setState(() => _activeProximityAlert = null);
    await _refreshStoreData();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Cleared $deleted simulated demo hazard(s).')),
    );
  }

  Future<void> _resolveSimRoadRoute(LatLng start, LatLng end) async {
    final seq = ++_simRouteFetchSeq;
    final rm = context.read<RiskManager>();
    rm.demoReplaySync.configure(
      enabled: true,
      startLocation: start,
      destinationLocation: end,
      routePolyline: [start, end],
      markLocalRoute: true,
      manualProgress: 0.0,
    );
    if (mounted) {
      setState(() {
        _isResolvingSimRoute = true;
        _simStart = start;
        _simEnd = end;
        _simPolyline = [start, end];
      });
    }
    try {
      final res = await _simRouteProvider.fetchRoutes(
        origin: start,
        destination: end,
      );
      if (!mounted || seq != _simRouteFetchSeq) return;
      if (res.routes.isNotEmpty && res.routes.first.geometry.length >= 2) {
        final geom = res.routes.first.geometry;
        context.read<RiskManager>().demoReplaySync.configure(
              enabled: true,
              startLocation: start,
              destinationLocation: end,
              routePolyline: geom,
              markLocalRoute: true,
            );
        setState(() => _simPolyline = geom);
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Road routing unavailable offline; using direct path.'),
          ),
        );
      }
    } catch (_) {
      // Keep fallback direct segment when offline
    } finally {
      if (mounted && seq == _simRouteFetchSeq) {
        setState(() => _isResolvingSimRoute = false);
      }
    }
  }

  void _clearSim() {
    _simRouteFetchSeq++;
    _stopSim();
    _proximityMonitor.reset();
    context.read<RiskManager>().demoReplaySync.clearSim();
    setState(() {
      _simStart = null;
      _simEnd = null;
      _simVehicle = null;
      _simHeadingDeg = null;
      _simPolyline = const [];
      _isResolvingSimRoute = false;
      _activeProximityAlert = null;
      _tapAction = _MapTapAction.setDestination;
    });
  }

  void _toggleSimPlay() {
    if (_simPlaying) {
      _stopSim();
      return;
    }
    if (_simStart == null || _simEnd == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Set both Sim Start and Sim Destination first.')),
      );
      return;
    }
    final sync = context.read<RiskManager>().demoReplaySync;
    if (sync.progress >= 1.0) {
      sync.configure(manualProgress: 0.0);
    }
    setState(() => _simPlaying = true);
    _simTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted) {
        _stopSim();
        return;
      }
      _stepSim(0.03);
    });
  }

  void _stepSim(double delta) {
    if (_simStart == null || _simEnd == null) return;
    final sync = context.read<RiskManager>().demoReplaySync;
    final nextP = sync.stepManualProgress(delta);
    _mapController.move(sync.currentPosition, _mapController.camera.zoom);
    if (nextP >= 1.0) {
      _stopSim();
    }
  }

  void _stopSim() {
    _simTimer?.cancel();
    _simTimer = null;
    if (mounted && _simPlaying) {
      setState(() => _simPlaying = false);
    } else {
      _simPlaying = false;
    }
  }

  void _checkProximity(LatLng vehiclePos, double? headingDeg) {
    final res = _proximityMonitor.evaluate(
      vehicleLat: vehiclePos.latitude,
      vehicleLon: vehiclePos.longitude,
      headingDegrees: headingDeg,
      hazards: _visibleHazards,
    );
    if (!mounted) return;
    setState(() => _activeProximityAlert = res.nearest);
    if (res.alertToAnnounce != null) {
      final rm = context.read<RiskManager>();
      rm.riskAlertService.announce(
        res.alertToAnnounce!.toRiskAssessment(),
        enabled: rm.voiceAlertsEnabled,
      );
    }
  }

  Future<void> _findSafeRoutes({bool forceCarlaTopology = false}) async {
    final anchor = _currentAnchor(context);
    final dest = _destination ?? LatLng(anchor.latitude + 0.012, anchor.longitude + 0.012);
    setState(() => _isLoadingRoutes = true);
    try {
      final carlaActive = context.read<CarlaDemoService>().isCarlaActive;
      List<RouteOption>? overrideRoutes;
      if (forceCarlaTopology || carlaActive) {
        final midLat = (anchor.latitude + dest.latitude) / 2;
        final midLon = (anchor.longitude + dest.longitude) / 2;
        overrideRoutes = [
          RouteOption(
            routeId: 'carla_direct',
            name: 'Direct Main Corridor',
            distanceKm: 1.4,
            estimatedDurationMinutes: 3.0,
            isCarlaTopology: true,
            geometry: [anchor, LatLng(midLat, midLon), dest],
          ),
          RouteOption(
            routeId: 'carla_north_bypass',
            name: 'Northern Collector Bypass',
            distanceKm: 1.75,
            estimatedDurationMinutes: 3.6,
            isCarlaTopology: true,
            geometry: [anchor, LatLng(midLat + 0.0028, midLon - 0.0012), dest],
          ),
          RouteOption(
            routeId: 'carla_south_loop',
            name: 'Southern Peripheral Loop',
            distanceKm: 1.9,
            estimatedDurationMinutes: 4.1,
            isCarlaTopology: true,
            geometry: [anchor, LatLng(midLat - 0.0030, midLon + 0.0015), dest],
          ),
        ];
      }

      // Strictly exclude simulated demo hazards from real route safety scoring.
      final realHazards = _hazards.where((h) => h.origin != HazardOrigin.demo).toList();
      final result = await _routeService.recommendRoutes(
        origin: anchor,
        destination: dest,
        hazards: realHazards,
        observedCoverage: _coverage,
        overrideRoutes: overrideRoutes,
      );
      if (!mounted) return;
      setState(() {
        _destination = dest;
        _routeResult = result;
      });
    } finally {
      if (mounted) setState(() => _isLoadingRoutes = false);
    }
  }

  String _tapHintText() => switch (_tapAction) {
        _MapTapAction.addDemoHazard => 'Tap the map where you want to place a DEMO hazard.',
        _MapTapAction.setSimStart => 'Tap the map to place the simulated vehicle START point.',
        _MapTapAction.setSimEnd => 'Tap the map to place the simulated DESTINATION point.',
        _MapTapAction.moveSimVehicle => 'Tap anywhere on the map to move the simulated vehicle.',
        _MapTapAction.setDestination => '',
      };

  @override
  Widget build(BuildContext context) {
    final hasFix = _hasValidCoordinate(context);
    final center = _currentAnchor(context);
    final now = DateTime.now();
    final counts = _originCounts;
    final visible = _visibleHazards;

    return Column(
      children: [
        // Top Map Controls
        Container(
          color: const Color(0xFF141820),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _actionChip(
                  icon: Icons.refresh,
                  label: _isLoadingData ? 'Loading...' : 'Refresh (${visible.length})',
                  onTap: _refreshStoreData,
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.cloud_sync,
                  label: _isSyncing ? 'Syncing...' : 'Sync',
                  active: context.read<RiskManager>().cloudSyncService.isConfigured,
                  onTap: _syncCommunity,
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.layers,
                  label: _showHeatmap ? 'Heatmap' : 'No Heat',
                  active: _showHeatmap,
                  onTap: () => setState(() => _showHeatmap = !_showHeatmap),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.map_outlined,
                  label: _showOsmTiles ? 'OSM' : 'Grid',
                  active: _showOsmTiles,
                  onTap: () => setState(() => _showOsmTiles = !_showOsmTiles),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.alt_route,
                  label: _isLoadingRoutes ? 'Routing...' : 'Compare Routes',
                  active: _routeResult != null,
                  onTap: () => _findSafeRoutes(),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.filter_list,
                  label: 'Filter',
                  active: _showClassFilters,
                  onTap: () => setState(() => _showClassFilters = !_showClassFilters),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.science,
                  label: _demoMode ? 'Demo ON' : 'Demo Mode',
                  active: _demoMode,
                  accent: Colors.purpleAccent,
                  onTap: () {
                    final sync = context.read<RiskManager>().demoReplaySync;
                    setState(() {
                      _demoMode = !_demoMode;
                      if (_demoMode) {
                        sync.configure(
                          enabled: true,
                          startLocation: _simStart ?? center,
                        );
                      } else {
                        _stopSim();
                        sync.configure(enabled: false);
                        _tapAction = _MapTapAction.setDestination;
                      }
                    });
                  },
                ),
              ],
            ),
          ),
        ),

        // Compact Origin Filter Row
        Container(
          color: const Color(0xFF10141C),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _originFilterChip(
                  label: 'Physical (${counts[HazardOrigin.physical]})',
                  color: Colors.amberAccent,
                  selected: _showPhysical,
                  onTap: () => setState(() => _showPhysical = !_showPhysical),
                ),
                const SizedBox(width: 6),
                _originFilterChip(
                  label: 'Community (${counts[HazardOrigin.community]})',
                  color: Colors.lightBlueAccent,
                  selected: _showCommunity,
                  onTap: () => setState(() => _showCommunity = !_showCommunity),
                ),
                const SizedBox(width: 6),
                _originFilterChip(
                  label: 'Demo (${counts[HazardOrigin.demo]})',
                  color: Colors.purpleAccent,
                  selected: _showDemo,
                  onTap: () => setState(() => _showDemo = !_showDemo),
                ),
              ],
            ),
          ),
        ),

        // Optional Hazard-Class Filter Row
        if (_showClassFilters)
          Container(
            color: const Color(0xFF10141C),
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: RoadHazardClass.values.map((cls) {
                  final active = _enabledClasses.contains(cls);
                  final color = RoadHazardOverlayPainter.colorForHazardClass(cls);
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _originFilterChip(
                      label: cls.displayName,
                      color: color,
                      selected: active,
                      onTap: () => setState(() {
                        if (active) {
                          _enabledClasses.remove(cls);
                        } else {
                          _enabledClasses.add(cls);
                        }
                      }),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),

        // Dedicated Demo Mode Control Bar
        if (_demoMode) _buildDemoControlBar(center),

        if (_demoMode && _tapHintText().isNotEmpty)
          Container(
            width: double.infinity,
            color: Colors.purpleAccent.withValues(alpha: 0.16),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            child: Text(
              _tapHintText(),
              style: const TextStyle(color: Colors.purpleAccent, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),

        if (!hasFix && !_demoMode)
          Container(
            width: double.infinity,
            color: Colors.orangeAccent.withValues(alpha: 0.14),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: const Text(
              'No live GPS or Virtual coordinates yet — tap My Location, enable Demo Mode, or tap map.',
              style: TextStyle(color: Colors.orangeAccent, fontSize: 12),
            ),
          ),

        // Interactive Map + Overlays
        Expanded(
          child: Stack(
            children: [
              FlutterMap(
                mapController: _mapController,
                options: MapOptions(
                  initialCenter: hasFix ? center : const LatLng(12.9716, 77.5946),
                  initialZoom: 15.0,
                  onTap: (_, latLng) => _handleMapTap(latLng),
                ),
                children: [
                  if (_showOsmTiles)
                    TileLayer(
                      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                      userAgentPackageName: 'com.contextdrive.app',
                    ),
                  // Observed coverage breadcrumbs
                  if (_coverage.isNotEmpty)
                    CircleLayer(
                      circles: _coverage
                          .take(250)
                          .map(
                            (pt) => CircleMarker(
                              point: LatLng(pt.lat, pt.lon),
                              radius: 16,
                              useRadiusInMeter: true,
                              color: Colors.tealAccent.withValues(alpha: 0.18),
                              borderColor: Colors.tealAccent.withValues(alpha: 0.35),
                              borderStrokeWidth: 1,
                            ),
                          )
                          .toList(),
                    ),
                  // Severity & freshness heatmap
                  if (_showHeatmap && visible.isNotEmpty)
                    CircleLayer(
                      circles: visible.map((h) {
                        final c = _markerColorForHazard(h);
                        final fresh = h.freshnessWeight(now);
                        return CircleMarker(
                          point: LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
                          radius: 22.0 + (h.severity * 0.7),
                          useRadiusInMeter: true,
                          color: c.withValues(alpha: (0.28 * fresh).clamp(0.08, 0.45)),
                          borderColor: c.withValues(alpha: 0.5),
                          borderStrokeWidth: 1,
                        );
                      }).toList(),
                    ),
                  // Simulated Drive Road Polyline
                  if (_simStart != null && _simEnd != null)
                    PolylineLayer(
                      polylines: [
                        Polyline(
                          points: _simPolyline.length >= 2
                              ? _simPolyline
                              : [_simStart!, _simEnd!],
                          color: Colors.purpleAccent,
                          strokeWidth: 4.5,
                        ),
                      ],
                    ),
                  // Route Comparison Polylines
                  if (_routeResult != null && _routeResult!.routes.isNotEmpty)
                    PolylineLayer(
                      polylines: _routeResult!.routes.map((er) {
                        final color = er.isRecommended
                            ? Colors.greenAccent
                            : (er.hasLowCoverageWarning
                                ? Colors.grey
                                : Colors.orangeAccent);
                        return Polyline(
                          points: er.route.geometry,
                          color: color,
                          strokeWidth: er.isRecommended ? 5.5 : 3.5,
                        );
                      }).toList(),
                    ),
                  // Accuracy halo around current user location
                  if (hasFix &&
                      _currentUserAccuracyMeters != null &&
                      _currentUserAccuracyMeters! > 0)
                    CircleLayer(
                      circles: [
                        CircleMarker(
                          point: center,
                          radius: _currentUserAccuracyMeters!.clamp(5.0, 120.0),
                          useRadiusInMeter: true,
                          color: Colors.cyanAccent.withValues(alpha: 0.14),
                          borderColor: Colors.cyanAccent.withValues(alpha: 0.5),
                          borderStrokeWidth: 1.2,
                        ),
                      ],
                    ),
                  // Markers
                  MarkerLayer(
                    markers: [
                      if (hasFix)
                        Marker(
                          point: center,
                          width: 36,
                          height: 36,
                          child: Container(
                            decoration: BoxDecoration(
                              color: const Color(0xCC0D1B2A),
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.cyanAccent, width: 2),
                            ),
                            child: const Icon(
                              Icons.navigation,
                              color: Colors.cyanAccent,
                              size: 20,
                            ),
                          ),
                        ),
                      if (_destination != null)
                        Marker(
                          point: _destination!,
                          width: 32,
                          height: 32,
                          child: const Icon(
                            Icons.flag_circle,
                            color: Colors.white,
                            size: 28,
                          ),
                        ),
                      if (_simStart != null)
                        Marker(
                          point: _simStart!,
                          width: 30,
                          height: 30,
                          child: const Icon(
                            Icons.trip_origin,
                            color: Colors.greenAccent,
                            size: 24,
                          ),
                        ),
                      if (_simEnd != null)
                        Marker(
                          point: _simEnd!,
                          width: 30,
                          height: 30,
                          child: const Icon(
                            Icons.sports_score,
                            color: Colors.purpleAccent,
                            size: 26,
                          ),
                        ),
                      if (_simVehicle != null)
                        Marker(
                          point: _simVehicle!,
                          width: 42,
                          height: 42,
                          child: Container(
                            decoration: BoxDecoration(
                              color: Colors.purpleAccent.withValues(alpha: 0.90),
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                            child: const Icon(
                              Icons.directions_car,
                              color: Colors.black,
                              size: 22,
                            ),
                          ),
                        ),
                      ...visible.map((h) => _buildHazardMarker(h)),
                    ],
                  ),
                ],
              ),

              // Proximity Early Warning Banner (Simulated Driver or Live Drive Proximity)
              Builder(
                builder: (context) {
                  final liveBannerAlert = context.select<RiskManager, ProximityHazardAlert?>(
                    (r) => r.activeMappedProximityAlert,
                  );
                  final bannerAlert = _activeProximityAlert ?? liveBannerAlert;
                  if (bannerAlert == null) return const SizedBox.shrink();
                  return Positioned(
                    left: 12,
                    right: 64,
                    top: 12,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: bannerAlert.isUrgent
                            ? Colors.redAccent.withValues(alpha: 0.92)
                            : Colors.orangeAccent.withValues(alpha: 0.92),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.white70),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.warning_amber_rounded, color: Colors.black, size: 22),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  bannerAlert.title,
                                  style: const TextStyle(
                                    color: Colors.black,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 12.5,
                                  ),
                                ),
                                Text(
                                  bannerAlert.message,
                                  style: const TextStyle(color: Colors.black87, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),

              // Go to Current Location Floating Button
              Positioned(
                right: 12,
                top: 12,
                child: Material(
                  color: const Color(0xEE141820),
                  shape: const CircleBorder(
                    side: BorderSide(color: Colors.cyanAccent, width: 1.2),
                  ),
                  elevation: 4,
                  child: IconButton(
                    tooltip: 'Go to my current location',
                    onPressed: _isLocating ? null : _goToCurrentLocation,
                    icon: _isLocating
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.cyanAccent,
                            ),
                          )
                        : const Icon(
                            Icons.my_location,
                            color: Colors.cyanAccent,
                            size: 22,
                          ),
                  ),
                ),
              ),

              // Empty state pill when no visible hazards
              if (visible.isEmpty && _selectedHazard == null && _routeResult == null)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 14,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xDD141820),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white24),
                    ),
                    child: Text(
                      _hazards.isEmpty
                          ? 'No hazards saved yet. Drive with GPS, tap Sync, or enable Demo Mode to place a simulated hazard.'
                          : 'All saved hazards are hidden by current filters.',
                      style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),

              // Hazard Details Sheet
              if (_selectedHazard != null)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 12,
                  child: _buildSelectedHazardCard(_selectedHazard!, now),
                ),

              // Route Comparison Panel
              if (_selectedHazard == null && _routeResult != null)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 12,
                  child: _buildRouteComparisonCard(_routeResult!),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDemoControlBar(LatLng center) {
    final rm = context.read<RiskManager>();
    final sync = rm.demoReplaySync;
    return Container(
      color: const Color(0xFF1D1628),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _actionChip(
                  icon: Icons.sync,
                  label: sync.isEnabled ? 'Video Sync ON' : 'Video Sync',
                  active: sync.isEnabled,
                  accent: Colors.tealAccent,
                  onTap: () {
                    sync.configure(
                      enabled: !sync.isEnabled,
                      startLocation: _simStart ?? center,
                    );
                    setState(() {});
                  },
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.add_location_alt,
                  label: 'Tap Add Hazard',
                  active: _tapAction == _MapTapAction.addDemoHazard,
                  accent: Colors.purpleAccent,
                  onTap: () => setState(() => _tapAction = _MapTapAction.addDemoHazard),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.edit_location_alt,
                  label: 'Coords',
                  accent: Colors.purpleAccent,
                  onTap: () => _openAddDemoHazard(_simVehicle ?? center),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.trip_origin,
                  label: 'Sim Start',
                  active: _tapAction == _MapTapAction.setSimStart,
                  accent: Colors.purpleAccent,
                  onTap: () => setState(() => _tapAction = _MapTapAction.setSimStart),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.flag,
                  label: 'Sim Dest',
                  active: _tapAction == _MapTapAction.setSimEnd,
                  accent: Colors.purpleAccent,
                  onTap: () => setState(() => _tapAction = _MapTapAction.setSimEnd),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.open_with,
                  label: 'Move Sim',
                  active: _tapAction == _MapTapAction.moveSimVehicle,
                  accent: Colors.purpleAccent,
                  onTap: () => setState(() => _tapAction = _MapTapAction.moveSimVehicle),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: _simPlaying ? Icons.pause : Icons.play_arrow,
                  label: _simPlaying ? 'Pause' : 'Play Sim',
                  active: _simPlaying,
                  accent: Colors.greenAccent,
                  onTap: _toggleSimPlay,
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.skip_next,
                  label: 'Step',
                  accent: Colors.greenAccent,
                  onTap: () => _stepSim(0.10),
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.clear_all,
                  label: 'Clear Sim',
                  accent: Colors.pinkAccent,
                  onTap: _clearSim,
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.share,
                  label: 'Demo JSON',
                  accent: Colors.cyanAccent,
                  onTap: () async {
                    await showDemoShareJsonDialog(
                      context,
                      exportJson: rm.hazardStore.exportDemoHazardsAsJson,
                      importJson: (raw) async {
                        final n = await rm.hazardStore.importSharedDemoHazardsFromJson(raw);
                        await _refreshStoreData();
                        return n;
                      },
                    );
                  },
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.cleaning_services,
                  label: 'Clear Session',
                  accent: Colors.orangeAccent,
                  onTap: () async {
                    final n = await sync.clearCurrentSessionHazards();
                    await _refreshStoreData();
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Cleared $n replay session hazard(s).')),
                    );
                  },
                ),
                const SizedBox(width: 6),
                _actionChip(
                  icon: Icons.delete_sweep,
                  label: 'Clear Demo',
                  accent: Colors.redAccent,
                  onTap: _confirmClearDemoHazards,
                ),
              ],
            ),
          ),
          if (sync.isEnabled || _isResolvingSimRoute)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(
                _isResolvingSimRoute
                    ? 'Resolving real road route for Sim...'
                    : 'Video Sync: t=${sync.videoTimeSec.toStringAsFixed(1)}s '
                        '(${sync.isPaused ? "PAUSED" : "LIVE"}) • '
                        '${sync.totalRouteMeters > 0 ? "Road ${sync.totalRouteMeters.round()}m • " : ""}'
                        'Speed ${sync.speedKmh.toStringAsFixed(0)} km/h • '
                        'Hazards: ${sync.confirmedHazardCount} • '
                        'Warnings: ${sync.proximityWarningCount}',
                style: const TextStyle(color: Colors.tealAccent, fontSize: 10.5),
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
  }

  Color _markerColorForHazard(HazardRecord h) => switch (h.origin) {
        HazardOrigin.demo => Colors.purpleAccent,
        HazardOrigin.community => Colors.lightBlueAccent,
        HazardOrigin.physical => RoadHazardOverlayPainter.colorForHazardClass(h.hazardClass),
      };

  Marker _buildHazardMarker(HazardRecord h) {
    final baseColor = _markerColorForHazard(h);
    if (h.origin == HazardOrigin.demo) {
      return Marker(
        point: LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
        width: 58,
        height: 44,
        child: GestureDetector(
          onTap: () => setState(() => _selectedHazard = h),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.purpleAccent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text(
                  'DEMO',
                  style: TextStyle(color: Colors.black, fontSize: 8.5, fontWeight: FontWeight.bold),
                ),
              ),
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: const Color(0xFF1D1628),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.purpleAccent, width: 2),
                ),
                child: Icon(
                  h.hazardClass == RoadHazardClass.speedBreaker
                      ? Icons.speed
                      : Icons.warning_rounded,
                  color: Colors.purpleAccent,
                  size: 14,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final isCommunity = h.origin == HazardOrigin.community;
    return Marker(
      point: LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
      width: 34,
      height: 34,
      child: GestureDetector(
        onTap: () => setState(() => _selectedHazard = h),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: Colors.black87,
                shape: BoxShape.circle,
                border: Border.all(color: baseColor, width: isCommunity ? 2.4 : 2.0),
              ),
              child: Icon(
                h.hazardClass == RoadHazardClass.speedBreaker
                    ? Icons.speed
                    : Icons.warning_rounded,
                color: baseColor,
                size: 15,
              ),
            ),
            if (isCommunity)
              const Positioned(
                right: 0,
                bottom: 0,
                child: CircleAvatar(
                  radius: 6.5,
                  backgroundColor: Colors.lightBlueAccent,
                  child: Icon(Icons.groups, size: 8, color: Colors.black),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelectedHazardCard(HazardRecord h, DateTime now) {
    final c = _markerColorForHazard(h);
    final verif = h.verificationStatus(now);
    final originLabel = switch (h.origin) {
      HazardOrigin.demo => 'SIMULATED DEMO',
      HazardOrigin.community => 'COMMUNITY REPORT',
      HazardOrigin.physical => 'PHYSICAL (${h.source.toUpperCase()})',
    };
    final ts = h.lastConfirmedAt.toLocal();
    final timeStr =
        '${ts.year}-${ts.month.toString().padLeft(2, '0')}-${ts.day.toString().padLeft(2, '0')} '
        '${ts.hour.toString().padLeft(2, '0')}:${ts.minute.toString().padLeft(2, '0')}';

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xEE141820),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                h.origin == HazardOrigin.demo
                    ? Icons.science
                    : (h.origin == HazardOrigin.community
                        ? Icons.groups
                        : Icons.report_problem),
                color: c,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  h.hazardClass.displayName,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: c.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c),
                ),
                child: Text(
                  originLabel,
                  style: TextStyle(color: c, fontSize: 9.5, fontWeight: FontWeight.bold),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, color: Colors.white54, size: 18),
                onPressed: () => setState(() => _selectedHazard = null),
              ),
            ],
          ),
          Text(
            'Status: ${verif.name.toUpperCase()} • Severity: ${DemoSeverityPreset.labelForScore(h.severity)} (${h.severity}/25) • '
            'Confidence: ${(h.confidence * 100).round()}%',
            style: const TextStyle(color: Colors.white70, fontSize: 11.5),
          ),
          const SizedBox(height: 3),
          Text(
            'Reports: ${h.reportCount} independent (${h.repeatCount}x seen) • '
            'Freshness: ${h.freshnessState(now).name} • Reported: $timeStr',
            style: const TextStyle(color: Colors.white60, fontSize: 11),
          ),
          const SizedBox(height: 3),
          Text(
            'Coords: ${h.estimatedHazardLat.toStringAsFixed(5)}, ${h.estimatedHazardLon.toStringAsFixed(5)} '
            '(±${h.locationAccuracyMeters.toStringAsFixed(0)}m) • '
            'Bump Corroborated: ${h.sensorCorroborated ? "YES" : "No"}',
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
          if (h.description != null && h.description!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'Note: ${h.description}',
              style: const TextStyle(color: Colors.white70, fontSize: 11.5, fontStyle: FontStyle.italic),
            ),
          ],
          if (h.origin == HazardOrigin.demo)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'Simulated entry — excluded from real physical statistics & route scores.',
                style: TextStyle(color: Colors.purpleAccent, fontSize: 10.5),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildRouteComparisonCard(RouteQueryResult result) {
    return Container(
      constraints: const BoxConstraints(maxHeight: 220),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xEE141820),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white24),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.route, color: Colors.cyanAccent, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  result.providerStatus,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, color: Colors.white54, size: 18),
                onPressed: () => setState(() => _routeResult = null),
              ),
            ],
          ),
          if (!result.providerAvailable)
            Text(
              result.errorMessage ?? 'Routing unavailable offline.',
              style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
            )
          else
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: result.routes.map((r) {
                  final color = r.isRecommended
                      ? Colors.greenAccent
                      : (r.hasLowCoverageWarning ? Colors.orangeAccent : Colors.white70);
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Icon(
                          r.isRecommended ? Icons.check_circle : Icons.circle_outlined,
                          color: color,
                          size: 16,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${r.route.name} (${r.route.distanceKm.toStringAsFixed(2)} km, '
                                '${r.route.estimatedDurationMinutes.toStringAsFixed(0)} min)',
                                style: TextStyle(
                                  color: color,
                                  fontWeight: r.isRecommended ? FontWeight.bold : FontWeight.normal,
                                  fontSize: 12.5,
                                ),
                              ),
                              Text(
                                '${r.summaryLabel} • Coverage ${(r.observedCoverageRatio * 100).round()}% • '
                                'Weighted Risk ${r.severityWeightedRiskPerKm.toStringAsFixed(1)}/km',
                                style: const TextStyle(color: Colors.white54, fontSize: 11),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),
        ],
      ),
    );
  }

  Widget _actionChip({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
    Color accent = Colors.cyanAccent,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: active
                ? accent.withValues(alpha: 0.20)
                : const Color(0xFF1A212E),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: active ? accent : Colors.white24,
              width: active ? 1.3 : 1.0,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: active ? accent : Colors.white70),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: active ? accent : Colors.white,
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _originFilterChip({
    required String label,
    required Color color,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? color.withValues(alpha: 0.18) : const Color(0xFF151B24),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: selected ? color : Colors.white24),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? color : Colors.white38,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

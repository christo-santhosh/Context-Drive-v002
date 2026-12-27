import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import '../models/hazard_record.dart';
import '../models/road_hazard.dart';
import 'carla_camera_stream_service.dart';
import 'hazard_proximity_monitor.dart';
import 'hazard_store.dart';
import 'risk_alert_service.dart';

/// Synchronizes Demo Studio video playback timestamps with:
/// 1. A simulated vehicle position & bearing along a configured route/heading
/// 2. Automatic creation of isolated DEMO-only road hazard markers from
///    confirmed RoadGuard detections (never real physical community uploads)
/// 3. Proximity-based early warnings via the existing [HazardProximityMonitor]
///    and [RiskAlertService]
///
/// Relative hazard placement uses an **approximate monocular image-space
/// projection** from normalized bounding-box bottom & horizontal center —
/// explicitly NOT metric depth, radar, or survey-grade geolocation.
class DemoReplaySyncService extends ChangeNotifier {
  DemoReplaySyncService({
    required HazardStore hazardStore,
    required RiskAlertService riskAlertService,
    bool Function()? voiceEnabledProvider,
    HazardProximityMonitor? proximityMonitor,
    this.duplicateRadiusMeters = 18.0,
    this.speakAlertsDirectly = true,
    this.allowExternalEnable = true,
  })  : _hazardStore = hazardStore,
        _riskAlertService = riskAlertService,
        _voiceEnabledProvider = voiceEnabledProvider ?? _defaultVoiceEnabled,
        _proximityMonitor = proximityMonitor ??
            HazardProximityMonitor(
              warningRadiusMeters: 120.0,
              urgentRadiusMeters: 45.0,
              maxBearingOffsetDegrees: 70.0,
              repeatCooldown: const Duration(seconds: 20),
            );

  static bool _defaultVoiceEnabled() => true;

  final HazardStore _hazardStore;
  final RiskAlertService _riskAlertService;
  final bool Function() _voiceEnabledProvider;
  final HazardProximityMonitor _proximityMonitor;
  final double duplicateRadiusMeters;
  /// When `false`, [RiskManager] consumes [activeProximityAlert] so voice
  /// alerts only fire alongside a visibly displayed risk alert card (never
  /// while the HUD still says `MONITORING`).
  final bool speakAlertsDirectly;
  /// When `false`, incoming Demo Studio frames with `mapSyncEnabled: true`
  /// cannot silently turn on map marker creation while Demo Mode is OFF on
  /// the phone.
  final bool allowExternalEnable;

  bool _isEnabled = false;
  bool _isPaused = false;
  bool _hasLocalRoute = false;
  String? _activeSessionId;
  String? _lastRunId;
  double _videoTimeSec = 0.0;
  double _speedKmh = 36.0;
  LatLng _startLocation = const LatLng(12.9716, 77.5946);
  LatLng? _destinationLocation;
  List<LatLng> _routePolyline = const [];
  double _totalRouteMeters = 0.0;
  double _traveledMeters = 0.0;
  double _manualHeadingDeg = 0.0;
  LatLng? _currentPosition;
  double _currentHeadingDeg = 0.0;

  final List<HazardRecord> _sessionHazards = [];
  List<HazardRecord> _knownHazards = const [];
  bool _knownHazardsLoadedFromStore = false;
  bool _isLoadingKnownHazards = false;
  final Set<String> _sessionDedupKeys = {};
  final Set<int> _recordedTrackIds = {};
  int _proximityWarningCount = 0;
  ProximityHazardAlert? _activeProximityAlert;
  int _hazardRevision = 0;

  bool get isEnabled => _isEnabled;
  bool get isPaused => _isPaused;
  bool get hasLocalRoute => _hasLocalRoute;
  String? get activeSessionId => _activeSessionId;
  double get videoTimeSec => _videoTimeSec;
  double get speedKmh => _speedKmh;
  LatLng get startLocation => _startLocation;
  LatLng? get destinationLocation => _destinationLocation;
  List<LatLng> get routePolyline => List.unmodifiable(_activePolyline());
  double get totalRouteMeters => _totalRouteMeters;
  double get traveledMeters => _traveledMeters;
  double get progress => _totalRouteMeters > 0
      ? (_traveledMeters / _totalRouteMeters).clamp(0.0, 1.0)
      : 0.0;
  LatLng get currentPosition => _currentPosition ?? _startLocation;
  LatLng? get activeVehiclePosition => _currentPosition;
  double get currentHeadingDeg => _currentHeadingDeg;
  int get confirmedHazardCount => _sessionHazards.length;
  int get proximityWarningCount => _proximityWarningCount;
  ProximityHazardAlert? get activeProximityAlert => _activeProximityAlert;
  List<HazardRecord> get sessionHazards => List.unmodifiable(_sessionHazards);
  int get hazardRevision => _hazardRevision;

  List<LatLng> _activePolyline() {
    if (_routePolyline.length >= 2) return _routePolyline;
    if (_destinationLocation != null) {
      return [_startLocation, _destinationLocation!];
    }
    return const [];
  }

  /// Syncs cached map hazards (manual demo, community, physical) so video replay
  /// suppresses duplicates against existing markers and triggers alerts on
  /// detection match or proximity approach.
  void setKnownHazards(List<HazardRecord> hazards) {
    _knownHazards = List.unmodifiable(hazards);
    _knownHazardsLoadedFromStore = true;
    if (_isEnabled && _currentPosition != null) {
      _evaluateProximity();
      notifyListeners();
    }
  }

  Future<void> _ensureKnownHazardsLoaded() async {
    if (_knownHazardsLoadedFromStore || _isLoadingKnownHazards) return;
    _isLoadingKnownHazards = true;
    try {
      final loaded = await _hazardStore.fetchAllHazards();
      _knownHazards = List.unmodifiable(loaded);
      _knownHazardsLoadedFromStore = true;
    } catch (_) {
      // Persistence may be disabled in isolated desktop test environments
    } finally {
      _isLoadingKnownHazards = false;
    }
  }

  void configure({
    bool? enabled,
    LatLng? startLocation,
    LatLng? destinationLocation,
    bool clearDestination = false,
    List<LatLng>? routePolyline,
    bool clearRoutePolyline = false,
    bool? markLocalRoute,
    double? speedKmh,
    double? headingDegrees,
    double? manualProgress,
  }) {
    if (markLocalRoute != null) {
      _hasLocalRoute = markLocalRoute;
    }
    if (enabled != null) {
      _isEnabled = enabled;
      if (_isEnabled && _currentPosition == null) {
        _currentPosition = _startLocation;
      }
    }
    if (startLocation != null) {
      _startLocation = startLocation;
      if (routePolyline == null) {
        _routePolyline = const [];
      }
    }
    if (clearDestination) {
      _destinationLocation = null;
      _routePolyline = const [];
    } else if (destinationLocation != null) {
      _destinationLocation = destinationLocation;
      if (routePolyline == null) {
        _routePolyline = const [];
      }
    }
    if (clearRoutePolyline) {
      _routePolyline = const [];
    } else if (routePolyline != null && routePolyline.length >= 2) {
      _routePolyline = List.unmodifiable(routePolyline);
    }
    if (speedKmh != null && speedKmh > 0) {
      _speedKmh = speedKmh.clamp(1.0, 140.0);
    }
    if (headingDegrees != null) {
      _manualHeadingDeg = headingDegrees % 360.0;
    }
    _totalRouteMeters = polylineTotalMeters(_activePolyline());
    if (manualProgress != null && _totalRouteMeters > 0) {
      _traveledMeters = manualProgress.clamp(0.0, 1.0) * _totalRouteMeters;
      _videoTimeSec = _speedKmh > 0 ? _traveledMeters / (_speedKmh / 3.6) : 0.0;
    }
    _recomputePosition();
    if (_isEnabled && _currentPosition != null) {
      _evaluateProximity();
    }
    notifyListeners();
  }

  /// Advances manual simulation along the configured road polyline by
  /// normalized route fraction [deltaProgress] (`0.0..1.0`).
  double stepManualProgress(double deltaProgress) {
    final poly = _activePolyline();
    final totalM = polylineTotalMeters(poly);
    if (totalM <= 0) return 0.0;
    _isEnabled = true;
    _isPaused = false;
    _totalRouteMeters = totalM;
    final nextP = (progress + deltaProgress).clamp(0.0, 1.0);
    _traveledMeters = nextP * totalM;
    _videoTimeSec = _speedKmh > 0 ? _traveledMeters / (_speedKmh / 3.6) : 0.0;
    _recomputePosition();
    _evaluateProximity();
    notifyListeners();
    return nextP;
  }

  /// Moves simulated vehicle directly to a tapped coordinate on the map.
  void setManualVehiclePosition(LatLng position, {double? headingDegrees}) {
    final prev = _currentPosition;
    final resolvedHeading = headingDegrees ??
        (prev != null &&
                HazardStore.haversineMeters(prev.latitude, prev.longitude,
                        position.latitude, position.longitude) >
                    0.5
            ? HazardProximityMonitor.bearingDegrees(
                prev.latitude,
                prev.longitude,
                position.latitude,
                position.longitude,
              )
            : _currentHeadingDeg);
    _isEnabled = true;
    _currentPosition = position;
    _currentHeadingDeg = resolvedHeading;
    _evaluateProximity();
    notifyListeners();
  }

  /// Clears simulation start, destination, polyline, vehicle pose, and active
  /// proximity alert without deleting saved road hazard markers.
  void clearSim() {
    _isEnabled = false;
    _isPaused = false;
    _hasLocalRoute = false;
    _startLocation = const LatLng(12.9716, 77.5946);
    _destinationLocation = null;
    _routePolyline = const [];
    _totalRouteMeters = 0.0;
    _traveledMeters = 0.0;
    _videoTimeSec = 0.0;
    _manualHeadingDeg = 0.0;
    _currentPosition = null;
    _currentHeadingDeg = 0.0;
    _activeProximityAlert = null;
    _recordedTrackIds.clear();
    _proximityMonitor.reset();
    notifyListeners();
  }

  /// Total cumulative distance in meters along a polyline.
  static double polylineTotalMeters(List<LatLng> polyline) {
    if (polyline.length < 2) return 0.0;
    var total = 0.0;
    for (var i = 0; i < polyline.length - 1; i++) {
      total += HazardStore.haversineMeters(
        polyline[i].latitude,
        polyline[i].longitude,
        polyline[i + 1].latitude,
        polyline[i + 1].longitude,
      );
    }
    return total;
  }

  /// Computes interpolated point & local road bearing at [distanceMeters] along
  /// [polyline], keeping vehicle & projected markers on curved road geometry.
  static ({
    LatLng position,
    double headingDegrees,
    double totalMeters,
    double clampedDistanceMeters,
  }) positionAlongPolyline(List<LatLng> polyline, double distanceMeters) {
    if (polyline.isEmpty) {
      return (
        position: const LatLng(12.9716, 77.5946),
        headingDegrees: 0.0,
        totalMeters: 0.0,
        clampedDistanceMeters: 0.0,
      );
    }
    if (polyline.length == 1) {
      return (
        position: polyline.first,
        headingDegrees: 0.0,
        totalMeters: 0.0,
        clampedDistanceMeters: 0.0,
      );
    }
    final totalM = polylineTotalMeters(polyline);
    if (totalM <= 0) {
      return (
        position: polyline.first,
        headingDegrees: 0.0,
        totalMeters: 0.0,
        clampedDistanceMeters: 0.0,
      );
    }

    final targetD = distanceMeters.clamp(0.0, totalM);
    var cum = 0.0;
    var lastHeading = 0.0;

    for (var i = 0; i < polyline.length - 1; i++) {
      final a = polyline[i];
      final b = polyline[i + 1];
      final segLen = HazardStore.haversineMeters(
        a.latitude,
        a.longitude,
        b.latitude,
        b.longitude,
      );
      if (segLen <= 1e-6) continue;
      lastHeading = HazardProximityMonitor.bearingDegrees(
        a.latitude,
        a.longitude,
        b.latitude,
        b.longitude,
      );
      if (cum + segLen >= targetD) {
        final frac = ((targetD - cum) / segLen).clamp(0.0, 1.0);
        final pos = LatLng(
          a.latitude + (b.latitude - a.latitude) * frac,
          a.longitude + (b.longitude - a.longitude) * frac,
        );
        return (
          position: pos,
          headingDegrees: lastHeading,
          totalMeters: totalM,
          clampedDistanceMeters: targetD,
        );
      }
      cum += segLen;
    }

    return (
      position: polyline.last,
      headingDegrees: lastHeading,
      totalMeters: totalM,
      clampedDistanceMeters: totalM,
    );
  }

  /// Updates simulated GPS from an incoming Demo Studio / CARLA video frame.
  /// Automatically handles play, pause, seek, restart, and run-ID transitions.
  /// When a local Map-tab Sim route exists (`hasLocalRoute == true`), it preserves
  /// the user's phone route and starts driving along that road automatically.
  void onVideoFrame(
    CarlaVideoFrame frame, {
    List<HazardRecord> extraHazardsForProximity = const [],
  }) {
    if (extraHazardsForProximity.isNotEmpty) {
      _knownHazards = List.unmodifiable(extraHazardsForProximity);
      _knownHazardsLoadedFromStore = true;
    } else if (!_knownHazardsLoadedFromStore) {
      unawaited(_ensureKnownHazardsLoaded());
    }

    // Adopt optional map-sync configuration embedded by Demo Studio only when
    // external enable is allowed AND the user has NOT already configured a
    // local Sim Start/Dest route on the phone Map tab.
    if (!_hasLocalRoute && frame.mapSyncEnabled && (allowExternalEnable || _isEnabled)) {
      _isEnabled = true;
      if (frame.simStartLat != null && frame.simStartLon != null) {
        final nextStart = LatLng(frame.simStartLat!, frame.simStartLon!);
        if (nextStart != _startLocation) {
          _startLocation = nextStart;
          _routePolyline = const [];
        }
      }
      if (frame.simDestLat != null && frame.simDestLon != null) {
        final nextDest = LatLng(frame.simDestLat!, frame.simDestLon!);
        if (nextDest != _destinationLocation) {
          _destinationLocation = nextDest;
          _routePolyline = const [];
        }
      }
      if (frame.simulatedSpeedKmh != null && frame.simulatedSpeedKmh! > 0) {
        _speedKmh = frame.simulatedSpeedKmh!.clamp(1.0, 140.0);
      }
    } else if (_isEnabled &&
        !_hasLocalRoute &&
        frame.simulatedSpeedKmh != null &&
        frame.simulatedSpeedKmh! > 0) {
      _speedKmh = frame.simulatedSpeedKmh!.clamp(1.0, 140.0);
    }

    if (!_isEnabled) return;

    final pausedByState =
        frame.playbackState == 'paused' || frame.playbackState == 'stopped';
    final runChanged = _lastRunId != null && _lastRunId != frame.scenarioRunId;
    final restarted =
        runChanged || (frame.simulationTime + 0.5 < _videoTimeSec);

    if (_activeSessionId == null || runChanged) {
      _activeSessionId = 'replay_${frame.scenarioRunId}';
    }
    _lastRunId = frame.scenarioRunId;

    if (restarted) {
      _resetPlaybackOnly();
    }

    _isPaused = pausedByState;
    if (!_isPaused) {
      _videoTimeSec = math.max(0.0, frame.simulationTime);
      _recomputePosition();
      _evaluateProximity(extraHazards: extraHazardsForProximity);
    }
    notifyListeners();
  }

  /// Explicitly pauses or resumes simulated driving state (e.g. stream stale).
  void setPaused(bool paused) {
    if (_isPaused == paused) return;
    _isPaused = paused;
    notifyListeners();
  }

  /// Manually resets playback position & proximity alert cooldowns without
  /// deleting previously recorded session hazards (so restart won't duplicate).
  void restartPlayback() {
    _resetPlaybackOnly();
    _recomputePosition();
    notifyListeners();
  }

  void _resetPlaybackOnly() {
    _videoTimeSec = 0.0;
    _traveledMeters = 0.0;
    _currentPosition = _startLocation;
    _recordedTrackIds.clear();
    _activeProximityAlert = null;
    _proximityMonitor.reset();
  }

  void _recomputePosition() {
    final poly = _activePolyline();
    final rawDistM = (_speedKmh / 3.6) * _videoTimeSec;
    if (poly.length >= 2) {
      final res = positionAlongPolyline(poly, rawDistM);
      _totalRouteMeters = res.totalMeters;
      _traveledMeters = res.clampedDistanceMeters;
      _currentPosition = res.position;
      _currentHeadingDeg = res.headingDegrees;
    } else {
      _totalRouteMeters = 0.0;
      _traveledMeters = rawDistM;
      _currentHeadingDeg = _manualHeadingDeg;
      final proj = HazardStore.projectForwardCoordinate(
        _startLocation.latitude,
        _startLocation.longitude,
        _currentHeadingDeg,
        rawDistM,
      );
      _currentPosition = LatLng(proj.lat, proj.lon);
    }
  }

  /// Approximate monocular perspective offset from a normalized road-hazard
  /// bounding box (`[0..1]`).
  ///
  /// Assumptions & Limitations:
  /// - Assumes horizon around `y = 0.35` and bottom bumper line around `y = 0.96`.
  /// - Uses a quadratic curve mapping `[bottom=0.96 -> ~6m]` up to
  ///   `[bottom=0.35 -> ~45m]` ahead of the simulated vehicle.
  /// - Scales horizontal offset by rough road width (`6m` near, wider far).
  /// - **NOT calibrated metric distance or survey-grade geolocation.**
  static ({double forwardMeters, double lateralMeters})
      estimateHazardOffsetMeters(Rect normalizedBox) {
    const horizonY = 0.35;
    const nearY = 0.96;
    final bottom = normalizedBox.bottom.clamp(horizonY, nearY);
    final normDepth = ((nearY - bottom) / (nearY - horizonY)).clamp(0.0, 1.0);
    final forwardMeters = 6.0 + 39.0 * (normDepth * normDepth);
    final lateralNorm = (normalizedBox.center.dx - 0.5).clamp(-0.5, 0.5);
    final lateralMeters = lateralNorm * (6.0 + 0.25 * forwardMeters);
    return (forwardMeters: forwardMeters, lateralMeters: lateralMeters);
  }

  /// Projects a relative `(forwardMeters, lateralMeters)` offset from the
  /// simulated vehicle pose into an approximate LatLng coordinate.
  static LatLng projectRelativePosition({
    required LatLng vehiclePosition,
    required double headingDegrees,
    required double forwardMeters,
    required double lateralMeters,
  }) {
    final fwd = HazardStore.projectForwardCoordinate(
      vehiclePosition.latitude,
      vehiclePosition.longitude,
      headingDegrees,
      forwardMeters,
    );
    if (lateralMeters.abs() < 0.05) {
      return LatLng(fwd.lat, fwd.lon);
    }
    final sideBearing =
        (headingDegrees + (lateralMeters >= 0 ? 90.0 : 270.0)) % 360.0;
    final finalPt = HazardStore.projectForwardCoordinate(
      fwd.lat,
      fwd.lon,
      sideBearing,
      lateralMeters.abs(),
    );
    return LatLng(finalPt.lat, finalPt.lon);
  }

  /// Projects forward along the configured road polyline when available,
  /// falling back to straight heading projection if no route polyline exists.
  static LatLng projectAlongRouteOrHeading({
    required LatLng vehiclePosition,
    required double headingDegrees,
    required List<LatLng> routePolyline,
    required double currentDistanceMeters,
    required double forwardMeters,
    required double lateralMeters,
  }) {
    if (routePolyline.length >= 2) {
      final totalM = polylineTotalMeters(routePolyline);
      if (totalM > 0) {
        final targetD = currentDistanceMeters + forwardMeters;
        LatLng basePos;
        double baseHeading;
        if (targetD <= totalM) {
          final res = positionAlongPolyline(routePolyline, targetD);
          basePos = res.position;
          baseHeading = res.headingDegrees;
        } else {
          final endRes = positionAlongPolyline(routePolyline, totalM);
          baseHeading = endRes.headingDegrees;
          final extra = targetD - totalM;
          final fwd = HazardStore.projectForwardCoordinate(
            endRes.position.latitude,
            endRes.position.longitude,
            baseHeading,
            extra,
          );
          basePos = LatLng(fwd.lat, fwd.lon);
        }
        return projectRelativePosition(
          vehiclePosition: basePos,
          headingDegrees: baseHeading,
          forwardMeters: 0.0,
          lateralMeters: lateralMeters,
        );
      }
    }
    return projectRelativePosition(
      vehiclePosition: vehiclePosition,
      headingDegrees: headingDegrees,
      forwardMeters: forwardMeters,
      lateralMeters: lateralMeters,
    );
  }

  /// Automatically records a confirmed RoadGuard detection as an isolated
  /// DEMO-only hazard ahead along the simulated road route. If a matching hazard
  /// marker already exists at that location (manual DEMO, community, physical, or
  /// earlier session marker), suppresses duplicate creation and immediately
  /// shows an alert for the existing marker.
  Future<HazardRecord?> onConfirmedRoadHazard(
    TrackedRoadHazard track, {
    required DateTime observedAt,
    String? reporterId,
  }) async {
    if (!_isEnabled || !track.isConfirmed) return null;
    if (_recordedTrackIds.contains(track.trackId)) return null;

    await _ensureKnownHazardsLoaded();

    final sessionId = _activeSessionId ?? 'replay_manual';
    _activeSessionId ??= sessionId;

    final pos = currentPosition;
    final poly = _activePolyline();
    final offset = estimateHazardOffsetMeters(track.smoothedBox);
    final estLatLng = projectAlongRouteOrHeading(
      vehiclePosition: pos,
      headingDegrees: _currentHeadingDeg,
      routePolyline: poly,
      currentDistanceMeters: _traveledMeters,
      forwardMeters: offset.forwardMeters,
      lateralMeters: offset.lateralMeters,
    );

    // Check existing markers across BOTH session hazards and loaded map hazards
    final dedupKey = HazardRecord.buildDedupKey(
      track.hazardClass,
      estLatLng.latitude,
      estLatLng.longitude,
      simulated: true,
    );

    HazardRecord? matchedExisting;
    final allExisting = <HazardRecord>[
      ..._sessionHazards,
      ..._knownHazards,
    ];
    if (_sessionDedupKeys.contains(dedupKey)) {
      for (final h in allExisting) {
        if (h.dedupKey == dedupKey) {
          matchedExisting = h;
          break;
        }
      }
    }
    matchedExisting ??= _findNearbyExistingMarker(
      allExisting,
      track.hazardClass,
      estLatLng,
    );

    if (matchedExisting != null) {
      _recordedTrackIds.add(track.trackId);
      _raiseExistingMarkerAlert(matchedExisting, observedAt);
      return null;
    }

    _recordedTrackIds.add(track.trackId);
    _sessionDedupKeys.add(dedupKey);

    final desc = 'Video replay session=$sessionId @ ${_videoTimeSec.toStringAsFixed(1)}s '
        '(~${offset.forwardMeters.round()}m ahead, approx projection)';

    final record = await _hazardStore.insertDemoHazard(
      hazardClass: track.hazardClass,
      lat: estLatLng.latitude,
      lon: estLatLng.longitude,
      severity: track.hazardClass.baselineSeverity,
      confidence: track.meanConfidence,
      description: desc,
      reporterId: reporterId,
      source: 'demo',
      syncStatus: SyncStatus.localOnly,
      observedAt: observedAt,
    );

    _sessionHazards.add(record);
    _hazardRevision++;
    _evaluateProximity();
    notifyListeners();
    return record;
  }

  HazardRecord? _findNearbyExistingMarker(
    List<HazardRecord> candidates,
    RoadHazardClass hazardClass,
    LatLng estLatLng,
  ) {
    HazardRecord? closest;
    var bestDist = double.infinity;
    for (final existing in candidates) {
      if (existing.hazardClass != hazardClass) continue;
      final d = HazardStore.haversineMeters(
        existing.estimatedHazardLat,
        existing.estimatedHazardLon,
        estLatLng.latitude,
        estLatLng.longitude,
      );
      if (d <= duplicateRadiusMeters && d < bestDist) {
        bestDist = d;
        closest = existing;
      }
    }
    return closest;
  }

  void _raiseExistingMarkerAlert(HazardRecord existing, DateTime observedAt) {
    final pos = currentPosition;
    final distM = HazardStore.haversineMeters(
      pos.latitude,
      pos.longitude,
      existing.estimatedHazardLat,
      existing.estimatedHazardLon,
    );
    final alert = _proximityMonitor.buildAlert(existing, distM, observedAt);
    _activeProximityAlert = alert;
    _proximityWarningCount++;
    if (speakAlertsDirectly) {
      unawaited(
        _riskAlertService.announce(
          alert.toRiskAssessment(),
          enabled: _voiceEnabledProvider(),
        ),
      );
    }
    notifyListeners();
  }

  void _evaluateProximity({
    List<HazardRecord> extraHazards = const [],
  }) {
    final dedup = <String, HazardRecord>{};
    for (final h in _knownHazards) {
      dedup[h.dedupKey] = h;
    }
    for (final h in extraHazards) {
      dedup[h.dedupKey] = h;
    }
    for (final h in _sessionHazards) {
      dedup[h.dedupKey] = h;
    }
    final candidates = dedup.values.toList(growable: false);
    if (candidates.isEmpty) {
      _activeProximityAlert = null;
      return;
    }
    final pos = currentPosition;
    final res = _proximityMonitor.evaluate(
      vehicleLat: pos.latitude,
      vehicleLon: pos.longitude,
      headingDegrees: _currentHeadingDeg,
      hazards: candidates,
    );
    _activeProximityAlert = res.nearest;
    if (res.alertToAnnounce != null) {
      _proximityWarningCount++;
      if (speakAlertsDirectly) {
        unawaited(
          _riskAlertService.announce(
            res.alertToAnnounce!.toRiskAssessment(),
            enabled: _voiceEnabledProvider(),
          ),
        );
      }
    }
  }

  /// Clears ONLY simulated demo hazards generated during the current replay session.
  Future<int> clearCurrentSessionHazards() async {
    final sid = _activeSessionId;
    var deleted = 0;
    if (sid != null) {
      deleted = await _hazardStore.clearDemoHazardsBySession(sid);
      _knownHazards = _knownHazards
          .where((h) =>
              !(h.origin == HazardOrigin.demo &&
                  (h.description?.contains('session=$sid') ?? false)))
          .toList(growable: false);
    }
    _sessionHazards.clear();
    _sessionDedupKeys.clear();
    _recordedTrackIds.clear();
    _proximityWarningCount = 0;
    _activeProximityAlert = null;
    _hazardRevision++;
    _proximityMonitor.reset();
    notifyListeners();
    return deleted;
  }
}

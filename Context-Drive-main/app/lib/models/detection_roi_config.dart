import 'dart:ui';

import 'detected_object.dart';
import 'road_hazard.dart';

/// Configurable geometry and exclusion settings shared by the road-surface
/// hazard detector (RoadGuard) and the traffic/VRU sanitization stage.
///
/// All coordinates are normalized `[0..1]` in upright full-frame image space:
/// - `0.0` top / left
/// - `1.0` bottom / right
///
/// Defaults are intentionally conservative so genuine road hazards (near-range
/// potholes, speed breakers, and thin cracks) are never blindly cropped out.
class DetectionRoiConfig {
  /// Fraction of the upper frame excluded from RoadGuard inference (sky, trees,
  /// buildings).
  ///
  /// Default is `0.0` (full upright frame). Empirical replay on attached dashcam
  /// videos (`Car_approaching_road_pothole_28c0e085.mp4`) showed that cropping
  /// the top 30% gave **zero** letterbox resolution gain on landscape video
  /// (`0.600x` vs `0.600x`) while stripping horizon context and cutting pothole
  /// recall from `37` detections (`27/40` frames, first alert at `0.50 s`) down
  /// to `10` detections (`9/40` frames, first alert at `4.00 s`).
  /// Full frame also skips the Dart JPEG decode/crop/re-encode isolate cost.
  final double roadTopFraction;

  /// Optional static fraction excluded from the very bottom edge of the frame
  /// to mask the ego vehicle's bonnet/hood during dashcam playback.
  ///
  /// Default is `0.0` (disabled) so low-hood or bumper-mounted cameras never
  /// lose close-range potholes. Set to e.g. `0.10–0.18` when a vehicle bonnet
  /// occupies the bottom edge of the footage.
  final double bonnetBottomExcludeFraction;

  /// Optional horizontal margin trimmed equally from the left and right edges
  /// before RoadGuard resizing. Trimming e.g. `0.08–0.12` removes non-road
  /// sidewalks/curbs AND increases effective pixel density inside RoadGuard's
  /// square `512x512` letterboxed tensor (reducing gray padding waste).
  ///
  /// Default is `0.0` (full road width preserved).
  final double roadHorizontalMarginFraction;

  /// Whether heuristic bonnet false-detection filtering is active on traffic
  /// (`yolo26n`) bounding boxes.
  final bool filterOwnBonnetTrafficBoxes;

  /// Bottom-edge threshold for identifying a wide, flat rectangle along the
  /// bottom border as the ego vehicle's own bonnet/hood.
  final double bonnetHeuristicMinTop;
  final double bonnetHeuristicMinBottom;
  final double bonnetHeuristicMinWidth;
  final double bonnetHeuristicMaxHeight;

  /// Minimum normalized area for a traffic detection to avoid tiny noise specks.
  final double minVehicleBoxArea;
  final double minVruBoxArea;

  /// Maximum normalized area for a RoadGuard detection; larger regions almost
  /// always correspond to full-frame shadows, wet reflections, or hood glare.
  final double maxRoadHazardArea;

  /// Minimum normalized area for a RoadGuard detection. Raised from `0.00025`
  /// to `0.0015` to reject tiny road markings, paint chips, and texture specks.
  final double minRoadHazardArea;

  /// Road-plane sanity bounds for RoadGuard detections. Boxes whose bottom lies
  /// above [roadHazardMinBottom] (fences/trees/signs) or whose horizontal center
  /// sits within [roadHazardEdgeMargin] of the left/right edges (curbs/drains)
  /// are rejected as non-road artifacts.
  final double roadHazardMinBottom;
  final double roadHazardEdgeMargin;

  /// Per-class minimum detector confidence floors for RoadGuard.
  /// Potholes stay recall-first (`0.32`) because INT8 YOLOv8n scores visible
  /// mid-distance potholes at `0.32–0.44`. Crack classes remain strict to
  /// reject lane lines, tar seams, and dappled shadows.
  final double minPotholeConfidence;
  final double minSpeedBreakerConfidence;
  final double minTransverseCrackConfidence;
  final double minLongitudinalCrackConfidence;
  final double minAlligatorCrackConfidence;

  /// Pothole-specific geometry bounds allowing clearly visible mid-distance
  /// potholes slightly higher on the road plane than strict crack filters.
  final double minPotholeArea;
  final double potholeMinBottom;

  /// Stricter confirmation bar required before saving a road hazard onto the
  /// persistent Road Map (or community upload queue).
  final int mapPersistMinFrames;
  final double mapPersistMinConfidence;
  final int potholeMapPersistMinFrames;
  final double potholeMapPersistMinConfidence;

  /// Half-width around horizontal center (`x = 0.5`) considered the ego
  /// vehicle's forward driving corridor (`|cx - 0.5| <= egoCorridorHalfWidth`).
  final double egoCorridorHalfWidth;

  /// Minimum vertical bottom coordinate (`box.bottom`) for a traffic actor to
  /// be considered grounded on the forward road plane rather than sky/bridge.
  final double minGroundedBottom;

  /// Minimum detector confidence for non-VRU traffic detections before they
  /// enter tracking. VRUs retain a slightly lower floor for safety recall.
  final double minVehicleConfidence;
  final double minVruConfidence;

  const DetectionRoiConfig({
    this.roadTopFraction = 0.0,
    this.bonnetBottomExcludeFraction = 0.0,
    this.roadHorizontalMarginFraction = 0.0,
    this.filterOwnBonnetTrafficBoxes = true,
    this.bonnetHeuristicMinTop = 0.68,
    this.bonnetHeuristicMinBottom = 0.94,
    this.bonnetHeuristicMinWidth = 0.62,
    this.bonnetHeuristicMaxHeight = 0.32,
    this.minVehicleBoxArea = 0.0005,
    this.minVruBoxArea = 0.0003,
    this.maxRoadHazardArea = 0.65,
    this.minRoadHazardArea = 0.0015,
    this.roadHazardMinBottom = 0.42,
    this.roadHazardEdgeMargin = 0.08,
    this.minPotholeConfidence = 0.32,
    this.minSpeedBreakerConfidence = 0.45,
    this.minTransverseCrackConfidence = 0.48,
    this.minLongitudinalCrackConfidence = 0.52,
    this.minAlligatorCrackConfidence = 0.52,
    this.minPotholeArea = 0.0005,
    this.potholeMinBottom = 0.35,
    this.mapPersistMinFrames = 4,
    this.mapPersistMinConfidence = 0.58,
    this.potholeMapPersistMinFrames = 3,
    this.potholeMapPersistMinConfidence = 0.50,
    this.egoCorridorHalfWidth = 0.30,
    this.minGroundedBottom = 0.25,
    this.minVehicleConfidence = 0.30,
    this.minVruConfidence = 0.25,
  });

  /// Returns the minimum confidence required for a specific [RoadHazardClass].
  double minRoadConfidenceFor(RoadHazardClass hazardClass) =>
      switch (hazardClass) {
        RoadHazardClass.pothole => minPotholeConfidence,
        RoadHazardClass.speedBreaker => minSpeedBreakerConfidence,
        RoadHazardClass.transverseCrack => minTransverseCrackConfidence,
        RoadHazardClass.longitudinalCrack => minLongitudinalCrackConfidence,
        RoadHazardClass.alligatorCrack => minAlligatorCrackConfidence,
      };

  /// Returns `true` only when a confirmed road hazard is strong enough to be
  /// written onto the Road Map (and community upload queue).
  bool shouldPersistRoadHazard(TrackedRoadHazard track) {
    if (!track.isConfirmed) return false;
    if (track.corroboratedByImpact) return true;
    if (track.hazardClass == RoadHazardClass.pothole) {
      return track.visibleFrames >= potholeMapPersistMinFrames ||
          track.meanConfidence >= potholeMapPersistMinConfidence;
    }
    return track.visibleFrames >= mapPersistMinFrames ||
        track.meanConfidence >= mapPersistMinConfidence;
  }

  /// Preset tuned for windshield-mounted dashcams where a dark/squared bonnet
  /// occupies roughly the bottom 14% of the frame and far-side margins are
  /// mostly sidewalks or railings. Trimming 10% on each side noticeably boosts
  /// vertical pixel density inside RoadGuard's 512x512 letterbox tensor.
  static const DetectionRoiConfig dashcamWithBonnet = DetectionRoiConfig(
    roadTopFraction: 0.34,
    bonnetBottomExcludeFraction: 0.14,
    roadHorizontalMarginFraction: 0.10,
  );

  /// Normalized left coordinate of the RoadGuard crop window.
  double get roadCropLeft => roadHorizontalMarginFraction.clamp(0.0, 0.25);

  /// Normalized width of the RoadGuard crop window.
  double get roadCropWidth => (1.0 - 2.0 * roadCropLeft).clamp(0.50, 1.0);

  /// Normalized top coordinate of the RoadGuard crop window.
  double get roadCropTop => roadTopFraction.clamp(0.0, 0.60);

  /// Normalized bottom coordinate of the RoadGuard crop window (above bonnet).
  double get roadCropBottom =>
      (1.0 - bonnetBottomExcludeFraction.clamp(0.0, 0.35))
          .clamp(roadCropTop + 0.25, 1.0);

  /// Normalized height of the RoadGuard crop window.
  double get roadCropHeight => (roadCropBottom - roadCropTop).clamp(0.25, 1.0);

  /// Returns `true` if a crop should actually be performed.
  bool get requiresRoadCrop =>
      roadCropLeft > 0.005 ||
      roadCropTop > 0.005 ||
      roadCropBottom < 0.995;

  /// Returns a copy with updated `roadTopFraction` for legacy `roiBottomFraction`
  /// callers (`roiBottomFraction = 1.0 - roadTopFraction`).
  DetectionRoiConfig copyWith({
    double? roadTopFraction,
    double? bonnetBottomExcludeFraction,
    double? roadHorizontalMarginFraction,
    bool? filterOwnBonnetTrafficBoxes,
  }) =>
      DetectionRoiConfig(
        roadTopFraction: roadTopFraction ?? this.roadTopFraction,
        bonnetBottomExcludeFraction:
            bonnetBottomExcludeFraction ?? this.bonnetBottomExcludeFraction,
        roadHorizontalMarginFraction:
            roadHorizontalMarginFraction ?? this.roadHorizontalMarginFraction,
        filterOwnBonnetTrafficBoxes:
            filterOwnBonnetTrafficBoxes ?? this.filterOwnBonnetTrafficBoxes,
        bonnetHeuristicMinTop: bonnetHeuristicMinTop,
        bonnetHeuristicMinBottom: bonnetHeuristicMinBottom,
        bonnetHeuristicMinWidth: bonnetHeuristicMinWidth,
        bonnetHeuristicMaxHeight: bonnetHeuristicMaxHeight,
        minVehicleBoxArea: minVehicleBoxArea,
        minVruBoxArea: minVruBoxArea,
        maxRoadHazardArea: maxRoadHazardArea,
        minRoadHazardArea: minRoadHazardArea,
        roadHazardMinBottom: roadHazardMinBottom,
        roadHazardEdgeMargin: roadHazardEdgeMargin,
        minPotholeConfidence: minPotholeConfidence,
        minSpeedBreakerConfidence: minSpeedBreakerConfidence,
        minTransverseCrackConfidence: minTransverseCrackConfidence,
        minLongitudinalCrackConfidence: minLongitudinalCrackConfidence,
        minAlligatorCrackConfidence: minAlligatorCrackConfidence,
        minPotholeArea: minPotholeArea,
        potholeMinBottom: potholeMinBottom,
        mapPersistMinFrames: mapPersistMinFrames,
        mapPersistMinConfidence: mapPersistMinConfidence,
        potholeMapPersistMinFrames: potholeMapPersistMinFrames,
        potholeMapPersistMinConfidence: potholeMapPersistMinConfidence,
        egoCorridorHalfWidth: egoCorridorHalfWidth,
        minGroundedBottom: minGroundedBottom,
        minVehicleConfidence: minVehicleConfidence,
        minVruConfidence: minVruConfidence,
      );
}

/// Pure, unit-testable spatial & geometric validation helpers preventing own-hood
/// misclassifications, sky/noise boxes, and off-path "vehicle ahead" alerts.
abstract final class DetectionSanitizer {
  /// Detects boxes that geometrically match the ego vehicle's own bonnet/hood
  /// sitting flush along the lower border of the dashcam frame.
  ///
  /// A genuine close vehicle directly ahead extends well above the lower third
  /// of the frame (tall height / smaller `top`), whereas an ego bonnet is a wide,
  /// relatively flat region pinned to the bottom edge.
  static bool isLikelyOwnBonnetBox(
    Rect box, {
    DetectionRoiConfig config = const DetectionRoiConfig(),
  }) {
    if (!config.filterOwnBonnetTrafficBoxes) return false;
    final width = box.width;
    final height = box.height;
    if (width <= 0 || height <= 0) return false;

    final wideFlatBottomStrip = box.bottom >= config.bonnetHeuristicMinBottom &&
        box.top >= config.bonnetHeuristicMinTop &&
        width >= config.bonnetHeuristicMinWidth &&
        height <= config.bonnetHeuristicMaxHeight;
    if (wideFlatBottomStrip) return true;

    // Also reject detections wholly contained within an explicit static bonnet mask.
    if (config.bonnetBottomExcludeFraction > 0.0) {
      final bonnetLine = config.roadCropBottom;
      if (box.top >= bonnetLine - 0.02) return true;
    }

    return false;
  }

  /// Validates a normalized traffic/VRU bounding box before tracking.
  /// Returns `null` if the box should be rejected as noise, sky artifact, or
  /// ego-vehicle bonnet.
  static Rect? sanitizeTrafficBox(
    Rect rawBox, {
    required RoadObjectType type,
    required double confidence,
    DetectionRoiConfig config = const DetectionRoiConfig(),
  }) {
    if (rawBox.left.isNaN ||
        rawBox.top.isNaN ||
        rawBox.right.isNaN ||
        rawBox.bottom.isNaN) {
      return null;
    }
    final left = rawBox.left.clamp(0.0, 1.0).toDouble();
    final top = rawBox.top.clamp(0.0, 1.0).toDouble();
    final right = rawBox.right.clamp(0.0, 1.0).toDouble();
    final bottom = rawBox.bottom.clamp(0.0, 1.0).toDouble();
    if (right <= left || bottom <= top) return null;

    final box = Rect.fromLTRB(left, top, right, bottom);
    final area = box.width * box.height;

    if (type == RoadObjectType.roadVehicle) {
      if (confidence < config.minVehicleConfidence) return null;
      if (area < config.minVehicleBoxArea) return null;
      // Reject absurdly thin vertical/horizontal slivers or sky-only artifacts.
      if (box.height < 0.015 || box.width < 0.015) return null;
      if (bottom < config.minGroundedBottom && area < 0.015) return null;
      if (isLikelyOwnBonnetBox(box, config: config)) return null;
      return box;
    }

    if (type == RoadObjectType.vulnerableRoadUser) {
      if (confidence < config.minVruConfidence) return null;
      if (area < config.minVruBoxArea) return null;
      if (box.height < 0.02 || box.width < 0.008) return null;
      if (isLikelyOwnBonnetBox(box, config: config)) return null;
      return box;
    }

    return box;
  }

  /// Filters raw [DetectedObject] lists cleanly before tracker ingestion.
  static List<DetectedObject> sanitizeTrafficDetections(
    Iterable<DetectedObject> detections, {
    DetectionRoiConfig config = const DetectionRoiConfig(),
  }) {
    final out = <DetectedObject>[];
    for (final d in detections) {
      if (!d.isTrafficActor) continue;
      final cleanBox = sanitizeTrafficBox(
        d.boundingBox,
        type: d.type,
        confidence: d.confidence,
        config: config,
      );
      if (cleanBox == null) continue;
      out.add(DetectedObject(
        label: d.label,
        rawLabel: d.rawLabel,
        trackingGroup: d.trackingGroup,
        confidence: d.confidence,
        boundingBox: cleanBox,
        trackingId: d.trackingId,
        type: d.type,
      ));
    }
    return out;
  }

  /// Validates an un-mapped RoadGuard hazard box against bonnet masking,
  /// road-plane geometry, edge lane-marking artifacts, and full-frame shadows.
  static bool isValidRoadHazardBox(
    Rect box, {
    required RoadHazardClass hazardClass,
    DetectionRoiConfig config = const DetectionRoiConfig(),
  }) {
    final area = box.width * box.height;
    final isPothole = hazardClass == RoadHazardClass.pothole;
    final minArea = isPothole ? config.minPotholeArea : config.minRoadHazardArea;
    final minBottom =
        isPothole ? config.potholeMinBottom : config.roadHazardMinBottom;
    if (area < minArea || area > config.maxRoadHazardArea) {
      return false;
    }
    // Reject detections floating above the road plane or hugging curb margins.
    if (box.bottom < minBottom) {
      return false;
    }
    final cx = box.center.dx;
    if (cx < config.roadHazardEdgeMargin || cx > 1.0 - config.roadHazardEdgeMargin) {
      return false;
    }
    // Reject boxes located mostly inside the explicit static bonnet mask.
    if (config.bonnetBottomExcludeFraction > 0.0) {
      final bonnetLine = config.roadCropBottom;
      if (box.top >= bonnetLine - 0.01) return false;
      final visibleAboveBonnet = (bonnetLine - box.top).clamp(0.0, box.height);
      if (visibleAboveBonnet / box.height < 0.45) return false;
    }
    // Allow clearly visible mid-distance potholes while still rejecting razor lines.
    if (isPothole && (box.width < 0.016 || box.height < 0.014)) {
      return false;
    }
    // Reject very thin straight markings near side lane boundaries misclassified
    // as longitudinal cracks.
    if (hazardClass == RoadHazardClass.longitudinalCrack &&
        box.width < 0.035 &&
        (cx < 0.16 || cx > 0.84)) {
      return false;
    }
    return true;
  }

  /// Checks whether a tracked traffic actor occupies or is actively converging
  /// into the ego vehicle's forward driving path.
  ///
  /// Uses horizontal bearing, box-footprint overlap with the ego corridor,
  /// groundedness on the road plane, and inward cut-in velocity so parked cars,
  /// roadside objects, and adjacent-lane vehicles are not treated as directly ahead.
  static bool isInEgoForwardPath(
    Rect box, {
    Offset meanVelocity = Offset.zero,
    DetectionRoiConfig config = const DetectionRoiConfig(),
  }) {
    final bearing = box.center.dx - 0.5;
    final halfCorridor = config.egoCorridorHalfWidth;
    final centeredInPath = bearing.abs() <= halfCorridor;
    final grounded = box.bottom >= config.minGroundedBottom;
    if (!grounded) return false;

    if (centeredInPath) return true;

    // A wide vehicle straddling the ego lane edge overlaps the central corridor.
    final egoLeft = 0.5 - halfCorridor * 0.65;
    final egoRight = 0.5 + halfCorridor * 0.65;
    final overlap =
        (box.right < egoRight ? box.right : egoRight) -
        (box.left > egoLeft ? box.left : egoLeft);
    final significantOverlap = overlap > 0.04 &&
        box.width > 0 &&
        (overlap / box.width) >= 0.30;
    if (significantOverlap) return true;

    // Off-center vehicle actively cutting inward toward the ego centerline.
    final cuttingIn = bearing.abs() <= 0.44 && (bearing * meanVelocity.dx) < -0.03;
    return cuttingIn;
  }
}

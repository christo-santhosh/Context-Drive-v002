import 'dart:math' as math;

import '../models/context_vector.dart';
import '../models/hazard_record.dart';
import '../models/road_hazard.dart';
import 'hazard_store.dart';

/// Proximity-based early warning emitted when a real or simulated vehicle
/// approaches a mapped road-surface hazard.
///
/// Explicitly GPS-proximity-based (NOT metric TTC or lane-level guidance).
class ProximityHazardAlert {
  final HazardRecord hazard;
  final double distanceMeters;
  final bool isUrgent;
  final RiskLevel level;
  final String title;
  final String message;
  final DateTime triggeredAt;

  const ProximityHazardAlert({
    required this.hazard,
    required this.distanceMeters,
    required this.isUrgent,
    required this.level,
    required this.title,
    required this.message,
    required this.triggeredAt,
  });

  /// Converts into a standard [RiskAssessment] so existing [RiskAlertService]
  /// TTS and cooldown logic can be reused directly.
  ///
  /// Voice alerts are intentionally kept short and direct (no origin prefix
  /// like "simulated" and no approximate distance wording).
  RiskAssessment toRiskAssessment() {
    final shortVoice = '${hazard.hazardClass.displayName} ahead. Slow down.';
    return RiskAssessment(
      level: level,
      roadRiskLevel: level,
      dataQualityStatus: hazard.origin == HazardOrigin.demo
          ? AssessmentDataQuality.limited
          : AssessmentDataQuality.good,
      whatHappened: message,
      whyExplanation:
          'GPS proximity check detected a ${hazard.origin.name} ${hazard.hazardClass.displayName.toLowerCase()} '
          'approximately ${distanceMeters.round()} m away.',
      recommendation: 'Slow down and watch the road ahead.',
      primaryReason: 'Approaching mapped ${hazard.hazardClass.displayName}',
      primaryDomain: 'road',
      explanation: AlertExplanation(
        level: level,
        domain: 'road',
        hazardClass: hazard.hazardClass.displayName,
        title: title,
        direction: 'ahead',
        approachDescription: '~${distanceMeters.round()} m away (GPS proximity)',
        trackedDuration: null,
        detectionConfidence: hazard.confidence,
        visualMessage: message,
        audioMessage: shortVoice,
        recommendedAction: 'Slow down and watch the road ahead.',
        isPassive: false,
      ),
    );
  }
}

/// Evaluates upcoming mapped road hazards relative to a real or simulated
/// vehicle position with per-hazard cooldowns to prevent repeated alerts.
class HazardProximityMonitor {
  HazardProximityMonitor({
    this.warningRadiusMeters = 120.0,
    this.urgentRadiusMeters = 45.0,
    this.maxBearingOffsetDegrees = 75.0,
    this.repeatCooldown = const Duration(seconds: 20),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final double warningRadiusMeters;
  final double urgentRadiusMeters;
  final double maxBearingOffsetDegrees;
  final Duration repeatCooldown;
  final DateTime Function() _clock;

  final Map<String, DateTime> _lastWarnedAt = {};
  final Set<String> _urgentSent = {};

  /// Checks [hazards] against `(vehicleLat, vehicleLon)` and optional [headingDegrees].
  /// Returns the closest hazard currently within [warningRadiusMeters] and
  /// whether it should fire a new alert/TTS notification (respecting cooldowns).
  ({ProximityHazardAlert? nearest, ProximityHazardAlert? alertToAnnounce})
      evaluate({
    required double vehicleLat,
    required double vehicleLon,
    double? headingDegrees,
    required List<HazardRecord> hazards,
    DateTime? nowOverride,
  }) {
    final now = nowOverride ?? _clock();
    ProximityHazardAlert? closest;
    var closestDist = double.infinity;

    for (final h in hazards) {
      final dist = HazardStore.haversineMeters(
        vehicleLat,
        vehicleLon,
        h.estimatedHazardLat,
        h.estimatedHazardLon,
      );
      if (dist > warningRadiusMeters) continue;

      if (headingDegrees != null) {
        final targetBearing = bearingDegrees(
          vehicleLat,
          vehicleLon,
          h.estimatedHazardLat,
          h.estimatedHazardLon,
        );
        final diff = _angleDiff(headingDegrees, targetBearing);
        if (diff > maxBearingOffsetDegrees && dist > 18.0) continue;
      }

      if (dist < closestDist) {
        closestDist = dist;
        closest = buildAlert(h, dist, now);
      }
    }

    if (closest == null) {
      return (nearest: null, alertToAnnounce: null);
    }

    final key = closest.hazard.dedupKey;
    final last = _lastWarnedAt[key];
    final cooledDown = last == null || now.difference(last) >= repeatCooldown;
    final escalatedToUrgent = closest.isUrgent && !_urgentSent.contains(key);

    if (cooledDown || escalatedToUrgent) {
      _lastWarnedAt[key] = now;
      if (closest.isUrgent) _urgentSent.add(key);
      return (nearest: closest, alertToAnnounce: closest);
    }

    return (nearest: closest, alertToAnnounce: null);
  }

  ProximityHazardAlert buildAlert(
    HazardRecord h,
    double dist,
    DateTime now,
  ) {
    final urgent = dist <= urgentRadiusMeters;
    final isHighSev = h.severity >= 20;
    final level = urgent
        ? (isHighSev ? RiskLevel.critical : RiskLevel.high)
        : (isHighSev ? RiskLevel.high : RiskLevel.moderate);

    final originPrefix = switch (h.origin) {
      HazardOrigin.demo => '',
      HazardOrigin.community => 'Community',
      HazardOrigin.physical => 'Mapped',
    };
    final label = h.hazardClass.displayName;
    final title = originPrefix.isEmpty ? '$label Ahead' : '$originPrefix $label Ahead';
    final distText = '${dist.round()} m';
    final message = urgent
        ? (originPrefix.isEmpty
            ? '$label nearby (~$distText). Slow down.'
            : '$originPrefix ${label.toLowerCase()} nearby (~$distText). Slow down.')
        : (originPrefix.isEmpty
            ? 'Approaching ${label.toLowerCase()} (~$distText ahead).'
            : 'Approaching ${originPrefix.toLowerCase()} ${label.toLowerCase()} (~$distText ahead).');

    return ProximityHazardAlert(
      hazard: h,
      distanceMeters: dist,
      isUrgent: urgent,
      level: level,
      title: title,
      message: message,
      triggeredAt: now,
    );
  }

  void reset() {
    _lastWarnedAt.clear();
    _urgentSent.clear();
  }

  static double bearingDegrees(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    final phi1 = lat1 * math.pi / 180.0;
    final phi2 = lat2 * math.pi / 180.0;
    final dLon = (lon2 - lon1) * math.pi / 180.0;
    final y = math.sin(dLon) * math.cos(phi2);
    final x = math.cos(phi1) * math.sin(phi2) -
        math.sin(phi1) * math.cos(phi2) * math.cos(dLon);
    return (math.atan2(y, x) * 180.0 / math.pi + 360.0) % 360.0;
  }

  static double _angleDiff(double a, double b) {
    final d = ((a - b) % 360.0 + 360.0) % 360.0;
    return d > 180.0 ? 360.0 - d : d;
  }
}

import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import 'package:app/engine/risk_engine.dart';
import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/imu_service.dart';

void main() {
  group('Unified RiskEngine Cross-Domain & EvaluationMode Tests', () {
    final engine = RiskEngine();

    test('High traffic hazard without road hazards produces High traffic and Safe road score', () {
      final ctx = ContextVector(
        currentSpeed: 55.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.rain,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 1500,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        closestVehicleDistance: 0.14,
        isClosingIn: true,
        motion: MotionClassification.normal,
        roadHazard: RoadHazardAssessment.clear,
      );

      final res = engine.assessRisk(ctx);
      expect(res.level, RiskLevel.high);
      expect(res.trafficRiskLevel, RiskLevel.high);
      expect(res.roadRiskLevel, RiskLevel.low);
      expect(res.roadSafetyScore, 100.0);
    });

    test('Confirmed pothole + impact with empty traffic elevates road risk cleanly', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final roadTrack = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.35, 0.72, 0.60, 0.90),
        confidence: 0.88,
        firstSeen: t,
      )..visibleFrames = 3
       ..corroboratedByImpact = true;

      final rgEngine = RoadGuardRiskEngine();
      final roadAssessment = rgEngine.evaluate(
        trackedHazards: [roadTrack],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(
          dynamicAccelerationMps2: 7.0,
          bumpDetected: true,
          isAccelFresh: true,
          calibrationState: MountCalibrationState.fullyCalibrated,
          calibrationConfidence: 1.0,
        ),
        speedVariationKmh: 9.0,
        currentSpeedKmh: 44.0,
        corroboratedHazard: roadTrack,
      );

      final ctx = ContextVector(
        currentSpeed: 44.0,
        currentSpeedLimit: 50,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 0,
        closestVehicleDistance: 1.0,
        isClosingIn: false,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
      );

      // Proposed ContextDrive 2.0 escalates unified level from RoadGuard evidence
      final cd2 = engine.assessRisk(ctx);
      expect(cd2.level, anyOf(RiskLevel.high, RiskLevel.critical));
      expect(cd2.roadRiskLevel, anyOf(RiskLevel.high, RiskLevel.critical));
      expect(cd2.roadSafetyScore, lessThan(45.0));

      // Baseline A (ContextDrive v5.1) ignores RoadGuard domain completely
      final baselineA = engine.assessRisk(
        ContextVector(
          currentSpeed: 44.0,
          currentSpeedLimit: 50,
          weatherCategory: WeatherCategory.clear,
          daylightCondition: DaylightCondition.day,
          visibilityMeters: 10000,
          isWeatherAvailable: true,
          nearbyVehicles: 0,
          closestVehicleDistance: 1.0,
          isClosingIn: false,
          motion: MotionClassification.normal,
          roadHazard: roadAssessment,
          evaluationMode: EvaluationMode.contextDriveBaseline,
        ),
      );
      expect(baselineA.level, RiskLevel.low);
    });

    test('Simultaneous closing traffic + acute pothole + rain escalates cleanly to Critical', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final roadTrack = TrackedRoadHazard(
        trackId: 2,
        hazardClass: RoadHazardClass.speedBreaker,
        smoothedBox: const Rect.fromLTRB(0.25, 0.74, 0.75, 0.90),
        confidence: 0.90,
        firstSeen: t,
      )..visibleFrames = 3;

      final roadAssessment = RoadGuardRiskEngine().evaluate(
        trackedHazards: [roadTrack],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(
          dynamicAccelerationMps2: 5.5,
          isAccelFresh: true,
          calibrationState: MountCalibrationState.fullyCalibrated,
          calibrationConfidence: 1.0,
        ),
        speedVariationKmh: 8.0,
        currentSpeedKmh: 50.0,
        adverseWeather: true,
      );

      final ctx = ContextVector(
        currentSpeed: 50.0,
        currentSpeedLimit: 50,
        weatherCategory: WeatherCategory.rain,
        daylightCondition: DaylightCondition.night,
        visibilityMeters: 900,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        nearbyVrus: 1,
        closestVehicleDistance: 0.16,
        isClosingIn: true,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
        tempoRisk: TemporalRiskAssessment(
          sceneState: const TempoSceneState(
            objectCount: 2,
            corridorObjectCount: 2,
            sceneDensity: 0.4,
            maxRisk: 0.78,
            calibratedThreshold: 0.56,
            warningHypothesis: 3,
            warningAge: 3,
            warningActive: true,
            warningLevel: TempoWarningLevel.high,
            estimatedMemoryBytes: 832,
          ),
          entities: const [],
          interactions: const {},
        ),
      );

      final res = engine.assessRisk(ctx);
      expect(res.level, RiskLevel.critical);
      expect(res.activeEvents.length, greaterThanOrEqualTo(2));
    });

    test('Vehicle closing in + strong confirmed pothole keeps clean main text/TTS with Pothole visual badge only', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final pothole = TrackedRoadHazard(
        trackId: 9,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.32, 0.72, 0.62, 0.88),
        confidence: 0.86,
        firstSeen: t,
      )..visibleFrames = 3;

      final roadAssessment = RoadGuardRiskEngine().evaluate(
        trackedHazards: [pothole],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(),
        speedVariationKmh: 0.0,
        currentSpeedKmh: 45.0,
        adverseWeather: false,
      );

      final carEntity = TemporalEntityState(
        trackId: 1,
        objectClass: 'car',
        objectType: RoadObjectType.roadVehicle,
        firstSeen: t,
        lastSeen: t.add(const Duration(seconds: 2)),
        visibleFrames: 5,
        missedFrames: 0,
        status: EntityInteractionStatus.approaching,
        inForwardCorridor: true,
      )..confidenceHistory.add(0.92);

      final ctx = ContextVector(
        currentSpeed: 45.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        nearbyVrus: 0,
        closestVehicleDistance: 0.14,
        isClosingIn: true,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
        tempoRisk: TemporalRiskAssessment(
          sceneState: const TempoSceneState(
            objectCount: 1,
            corridorObjectCount: 1,
            sceneDensity: 0.3,
            maxRisk: 0.82,
            calibratedThreshold: 0.56,
            warningHypothesis: 3,
            warningAge: 3,
            warningActive: true,
            warningLevel: TempoWarningLevel.high,
            estimatedMemoryBytes: 420,
          ),
          entities: [carEntity],
          interactions: const {},
          highestRiskEntity: carEntity,
          explanation: const StructuredTrafficExplanation(
            levelLabel: 'HIGH',
            direction: 'front',
            objectClass: 'car',
            rateCategory: 'rapidly',
            closureRateNormalizedPerSec: 0.25,
            closureRatePxPerSec: 120,
            durationSeconds: 2.0,
            meanConfidence: 0.92,
            summary: 'HIGH risk: front car closing rapidly.',
          ),
        ),
      );

      final res = engine.assessRisk(ctx);
      expect(res.primaryDomain, 'traffic');
      expect(res.explanation, isNotNull);
      // Visual-only secondary badge present for high-confidence pothole (>=3 frames, >=0.55)
      expect(res.explanation!.secondaryHazardLabels, ['Pothole']);
      // Main alert text & TTS stay clean and short (no "Also: ...")
      expect(res.explanation!.visualMessage, isNot(contains('Also:')));
      expect(res.explanation!.audioMessage, isNot(contains('Also:')));
    });

    test('Weak pothole (<3 frames or <0.55 conf) does not attach secondary badge over main alert', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final weakPothole = TrackedRoadHazard(
        trackId: 12,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.32, 0.72, 0.62, 0.88),
        confidence: 0.42,
        firstSeen: t,
      )..visibleFrames = 2;

      final roadAssessment = RoadGuardRiskEngine().evaluate(
        trackedHazards: [weakPothole],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(),
        speedVariationKmh: 0.0,
        currentSpeedKmh: 45.0,
        adverseWeather: false,
      );

      final carEntity = TemporalEntityState(
        trackId: 1,
        objectClass: 'car',
        objectType: RoadObjectType.roadVehicle,
        firstSeen: t,
        lastSeen: t.add(const Duration(seconds: 2)),
        visibleFrames: 5,
        missedFrames: 0,
        status: EntityInteractionStatus.approaching,
        inForwardCorridor: true,
      )..confidenceHistory.add(0.90);

      final ctx = ContextVector(
        currentSpeed: 45.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        nearbyVrus: 0,
        closestVehicleDistance: 0.14,
        isClosingIn: true,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
        tempoRisk: TemporalRiskAssessment(
          sceneState: const TempoSceneState(
            objectCount: 1,
            corridorObjectCount: 1,
            sceneDensity: 0.3,
            maxRisk: 0.82,
            calibratedThreshold: 0.56,
            warningHypothesis: 3,
            warningAge: 3,
            warningActive: true,
            warningLevel: TempoWarningLevel.high,
            estimatedMemoryBytes: 420,
          ),
          entities: [carEntity],
          interactions: const {},
          highestRiskEntity: carEntity,
          explanation: const StructuredTrafficExplanation(
            levelLabel: 'HIGH',
            direction: 'front',
            objectClass: 'car',
            rateCategory: 'rapidly',
            closureRateNormalizedPerSec: 0.25,
            closureRatePxPerSec: 120,
            durationSeconds: 2.0,
            meanConfidence: 0.90,
            summary: 'HIGH risk: front car closing rapidly.',
          ),
        ),
      );

      final res = engine.assessRisk(ctx);
      expect(res.primaryDomain, 'traffic');
      expect(res.explanation!.secondaryHazardLabels, isEmpty);
    });

    test('Multiple road hazards together (Pothole + Speed Breaker) show max 1 secondary visual badge without altering text', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final pothole = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.30, 0.70, 0.55, 0.86),
        confidence: 0.88,
        firstSeen: t,
      )..visibleFrames = 3;
      final breaker = TrackedRoadHazard(
        trackId: 2,
        hazardClass: RoadHazardClass.speedBreaker,
        smoothedBox: const Rect.fromLTRB(0.20, 0.56, 0.80, 0.68),
        confidence: 0.84,
        firstSeen: t,
      )..visibleFrames = 3;

      final roadAssessment = RoadGuardRiskEngine().evaluate(
        trackedHazards: [pothole, breaker],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(),
        speedVariationKmh: 0.0,
        currentSpeedKmh: 40.0,
        adverseWeather: false,
      );

      final ctx = ContextVector(
        currentSpeed: 40.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 0,
        nearbyVrus: 0,
        closestVehicleDistance: 1.0,
        isClosingIn: false,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
      );

      final res = engine.assessRisk(ctx);
      expect(res.primaryDomain, 'road');
      expect(res.explanation, isNotNull);
      expect(res.explanation!.title, 'Speed Breaker Ahead');
      expect(res.explanation!.secondaryHazardLabels, ['Pothole']);
      expect(res.explanation!.visualMessage, isNot(contains('Also:')));
    });

    test('AlertExplanation.withSecondaryHazards enforces max 1 badge, skips empty lists, and deduplicates primary matches', () {
      const base = AlertExplanation(
        level: RiskLevel.high,
        domain: 'road',
        hazardClass: 'Pothole',
        title: 'Pothole Detected',
        visualMessage: 'Pothole detected ahead.',
        audioMessage: 'High risk. Pothole detected ahead.',
      );
      expect(identical(base, base.withSecondaryHazards(const [])), isTrue);
      expect(identical(base, base.withSecondaryHazards(const ['Pothole', 'pothole'])), isTrue);
      final one = base.withSecondaryHazards(const ['Speed Breaker', 'Alligator Crack']);
      expect(one.secondaryHazardLabels, ['Speed Breaker']);
      expect(one.visualMessage, 'Pothole detected ahead.');
      expect(one.audioMessage, 'High risk. Pothole detected ahead.');
    });
  });
}

import 'package:app/engine/risk_engine.dart';
import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/managers/risk_manager.dart';
import 'package:app/managers/road_hazard_tracker.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/detection_roi_config.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/models/tracked_object.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/imu_service.dart';
import 'package:app/services/road_hazard_detector_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/sensors/method'),
      (call) async => null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('contextdrive/voice_alerts'),
      (call) async => null,
    );
  });

  RiskManager makeRiskManager({DetectionRoiConfig? roiConfig}) {
    final rm = RiskManager(
      GpsService(),
      WeatherService(),
      TimeContextService(),
      CarlaDemoService(),
    )..persistenceEnabled = false;
    if (roiConfig != null) {
      rm.setRoiConfig(roiConfig);
    }
    return rm;
  }

  group('1. Own Vehicle Bonnet Filtering & Masking', () {
    test('Rejects wide flat bonnet false detection along bottom edge', () {
      const bonnetBox = Rect.fromLTRB(0.05, 0.80, 0.95, 0.99);
      final sanitized = DetectionSanitizer.sanitizeTrafficBox(
        bonnetBox,
        type: RoadObjectType.roadVehicle,
        confidence: 0.72,
      );
      expect(sanitized, isNull);
      expect(DetectionSanitizer.isLikelyOwnBonnetBox(bonnetBox), isTrue);
    });

    test('Preserves genuine close car ahead extending above lower third', () {
      const closeCarBox = Rect.fromLTRB(0.22, 0.35, 0.78, 0.96);
      final sanitized = DetectionSanitizer.sanitizeTrafficBox(
        closeCarBox,
        type: RoadObjectType.roadVehicle,
        confidence: 0.85,
      );
      expect(sanitized, isNotNull);
      expect(DetectionSanitizer.isLikelyOwnBonnetBox(closeCarBox), isFalse);
    });

    test('Static bonnet mask rejects hood artifact while keeping road pothole above mask', () {
      const cfg = DetectionRoiConfig.dashcamWithBonnet; // bonnet bottom 14% -> line at 0.86
      const hoodArtifact = Rect.fromLTRB(0.20, 0.87, 0.80, 0.99);
      const roadPothole = Rect.fromLTRB(0.38, 0.62, 0.56, 0.76);

      expect(
        DetectionSanitizer.isValidRoadHazardBox(
          hoodArtifact,
          hazardClass: RoadHazardClass.pothole,
          config: cfg,
        ),
        isFalse,
      );
      expect(
        DetectionSanitizer.isValidRoadHazardBox(
          roadPothole,
          hazardClass: RoadHazardClass.pothole,
          config: cfg,
        ),
        isTrue,
      );
    });
  });

  group('2 & 3. RoadGuard 2D ROI, Potholes, Cracks & Intermittent Tracking', () {
    test('2D ROI crop accurately un-maps detections into full-frame coordinates', () {
      final src = img.Image(width: 854, height: 480);
      img.fill(src, color: img.ColorRgb8(110, 110, 110));
      final jpg = Uint8List.fromList(img.encodeJpg(src, quality: 92));

      const cfg = DetectionRoiConfig.dashcamWithBonnet;
      final cropped = RoadHazardDetectorService.cropRoadRoiSync(
        jpg,
        leftFraction: cfg.roadCropLeft,
        topFraction: cfg.roadCropTop,
        widthFraction: cfg.roadCropWidth,
        heightFraction: cfg.roadCropHeight,
      );
      expect(cropped, isNotNull);

      final parsed = RoadHazardDetectorService.parseDetectionMaps(
        [
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.72,
            'normalizedBox': {'left': 0.25, 'top': 0.40, 'right': 0.55, 'bottom': 0.70},
          },
        ],
        observationTime: DateTime(2026, 12, 27),
        roiLeftNormalized: cropped!.leftNorm,
        roiTopNormalized: cropped.topNorm,
        roiWidthNormalized: cropped.widthNorm,
        roiHeightNormalized: cropped.heightNorm,
        roiConfig: cfg,
      );
      expect(parsed.length, 1);
      final b = parsed.first.boundingBox;
      expect(b.left, closeTo(cropped.leftNorm + 0.25 * cropped.widthNorm, 1e-4));
      expect(b.top, closeTo(cropped.topNorm + 0.40 * cropped.heightNorm, 1e-4));
      expect(b.right, closeTo(cropped.leftNorm + 0.55 * cropped.widthNorm, 1e-4));
      expect(b.bottom, closeTo(cropped.topNorm + 0.70 * cropped.heightNorm, 1e-4));
    });

    test('Rejects full-frame shadow/glare false positives and unconfirmed 1-frame pothole spike', () {
      final t0 = DateTime(2026, 12, 27, 10, 0);
      // Giant shadow occupying 80% of the frame is rejected before tracking
      final parsedShadow = RoadHazardDetectorService.parseDetectionMaps(
        [
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.65,
            'normalizedBox': {'left': 0.05, 'top': 0.05, 'right': 0.95, 'bottom': 0.95},
          },
        ],
        observationTime: t0,
      );
      expect(parsedShadow, isEmpty);

      // Single-frame pothole blip must not become primary acute hazard before confirmation
      final tracker = RoadHazardTracker(confirmationFrames: 2);
      final singleFrame = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.58,
          boundingBox: const Rect.fromLTRB(0.40, 0.65, 0.55, 0.76),
          observedAt: t0,
        ),
      ], observationTime: t0);
      final eval = RoadGuardRiskEngine().evaluate(
        trackedHazards: singleFrame,
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(),
        speedVariationKmh: 0.0,
      );
      expect(eval.primaryHazard, isNull);
    });

    test('All 3 crack classes stay passive on frame 1 and generate MODERATE alerts once confirmed', () {
      final t0 = DateTime(2026, 12, 27, 10, 0);
      final classes = [
        (0, 'Longitudinal Crack', RoadHazardClass.longitudinalCrack),
        (1, 'Transverse Crack', RoadHazardClass.transverseCrack),
        (2, 'Alligator Crack', RoadHazardClass.alligatorCrack),
      ];
      for (final (idx, name, expected) in classes) {
        final parsed = RoadHazardDetectorService.parseDetectionMaps(
          [
            {
              'classIndex': idx,
              'className': name,
              'confidence': 0.58,
              'normalizedBox': {'left': 0.35, 'top': 0.58, 'right': 0.60, 'bottom': 0.76},
            },
          ],
          observationTime: t0,
        );
        expect(parsed.single.hazardClass, expected);

        final tracker = RoadHazardTracker(confirmationFrames: 2);
        // Frame 1 (unconfirmed): scores safety passively, no interruptive alert
        var tracks = tracker.updateDetections(parsed, observationTime: t0);
        var roadEval = RoadGuardRiskEngine().evaluate(
          trackedHazards: tracks,
          rawDetections: parsed,
          sensorSnapshot: const SensorAnalyticsSnapshot(),
          speedVariationKmh: 0.0,
        );
        expect(roadEval.primaryHazard?.hazardClass, expected);
        expect(roadEval.improvedSafetyScore, lessThan(100.0));

        var risk = RiskEngine().assessRisk(ContextVector(
          currentSpeed: 40,
          currentSpeedLimit: 60,
          weatherCategory: WeatherCategory.clear,
          daylightCondition: DaylightCondition.day,
          visibilityMeters: 10000,
          isWeatherAvailable: true,
          nearbyVehicles: 0,
          closestVehicleDistance: 1.0,
          isClosingIn: false,
          motion: MotionClassification.normal,
          roadHazard: roadEval,
          tempoRisk: TemporalRiskAssessment.empty,
          evaluationMode: EvaluationMode.contextDrive2,
        ));
        expect(risk.level, RiskLevel.low);

        // Frame 2 (confirmed): generates corresponding road-damage alert independently of traffic
        tracks = tracker.updateDetections(parsed, observationTime: t0.add(const Duration(milliseconds: 500)));
        roadEval = RoadGuardRiskEngine().evaluate(
          trackedHazards: tracks,
          rawDetections: parsed,
          sensorSnapshot: const SensorAnalyticsSnapshot(),
          speedVariationKmh: 0.0,
        );
        risk = RiskEngine().assessRisk(ContextVector(
          currentSpeed: 40,
          currentSpeedLimit: 60,
          weatherCategory: WeatherCategory.clear,
          daylightCondition: DaylightCondition.day,
          visibilityMeters: 10000,
          isWeatherAvailable: true,
          nearbyVehicles: 0,
          closestVehicleDistance: 1.0,
          isClosingIn: false,
          motion: MotionClassification.normal,
          roadHazard: roadEval,
          tempoRisk: TemporalRiskAssessment.empty,
          evaluationMode: EvaluationMode.contextDrive2,
        ));
        expect(risk.level, RiskLevel.moderate);
        expect(risk.explanation?.title, '$name Detected');
      }
    });

    test('Containment NMS drops nested duplicate pothole boxes', () {
      final parsed = RoadHazardDetectorService.parseDetectionMaps(
        [
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.50,
            'normalizedBox': {'left': 0.25, 'top': 0.36, 'right': 0.58, 'bottom': 0.55},
          },
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.32,
            'normalizedBox': {'left': 0.27, 'top': 0.39, 'right': 0.45, 'bottom': 0.52},
          },
        ],
        observationTime: DateTime(2026, 12, 27, 10, 0),
      );
      expect(parsed.length, 1);
      expect(parsed.single.confidence, closeTo(0.50, 1e-6));
    });

    test('Full-frame replay of attached videos confirms pothole and alligator crack alerts without bonnet car alert', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime.now().subtract(const Duration(seconds: 2));

      // Car_driving_on_damaged_road_98edb397.mp4 sample sequence (bonnet + alligator crack)
      rm.updateDetections(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.76,
            boundingBox: const Rect.fromLTRB(0.00, 0.78, 0.99, 0.99),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0,
      );
      expect(rm.currentTracks, isEmpty); // own bonnet filtered

      rm.updateRoadHazardDetections(
        [
          RoadHazardDetection(
            hazardClass: RoadHazardClass.alligatorCrack,
            confidence: 0.81,
            boundingBox: const Rect.fromLTRB(0.18, 0.38, 0.68, 0.74),
            observedAt: t0,
          ),
        ],
        observationTime: t0,
      );
      rm.updateRoadHazardDetections(
        [
          RoadHazardDetection(
            hazardClass: RoadHazardClass.alligatorCrack,
            confidence: 0.78,
            boundingBox: const Rect.fromLTRB(0.17, 0.40, 0.72, 0.76),
            observedAt: t0.add(const Duration(milliseconds: 500)),
          ),
        ],
        observationTime: t0.add(const Duration(milliseconds: 500)),
      );
      rm.updateRoadHazardDetections(
        [
          RoadHazardDetection(
            hazardClass: RoadHazardClass.alligatorCrack,
            confidence: 0.75,
            boundingBox: const Rect.fromLTRB(0.15, 0.42, 0.76, 0.78),
            observedAt: t0.add(const Duration(milliseconds: 700)),
          ),
        ],
        observationTime: t0.add(const Duration(milliseconds: 700)),
      );
      expect(rm.currentAssessment.level, RiskLevel.moderate);
      expect(rm.currentAssessment.explanation?.title, 'Alligator Crack Detected');

      // Car_approaching_road_pothole_28c0e085.mp4 full-frame pothole sequence (t=0.00s..0.50s)
      final rm2 = makeRiskManager();
      addTearDown(rm2.dispose);
      rm2.updateRoadHazardDetections(
        [
          RoadHazardDetection(
            hazardClass: RoadHazardClass.pothole,
            confidence: 0.64,
            boundingBox: const Rect.fromLTRB(0.38, 0.31, 0.55, 0.38),
            observedAt: t0,
          ),
        ],
        observationTime: t0,
      );
      rm2.updateRoadHazardDetections(
        [
          RoadHazardDetection(
            hazardClass: RoadHazardClass.pothole,
            confidence: 0.50,
            boundingBox: const Rect.fromLTRB(0.38, 0.32, 0.56, 0.39),
            observedAt: t0.add(const Duration(milliseconds: 250)),
          ),
        ],
        observationTime: t0.add(const Duration(milliseconds: 250)),
      );
      rm2.updateRoadHazardDetections(
        [
          RoadHazardDetection(
            hazardClass: RoadHazardClass.pothole,
            confidence: 0.45,
            boundingBox: const Rect.fromLTRB(0.37, 0.33, 0.57, 0.41),
            observedAt: t0.add(const Duration(milliseconds: 400)),
          ),
        ],
        observationTime: t0.add(const Duration(milliseconds: 400)),
      );
      expect(rm2.currentAssessment.hasHazard, isTrue);
      expect(rm2.currentAssessment.explanation?.title, 'Pothole Detected');
    });

    test('Intermittent pothole survives a 1.5s gap at low RoadGuard scan rate', () {
      final tracker = RoadHazardTracker(confirmationFrames: 2);
      final t0 = DateTime(2026, 12, 27, 10, 0);
      tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.62,
          boundingBox: const Rect.fromLTRB(0.40, 0.55, 0.56, 0.66),
          observedAt: t0,
        ),
      ], observationTime: t0);

      // Single missed frame 1.0s later (typical at ~1 FPS RoadGuard stride)
      final tMiss = t0.add(const Duration(milliseconds: 1000));
      var tracks = tracker.updateDetections(const [], observationTime: tMiss);
      expect(tracks.length, 1);

      // Re-detected 1.6s after first observation -> confirms cleanly
      final tReturn = t0.add(const Duration(milliseconds: 1600));
      tracks = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.68,
          boundingBox: const Rect.fromLTRB(0.38, 0.62, 0.58, 0.76),
          observedAt: tReturn,
        ),
      ], observationTime: tReturn);
      expect(tracks.length, 1);
      expect(tracks.first.isConfirmed, isTrue);
    });
  });

  group('4. Preventing False Vehicle-Ahead Alerts & Stale Track Expiry', () {
    test('Empty road produces no vehicle-ahead warning', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime.now();
      rm.updateDetections(const [], observationTime: t0);
      expect(rm.currentTracks, isEmpty);
      expect(rm.contextVector.nearbyVehicles, 0);
      expect(rm.latestTempoRisk.warningLevel, TempoWarningLevel.safe);
      expect(RiskEngine().assessRisk(rm.contextVector).level, RiskLevel.low);
    });

    test('Stationary car straight ahead does NOT trigger false caution from sigmoid(0) baseline', () {
      final mem = TemporalRiskMemory(config: TempoRiskConfig.contextDrive2);
      final t0 = DateTime(2026, 12, 27, 10, 0);
      final track = TrackedObject(
        trackId: 1,
        type: RoadObjectType.roadVehicle,
        label: 'car',
        smoothedBox: const Rect.fromLTRB(0.42, 0.48, 0.58, 0.62),
        confidence: 0.90,
        lastSeen: t0,
      );
      late TemporalRiskAssessment res;
      for (int i = 1; i <= 10; i++) {
        final ts = t0.add(Duration(milliseconds: i * 100));
        track.updateWithDetection(
          DetectedObject(
            label: 'car',
            confidence: 0.90,
            boundingBox: const Rect.fromLTRB(0.42, 0.48, 0.58, 0.62),
            type: RoadObjectType.roadVehicle,
          ),
          ts,
        );
        res = mem.updateFromTracks([track], now: ts, egoSpeedKmh: 50.0);
      }
      expect(res.warningLevel, TempoWarningLevel.safe);
      expect(res.warningActive, isFalse);
    });

    test('Adjacent-lane vehicle never sets ego-path threat or triggers legacy fallback alert', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime.now().subtract(const Duration(milliseconds: 800));
      for (int i = 0; i < 6; i++) {
        final ts = t0.add(Duration(milliseconds: i * 100));
        rm.updateDetections(
          [
            DetectedObject(
              label: 'car',
              confidence: 0.92,
              boundingBox: Rect.fromLTRB(0.80, 0.50 + i * 0.02, 0.98, 0.72 + i * 0.02),
              type: RoadObjectType.roadVehicle,
            ),
          ],
          observationTime: ts,
        );
      }
      expect(rm.contextVector.closestVehicleDistance, 1.0);
      expect(rm.latestTempoRisk.warningLevel, TempoWarningLevel.safe);
      expect(RiskEngine().assessRisk(rm.contextVector).level, RiskLevel.low);
    });

    test('Vehicle disappearing from view is dropped from currentRisk counts immediately', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime.now().subtract(const Duration(milliseconds: 600));
      for (int i = 0; i < 4; i++) {
        final ts = t0.add(Duration(milliseconds: i * 100));
        rm.updateDetections(
          [
            DetectedObject(
              label: 'car',
              confidence: 0.90,
              boundingBox: Rect.fromLTRB(0.40 - i * 0.01, 0.45, 0.60 + i * 0.01, 0.72 + i * 0.02),
              type: RoadObjectType.roadVehicle,
            ),
          ],
          observationTime: ts,
        );
      }
      expect(rm.contextVector.nearbyVehicles, 1);

      // Next 2 frames empty -> immediately not counted in current frame & TempoRisk clears stale score
      rm.updateDetections(const [], observationTime: t0.add(const Duration(milliseconds: 450)));
      expect(rm.contextVector.nearbyVehicles, 0);
      rm.updateDetections(const [], observationTime: t0.add(const Duration(milliseconds: 550)));
      expect(rm.latestTempoRisk.warningLevel, TempoWarningLevel.safe);
    });

    test('Low-confidence vehicle noise below 0.30 is rejected before tracking', () {
      const box = Rect.fromLTRB(0.40, 0.50, 0.55, 0.65);
      final rejected = DetectionSanitizer.sanitizeTrafficBox(
        box,
        type: RoadObjectType.roadVehicle,
        confidence: 0.26,
      );
      expect(rejected, isNull);

      final acceptedVru = DetectionSanitizer.sanitizeTrafficBox(
        const Rect.fromLTRB(0.47, 0.52, 0.53, 0.70),
        type: RoadObjectType.vulnerableRoadUser,
        confidence: 0.26,
      );
      expect(acceptedVru, isNotNull);
    });
  });

  group('Strict Road-Damage Filtering & Map Persistence Bar', () {
    test('Applies per-class confidence thresholds and rejects road markings, specks, and above-horizon boxes', () {
      final t0 = DateTime(2026, 12, 28, 1, 30);
      final parsed = RoadHazardDetectorService.parseDetectionMaps(
        [
          // Longitudinal crack below 0.52 -> rejected
          {
            'classIndex': 0,
            'className': 'Longitudinal Crack',
            'confidence': 0.48,
            'normalizedBox': {'left': 0.40, 'top': 0.55, 'right': 0.48, 'bottom': 0.78},
          },
          // Alligator crack below 0.52 -> rejected
          {
            'classIndex': 2,
            'className': 'Alligator Crack',
            'confidence': 0.49,
            'normalizedBox': {'left': 0.35, 'top': 0.55, 'right': 0.62, 'bottom': 0.76},
          },
          // Pothole below 0.32 -> rejected
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.28,
            'normalizedBox': {'left': 0.42, 'top': 0.60, 'right': 0.54, 'bottom': 0.72},
          },
          // Above-horizon artifact (bottom < 0.35 for pothole) -> rejected
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.85,
            'normalizedBox': {'left': 0.42, 'top': 0.15, 'right': 0.55, 'bottom': 0.30},
          },
          // Tiny speck (area < 0.0005 for pothole) -> rejected
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.85,
            'normalizedBox': {'left': 0.48, 'top': 0.68, 'right': 0.495, 'bottom': 0.695},
          },
          // Thin side lane marking misclassified as longitudinal crack -> rejected
          {
            'classIndex': 0,
            'className': 'Longitudinal Crack',
            'confidence': 0.72,
            'normalizedBox': {'left': 0.10, 'top': 0.55, 'right': 0.125, 'bottom': 0.85},
          },
          // Clearly visible mid-distance pothole (0.36 conf, bottom=0.40) -> accepted!
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.36,
            'normalizedBox': {'left': 0.42, 'top': 0.34, 'right': 0.52, 'bottom': 0.40},
          },
        ],
        observationTime: t0,
      );
      expect(parsed.length, 1);
      expect(parsed.single.hazardClass, RoadHazardClass.pothole);
    });

    test('shouldPersistRoadHazard uses recall-balanced bar for potholes and strict bar for cracks', () {
      const cfg = DetectionRoiConfig();
      final t0 = DateTime(2026, 12, 28, 1, 30);

      // Pothole: 2 frames @ 0.40 -> alerts immediately, waits for 3rd frame / 0.50 conf for map pin
      final pTrack = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.42, 0.62, 0.56, 0.74),
        confidence: 0.40,
        firstSeen: t0,
      )..visibleFrames = 2;
      expect(pTrack.isConfirmed, isTrue);
      expect(cfg.shouldPersistRoadHazard(pTrack), isFalse);

      // Pothole: 3 frames @ 0.40 -> persists to map
      pTrack.visibleFrames = 3;
      expect(cfg.shouldPersistRoadHazard(pTrack), isTrue);

      // Crack: 3 frames @ 0.53 -> stays alert-only until 4 frames or >= 0.58 conf
      final cTrack = TrackedRoadHazard(
        trackId: 2,
        hazardClass: RoadHazardClass.longitudinalCrack,
        smoothedBox: const Rect.fromLTRB(0.42, 0.58, 0.50, 0.78),
        confidence: 0.53,
        firstSeen: t0,
      )..visibleFrames = 3;
      expect(cfg.shouldPersistRoadHazard(cTrack), isFalse);
      cTrack.visibleFrames = 4;
      expect(cfg.shouldPersistRoadHazard(cTrack), isTrue);
    });
  });
}

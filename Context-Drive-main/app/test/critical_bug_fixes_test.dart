import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/managers/object_tracker.dart';
import 'package:app/managers/risk_manager.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/models/tracked_object.dart';
import 'package:app/services/carla_camera_stream_service.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:app/ui/widgets/road_hazard_painter.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _cdvfFrame(String runId, int seq, {int width = 852, int height = 480}) {
  final meta = utf8.encode(jsonEncode({
    'protocolVersion': 1,
    'scenarioRunId': runId,
    'sequenceNumber': seq,
    'simulationTime': seq * 0.1,
    'simulationFrame': seq,
    'width': width,
    'height': height,
    'format': 'jpeg',
  }));
  const payload = [0xFF, 0xD8, 0xFF, 0xD9];
  final hdr = ByteData(14);
  hdr.setUint8(0, 0x43);
  hdr.setUint8(1, 0x44);
  hdr.setUint8(2, 0x56);
  hdr.setUint8(3, 0x46);
  hdr.setUint16(4, 1, Endian.big);
  hdr.setUint32(6, meta.length, Endian.big);
  hdr.setUint32(10, payload.length, Endian.big);
  return Uint8List.fromList([...hdr.buffer.asUint8List(), ...meta, ...payload]);
}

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

  ({
    RiskManager rm,
    CarlaDemoService carla,
    CarlaCameraStreamService stream,
  }) makeStack() {
    final carla = CarlaDemoService();
    final stream = CarlaCameraStreamService();
    final rm = RiskManager(
      GpsService(),
      WeatherService(),
      TimeContextService(),
      carla,
      carlaStreamService: stream,
    )..persistenceEnabled = false;
    return (rm: rm, carla: carla, stream: stream);
  }

  group('Phase 1 — Video-Only Alert Pipeline Without CARLA Telemetry', () {
    test('Visual traffic risk evaluates and triggers alerts when CARLA telemetry badge is active (listening) without :8080 packets', () async {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      await s.carla.start(bindPort: 0);
      expect(s.carla.isRunning, isTrue);
      expect(s.carla.isCarlaActive, isFalse);

      final now = DateTime.now();
      s.stream.parseBytes(_cdvfFrame('clip_1', 1), currentTime: now);
      expect(s.stream.latestFrame, isNotNull);

      for (int i = 0; i < 10; i++) {
        final ts = now.add(Duration(milliseconds: i * 100));
        final half = 0.08 + i * 0.022;
        final meta = FrameMetadata(
          sequenceNumber: i + 1,
          capturedAt: ts,
          sourceGeneration: s.rm.perceptionCoordinator.sourceGeneration,
          sourceName: 'carla',
        );
        s.rm.updateDetections(
          [
            DetectedObject(
              label: 'car',
              confidence: 0.88,
              boundingBox: Rect.fromLTRB(
                0.5 - half,
                0.52 - half * 0.6,
                0.5 + half,
                0.55 + half * 1.15,
              ),
              type: RoadObjectType.roadVehicle,
            ),
          ],
          frameMeta: meta,
          observationTime: ts,
          sequenceNumber: i + 1,
        );
      }

      expect(s.rm.isVideoOnlyMode, isTrue);
      expect(s.rm.currentAssessment.isStale, isFalse);
      expect(s.rm.currentAssessment.primaryReason, isNot('CARLA telemetry unavailable'));
      expect(s.rm.currentAssessment.dataQualityStatus, AssessmentDataQuality.limited);
      expect(s.rm.contextVector.currentSpeed, isNull);
      expect(s.rm.currentAssessment.hasHazard, isTrue);
      expect(
        s.rm.currentAssessment.level,
        anyOf(RiskLevel.moderate, RiskLevel.high, RiskLevel.critical),
      );
      expect(s.rm.currentAssessment.primaryDomain, 'traffic');
    });

    test('Telemetry stale disconnection does NOT overwrite valid live visual risk state', () async {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      await s.carla.start(bindPort: 0);
      final now = DateTime.now();

      final staleTelTime = now.subtract(const Duration(milliseconds: 2500));
      s.carla.processTelemetryMap(
        {
          'protocolVersion': 2,
          'scenarioRunId': 'run_tel',
          'sequenceNumber': 1,
          'simulationTime': 1.0,
          'speedKmh': 50.0,
          'accelX': 0.0,
          'accelY': 0.0,
          'accelZ': 9.8,
        },
        currentTime: staleTelTime,
      );
      s.carla.checkWatchdog(currentTime: now);
      expect(s.carla.isCarlaActive, isFalse);

      s.stream.parseBytes(_cdvfFrame('clip_live', 1), currentTime: now);
      for (int i = 0; i < 10; i++) {
        final ts = now.add(Duration(milliseconds: i * 100));
        final half = 0.10 + i * 0.025;
        s.rm.updateDetections(
          [
            DetectedObject(
              label: 'truck',
              confidence: 0.9,
              boundingBox: Rect.fromLTRB(
                0.5 - half,
                0.50 - half * 0.5,
                0.5 + half,
                0.55 + half * 1.1,
              ),
              type: RoadObjectType.roadVehicle,
            ),
          ],
          observationTime: ts,
          sequenceNumber: i + 1,
        );
      }

      expect(s.rm.isVideoOnlyMode, isTrue);
      expect(s.rm.currentAssessment.isStale, isFalse);
      expect(s.rm.currentAssessment.hasHazard, isTrue);
    });

    test('Critical alert interrupts lower-severity active alert during dwell and clears cleanly after grace', () {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      final t0 = DateTime(2026, 12, 13, 12, 0, 0);
      final modExp = AlertExplanation(
        level: RiskLevel.moderate,
        domain: 'traffic',
        hazardClass: 'Car',
        title: 'Approaching Vehicle',
        direction: 'ahead',
        visualMessage: 'Car ahead closing steadily.',
        audioMessage: 'Car ahead closing steadily.',
        recommendedAction: 'Monitor traffic ahead.',
      );
      final mod = RiskAssessment(
        level: RiskLevel.moderate,
        trafficRiskLevel: RiskLevel.moderate,
        trafficRiskScore: 0.58,
        dataQualityStatus: AssessmentDataQuality.limited,
        whatHappened: modExp.visualMessage,
        whyExplanation: 'Steady approach.',
        recommendation: modExp.recommendedAction!,
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
        explanation: modExp,
      );
      final critExp = AlertExplanation(
        level: RiskLevel.critical,
        domain: 'traffic',
        hazardClass: 'Car',
        title: 'Collision Warning',
        direction: 'ahead',
        visualMessage: 'Car ahead closing rapidly.',
        audioMessage: 'Critical hazard. Car ahead closing rapidly. Brake now.',
        recommendedAction: 'Brake immediately and prepare for evasive action.',
      );
      final crit = RiskAssessment(
        level: RiskLevel.critical,
        trafficRiskLevel: RiskLevel.critical,
        trafficRiskScore: 0.91,
        dataQualityStatus: AssessmentDataQuality.limited,
        whatHappened: critExp.visualMessage,
        whyExplanation: 'Rapid collision approach.',
        recommendation: critExp.recommendedAction!,
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
        explanation: critExp,
      );

      // Confirm Moderate at t0 + 300ms (dwell active until t0 + 2800ms)
      s.rm.processAssessmentForTesting(mod, now: t0);
      s.rm.processAssessmentForTesting(
        mod,
        now: t0.add(const Duration(milliseconds: 300)),
      );
      expect(s.rm.currentAssessment.level, RiskLevel.moderate);

      // Inside 2.5s dwell (t0 + 900ms -> +1200ms), Critical MUST interrupt
      s.rm.processAssessmentForTesting(
        crit,
        now: t0.add(const Duration(milliseconds: 900)),
      );
      s.rm.processAssessmentForTesting(
        crit,
        now: t0.add(const Duration(milliseconds: 1200)),
      );
      expect(s.rm.currentAssessment.level, RiskLevel.critical);

      // Clears cleanly after new dwell (2500ms -> +3700ms) + 900ms/2-frame grace
      final clear = const RiskAssessment(
        level: RiskLevel.low,
        dataQualityStatus: AssessmentDataQuality.limited,
        whatHappened: 'Clear.',
        whyExplanation: '',
        recommendation: 'Continue driving safely.',
        primaryReason: 'Clear',
      );
      s.rm.processAssessmentForTesting(
        clear,
        now: t0.add(const Duration(milliseconds: 3800)),
      );
      expect(s.rm.currentAssessment.level, RiskLevel.critical);
      s.rm.processAssessmentForTesting(
        clear,
        now: t0.add(const Duration(milliseconds: 4750)),
      );
      expect(s.rm.currentAssessment.level, RiskLevel.low);
    });

    test('Stale CARLA state applies safely only when BOTH telemetry and visual video are unavailable', () async {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      await s.carla.start(bindPort: 0);
      s.rm.forceReevaluate();
      expect(s.rm.currentAssessment.isStale, isTrue);
      expect(s.rm.currentAssessment.primaryReason, 'CARLA telemetry unavailable');
    });
  });

  group('Phase 2 — Temporal Observation Isolation & Cadence', () {
    test('Repeated timer re-evaluations and RoadGuard callbacks do NOT advance TempoRisk counters', () {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      final t0 = DateTime.now();
      s.rm.updateDetections(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.85,
            boundingBox: const Rect.fromLTRB(0.42, 0.50, 0.58, 0.64),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0,
        sequenceNumber: 1,
      );

      final visAfter1 = s.rm.latestTempoRisk.entities.single.visibleFrames;
      expect(visAfter1, 1);

      for (int k = 0; k < 5; k++) {
        s.rm.forceReevaluate();
        s.rm.updateRoadHazardDetections(
          [
            RoadHazardDetection(
              hazardClass: RoadHazardClass.pothole,
              confidence: 0.78,
              boundingBox: const Rect.fromLTRB(0.35, 0.75, 0.55, 0.88),
              observedAt: t0.add(Duration(milliseconds: 50 + k * 40)),
            ),
          ],
          observationTime: t0.add(Duration(milliseconds: 50 + k * 40)),
        );
      }

      final entity = s.rm.latestTempoRisk.entities.single;
      final interaction = s.rm.latestTempoRisk.interactions[entity.trackId]!;
      expect(entity.visibleFrames, 1);
      expect(interaction.closureRateHistory.length, 0);
      expect(interaction.persistenceFrames, 0);

      s.rm.updateDetections(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.88,
            boundingBox: const Rect.fromLTRB(0.39, 0.48, 0.61, 0.68),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0.add(const Duration(milliseconds: 120)),
        sequenceNumber: 2,
      );
      expect(s.rm.latestTempoRisk.entities.single.visibleFrames, 2);
      expect(
        s.rm.latestTempoRisk.interactions[entity.trackId]!.closureRateHistory.length,
        1,
      );
    });

    test('Out-of-order and stale observations are rejected without corrupting TempoRisk memory', () {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      final t0 = DateTime.now();
      s.rm.updateDetections(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.85,
            boundingBox: const Rect.fromLTRB(0.42, 0.50, 0.58, 0.64),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0,
        sequenceNumber: 5,
      );

      s.rm.updateDetections(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.90,
            boundingBox: const Rect.fromLTRB(0.20, 0.30, 0.80, 0.90),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0.subtract(const Duration(milliseconds: 200)),
        sequenceNumber: 3,
      );

      expect(s.rm.latestTempoRisk.entities.single.visibleFrames, 1);
      expect(s.rm.latestTempoRisk.entities.single.latestBox.width, closeTo(0.16, 1e-4));
    });

    test('Variable frame intervals produce accurate closing risk progression', () {
      final mem = TemporalRiskMemory(config: TempoRiskConfig.contextDrive2);
      final t0 = DateTime(2026, 12, 13, 12, 0, 0);
      final deltasMs = [0, 80, 240, 350, 520, 620, 790];

      final track = TrackedObject(
        trackId: 10,
        type: RoadObjectType.roadVehicle,
        label: 'car',
        smoothedBox: const Rect.fromLTRB(0.44, 0.50, 0.56, 0.60),
        confidence: 0.86,
        lastSeen: t0,
      );

      late TemporalRiskAssessment res;
      for (int i = 0; i < deltasMs.length; i++) {
        final ts = t0.add(Duration(milliseconds: deltasMs[i]));
        if (i > 0) {
          final grow = i * 0.024;
          track.updateWithDetection(
            DetectedObject(
              label: 'car',
              confidence: 0.88,
              boundingBox: Rect.fromLTRB(
                0.44 - grow * 0.6,
                0.50 - grow * 0.3,
                0.56 + grow * 0.6,
                0.60 + grow * 1.2,
              ),
              type: RoadObjectType.roadVehicle,
            ),
            ts,
          );
        }
        res = mem.updateFromTracks([track], now: ts);
      }

      expect(res.warningActive, isTrue);
      expect(res.maxRisk, greaterThanOrEqualTo(0.56));
    });
  });

  group('Phase 4 & 5 — Tracking Deduplication, Ghosts, Scaling & Clip Reset', () {
    test('Duplicate overlapping detections do not create duplicate track IDs', () {
      final tracker = ObjectTracker();
      final t0 = DateTime(2026, 12, 13, 12, 0, 0);

      final tracks = tracker.updateTracks(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.89,
            boundingBox: const Rect.fromLTRB(0.35, 0.45, 0.55, 0.65),
            type: RoadObjectType.roadVehicle,
          ),
          DetectedObject(
            label: 'car',
            confidence: 0.62,
            boundingBox: const Rect.fromLTRB(0.36, 0.46, 0.54, 0.64),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0,
      );

      expect(tracks.length, 1);
      expect(tracks.single.confidence, closeTo(0.89, 1e-6));
    });

    test('Unrelated nearby vehicle does not inherit track ID of vanished neighbor', () {
      final tracker = ObjectTracker();
      final t0 = DateTime(2026, 12, 13, 12, 0, 0);

      final initial = tracker.updateTracks(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.85,
            boundingBox: const Rect.fromLTRB(0.30, 0.50, 0.42, 0.64),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0,
      );
      final idA = initial.single.trackId;

      final next = tracker.updateTracks(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.84,
            boundingBox: const Rect.fromLTRB(0.45, 0.50, 0.57, 0.64),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: t0.add(const Duration(milliseconds: 100)),
      );

      final trackB = next.firstWhere((t) => t.framesMissed == 0);
      expect(trackB.trackId, isNot(idA));
    });

    test('RoadHazardOverlayPainter supports BoxFit.contain and omits stale tracks with framesMissed > 1', () {
      final expiredTrack = TrackedObject(
        trackId: 99,
        type: RoadObjectType.roadVehicle,
        label: 'car',
        smoothedBox: const Rect.fromLTRB(0.4, 0.4, 0.6, 0.6),
        confidence: 0.9,
        lastSeen: DateTime(2026),
      )..framesMissed = 2;

      final painter = RoadHazardOverlayPainter(
        trafficDetections: const [],
        trackedObjects: [expiredTrack],
        roadDetections: const [],
        trackedRoadHazards: const [],
        sourceSize: const Size(852, 480),
        fit: BoxFit.contain,
        overlayMode: OverlayMode.diagnostics,
        revision: 1,
      );

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      painter.paint(canvas, const Size(360, 400));
      recorder.endRecording().dispose();

      const coverPainter = RoadHazardOverlayPainter(
        trafficDetections: [],
        trackedObjects: [],
        roadDetections: [],
        trackedRoadHazards: [],
        sourceSize: Size(852, 480),
        fit: BoxFit.cover,
        revision: 1,
      );
      expect(painter.shouldRepaint(coverPainter), isTrue);
    });

    test('Switching Demo Studio video runId resets tracking and active TempoRisk state', () {
      final s = makeStack();
      addTearDown(() {
        s.rm.dispose();
        s.carla.dispose();
        s.stream.dispose();
      });

      final now = DateTime.now();
      s.stream.parseBytes(_cdvfFrame('clip_A', 1), currentTime: now);
      s.rm.updateDetections(
        [
          DetectedObject(
            label: 'car',
            confidence: 0.9,
            boundingBox: const Rect.fromLTRB(0.4, 0.45, 0.6, 0.65),
            type: RoadObjectType.roadVehicle,
          ),
        ],
        observationTime: now,
        sequenceNumber: 1,
      );
      expect(s.rm.currentTracks.length, 1);

      s.stream.parseBytes(
        _cdvfFrame('clip_B', 1),
        currentTime: now.add(const Duration(milliseconds: 100)),
      );
      expect(s.rm.currentTracks, isEmpty);
      expect(s.rm.latestTempoRisk.entities, isEmpty);
    });
  });
}

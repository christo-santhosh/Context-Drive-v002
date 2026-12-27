import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:app/managers/risk_manager.dart';
import 'package:app/models/frame_metadata.dart';
import 'package:app/models/hazard_record.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_camera_stream_service.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/demo_replay_sync_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/hazard_store.dart';
import 'package:app/services/risk_alert_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List _buildCdvfWithMapSync({
  required String runId,
  required int seq,
  required double simTime,
  required String playbackState,
}) {
  final meta = utf8.encode(jsonEncode({
    'protocolVersion': 1,
    'scenarioRunId': runId,
    'sequenceNumber': seq,
    'simulationTime': simTime,
    'simulationFrame': seq,
    'width': 854,
    'height': 480,
    'format': 'jpeg',
    'mapSyncEnabled': true,
    'playbackState': playbackState,
    'simulatedSpeedKmh': 36.0,
    'simStartLat': 12.9716,
    'simStartLon': 77.5946,
    'simDestLat': 12.9746,
    'simDestLon': 77.5946,
  }));
  final payload = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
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
  sqfliteFfiInit();

  final spoken = <String>[];

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('contextdrive/voice_alerts'),
      (call) async {
        if (call.method == 'speak') {
          spoken.add('${(call.arguments as Map)['message']}');
        }
        return null;
      },
    );
  });

  setUp(() => spoken.clear());

  Future<({HazardStore store, Directory tmp})> makeIsolatedStore() async {
    final tmp = await Directory.systemTemp.createTemp('cd_replay_sync_');
    final store = HazardStore(
      databaseFactoryOverride: databaseFactoryFfi,
      databasePathOverride: p.join(tmp.path, 'replay.db'),
    );
    return (store: store, tmp: tmp);
  }

  group('DemoReplaySyncService — Video-Synchronized GPS & Auto DEMO Hazards', () {
    test('Advances simulated GPS with video timestamps, handles pause/resume/restart cleanly', () async {
      final ctx = await makeIsolatedStore();
      addTearDown(() async {
        await ctx.store.close();
        if (await ctx.tmp.exists()) await ctx.tmp.delete(recursive: true);
      });

      final sync = DemoReplaySyncService(
        hazardStore: ctx.store,
        riskAlertService: RiskAlertService(),
        voiceEnabledProvider: () => false,
      );
      final t0 = DateTime(2026, 12, 27, 13, 0);

      // t = 0s
      final f0 = CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'run1',
        sequenceNumber: 1,
        simulationTime: 0.0,
        simulationFrame: 0,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
        mapSyncEnabled: true,
        playbackState: 'playing',
        simulatedSpeedKmh: 36.0, // 10 m/s
        simStartLat: 12.9716,
        simStartLon: 77.5946,
        simDestLat: 12.9746,
        simDestLon: 77.5946,
      );
      sync.onVideoFrame(f0);
      expect(sync.currentPosition.latitude, closeTo(12.9716, 1e-6));

      // t = 5s @ 10 m/s -> ~50m north
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'run1',
        sequenceNumber: 2,
        simulationTime: 5.0,
        simulationFrame: 60,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0.add(const Duration(seconds: 5)),
        mapSyncEnabled: true,
        playbackState: 'playing',
        simulatedSpeedKmh: 36.0,
        simStartLat: 12.9716,
        simStartLon: 77.5946,
        simDestLat: 12.9746,
        simDestLon: 77.5946,
      ));
      final distMoved = HazardStore.haversineMeters(
        12.9716,
        77.5946,
        sync.currentPosition.latitude,
        sync.currentPosition.longitude,
      );
      expect(distMoved, closeTo(50.0, 2.0));

      // Paused frame must freeze position
      final posBeforePause = sync.currentPosition;
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'run1',
        sequenceNumber: 3,
        simulationTime: 8.0,
        simulationFrame: 96,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0.add(const Duration(seconds: 6)),
        mapSyncEnabled: true,
        playbackState: 'paused',
        simulatedSpeedKmh: 36.0,
        simStartLat: 12.9716,
        simStartLon: 77.5946,
        simDestLat: 12.9746,
        simDestLon: 77.5946,
      ));
      expect(sync.isPaused, isTrue);
      expect(sync.currentPosition, posBeforePause);

      // Restart (time jumps back to 0.0s) resets position cleanly to start
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'run1',
        sequenceNumber: 4,
        simulationTime: 0.0,
        simulationFrame: 0,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0.add(const Duration(seconds: 7)),
        mapSyncEnabled: true,
        playbackState: 'playing',
        simulatedSpeedKmh: 36.0,
        simStartLat: 12.9716,
        simStartLon: 77.5946,
        simDestLat: 12.9746,
        simDestLon: 77.5946,
      ));
      expect(sync.isPaused, isFalse);
      expect(sync.currentPosition.latitude, closeTo(12.9716, 1e-6));
    });

    test('Perspective offset places distant potholes farther ahead than near potholes', () {
      final far = DemoReplaySyncService.estimateHazardOffsetMeters(
        const Rect.fromLTRB(0.42, 0.30, 0.58, 0.39),
      );
      final near = DemoReplaySyncService.estimateHazardOffsetMeters(
        const Rect.fromLTRB(0.35, 0.72, 0.65, 0.90),
      );
      final left = DemoReplaySyncService.estimateHazardOffsetMeters(
        const Rect.fromLTRB(0.10, 0.60, 0.25, 0.72),
      );
      expect(far.forwardMeters, greaterThan(near.forwardMeters + 20.0));
      expect(left.lateralMeters, lessThan(0.0));
    });

    test('Auto-creates isolated DEMO hazards, suppresses duplicates, triggers proximity warnings ahead only, and clears session safely', () async {
      final ctx = await makeIsolatedStore();
      addTearDown(() async {
        await ctx.store.close();
        if (await ctx.tmp.exists()) await ctx.tmp.delete(recursive: true);
      });

      // Seed a real physical hazard + manual demo hazard that MUST survive Clear Session
      final t0 = DateTime(2026, 12, 27, 13, 0);
      await ctx.store.recordHazardObservation(
        hazardClass: RoadHazardClass.speedBreaker,
        observationLat: 12.9750,
        observationLon: 77.5946,
        locationAccuracyMeters: 5.0,
        confidence: 0.90,
        observedAt: t0,
        source: 'physical',
      );
      await ctx.store.insertDemoHazard(
        hazardClass: RoadHazardClass.alligatorCrack,
        lat: 12.9760,
        lon: 77.5946,
        severity: 15,
        confidence: 0.85,
        description: 'Manual demo crack',
      );

      final sync = DemoReplaySyncService(
        hazardStore: ctx.store,
        riskAlertService: RiskAlertService(),
        voiceEnabledProvider: () => true,
      )..configure(
          enabled: true,
          startLocation: const LatLng(12.9716, 77.5946),
          destinationLocation: const LatLng(12.9746, 77.5946),
          speedKmh: 36.0,
        );

      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'vid_pothole',
        sequenceNumber: 1,
        simulationTime: 0.0,
        simulationFrame: 0,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
      ));

      final pothole = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.38, 0.31, 0.58, 0.40),
        confidence: 0.64,
        firstSeen: t0,
      )..visibleFrames = 2;

      // Record confirmed pothole (~38m ahead of vehicle!)
      final saved = await sync.onConfirmedRoadHazard(pothole, observedAt: t0);
      expect(saved, isNotNull);
      expect(saved!.origin, HazardOrigin.demo);
      expect(saved.isSimulated, isTrue);
      expect(saved.syncStatus, SyncStatus.localOnly);
      expect(saved.description, contains('session=replay_vid_pothole'));

      // Duplicate track right beside it -> suppressed
      final dupTrack = TrackedRoadHazard(
        trackId: 2,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.39, 0.32, 0.59, 0.41),
        confidence: 0.58,
        firstSeen: t0,
      )..visibleFrames = 2;
      final dup = await sync.onConfirmedRoadHazard(dupTrack, observedAt: t0);
      expect(dup, isNull);
      expect(sync.confirmedHazardCount, 1);

      // Must NEVER enter physical community upload queue
      final pendingPhysical = await ctx.store.fetchPendingSyncHazards();
      expect(pendingPhysical.length, 1);
      expect(pendingPhysical.single.source, 'physical');

      // Proximity warning triggered ahead of vehicle
      expect(sync.activeProximityAlert, isNotNull);
      expect(sync.proximityWarningCount, greaterThanOrEqualTo(1));

      // Move vehicle far past the pothole (t = 12s -> 120m north, pothole is ~80m behind!)
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'vid_pothole',
        sequenceNumber: 2,
        simulationTime: 12.0,
        simulationFrame: 144,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0.add(const Duration(seconds: 12)),
      ));
      expect(sync.activeProximityAlert, isNull);

      // Clear replay session preserves BOTH manual demo crack AND real physical record
      final deleted = await sync.clearCurrentSessionHazards();
      expect(deleted, 1);
      final remaining = await ctx.store.fetchHazardCountsByOrigin();
      expect(remaining[HazardOrigin.physical], 1);
      expect(remaining[HazardOrigin.demo], 1); // manual crack preserved!
    });

    test('CarlaCameraStreamService parses optional Demo Studio mapSync metadata cleanly', () {
      final svc = CarlaCameraStreamService();
      addTearDown(svc.dispose);
      final pkt = _buildCdvfWithMapSync(
        runId: 'sync_run',
        seq: 1,
        simTime: 2.5,
        playbackState: 'playing',
      );
      svc.parseBytes(pkt);
      expect(svc.latestFrame, isNotNull);
      expect(svc.latestFrame!.mapSyncEnabled, isTrue);
      expect(svc.latestFrame!.playbackState, 'playing');
      expect(svc.latestFrame!.simulatedSpeedKmh, 36.0);
      expect(svc.latestFrame!.simStartLat, closeTo(12.9716, 1e-6));
      expect(svc.latestFrame!.simDestLat, closeTo(12.9746, 1e-6));
    });

    test('Follows curved road polyline, projects hazards along upcoming curve, and supports stepManualProgress', () async {
      final ctx = await makeIsolatedStore();
      addTearDown(() async {
        await ctx.store.close();
        if (await ctx.tmp.exists()) await ctx.tmp.delete(recursive: true);
      });

      const ptA = LatLng(12.9716, 77.5946);
      const ptB = LatLng(12.9725, 77.5946); // ~100m north
      const ptC = LatLng(12.9725, 77.5955); // ~98m east after 90-degree bend
      final curve = [ptA, ptB, ptC];

      final sync = DemoReplaySyncService(
        hazardStore: ctx.store,
        riskAlertService: RiskAlertService(),
        voiceEnabledProvider: () => false,
      )..configure(
          enabled: true,
          startLocation: ptA,
          destinationLocation: ptC,
          routePolyline: curve,
          markLocalRoute: true,
          speedKmh: 36.0, // 10 m/s
        );

      final t0 = DateTime(2026, 12, 27, 13, 0);
      // t = 5s (50m): must still be on first north-bound leg A->B
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'curve_run',
        sequenceNumber: 1,
        simulationTime: 5.0,
        simulationFrame: 50,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
      ));
      expect(sync.currentPosition.longitude, closeTo(77.5946, 1e-5));
      expect(sync.currentHeadingDeg, closeTo(0.0, 2.0));

      // t = 15s (~150m): must have rounded the corner onto east-bound leg B->C!
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'curve_run',
        sequenceNumber: 2,
        simulationTime: 15.0,
        simulationFrame: 150,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0.add(const Duration(seconds: 10)),
      ));
      expect(sync.currentPosition.latitude, closeTo(12.9725, 1e-5));
      expect(sync.currentPosition.longitude, greaterThan(77.5948));
      expect(sync.currentHeadingDeg, closeTo(90.0, 2.0));

      // Near B->C corner at t=8s (80m, still heading north), a pothole ~40m ahead
      // must project around the bend onto leg B->C (~lat 12.9725, lon > 77.5947)!
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'curve_run2',
        sequenceNumber: 3,
        simulationTime: 8.0,
        simulationFrame: 80,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0.add(const Duration(seconds: 12)),
      ));
      final track = TrackedRoadHazard(
        trackId: 10,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.45, 0.30, 0.55, 0.39),
        confidence: 0.72,
        firstSeen: t0,
      )..visibleFrames = 2;
      final saved = await sync.onConfirmedRoadHazard(track, observedAt: t0);
      expect(saved, isNotNull);
      expect(saved!.estimatedHazardLat, closeTo(12.9725, 8e-5));
      expect(saved.estimatedHazardLon, greaterThan(77.5947));

      // Manual stepping follows the same road polyline
      sync.configure(manualProgress: 0.0);
      final p = sync.stepManualProgress(0.75);
      expect(p, closeTo(0.75, 1e-6));
      expect(sync.currentPosition.latitude, closeTo(12.9725, 1e-5));
      expect(sync.currentHeadingDeg, closeTo(90.0, 2.0));
    });

    test('Preserves phone-configured local route during Demo Studio playback and clears sim cleanly', () async {
      final ctx = await makeIsolatedStore();
      addTearDown(() async {
        await ctx.store.close();
        if (await ctx.tmp.exists()) await ctx.tmp.delete(recursive: true);
      });

      const phoneStart = LatLng(13.0000, 77.6000);
      const phoneMid = LatLng(13.0010, 77.6000);
      const phoneEnd = LatLng(13.0010, 77.6010);

      final sync = DemoReplaySyncService(
        hazardStore: ctx.store,
        riskAlertService: RiskAlertService(),
        voiceEnabledProvider: () => false,
      )..configure(
          enabled: true,
          startLocation: phoneStart,
          destinationLocation: phoneEnd,
          routePolyline: const [phoneStart, phoneMid, phoneEnd],
          markLocalRoute: true,
          speedKmh: 36.0,
        );

      final t0 = DateTime(2026, 12, 27, 13, 0);
      // Even if Demo Studio sends mapSyncEnabled=false OR sends different default coords,
      // the phone-configured Sim route MUST be preserved and advance automatically.
      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'phone_route_run',
        sequenceNumber: 1,
        simulationTime: 4.0,
        simulationFrame: 48,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
        mapSyncEnabled: true,
        playbackState: 'playing',
        simulatedSpeedKmh: 50.0,
        simStartLat: 12.9716,
        simStartLon: 77.5946,
        simDestLat: 12.9746,
        simDestLon: 77.5946,
      ));
      expect(sync.startLocation, phoneStart);
      expect(sync.destinationLocation, phoneEnd);
      expect(sync.routePolyline.length, 3);
      expect(sync.currentPosition.latitude, greaterThan(13.0002));
      expect(sync.currentPosition.longitude, closeTo(77.6000, 1e-5));

      // Seed a DB hazard and confirm clearSim preserves DB markers while resetting sim state
      await ctx.store.insertDemoHazard(
        hazardClass: RoadHazardClass.pothole,
        lat: phoneMid.latitude,
        lon: phoneMid.longitude,
        severity: 20,
        confidence: 0.80,
      );
      sync.clearSim();
      expect(sync.isEnabled, isFalse);
      expect(sync.hasLocalRoute, isFalse);
      expect(sync.destinationLocation, isNull);
      expect(sync.routePolyline, isEmpty);
      expect(sync.activeVehiclePosition, isNull);
      expect(sync.activeProximityAlert, isNull);
      expect((await ctx.store.fetchAllHazards()).length, 1);
    });

    test('Existing marker at detected road hazard location suppresses duplicate marker and immediately raises alert', () async {
      final ctx = await makeIsolatedStore();
      addTearDown(() async {
        await ctx.store.close();
        if (await ctx.tmp.exists()) await ctx.tmp.delete(recursive: true);
      });

      final t0 = DateTime(2026, 12, 27, 13, 0);
      const start = LatLng(12.9716, 77.5946);
      const end = LatLng(12.9746, 77.5946);
      // Place an existing manual DEMO pothole ~25m north along the road
      final targetPt = DemoReplaySyncService.positionAlongPolyline([start, end], 25.0).position;
      final existing = await ctx.store.insertDemoHazard(
        hazardClass: RoadHazardClass.pothole,
        lat: targetPt.latitude,
        lon: targetPt.longitude,
        severity: 20,
        confidence: 0.88,
        description: 'Manual demo pothole on road',
        observedAt: t0,
      );

      final sync = DemoReplaySyncService(
        hazardStore: ctx.store,
        riskAlertService: RiskAlertService(),
        voiceEnabledProvider: () => true,
      )..configure(
          enabled: true,
          startLocation: start,
          destinationLocation: end,
          routePolyline: const [start, end],
          markLocalRoute: true,
          speedKmh: 36.0,
        );
      sync.setKnownHazards(await ctx.store.fetchAllHazards());

      sync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'existing_marker_run',
        sequenceNumber: 1,
        simulationTime: 0.0,
        simulationFrame: 0,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
      ));

      // Confirmed video pothole whose estimated ahead projection lands near targetPt (~25m)
      final detectedPothole = TrackedRoadHazard(
        trackId: 77,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.45, 0.45, 0.55, 0.53),
        confidence: 0.78,
        firstSeen: t0,
      )..visibleFrames = 2;

      final inserted = await sync.onConfirmedRoadHazard(
        detectedPothole,
        observedAt: t0,
      );
      // Must NOT insert duplicate marker, AND MUST trigger alert for existing marker
      expect(inserted, isNull);
      expect((await ctx.store.fetchAllHazards()).length, 1);
      expect(sync.activeProximityAlert, isNotNull);
      expect(sync.activeProximityAlert!.hazard.dedupKey, existing.dedupKey);
      expect(sync.proximityWarningCount, greaterThanOrEqualTo(1));
      expect(spoken, isNotEmpty);
    });

    test('Virtual video playback with Demo Mode OFF never enables sync or adds physical/demo markers', () async {
      final ctx = await makeIsolatedStore();
      final rm = RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
        hazardStore: ctx.store,
      );
      addTearDown(() async {
        rm.dispose();
        await ctx.store.close();
        if (await ctx.tmp.exists()) await ctx.tmp.delete(recursive: true);
      });

      final t0 = DateTime(2026, 12, 28, 2, 0);
      rm.setPositionForTesting(Position(
        latitude: 9.9312,
        longitude: 76.2673,
        timestamp: t0,
        accuracy: 5.0,
        altitude: 0.0,
        altitudeAccuracy: 1.0,
        heading: 0.0,
        headingAccuracy: 1.0,
        speed: 10.0,
        speedAccuracy: 1.0,
      ));

      // Demo Studio sends mapSyncEnabled=true while phone Demo Mode is OFF
      rm.demoReplaySync.onVideoFrame(CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'no_override_run',
        sequenceNumber: 1,
        simulationTime: 1.0,
        simulationFrame: 10,
        width: 854,
        height: 480,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
        mapSyncEnabled: true,
        playbackState: 'playing',
        simulatedSpeedKmh: 36.0,
        simStartLat: 12.9716,
        simStartLon: 77.5946,
        simDestLat: 12.9746,
        simDestLon: 77.5946,
      ));
      expect(rm.demoReplaySync.isEnabled, isFalse);

      // Feed virtual frame traffic + 4 strong pothole detections
      for (var i = 0; i < 4; i++) {
        final ts = t0.add(Duration(milliseconds: i * 250));
        final meta = FrameMetadata(
          sourceName: 'carla',
          sourceGeneration: 0,
          sequenceNumber: i + 1,
          capturedAt: ts,
        );
        rm.updateDetections(const [], frameMeta: meta, observationTime: ts);
        rm.updateRoadHazardDetections(
          [
            RoadHazardDetection(
              hazardClass: RoadHazardClass.pothole,
              confidence: 0.85,
              boundingBox: const Rect.fromLTRB(0.40, 0.60, 0.58, 0.76),
              observedAt: ts,
            ),
          ],
          frameMeta: meta,
          observationTime: ts,
        );
      }

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await ctx.store.fetchAllHazards(includeSimulated: true), isEmpty);
      expect(await ctx.store.fetchAllHazards(includeSimulated: false), isEmpty);
    });
  });
}

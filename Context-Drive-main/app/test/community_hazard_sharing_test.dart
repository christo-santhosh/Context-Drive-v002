import 'dart:convert';
import 'dart:io';

import 'package:app/managers/risk_manager.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/hazard_record.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/cloud_sync_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/hazard_proximity_monitor.dart';
import 'package:app/services/hazard_store.dart';
import 'package:app/services/route_recommendation_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  HazardStore makeStore([String? path]) => HazardStore(
        databaseFactoryOverride: databaseFactoryFfi,
        databasePathOverride: path ?? inMemoryDatabasePath,
      );

  group('Source Separation, Persistence & Deduplication', () {
    test('fetchPendingSyncHazards strictly uploads physical-only rows (never demo/carla/replay/community)', () async {
      final store = makeStore();
      addTearDown(store.close);
      final t0 = DateTime(2026, 12, 27, 10, 0);

      await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.9716,
        observationLon: 77.5946,
        locationAccuracyMeters: 5.0,
        confidence: 0.85,
        observedAt: t0,
        source: 'physical',
        reporterId: 'user_a',
      );
      await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.9720,
        observationLon: 77.5950,
        locationAccuracyMeters: 5.0,
        confidence: 0.85,
        observedAt: t0,
        source: 'carla',
      );
      await store.recordHazardObservation(
        hazardClass: RoadHazardClass.speedBreaker,
        observationLat: 12.9725,
        observationLon: 77.5955,
        locationAccuracyMeters: 5.0,
        confidence: 0.85,
        observedAt: t0,
        source: 'replay',
      );
      await store.insertDemoHazard(
        hazardClass: RoadHazardClass.pothole,
        lat: 12.9730,
        lon: 77.5960,
        severity: 20,
        confidence: 0.90,
        syncStatus: SyncStatus.pending, // even if mistakenly marked pending
      );
      await store.upsertRemoteHazards([
        HazardRecord(
          dedupKey: 'pothole_comm_1',
          hazardClass: RoadHazardClass.pothole,
          observationLat: 12.9740,
          observationLon: 77.5970,
          estimatedHazardLat: 12.9740,
          estimatedHazardLon: 77.5970,
          locationAccuracyMeters: 8.0,
          confidence: 0.80,
          severity: 20,
          firstObservedAt: t0,
          lastConfirmedAt: t0,
          source: 'community',
          reporterId: 'user_b',
        ),
      ]);

      final pendingReal = await store.fetchPendingSyncHazards();
      expect(pendingReal.length, 1);
      expect(pendingReal.single.source, 'physical');
      expect(pendingReal.single.isSimulated, isFalse);

      final pendingDemo = await store.fetchPendingDemoShareHazards();
      expect(pendingDemo.length, 1);
      expect(pendingDemo.single.isSimulated, isTrue);
      expect(pendingDemo.single.origin, HazardOrigin.demo);
    });

    test('Demo hazards persist across database reopen and clearDemoHazards preserves physical & community rows', () async {
      final tmpDir = await Directory.systemTemp.createTemp('cd_demo_test_');
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });
      final dbPath = p.join(tmpDir.path, 'hazards_persist.db');
      final t0 = DateTime(2026, 12, 27, 10, 0);

      final store1 = makeStore(dbPath);
      await store1.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.9716,
        observationLon: 77.5946,
        locationAccuracyMeters: 5.0,
        confidence: 0.82,
        observedAt: t0,
        source: 'physical',
      );
      await store1.upsertRemoteHazards([
        HazardRecord(
          dedupKey: 'comm_key_1',
          hazardClass: RoadHazardClass.speedBreaker,
          observationLat: 12.9720,
          observationLon: 77.5950,
          estimatedHazardLat: 12.9720,
          estimatedHazardLon: 77.5950,
          locationAccuracyMeters: 6.0,
          confidence: 0.78,
          severity: 25,
          firstObservedAt: t0,
          lastConfirmedAt: t0,
          source: 'community',
          reporterId: 'user_b',
        ),
      ]);
      await store1.insertDemoHazard(
        hazardClass: RoadHazardClass.pothole,
        lat: 12.9730,
        lon: 77.5960,
        severity: 25,
        confidence: 0.95,
        description: 'Manual demo crater',
      );
      await store1.close();

      // Reopen fresh store instance (simulating app restart)
      final store2 = makeStore(dbPath);
      addTearDown(store2.close);
      final counts = await store2.fetchHazardCountsByOrigin();
      expect(counts[HazardOrigin.physical], 1);
      expect(counts[HazardOrigin.community], 1);
      expect(counts[HazardOrigin.demo], 1);

      final deleted = await store2.clearDemoHazards();
      expect(deleted, 1);

      final countsAfter = await store2.fetchHazardCountsByOrigin();
      expect(countsAfter[HazardOrigin.physical], 1);
      expect(countsAfter[HazardOrigin.community], 1);
      expect(countsAfter[HazardOrigin.demo], 0);
    });

    test('Community dedup prevents duplicate markers and bumps independent reportCount without overwriting local physical record', () async {
      final store = makeStore();
      addTearDown(store.close);
      final t0 = DateTime(2026, 12, 27, 10, 0);

      final local = await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.97160,
        observationLon: 77.59460,
        locationAccuracyMeters: 5.0,
        confidence: 0.80,
        observedAt: t0,
        source: 'physical',
        reporterId: 'user_a',
      );

      // Remote report by User B at virtually identical coordinates (same dedup key)
      await store.upsertRemoteHazards(
        [
          HazardRecord(
            dedupKey: local.dedupKey,
            hazardClass: RoadHazardClass.pothole,
            observationLat: 12.97161,
            observationLon: 77.59461,
            estimatedHazardLat: 12.97161,
            estimatedHazardLon: 77.59461,
            locationAccuracyMeters: 6.0,
            confidence: 0.90,
            severity: 20,
            firstObservedAt: t0,
            lastConfirmedAt: t0.add(const Duration(minutes: 5)),
            source: 'community',
            reporterId: 'user_b',
          ),
        ],
        localReporterId: 'user_a',
      );

      final all = await store.fetchAllHazards();
      expect(all.length, 1);
      expect(all.single.source, 'physical'); // preserved
      expect(all.single.reportCount, 2); // incremented for User B
      expect(all.single.verificationStatus(t0), HazardVerificationStatus.corroborated);
    });
  });

  group('Two-Way CloudSyncService & Offline Caching', () {
    test('Uploads physical only, downloads bounded community hazards, and isolates demo_shared_hazards', () async {
      final store = makeStore();
      addTearDown(store.close);
      final t0 = DateTime(2026, 12, 27, 10, 0);

      await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.9716,
        observationLon: 77.5946,
        locationAccuracyMeters: 5.0,
        confidence: 0.86,
        observedAt: t0,
        source: 'physical',
        reporterId: 'user_a',
      );
      await store.insertDemoHazard(
        hazardClass: RoadHazardClass.pothole,
        lat: 12.9725,
        lon: 77.5955,
        severity: 20,
        confidence: 0.92,
        description: 'User A simulated pothole',
        reporterId: 'user_a',
        syncStatus: SyncStatus.pending,
      );

      final postedUrls = <String>[];
      final getUrls = <String>[];
      final client = MockClient((req) async {
        if (req.method == 'POST') {
          postedUrls.add(req.url.toString());
          return http.Response('', 201);
        }
        getUrls.add(req.url.toString());
        if (req.url.path.endsWith('/road_hazards')) {
          return http.Response(
            jsonEncode([
              {
                'dedup_key': 'pothole_remote_1',
                'hazard_class': 'pothole',
                'observation_lat': 12.9722,
                'observation_lon': 77.5952,
                'estimated_hazard_lat': 12.9722,
                'estimated_hazard_lon': 77.5952,
                'location_accuracy_m': 6.0,
                'confidence': 0.84,
                'severity': 20,
                'repeat_count': 2,
                'report_count': 1,
                'sensor_corroborated': false,
                'source': 'physical',
                'is_simulated': false,
                'reporter_id': 'user_b',
                'first_observed_at': t0.toIso8601String(),
                'last_confirmed_at': t0.toIso8601String(),
              },
              // Own report should be skipped from community cache
              {
                'dedup_key': 'pothole_self',
                'hazard_class': 'pothole',
                'observation_lat': 12.9716,
                'observation_lon': 77.5946,
                'estimated_hazard_lat': 12.9716,
                'estimated_hazard_lon': 77.5946,
                'confidence': 0.86,
                'severity': 20,
                'source': 'physical',
                'is_simulated': false,
                'reporter_id': 'user_a',
                'first_observed_at': t0.toIso8601String(),
                'last_confirmed_at': t0.toIso8601String(),
              },
            ]),
            200,
          );
        }
        return http.Response(
          jsonEncode([
            {
              'dedup_key': 'demo_pothole_shared_1',
              'hazard_class': 'pothole',
              'observation_lat': 12.9735,
              'observation_lon': 77.5965,
              'estimated_hazard_lat': 12.9735,
              'estimated_hazard_lon': 77.5965,
              'confidence': 0.90,
              'severity': 20,
              'source': 'demo_shared',
              'is_simulated': true,
              'description': 'Shared demo pothole',
              'reporter_id': 'user_c',
              'first_observed_at': t0.toIso8601String(),
              'last_confirmed_at': t0.toIso8601String(),
            },
          ]),
          200,
        );
      });

      final sync = CloudSyncService(
        store,
        httpClient: client,
        reporterId: 'user_a',
        clock: () => t0,
      )..configure(url: 'https://example.supabase.co', anonKey: 'test-anon-key');

      final res = await sync.syncAll(
        centerLat: 12.9716,
        centerLon: 77.5946,
        radiusKm: 5.0,
        includeDemoFeed: true,
        force: true,
      );

      expect(res.uploadedPhysical, 1);
      expect(res.downloadedCommunity, 1);
      expect(res.uploadedDemoShared, 1);
      expect(res.downloadedDemoShared, 1);
      expect(postedUrls.any((u) => u.contains('/road_hazards')), isTrue);
      expect(postedUrls.any((u) => u.contains('/demo_shared_hazards')), isTrue);
      expect(getUrls.every((u) => u.contains('estimated_hazard_lat=gte.') && u.contains('limit=')), isTrue);

      final counts = await store.fetchHazardCountsByOrigin();
      expect(counts[HazardOrigin.physical], 1);
      expect(counts[HazardOrigin.community], 1);
      expect(counts[HazardOrigin.demo], 2); // 1 local + 1 downloaded demo_shared

      // Subsequent download inside minRefreshInterval & distance threshold is skipped
      final skipped = await sync.fetchCommunityHazards(
        centerLat: 12.9716,
        centerLon: 77.5946,
        radiusKm: 5.0,
      );
      expect(skipped, 0);
    });

    test('Offline download failure leaves cached hazards intact and marks state error', () async {
      final store = makeStore();
      addTearDown(store.close);
      final t0 = DateTime(2026, 12, 27, 10, 0);
      await store.upsertRemoteHazards([
        HazardRecord(
          dedupKey: 'cached_comm_1',
          hazardClass: RoadHazardClass.alligatorCrack,
          observationLat: 12.9716,
          observationLon: 77.5946,
          estimatedHazardLat: 12.9716,
          estimatedHazardLon: 77.5946,
          locationAccuracyMeters: 10.0,
          confidence: 0.72,
          severity: 15,
          firstObservedAt: t0,
          lastConfirmedAt: t0,
          source: 'community',
          reporterId: 'user_b',
        ),
      ]);

      final offlineClient = MockClient((_) async => throw const SocketException('offline'));
      final sync = CloudSyncService(store, httpClient: offlineClient, reporterId: 'user_a')
        ..configure(url: 'https://example.supabase.co', anonKey: 'test-anon-key');

      final downloaded = await sync.fetchCommunityHazards(
        centerLat: 12.9716,
        centerLon: 77.5946,
        force: true,
      );
      expect(downloaded, 0);
      expect(sync.state, CloudSyncState.error);
      expect((await store.fetchAllHazards()).length, 1); // cached row preserved
    });
  });

  group('Acceptance Scenario: User A Demo Hazard -> User B Sees & Approaching Warning', () {
    test('Zero-backend JSON share transfers User A demo pothole to User B and triggers proximity warning with cooldown', () async {
      final tmpDir = await Directory.systemTemp.createTemp('cd_share_ab_');
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });
      final userAStore = makeStore(p.join(tmpDir.path, 'user_a.db'));
      final userBStore = makeStore(p.join(tmpDir.path, 'user_b.db'));
      addTearDown(userAStore.close);
      addTearDown(userBStore.close);
      final t0 = DateTime(2026, 12, 27, 12, 0);

      // User A places simulated pothole manually
      await userAStore.insertDemoHazard(
        hazardClass: RoadHazardClass.pothole,
        lat: 12.97200,
        lon: 77.59460,
        severity: 20,
        confidence: 0.92,
        description: 'User A pothole',
        reporterId: 'user_a',
        observedAt: t0,
      );
      final sharedJson = await userAStore.exportDemoHazardsAsJson();

      // User B imports it — strictly tagged DEMO / SIMULATED
      final imported = await userBStore.importSharedDemoHazardsFromJson(sharedJson);
      expect(imported, 1);
      final bHazards = await userBStore.fetchAllHazards();
      expect(bHazards.single.origin, HazardOrigin.demo);
      expect(bHazards.single.isSimulated, isTrue);
      expect(bHazards.single.source, 'demo_shared');

      // Simulated driver moves northbound toward pothole
      final monitor = HazardProximityMonitor(
        warningRadiusMeters: 120.0,
        urgentRadiusMeters: 45.0,
        repeatCooldown: const Duration(seconds: 20),
      );

      // ~220m away -> no warning yet
      final far = monitor.evaluate(
        vehicleLat: 12.97000,
        vehicleLon: 77.59460,
        headingDegrees: 0.0,
        hazards: bHazards,
        nowOverride: t0,
      );
      expect(far.nearest, isNull);

      // ~89m away -> early warning fires
      final early = monitor.evaluate(
        vehicleLat: 12.97120,
        vehicleLon: 77.59460,
        headingDegrees: 0.0,
        hazards: bHazards,
        nowOverride: t0.add(const Duration(seconds: 3)),
      );
      expect(early.alertToAnnounce, isNotNull);
      expect(early.alertToAnnounce!.title, 'Pothole Ahead');
      expect(early.alertToAnnounce!.message, contains('Approaching pothole'));
      expect(early.alertToAnnounce!.message.toLowerCase(), isNot(contains('simulated')));

      // ~78m away 1s later -> cooldown suppresses duplicate alert
      final dup = monitor.evaluate(
        vehicleLat: 12.97130,
        vehicleLon: 77.59460,
        headingDegrees: 0.0,
        hazards: bHazards,
        nowOverride: t0.add(const Duration(seconds: 4)),
      );
      expect(dup.nearest, isNotNull);
      expect(dup.alertToAnnounce, isNull);

      // ~33m away -> urgent escalation fires once
      final urgent = monitor.evaluate(
        vehicleLat: 12.97170,
        vehicleLon: 77.59460,
        headingDegrees: 0.0,
        hazards: bHazards,
        nowOverride: t0.add(const Duration(seconds: 7)),
      );
      expect(urgent.alertToAnnounce, isNotNull);
      expect(urgent.alertToAnnounce!.isUrgent, isTrue);

      // Real route scoring still works and excludes simulated hazards if filtered out
      final routeRes = RouteRecommendationService.evaluateRouteOptions(
        routes: [
          const RouteOption(
            routeId: 'r1',
            name: 'Observed Main',
            distanceKm: 1.0,
            estimatedDurationMinutes: 2.0,
            geometry: [LatLng(12.9710, 77.5946), LatLng(12.9730, 77.5946)],
          ),
        ],
        hazards: bHazards.where((h) => h.origin != HazardOrigin.demo).toList(),
        observedCoverage: [
          (lat: 12.9715, lon: 77.5946, source: 'physical', observedAt: t0),
          (lat: 12.9720, lon: 77.5946, source: 'physical', observedAt: t0),
          (lat: 12.9725, lon: 77.5946, source: 'physical', observedAt: t0),
        ],
        now: t0,
      );
      expect(routeRes.single.hazardCount, 0);
      expect(routeRes.single.isRecommended, isTrue);
    });
  });

  group('Real-Drive Community & Physical Mapped Hazard Alerts in RiskManager', () {
    Position makePos({
      required double lat,
      required double lon,
      required DateTime ts,
      double speedMps = 10.0,
      double heading = 0.0,
    }) =>
        Position(
          longitude: lon,
          latitude: lat,
          timestamp: ts,
          accuracy: 5.0,
          altitude: 0.0,
          altitudeAccuracy: 1.0,
          heading: heading,
          headingAccuracy: 2.0,
          speed: speedMps,
          speedAccuracy: 1.0,
        );

    test('Live GPS approach triggers immediate RiskAssessment + TTS for community hazard while ignoring DEMO hazards', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final spoken = <String>[];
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

      final tmpDir = await Directory.systemTemp.createTemp('cd_live_comm_');
      final store = makeStore(p.join(tmpDir.path, 'live_comm.db'));
      final rm = RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
        hazardStore: store,
      );
      addTearDown(() async {
        rm.dispose();
        await store.close();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final t0 = DateTime(2026, 12, 27, 15, 0);
      // Seed 1 DEMO hazard right near start (MUST be ignored in real driving)
      await store.insertDemoHazard(
        hazardClass: RoadHazardClass.speedBreaker,
        lat: 12.97125,
        lon: 77.59460,
        severity: 25,
        confidence: 0.99,
        observedAt: t0,
      );
      // Seed 1 COMMUNITY pothole at 12.97200, 77.59460
      await store.upsertRemoteHazards([
        HazardRecord(
          dedupKey: 'comm_live_pothole_1',
          hazardClass: RoadHazardClass.pothole,
          observationLat: 12.97200,
          observationLon: 77.59460,
          estimatedHazardLat: 12.97200,
          estimatedHazardLon: 77.59460,
          locationAccuracyMeters: 6.0,
          confidence: 0.86,
          severity: 20,
          firstObservedAt: t0,
          lastConfirmedAt: t0,
          source: 'community',
          reporterId: 'driver_other',
        ),
      ]);
      await rm.refreshCachedRealHazards();

      // At 12.97120 -> ~89m south of community pothole, 5m south of DEMO speed breaker
      rm.processGpsPositionForTesting(
        makePos(lat: 12.97120, lon: 77.59460, ts: t0),
        now: t0,
      );
      expect(rm.activeMappedProximityAlert, isNotNull);
      expect(rm.activeMappedProximityAlert!.hazard.hazardClass, RoadHazardClass.pothole);
      expect(rm.currentAssessment.hasHazard, isTrue);
      expect(rm.currentAssessment.explanation?.title, 'Community Pothole Ahead');
      expect(rm.currentAssessment.level, RiskLevel.high);
      expect(spoken, isNotEmpty);

      // Drive closer (~33m south) -> remains active with shorter distance message
      rm.processGpsPositionForTesting(
        makePos(lat: 12.97170, lon: 77.59460, ts: t0.add(const Duration(seconds: 4))),
        now: t0.add(const Duration(seconds: 4)),
      );
      expect(rm.activeMappedProximityAlert!.isUrgent, isTrue);
      expect(rm.currentAssessment.whatHappened, contains('nearby'));
    });

    test('Live GPS position auto-downloads community hazards when CloudSyncService is configured', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tmpDir = await Directory.systemTemp.createTemp('cd_auto_sync_');
      final store = makeStore(p.join(tmpDir.path, 'auto_sync.db'));

      final mockHttp = MockClient((req) async {
        if (req.method == 'GET' && req.url.path.contains('/road_hazards')) {
          return http.Response(
            jsonEncode([
              {
                'dedup_key': 'comm_auto_sb_1',
                'hazard_class': 'speed_breaker',
                'observation_lat': 12.97200,
                'observation_lon': 77.59460,
                'estimated_hazard_lat': 12.97200,
                'estimated_hazard_lon': 77.59460,
                'location_accuracy_meters': 5.0,
                'confidence': 0.90,
                'severity': 15,
                'first_observed_at': '2026-12-27T14:00:00.000Z',
                'last_confirmed_at': '2026-12-27T14:05:00.000Z',
                'source': 'physical',
                'reporter_id': 'other_user',
                'report_count': 2,
                'is_simulated': false,
              }
            ]),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('[]', 200);
      });

      final t0 = DateTime(2026, 12, 27, 15, 5);
      final cloud = CloudSyncService(
        store,
        httpClient: mockHttp,
        reporterId: 'my_device',
        clock: () => t0,
      )..configure(url: 'https://example.supabase.co', anonKey: 'test-key');

      final rm = RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
        hazardStore: store,
        cloudSyncService: cloud,
      );
      addTearDown(() async {
        rm.dispose();
        await store.close();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      // Trigger first live GPS fix ~70m south -> kicks off auto community sync
      rm.processGpsPositionForTesting(
        makePos(lat: 12.97135, lon: 77.59460, ts: t0),
        now: t0,
      );
      // Let background download + SQLite cache reload complete
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final stored = await store.fetchAllHazards(includeSimulated: false);
      expect(stored.length, 1);
      expect(stored.single.origin, HazardOrigin.community);

      // Next GPS update immediately alerts on the auto-downloaded community hazard
      rm.processGpsPositionForTesting(
        makePos(lat: 12.97145, lon: 77.59460, ts: t0.add(const Duration(seconds: 1))),
        now: t0.add(const Duration(seconds: 1)),
      );
      expect(rm.activeMappedProximityAlert, isNotNull);
      expect(rm.currentAssessment.explanation?.title, 'Community Speed Breaker Ahead');
    });

    test('Proximity voice alert is short ("Alligator Crack ahead. Slow down.") and only speaks when RiskManager raises a visible alert', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final spoken = <String>[];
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

      final tmpDir = await Directory.systemTemp.createTemp('cd_voice_short_');
      final store = makeStore(p.join(tmpDir.path, 'voice_short.db'));
      final rm = RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
        hazardStore: store,
      );
      addTearDown(() async {
        rm.dispose();
        await store.close();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final t0 = DateTime(2026, 12, 27, 16, 0);
      final demoCrack = await store.insertDemoHazard(
        hazardClass: RoadHazardClass.alligatorCrack,
        lat: 12.97196,
        lon: 77.59460,
        severity: 20,
        confidence: 0.90,
        observedAt: t0,
      );

      rm.demoReplaySync.setKnownHazards([demoCrack]);
      rm.demoReplaySync.configure(
        enabled: true,
        startLocation: const LatLng(12.97160, 77.59460), // ~40m south
        destinationLocation: const LatLng(12.97300, 77.59460),
        markLocalRoute: true,
      );

      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Visible alert MUST be raised (NOT stuck in MONITORING/low!)
      expect(rm.currentAssessment.hasHazard, isTrue);
      expect(rm.currentAssessment.level, isNot(RiskLevel.low));
      // Spoken alert MUST be short and free of "simulated" / distance filler
      expect(spoken, isNotEmpty);
      expect(spoken.last, 'Alligator Crack ahead. Slow down.');
      expect(spoken.last.toLowerCase(), isNot(contains('simulated')));
      expect(spoken.last.toLowerCase(), isNot(contains('approx')));
      expect(spoken.last.toLowerCase(), isNot(contains('40')));
    });
  });
}

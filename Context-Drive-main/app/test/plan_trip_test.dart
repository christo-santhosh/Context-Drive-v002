import 'dart:convert';
import 'dart:io';

import 'package:app/managers/risk_manager.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/hazard_record.dart';
import 'package:app/models/planned_trip.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/geocoding_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/hazard_store.dart';
import 'package:app/services/route_recommendation_service.dart';
import 'package:app/services/route_weather_forecast_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:app/ui/plan_trip_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeRouteProvider implements RouteProvider {
  _FakeRouteProvider(this.routes, {this.error});
  final List<RouteOption> routes;
  final String? error;

  @override
  Future<({List<RouteOption> routes, String status, String? error})> fetchRoutes({
    required LatLng origin,
    required LatLng destination,
  }) async =>
      (
        routes: routes,
        status: error == null ? 'Fake Routing (${routes.length})' : 'Offline',
        error: error,
      );
}

void main() {
  sqfliteFfiInit();

  final tNow = DateTime.utc(2026, 12, 27, 10, 0);
  final tDep = DateTime.utc(2026, 12, 27, 14, 0); // 4 hours ahead

  const placeA = PlaceSuggestion(
    displayName: 'Kochi, Kerala, India',
    shortName: 'Kochi',
    location: LatLng(9.9312, 76.2673),
  );
  const placeB = PlaceSuggestion(
    displayName: 'Aluva, Kerala, India',
    shortName: 'Aluva',
    location: LatLng(10.1004, 76.3570),
  );

  group('GeocodingService', () {
    test('Parses Nominatim suggestions and handles network failures cleanly', () async {
      final okClient = MockClient((req) async {
        expect(req.headers['User-Agent'], contains('ContextDrive'));
        return http.Response(
          jsonEncode([
            {
              'lat': '9.9312',
              'lon': '76.2673',
              'name': 'Kochi',
              'display_name': 'Kochi, Ernakulam, Kerala, India',
              'address': {'city': 'Kochi', 'state': 'Kerala'},
            }
          ]),
          200,
        );
      });
      final geo = GeocodingService(client: okClient);
      final res = await geo.searchPlaces('Kochi');
      expect(res.error, isNull);
      expect(res.results.length, 1);
      expect(res.results.first.shortName, 'Kochi');
      expect(res.results.first.location.latitude, closeTo(9.9312, 1e-4));

      final failClient = MockClient((_) async => throw const SocketException('offline'));
      final offlineGeo = GeocodingService(client: failClient);
      final errRes = await offlineGeo.searchPlaces('Aluva');
      expect(errRes.results, isEmpty);
      expect(errRes.error, isNotNull);
    });
  });

  group('RouteWeatherForecastService — ETA-matched & horizon-honest forecasts', () {
    test('Matches Open-Meteo hourly forecast to checkpoint ETA and rejects beyond-horizon dates', () async {
      final client = MockClient((req) async {
        expect(req.url.host, 'api.open-meteo.com');
        return http.Response(
          jsonEncode({
            'hourly': {
              'time': [
                '2026-12-27T10:00',
                '2026-12-27T14:00',
                '2026-12-27T15:00',
              ],
              'temperature_2m': [31.0, 27.5, 25.0],
              'precipitation_probability': [5, 20, 85],
              'precipitation': [0.0, 0.2, 9.5],
              'weather_code': [0, 2, 95], // Clear @10, Partly Cloudy @14, Thunderstorm @15
              'visibility': [10000, 9000, 1800],
              'wind_speed_10m': [8.0, 14.0, 42.0],
            }
          }),
          200,
        );
      });

      final svc = RouteWeatherForecastService(
        client: client,
        clock: () => tNow,
      );

      final summary = await svc.fetchRouteForecast(
        geometry: const [LatLng(9.9312, 76.2673), LatLng(10.1004, 76.3570)],
        departureTime: tDep,
        durationMinutes: 60.0, // Arrives at 15:00 UTC (thunderstorm!)
        distanceKm: 20.0,
      );
      expect(summary.isComplete, isTrue);
      expect(summary.hasAnyForecast, isTrue);
      expect(summary.checkpoints.first.description, 'Partly cloudy');
      expect(summary.checkpoints.last.isThunderstorm, isTrue);
      expect(summary.peakRiskScore, greaterThan(0.7));
      expect(summary.summary, contains('Thunderstorm'));

      // Beyond 16-day horizon MUST report unavailable instead of fabricating weather
      final farSummary = await svc.fetchRouteForecast(
        geometry: const [LatLng(9.9312, 76.2673), LatLng(10.1004, 76.3570)],
        departureTime: tNow.add(const Duration(days: 25)),
        durationMinutes: 60.0,
        distanceKm: 20.0,
      );
      expect(farSummary.hasAnyForecast, isFalse);
      expect(farSummary.isComplete, isFalse);
      expect(farSummary.incompleteReason, contains('horizon'));
    });

    test('Falls back to OpenWeatherMap 3h forecast when Open-Meteo is unreachable', () async {
      final client = MockClient((req) async {
        if (req.url.host == 'api.open-meteo.com') {
          return http.Response('error', 503);
        }
        expect(req.url.host, 'api.openweathermap.org');
        return http.Response(
          jsonEncode({
            'list': [
              {
                'dt': tDep.millisecondsSinceEpoch ~/ 1000,
                'main': {'temp': 26.0},
                'weather': [
                  {'id': 500, 'description': 'light rain'}
                ],
                'rain': {'3h': 3.0},
                'pop': 0.6,
                'visibility': 7000,
                'wind': {'speed': 4.0},
              }
            ]
          }),
          200,
        );
      });

      final svc = RouteWeatherForecastService(
        client: client,
        openWeatherApiKeyProvider: () => 'ow_key_test',
        clock: () => tNow,
      );
      final summary = await svc.fetchRouteForecast(
        geometry: const [LatLng(9.9312, 76.2673), LatLng(10.1004, 76.3570)],
        departureTime: tDep,
        durationMinutes: 30.0,
        distanceKm: 10.0,
      );
      expect(summary.hasAnyForecast, isTrue);
      expect(summary.checkpoints.first.provider, 'OpenWeatherMap');
      expect(summary.checkpoints.first.category, WeatherCategory.rain);
    });
  });

  group('RouteRecommendationService — Multi-Factor Trip Scoring & Dedup', () {
    HazardRecord makeHazard(
      String key,
      RoadHazardClass cls,
      double lat,
      double lon, {
      int severity = 20,
      String source = 'physical',
      bool isSimulated = false,
    }) =>
        HazardRecord(
          dedupKey: key,
          hazardClass: cls,
          observationLat: lat,
          observationLon: lon,
          estimatedHazardLat: lat,
          estimatedHazardLon: lon,
          locationAccuracyMeters: 6.0,
          confidence: 0.88,
          severity: severity,
          firstObservedAt: tNow.subtract(const Duration(days: 1)),
          lastConfirmedAt: tNow.subtract(const Duration(hours: 6)),
          source: source,
          isSimulated: isSimulated,
        );

    test('Deduplicates hazards, uses perpendicular segment distance, ignores demo hazards, and prefers safer slightly longer route', () {
      const routeA = RouteOption(
        routeId: 'rA',
        name: 'Direct Route A',
        distanceKm: 10.0,
        estimatedDurationMinutes: 20.0,
        geometry: [LatLng(10.0000, 76.3000), LatLng(10.0900, 76.3000)],
      );
      const routeB = RouteOption(
        routeId: 'rB',
        name: 'Bypass Route B',
        distanceKm: 12.0,
        estimatedDurationMinutes: 24.0,
        geometry: [
          LatLng(10.0000, 76.3000),
          LatLng(10.0450, 76.3200),
          LatLng(10.0900, 76.3000),
        ],
      );

      // Pothole halfway along Route A's sparse straight segment (NOT near endpoints!)
      // Plus a duplicate record sharing the exact same dedupKey!
      // Plus a simulated DEMO hazard on Route B (MUST be ignored!)
      final hazards = [
        makeHazard('dup_p1', RoadHazardClass.pothole, 10.0450, 76.3000, severity: 22),
        makeHazard('dup_p1', RoadHazardClass.pothole, 10.0450, 76.3000, severity: 22),
        makeHazard('a_sb', RoadHazardClass.speedBreaker, 10.0500, 76.3000, severity: 20),
        makeHazard('a_ac', RoadHazardClass.alligatorCrack, 10.0550, 76.3000, severity: 20),
        makeHazard('demo_b', RoadHazardClass.pothole, 10.0450, 76.3200,
            source: 'demo', isSimulated: true),
      ].where((h) => !h.isSimulated && h.origin != HazardOrigin.demo).toList();

      final stormWeather = RouteWeatherSummary(
        checkpoints: [
          ForecastCheckpoint(
            label: 'Mid',
            location: const LatLng(10.0450, 76.3000),
            expectedTime: tDep.add(const Duration(minutes: 10)),
            progressFraction: 0.5,
            available: true,
            provider: 'Open-Meteo',
            category: WeatherCategory.heavyRain,
            description: 'Thunderstorm',
            isThunderstorm: true,
          ),
        ],
        averageRiskScore: 0.85,
        peakRiskScore: 0.90,
        isComplete: true,
        hasAnyForecast: true,
        summary: 'Thunderstorms forecast along route',
        fetchedAt: tNow,
      );
      final clearWeather = RouteWeatherSummary(
        checkpoints: [
          ForecastCheckpoint(
            label: 'Mid',
            location: const LatLng(10.0450, 76.3200),
            expectedTime: tDep.add(const Duration(minutes: 12)),
            progressFraction: 0.5,
            available: true,
            provider: 'Open-Meteo',
            category: WeatherCategory.clear,
            description: 'Clear sky',
          ),
        ],
        averageRiskScore: 0.0,
        peakRiskScore: 0.0,
        isComplete: true,
        hasAnyForecast: true,
        summary: 'Relatively favourable forecast conditions',
        fetchedAt: tNow,
      );

      final plans = RouteRecommendationService.evaluateTripPlans(
        routes: [routeA, routeB],
        weatherSummaries: [stormWeather, clearWeather],
        hazards: hazards,
        observedCoverage: const [],
        departureTime: tDep,
        now: tNow,
      );

      final planA = plans.firstWhere((p) => p.route.routeId == 'rA');
      final planB = plans.firstWhere((p) => p.route.routeId == 'rB');

      // Duplicate dedupKey counted ONCE -> 3 unique hazards, NOT 4!
      expect(planA.hazardCount, 3);
      expect(planB.hazardCount, 0);
      expect(planB.isRecommended, isTrue);
      expect(planB.safetyScore, greaterThan(planA.safetyScore + 20.0));
      expect(planB.recommendationReason, contains('fewer recorded road hazards'));
      expect(planB.recommendationReason, contains('more favourable expected weather'));
    });

    test('Reports single-route limitation and offline routing failure honestly', () async {
      final singleSvc = RouteRecommendationService(
        provider: _FakeRouteProvider(const [
          RouteOption(
            routeId: 'only_1',
            name: 'Only Street',
            distanceKm: 5.0,
            estimatedDurationMinutes: 12.0,
            geometry: [LatLng(9.93, 76.26), LatLng(9.96, 76.28)],
          ),
        ]),
        weatherForecastService: RouteWeatherForecastService(
          client: MockClient((_) async => throw const SocketException('offline')),
          clock: () => tNow,
        ),
      );
      final singleRes = await singleSvc.planTrip(
        origin: placeA,
        destination: placeB,
        departureTime: tDep,
        hazards: const [],
        observedCoverage: const [],
        now: tNow,
      );
      expect(singleRes.providerAvailable, isTrue);
      expect(singleRes.onlySingleRouteAvailable, isTrue);
      expect(singleRes.dataCaveat, contains('Only one drivable route'));
      expect(singleRes.plans.single.weather.hasAnyForecast, isFalse);

      final offlineSvc = RouteRecommendationService(
        provider: _FakeRouteProvider(const [], error: 'Offline'),
      );
      final offlineRes = await offlineSvc.planTrip(
        origin: placeA,
        destination: placeB,
        departureTime: tDep,
        hazards: const [],
        observedCoverage: const [],
        now: tNow,
      );
      expect(offlineRes.providerAvailable, isFalse);
      expect(offlineRes.plans, isEmpty);
      expect(offlineRes.errorMessage, isNotNull);
    });

    test('Excludes demo hazards by default and includes them when explicitly enabled', () async {
      final svc = RouteRecommendationService(
        provider: _FakeRouteProvider(const [
          RouteOption(
            routeId: 'r_demo',
            name: 'Main Road',
            distanceKm: 4.0,
            estimatedDurationMinutes: 8.0,
            geometry: [LatLng(10.0000, 76.3000), LatLng(10.0360, 76.3000)],
          ),
        ]),
        weatherForecastService: RouteWeatherForecastService(
          client: MockClient((_) async => throw const SocketException('offline')),
          clock: () => tNow,
        ),
      );
      final demoHazard = makeHazard(
        'demo_pot_1',
        RoadHazardClass.pothole,
        10.0150,
        76.3000,
        source: 'demo',
        isSimulated: true,
      );

      final excludedRes = await svc.planTrip(
        origin: placeA,
        destination: placeB,
        departureTime: tDep,
        hazards: [demoHazard],
        observedCoverage: const [],
        now: tNow,
      );
      expect(excludedRes.includesDemoHazards, isFalse);
      expect(excludedRes.plans.single.hazardCount, 0);

      final includedRes = await svc.planTrip(
        origin: placeA,
        destination: placeB,
        departureTime: tDep,
        hazards: [demoHazard],
        observedCoverage: const [],
        includeDemoHazards: true,
        now: tNow,
      );
      expect(includedRes.includesDemoHazards, isTrue);
      expect(includedRes.plans.single.hazardCount, 1);
      expect(includedRes.dataCaveat, contains('Simulated demo hazards are included'));
    });
  });

  group('HazardStore v3 Planned Trips Persistence', () {
    test('Saves, retrieves, detects outdated forecasts, and deletes planned trips', () async {
      final tmp = await Directory.systemTemp.createTemp('cd_trips_');
      final store = HazardStore(
        databaseFactoryOverride: databaseFactoryFfi,
        databasePathOverride: p.join(tmp.path, 'trips.db'),
      );
      addTearDown(() async {
        await store.close();
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final trip = SavedPlannedTrip(
        tripId: 'trip_abc',
        origin: placeA,
        destination: placeB,
        departureTime: tDep.add(const Duration(hours: 6)),
        selectedRouteId: 'osrm_1',
        selectedRouteName: 'Primary Street Route',
        distanceKm: 24.5,
        durationMinutes: 42.0,
        expectedArrivalTime: tDep.add(const Duration(hours: 6, minutes: 42)),
        safetyScore: 84.0,
        riskBandLabel: 'Lower Risk',
        hazardCount: 1,
        weatherSummary: 'Relatively favourable forecast conditions',
        weatherComplete: true,
        recommendationReason: 'Recommended: fastest option.',
        analyzedAt: tNow.subtract(const Duration(hours: 4)),
        hazardClassCounts: const {RoadHazardClass.pothole: 1},
      );
      expect(trip.isForecastOutdated(tNow), isTrue);

      await store.savePlannedTrip(trip);
      final loaded = await store.fetchPlannedTrips();
      expect(loaded.length, 1);
      expect(loaded.single.destination.shortName, 'Aluva');
      expect(loaded.single.hazardClassCounts[RoadHazardClass.pothole], 1);

      await store.deletePlannedTrip('trip_abc');
      expect(await store.fetchPlannedTrips(), isEmpty);
    });
  });

  group('PlanTripScreen Widget Smoke Test', () {
    testWidgets('Renders Safe Trip Planning landing view and opens New Trip form', (tester) async {
      final store = HazardStore(
        databaseFactoryOverride: databaseFactoryFfi,
        databasePathOverride: inMemoryDatabasePath,
      );
      final weatherSvc = WeatherService();
      final rm = RiskManager(
        GpsService(),
        weatherSvc,
        TimeContextService(),
        CarlaDemoService(),
        hazardStore: store,
      )..persistenceEnabled = false;
      addTearDown(() async {
        rm.dispose();
        await store.close();
      });

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<WeatherService>.value(value: weatherSvc),
            ChangeNotifierProvider<RiskManager>.value(value: rm),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: PlanTripScreen(enableNetworkTiles: false),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Safe Trip Planning'), findsOneWidget);
      expect(find.text('New Trip'), findsOneWidget);

      await tester.tap(find.text('New Trip'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('New Planned Trip'), findsOneWidget);
      expect(find.text('Include demo hazards'), findsOneWidget);
      expect(find.text('Analyze Routes'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

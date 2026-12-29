import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../models/hazard_record.dart';
import '../models/planned_trip.dart';
import '../models/road_hazard.dart';
import 'hazard_store.dart';
import 'route_weather_forecast_service.dart';

/// Configurable, transparent weights & thresholds for the `0..100`
/// Route Safety Score.
///
/// NOTE: These are **initial engineering heuristics**, not calibrated accident
/// probabilities. Scores reflect relative estimated exposure from available
/// road-hazard records, ETA-matched weather forecasts, detour practicality,
/// and observation coverage.
class RouteScoringConfig {
  final double maxHazardPenalty;
  final double maxWeatherPenalty;
  final double maxPracticalityPenalty;
  final double maxCoveragePenalty;
  final double lowerRiskMinScore;
  final double moderateRiskMinScore;
  final double elevatedRiskMinScore;
  final double detourToleranceRatio; // Extra duration ratio before steep penalty

  const RouteScoringConfig({
    this.maxHazardPenalty = 45.0,
    this.maxWeatherPenalty = 35.0,
    this.maxPracticalityPenalty = 15.0,
    this.maxCoveragePenalty = 5.0,
    this.lowerRiskMinScore = 80.0,
    this.moderateRiskMinScore = 60.0,
    this.elevatedRiskMinScore = 40.0,
    this.detourToleranceRatio = 0.25,
  });

  RouteRiskBand bandForScore(double score) {
    if (score >= lowerRiskMinScore) return RouteRiskBand.lowerRisk;
    if (score >= moderateRiskMinScore) return RouteRiskBand.moderateRisk;
    if (score >= elevatedRiskMinScore) return RouteRiskBand.elevatedRisk;
    return RouteRiskBand.higherRisk;
  }
}

/// Complete analyzed candidate route for Safe Trip Planning.
class TripRoutePlan {
  final RouteOption route;
  final DateTime departureTime;
  final DateTime expectedArrivalTime;
  final List<RouteHazardHit> matchedHazards;
  final Map<RoadHazardClass, int> classDistribution;
  final RouteWeatherSummary weather;
  final double observedCoverageRatio;
  final bool hasLowCoverageWarning;
  final RouteScoreBreakdown scoreBreakdown;
  final bool isRecommended;
  final String recommendationReason;
  final double extraMinutesVsFastest;
  final double extraKmVsShortest;

  const TripRoutePlan({
    required this.route,
    required this.departureTime,
    required this.expectedArrivalTime,
    required this.matchedHazards,
    required this.classDistribution,
    required this.weather,
    required this.observedCoverageRatio,
    required this.hasLowCoverageWarning,
    required this.scoreBreakdown,
    required this.isRecommended,
    required this.recommendationReason,
    required this.extraMinutesVsFastest,
    required this.extraKmVsShortest,
  });

  int get hazardCount => matchedHazards.length;
  double get safetyScore => scoreBreakdown.safetyScore;
}

/// Output of a full time-aware Safe Trip Planning analysis.
class TripPlanningResult {
  final PlaceSuggestion origin;
  final PlaceSuggestion destination;
  final DateTime departureTime;
  final DateTime analyzedAt;
  final List<TripRoutePlan> plans;
  final String providerStatus;
  final bool providerAvailable;
  final bool onlySingleRouteAvailable;
  final bool includesDemoHazards;
  final String? errorMessage;
  final String? dataCaveat;

  const TripPlanningResult({
    required this.origin,
    required this.destination,
    required this.departureTime,
    required this.analyzedAt,
    required this.plans,
    required this.providerStatus,
    required this.providerAvailable,
    this.onlySingleRouteAvailable = false,
    this.includesDemoHazards = false,
    this.errorMessage,
    this.dataCaveat,
  });

  TripRoutePlan? get recommendedPlan => plans.isEmpty
      ? null
      : plans.firstWhere((p) => p.isRecommended, orElse: () => plans.first);
}

class RouteOption {
  final String routeId;
  final String name;
  final double distanceKm;
  final double estimatedDurationMinutes;
  final List<LatLng> geometry;
  final bool isCarlaTopology;

  const RouteOption({
    required this.routeId,
    required this.name,
    required this.distanceKm,
    required this.estimatedDurationMinutes,
    required this.geometry,
    this.isCarlaTopology = false,
  });
}

class EvaluatedRoute {
  final RouteOption route;

  // RoadGuard exact baseline metrics: D_r = N_r / L_r
  final int hazardCount;
  final double baselineHazardDensityPerKm;
  final double? baselineDensityReductionPct;

  // ContextDrive 2.0 Coverage-Aware & Severity-Weighted metrics (Improvement 6)
  final double severityWeightedRiskPerKm;
  final double observedCoverageRatio; // [0..1] fraction of route points within 35m of observed telemetry
  final Map<RoadHazardClass, int> classDistribution;
  final double averageFreshness;
  final double averageConfidence;
  final bool hasLowCoverageWarning;
  final bool isRecommended;
  final String summaryLabel;

  const EvaluatedRoute({
    required this.route,
    required this.hazardCount,
    required this.baselineHazardDensityPerKm,
    this.baselineDensityReductionPct,
    required this.severityWeightedRiskPerKm,
    required this.observedCoverageRatio,
    required this.classDistribution,
    required this.averageFreshness,
    required this.averageConfidence,
    required this.hasLowCoverageWarning,
    required this.isRecommended,
    required this.summaryLabel,
  });
}

class RouteQueryResult {
  final List<EvaluatedRoute> routes;
  final String providerStatus;
  final bool providerAvailable;
  final String? errorMessage;

  const RouteQueryResult({
    required this.routes,
    required this.providerStatus,
    required this.providerAvailable,
    this.errorMessage,
  });
}

/// Abstract route provider allowing OSRM live street routing, CARLA map
/// topological alternative routes, and honest offline reporting.
abstract class RouteProvider {
  Future<({List<RouteOption> routes, String status, String? error})> fetchRoutes({
    required LatLng origin,
    required LatLng destination,
  });
}

class OsrmRouteProvider implements RouteProvider {
  OsrmRouteProvider({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;

  @override
  Future<({List<RouteOption> routes, String status, String? error})> fetchRoutes({
    required LatLng origin,
    required LatLng destination,
  }) async {
    try {
      final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/'
        '${origin.longitude},${origin.latitude};${destination.longitude},${destination.latitude}'
        '?alternatives=true&overview=full&geometries=geojson',
      );
      final resp = await _client.get(url).timeout(const Duration(seconds: 7));
      if (resp.statusCode != 200) {
        return (
          routes: const <RouteOption>[],
          status: 'Provider HTTP ${resp.statusCode}',
          error: 'Route provider returned HTTP ${resp.statusCode}',
        );
      }
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final rawRoutes = (data['routes'] as List<dynamic>? ?? const []);
      if (rawRoutes.isEmpty) {
        return (
          routes: const <RouteOption>[],
          status: 'No routes found',
          error: 'No drivable routes returned by provider.',
        );
      }

      final options = <RouteOption>[];
      for (int i = 0; i < rawRoutes.length; i++) {
        final r = rawRoutes[i] as Map<String, dynamic>;
        final distKm = ((r['distance'] as num?)?.toDouble() ?? 0.0) / 1000.0;
        final durMin = ((r['duration'] as num?)?.toDouble() ?? 0.0) / 60.0;
        final geom = r['geometry'] as Map<String, dynamic>?;
        final coords = (geom?['coordinates'] as List<dynamic>? ?? const []);
        final pts = coords
            .whereType<List>()
            .where((c) => c.length >= 2)
            .map((c) => LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble()))
            .toList();
        if (distKm <= 0 || pts.length < 2) continue;
        options.add(RouteOption(
          routeId: 'osrm_${i + 1}',
          name: i == 0 ? 'Primary Street Route' : 'Alternative Route ${i + 1}',
          distanceKm: distKm,
          estimatedDurationMinutes: durMin,
          geometry: pts,
        ));
      }

      return (
        routes: options,
        status: 'OSRM Live Routing (${options.length} routes)',
        error: null,
      );
    } catch (e) {
      return (
        routes: const <RouteOption>[],
        status: 'Offline / Provider Unavailable',
        error: 'Unable to fetch routes while offline or provider unreachable ($e).',
      );
    }
  }
}

/// Evaluates alternative routes using both RoadGuard's baseline Hazard Density
/// (`N_r / L_r`) and ContextDrive 2.0's coverage-aware, severity/freshness-weighted
/// road-hazard exposure scoring.
class RouteRecommendationService {
  RouteRecommendationService({
    RouteProvider? provider,
    RouteWeatherForecastService? weatherForecastService,
    RouteScoringConfig scoringConfig = const RouteScoringConfig(),
  })  : _provider = provider ?? OsrmRouteProvider(),
        _weatherForecastService =
            weatherForecastService ?? RouteWeatherForecastService(),
        _scoringConfig = scoringConfig;

  final RouteProvider _provider;
  final RouteWeatherForecastService _weatherForecastService;
  final RouteScoringConfig _scoringConfig;

  /// Full pre-trip analysis combining real alternative routes, ETA-matched
  /// forecast weather checkpoints, and deduplicated physical/community hazards.
  /// Never fabricates alternative routes or future weather forecasts.
  Future<TripPlanningResult> planTrip({
    required PlaceSuggestion origin,
    required PlaceSuggestion destination,
    required DateTime departureTime,
    required List<HazardRecord> hazards,
    required List<({double lat, double lon, String source, DateTime observedAt})>
        observedCoverage,
    bool includeDemoHazards = false,
    DateTime? now,
  }) async {
    final evalNow = now ?? DateTime.now();
    // Exclude simulated demo hazards by default so real trip planning stays
    // strictly isolated unless the user explicitly enables demo hazards.
    final eligibleHazards = includeDemoHazards
        ? hazards
        : hazards
            .where((h) => !h.isSimulated && h.origin != HazardOrigin.demo)
            .toList(growable: false);

    final routeRes = await _provider.fetchRoutes(
      origin: origin.location,
      destination: destination.location,
    );
    if (routeRes.routes.isEmpty) {
      return TripPlanningResult(
        origin: origin,
        destination: destination,
        departureTime: departureTime,
        analyzedAt: evalNow,
        plans: const [],
        providerStatus: routeRes.status,
        providerAvailable: false,
        errorMessage: routeRes.error ?? 'No drivable routes available.',
      );
    }

    // Fetch ETA-aware weather forecast for every returned route in parallel.
    final forecasts = await Future.wait(
      routeRes.routes.map(
        (r) => _weatherForecastService.fetchRouteForecast(
          geometry: r.geometry,
          departureTime: departureTime,
          durationMinutes: r.estimatedDurationMinutes,
          distanceKm: r.distanceKm,
        ),
      ),
    );

    final plans = evaluateTripPlans(
      routes: routeRes.routes,
      weatherSummaries: forecasts,
      hazards: eligibleHazards,
      observedCoverage: observedCoverage,
      departureTime: departureTime,
      config: _scoringConfig,
      now: evalNow,
    );

    final singleRoute = plans.length == 1;
    final incompleteWeather = plans.any((p) => !p.weather.isComplete);
    final caveats = <String>[];
    if (singleRoute) {
      caveats.add('Only one drivable route was returned by the routing provider.');
    }
    if (incompleteWeather) {
      final anyAvail = plans.any((p) => p.weather.hasAnyForecast);
      caveats.add(
        anyAvail
            ? 'Weather forecast data is partial along at least one route.'
            : 'Weather forecast was unavailable for this departure time; scoring excludes weather.',
      );
    }
    if (includeDemoHazards) {
      caveats.add('Simulated demo hazards are included in this comparison.');
    }
    if (eligibleHazards.isEmpty) {
      caveats.add(
        includeDemoHazards
            ? 'No recorded or demo hazards found locally; unrecorded roads may still contain hazards.'
            : 'No recorded real-world hazards found locally; unrecorded roads may still contain hazards.',
      );
    }

    return TripPlanningResult(
      origin: origin,
      destination: destination,
      departureTime: departureTime,
      analyzedAt: evalNow,
      plans: plans,
      providerStatus: routeRes.status,
      providerAvailable: true,
      onlySingleRouteAvailable: singleRoute,
      includesDemoHazards: includeDemoHazards,
      dataCaveat: caveats.isEmpty ? null : caveats.join(' '),
    );
  }

  /// Pure, deterministic trip scoring & explainable recommendation function
  /// (fully testable offline without network calls).
  static List<TripRoutePlan> evaluateTripPlans({
    required List<RouteOption> routes,
    required List<RouteWeatherSummary> weatherSummaries,
    required List<HazardRecord> hazards,
    required List<({double lat, double lon, String source, DateTime observedAt})>
        observedCoverage,
    required DateTime departureTime,
    RouteScoringConfig config = const RouteScoringConfig(),
    DateTime? now,
  }) {
    if (routes.isEmpty) return const [];
    final evalNow = now ?? DateTime.now();

    final minTime = routes.map((r) => r.estimatedDurationMinutes).reduce(math.min);
    final minDist = routes.map((r) => r.distanceKm).reduce(math.min);

    final rawPlans = <({
      RouteOption route,
      DateTime arrival,
      List<RouteHazardHit> hits,
      Map<RoadHazardClass, int> distMap,
      RouteWeatherSummary weather,
      double coverage,
      double hazardPenalty,
      double weatherPenalty,
      double practicalityPenalty,
      double coveragePenalty,
      double finalScore,
      double extraMin,
      double extraKm,
      List<String> reasons,
    })>[];

    for (var i = 0; i < routes.length; i++) {
      final route = routes[i];
      final weather = i < weatherSummaries.length
          ? weatherSummaries[i]
          : RouteWeatherSummary.unavailable('Forecast missing', fetchedAt: evalNow);

      final hits = _matchHazardsDeduplicated(route.geometry, hazards, evalNow);
      final distMap = <RoadHazardClass, int>{};
      var weightedSum = 0.0;
      for (final hit in hits) {
        final h = hit.hazard;
        distMap[h.hazardClass] = (distMap[h.hazardClass] ?? 0) + 1;
        final reliability = h.reliabilityScore(evalNow);
        final repeatFactor = 1.0 + math.min((h.repeatCount - 1) * 0.15, 0.75);
        final proximityFactor = (1.0 - (hit.distanceToRouteMeters / 60.0)).clamp(0.45, 1.0);
        weightedSum += h.severity *
            hit.freshnessWeight *
            (0.5 + 0.5 * reliability) *
            repeatFactor *
            proximityFactor;
      }

      // Coverage along interpolated route points
      final samples = _sampleRoutePoints(route.geometry, maxSamples: 40);
      var covered = 0;
      if (observedCoverage.isNotEmpty && samples.isNotEmpty) {
        for (final pt in samples) {
          final isCovered = observedCoverage.any(
            (obs) =>
                HazardStore.haversineMeters(pt.latitude, pt.longitude, obs.lat, obs.lon) <=
                40.0,
          );
          if (isCovered) covered++;
        }
      }
      final coverageRatio = samples.isEmpty ? 0.0 : covered / samples.length;

      // Normalized hazard exposure: combines total weighted hazard impact AND
      // density per km so short routes with 5 severe potholes still score poorly
      // while very long routes aren't falsely penalized for distance alone.
      final lenKm = math.max(0.5, route.distanceKm);
      final weightedPerKm = weightedSum / lenKm;
      final normalizedHazard = math.min(
        1.0,
        (weightedPerKm / 18.0) * 0.55 + (weightedSum / 90.0) * 0.45,
      );
      final hazardPenalty = normalizedHazard * config.maxHazardPenalty;

      // Weather penalty from ETA-matched checkpoints (0 penalty if no forecast;
      // explicitly flagged as incomplete instead of fabricating conditions).
      final weatherRiskBlend = weather.hasAnyForecast
          ? (weather.averageRiskScore * 0.65 + weather.peakRiskScore * 0.35)
          : 0.0;
      final weatherPenalty =
          (weatherRiskBlend.clamp(0.0, 1.0)) * config.maxWeatherPenalty;

      // Practicality penalty prevents extreme detours from beating a direct route.
      final extraMin = math.max(0.0, route.estimatedDurationMinutes - minTime);
      final extraKm = math.max(0.0, route.distanceKm - minDist);
      final timeRatio = minTime > 0 ? extraMin / minTime : 0.0;
      double practicalityFactor;
      if (timeRatio <= config.detourToleranceRatio) {
        practicalityFactor = (timeRatio / config.detourToleranceRatio) * 0.30;
      } else {
        practicalityFactor = (0.30 + ((timeRatio - config.detourToleranceRatio) * 1.4))
            .clamp(0.30, 1.0);
      }
      final practicalityPenalty = practicalityFactor * config.maxPracticalityPenalty;

      // Modest coverage uncertainty penalty when route has almost no local telemetry.
      final coveragePenalty = coverageRatio < 0.15
          ? config.maxCoveragePenalty
          : (1.0 - coverageRatio) * (config.maxCoveragePenalty * 0.4);

      final rawScore =
          100.0 - hazardPenalty - weatherPenalty - practicalityPenalty - coveragePenalty;
      final finalScore = rawScore.clamp(0.0, 100.0);

      final reasons = <String>[];
      if (hits.isEmpty) {
        reasons.add(
          coverageRatio < 0.15
              ? 'No local hazards recorded (low coverage — do not assume road is hazard-free).'
              : 'No recorded road hazards along observed segments.',
        );
      } else {
        final severeCount = hits.where((h) => h.hazard.severity >= 20).length;
        reasons.add(
          severeCount > 0
              ? '${hits.length} recorded hazard(s), including $severeCount high-severity.'
              : '${hits.length} minor/moderate recorded hazard(s).',
        );
      }
      if (weather.hasAnyForecast) {
        reasons.add(weather.summary);
      } else {
        reasons.add('Weather forecast unavailable for expected travel window.');
      }
      if (extraMin >= 1.0) {
        reasons.add('+${extraMin.round()} min (+${extraKm.toStringAsFixed(1)} km) vs fastest route.');
      }

      rawPlans.add((
        route: route,
        arrival: departureTime.add(
          Duration(seconds: (route.estimatedDurationMinutes * 60.0).round()),
        ),
        hits: hits,
        distMap: distMap,
        weather: weather,
        coverage: coverageRatio,
        hazardPenalty: hazardPenalty,
        weatherPenalty: weatherPenalty,
        practicalityPenalty: practicalityPenalty,
        coveragePenalty: coveragePenalty,
        finalScore: finalScore,
        extraMin: extraMin,
        extraKm: extraKm,
        reasons: reasons,
      ));
    }

    // Pick recommended route: highest safety score (ties broken by shorter time)
    var bestIdx = 0;
    for (var i = 1; i < rawPlans.length; i++) {
      final curr = rawPlans[i];
      final best = rawPlans[bestIdx];
      if (curr.finalScore > best.finalScore + 0.05 ||
          ((curr.finalScore - best.finalScore).abs() <= 0.05 &&
              curr.route.estimatedDurationMinutes < best.route.estimatedDurationMinutes)) {
        bestIdx = i;
      }
    }

    final bestPlan = rawPlans[bestIdx];
    final fastestPlan = rawPlans.reduce(
      (a, b) => a.route.estimatedDurationMinutes <= b.route.estimatedDurationMinutes ? a : b,
    );

    final result = <TripRoutePlan>[];
    for (var i = 0; i < rawPlans.length; i++) {
      final p = rawPlans[i];
      final isBest = i == bestIdx;
      final recReason = _buildRecommendationText(
        plan: p,
        isBest: isBest,
        bestPlan: bestPlan,
        fastestPlan: fastestPlan,
        totalRoutes: rawPlans.length,
      );
      result.add(TripRoutePlan(
        route: p.route,
        departureTime: departureTime,
        expectedArrivalTime: p.arrival,
        matchedHazards: p.hits,
        classDistribution: p.distMap,
        weather: p.weather,
        observedCoverageRatio: p.coverage,
        hasLowCoverageWarning: p.coverage < 0.15,
        scoreBreakdown: RouteScoreBreakdown(
          safetyScore: p.finalScore,
          band: config.bandForScore(p.finalScore),
          hazardPenalty: p.hazardPenalty,
          weatherPenalty: p.weatherPenalty,
          practicalityPenalty: p.practicalityPenalty,
          coveragePenalty: p.coveragePenalty,
          reasons: p.reasons,
        ),
        isRecommended: isBest,
        recommendationReason: recReason,
        extraMinutesVsFastest: p.extraMin,
        extraKmVsShortest: p.extraKm,
      ));
    }

    // Return recommended route first, then remaining sorted by score descending
    result.sort((a, b) {
      if (a.isRecommended != b.isRecommended) return a.isRecommended ? -1 : 1;
      return b.safetyScore.compareTo(a.safetyScore);
    });
    return result;
  }

  static String _buildRecommendationText({
    required ({
      RouteOption route,
      DateTime arrival,
      List<RouteHazardHit> hits,
      Map<RoadHazardClass, int> distMap,
      RouteWeatherSummary weather,
      double coverage,
      double hazardPenalty,
      double weatherPenalty,
      double practicalityPenalty,
      double coveragePenalty,
      double finalScore,
      double extraMin,
      double extraKm,
      List<String> reasons,
    }) plan,
    required bool isBest,
    required ({
      RouteOption route,
      DateTime arrival,
      List<RouteHazardHit> hits,
      Map<RoadHazardClass, int> distMap,
      RouteWeatherSummary weather,
      double coverage,
      double hazardPenalty,
      double weatherPenalty,
      double practicalityPenalty,
      double coveragePenalty,
      double finalScore,
      double extraMin,
      double extraKm,
      List<String> reasons,
    }) bestPlan,
    required ({
      RouteOption route,
      DateTime arrival,
      List<RouteHazardHit> hits,
      Map<RoadHazardClass, int> distMap,
      RouteWeatherSummary weather,
      double coverage,
      double hazardPenalty,
      double weatherPenalty,
      double practicalityPenalty,
      double coveragePenalty,
      double finalScore,
      double extraMin,
      double extraKm,
      List<String> reasons,
    }) fastestPlan,
    required int totalRoutes,
  }) {
    if (totalRoutes == 1) {
      return plan.weather.hasAnyForecast
          ? 'Only one route was returned by the provider; review weather and ${plan.hits.length} recorded hazard(s) before departing.'
          : 'Only one route was returned by the provider; weather forecast was unavailable.';
    }
    if (!isBest) {
      final scoreDiff = (bestPlan.finalScore - plan.finalScore).round();
      return '${scoreDiff > 0 ? "$scoreDiff pts higher estimated risk" : "Slightly less favourable"} than ${bestPlan.route.name}.';
    }
    if (plan.route.routeId == fastestPlan.route.routeId) {
      final parts = <String>[];
      parts.add('fastest option');
      if (plan.hits.isEmpty) {
        parts.add(plan.coverage < 0.15 ? 'no locally recorded hazards (limited coverage)' : 'lowest hazard exposure');
      } else {
        parts.add('${plan.hits.length} recorded hazard(s)');
      }
      if (plan.weather.hasAnyForecast && plan.weather.averageRiskScore < 0.25) {
        parts.add('favourable forecast weather');
      }
      return 'Recommended: ${parts.join(', ')}.';
    }

    final advantages = <String>[];
    if (plan.hits.length < fastestPlan.hits.length) {
      advantages.add('fewer recorded road hazards (${plan.hits.length} vs ${fastestPlan.hits.length})');
    } else if (plan.hazardPenalty < fastestPlan.hazardPenalty - 2.0) {
      advantages.add('lower hazard severity exposure');
    }
    if (plan.weather.hasAnyForecast &&
        fastestPlan.weather.hasAnyForecast &&
        plan.weatherPenalty < fastestPlan.weatherPenalty - 2.5) {
      advantages.add('more favourable expected weather conditions');
    }
    final timeNote = plan.extraMin >= 1.0
        ? 'with only ${plan.extraMin.round()} min additional travel time'
        : 'with similar travel time';
    if (advantages.isEmpty) {
      return 'Recommended for the best overall safety and travel-time balance $timeNote.';
    }
    return 'Recommended because it has ${advantages.join(' and ')}, $timeNote.';
  }

  static List<RouteHazardHit> _matchHazardsDeduplicated(
    List<LatLng> geometry,
    List<HazardRecord> hazards,
    DateTime evalNow,
  ) {
    final seen = <String>{};
    final hits = <RouteHazardHit>[];
    for (final h in hazards) {
      if (seen.contains(h.dedupKey)) continue;
      final minM = _minDistanceToPolylineMeters(
        LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
        geometry,
      );
      final corridorRadius =
          math.max(25.0, math.min(h.locationAccuracyMeters + 12.0, 45.0));
      if (minM <= corridorRadius) {
        seen.add(h.dedupKey);
        hits.add(RouteHazardHit(
          hazard: h,
          distanceToRouteMeters: minM,
          freshnessWeight: h.freshnessWeight(evalNow),
        ));
      }
    }
    return hits;
  }

  Future<RouteQueryResult> recommendRoutes({
    required LatLng origin,
    required LatLng destination,
    required List<HazardRecord> hazards,
    required List<({double lat, double lon, String source, DateTime observedAt})>
        observedCoverage,
    List<RouteOption>? overrideRoutes,
    DateTime? now,
  }) async {
    final evalNow = now ?? DateTime.now();

    final List<RouteOption> rawRoutes;
    final String status;
    final String? err;

    if (overrideRoutes != null) {
      rawRoutes = overrideRoutes;
      status = 'CARLA Topology Routes (${rawRoutes.length})';
      err = null;
    } else {
      final res = await _provider.fetchRoutes(origin: origin, destination: destination);
      rawRoutes = res.routes;
      status = res.status;
      err = res.error;
    }

    if (rawRoutes.isEmpty) {
      return RouteQueryResult(
        routes: const [],
        providerStatus: status,
        providerAvailable: false,
        errorMessage: err ?? 'No alternative routes available.',
      );
    }

    final evaluated = evaluateRouteOptions(
      routes: rawRoutes,
      hazards: hazards,
      observedCoverage: observedCoverage,
      now: evalNow,
    );

    return RouteQueryResult(
      routes: evaluated,
      providerStatus: status,
      providerAvailable: true,
    );
  }

  /// Pure, deterministic evaluation function testable offline without network calls.
  static List<EvaluatedRoute> evaluateRouteOptions({
    required List<RouteOption> routes,
    required List<HazardRecord> hazards,
    required List<({double lat, double lon, String source, DateTime observedAt})>
        observedCoverage,
    DateTime? now,
  }) {
    if (routes.isEmpty) return const [];
    final evalNow = now ?? DateTime.now();

    // First compute raw metrics per route
    final draft = <({
      RouteOption route,
      int count,
      double density,
      double weightedRiskPerKm,
      double coverageRatio,
      Map<RoadHazardClass, int> dist,
      double avgFresh,
      double avgConf,
    })>[];

    for (final route in routes) {
      final matchedHazards = <HazardRecord>[];
      final distMap = <RoadHazardClass, int>{};
      for (final h in hazards) {
        final minM = _minDistanceToPolylineMeters(
          LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
          route.geometry,
        );
        // Include location uncertainty margin up to 35m
        final corridorRadius = math.max(25.0, math.min(h.locationAccuracyMeters + 12.0, 45.0));
        if (minM <= corridorRadius) {
          matchedHazards.add(h);
          distMap[h.hazardClass] = (distMap[h.hazardClass] ?? 0) + 1;
        }
      }

      // Compute observed telemetry coverage along sampled route points
      final samples = _sampleRoutePoints(route.geometry, maxSamples: 40);
      var covered = 0;
      if (observedCoverage.isNotEmpty && samples.isNotEmpty) {
        for (final pt in samples) {
          final isCovered = observedCoverage.any(
            (obs) =>
                HazardStore.haversineMeters(pt.latitude, pt.longitude, obs.lat, obs.lon) <=
                40.0,
          );
          if (isCovered) covered++;
        }
      }
      final coverageRatio = samples.isEmpty ? 0.0 : covered / samples.length;

      final lenKm = math.max(0.05, route.distanceKm);
      final density = matchedHazards.length / lenKm;

      var weightedSum = 0.0;
      var freshSum = 0.0;
      var confSum = 0.0;
      for (final h in matchedHazards) {
        final fresh = h.freshnessWeight(evalNow);
        final reliability = h.reliabilityScore(evalNow);
        final repeatFactor = 1.0 + math.min((h.repeatCount - 1) * 0.15, 0.75);
        weightedSum += h.severity * fresh * (0.5 + 0.5 * reliability) * repeatFactor;
        freshSum += fresh;
        confSum += h.confidence;
      }

      final weightedPerKm = weightedSum / lenKm;
      final avgFresh = matchedHazards.isEmpty ? 0.0 : freshSum / matchedHazards.length;
      final avgConf = matchedHazards.isEmpty ? 0.0 : confSum / matchedHazards.length;

      draft.add((
        route: route,
        count: matchedHazards.length,
        density: density,
        weightedRiskPerKm: weightedPerKm,
        coverageRatio: coverageRatio,
        dist: distMap,
        avgFresh: avgFresh,
        avgConf: avgConf,
      ));
    }

    // Choose best route accounting for BOTH hazard risk AND whether data coverage exists!
    // Never crown an unobserved route "Safest" over an observed low-hazard route.
    final minTime = draft.map((d) => d.route.estimatedDurationMinutes).reduce(math.min);
    final baselineMaxDensity = draft.map((d) => d.density).reduce(math.max);

    int bestIndex = 0;
    double bestCombinedScore = double.infinity;
    for (int i = 0; i < draft.length; i++) {
      final d = draft[i];
      final timePenalty = minTime > 0
          ? ((d.route.estimatedDurationMinutes - minTime) / minTime) * 4.0
          : 0.0;
      // Unknown/unobserved coverage incurs an explicit uncertainty penalty so it is not
      // naively treated as zero-risk safe asphalt.
      final uncertaintyPenalty = d.coverageRatio < 0.15 ? 18.0 : (1.0 - d.coverageRatio) * 5.0;
      final score = d.weightedRiskPerKm + timePenalty + uncertaintyPenalty;
      if (score < bestCombinedScore) {
        bestCombinedScore = score;
        bestIndex = i;
      }
    }

    final results = <EvaluatedRoute>[];
    for (int i = 0; i < draft.length; i++) {
      final d = draft[i];
      final lowCov = d.coverageRatio < 0.15;
      final hrr = baselineMaxDensity > 0
          ? ((baselineMaxDensity - d.density) / baselineMaxDensity) * 100.0
          : 0.0;
      final isBest = i == bestIndex;

      String label;
      if (lowCov && d.count == 0) {
        label = 'Insufficient coverage — do NOT assume safe';
      } else if (isBest) {
        label = 'Recommended (${d.density.toStringAsFixed(1)} hazards/km)';
      } else {
        label = '${d.count} hazards (${d.density.toStringAsFixed(1)}/km)';
      }

      results.add(EvaluatedRoute(
        route: d.route,
        hazardCount: d.count,
        baselineHazardDensityPerKm: d.density,
        baselineDensityReductionPct: hrr,
        severityWeightedRiskPerKm: d.weightedRiskPerKm,
        observedCoverageRatio: d.coverageRatio,
        classDistribution: d.dist,
        averageFreshness: d.avgFresh,
        averageConfidence: d.avgConf,
        hasLowCoverageWarning: lowCov,
        isRecommended: isBest,
        summaryLabel: label,
      ));
    }

    return results;
  }

  static List<LatLng> _sampleRoutePoints(List<LatLng> geometry, {int maxSamples = 40}) {
    if (geometry.length < 2) return geometry;
    // Interpolate evenly along every segment so sparse polylines don't over-weight endpoints.
    final interpolated = <LatLng>[];
    final perSeg = math.max(2, (maxSamples / (geometry.length - 1)).ceil());
    for (int i = 0; i < geometry.length - 1; i++) {
      final a = geometry[i];
      final b = geometry[i + 1];
      for (int k = 0; k < perSeg; k++) {
        final f = k / perSeg;
        interpolated.add(LatLng(
          a.latitude + (b.latitude - a.latitude) * f,
          a.longitude + (b.longitude - a.longitude) * f,
        ));
      }
    }
    interpolated.add(geometry.last);
    if (interpolated.length <= maxSamples) return interpolated;
    final step = interpolated.length / maxSamples;
    return List.generate(
      maxSamples,
      (i) => interpolated[(i * step).floor().clamp(0, interpolated.length - 1)],
    );
  }

  /// Computes true minimum perpendicular distance from [pt] to any polyline
  /// segment in meters (so sparse highway segments never miss hazards between
  /// consecutive vertices).
  static double _minDistanceToPolylineMeters(LatLng pt, List<LatLng> line) {
    if (line.isEmpty) return double.infinity;
    if (line.length == 1) {
      return HazardStore.haversineMeters(
        pt.latitude,
        pt.longitude,
        line.first.latitude,
        line.first.longitude,
      );
    }
    var best = double.infinity;
    for (var i = 0; i < line.length - 1; i++) {
      final d = _pointToSegmentMeters(pt, line[i], line[i + 1]);
      if (d < best) best = d;
    }
    return best;
  }

  static double _pointToSegmentMeters(LatLng p, LatLng a, LatLng b) {
    const degToRad = math.pi / 180.0;
    const metersPerLatDeg = 111320.0;
    final refLatRad = ((a.latitude + b.latitude) * 0.5) * degToRad;
    final metersPerLonDeg = metersPerLatDeg * math.cos(refLatRad).abs();

    final ax = (a.longitude - p.longitude) * metersPerLonDeg;
    final ay = (a.latitude - p.latitude) * metersPerLatDeg;
    final bx = (b.longitude - p.longitude) * metersPerLonDeg;
    final by = (b.latitude - p.latitude) * metersPerLatDeg;
    final dx = bx - ax;
    final dy = by - ay;
    final lenSq = dx * dx + dy * dy;
    if (lenSq <= 1e-6) {
      return math.sqrt(ax * ax + ay * ay);
    }
    final t = (-(ax * dx + ay * dy) / lenSq).clamp(0.0, 1.0);
    final cx = ax + t * dx;
    final cy = ay + t * dy;
    return math.sqrt(cx * cx + cy * cy);
  }
}

import 'dart:convert';

import 'package:latlong2/latlong.dart';

import '../models/context_vector.dart';
import '../models/hazard_record.dart';
import '../models/road_hazard.dart';

/// Geocoded place suggestion returned by [GeocodingService].
class PlaceSuggestion {
  final String displayName;
  final String shortName;
  final LatLng location;

  const PlaceSuggestion({
    required this.displayName,
    required this.shortName,
    required this.location,
  });

  Map<String, dynamic> toJson() => {
        'displayName': displayName,
        'shortName': shortName,
        'lat': location.latitude,
        'lon': location.longitude,
      };

  factory PlaceSuggestion.fromJson(Map<String, dynamic> json) =>
      PlaceSuggestion(
        displayName: (json['displayName'] as String?) ?? '',
        shortName: (json['shortName'] as String?) ?? '',
        location: LatLng(
          (json['lat'] as num).toDouble(),
          (json['lon'] as num).toDouble(),
        ),
      );
}

/// Weather forecast evaluated at a specific route checkpoint and expected ETA.
class ForecastCheckpoint {
  final String label;
  final LatLng location;
  final DateTime expectedTime;
  final double progressFraction;
  final bool available;
  final String provider;
  final WeatherCategory category;
  final String description;
  final double? temperatureC;
  final int? precipitationProbabilityPct;
  final double? precipitationMm;
  final int? visibilityMeters;
  final double? windSpeedKmh;
  final bool isThunderstorm;
  final String? unavailableReason;

  const ForecastCheckpoint({
    required this.label,
    required this.location,
    required this.expectedTime,
    required this.progressFraction,
    required this.available,
    required this.provider,
    this.category = WeatherCategory.unknown,
    this.description = 'Forecast unavailable',
    this.temperatureC,
    this.precipitationProbabilityPct,
    this.precipitationMm,
    this.visibilityMeters,
    this.windSpeedKmh,
    this.isThunderstorm = false,
    this.unavailableReason,
  });

  /// Transparent per-checkpoint weather risk score in `[0..1]`.
  double get riskScore {
    if (!available) return 0.0;
    var r = 0.0;
    if (isThunderstorm) {
      r += 0.72;
    } else if (category == WeatherCategory.heavyRain) {
      r += 0.62;
    } else if (category == WeatherCategory.fog) {
      r += 0.48;
    } else if (category == WeatherCategory.rain) {
      r += 0.34;
    }

    final precipMm = precipitationMm ?? 0.0;
    if (precipMm >= 7.5) {
      r = r < 0.70 ? 0.70 : r + 0.12;
    } else if (precipMm >= 2.5) {
      r = r < 0.42 ? 0.42 : r + 0.08;
    } else if (precipMm >= 0.4) {
      r += 0.08;
    }

    final prob = precipitationProbabilityPct ?? 0;
    if (prob >= 75) {
      r += 0.15;
    } else if (prob >= 45) {
      r += 0.08;
    }

    final vis = visibilityMeters;
    if (vis != null) {
      if (vis < 1000) {
        r += 0.35;
      } else if (vis < 3000) {
        r += 0.20;
      } else if (vis < 6000) {
        r += 0.08;
      }
    }

    final wind = windSpeedKmh ?? 0.0;
    if (wind >= 50.0) {
      r += 0.28;
    } else if (wind >= 35.0) {
      r += 0.14;
    }

    return r.clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'label': label,
        'lat': location.latitude,
        'lon': location.longitude,
        'expectedTime': expectedTime.toIso8601String(),
        'progressFraction': progressFraction,
        'available': available,
        'provider': provider,
        'category': category.name,
        'description': description,
        'temperatureC': temperatureC,
        'precipitationProbabilityPct': precipitationProbabilityPct,
        'precipitationMm': precipitationMm,
        'visibilityMeters': visibilityMeters,
        'windSpeedKmh': windSpeedKmh,
        'isThunderstorm': isThunderstorm,
        'unavailableReason': unavailableReason,
      };

  factory ForecastCheckpoint.fromJson(Map<String, dynamic> json) =>
      ForecastCheckpoint(
        label: (json['label'] as String?) ?? 'Checkpoint',
        location: LatLng(
          (json['lat'] as num).toDouble(),
          (json['lon'] as num).toDouble(),
        ),
        expectedTime: DateTime.parse(json['expectedTime'] as String),
        progressFraction: (json['progressFraction'] as num?)?.toDouble() ?? 0.0,
        available: (json['available'] as bool?) ?? false,
        provider: (json['provider'] as String?) ?? 'Unknown',
        category: WeatherCategory.values.firstWhere(
          (c) => c.name == json['category'],
          orElse: () => WeatherCategory.unknown,
        ),
        description: (json['description'] as String?) ?? 'Forecast unavailable',
        temperatureC: (json['temperatureC'] as num?)?.toDouble(),
        precipitationProbabilityPct:
            (json['precipitationProbabilityPct'] as num?)?.toInt(),
        precipitationMm: (json['precipitationMm'] as num?)?.toDouble(),
        visibilityMeters: (json['visibilityMeters'] as num?)?.toInt(),
        windSpeedKmh: (json['windSpeedKmh'] as num?)?.toDouble(),
        isThunderstorm: (json['isThunderstorm'] as bool?) ?? false,
        unavailableReason: json['unavailableReason'] as String?,
      );
}

/// Aggregated forecast safety summary for a single candidate route.
class RouteWeatherSummary {
  final List<ForecastCheckpoint> checkpoints;
  final double averageRiskScore; // [0..1]
  final double peakRiskScore; // [0..1]
  final bool isComplete;
  final bool hasAnyForecast;
  final String summary;
  final String? incompleteReason;
  final DateTime fetchedAt;

  const RouteWeatherSummary({
    required this.checkpoints,
    required this.averageRiskScore,
    required this.peakRiskScore,
    required this.isComplete,
    required this.hasAnyForecast,
    required this.summary,
    this.incompleteReason,
    required this.fetchedAt,
  });

  static RouteWeatherSummary unavailable(String reason, {DateTime? fetchedAt}) =>
      RouteWeatherSummary(
        checkpoints: const [],
        averageRiskScore: 0.0,
        peakRiskScore: 0.0,
        isComplete: false,
        hasAnyForecast: false,
        summary: 'Weather forecast unavailable',
        incompleteReason: reason,
        fetchedAt: fetchedAt ?? DateTime.now(),
      );

  Map<String, dynamic> toJson() => {
        'checkpoints': checkpoints.map((c) => c.toJson()).toList(),
        'averageRiskScore': averageRiskScore,
        'peakRiskScore': peakRiskScore,
        'isComplete': isComplete,
        'hasAnyForecast': hasAnyForecast,
        'summary': summary,
        'incompleteReason': incompleteReason,
        'fetchedAt': fetchedAt.toIso8601String(),
      };

  factory RouteWeatherSummary.fromJson(Map<String, dynamic> json) =>
      RouteWeatherSummary(
        checkpoints: ((json['checkpoints'] as List<dynamic>?) ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(ForecastCheckpoint.fromJson)
            .toList(),
        averageRiskScore: (json['averageRiskScore'] as num?)?.toDouble() ?? 0.0,
        peakRiskScore: (json['peakRiskScore'] as num?)?.toDouble() ?? 0.0,
        isComplete: (json['isComplete'] as bool?) ?? false,
        hasAnyForecast: (json['hasAnyForecast'] as bool?) ?? false,
        summary: (json['summary'] as String?) ?? 'Weather forecast unavailable',
        incompleteReason: json['incompleteReason'] as String?,
        fetchedAt: json['fetchedAt'] != null
            ? DateTime.parse(json['fetchedAt'] as String)
            : DateTime.now(),
      );
}

/// Risk classification bands for the configurable `0..100` Route Safety Score.
///
/// NOTE: Initial heuristic thresholds (not scientifically validated accident
/// probabilities). Configurable via [RouteScoringConfig].
enum RouteRiskBand {
  lowerRisk('Lower Risk'),
  moderateRisk('Moderate Risk'),
  elevatedRisk('Elevated Risk'),
  higherRisk('Higher Risk');

  const RouteRiskBand(this.label);
  final String label;
}

/// Matched hazard record geographically relevant to a route.
class RouteHazardHit {
  final HazardRecord hazard;
  final double distanceToRouteMeters;
  final double freshnessWeight;

  const RouteHazardHit({
    required this.hazard,
    required this.distanceToRouteMeters,
    required this.freshnessWeight,
  });
}

/// Transparent breakdown explaining how a `0..100` Route Safety Score was computed.
class RouteScoreBreakdown {
  final double safetyScore; // [0..100] higher = lower estimated risk
  final RouteRiskBand band;
  final double hazardPenalty; // [0..maxHazardPenalty]
  final double weatherPenalty; // [0..maxWeatherPenalty]
  final double practicalityPenalty; // [0..maxPracticalityPenalty]
  final double coveragePenalty; // [0..maxCoveragePenalty]
  final List<String> reasons;

  const RouteScoreBreakdown({
    required this.safetyScore,
    required this.band,
    required this.hazardPenalty,
    required this.weatherPenalty,
    required this.practicalityPenalty,
    required this.coveragePenalty,
    required this.reasons,
  });

  Map<String, dynamic> toJson() => {
        'safetyScore': safetyScore,
        'band': band.name,
        'hazardPenalty': hazardPenalty,
        'weatherPenalty': weatherPenalty,
        'practicalityPenalty': practicalityPenalty,
        'coveragePenalty': coveragePenalty,
        'reasons': reasons,
      };

  factory RouteScoreBreakdown.fromJson(Map<String, dynamic> json) =>
      RouteScoreBreakdown(
        safetyScore: (json['safetyScore'] as num?)?.toDouble() ?? 50.0,
        band: RouteRiskBand.values.firstWhere(
          (b) => b.name == json['band'],
          orElse: () => RouteRiskBand.moderateRisk,
        ),
        hazardPenalty: (json['hazardPenalty'] as num?)?.toDouble() ?? 0.0,
        weatherPenalty: (json['weatherPenalty'] as num?)?.toDouble() ?? 0.0,
        practicalityPenalty:
            (json['practicalityPenalty'] as num?)?.toDouble() ?? 0.0,
        coveragePenalty: (json['coveragePenalty'] as num?)?.toDouble() ?? 0.0,
        reasons: ((json['reasons'] as List<dynamic>?) ?? const [])
            .map((e) => e.toString())
            .toList(),
      );
}

/// Persisted snapshot of a planned journey saved in SQLite (`planned_trips`).
class SavedPlannedTrip {
  final int? id;
  final String tripId;
  final PlaceSuggestion origin;
  final PlaceSuggestion destination;
  final DateTime departureTime;
  final String selectedRouteId;
  final String selectedRouteName;
  final double distanceKm;
  final double durationMinutes;
  final DateTime expectedArrivalTime;
  final double safetyScore;
  final String riskBandLabel;
  final int hazardCount;
  final String weatherSummary;
  final bool weatherComplete;
  final String recommendationReason;
  final DateTime analyzedAt;
  final Map<RoadHazardClass, int> hazardClassCounts;

  const SavedPlannedTrip({
    this.id,
    required this.tripId,
    required this.origin,
    required this.destination,
    required this.departureTime,
    required this.selectedRouteId,
    required this.selectedRouteName,
    required this.distanceKm,
    required this.durationMinutes,
    required this.expectedArrivalTime,
    required this.safetyScore,
    required this.riskBandLabel,
    required this.hazardCount,
    required this.weatherSummary,
    required this.weatherComplete,
    required this.recommendationReason,
    required this.analyzedAt,
    this.hazardClassCounts = const {},
  });

  /// Flags saved forecasts older than 3 hours (or past departure) as stale for refresh.
  bool isForecastOutdated([DateTime? now]) {
    final t = now ?? DateTime.now();
    if (departureTime.isBefore(t.subtract(const Duration(minutes: 30)))) {
      return false; // Already in the past / started
    }
    return t.difference(analyzedAt) >= const Duration(hours: 3);
  }

  Map<String, dynamic> toDbMap() => {
        if (id != null) 'id': id,
        'trip_id': tripId,
        'origin_json': jsonEncode(origin.toJson()),
        'destination_json': jsonEncode(destination.toJson()),
        'departure_time': departureTime.toIso8601String(),
        'selected_route_id': selectedRouteId,
        'selected_route_name': selectedRouteName,
        'distance_km': distanceKm,
        'duration_minutes': durationMinutes,
        'expected_arrival_time': expectedArrivalTime.toIso8601String(),
        'safety_score': safetyScore,
        'risk_band_label': riskBandLabel,
        'hazard_count': hazardCount,
        'weather_summary': weatherSummary,
        'weather_complete': weatherComplete ? 1 : 0,
        'recommendation_reason': recommendationReason,
        'analyzed_at': analyzedAt.toIso8601String(),
        'hazard_classes_json': jsonEncode({
          for (final e in hazardClassCounts.entries) e.key.key: e.value,
        }),
      };

  factory SavedPlannedTrip.fromDbMap(Map<String, dynamic> map) {
    final rawClasses = jsonDecode(
      (map['hazard_classes_json'] as String?) ?? '{}',
    ) as Map<String, dynamic>;
    final classMap = <RoadHazardClass, int>{};
    for (final e in rawClasses.entries) {
      final cls = RoadHazardClassMetadata.fromLabel(e.key);
      if (cls != null && e.value is num) {
        classMap[cls] = (e.value as num).toInt();
      }
    }
    return SavedPlannedTrip(
      id: map['id'] as int?,
      tripId: map['trip_id'] as String,
      origin: PlaceSuggestion.fromJson(
        jsonDecode(map['origin_json'] as String) as Map<String, dynamic>,
      ),
      destination: PlaceSuggestion.fromJson(
        jsonDecode(map['destination_json'] as String) as Map<String, dynamic>,
      ),
      departureTime: DateTime.parse(map['departure_time'] as String),
      selectedRouteId: map['selected_route_id'] as String,
      selectedRouteName: map['selected_route_name'] as String,
      distanceKm: (map['distance_km'] as num).toDouble(),
      durationMinutes: (map['duration_minutes'] as num).toDouble(),
      expectedArrivalTime:
          DateTime.parse(map['expected_arrival_time'] as String),
      safetyScore: (map['safety_score'] as num).toDouble(),
      riskBandLabel: map['risk_band_label'] as String,
      hazardCount: (map['hazard_count'] as num).toInt(),
      weatherSummary: (map['weather_summary'] as String?) ?? 'Unavailable',
      weatherComplete: ((map['weather_complete'] as int?) ?? 0) == 1,
      recommendationReason: (map['recommendation_reason'] as String?) ?? '',
      analyzedAt: DateTime.parse(map['analyzed_at'] as String),
      hazardClassCounts: classMap,
    );
  }
}

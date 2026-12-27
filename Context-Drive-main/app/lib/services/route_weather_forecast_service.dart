import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../models/context_vector.dart';
import '../models/planned_trip.dart';
import 'hazard_store.dart';

/// Time-aware weather forecast service for planned trips.
///
/// Primary provider: **Open-Meteo** hourly forecast (`api.open-meteo.com`, free,
/// no API key needed, up to 16 days horizon).
/// Fallback provider: **OpenWeatherMap** 3-hour `/data/2.5/forecast` (up to 5 days)
/// when an OpenWeather API key is configured and Open-Meteo is unreachable.
///
/// Never substitutes current weather for a future departure time and never
/// fabricates forecast data outside a provider's real forecast horizon.
class RouteWeatherForecastService {
  RouteWeatherForecastService({
    http.Client? client,
    String Function()? openWeatherApiKeyProvider,
    DateTime Function()? clock,
  })  : _client = client ?? http.Client(),
        _openWeatherApiKeyProvider = openWeatherApiKeyProvider ?? _emptyKey,
        _clock = clock ?? DateTime.now;

  static String _emptyKey() => '';

  final http.Client _client;
  final String Function() _openWeatherApiKeyProvider;
  final DateTime Function() _clock;

  /// Evaluates forecast weather along [geometry] at the exact expected arrival
  /// time (`departureTime + durationMinutes * progressFraction`) of each checkpoint.
  Future<RouteWeatherSummary> fetchRouteForecast({
    required List<LatLng> geometry,
    required DateTime departureTime,
    required double durationMinutes,
    required double distanceKm,
    int maxCheckpoints = 5,
  }) async {
    final now = _clock();
    if (geometry.isEmpty) {
      return RouteWeatherSummary.unavailable(
        'Route geometry is empty.',
        fetchedAt: now,
      );
    }

    final checkpointSpecs = sampleCheckpointsForRoute(
      geometry: geometry,
      departureTime: departureTime,
      durationMinutes: durationMinutes,
      distanceKm: distanceKm,
      maxCheckpoints: maxCheckpoints,
    );

    final results = await Future.wait(
      checkpointSpecs.map(
        (cp) => _fetchCheckpointForecast(
          label: cp.label,
          location: cp.location,
          expectedTime: cp.expectedTime,
          progressFraction: cp.progressFraction,
          now: now,
        ),
      ),
    );

    final available = results.where((r) => r.available).toList();
    if (available.isEmpty) {
      final firstReason = results
          .map((r) => r.unavailableReason)
          .firstWhere((r) => r != null && r.isNotEmpty, orElse: () => null);
      return RouteWeatherSummary(
        checkpoints: results,
        averageRiskScore: 0.0,
        peakRiskScore: 0.0,
        isComplete: false,
        hasAnyForecast: false,
        summary: 'Forecast unavailable for this departure time',
        incompleteReason:
            firstReason ?? 'No forecast provider responded for this trip.',
        fetchedAt: now,
      );
    }

    final avgRisk = available.map((r) => r.riskScore).reduce((a, b) => a + b) /
        available.length;
    final peakRisk = available.map((r) => r.riskScore).reduce(math.max);
    final complete = available.length == results.length;

    return RouteWeatherSummary(
      checkpoints: results,
      averageRiskScore: avgRisk.clamp(0.0, 1.0),
      peakRiskScore: peakRisk.clamp(0.0, 1.0),
      isComplete: complete,
      hasAnyForecast: true,
      summary: _buildSummaryText(available, complete: complete),
      incompleteReason: complete
          ? null
          : 'Forecast available for ${available.length}/${results.length} route checkpoints.',
      fetchedAt: now,
    );
  }

  /// Selects evenly distributed route checkpoints with ETA computed from
  /// [departureTime] and [durationMinutes].
  static List<
      ({
        String label,
        LatLng location,
        DateTime expectedTime,
        double progressFraction,
      })> sampleCheckpointsForRoute({
    required List<LatLng> geometry,
    required DateTime departureTime,
    required double durationMinutes,
    required double distanceKm,
    int maxCheckpoints = 5,
  }) {
    final count = distanceKm < 5.0
        ? 2
        : (distanceKm < 25.0 ? 3 : math.min(maxCheckpoints, 5));

    final totalM = _polylineLengthMeters(geometry);
    final checkpoints = <({
      String label,
      LatLng location,
      DateTime expectedTime,
      double progressFraction,
    })>[];

    for (var i = 0; i < count; i++) {
      final frac = count == 1 ? 0.0 : i / (count - 1);
      final pt = totalM <= 0
          ? geometry.first
          : _pointAtDistance(geometry, totalM * frac);
      final etaOffsetSec = (durationMinutes * 60.0 * frac).round();
      final label = i == 0
          ? 'Start'
          : (i == count - 1 ? 'Destination' : 'Section $i (${(frac * 100).round()}%)');
      checkpoints.add((
        label: label,
        location: pt,
        expectedTime: departureTime.add(Duration(seconds: etaOffsetSec)),
        progressFraction: frac,
      ));
    }
    return checkpoints;
  }

  Future<ForecastCheckpoint> _fetchCheckpointForecast({
    required String label,
    required LatLng location,
    required DateTime expectedTime,
    required double progressFraction,
    required DateTime now,
  }) async {
    // Do not fabricate weather for far-past or beyond-horizon dates.
    if (expectedTime.isBefore(now.subtract(const Duration(hours: 2)))) {
      return ForecastCheckpoint(
        label: label,
        location: location,
        expectedTime: expectedTime,
        progressFraction: progressFraction,
        available: false,
        provider: 'None',
        unavailableReason: 'Expected arrival time is in the past.',
      );
    }

    final horizonDays = expectedTime.difference(now).inHours / 24.0;
    if (horizonDays > 15.5) {
      return ForecastCheckpoint(
        label: label,
        location: location,
        expectedTime: expectedTime,
        progressFraction: progressFraction,
        available: false,
        provider: 'Open-Meteo',
        unavailableReason:
            'Departure is beyond the 16-day forecast horizon.',
      );
    }

    final openMeteo = await _tryOpenMeteo(
      label: label,
      location: location,
      expectedTime: expectedTime,
      progressFraction: progressFraction,
    );
    if (openMeteo != null) return openMeteo;

    final owKey = _openWeatherApiKeyProvider().trim();
    if (owKey.isNotEmpty && horizonDays <= 5.0) {
      final ow = await _tryOpenWeatherForecast(
        label: label,
        location: location,
        expectedTime: expectedTime,
        progressFraction: progressFraction,
        apiKey: owKey,
      );
      if (ow != null) return ow;
    }

    return ForecastCheckpoint(
      label: label,
      location: location,
      expectedTime: expectedTime,
      progressFraction: progressFraction,
      available: false,
      provider: 'Unavailable',
      unavailableReason: 'Forecast service unreachable or offline.',
    );
  }

  Future<ForecastCheckpoint?> _tryOpenMeteo({
    required String label,
    required LatLng location,
    required DateTime expectedTime,
    required double progressFraction,
  }) async {
    try {
      final uri = Uri.https('api.open-meteo.com', '/v1/forecast', {
        'latitude': location.latitude.toStringAsFixed(4),
        'longitude': location.longitude.toStringAsFixed(4),
        'hourly':
            'temperature_2m,precipitation_probability,precipitation,weather_code,visibility,wind_speed_10m',
        'timezone': 'UTC',
        'forecast_days': '16',
      });
      final resp = await _client.get(uri).timeout(const Duration(seconds: 7));
      if (resp.statusCode != 200) return null;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final hourly = data['hourly'] as Map<String, dynamic>?;
      if (hourly == null) return null;

      final times = (hourly['time'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
      if (times.isEmpty) return null;

      final targetUtc = expectedTime.toUtc();
      var bestIdx = 0;
      var bestDiff = const Duration(days: 365);
      for (var i = 0; i < times.length; i++) {
        final raw = times[i].endsWith('Z') ? times[i] : '${times[i]}Z';
        final dt = DateTime.tryParse(raw);
        if (dt == null) continue;
        final diff = dt.difference(targetUtc).abs();
        if (diff < bestDiff) {
          bestDiff = diff;
          bestIdx = i;
        }
      }
      if (bestDiff > const Duration(hours: 3)) return null;

      final temps = hourly['temperature_2m'] as List<dynamic>?;
      final probs = hourly['precipitation_probability'] as List<dynamic>?;
      final precips = hourly['precipitation'] as List<dynamic>?;
      final codes = hourly['weather_code'] as List<dynamic>?;
      final visList = hourly['visibility'] as List<dynamic>?;
      final winds = hourly['wind_speed_10m'] as List<dynamic>?;

      final code = _numAt(codes, bestIdx)?.toInt();
      final decoded = _decodeWmoCode(code);
      return ForecastCheckpoint(
        label: label,
        location: location,
        expectedTime: expectedTime,
        progressFraction: progressFraction,
        available: true,
        provider: 'Open-Meteo',
        category: decoded.category,
        description: decoded.description,
        isThunderstorm: decoded.isThunderstorm,
        temperatureC: _numAt(temps, bestIdx)?.toDouble(),
        precipitationProbabilityPct: _numAt(probs, bestIdx)?.toInt(),
        precipitationMm: _numAt(precips, bestIdx)?.toDouble(),
        visibilityMeters: _numAt(visList, bestIdx)?.toInt(),
        windSpeedKmh: _numAt(winds, bestIdx)?.toDouble(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<ForecastCheckpoint?> _tryOpenWeatherForecast({
    required String label,
    required LatLng location,
    required DateTime expectedTime,
    required double progressFraction,
    required String apiKey,
  }) async {
    try {
      final uri = Uri.https('api.openweathermap.org', '/data/2.5/forecast', {
        'lat': location.latitude.toStringAsFixed(4),
        'lon': location.longitude.toStringAsFixed(4),
        'appid': apiKey,
        'units': 'metric',
      });
      final resp = await _client.get(uri).timeout(const Duration(seconds: 7));
      if (resp.statusCode != 200) return null;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = data['list'] as List<dynamic>?;
      if (list == null || list.isEmpty) return null;

      final targetUtc = expectedTime.toUtc();
      Map<String, dynamic>? best;
      var bestDiff = const Duration(days: 365);
      for (final item in list) {
        if (item is! Map<String, dynamic>) continue;
        final dtSec = (item['dt'] as num?)?.toInt();
        if (dtSec == null) continue;
        final dt = DateTime.fromMillisecondsSinceEpoch(dtSec * 1000, isUtc: true);
        final diff = dt.difference(targetUtc).abs();
        if (diff < bestDiff) {
          bestDiff = diff;
          best = item;
        }
      }
      if (best == null || bestDiff > const Duration(hours: 3)) return null;

      final weatherList = (best['weather'] as List<dynamic>? ?? const []);
      final primary = weatherList.isNotEmpty && weatherList.first is Map
          ? weatherList.first as Map<String, dynamic>
          : const <String, dynamic>{};
      final id = (primary['id'] as num?)?.toInt();
      final desc = (primary['description'] as String?) ?? 'Forecast conditions';
      final isThunder = id != null && id >= 200 && id < 300;
      final category = _categoryFromOpenWeatherId(id, desc);
      final rainMap = best['rain'] as Map<String, dynamic>?;
      final rainMm = (rainMap?['3h'] as num?)?.toDouble();
      final pop = ((best['pop'] as num?)?.toDouble() ?? 0.0) * 100.0;
      final windMps = ((best['wind'] as Map?)?['speed'] as num?)?.toDouble();

      return ForecastCheckpoint(
        label: label,
        location: location,
        expectedTime: expectedTime,
        progressFraction: progressFraction,
        available: true,
        provider: 'OpenWeatherMap',
        category: category,
        description: desc,
        isThunderstorm: isThunder,
        temperatureC: ((best['main'] as Map?)?['temp'] as num?)?.toDouble(),
        precipitationProbabilityPct: pop.round(),
        precipitationMm: rainMm != null ? rainMm / 3.0 : null,
        visibilityMeters: (best['visibility'] as num?)?.toInt(),
        windSpeedKmh: windMps != null ? windMps * 3.6 : null,
      );
    } catch (_) {
      return null;
    }
  }

  static String _buildSummaryText(
    List<ForecastCheckpoint> available, {
    required bool complete,
  }) {
    final hasThunder = available.any((c) => c.isThunderstorm);
    final hasHeavy = available.any((c) => c.category == WeatherCategory.heavyRain);
    final hasFog = available.any((c) => c.category == WeatherCategory.fog);
    final hasRain = available.any((c) => c.category == WeatherCategory.rain);
    final highWind = available.any((c) => (c.windSpeedKmh ?? 0.0) >= 35.0);
    final maxProb = available
        .map((c) => c.precipitationProbabilityPct ?? 0)
        .reduce(math.max);

    String base;
    if (hasThunder) {
      base = 'Thunderstorms forecast along route';
    } else if (hasHeavy) {
      base = 'Heavy rain forecast along part of route';
    } else if (hasFog) {
      base = 'Fog / reduced visibility forecast';
    } else if (hasRain) {
      base = maxProb >= 40
          ? 'Rain forecast along route (up to $maxProb%)'
          : 'Light rain possible along route';
    } else if (highWind) {
      base = 'Strong winds forecast along route';
    } else {
      base = 'Relatively favourable forecast conditions';
    }
    return complete ? base : '$base (partial forecast)';
  }

  static num? _numAt(List<dynamic>? list, int index) {
    if (list == null || index < 0 || index >= list.length) return null;
    final val = list[index];
    return val is num ? val : null;
  }

  static ({WeatherCategory category, String description, bool isThunderstorm})
      _decodeWmoCode(int? code) {
    if (code == null) {
      return (
        category: WeatherCategory.unknown,
        description: 'Unknown conditions',
        isThunderstorm: false,
      );
    }
    if (code >= 95) {
      return (
        category: WeatherCategory.heavyRain,
        description: 'Thunderstorm',
        isThunderstorm: true,
      );
    }
    if (const {65, 67, 82}.contains(code)) {
      return (
        category: WeatherCategory.heavyRain,
        description: 'Heavy rain',
        isThunderstorm: false,
      );
    }
    if (const {51, 53, 55, 56, 57, 61, 63, 66, 80, 81}.contains(code)) {
      return (
        category: WeatherCategory.rain,
        description: 'Rain / showers',
        isThunderstorm: false,
      );
    }
    if (const {45, 48}.contains(code)) {
      return (
        category: WeatherCategory.fog,
        description: 'Fog / low visibility',
        isThunderstorm: false,
      );
    }
    if (const {0, 1, 2, 3}.contains(code)) {
      return (
        category: WeatherCategory.clear,
        description: code == 0
            ? 'Clear sky'
            : (code == 3 ? 'Overcast' : 'Partly cloudy'),
        isThunderstorm: false,
      );
    }
    return (
      category: WeatherCategory.unknown,
      description: 'Code $code conditions',
      isThunderstorm: false,
    );
  }

  static WeatherCategory _categoryFromOpenWeatherId(int? id, String desc) {
    final text = desc.toLowerCase();
    if (id == 741 || text.contains('fog') || text.contains('mist')) {
      return WeatherCategory.fog;
    }
    if (id != null &&
        ((id >= 200 && id < 300) ||
            const {502, 503, 504, 511, 522, 531}.contains(id))) {
      return WeatherCategory.heavyRain;
    }
    if (id != null && id >= 300 && id < 600) {
      return WeatherCategory.rain;
    }
    if (id != null && id >= 800 && id < 900) {
      return WeatherCategory.clear;
    }
    return WeatherCategory.unknown;
  }

  static double _polylineLengthMeters(List<LatLng> pts) {
    var total = 0.0;
    for (var i = 0; i < pts.length - 1; i++) {
      total += HazardStore.haversineMeters(
        pts[i].latitude,
        pts[i].longitude,
        pts[i + 1].latitude,
        pts[i + 1].longitude,
      );
    }
    return total;
  }

  static LatLng _pointAtDistance(List<LatLng> pts, double targetM) {
    var cum = 0.0;
    for (var i = 0; i < pts.length - 1; i++) {
      final a = pts[i];
      final b = pts[i + 1];
      final seg = HazardStore.haversineMeters(
        a.latitude,
        a.longitude,
        b.latitude,
        b.longitude,
      );
      if (seg <= 1e-6) continue;
      if (cum + seg >= targetM) {
        final f = ((targetM - cum) / seg).clamp(0.0, 1.0);
        return LatLng(
          a.latitude + (b.latitude - a.latitude) * f,
          a.longitude + (b.longitude - a.longitude) * f,
        );
      }
      cum += seg;
    }
    return pts.last;
  }
}

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../models/planned_trip.dart';

/// Free OpenStreetMap Nominatim geocoding adapter for trip start/destination
/// search with proper `User-Agent`, timeout, and injectable `http.Client`.
class GeocodingService {
  GeocodingService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  static const Map<String, String> _headers = {
    'User-Agent': 'ContextDrive/1.0 (safe-trip-planning)',
    'Accept': 'application/json',
  };

  Future<({List<PlaceSuggestion> results, String? error})> searchPlaces(
    String query, {
    int limit = 6,
  }) async {
    final trimmed = query.trim();
    if (trimmed.length < 2) {
      return (results: const <PlaceSuggestion>[], error: null);
    }

    try {
      final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
        'q': trimmed,
        'format': 'jsonv2',
        'limit': '$limit',
        'addressdetails': '1',
      });
      final resp = await _client
          .get(uri, headers: _headers)
          .timeout(const Duration(seconds: 7));
      if (resp.statusCode != 200) {
        return (
          results: const <PlaceSuggestion>[],
          error: 'Location search unavailable (HTTP ${resp.statusCode}).',
        );
      }
      final list = jsonDecode(resp.body);
      if (list is! List) {
        return (
          results: const <PlaceSuggestion>[],
          error: 'Unexpected geocoding response.',
        );
      }
      final suggestions = <PlaceSuggestion>[];
      for (final raw in list) {
        if (raw is! Map<String, dynamic>) continue;
        final lat = double.tryParse('${raw['lat']}');
        final lon = double.tryParse('${raw['lon']}');
        final display = (raw['display_name'] as String?)?.trim() ?? '';
        if (lat == null || lon == null || display.isEmpty) continue;
        final short = _shortLabel(raw, display);
        suggestions.add(PlaceSuggestion(
          displayName: display,
          shortName: short,
          location: LatLng(lat, lon),
        ));
      }
      return (results: suggestions, error: null);
    } catch (e) {
      return (
        results: const <PlaceSuggestion>[],
        error: 'Unable to reach location search while offline ($e).',
      );
    }
  }

  /// Reverse-geocodes GPS coordinates into a friendly short place label.
  Future<PlaceSuggestion> reverseGeocode(LatLng loc) async {
    final fallback = PlaceSuggestion(
      displayName:
          'Current Location (${loc.latitude.toStringAsFixed(4)}, ${loc.longitude.toStringAsFixed(4)})',
      shortName: 'Current Location',
      location: loc,
    );
    try {
      final uri = Uri.https('nominatim.openstreetmap.org', '/reverse', {
        'lat': '${loc.latitude}',
        'lon': '${loc.longitude}',
        'format': 'jsonv2',
      });
      final resp = await _client
          .get(uri, headers: _headers)
          .timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) return fallback;
      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic>) return fallback;
      final display = (data['display_name'] as String?)?.trim() ?? '';
      if (display.isEmpty) return fallback;
      return PlaceSuggestion(
        displayName: display,
        shortName: _shortLabel(data, display),
        location: loc,
      );
    } catch (_) {
      return fallback;
    }
  }

  static String _shortLabel(Map<String, dynamic> raw, String displayName) {
    final name = (raw['name'] as String?)?.trim();
    final addr = raw['address'];
    if (name != null && name.isNotEmpty) {
      if (addr is Map) {
        final city = addr['city'] ?? addr['town'] ?? addr['village'] ?? addr['state'];
        if (city != null && '$city'.isNotEmpty && '$city' != name) {
          return '$name, $city';
        }
      }
      return name;
    }
    final parts = displayName.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (parts.length >= 2) return '${parts[0]}, ${parts[1]}';
    return parts.isNotEmpty ? parts.first : displayName;
  }
}

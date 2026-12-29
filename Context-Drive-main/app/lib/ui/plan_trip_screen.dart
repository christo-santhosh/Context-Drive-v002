import 'dart:async';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../../managers/risk_manager.dart';
import '../../models/context_vector.dart';
import '../../models/hazard_record.dart';
import '../../models/planned_trip.dart';
import '../../models/road_hazard.dart';
import '../../services/geocoding_service.dart';
import '../../services/route_recommendation_service.dart';
import '../../services/route_weather_forecast_service.dart';
import '../../services/weather_service.dart';
import 'widgets/trip_route_map_view.dart';

enum _PlanTripViewMode { home, form, comparison }

/// Dedicated **Plan Trip** tab enabling pre-journey route comparison combining:
/// - Alternative street routes (`OsrmRouteProvider`)
/// - Time-aware checkpoint weather forecasts (`RouteWeatherForecastService`)
/// - Deduplicated real road hazards (`HazardStore`, excluding simulated `demo`)
/// - Transparent configurable `0..100` safety scoring & saved trip history
class PlanTripScreen extends StatefulWidget {
  const PlanTripScreen({
    super.key,
    this.enableNetworkTiles = true,
    this.geocodingService,
    this.routeService,
    this.onStartDrive,
  });

  final bool enableNetworkTiles;
  final GeocodingService? geocodingService;
  final RouteRecommendationService? routeService;
  final VoidCallback? onStartDrive;

  @override
  State<PlanTripScreen> createState() => _PlanTripScreenState();
}

class _PlanTripScreenState extends State<PlanTripScreen> {
  late final GeocodingService _geocoding;
  late RouteRecommendationService _routeService;
  bool _servicesInitialized = false;

  _PlanTripViewMode _viewMode = _PlanTripViewMode.home;
  List<SavedPlannedTrip> _savedTrips = const [];
  bool _isLoadingTrips = false;
  bool _isAnalyzing = false;
  bool _isLocating = false;
  String? _errorMessage;

  // Trip creation form state
  final TextEditingController _originCtrl = TextEditingController();
  final TextEditingController _destCtrl = TextEditingController();
  PlaceSuggestion? _selectedOrigin;
  PlaceSuggestion? _selectedDest;
  List<PlaceSuggestion> _originSuggestions = const [];
  List<PlaceSuggestion> _destSuggestions = const [];
  bool _searchingOrigin = false;
  bool _searchingDest = false;
  Timer? _originDebounce;
  Timer? _destDebounce;
  DateTime _departureTime = _defaultDeparture();
  bool _includeDemoHazards = false;

  // Analysis / Comparison state
  TripPlanningResult? _result;
  String? _selectedRouteId;
  String? _activeTripId;

  static DateTime _defaultDeparture() {
    final now = DateTime.now().add(const Duration(minutes: 30));
    final roundedMin = ((now.minute + 14) ~/ 15) * 15;
    if (roundedMin >= 60) {
      return DateTime(now.year, now.month, now.day, now.hour + 1, 0);
    }
    return DateTime(now.year, now.month, now.day, now.hour, roundedMin);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_servicesInitialized) {
      _servicesInitialized = true;
      _geocoding = widget.geocodingService ?? GeocodingService();
      final weatherSvc = context.read<WeatherService>();
      _routeService = widget.routeService ??
          RouteRecommendationService(
            weatherForecastService: RouteWeatherForecastService(
              openWeatherApiKeyProvider: () => weatherSvc.apiKey,
            ),
          );
      _loadSavedTrips();
    }
  }

  @override
  void dispose() {
    _originDebounce?.cancel();
    _destDebounce?.cancel();
    _originCtrl.dispose();
    _destCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadSavedTrips() async {
    if (!mounted) return;
    setState(() => _isLoadingTrips = true);
    try {
      final trips = await context.read<RiskManager>().hazardStore.fetchPlannedTrips();
      if (!mounted) return;
      setState(() => _savedTrips = trips);
    } catch (_) {
      // Desktop tests without DB initialized simply show empty list
    } finally {
      if (mounted) setState(() => _isLoadingTrips = false);
    }
  }

  void _onOriginChanged(String value) {
    _originDebounce?.cancel();
    if (_selectedOrigin != null && _selectedOrigin!.shortName != value) {
      _selectedOrigin = null;
    }
    if (value.trim().length < 2) {
      setState(() => _originSuggestions = const []);
      return;
    }
    _originDebounce = Timer(const Duration(milliseconds: 350), () async {
      if (!mounted) return;
      setState(() => _searchingOrigin = true);
      final res = await _geocoding.searchPlaces(value);
      if (!mounted) return;
      setState(() {
        _searchingOrigin = false;
        _originSuggestions = res.results;
        if (res.error != null) _errorMessage = res.error;
      });
    });
  }

  void _onDestChanged(String value) {
    _destDebounce?.cancel();
    if (_selectedDest != null && _selectedDest!.shortName != value) {
      _selectedDest = null;
    }
    if (value.trim().length < 2) {
      setState(() => _destSuggestions = const []);
      return;
    }
    _destDebounce = Timer(const Duration(milliseconds: 350), () async {
      if (!mounted) return;
      setState(() => _searchingDest = true);
      final res = await _geocoding.searchPlaces(value);
      if (!mounted) return;
      setState(() {
        _searchingDest = false;
        _destSuggestions = res.results;
        if (res.error != null) _errorMessage = res.error;
      });
    });
  }

  Future<void> _useCurrentLocation() async {
    setState(() {
      _isLocating = true;
      _errorMessage = null;
    });
    try {
      final rm = context.read<RiskManager>();
      Position? pos = rm.latestPosition;
      if (pos == null) {
        final perm = await Geolocator.checkPermission();
        if (perm == LocationPermission.denied) {
          final req = await Geolocator.requestPermission();
          if (req == LocationPermission.denied ||
              req == LocationPermission.deniedForever) {
            if (!mounted) return;
            setState(() => _errorMessage = 'Location permission denied. Search manually instead.');
            return;
          }
        }
        pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(timeLimit: Duration(seconds: 6)),
        );
      }
      final place = await _geocoding.reverseGeocode(LatLng(pos.latitude, pos.longitude));
      if (!mounted) return;
      setState(() {
        _selectedOrigin = place;
        _originCtrl.text = place.shortName;
        _originSuggestions = const [];
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Unable to get current GPS location ($e).');
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _departureTime.isBefore(now) ? now : _departureTime,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 30)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _departureTime = DateTime(
        picked.year,
        picked.month,
        picked.day,
        _departureTime.hour,
        _departureTime.minute,
      );
      _errorMessage = null;
    });
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_departureTime),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _departureTime = DateTime(
        _departureTime.year,
        _departureTime.month,
        _departureTime.day,
        picked.hour,
        picked.minute,
      );
      _errorMessage = null;
    });
  }

  Future<void> _analyzeRoutes({
    PlaceSuggestion? originOverride,
    PlaceSuggestion? destOverride,
    DateTime? departureOverride,
    String? existingTripId,
  }) async {
    final origin = originOverride ?? _selectedOrigin;
    final dest = destOverride ?? _selectedDest;
    final dep = departureOverride ?? _departureTime;

    if (origin == null || dest == null) {
      setState(() => _errorMessage = 'Select both a starting location and destination from suggestions.');
      return;
    }
    if (dep.isBefore(DateTime.now().subtract(const Duration(minutes: 5)))) {
      setState(() => _errorMessage = 'Departure time cannot be in the past. Choose a future time.');
      return;
    }
    final distBetween = const Distance().as(LengthUnit.Meter, origin.location, dest.location);
    if (distBetween < 100) {
      setState(() => _errorMessage = 'Start and destination are too close. Choose different locations.');
      return;
    }

    setState(() {
      _isAnalyzing = true;
      _errorMessage = null;
      _originSuggestions = const [];
      _destSuggestions = const [];
      _activeTripId = existingTripId;
    });

    try {
      final rm = context.read<RiskManager>();
      List<HazardRecord> hazards = const [];
      List<({double lat, double lon, String source, DateTime observedAt})> cov = const [];
      try {
        hazards = await rm.hazardStore.fetchAllHazards(
          includeSimulated: _includeDemoHazards,
        );
        cov = await rm.hazardStore.fetchObservedCoverage();
      } catch (_) {}

      final res = await _routeService.planTrip(
        origin: origin,
        destination: dest,
        departureTime: dep,
        hazards: hazards,
        observedCoverage: cov,
        includeDemoHazards: _includeDemoHazards,
      );

      if (!mounted) return;
      if (!res.providerAvailable || res.plans.isEmpty) {
        setState(() {
          _errorMessage = res.errorMessage ?? 'Unable to retrieve routes.';
        });
        return;
      }

      setState(() {
        _selectedOrigin = origin;
        _selectedDest = dest;
        _departureTime = dep;
        _result = res;
        _selectedRouteId = res.recommendedPlan?.route.routeId ?? res.plans.first.route.routeId;
        _viewMode = _PlanTripViewMode.comparison;
      });
    } finally {
      if (mounted) setState(() => _isAnalyzing = false);
    }
  }

  Future<void> _saveCurrentTrip() async {
    final res = _result;
    if (res == null || res.plans.isEmpty) return;
    final selected = res.plans.firstWhere(
      (p) => p.route.routeId == _selectedRouteId,
      orElse: () => res.plans.first,
    );
    final tripId = _activeTripId ?? 'planned_${DateTime.now().millisecondsSinceEpoch}';
    final saved = SavedPlannedTrip(
      tripId: tripId,
      origin: res.origin,
      destination: res.destination,
      departureTime: res.departureTime,
      selectedRouteId: selected.route.routeId,
      selectedRouteName: selected.route.name,
      distanceKm: selected.route.distanceKm,
      durationMinutes: selected.route.estimatedDurationMinutes,
      expectedArrivalTime: selected.expectedArrivalTime,
      safetyScore: selected.safetyScore,
      riskBandLabel: selected.scoreBreakdown.band.label,
      hazardCount: selected.hazardCount,
      weatherSummary: selected.weather.summary,
      weatherComplete: selected.weather.isComplete,
      recommendationReason: selected.recommendationReason,
      analyzedAt: res.analyzedAt,
      hazardClassCounts: selected.classDistribution,
    );
    try {
      await context.read<RiskManager>().hazardStore.savePlannedTrip(saved);
      _activeTripId = tripId;
      await _loadSavedTrips();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Saved planned trip to ${res.destination.shortName}.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not save trip ($e).')),
      );
    }
  }

  Future<void> _deleteTrip(String tripId) async {
    await context.read<RiskManager>().hazardStore.deletePlannedTrip(tripId);
    await _loadSavedTrips();
  }

  void _openNewTripForm() {
    setState(() {
      _viewMode = _PlanTripViewMode.form;
      _errorMessage = null;
      _activeTripId = null;
      if (_departureTime.isBefore(DateTime.now())) {
        _departureTime = _defaultDeparture();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF0A0E14),
      child: switch (_viewMode) {
        _PlanTripViewMode.home => _buildHomeView(),
        _PlanTripViewMode.form => _buildFormView(),
        _PlanTripViewMode.comparison => _buildComparisonView(),
      },
    );
  }

  Widget _buildHomeView() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
      children: [
        // Hero card explaining Safe Trip Planning
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF132234), Color(0xFF0F1622)],
            ),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.alt_route_rounded, color: Colors.cyanAccent, size: 24),
                  SizedBox(width: 8),
                  Text(
                    'Safe Trip Planning',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                'Compare alternative routes before you drive using forecast weather at your expected arrival time and recorded road hazards.',
                style: TextStyle(color: Colors.white70, fontSize: 13, height: 1.35),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                height: 46,
                child: ElevatedButton.icon(
                  onPressed: _openNewTripForm,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.cyanAccent,
                    foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  icon: const Icon(Icons.add_rounded, size: 22),
                  label: const Text(
                    'New Trip',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        Row(
          children: [
            const Expanded(
              child: Text(
                'Saved Planned Trips',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            if (_isLoadingTrips)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.cyanAccent),
              ),
          ],
        ),
        const SizedBox(height: 10),
        if (_savedTrips.isEmpty)
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: const Color(0xFF141A24),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.white12),
            ),
            child: const Column(
              children: [
                Icon(Icons.route_outlined, color: Colors.white38, size: 34),
                SizedBox(height: 8),
                Text(
                  'No planned trips saved yet',
                  style: TextStyle(color: Colors.white70, fontWeight: FontWeight.w600),
                ),
                SizedBox(height: 4),
                Text(
                  'Tap + New Trip to compare routes by road hazards and weather.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ],
            ),
          )
        else
          ..._savedTrips.map(_buildSavedTripCard),
      ],
    );
  }

  Widget _buildSavedTripCard(SavedPlannedTrip trip) {
    final outdated = trip.isForecastOutdated();
    final scoreColor = _scoreColor(trip.safetyScore);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141A24),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${trip.origin.shortName} → ${trip.destination.shortName}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              _scoreBadge(trip.safetyScore, scoreColor),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Departs ${_fmtDateTime(trip.departureTime)} • ${trip.distanceKm.toStringAsFixed(1)} km • ${trip.durationMinutes.round()} min',
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
          const SizedBox(height: 4),
          Text(
            '${trip.selectedRouteName} • ${trip.hazardCount} hazard(s) • ${trip.weatherSummary}',
            style: const TextStyle(color: Colors.white54, fontSize: 11.5),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          if (outdated) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.amberAccent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.5)),
              ),
              child: const Text(
                'Forecast outdated — refresh before departing',
                style: TextStyle(color: Colors.amberAccent, fontSize: 10.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton.icon(
                onPressed: () => _analyzeRoutes(
                  originOverride: trip.origin,
                  destOverride: trip.destination,
                  departureOverride: trip.departureTime.isBefore(DateTime.now())
                      ? _defaultDeparture()
                      : trip.departureTime,
                  existingTripId: trip.tripId,
                ),
                icon: const Icon(Icons.refresh, size: 16, color: Colors.cyanAccent),
                label: const Text('Refresh', style: TextStyle(color: Colors.cyanAccent, fontSize: 12)),
              ),
              TextButton.icon(
                onPressed: () => _deleteTrip(trip.tripId),
                icon: const Icon(Icons.delete_outline, size: 16, color: Colors.redAccent),
                label: const Text('Delete', style: TextStyle(color: Colors.redAccent, fontSize: 12)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildFormView() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              onPressed: () => setState(() {
                _viewMode = _PlanTripViewMode.home;
                _errorMessage = null;
              }),
            ),
            const Text(
              'New Planned Trip',
              style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // Starting location
        const Text('Starting Location', style: TextStyle(color: Colors.white70, fontSize: 12.5, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        TextField(
          controller: _originCtrl,
          onChanged: _onOriginChanged,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: InputDecoration(
            hintText: 'Search city, landmark, or address...',
            hintStyle: const TextStyle(color: Colors.white38),
            prefixIcon: const Icon(Icons.trip_origin, color: Colors.greenAccent, size: 18),
            suffixIcon: _searchingOrigin
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : IconButton(
                    tooltip: 'Use Current Location',
                    icon: _isLocating
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.my_location, color: Colors.cyanAccent, size: 18),
                    onPressed: _isLocating ? null : _useCurrentLocation,
                  ),
            filled: true,
            fillColor: const Color(0xFF141A24),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
          ),
        ),
        if (_originSuggestions.isNotEmpty)
          _suggestionList(_originSuggestions, (place) {
            setState(() {
              _selectedOrigin = place;
              _originCtrl.text = place.shortName;
              _originSuggestions = const [];
              _errorMessage = null;
            });
          }),
        if (_selectedOrigin != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'Selected: ${_selectedOrigin!.displayName}',
              style: const TextStyle(color: Colors.greenAccent, fontSize: 11),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),

        const SizedBox(height: 16),

        // Ending destination
        const Text('Destination', style: TextStyle(color: Colors.white70, fontSize: 12.5, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        TextField(
          controller: _destCtrl,
          onChanged: _onDestChanged,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: InputDecoration(
            hintText: 'Where are you heading?',
            hintStyle: const TextStyle(color: Colors.white38),
            prefixIcon: const Icon(Icons.flag, color: Colors.cyanAccent, size: 18),
            suffixIcon: _searchingDest
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : null,
            filled: true,
            fillColor: const Color(0xFF141A24),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
          ),
        ),
        if (_destSuggestions.isNotEmpty)
          _suggestionList(_destSuggestions, (place) {
            setState(() {
              _selectedDest = place;
              _destCtrl.text = place.shortName;
              _destSuggestions = const [];
              _errorMessage = null;
            });
          }),
        if (_selectedDest != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'Selected: ${_selectedDest!.displayName}',
              style: const TextStyle(color: Colors.cyanAccent, fontSize: 11),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),

        const SizedBox(height: 18),

        // Date & Time picker row
        const Text('Departure Date & Time', style: TextStyle(color: Colors.white70, fontSize: 12.5, fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  side: const BorderSide(color: Colors.white24),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: _pickDate,
                icon: const Icon(Icons.calendar_today, size: 16, color: Colors.cyanAccent),
                label: Text(_fmtDate(_departureTime), style: const TextStyle(color: Colors.white)),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  side: const BorderSide(color: Colors.white24),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: _pickTime,
                icon: const Icon(Icons.schedule, size: 16, color: Colors.cyanAccent),
                label: Text(_fmtTime(_departureTime), style: const TextStyle(color: Colors.white)),
              ),
            ),
          ],
        ),

        const SizedBox(height: 14),
        Container(
          decoration: BoxDecoration(
            color: _includeDemoHazards
                ? Colors.purpleAccent.withValues(alpha: 0.12)
                : const Color(0xFF131922),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _includeDemoHazards
                  ? Colors.purpleAccent.withValues(alpha: 0.6)
                  : Colors.white12,
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              dense: true,
              activeThumbColor: Colors.purpleAccent,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              title: const Text(
                'Include demo hazards',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: const Text(
                'Include manually placed & replay demo markers in route comparison',
                style: TextStyle(color: Colors.white54, fontSize: 11),
              ),
              value: _includeDemoHazards,
              onChanged: (v) => setState(() => _includeDemoHazards = v),
            ),
          ),
        ),

        if (_errorMessage != null) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.redAccent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.6)),
            ),
            child: Text(
              _errorMessage!,
              style: const TextStyle(color: Colors.redAccent, fontSize: 12.5),
            ),
          ),
        ],

        const SizedBox(height: 22),

        SizedBox(
          height: 48,
          child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.cyanAccent,
              foregroundColor: Colors.black,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            onPressed: _isAnalyzing ? null : _analyzeRoutes,
            icon: _isAnalyzing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2.2, color: Colors.black),
                  )
                : const Icon(Icons.analytics_outlined),
            label: Text(
              _isAnalyzing ? 'Analyzing Routes & Forecasts...' : 'Analyze Routes',
              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
            ),
          ),
        ),
        const SizedBox(height: 10),
        const Text(
          'Uses live street routing (OSRM), time-matched hourly weather forecasts (Open-Meteo / OpenWeather), and locally stored real hazards. Scores are relative heuristics, not accident probabilities.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white38, fontSize: 11),
        ),
      ],
    );
  }

  Widget _suggestionList(
    List<PlaceSuggestion> items,
    ValueChanged<PlaceSuggestion> onPick,
  ) {
    return Container(
      margin: const EdgeInsets.only(top: 4),
      decoration: BoxDecoration(
        color: const Color(0xFF1A2230),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        children: items.map((place) {
          return ListTile(
            dense: true,
            leading: const Icon(Icons.place_outlined, color: Colors.cyanAccent, size: 18),
            title: Text(
              place.shortName,
              style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              place.displayName,
              style: const TextStyle(color: Colors.white54, fontSize: 10.5),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () => onPick(place),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildComparisonView() {
    final res = _result!;
    final selected = res.plans.firstWhere(
      (p) => p.route.routeId == _selectedRouteId,
      orElse: () => res.plans.first,
    );
    final recommended = res.recommendedPlan ?? res.plans.first;

    return Column(
      children: [
        // Top header bar
        Container(
          color: const Color(0xFF0D121A),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.white),
                onPressed: () => setState(() => _viewMode = _PlanTripViewMode.form),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${res.origin.shortName} → ${res.destination.shortName}',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 13.5),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      'Departs ${_fmtDateTime(res.departureTime)} • ${res.plans.length} route(s)'
                      '${res.includesDemoHazards ? " • DEMO" : ""}',
                      style: TextStyle(
                        color: res.includesDemoHazards ? Colors.purpleAccent : Colors.white54,
                        fontSize: 11,
                        fontWeight: res.includesDemoHazards ? FontWeight.w700 : FontWeight.normal,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton.icon(
                onPressed: _saveCurrentTrip,
                icon: const Icon(Icons.bookmark_add_outlined, size: 17, color: Colors.cyanAccent),
                label: const Text('Save', style: TextStyle(color: Colors.cyanAccent, fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        ),

        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 20),
            children: [
              // Interactive Map
              SizedBox(
                height: 220,
                child: TripRouteMapView(
                  origin: res.origin.location,
                  destination: res.destination.location,
                  plans: res.plans,
                  selectedRouteId: selected.route.routeId,
                  enableNetworkTiles: widget.enableNetworkTiles,
                  onSelectRoute: (id) => setState(() => _selectedRouteId = id),
                ),
              ),
              const SizedBox(height: 12),

              // Highlighted recommendation banner
              Container(
                padding: const EdgeInsets.all(13),
                decoration: BoxDecoration(
                  color: const Color(0xFF00E676).withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0xFF00E676).withValues(alpha: 0.55)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.verified_rounded, color: Color(0xFF00E676), size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'Recommended: ${recommended.route.name}',
                            style: const TextStyle(
                              color: Color(0xFF00E676),
                              fontWeight: FontWeight.w800,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      recommended.recommendationReason,
                      style: const TextStyle(color: Colors.white, fontSize: 12.5),
                    ),
                  ],
                ),
              ),

              if (res.dataCaveat != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: Colors.amberAccent.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.amberAccent.withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.info_outline, color: Colors.amberAccent, size: 15),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          res.dataCaveat!,
                          style: const TextStyle(color: Colors.amberAccent, fontSize: 11),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 12),

              // Route comparison cards
              ...res.plans.map((plan) => _buildRoutePlanCard(plan)),

              const SizedBox(height: 6),

              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        side: const BorderSide(color: Colors.cyanAccent),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () => _showPlanDetailsSheet(selected),
                      icon: const Icon(Icons.insights, color: Colors.cyanAccent, size: 18),
                      label: const Text('View Details', style: TextStyle(color: Colors.cyanAccent)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        backgroundColor: const Color(0xFF00E676),
                        foregroundColor: Colors.black,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: widget.onStartDrive,
                      icon: const Icon(Icons.directions_car, size: 18),
                      label: const Text('Start Live View', style: TextStyle(fontWeight: FontWeight.w800)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildRoutePlanCard(TripRoutePlan plan) {
    final isSelected = plan.route.routeId == _selectedRouteId;
    final scoreColor = _scoreColor(plan.safetyScore);
    return GestureDetector(
      onTap: () => setState(() => _selectedRouteId = plan.route.routeId),
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          color: const Color(0xFF141A24),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected
                ? (plan.isRecommended ? const Color(0xFF00E676) : Colors.cyanAccent)
                : Colors.white12,
            width: isSelected ? 1.8 : 1.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          plan.route.name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 14,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (plan.isRecommended) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: const Color(0xFF00E676).withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            'BEST',
                            style: TextStyle(
                              color: Color(0xFF00E676),
                              fontSize: 9.5,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                _scoreBadge(plan.safetyScore, scoreColor),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '${plan.route.distanceKm.toStringAsFixed(1)} km • '
              '${plan.route.estimatedDurationMinutes.round()} min • '
              'Arrives ${_fmtTime(plan.expectedArrivalTime)} • '
              '${plan.scoreBreakdown.band.label}',
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                _miniPill(
                  Icons.warning_amber_rounded,
                  '${plan.hazardCount} hazard(s)',
                  plan.hazardCount > 0 ? Colors.orangeAccent : Colors.white54,
                ),
                _miniPill(
                  plan.weather.hasAnyForecast ? Icons.cloud_outlined : Icons.cloud_off_outlined,
                  plan.weather.hasAnyForecast
                      ? plan.weather.summary
                      : 'Weather unavailable',
                  plan.weather.peakRiskScore >= 0.45
                      ? Colors.amberAccent
                      : (plan.weather.hasAnyForecast ? Colors.lightBlueAccent : Colors.white38),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              plan.recommendationReason,
              style: const TextStyle(color: Colors.white60, fontSize: 11.5),
            ),
          ],
        ),
      ),
    );
  }

  void _showPlanDetailsSheet(TripRoutePlan plan) {
    final sb = plan.scoreBreakdown;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF121722),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.72,
        maxChildSize: 0.92,
        builder: (_, scrollCtrl) => ListView(
          controller: scrollCtrl,
          padding: const EdgeInsets.all(18),
          children: [
            Text(
              plan.route.name,
              style: const TextStyle(color: Colors.white, fontSize: 19, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 4),
            Text(
              'Score: ${sb.safetyScore.round()}/100 (${sb.band.label}) — relative heuristic estimate, not accident probability.',
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
            const Divider(color: Colors.white12, height: 22),
            const Text('Score Breakdown', style: TextStyle(color: Colors.cyanAccent, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            _kv('Road Hazard Penalty', '-${sb.hazardPenalty.toStringAsFixed(1)} pts'),
            _kv('Weather Risk Penalty', '-${sb.weatherPenalty.toStringAsFixed(1)} pts'),
            _kv('Detour / Duration Penalty', '-${sb.practicalityPenalty.toStringAsFixed(1)} pts'),
            _kv('Coverage Uncertainty', '-${sb.coveragePenalty.toStringAsFixed(1)} pts'),
            _kv('Observed Road Coverage', '${(plan.observedCoverageRatio * 100).round()}%'),
            const Divider(color: Colors.white12, height: 22),
            const Text('Expected Weather Along Route', style: TextStyle(color: Colors.cyanAccent, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            if (plan.weather.checkpoints.isEmpty)
              Text(
                plan.weather.incompleteReason ?? 'Weather forecast unavailable.',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              )
            else
              ...plan.weather.checkpoints.map((cp) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          cp.available
                              ? (cp.category == WeatherCategory.clear
                                  ? Icons.wb_sunny_outlined
                                  : Icons.cloud_outlined)
                              : Icons.cloud_off_outlined,
                          size: 16,
                          color: cp.available ? Colors.lightBlueAccent : Colors.white38,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            cp.available
                                ? '${cp.label} @ ${_fmtTime(cp.expectedTime)} — ${cp.description}'
                                    '${cp.temperatureC != null ? ", ${cp.temperatureC!.round()}°C" : ""}'
                                    '${cp.precipitationProbabilityPct != null ? ", ${cp.precipitationProbabilityPct}% precip" : ""}'
                                    '${cp.windSpeedKmh != null ? ", wind ${cp.windSpeedKmh!.round()} km/h" : ""}'
                                    ' (${cp.provider})'
                                : '${cp.label} @ ${_fmtTime(cp.expectedTime)} — ${cp.unavailableReason ?? "Unavailable"}',
                            style: const TextStyle(color: Colors.white70, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  )),
            const Divider(color: Colors.white12, height: 22),
            Text(
              'Matched Road Hazards (${plan.hazardCount})',
              style: const TextStyle(color: Colors.cyanAccent, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            if (plan.matchedHazards.isEmpty)
              const Text(
                'No locally recorded hazards along this route corridor.',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              )
            else
              ...plan.matchedHazards.take(20).map((hit) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Text(
                      '• ${hit.hazard.hazardClass.displayName} (sev ${hit.hazard.severity}, '
                      '${hit.distanceToRouteMeters.round()} m from path, '
                      '${hit.hazard.origin.name}, freshness ${(hit.freshnessWeight * 100).round()}%)',
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  )),
          ],
        ),
      ),
    );
  }

  Widget _scoreBadge(double score, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color),
        ),
        child: Text(
          '${score.round()}/100',
          style: TextStyle(color: color, fontWeight: FontWeight.w900, fontSize: 12),
        ),
      );

  Widget _miniPill(IconData icon, String label, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(k, style: const TextStyle(color: Colors.white70, fontSize: 12.5)),
            Text(v, style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600)),
          ],
        ),
      );

  Color _scoreColor(double score) {
    if (score >= 80) return const Color(0xFF00E676);
    if (score >= 60) return Colors.amberAccent;
    if (score >= 40) return Colors.orangeAccent;
    return Colors.redAccent;
  }

  String _fmtDate(DateTime dt) =>
      '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';

  String _fmtTime(DateTime dt) {
    final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final m = dt.minute.toString().padLeft(2, '0');
    final ap = dt.hour >= 12 ? 'PM' : 'AM';
    return '$h:$m $ap';
  }

  String _fmtDateTime(DateTime dt) => '${_fmtDate(dt)} ${_fmtTime(dt)}';
}

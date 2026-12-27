import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/hazard_record.dart';
import 'hazard_store.dart';

enum CloudSyncState {
  localOnly,
  idle,
  syncing,
  error,
}

/// Result summary for a two-way community hazard synchronization cycle.
class SyncCycleResult {
  final int uploadedPhysical;
  final int downloadedCommunity;
  final int uploadedDemoShared;
  final int downloadedDemoShared;
  final String statusMessage;
  final bool succeeded;

  const SyncCycleResult({
    this.uploadedPhysical = 0,
    this.downloadedCommunity = 0,
    this.uploadedDemoShared = 0,
    this.downloadedDemoShared = 0,
    required this.statusMessage,
    this.succeeded = true,
  });
}

/// Offline-first two-way Supabase PostgREST synchronization adapter.
///
/// Strict data separation:
/// - Genuine physical road detections (`source = 'physical'`, `is_simulated = false`)
///   sync to/from the `road_hazards` table.
/// - Explicitly shared simulated demo hazards (`is_simulated = true`) sync ONLY
///   to/from the separate `demo_shared_hazards` table.
///
/// Never blocks inference or warning generation. Credentials are injected via
/// `--dart-define=SUPABASE_URL=...` and `--dart-define=SUPABASE_ANON_KEY=...`
/// (or runtime Settings), with zero secrets committed to source control.
class CloudSyncService extends ChangeNotifier {
  CloudSyncService(
    this._hazardStore, {
    http.Client? httpClient,
    String? reporterId,
    DateTime Function()? clock,
    this.minRefreshDistanceMeters = 250.0,
    this.minRefreshInterval = const Duration(minutes: 2),
  })  : _client = httpClient ?? http.Client(),
        _reporterId = reporterId ?? _generateAnonymousReporterId(),
        _clock = clock ?? DateTime.now;

  static const String physicalTable = 'road_hazards';
  static const String demoSharedTable = 'demo_shared_hazards';

  final HazardStore _hazardStore;
  final http.Client _client;
  final DateTime Function() _clock;
  final String _reporterId;
  final double minRefreshDistanceMeters;
  final Duration minRefreshInterval;

  final String _envUrl = const String.fromEnvironment('SUPABASE_URL', defaultValue: '');
  final String _envAnonKey = const String.fromEnvironment('SUPABASE_ANON_KEY', defaultValue: '');
  String _runtimeUrl = '';
  String _runtimeKey = '';

  CloudSyncState _state = CloudSyncState.localOnly;
  String _statusMessage = 'Local SQLite only (cloud credentials not configured)';
  DateTime? _lastSyncedAt;
  DateTime? _lastCommunityDownloadAt;
  ({double lat, double lon})? _lastCommunityDownloadCenter;
  DateTime? _lastDemoDownloadAt;
  ({double lat, double lon})? _lastDemoDownloadCenter;

  int _syncedCount = 0;
  int _downloadedCommunityCount = 0;
  int _downloadedDemoCount = 0;

  String get reporterId => _reporterId;
  String get supabaseUrl => _runtimeUrl.isNotEmpty ? _runtimeUrl : _envUrl;
  String get supabaseAnonKey => _runtimeKey.isNotEmpty ? _runtimeKey : _envAnonKey;
  bool get isConfigured => supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty;
  bool get hasRuntimeCredentials => _runtimeUrl.isNotEmpty && _runtimeKey.isNotEmpty;
  bool get hasEnvCredentials => _envUrl.isNotEmpty && _envAnonKey.isNotEmpty;
  String get credentialsSourceLabel =>
      hasRuntimeCredentials ? 'Saved Key' : (hasEnvCredentials ? 'Build Key' : 'None');
  CloudSyncState get state => isConfigured ? _state : CloudSyncState.localOnly;
  String get statusMessage => _statusMessage;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  int get syncedCount => _syncedCount;
  int get downloadedCommunityCount => _downloadedCommunityCount;
  int get downloadedDemoCount => _downloadedDemoCount;

  String get _baseUrl => supabaseUrl.endsWith('/')
      ? supabaseUrl.substring(0, supabaseUrl.length - 1)
      : supabaseUrl;

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'apikey': supabaseAnonKey,
        'Authorization': 'Bearer $supabaseAnonKey',
        'Prefer': 'resolution=merge-duplicates',
      };

  static String _generateAnonymousReporterId() {
    final rng = math.Random.secure();
    final parts = List.generate(4, (_) => rng.nextInt(0x10000).toRadixString(16).padLeft(4, '0'));
    return 'cd_${parts.join()}';
  }

  void configure({required String url, required String anonKey}) {
    _runtimeUrl = url.trim();
    _runtimeKey = anonKey.trim();
    _lastCommunityDownloadAt = null;
    _lastCommunityDownloadCenter = null;
    _lastDemoDownloadAt = null;
    _lastDemoDownloadCenter = null;
    if (isConfigured) {
      _state = CloudSyncState.idle;
      _statusMessage = 'Supabase configured (ready for two-way sync)';
    } else {
      _state = CloudSyncState.localOnly;
      _statusMessage = 'Local SQLite only (cloud credentials not configured)';
    }
    notifyListeners();
  }

  /// Uploads ONLY queued confirmed physical road hazards (`source = 'physical'`,
  /// `is_simulated = false`) to `road_hazards` using upsert on `dedup_key`.
  Future<int> syncPendingHazards() async {
    if (!isConfigured) {
      _state = CloudSyncState.localOnly;
      _statusMessage = 'Local-only mode: SQLite persistence active without cloud sync';
      notifyListeners();
      return 0;
    }
    if (_state == CloudSyncState.syncing) return 0;

    _state = CloudSyncState.syncing;
    _statusMessage = 'Uploading confirmed physical hazards...';
    notifyListeners();

    try {
      final pending = await _hazardStore.fetchPendingSyncHazards(limit: 50);
      final physicalOnly =
          pending.where((h) => h.isEligibleForCommunityUpload).toList();
      if (physicalOnly.isEmpty) {
        _state = CloudSyncState.idle;
        _statusMessage = 'All physical hazards synchronized';
        notifyListeners();
        return 0;
      }

      final uri = Uri.parse('$_baseUrl/rest/v1/$physicalTable?on_conflict=dedup_key');
      final body = physicalOnly
          .map((h) => h.copyWith(reporterId: h.reporterId ?? _reporterId))
          .map((h) => h.toCloudJson(forDemoTable: false))
          .toList();

      final response = await _client
          .post(uri, headers: _headers, body: jsonEncode(body))
          .timeout(const Duration(seconds: 6));

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final ids = physicalOnly.map((h) => h.id).whereType<int>().toList();
        await _hazardStore.markSyncStatus(ids, SyncStatus.synced);
        _syncedCount += ids.length;
        _lastSyncedAt = _clock();
        _state = CloudSyncState.idle;
        _statusMessage = 'Uploaded ${ids.length} physical hazard(s)';
        notifyListeners();
        return ids.length;
      } else {
        final ids = physicalOnly.map((h) => h.id).whereType<int>().toList();
        await _hazardStore.markSyncStatus(ids, SyncStatus.failed);
        _state = CloudSyncState.error;
        _statusMessage = 'Upload HTTP ${response.statusCode} (queued locally for retry)';
        notifyListeners();
        return 0;
      }
    } catch (e) {
      _state = CloudSyncState.error;
      _statusMessage = 'Offline or upload error (queued locally): $e';
      notifyListeners();
      return 0;
    }
  }

  /// Downloads community-reported real road hazards within [radiusKm] around
  /// `(centerLat, centerLon)` using a geographically bounded, paginated query.
  Future<int> fetchCommunityHazards({
    required double centerLat,
    required double centerLon,
    double radiusKm = 10.0,
    int limit = 200,
    int offset = 0,
    bool force = false,
  }) async {
    if (!isConfigured) {
      _statusMessage = 'Local SQLite only (using cached community hazards)';
      notifyListeners();
      return 0;
    }
    if (!force &&
        _shouldSkipDownload(
          centerLat: centerLat,
          centerLon: centerLon,
          lastCenter: _lastCommunityDownloadCenter,
          lastAt: _lastCommunityDownloadAt,
        )) {
      return 0;
    }

    return _downloadFromTable(
      table: physicalTable,
      isDemoFeed: false,
      centerLat: centerLat,
      centerLon: centerLon,
      radiusKm: radiusKm,
      limit: limit,
      offset: offset,
    );
  }

  /// Explicitly uploads queued simulated demo hazards to the ISOLATED
  /// `demo_shared_hazards` table (never written to `road_hazards`).
  Future<int> syncPendingDemoHazards() async {
    if (!isConfigured) {
      _statusMessage = 'Cloud not configured (use Demo JSON Share for offline transfer)';
      notifyListeners();
      return 0;
    }
    try {
      final pending = await _hazardStore.fetchPendingDemoShareHazards(limit: 50);
      if (pending.isEmpty) return 0;

      final uri = Uri.parse('$_baseUrl/rest/v1/$demoSharedTable?on_conflict=dedup_key');
      final body = pending
          .map((h) => h.copyWith(reporterId: h.reporterId ?? _reporterId))
          .map((h) => h.toCloudJson(forDemoTable: true))
          .toList();

      final response = await _client
          .post(uri, headers: _headers, body: jsonEncode(body))
          .timeout(const Duration(seconds: 6));

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final ids = pending.map((h) => h.id).whereType<int>().toList();
        await _hazardStore.markSyncStatus(ids, SyncStatus.synced);
        _lastSyncedAt = _clock();
        _statusMessage = 'Shared ${ids.length} simulated demo hazard(s)';
        notifyListeners();
        return ids.length;
      } else {
        final ids = pending.map((h) => h.id).whereType<int>().toList();
        await _hazardStore.markSyncStatus(ids, SyncStatus.failed);
        _statusMessage = 'Demo share HTTP ${response.statusCode}';
        notifyListeners();
        return 0;
      }
    } catch (e) {
      _statusMessage = 'Demo share offline/error: $e';
      notifyListeners();
      return 0;
    }
  }

  /// Downloads explicitly shared simulated demo hazards from the ISOLATED
  /// `demo_shared_hazards` table, tagging every cached row `is_simulated = 1`.
  Future<int> fetchSharedDemoHazards({
    required double centerLat,
    required double centerLon,
    double radiusKm = 25.0,
    int limit = 100,
    int offset = 0,
    bool force = false,
  }) async {
    if (!isConfigured) return 0;
    if (!force &&
        _shouldSkipDownload(
          centerLat: centerLat,
          centerLon: centerLon,
          lastCenter: _lastDemoDownloadCenter,
          lastAt: _lastDemoDownloadAt,
        )) {
      return 0;
    }
    return _downloadFromTable(
      table: demoSharedTable,
      isDemoFeed: true,
      centerLat: centerLat,
      centerLon: centerLon,
      radiusKm: radiusKm,
      limit: limit,
      offset: offset,
    );
  }

  /// Convenience two-way sync combining upload of pending physical records and
  /// download of nearby community hazards (plus optional shared demo feed).
  Future<SyncCycleResult> syncAll({
    required double centerLat,
    required double centerLon,
    double radiusKm = 10.0,
    bool includeDemoFeed = false,
    bool force = false,
  }) async {
    if (!isConfigured) {
      return const SyncCycleResult(
        statusMessage: 'Local-only mode (Supabase not configured)',
        succeeded: false,
      );
    }
    final upPhys = await syncPendingHazards();
    final downComm = await fetchCommunityHazards(
      centerLat: centerLat,
      centerLon: centerLon,
      radiusKm: radiusKm,
      force: force,
    );
    var upDemo = 0;
    var downDemo = 0;
    if (includeDemoFeed) {
      upDemo = await syncPendingDemoHazards();
      downDemo = await fetchSharedDemoHazards(
        centerLat: centerLat,
        centerLon: centerLon,
        radiusKm: math.max(radiusKm, 25.0),
        force: force,
      );
    }
    final msg = 'Synced ↑$upPhys ↓$downComm'
        '${includeDemoFeed ? ' | Demo ↑$upDemo ↓$downDemo' : ''}';
    _statusMessage = msg;
    notifyListeners();
    return SyncCycleResult(
      uploadedPhysical: upPhys,
      downloadedCommunity: downComm,
      uploadedDemoShared: upDemo,
      downloadedDemoShared: downDemo,
      statusMessage: msg,
      succeeded: _state != CloudSyncState.error,
    );
  }

  bool _shouldSkipDownload({
    required double centerLat,
    required double centerLon,
    required ({double lat, double lon})? lastCenter,
    required DateTime? lastAt,
  }) {
    if (lastCenter == null || lastAt == null) return false;
    final age = _clock().difference(lastAt);
    final movedM = HazardStore.haversineMeters(
      lastCenter.lat,
      lastCenter.lon,
      centerLat,
      centerLon,
    );
    return age < minRefreshInterval && movedM < minRefreshDistanceMeters;
  }

  Future<int> _downloadFromTable({
    required String table,
    required bool isDemoFeed,
    required double centerLat,
    required double centerLon,
    required double radiusKm,
    required int limit,
    required int offset,
  }) async {
    try {
      final latDelta = radiusKm / 111.32;
      final cosLat = math.max(0.1, math.cos(centerLat * math.pi / 180.0));
      final lonDelta = radiusKm / (111.32 * cosLat);
      final minLat = (centerLat - latDelta).clamp(-90.0, 90.0);
      final maxLat = (centerLat + latDelta).clamp(-90.0, 90.0);
      final minLon = (centerLon - lonDelta).clamp(-180.0, 180.0);
      final maxLon = (centerLon + lonDelta).clamp(-180.0, 180.0);

      final boundedLimit = limit.clamp(1, 500);
      final uri = Uri.parse(
        '$_baseUrl/rest/v1/$table'
        '?select=*'
        '&estimated_hazard_lat=gte.$minLat'
        '&estimated_hazard_lat=lte.$maxLat'
        '&estimated_hazard_lon=gte.$minLon'
        '&estimated_hazard_lon=lte.$maxLon'
        '&order=last_confirmed_at.desc'
        '&limit=$boundedLimit'
        '&offset=${math.max(0, offset)}',
      );

      final response = await _client.get(
        uri,
        headers: {
          'apikey': supabaseAnonKey,
          'Authorization': 'Bearer $supabaseAnonKey',
        },
      ).timeout(const Duration(seconds: 6));

      if (response.statusCode < 200 || response.statusCode >= 300) {
        _state = CloudSyncState.error;
        _statusMessage = 'Download HTTP ${response.statusCode} from $table (using cache)';
        notifyListeners();
        return 0;
      }

      final rawList = jsonDecode(response.body);
      if (rawList is! List) return 0;

      final radiusM = radiusKm * 1000.0;
      final parsed = <HazardRecord>[];
      for (final item in rawList) {
        if (item is! Map) continue;
        final rec = HazardRecord.fromCloudJson(
          Map<String, dynamic>.from(item),
          fromDemoTable: isDemoFeed,
        );
        // Never re-download our own reports as another user's community entry
        // (for the demo feed we allow viewing shared items on same account too).
        if (!isDemoFeed && rec.reporterId != null && rec.reporterId == _reporterId) {
          continue;
        }
        final dist = HazardStore.haversineMeters(
          centerLat,
          centerLon,
          rec.estimatedHazardLat,
          rec.estimatedHazardLon,
        );
        if (dist <= radiusM) {
          parsed.add(rec);
        }
      }

      final changed = await _hazardStore.upsertRemoteHazards(
        parsed,
        localReporterId: _reporterId,
        isDemoFeed: isDemoFeed,
      );

      final now = _clock();
      if (isDemoFeed) {
        _lastDemoDownloadAt = now;
        _lastDemoDownloadCenter = (lat: centerLat, lon: centerLon);
        _downloadedDemoCount += changed;
      } else {
        _lastCommunityDownloadAt = now;
        _lastCommunityDownloadCenter = (lat: centerLat, lon: centerLon);
        _downloadedCommunityCount += changed;
      }
      _lastSyncedAt = now;
      _state = CloudSyncState.idle;
      _statusMessage = isDemoFeed
          ? 'Loaded $changed shared simulated hazard(s)'
          : 'Loaded $changed community hazard(s)';
      notifyListeners();
      return changed;
    } catch (e) {
      _state = CloudSyncState.error;
      _statusMessage = 'Offline — using locally cached hazards ($e)';
      notifyListeners();
      return 0;
    }
  }
}

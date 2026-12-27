import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persisted user-provided API credentials saved locally on the device
/// (never committed to source control).
class StoredApiCredentials {
  final String openWeatherApiKey;
  final String supabaseUrl;
  final String supabaseAnonKey;

  const StoredApiCredentials({
    this.openWeatherApiKey = '',
    this.supabaseUrl = '',
    this.supabaseAnonKey = '',
  });

  bool get hasOpenWeatherKey => openWeatherApiKey.trim().isNotEmpty;
  bool get hasSupabaseCredentials =>
      supabaseUrl.trim().isNotEmpty && supabaseAnonKey.trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
        'openWeatherApiKey': openWeatherApiKey.trim(),
        'supabaseUrl': supabaseUrl.trim(),
        'supabaseAnonKey': supabaseAnonKey.trim(),
      };

  factory StoredApiCredentials.fromJson(Map<String, dynamic> json) =>
      StoredApiCredentials(
        openWeatherApiKey: (json['openWeatherApiKey'] as String?)?.trim() ?? '',
        supabaseUrl: (json['supabaseUrl'] as String?)?.trim() ?? '',
        supabaseAnonKey: (json['supabaseAnonKey'] as String?)?.trim() ?? '',
      );

  StoredApiCredentials copyWith({
    String? openWeatherApiKey,
    String? supabaseUrl,
    String? supabaseAnonKey,
  }) =>
      StoredApiCredentials(
        openWeatherApiKey: openWeatherApiKey ?? this.openWeatherApiKey,
        supabaseUrl: supabaseUrl ?? this.supabaseUrl,
        supabaseAnonKey: supabaseAnonKey ?? this.supabaseAnonKey,
      );
}

/// Lightweight JSON persistence adapter for user-supplied API keys.
/// Uses `getApplicationDocumentsDirectory()` by default; accepts an optional
/// [directoryProvider] for isolated unit testing.
class ApiCredentialsStore {
  ApiCredentialsStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationDocumentsDirectory;

  static const String fileName = 'api_credentials.json';
  final Future<Directory> Function() _directoryProvider;

  Future<File?> _resolveFile() async {
    try {
      final dir = await _directoryProvider();
      return File(p.join(dir.path, fileName));
    } catch (_) {
      return null;
    }
  }

  Future<StoredApiCredentials> load() async {
    try {
      final file = await _resolveFile();
      if (file == null || !await file.exists()) {
        return const StoredApiCredentials();
      }
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return const StoredApiCredentials();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return StoredApiCredentials.fromJson(decoded);
      }
      return const StoredApiCredentials();
    } catch (_) {
      return const StoredApiCredentials();
    }
  }

  Future<void> save(StoredApiCredentials creds) async {
    try {
      final file = await _resolveFile();
      if (file == null) return;
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(creds.toJson()));
    } catch (_) {
      // Non-fatal in read-only or mock environments
    }
  }

  Future<void> clear() async {
    try {
      final file = await _resolveFile();
      if (file != null && await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}

import 'dart:io';

import 'package:app/services/api_credentials_store.dart';
import 'package:app/services/weather_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('ApiCredentialsStore persists, reloads, and clears API keys safely', () async {
    final tmp = await Directory.systemTemp.createTemp('cd_api_keys_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    final store = ApiCredentialsStore(directoryProvider: () async => tmp);

    // Missing file returns empty credentials
    final initial = await store.load();
    expect(initial.hasOpenWeatherKey, isFalse);
    expect(initial.hasSupabaseCredentials, isFalse);

    // Save & reload
    await store.save(const StoredApiCredentials(
      openWeatherApiKey: 'ow_test_123',
      supabaseUrl: 'https://demo.supabase.co',
      supabaseAnonKey: 'sb_anon_xyz',
    ));
    final loaded = await store.load();
    expect(loaded.openWeatherApiKey, 'ow_test_123');
    expect(loaded.supabaseUrl, 'https://demo.supabase.co');
    expect(loaded.supabaseAnonKey, 'sb_anon_xyz');
    expect(loaded.hasOpenWeatherKey, isTrue);
    expect(loaded.hasSupabaseCredentials, isTrue);

    // Corrupt JSON returns empty credentials gracefully
    await File(p.join(tmp.path, ApiCredentialsStore.fileName))
        .writeAsString('{bad json');
    final recovered = await store.load();
    expect(recovered.hasOpenWeatherKey, isFalse);

    // Clear removes file
    await store.clear();
    expect(
      await File(p.join(tmp.path, ApiCredentialsStore.fileName)).exists(),
      isFalse,
    );
  });

  test('WeatherService reports source label and clears runtime key cleanly', () {
    final svc = WeatherService();
    expect(svc.hasRuntimeKey, isFalse);
    svc.setRuntimeApiKey('my_custom_key');
    expect(svc.isConfigured, isTrue);
    expect(svc.hasRuntimeKey, isTrue);
    expect(svc.keySourceLabel, 'Saved Key');

    svc.clearRuntimeApiKey();
    expect(svc.hasRuntimeKey, isFalse);
  });
}

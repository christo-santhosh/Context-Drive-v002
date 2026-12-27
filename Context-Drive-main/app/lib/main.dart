import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'ui/home_screen.dart';
import 'services/api_credentials_store.dart';
import 'services/gps_service.dart';
import 'services/weather_service.dart';
import 'services/time_context_service.dart';
import 'services/carla_camera_stream_service.dart';
import 'services/carla_demo_service.dart';
import 'managers/risk_manager.dart';
import 'models/app_state.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final credentialsStore = ApiCredentialsStore();
  final initialCreds = await credentialsStore.load();
  runApp(ContextDriveApp(
    credentialsStore: credentialsStore,
    initialCredentials: initialCreds,
  ));
}

class ContextDriveApp extends StatelessWidget {
  const ContextDriveApp({
    super.key,
    this.credentialsStore,
    this.initialCredentials = const StoredApiCredentials(),
  });

  final ApiCredentialsStore? credentialsStore;
  final StoredApiCredentials initialCredentials;

  @override
  Widget build(BuildContext context) {
    final store = credentialsStore ?? ApiCredentialsStore();
    return MultiProvider(
      providers: [
        Provider<ApiCredentialsStore>.value(value: store),
        Provider<GpsService>(create: (_) => GpsService()),
        Provider<WeatherService>(create: (_) {
          final svc = WeatherService();
          if (initialCredentials.hasOpenWeatherKey) {
            svc.setRuntimeApiKey(initialCredentials.openWeatherApiKey);
          }
          return svc;
        }),
        Provider<TimeContextService>(create: (_) => TimeContextService()),
        ChangeNotifierProvider<CarlaDemoService>(create: (_) => CarlaDemoService()),
        ChangeNotifierProvider<CarlaCameraStreamService>(create: (_) => CarlaCameraStreamService()),
        ChangeNotifierProvider<AppStateModel>(create: (_) => AppStateModel()),
        
        ChangeNotifierProxyProvider5<GpsService, WeatherService, TimeContextService, CarlaDemoService, CarlaCameraStreamService, RiskManager>(
          create: (ctx) {
            final rm = RiskManager(
              ctx.read<GpsService>(),
              ctx.read<WeatherService>(),
              ctx.read<TimeContextService>(),
              ctx.read<CarlaDemoService>(),
              carlaStreamService: ctx.read<CarlaCameraStreamService>(),
            );
            if (initialCredentials.hasSupabaseCredentials) {
              rm.cloudSyncService.configure(
                url: initialCredentials.supabaseUrl,
                anonKey: initialCredentials.supabaseAnonKey,
              );
            }
            return rm;
          },
          update: (ctx, gps, weather, time, carla, stream, previous) =>
              previous ??
              RiskManager(
                gps,
                weather,
                time,
                carla,
                carlaStreamService: stream,
              ),
        ),
      ],
      child: MaterialApp(
        title: 'ContextDrive',
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark().copyWith(
          primaryColor: Colors.blueAccent,
        ),
        home: const HomeScreen(),
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../managers/risk_manager.dart';
import '../models/context_vector.dart';
import '../services/api_credentials_store.dart';
import '../services/carla_demo_service.dart';
import '../services/carla_camera_stream_service.dart';
import '../services/cloud_sync_service.dart';
import '../services/weather_service.dart';

class DebugSettingsSheet extends StatefulWidget {
  const DebugSettingsSheet({super.key});

  @override
  State<DebugSettingsSheet> createState() => _DebugSettingsSheetState();
}

class _DebugSettingsSheetState extends State<DebugSettingsSheet> {
  double? _speed;
  bool? _isRaining;
  WeatherCategory? _weatherCategory;
  bool? _isNight;
  bool? _isErratic;
  int? _speedLimit;
  bool _isRefreshingWeather = false;
  bool _obscureWeatherKey = true;
  bool _obscureSupabaseKey = true;
  bool _savingApiKeys = false;
  late final TextEditingController _weatherKeyCtrl;
  late final TextEditingController _supabaseUrlCtrl;
  late final TextEditingController _supabaseKeyCtrl;

  @override
  void initState() {
    super.initState();
    final riskManager = context.read<RiskManager>();
    final weatherService = context.read<WeatherService>();
    _speed = riskManager.overrideSpeed;
    _isRaining = riskManager.overrideIsRaining;
    _weatherCategory = riskManager.overrideWeatherCategory ??
        (_isRaining == null
            ? null
            : (_isRaining! ? WeatherCategory.rain : WeatherCategory.clear));
    _isNight = riskManager.overrideIsNight;
    _isErratic = riskManager.overrideIsErratic;
    _speedLimit = riskManager.overrideSpeedLimit ?? riskManager.configuredSpeedLimit;
    _weatherKeyCtrl = TextEditingController(
      text: weatherService.hasRuntimeKey ? weatherService.apiKey : '',
    );
    _supabaseUrlCtrl = TextEditingController(
      text: riskManager.cloudSyncService.supabaseUrl,
    );
    _supabaseKeyCtrl = TextEditingController(
      text: riskManager.cloudSyncService.hasRuntimeCredentials
          ? riskManager.cloudSyncService.supabaseAnonKey
          : '',
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && riskManager.liveWeather == null) {
        riskManager.refreshLiveWeather();
      }
    });
  }

  @override
  void dispose() {
    _weatherKeyCtrl.dispose();
    _supabaseUrlCtrl.dispose();
    _supabaseKeyCtrl.dispose();
    super.dispose();
  }

  void _applySettings() {
    final riskManager = context.read<RiskManager>();
    riskManager.overrideSpeed = _speed;
    riskManager.overrideWeatherCategory = _weatherCategory;
    riskManager.overrideIsRaining = _weatherCategory == null
        ? _isRaining
        : (_weatherCategory == WeatherCategory.rain ||
            _weatherCategory == WeatherCategory.heavyRain);
    riskManager.overrideIsNight = _isNight;
    riskManager.overrideIsErratic = _isErratic;
    riskManager.overrideSpeedLimit = _speedLimit;
    if (_speedLimit != null) {
      riskManager.configuredSpeedLimit = _speedLimit!;
    }
    riskManager.forceReevaluate();
    Navigator.pop(context);
  }

  void _clearSettings() {
    setState(() {
      _speed = null;
      _isRaining = null;
      _weatherCategory = null;
      _isNight = null;
      _isErratic = null;
      _speedLimit = 60;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: const BoxDecoration(
        color: Color(0xFF161618),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── OpenWeather API Live Status Section ──
            _buildOpenWeatherSection(),
            const Divider(color: Colors.white24, height: 28),

            // ── CARLA Demo Mode Section ──
            _buildCarlaSection(),
            const Divider(color: Colors.white24, height: 28),

            // ── ContextDrive 2.0 Mode, IMU Calibration & API Keys ──
            _buildContextDrive2ConfigSection(),
            const Divider(color: Colors.white24, height: 28),

            // ── Manual Override Section ──
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Manual Overrides',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                TextButton(
                  onPressed: _clearSettings,
                  child: const Text('Clear All'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            const Text(
              'These overrides work in both Real and Virtual mode.\n'
              'Use as a backup if the Virtual connection fails.',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 16),
            
            // Speed Override
            const Text('Speed Override (km/h)', style: TextStyle(color: Colors.white70)),
            Slider(
              value: _speed ?? 0,
              min: 0,
              max: 150,
              divisions: 150,
              label: _speed?.toStringAsFixed(0) ?? 'Off',
              activeColor: _speed != null ? Colors.blue : Colors.grey,
              onChanged: (value) {
                setState(() {
                  _speed = value;
                });
              },
            ),
            if (_speed == null)
              const Text('Speed is coming from real GPS / Virtual', style: TextStyle(color: Colors.grey, fontSize: 12)),
            
            const SizedBox(height: 16),
            
            // Configured Road Speed Limit Section
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Configured Speed Limit',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Manual road speed limit setting',
                      style: TextStyle(color: Colors.white38, fontSize: 12),
                    ),
                  ],
                ),
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.redAccent, width: 2.5),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.redAccent,
                        blurRadius: 6,
                        spreadRadius: -2,
                      ),
                    ],
                  ),
                  child: Center(
                    child: Text(
                      '${_speedLimit ?? 60}',
                      style: const TextStyle(
                        color: Colors.black,
                        fontWeight: FontWeight.w900,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Alert will trigger when vehicle speed exceeds ${_speedLimit ?? 60} km/h.',
              style: const TextStyle(color: Colors.orangeAccent, fontSize: 12, fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 10),
            // Quick preset chips
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [30, 40, 50, 60, 80, 100].map((preset) {
                final isSelected = (_speedLimit ?? 60) == preset;
                return ChoiceChip(
                  label: Text('$preset km/h'),
                  selected: isSelected,
                  selectedColor: Colors.orangeAccent,
                  backgroundColor: const Color(0xFF242428),
                  labelStyle: TextStyle(
                    color: isSelected ? Colors.black : Colors.white70,
                    fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                    fontSize: 12,
                  ),
                  onSelected: (_) {
                    setState(() {
                      _speedLimit = preset;
                    });
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 8),
            // Fine-tune Slider
            Slider(
              value: ((_speedLimit ?? 60).clamp(20, 140)).toDouble(),
              min: 20,
              max: 140,
              divisions: 24,
              label: '${_speedLimit ?? 60} km/h',
              activeColor: Colors.orangeAccent,
              inactiveColor: Colors.white24,
              onChanged: (value) {
                setState(() {
                  _speedLimit = value.toInt();
                });
              },
            ),

            const SizedBox(height: 16),
            
            // Weather Override
            const Text('Weather Override', style: TextStyle(color: Colors.white70)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('Live'),
                  selected: _weatherCategory == null,
                  onSelected: (_) => setState(() {
                    _weatherCategory = null;
                    _isRaining = null;
                  }),
                ),
                ChoiceChip(
                  label: const Text('Clear'),
                  selected: _weatherCategory == WeatherCategory.clear,
                  onSelected: (_) => setState(() {
                    _weatherCategory = WeatherCategory.clear;
                    _isRaining = false;
                  }),
                ),
                ChoiceChip(
                  label: const Text('Rain'),
                  selected: _weatherCategory == WeatherCategory.rain,
                  onSelected: (_) => setState(() {
                    _weatherCategory = WeatherCategory.rain;
                    _isRaining = true;
                  }),
                ),
                ChoiceChip(
                  label: const Text('Heavy Rain'),
                  selected: _weatherCategory == WeatherCategory.heavyRain,
                  onSelected: (_) => setState(() {
                    _weatherCategory = WeatherCategory.heavyRain;
                    _isRaining = true;
                  }),
                ),
                ChoiceChip(
                  label: const Text('Fog'),
                  selected: _weatherCategory == WeatherCategory.fog,
                  onSelected: (_) => setState(() {
                    _weatherCategory = WeatherCategory.fog;
                    _isRaining = false;
                  }),
                ),
              ],
            ),

            const SizedBox(height: 16),

            // Time Override
            const Text('Time Override', style: TextStyle(color: Colors.white70)),
            RadioGroup<bool?>(
              groupValue: _isNight,
              onChanged: (val) => setState(() => _isNight = val),
              child: const Row(
                children: [
                  Radio<bool?>(value: null),
                  Text('Live', style: TextStyle(color: Colors.white)),
                  SizedBox(width: 16),
                  Radio<bool?>(value: false),
                  Text('Day', style: TextStyle(color: Colors.white)),
                  SizedBox(width: 16),
                  Radio<bool?>(value: true),
                  Text('Night', style: TextStyle(color: Colors.white)),
                ],
              ),
            ),

            const SizedBox(height: 16),

            // This is explicitly a simulator input, not physical IMU evidence.
            const Text('Hard-braking simulation (debug only)', style: TextStyle(color: Colors.white70)),
            RadioGroup<bool?>(
              groupValue: _isErratic,
              onChanged: (val) => setState(() => _isErratic = val),
              child: const Row(
                children: [
                  Radio<bool?>(value: null),
                  Text('Live', style: TextStyle(color: Colors.white)),
                  SizedBox(width: 16),
                  Radio<bool?>(value: false),
                  Text('Normal', style: TextStyle(color: Colors.white)),
                  SizedBox(width: 16),
                  Radio<bool?>(value: true),
                  Text('Hard braking', style: TextStyle(color: Colors.redAccent)),
                ],
              ),
            ),
            
            const SizedBox(height: 32),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blue,
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
              onPressed: _applySettings,
              child: const Text('Apply Changes', style: TextStyle(color: Colors.white, fontSize: 16)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCarlaSection() {
    return Consumer<CarlaDemoService>(
      builder: (context, carlaService, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(
                      carlaService.isRunning ? Icons.cast_connected : Icons.cast,
                      color: carlaService.isRunning ? Colors.greenAccent : Colors.white54,
                      size: 24,
                    ),
                    const SizedBox(width: 12),
                    const Text(
                      'Virtual Demo Mode',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                Switch(
                  value: carlaService.isRunning,
                  activeThumbColor: Colors.greenAccent,
                  onChanged: (enabled) async {
                    if (enabled) {
                      await carlaService.start();
                    } else {
                      await carlaService.stop();
                    }
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: carlaService.isRunning
                    ? Colors.greenAccent.withValues(alpha: 0.1)
                    : Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: carlaService.isRunning
                      ? Colors.greenAccent.withValues(alpha: 0.3)
                      : Colors.white12,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    carlaService.isRunning
                        ? '● Server Active'
                        : '○ Server Inactive',
                    style: TextStyle(
                      color: carlaService.isRunning ? Colors.greenAccent : Colors.white54,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    carlaService.statusMessage,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  if (carlaService.isRunning) ...[
                    const SizedBox(height: 4),
                    Text(
                      'Packets received: ${carlaService.packetsReceived}',
                      style: const TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Demo Studio telemetry should POST to:\n'
                      'http://<phone-ip>:8080/telemetry',
                      style: TextStyle(
                        color: Colors.white38,
                        fontSize: 11,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            // ── Virtual Camera USB Stream Section ──
            Consumer<CarlaCameraStreamService>(
              builder: (context, videoService, _) {
                Color statusColor;
                String statusLabel;
                switch (videoService.status) {
                  case CarlaStreamStatus.connected:
                    statusColor = Colors.greenAccent;
                    statusLabel = '● Streaming (${videoService.currentFps.toStringAsFixed(1)} FPS)';
                    break;
                  case CarlaStreamStatus.stale:
                    statusColor = Colors.amberAccent;
                    statusLabel = '○ Stream Paused';
                    break;
                  case CarlaStreamStatus.listening:
                    statusColor = Colors.blueAccent;
                    statusLabel = '○ Listening on port ${videoService.port}';
                    break;
                  case CarlaStreamStatus.disconnected:
                    statusColor = Colors.redAccent;
                    statusLabel = '✕ Disconnected';
                    break;
                  case CarlaStreamStatus.idle:
                    statusColor = Colors.white54;
                    statusLabel = '○ Stream Server Idle';
                    break;
                }

                return Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: videoService.isRunning
                        ? Colors.cyanAccent.withValues(alpha: 0.08)
                        : Colors.white.withValues(alpha: 0.04),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: videoService.isRunning
                          ? Colors.cyanAccent.withValues(alpha: 0.3)
                          : Colors.white12,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.videocam, color: Colors.cyanAccent, size: 18),
                              const SizedBox(width: 8),
                              const Text(
                                'Virtual Camera (USB)',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                            ],
                          ),
                          Switch(
                            value: videoService.isRunning,
                            activeThumbColor: Colors.cyanAccent,
                            onChanged: (enabled) async {
                              if (enabled) {
                                await videoService.start();
                              } else {
                                await videoService.stop();
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        statusLabel,
                        style: TextStyle(
                          color: statusColor,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        videoService.statusMessage,
                        style: const TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                      if (videoService.isRunning) ...[
                        const SizedBox(height: 4),
                        Text(
                          'Frames: ${videoService.framesReceived} | Dropped: ${videoService.framesDropped}',
                          style: const TextStyle(color: Colors.white54, fontSize: 12),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Forward USB port with ADB:\n'
                          'adb forward tcp:8088 tcp:8088',
                          style: TextStyle(
                            color: Colors.white38,
                            fontSize: 11,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ],
        );
      },
    );
  }

  Widget _buildContextDrive2ConfigSection() {
    return Consumer2<RiskManager, WeatherService>(
      builder: (context, rm, weatherService, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'ContextDrive 2.0 Engine & Credentials',
              style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 10),
            SegmentedButton<EvaluationMode>(
              segments: const [
                ButtonSegment(
                  value: EvaluationMode.contextDriveBaseline,
                  label: Text('Baseline A', style: TextStyle(fontSize: 11)),
                ),
                ButtonSegment(
                  value: EvaluationMode.paperBaselines,
                  label: Text('Baseline B', style: TextStyle(fontSize: 11)),
                ),
                ButtonSegment(
                  value: EvaluationMode.contextDrive2,
                  label: Text('CD 2.0', style: TextStyle(fontSize: 11)),
                ),
              ],
              selected: {rm.evaluationMode},
              onSelectionChanged: (sel) {
                if (sel.isNotEmpty) rm.evaluationMode = sel.first;
              },
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => rm.imuService.startCalibration(),
                    icon: const Icon(Icons.explore, size: 16),
                    label: Text(
                      'Calibrate IMU (${rm.latestSensorSnapshot.calibrationState.name})',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: 'Reset IMU Calibration',
                  onPressed: () => rm.imuService.resetCalibration(),
                  icon: const Icon(Icons.refresh, color: Colors.white54),
                ),
              ],
            ),
            const SizedBox(height: 14),
            _buildApiKeysSection(rm, weatherService),
          ],
        );
      },
    );
  }

  ApiCredentialsStore _credentialsStore(BuildContext context) {
    try {
      return context.read<ApiCredentialsStore>();
    } catch (_) {
      return ApiCredentialsStore();
    }
  }

  Future<void> _persistCredentials(
    BuildContext context, {
    required WeatherService weatherService,
    required RiskManager rm,
    required String openWeatherKey,
    required String supabaseUrl,
    required String supabaseAnonKey,
  }) async {
    final store = _credentialsStore(context);
    await store.save(StoredApiCredentials(
      openWeatherApiKey: openWeatherKey,
      supabaseUrl: supabaseUrl,
      supabaseAnonKey: supabaseAnonKey,
    ));
  }

  Widget _apiStatusBadge({
    required bool isActive,
    bool hasError = false,
    String? activeLabel,
  }) {
    final color = hasError
        ? Colors.amberAccent
        : (isActive ? Colors.greenAccent : Colors.redAccent);
    final label = hasError
        ? 'ERROR'
        : (isActive ? (activeLabel ?? 'ACTIVE') : 'NOT SET');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.7)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            hasError
                ? Icons.error_outline
                : (isActive ? Icons.check_circle_outline : Icons.cancel_outlined),
            size: 12,
            color: color,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 10.5,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildApiKeysSection(RiskManager rm, WeatherService weatherService) {
    final cloud = rm.cloudSyncService;
    final weatherActive = weatherService.isConfigured;
    final weatherError = weatherActive && weatherService.lastError != null;
    final supabaseActive = cloud.isConfigured;
    final supabaseError = supabaseActive && cloud.state == CloudSyncState.error;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141A24),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            children: [
              Icon(Icons.vpn_key_outlined, color: Colors.cyanAccent, size: 19),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'API Keys & Services',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'Keys saved here are stored locally on your device and applied immediately.',
            style: TextStyle(color: Colors.white54, fontSize: 11.5),
          ),
          const Divider(color: Colors.white12, height: 18),

          // OpenWeatherMap Card
          Row(
            children: [
              const Expanded(
                child: Text(
                  'OpenWeatherMap (Weather)',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13),
                ),
              ),
              _apiStatusBadge(
                isActive: weatherActive,
                hasError: weatherError,
                activeLabel: 'ACTIVE • ${weatherService.keySourceLabel}',
              ),
            ],
          ),
          if (weatherError) ...[
            const SizedBox(height: 4),
            Text(
              weatherService.lastError!,
              style: const TextStyle(color: Colors.amberAccent, fontSize: 11),
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: _weatherKeyCtrl,
            obscureText: _obscureWeatherKey,
            style: const TextStyle(color: Colors.white, fontSize: 12.5),
            decoration: InputDecoration(
              labelText: weatherActive
                  ? 'Replace OpenWeather API Key'
                  : 'Enter OpenWeather API Key',
              labelStyle: const TextStyle(color: Colors.white54, fontSize: 12),
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureWeatherKey ? Icons.visibility_off : Icons.visibility,
                  size: 18,
                  color: Colors.white54,
                ),
                onPressed: () => setState(() => _obscureWeatherKey = !_obscureWeatherKey),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _savingApiKeys
                      ? null
                      : () async {
                          final key = _weatherKeyCtrl.text.trim();
                          if (key.isEmpty) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Enter an OpenWeather API key first.')),
                            );
                            return;
                          }
                          setState(() => _savingApiKeys = true);
                          try {
                            weatherService.setRuntimeApiKey(key);
                            await _persistCredentials(
                              context,
                              weatherService: weatherService,
                              rm: rm,
                              openWeatherKey: key,
                              supabaseUrl: cloud.hasRuntimeCredentials ? cloud.supabaseUrl : '',
                              supabaseAnonKey:
                                  cloud.hasRuntimeCredentials ? cloud.supabaseAnonKey : '',
                            );
                            await rm.refreshLiveWeather();
                            if (!mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  weatherService.lastError == null
                                      ? 'OpenWeather API key saved and active.'
                                      : 'Saved key, test failed: ${weatherService.lastError}',
                                ),
                              ),
                            );
                          } finally {
                            if (mounted) setState(() => _savingApiKeys = false);
                          }
                        },
                  icon: const Icon(Icons.save_outlined, size: 16),
                  label: const Text('Save & Test Weather Key'),
                ),
              ),
              if (weatherService.hasRuntimeKey) ...[
                const SizedBox(width: 8),
                TextButton(
                  onPressed: _savingApiKeys
                      ? null
                      : () async {
                          weatherService.clearRuntimeApiKey();
                          _weatherKeyCtrl.clear();
                          await _persistCredentials(
                            context,
                            weatherService: weatherService,
                            rm: rm,
                            openWeatherKey: '',
                            supabaseUrl: cloud.hasRuntimeCredentials ? cloud.supabaseUrl : '',
                            supabaseAnonKey:
                                cloud.hasRuntimeCredentials ? cloud.supabaseAnonKey : '',
                          );
                          if (!mounted) return;
                          setState(() {});
                        },
                  child: const Text('Clear', style: TextStyle(color: Colors.redAccent)),
                ),
              ],
            ],
          ),

          const Divider(color: Colors.white12, height: 22),

          // Supabase Community Sync Card
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Supabase (Community Sync)',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13),
                ),
              ),
              _apiStatusBadge(
                isActive: supabaseActive,
                hasError: supabaseError,
                activeLabel: 'ACTIVE • ${cloud.credentialsSourceLabel}',
              ),
            ],
          ),
          if (supabaseError) ...[
            const SizedBox(height: 4),
            Text(
              cloud.statusMessage,
              style: const TextStyle(color: Colors.amberAccent, fontSize: 11),
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: _supabaseUrlCtrl,
            style: const TextStyle(color: Colors.white, fontSize: 12.5),
            decoration: const InputDecoration(
              labelText: 'Supabase Project URL',
              hintText: 'https://your-project.supabase.co',
              hintStyle: TextStyle(color: Colors.white24, fontSize: 12),
              labelStyle: TextStyle(color: Colors.white54, fontSize: 12),
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _supabaseKeyCtrl,
            obscureText: _obscureSupabaseKey,
            style: const TextStyle(color: Colors.white, fontSize: 12.5),
            decoration: InputDecoration(
              labelText: supabaseActive
                  ? 'Replace Supabase Anon Key'
                  : 'Enter Supabase Anon Key',
              labelStyle: const TextStyle(color: Colors.white54, fontSize: 12),
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureSupabaseKey ? Icons.visibility_off : Icons.visibility,
                  size: 18,
                  color: Colors.white54,
                ),
                onPressed: () => setState(() => _obscureSupabaseKey = !_obscureSupabaseKey),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _savingApiKeys
                      ? null
                      : () async {
                          final url = _supabaseUrlCtrl.text.trim();
                          final anonKey = _supabaseKeyCtrl.text.trim();
                          if (url.isEmpty || anonKey.isEmpty) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Enter both Supabase URL and Anon Key.'),
                              ),
                            );
                            return;
                          }
                          setState(() => _savingApiKeys = true);
                          try {
                            cloud.configure(url: url, anonKey: anonKey);
                            await _persistCredentials(
                              context,
                              weatherService: weatherService,
                              rm: rm,
                              openWeatherKey:
                                  weatherService.hasRuntimeKey ? weatherService.apiKey : '',
                              supabaseUrl: url,
                              supabaseAnonKey: anonKey,
                            );
                            if (!mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Supabase credentials saved and active.')),
                            );
                          } finally {
                            if (mounted) setState(() => _savingApiKeys = false);
                          }
                        },
                  icon: const Icon(Icons.cloud_done_outlined, size: 16),
                  label: const Text('Save Supabase Credentials'),
                ),
              ),
              if (cloud.hasRuntimeCredentials) ...[
                const SizedBox(width: 8),
                TextButton(
                  onPressed: _savingApiKeys
                      ? null
                      : () async {
                          cloud.configure(url: '', anonKey: '');
                          _supabaseUrlCtrl.clear();
                          _supabaseKeyCtrl.clear();
                          await _persistCredentials(
                            context,
                            weatherService: weatherService,
                            rm: rm,
                            openWeatherKey:
                                weatherService.hasRuntimeKey ? weatherService.apiKey : '',
                            supabaseUrl: '',
                            supabaseAnonKey: '',
                          );
                          if (!mounted) return;
                          setState(() {});
                        },
                  child: const Text('Clear', style: TextStyle(color: Colors.redAccent)),
                ),
              ],
            ],
          ),

          const Divider(color: Colors.white12, height: 22),

          // Free No-Key Services
          Row(
            children: [
              const Expanded(
                child: Text(
                  'OSRM Routing & OSM Speed Limits',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ),
              _apiStatusBadge(isActive: true, activeLabel: 'ACTIVE • Free'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOpenWeatherSection() {
    return Consumer2<RiskManager, WeatherService>(
      builder: (context, riskManager, weatherService, _) {
        final weather = riskManager.liveWeather ?? weatherService.currentWeather;
        final pos = riskManager.latestPosition;
        final lat = weather?.sourceLatitude ?? pos?.latitude;
        final lon = weather?.sourceLongitude ?? pos?.longitude;
        final hasLocation = lat != null && lon != null;
        final locationStr = hasLocation
            ? '${lat.toStringAsFixed(4)}° N, ${lon.toStringAsFixed(4)}° E'
            : 'Acquiring device GPS location...';
        final isAvailable = weather?.isAvailable == true;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Row(
                  children: [
                    Icon(Icons.wb_sunny_outlined, color: Colors.amberAccent, size: 22),
                    SizedBox(width: 8),
                    Text(
                      'OpenWeather API Live',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                _isRefreshingWeather
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.blueAccent),
                      )
                    : TextButton.icon(
                        icon: const Icon(Icons.refresh, size: 16, color: Colors.blueAccent),
                        label: const Text('Refresh', style: TextStyle(color: Colors.blueAccent, fontSize: 13)),
                        style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        onPressed: () async {
                          setState(() => _isRefreshingWeather = true);
                          try {
                            await riskManager.refreshLiveWeather();
                          } finally {
                            if (mounted) setState(() => _isRefreshingWeather = false);
                          }
                        },
                      ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: isAvailable
                    ? Colors.blueAccent.withValues(alpha: 0.08)
                    : Colors.white.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isAvailable
                      ? Colors.blueAccent.withValues(alpha: 0.3)
                      : Colors.white12,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Location Row
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.place, color: Colors.redAccent, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              weather?.locationName != null && weather!.locationName!.isNotEmpty
                                  ? 'Location: ${weather.locationName}'
                                  : 'Device Location',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                              ),
                            ),
                            Text(
                              locationStr,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: isAvailable
                              ? Colors.green.withValues(alpha: 0.2)
                              : Colors.orange.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isAvailable ? Colors.greenAccent : Colors.orangeAccent,
                          ),
                        ),
                        child: Text(
                          isAvailable
                              ? 'HTTP 200 OK'
                              : (weatherService.lastError != null ? 'Error' : 'Pending'),
                          style: TextStyle(
                            color: isAvailable ? Colors.greenAccent : Colors.orangeAccent,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 18),

                  if (isAvailable && weather != null) ...[
                    // Weather Metrics Grid
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _weatherMetric(
                          icon: Icons.thermostat,
                          label: 'Temp',
                          value: weather.temperature != null
                              ? '${weather.temperature!.toStringAsFixed(1)} °C'
                              : '--',
                        ),
                        _weatherMetric(
                          icon: Icons.cloud_outlined,
                          label: 'Condition',
                          value: weather.description,
                        ),
                        _weatherMetric(
                          icon: Icons.category_outlined,
                          label: 'Category',
                          value: weather.category.name.toUpperCase(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _weatherMetric(
                          icon: Icons.visibility_outlined,
                          label: 'Visibility',
                          value: weather.visibilityMeters != null
                              ? '${(weather.visibilityMeters! / 1000).toStringAsFixed(1)} km'
                              : '--',
                        ),
                        _weatherMetric(
                          icon: Icons.water_drop_outlined,
                          label: 'Humidity',
                          value: weather.humidity != null ? '${weather.humidity}%' : '--',
                        ),
                        _weatherMetric(
                          icon: Icons.air,
                          label: 'Wind',
                          value: weather.windSpeedMps != null
                              ? '${weather.windSpeedMps!.toStringAsFixed(1)} m/s'
                              : '--',
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Last updated: ${weather.lastUpdated.hour.toString().padLeft(2, '0')}:${weather.lastUpdated.minute.toString().padLeft(2, '0')}:${weather.lastUpdated.second.toString().padLeft(2, '0')} · API active',
                      style: const TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ] else ...[
                    Text(
                      weatherService.lastError ??
                          'No weather data fetched yet. Tap Refresh to query OpenWeather API.',
                      style: TextStyle(
                        color: weatherService.lastError != null ? Colors.redAccent : Colors.white60,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _weatherMetric({required IconData icon, required String label, required String value}) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: Colors.blueAccent, size: 14),
              const SizedBox(width: 4),
              Text(label, style: const TextStyle(color: Colors.white54, fontSize: 11)),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

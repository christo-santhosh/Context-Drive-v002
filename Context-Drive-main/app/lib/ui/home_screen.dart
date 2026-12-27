import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:ultralytics_yolo/ultralytics_yolo.dart';

import '../models/detected_object.dart';
import '../models/detection_roi_config.dart';
import '../models/app_state.dart';
import '../models/context_vector.dart';
import '../models/road_hazard.dart';
import '../managers/risk_manager.dart';
import '../services/carla_demo_service.dart';
import '../services/carla_camera_stream_service.dart';
import '../services/road_hazard_detector_service.dart';
import 'debug_settings_sheet.dart';
import 'diagnostics_screen.dart';
import 'plan_trip_screen.dart';
import 'risk_dashboard_screen.dart';
import 'road_map_screen.dart';
import 'trip_history_screen.dart';
import 'widgets/road_hazard_painter.dart';

class _OverlayFrameState {
  final List<DetectedObject> carlaTraffic;
  final List<RoadHazardDetection> roadDetections;
  final String? diagnosticsBanner;
  final int revision;

  const _OverlayFrameState({
    this.carlaTraffic = const [],
    this.roadDetections = const [],
    this.diagnosticsBanner,
    this.revision = 0,
  });

  _OverlayFrameState copyWith({
    List<DetectedObject>? carlaTraffic,
    List<RoadHazardDetection>? roadDetections,
    String? diagnosticsBanner,
    int? revision,
  }) =>
      _OverlayFrameState(
        carlaTraffic: carlaTraffic ?? this.carlaTraffic,
        roadDetections: roadDetections ?? this.roadDetections,
        diagnosticsBanner: diagnosticsBanner ?? this.diagnosticsBanner,
        revision: revision ?? this.revision,
      );
}

enum PerceptionSource {
  phoneCamera,
  carlaVirtualCamera,
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    this.enableMapNetworkTiles = true,
  });

  final bool enableMapNetworkTiles;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final YOLOViewController _yoloController = YOLOViewController();
  final RoadHazardDetectorService _roadDetector = RoadHazardDetectorService();

  int _selectedTabIndex = 0;
  PerceptionSource _perceptionSource = PerceptionSource.phoneCamera;
  YOLO? _carlaYolo;
  bool _isCarlaYoloInitialized = false;
  bool _isProcessingCarlaFrame = false;
  bool _isDisposed = false;
  final ValueNotifier<_OverlayFrameState> _overlayNotifier =
      ValueNotifier<_OverlayFrameState>(const _OverlayFrameState());
  int? _lastProcessedSequence;
  String? _lastProcessedRunId;
  CarlaCameraStreamService? _streamService;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startAppFlow();
      try {
        _streamService = context.read<CarlaCameraStreamService>();
        _streamService?.addListener(_onCarlaStreamFrame);
        if (_streamService != null && !_streamService!.isRunning) {
          _streamService!.start();
        }
      } catch (_) {
        // Stream service optional in test harness
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      if (_perceptionSource == PerceptionSource.phoneCamera) {
        _yoloController.pause();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_perceptionSource == PerceptionSource.phoneCamera) {
        _yoloController.resume();
      }
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _streamService?.removeListener(_onCarlaStreamFrame);
    _overlayNotifier.dispose();
    _yoloController.dispose();
    unawaited(_carlaYolo?.dispose());
    _carlaYolo = null;
    _isCarlaYoloInitialized = false;
    unawaited(_roadDetector.dispose());
    super.dispose();
  }

  Future<void> _startAppFlow() async {
    final appState = context.read<AppStateModel>();
    if (appState.currentState == AppState.ready) return;
    appState.setState(AppState.starting);

    bool hasPermission = await _requestPermissions(appState);
    if (!hasPermission) return;

    appState.setState(AppState.initializingModel);
  }

  Future<bool> _requestPermissions(AppStateModel appState) async {
    appState.setState(AppState.requestingPermissions);
    final cameraStatus = await Permission.camera.request();
    if (!cameraStatus.isGranted) {
      if (mounted) appState.setState(AppState.cameraUnavailable, error: "Camera permission denied.");
      return false;
    }

    final locationStatus = await Permission.location.request();
    bool locationAvailable = locationStatus.isGranted;
    
    if (!locationAvailable) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Location permission denied. GPS speed unavailable. Using limited risk assessment.")),
        );
      }
    }
    
    if (mounted) {
      context.read<RiskManager>().start(locationAvailable: locationAvailable);
    }
    
    return true;
  }

  Widget _buildStateUI(AppStateModel state) {
    switch (state.currentState) {
      case AppState.starting:
      case AppState.requestingPermissions:
      case AppState.initializingCamera:
        return const Center(child: CircularProgressIndicator());
      case AppState.cameraUnavailable:
      case AppState.locationUnavailable:
      case AppState.modelFailed:
      case AppState.error:
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              Text(state.errorMessage),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: () => _startAppFlow(),
                child: const Text("Retry"),
              )
            ],
          ),
        );
      case AppState.initializingModel:
        return Stack(
          children: [
            Offstage(
              offstage: true,
              child: _buildDashboard(context),
            ),
            Container(
              color: const Color(0xFF0A0A0A),
              child: const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: Colors.blueAccent),
                    SizedBox(height: 24),
                    Text(
                      "Preparing camera & model...",
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      case AppState.ready:
        return _buildDashboard(context);
    }
  }

  Widget _buildDashboard(BuildContext context) {
    bool isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;

    return Container(
      color: const Color(0xFF0A0A0A), // Deep black/slate background
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: isLandscape 
              ? _buildLandscapeLayout(context)
              : _buildPortraitLayout(context),
        ),
      ),
    );
  }

  Widget _buildPortraitLayout(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSpeedDashboard(isLandscape: false),
        const SizedBox(height: 8),
        Expanded(
          child: _buildCameraFeed(),
        ),
        const SizedBox(height: 8),
        _buildRiskStatusRing(isLandscape: false),
      ],
    );
  }

  Widget _buildLandscapeLayout(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Left column (Speed + Alerts with integrated Telemetry)
        Expanded(
          flex: 5,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildSpeedDashboard(isLandscape: true),
              const SizedBox(height: 6),
              Expanded(
                child: SingleChildScrollView(
                  child: _buildRiskStatusRing(isLandscape: true),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        // Right column (Full unobstructed Camera Feed)
        Expanded(
          flex: 6,
          child: _buildCameraFeed(),
        ),
      ],
    );
  }

  void _onCarlaStreamFrame() {
    if (_isDisposed ||
        !mounted ||
        _perceptionSource != PerceptionSource.carlaVirtualCamera) {
      return;
    }
    final streamService = _streamService ?? context.read<CarlaCameraStreamService>();
    final frame = streamService.latestFrame;
    if (frame == null || frame.isStale) {
      context.read<RiskManager>().markVisualInputStale();
      return;
    }
    if (frame.scenarioRunId == _lastProcessedRunId &&
        frame.sequenceNumber == _lastProcessedSequence) {
      return;
    }
    final riskManager = context.read<RiskManager>();
    if (!riskManager.inferenceScheduler.shouldRunTrafficInference(
      trafficBusy: _isProcessingCarlaFrame,
    )) {
      return;
    }

    streamService.markLatestFrameConsumed();
    _lastProcessedRunId = frame.scenarioRunId;
    _lastProcessedSequence = frame.sequenceNumber;
    _isProcessingCarlaFrame = true;
    final frameMeta = FrameMetadata(
      sequenceNumber: frame.sequenceNumber,
      capturedAt: frame.receivedAt,
      sourceGeneration: riskManager.perceptionCoordinator.sourceGeneration,
      sourceName: 'carla',
      simulationFrame: frame.simulationFrame,
      simulationTime: frame.simulationTime,
    );
    _runCarlaYoloInference(frame, frameMeta);
  }

  Future<void> _runCarlaYoloInference(
    CarlaVideoFrame frame,
    FrameMetadata frameMeta,
  ) async {
    try {
      if (_isDisposed) return;
      if (_carlaYolo == null || !_isCarlaYoloInitialized) {
        _carlaYolo = YOLO(modelPath: 'yolo26n', task: YOLOTask.detect);
        await _carlaYolo!.loadModel();
        if (_isDisposed) return;
        _isCarlaYoloInitialized = true;
      }
      final sw = Stopwatch()..start();
      // yolo26n_w8a32.tflite is exported with end2end=false ([1, 84, 8400]); use
      // standard 0.45 NMS IoU instead of the 0.70 plugin default so overlapping
      // proposals on the same vehicle do not produce duplicate tracks.
      final results = await _carlaYolo!.predict(
        frame.imageBytes,
        confidenceThreshold: 0.25,
        iouThreshold: 0.45,
      );
      sw.stop();
      if (_isDisposed || !mounted) return;

      final rawDetections = results['detections'] as List<dynamic>? ?? [];
      final mapped = <DetectedObject>[];
      final roiCfg = _roadDetector.roiConfig;
      for (final item in rawDetections) {
        if (item is Map) {
          final yoloRes = YOLOResult.fromMap(item);
          final type = DetectionLabelNormalizer.classify(yoloRes.className);
          if (type == RoadObjectType.roadVehicle ||
              type == RoadObjectType.vulnerableRoadUser) {
            final box = DetectionSanitizer.sanitizeTrafficBox(
              yoloRes.normalizedBox,
              type: type,
              confidence: yoloRes.confidence,
              config: roiCfg,
            );
            if (box == null) continue;
            mapped.add(DetectedObject(
              label: yoloRes.className,
              confidence: yoloRes.confidence,
              boundingBox: box,
              type: type,
            ));
          }
        }
      }
      final evalNow = DateTime.now();
      final frameAge = evalNow.difference(frame.receivedAt);
      if (!_isDisposed &&
          mounted &&
          _perceptionSource == PerceptionSource.carlaVirtualCamera &&
          !frame.isStaleAt(evalNow)) {
        final riskManager = context.read<RiskManager>();
        final trafficMs =
            (results['inferenceMs'] as num?)?.toInt() ?? sw.elapsedMilliseconds;
        riskManager.inferenceScheduler.recordTrafficInference(
          durationMs: trafficMs,
          delegate: results['accelerator']?.toString(),
          now: evalNow,
        );
        riskManager.demoReplaySync.onVideoFrame(frame);
        riskManager.updateDetections(
          mapped,
          frameMeta: frameMeta,
          observationTime: frame.receivedAt,
          sourceFrame: frame.simulationFrame,
          sequenceNumber: frame.sequenceNumber,
          simulationTime: frame.simulationTime,
          frameAge: frameAge,
        );
        if (riskManager.inferenceScheduler.shouldRunRoadInferenceNext(
          roadBusy: _roadDetector.isBusy,
          now: evalNow,
        )) {
          unawaited(_scheduleRoadHazardInference(
            frame.imageBytes,
            frameMeta: frameMeta,
            expectedSource: PerceptionSource.carlaVirtualCamera,
          ));
        }

        final smoothed = riskManager.currentTracks
            .where((track) =>
                (track.type == RoadObjectType.roadVehicle ||
                    track.type == RoadObjectType.vulnerableRoadUser) &&
                track.framesMissed == 0)
            .map((track) => DetectedObject(
                  label: track.label,
                  confidence: track.confidence,
                  boundingBox: track.smoothedBox,
                  type: track.type,
                ))
            .toList(growable: false);

        final sched = riskManager.inferenceScheduler;
        final banner =
            'T ${trafficMs}ms | R ${sched.lastRoadLatencyMs}ms | age ${frameAge.inMilliseconds}ms';
        _overlayNotifier.value = _overlayNotifier.value.copyWith(
          carlaTraffic: smoothed,
          diagnosticsBanner: banner,
          revision: _overlayNotifier.value.revision + 1,
        );
      }
    } catch (e) {
      debugPrint('CARLA YOLO inference error: $e');
    } finally {
      _isProcessingCarlaFrame = false;
      if (!_isDisposed &&
          mounted &&
          _perceptionSource == PerceptionSource.carlaVirtualCamera) {
        _onCarlaStreamFrame();
      }
    }
  }

  Future<void> _scheduleRoadHazardInference(
    Uint8List jpegBytes, {
    required FrameMetadata frameMeta,
    required PerceptionSource expectedSource,
  }) async {
    final res = await _roadDetector.detectFromJpeg(
      jpegBytes,
      observationTime: frameMeta.capturedAt,
    );
    if (_isDisposed || !mounted || _perceptionSource != expectedSource) return;
    final riskManager = context.read<RiskManager>();
    riskManager.setRoadModelAvailable(_roadDetector.isLoaded);
    if (!_roadDetector.isLoaded) return;

    riskManager.updateRoadHazardDetections(
      res.detections,
      frameMeta: frameMeta,
      inferenceDurationMs: res.durationMs,
      delegate: res.delegate,
    );
    _overlayNotifier.value = _overlayNotifier.value.copyWith(
      roadDetections: res.detections,
      revision: _overlayNotifier.value.revision + 1,
    );
  }

  Future<void> _togglePerceptionSource() async {
    if (_perceptionSource == PerceptionSource.phoneCamera) {
      await _switchToCarlaCamera();
    } else {
      await _switchToPhoneCamera();
    }
  }

  Future<void> _switchToCarlaCamera() async {
    final riskManager = context.read<RiskManager>();
    final stream = context.read<CarlaCameraStreamService>();

    riskManager.inferenceScheduler.applyProfile(InferenceScheduleProfile.carlaDemo);
    riskManager.resetTracking();
    _overlayNotifier.value = const _OverlayFrameState();
    setState(() {
      _perceptionSource = PerceptionSource.carlaVirtualCamera;
      _lastProcessedSequence = null;
      _lastProcessedRunId = null;
      _isProcessingCarlaFrame = false;
    });
    try {
      await _yoloController.pause();
    } catch (e) {
      debugPrint('Error pausing YOLO controller: $e');
    }

    if (!stream.isRunning) {
      await stream.start();
    }

    if (!_isDisposed && (_carlaYolo == null || !_isCarlaYoloInitialized)) {
      try {
        _carlaYolo = YOLO(modelPath: 'yolo26n', task: YOLOTask.detect);
        await _carlaYolo!.loadModel();
        if (!_isDisposed) _isCarlaYoloInitialized = true;
      } catch (e) {
        debugPrint('Error loading standalone YOLO model: $e');
      }
    }
  }

  Future<void> _switchToPhoneCamera() async {
    final riskManager = context.read<RiskManager>();
    riskManager.inferenceScheduler.applyProfile(InferenceScheduleProfile.physical);
    riskManager.resetTracking();
    _overlayNotifier.value = const _OverlayFrameState();
    setState(() {
      _perceptionSource = PerceptionSource.phoneCamera;
      _lastProcessedSequence = null;
      _lastProcessedRunId = null;
      _isProcessingCarlaFrame = false;
    });
    try {
      await _yoloController.resume();
    } catch (e) {
      debugPrint('Error resuming YOLO controller: $e');
    }
  }

  Widget _buildCameraFeed() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white12, width: 1.2),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(19),
        child: Stack(
          fit: StackFit.expand,
          children: [
          Offstage(
            offstage: _perceptionSource != PerceptionSource.phoneCamera,
            child: _buildPhysicalCameraFeed(),
          ),
          if (_perceptionSource == PerceptionSource.phoneCamera)
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: ValueListenableBuilder<_OverlayFrameState>(
                    valueListenable: _overlayNotifier,
                    builder: (context, overlay, _) =>
                        Selector<RiskManager, OverlayMode>(
                      selector: (_, rm) => rm.overlayMode,
                      builder: (context, mode, _) {
                        final rm = context.read<RiskManager>();
                        return CustomPaint(
                          painter: RoadHazardOverlayPainter(
                            trafficDetections: const [],
                            trackedObjects: rm.currentTracks
                                .where((t) => t.framesMissed == 0)
                                .toList(growable: false),
                            roadDetections: overlay.roadDetections,
                            trackedRoadHazards: rm.currentRoadTracks,
                            sourceSize: Size.zero,
                            roadRoiBottomFraction: _roadDetector.roiBottomFraction,
                            roadBonnetExcludeFraction:
                                _roadDetector.roiConfig.bonnetBottomExcludeFraction,
                            roadHorizontalMarginFraction:
                                _roadDetector.roiConfig.roadHorizontalMarginFraction,
                            overlayMode: mode,
                            diagnosticsBanner: overlay.diagnosticsBanner,
                            revision: overlay.revision,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          if (_perceptionSource == PerceptionSource.carlaVirtualCamera)
            _buildCarlaVirtualCameraFeed(),
          Positioned(
            top: 10,
            right: 10,
            child: Selector<RiskManager, OverlayMode>(
              selector: (_, rm) => rm.overlayMode,
              builder: (context, mode, _) {
                final isDiag = mode == OverlayMode.diagnostics;
                return Tooltip(
                  message: isDiag
                      ? 'Diagnostics Overlay: shows track IDs, confidence & ROI guides (Tap for Driver view)'
                      : 'Driver Overlay: clean hazard boxes only (Tap for Diagnostics view)',
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () {
                        context.read<RiskManager>().overlayMode =
                            isDiag ? OverlayMode.driver : OverlayMode.diagnostics;
                      },
                      child: Container(
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: isDiag
                              ? Colors.cyanAccent.withValues(alpha: 0.18)
                              : Colors.black.withValues(alpha: 0.62),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: isDiag ? Colors.cyanAccent : Colors.white24,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isDiag
                                  ? Icons.tune_rounded
                                  : Icons.visibility_outlined,
                              size: 13,
                              color: isDiag ? Colors.cyanAccent : Colors.white70,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              isDiag ? 'DIAG' : 'DRIVER',
                              style: TextStyle(
                                color: isDiag ? Colors.cyanAccent : Colors.white,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          ],
        ),
      ),
    );
  }

  Widget _buildPhysicalCameraFeed() {
    return YOLOView(
      modelPath: 'yolo26n',
      task: YOLOTask.detect,
      controller: _yoloController,
      confidenceThreshold: 0.25,
      iouThreshold: 0.45,
      streamingConfig: const YOLOStreamingConfig(
        includeOriginalImage: true,
        maxFPS: 15,
      ),
      onModelLoad: (path, task) {
        if (mounted) {
          context.read<AppStateModel>().setState(AppState.ready);
        }
      },
      onModelError: (error, path, task) {
        if (mounted) {
          context.read<AppStateModel>().setState(
            AppState.modelFailed,
            error: "Failed to load model: $error",
          );
        }
      },
      onStreamingData: (data) {
        if (_isDisposed || !mounted || _perceptionSource != PerceptionSource.phoneCamera) {
          return;
        }
        final now = DateTime.now();
        final rawList = data['detections'] as List<dynamic>? ?? const [];
        final mappedDetections = <DetectedObject>[];
        final roiCfg = _roadDetector.roiConfig;
        for (final item in rawList) {
          if (item is! Map) continue;
          final r = YOLOResult.fromMap(item);
          final type = DetectionLabelNormalizer.classify(r.className);
          if (type == RoadObjectType.roadVehicle ||
              type == RoadObjectType.vulnerableRoadUser) {
            final box = DetectionSanitizer.sanitizeTrafficBox(
              r.normalizedBox,
              type: type,
              confidence: r.confidence,
              config: roiCfg,
            );
            if (box == null) continue;
            mappedDetections.add(DetectedObject(
              label: r.className,
              confidence: r.confidence,
              boundingBox: box,
              type: type,
            ));
          }
        }
        final riskManager = context.read<RiskManager>();
        final frameMeta =
            riskManager.perceptionCoordinator.nextPhoneFrame(capturedAt: now);
        final procMs = (data['processingTimeMs'] as num?)?.toInt() ?? 0;
        if (procMs > 0) {
          riskManager.inferenceScheduler.recordTrafficInference(
            durationMs: procMs,
            now: now,
          );
        }
        riskManager.updateDetections(
          mappedDetections,
          frameMeta: frameMeta,
          observationTime: now,
        );

        final origBytes = data['originalImage'];
        if (origBytes is Uint8List &&
            origBytes.isNotEmpty &&
            riskManager.inferenceScheduler.shouldRunRoadInferenceNext(
              roadBusy: _roadDetector.isBusy,
              now: now,
            )) {
          unawaited(_scheduleRoadHazardInference(
            origBytes,
            frameMeta: frameMeta,
            expectedSource: PerceptionSource.phoneCamera,
          ));
        }
        _overlayNotifier.value = _overlayNotifier.value.copyWith(
          revision: _overlayNotifier.value.revision + 1,
        );
      },
    );
  }

  /// Deprecated helper retained only if referenced elsewhere; live camera and
  /// CARLA paths now use [DetectionSanitizer.sanitizeTrafficBox].
  // ignore: unused_element
  Rect? _validNormalizedBox(Rect box) => DetectionSanitizer.sanitizeTrafficBox(
        box,
        type: RoadObjectType.roadVehicle,
        confidence: 1.0,
        config: _roadDetector.roiConfig,
      );

  Widget _buildCarlaVirtualCameraFeed() {
    return Selector<CarlaCameraStreamService,
        ({CarlaVideoFrame? frame, CarlaStreamStatus status, int port})>(
      selector: (_, s) => (frame: s.latestFrame, status: s.status, port: s.port),
      shouldRebuild: (prev, next) =>
          prev.status != next.status ||
          prev.frame?.sequenceNumber != next.frame?.sequenceNumber ||
          prev.frame?.sourceGeneration != next.frame?.sourceGeneration,
      builder: (context, streamState, _) {
        final frame = streamState.frame;
        final status = streamState.status;

        if (frame == null) {
          return Container(
            color: const Color(0xFF10141A),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      status == CarlaStreamStatus.listening
                          ? Icons.cable
                          : Icons.videocam_off,
                      size: 44,
                      color: Colors.blueAccent,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      status == CarlaStreamStatus.listening
                          ? 'WAITING FOR VIRTUAL CAMERA STREAM'
                          : 'VIRTUAL CAMERA DISCONNECTED',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Listening on port ${streamState.port}\nadb forward tcp:${streamState.port} tcp:${streamState.port}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: 11,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return Container(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              RepaintBoundary(
                child: Image.memory(
                  frame.imageBytes,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                ),
              ),
              Positioned.fill(
                child: IgnorePointer(
                  child: RepaintBoundary(
                    child: ValueListenableBuilder<_OverlayFrameState>(
                      valueListenable: _overlayNotifier,
                      builder: (context, overlay, _) =>
                          Selector<RiskManager, OverlayMode>(
                        selector: (_, rm) => rm.overlayMode,
                        builder: (context, mode, _) {
                          final rm = context.read<RiskManager>();
                          final showBoxes =
                              status == CarlaStreamStatus.connected && !frame.isStale;
                          return CustomPaint(
                            painter: RoadHazardOverlayPainter(
                              trafficDetections:
                                  showBoxes ? overlay.carlaTraffic : const [],
                              trackedObjects: showBoxes
                                  ? rm.currentTracks
                                      .where((t) => t.framesMissed == 0)
                                      .toList(growable: false)
                                  : const [],
                              roadDetections:
                                  showBoxes ? overlay.roadDetections : const [],
                              trackedRoadHazards:
                                  showBoxes ? rm.currentRoadTracks : const [],
                              sourceSize: Size(
                                frame.width.toDouble(),
                                frame.height.toDouble(),
                              ),
                              roadRoiBottomFraction: _roadDetector.roiBottomFraction,
                              roadBonnetExcludeFraction:
                                  _roadDetector.roiConfig.bonnetBottomExcludeFraction,
                              roadHorizontalMarginFraction:
                                  _roadDetector.roiConfig.roadHorizontalMarginFraction,
                              overlayMode: mode,
                              diagnosticsBanner: overlay.diagnosticsBanner,
                              revision: overlay.revision,
                              fit: BoxFit.contain,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0D121A),
        elevation: 0,
        title: const Text(
          'ContextDrive',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, letterSpacing: -0.2),
        ),
        titleSpacing: 14,
        actions: [
          // ── Perception Source Selector ──
          Tooltip(
            message: _perceptionSource == PerceptionSource.phoneCamera
                ? 'Perception: Phone Camera (Tap to switch to Virtual Stream)'
                : 'Perception: Virtual Camera (Tap to switch to Phone)',
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: _togglePerceptionSource,
                borderRadius: BorderRadius.circular(18),
                child: Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: _perceptionSource == PerceptionSource.phoneCamera
                        ? const Color(0xFF1A202C)
                        : Colors.cyanAccent.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: _perceptionSource == PerceptionSource.phoneCamera
                          ? Colors.white24
                          : Colors.cyanAccent,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _perceptionSource == PerceptionSource.phoneCamera
                            ? Icons.camera_alt_outlined
                            : Icons.videocam,
                        size: 14,
                        color: _perceptionSource == PerceptionSource.phoneCamera
                            ? Colors.white70
                            : Colors.cyanAccent,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        _perceptionSource == PerceptionSource.phoneCamera ? 'PHONE' : 'VIRTUAL',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: _perceptionSource == PerceptionSource.phoneCamera
                              ? Colors.white
                              : Colors.cyanAccent,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Consumer2<CarlaDemoService, CarlaCameraStreamService>(
            builder: (context, carla, camStream, _) {
              final hasLiveVideoStream =
                  _perceptionSource == PerceptionSource.carlaVirtualCamera &&
                      camStream.status == CarlaStreamStatus.connected &&
                      camStream.latestFrame != null &&
                      !camStream.latestFrame!.isStale;
              Color badgeBg;
              Color badgeBorder;
              Color badgeText;
              IconData badgeIcon;
              String badgeLabel;

              if (!carla.isRunning) {
                if (hasLiveVideoStream) {
                  badgeBg = Colors.cyanAccent.withValues(alpha: 0.16);
                  badgeBorder = Colors.cyanAccent;
                  badgeText = Colors.cyanAccent;
                  badgeIcon = Icons.videocam;
                  badgeLabel = 'VIRTUAL';
                } else {
                  badgeBg = const Color(0xFF1A202C);
                  badgeBorder = Colors.white24;
                  badgeText = Colors.white70;
                  badgeIcon = Icons.directions_car_outlined;
                  badgeLabel = 'PHYSICAL';
                }
              } else {
                switch (carla.connectionStatus) {
                  case CarlaConnectionStatus.active:
                    badgeBg = Colors.blueAccent.withValues(alpha: 0.22);
                    badgeBorder = Colors.blueAccent;
                    badgeText = Colors.lightBlueAccent;
                    badgeIcon = Icons.cloud_done;
                    badgeLabel = 'VIRTUAL (${carla.packetsReceived})';
                    break;
                  case CarlaConnectionStatus.paused:
                    badgeBg = Colors.amber.withValues(alpha: 0.2);
                    badgeBorder = Colors.amber;
                    badgeText = Colors.amberAccent;
                    badgeIcon = Icons.pause_circle_outline;
                    badgeLabel = hasLiveVideoStream ? 'VIRTUAL VIDEO' : 'VIRTUAL PAUSED';
                    break;
                  case CarlaConnectionStatus.disconnected:
                    badgeBg = (hasLiveVideoStream ? Colors.amber : Colors.redAccent).withValues(alpha: 0.2);
                    badgeBorder = hasLiveVideoStream ? Colors.amber : Colors.redAccent;
                    badgeText = hasLiveVideoStream ? Colors.amberAccent : Colors.redAccent;
                    badgeIcon = hasLiveVideoStream ? Icons.videocam : Icons.cloud_off;
                    badgeLabel = hasLiveVideoStream ? 'VIRTUAL VIDEO' : 'VIRTUAL OFFLINE';
                    break;
                  case CarlaConnectionStatus.listening:
                    badgeBg = (hasLiveVideoStream ? Colors.cyanAccent : Colors.white).withValues(alpha: hasLiveVideoStream ? 0.16 : 0.08);
                    badgeBorder = hasLiveVideoStream ? Colors.cyanAccent : Colors.white30;
                    badgeText = hasLiveVideoStream ? Colors.cyanAccent : Colors.white70;
                    badgeIcon = hasLiveVideoStream ? Icons.videocam : Icons.hourglass_empty;
                    badgeLabel = hasLiveVideoStream ? 'VIRTUAL VIDEO' : 'VIRTUAL WAIT';
                    break;
                  case CarlaConnectionStatus.idle:
                    badgeBg = const Color(0xFF1A202C);
                    badgeBorder = Colors.white24;
                    badgeText = Colors.white60;
                    badgeIcon = Icons.cloud_off;
                    badgeLabel = 'VIRTUAL IDLE';
                    break;
                }
              }

              return Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: () {
                    if (carla.isRunning) {
                      carla.stop();
                    } else {
                      carla.start();
                    }
                  },
                  borderRadius: BorderRadius.circular(18),
                  child: Container(
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: badgeBorder),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(badgeIcon, size: 14, color: badgeText),
                        const SizedBox(width: 5),
                        Text(
                          badgeLabel,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: badgeText,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
          const SizedBox(width: 6),
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: const Color(0xFF1A202C),
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white12),
            ),
            child: IconButton(
              padding: EdgeInsets.zero,
              iconSize: 18,
              tooltip: 'Settings',
              icon: const Icon(Icons.tune_rounded, color: Colors.white70),
              onPressed: () {
                showModalBottomSheet(
                  context: context,
                  backgroundColor: Colors.transparent,
                  isScrollControlled: true,
                  builder: (context) => const DebugSettingsSheet(),
                );
              },
            ),
          ),
          const SizedBox(width: 6),
          Container(
            width: 34,
            height: 34,
            margin: const EdgeInsets.only(right: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF1A202C),
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white12),
            ),
            child: IconButton(
              padding: EdgeInsets.zero,
              iconSize: 18,
              tooltip: 'Recent risk alerts',
              icon: const Icon(Icons.history_rounded, color: Colors.white70),
              onPressed: _showRecentAlerts,
            ),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: _selectedTabIndex != 0,
            child: Consumer<AppStateModel>(
              builder: (context, appState, _) => _buildStateUI(appState),
            ),
          ),
          if (_selectedTabIndex == 1)
            PlanTripScreen(
              enableNetworkTiles: widget.enableMapNetworkTiles,
              onStartDrive: () => setState(() => _selectedTabIndex = 0),
            ),
          if (_selectedTabIndex == 2) const RiskDashboardScreen(),
          if (_selectedTabIndex == 3)
            RoadMapScreen(enableNetworkTiles: widget.enableMapNetworkTiles),
          if (_selectedTabIndex == 4) const TripHistoryScreen(),
          if (_selectedTabIndex == 5) const DiagnosticsScreen(),
        ],
      ),
      bottomNavigationBar: Container(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: Colors.white12, width: 0.8)),
        ),
        child: BottomNavigationBar(
          currentIndex: _selectedTabIndex,
          onTap: (idx) => setState(() => _selectedTabIndex = idx),
          type: BottomNavigationBarType.fixed,
          backgroundColor: const Color(0xFF0D121A),
          selectedItemColor: Colors.cyanAccent,
          unselectedItemColor: Colors.white54,
          selectedFontSize: 9.8,
          unselectedFontSize: 9.0,
          items: const [
            BottomNavigationBarItem(
              icon: Icon(Icons.videocam_outlined),
              activeIcon: Icon(Icons.videocam),
              label: 'Live',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.alt_route_outlined),
              activeIcon: Icon(Icons.alt_route),
              label: 'Plan Trip',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.analytics_outlined),
              activeIcon: Icon(Icons.analytics),
              label: 'Dashboard',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.map_outlined),
              activeIcon: Icon(Icons.map),
              label: 'Road Map',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.history),
              label: 'History',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.speed_outlined),
              activeIcon: Icon(Icons.speed),
              label: 'Diagnostics',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSpeedDashboard({required bool isLandscape}) {
    return Consumer<RiskManager>(
      builder: (context, riskManager, child) {
        final speed = riskManager.contextVector.currentSpeed;
        final ctx = riskManager.contextVector;
        final liveWeather = riskManager.liveWeather;

        // Dedicated Weather indicator (strictly meteorological, NEVER shows Time/Night)
        String weatherStr;
        IconData weatherIcon;
        if (ctx.isRaining) {
          weatherStr = ctx.weatherCategory == WeatherCategory.heavyRain ? "Heavy Rain" : "Raining";
          weatherIcon = ctx.weatherCategory == WeatherCategory.heavyRain ? Icons.thunderstorm : Icons.water_drop;
        } else if (ctx.weatherCategory == WeatherCategory.fog) {
          weatherStr = "Fog";
          weatherIcon = Icons.cloud;
        } else if (liveWeather != null && liveWeather.isAvailable) {
          final desc = liveWeather.description.toLowerCase();
          if (desc.contains('cloud') || desc.contains('overcast')) {
            weatherStr = "Cloudy";
            weatherIcon = Icons.cloud_outlined;
          } else if (desc.contains('clear')) {
            weatherStr = "Clear";
            weatherIcon = Icons.wb_sunny_outlined;
          } else if (desc.contains('rain') || desc.contains('drizzle')) {
            weatherStr = "Rain";
            weatherIcon = Icons.water_drop_outlined;
          } else if (desc.contains('fog') || desc.contains('mist') || desc.contains('haze')) {
            weatherStr = "Hazy";
            weatherIcon = Icons.cloud_outlined;
          } else {
            weatherStr = liveWeather.description.length > 8
                ? liveWeather.description.substring(0, 8)
                : liveWeather.description;
            weatherIcon = Icons.cloud_outlined;
          }
        } else if (ctx.weatherCategory == WeatherCategory.clear) {
          weatherStr = "Clear";
          weatherIcon = Icons.wb_sunny_outlined;
        } else {
          weatherStr = "Weather N/A";
          weatherIcon = Icons.cloud_off_outlined;
        }

        // Dedicated Time indicator (Day vs Night vs Dawn/Dusk)
        String timeStr;
        IconData timeIcon;
        switch (ctx.daylightCondition) {
          case DaylightCondition.night:
            timeStr = 'Night';
            timeIcon = Icons.nightlight_round;
            break;
          case DaylightCondition.day:
            timeStr = 'Day';
            timeIcon = Icons.brightness_high;
            break;
          case DaylightCondition.dawnDusk:
            timeStr = 'Dawn/Dusk';
            timeIcon = Icons.wb_twilight;
            break;
          case DaylightCondition.unknown:
            timeStr = ctx.isNight ? 'Night' : 'Day';
            timeIcon = ctx.isNight ? Icons.nightlight_round : Icons.brightness_high;
            break;
        }

        return Container(
          height: isLandscape ? 50 : 58,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF18202D), Color(0xFF10151E)],
            ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(
            children: [
              Text(
                speed != null ? speed.toStringAsFixed(0) : "--",
                style: TextStyle(
                  color: Colors.white,
                  fontSize: isLandscape ? 26 : 32,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -1,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 4),
              Text(
                "KM/H",
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.5),
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _buildGlassPill(
                          icon: weatherIcon,
                          text: weatherStr,
                          isLandscape: isLandscape,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _buildGlassPill(
                          icon: timeIcon,
                          text: timeStr,
                          isLandscape: isLandscape,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    _buildVoiceControl(riskManager, isLandscape),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildGlassPill({required IconData icon, required String text, required bool isLandscape}) {
    return Container(
      height: isLandscape ? 28 : 32,
      padding: EdgeInsets.symmetric(horizontal: isLandscape ? 8 : 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E2634),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: Colors.cyanAccent, size: isLandscape ? 13 : 14),
          const SizedBox(width: 5),
          Text(
            text,
            style: TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
              fontSize: isLandscape ? 10.5 : 11.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVoiceControl(RiskManager riskManager, bool isLandscape) {
    final enabled = riskManager.voiceAlertsEnabled;
    final btnSize = isLandscape ? 30.0 : 34.0;
    return Tooltip(
      message: enabled ? 'Voice alerts on' : 'Voice alerts off',
      child: Container(
        width: btnSize,
        height: btnSize,
        decoration: BoxDecoration(
          color: enabled
              ? Colors.cyanAccent.withValues(alpha: 0.16)
              : const Color(0xFF1E2634),
          shape: BoxShape.circle,
          border: Border.all(
            color: enabled ? Colors.cyanAccent.withValues(alpha: 0.7) : Colors.white12,
          ),
        ),
        child: IconButton(
          padding: EdgeInsets.zero,
          iconSize: isLandscape ? 16 : 18,
          onPressed: () => riskManager.setVoiceAlertsEnabled(!enabled),
          icon: Icon(
            enabled ? Icons.volume_up_rounded : Icons.volume_off_rounded,
            color: enabled ? Colors.cyanAccent : Colors.white54,
            size: isLandscape ? 18 : 22,
          ),
        ),
      ),
    );
  }

  void _showRecentAlerts() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF161618),
      showDragHandle: true,
      builder: (sheetContext) {
        final riskManager = sheetContext.read<RiskManager>();
        final alerts = riskManager.recentAlerts;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: alerts.isEmpty
                ? const SizedBox(
                    height: 180,
                    child: Center(
                      child: Text(
                        'No elevated-risk events in this session',
                        style: TextStyle(color: Colors.white70),
                      ),
                    ),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Recent risk alerts',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 20,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              riskManager.clearRecentAlerts();
                              Navigator.of(sheetContext).pop();
                            },
                            child: const Text('Clear'),
                          ),
                        ],
                      ),
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: alerts.length,
                          separatorBuilder: (_, _) =>
                              const Divider(color: Colors.white12),
                          itemBuilder: (context, index) {
                            final event = alerts[index];
                            return ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                _riskIcon(event.level),
                                color: _riskColor(event.level),
                              ),
                              title: Text(
                                event.reason,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              subtitle: Text(
                                '${_formatTime(event.timestamp)} Â· ${event.recommendation}',
                                style: const TextStyle(color: Colors.white70),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
          ),
        );
      },
    );
  }

  Widget _buildRiskStatusRing({required bool isLandscape}) {
    return RepaintBoundary(
      child: Selector<
          RiskManager,
          ({
            RiskAssessment assessment,
            bool voiceEnabled,
            double roadScore,
            bool hasSpeed,
            bool closing,
          })>(
        selector: (_, rm) => (
          assessment: rm.currentAssessment,
          voiceEnabled: rm.voiceAlertsEnabled,
          roadScore: rm.currentAssessment.roadSafetyScore,
          hasSpeed: rm.contextVector.currentSpeed != null,
          closing: rm.contextVector.isClosingIn,
        ),
        shouldRebuild: (prev, next) =>
            prev.voiceEnabled != next.voiceEnabled ||
            prev.roadScore != next.roadScore ||
            prev.hasSpeed != next.hasSpeed ||
            prev.closing != next.closing ||
            prev.assessment.level != next.assessment.level ||
            prev.assessment.whatHappened != next.assessment.whatHappened ||
            prev.assessment.recommendation != next.assessment.recommendation ||
            prev.assessment.isStale != next.assessment.isStale ||
            prev.assessment.dataQualityStatus != next.assessment.dataQualityStatus ||
            prev.assessment.explanation?.title != next.assessment.explanation?.title ||
            (prev.assessment.explanation?.secondaryHazardLabels.join(',') ?? '') !=
                (next.assessment.explanation?.secondaryHazardLabels.join(',') ?? '') ||
            prev.assessment.advisories.length != next.assessment.advisories.length ||
            prev.assessment.contextModifiers.length != next.assessment.contextModifiers.length,
        builder: (context, state, child) {
          final riskManager = context.read<RiskManager>();
          final assessment = state.assessment;

          Color riskColor;
          switch (assessment.level) {
            case RiskLevel.critical:
              riskColor = Colors.deepPurpleAccent;
              break;
            case RiskLevel.high:
              riskColor = Colors.redAccent;
              break;
            case RiskLevel.moderate:
              riskColor = Colors.orangeAccent;
              break;
            case RiskLevel.low:
              riskColor = Colors.greenAccent;
              break;
          }

          final suppressStaleOrDisconnected = assessment.isStale ||
              assessment.primaryReason == 'CARLA telemetry unavailable' ||
              assessment.whatHappened
                  .toLowerCase()
                  .contains('telemetry is paused or disconnected');

          final displayHazardTitle = (!suppressStaleOrDisconnected &&
                  assessment.hasHazard &&
                  (assessment.explanation?.title.isNotEmpty ?? false))
              ? assessment.explanation!.title
              : null;

          final secondaryLabels = (!suppressStaleOrDisconnected &&
                  assessment.hasHazard)
              ? (assessment.explanation?.secondaryHazardLabels ?? const <String>[])
              : const <String>[];

          final displayMessage = suppressStaleOrDisconnected
              ? 'Road monitoring ready — awaiting live video or road inputs.'
              : (assessment.explanation?.visualMessage ?? assessment.whatHappened);

          final displayAction = suppressStaleOrDisconnected
              ? 'Stay alert and watch the road ahead.'
              : (assessment.explanation?.recommendedAction ?? assessment.recommendation);

          return Container(
            padding: EdgeInsets.symmetric(
              vertical: isLandscape ? 10 : 12,
              horizontal: isLandscape ? 12 : 14,
            ),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(const Color(0xFF141A24), riskColor, 0.24)!,
                  Color.lerp(const Color(0xFF0E131B), riskColor, 0.12)!,
                ],
              ),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: riskColor.withValues(alpha: assessment.hasHazard ? 0.85 : 0.45),
                width: assessment.hasHazard ? 1.5 : 1.1,
              ),
              boxShadow: [
                BoxShadow(
                  color: riskColor.withValues(
                    alpha: (assessment.level == RiskLevel.high ||
                            assessment.level == RiskLevel.critical)
                        ? 0.28
                        : 0.10,
                  ),
                  blurRadius: 14,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(5),
                      decoration: BoxDecoration(
                        color: riskColor.withValues(alpha: 0.20),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        _riskIcon(assessment.level),
                        color: riskColor,
                        size: isLandscape ? 16 : 18,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            _riskTitle(assessment.level),
                            style: TextStyle(
                              color: riskColor,
                              fontSize: isLandscape ? 13.5 : 15,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.6,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (displayHazardTitle != null)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: riskColor.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: riskColor.withValues(alpha: 0.5)),
                              ),
                              child: Text(
                                displayHazardTitle,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          for (final label in secondaryLabels)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: Colors.amberAccent.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: Colors.amberAccent.withValues(alpha: 0.7),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.warning_amber_rounded,
                                    size: 11,
                                    color: Colors.amberAccent,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    label,
                                    style: const TextStyle(
                                      color: Colors.amberAccent,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(
                      riskManager.voiceAlertsEnabled
                          ? Icons.volume_up_rounded
                          : Icons.volume_off_rounded,
                      color: riskManager.voiceAlertsEnabled ? Colors.white70 : Colors.white38,
                      size: 17,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  displayMessage,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  'Action: $displayAction',
                  style: TextStyle(
                    color: assessment.hasHazard ? Colors.amberAccent : Colors.white70,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          );
        },
    ),
    );
  }

  String _riskTitle(RiskLevel level) {
    switch (level) {
      case RiskLevel.critical:
        return 'CRITICAL HAZARD';
      case RiskLevel.high:
        return 'HIGH RISK';
      case RiskLevel.moderate:
        return 'CAUTION';
      case RiskLevel.low:
        return 'MONITORING';
    }
  }

  IconData _riskIcon(RiskLevel level) {
    switch (level) {
      case RiskLevel.critical:
        return Icons.crisis_alert_rounded;
      case RiskLevel.high:
        return Icons.warning_amber_rounded;
      case RiskLevel.moderate:
        return Icons.warning_rounded;
      case RiskLevel.low:
        return Icons.verified_user_outlined;
    }
  }

  Color _riskColor(RiskLevel level) {
    switch (level) {
      case RiskLevel.critical:
        return Colors.deepPurpleAccent;
      case RiskLevel.high:
        return Colors.redAccent;
      case RiskLevel.moderate:
        return Colors.orangeAccent;
      case RiskLevel.low:
        return Colors.greenAccent;
    }
  }

  String _formatTime(DateTime time) {
    final hour = time.hour.toString().padLeft(2, '0');
    final minute = time.minute.toString().padLeft(2, '0');
    final second = time.second.toString().padLeft(2, '0');
    return '$hour:$minute:$second';
  }
}

class BoundingBoxPainter extends CustomPainter {
  final List<DetectedObject> detections;
  final Size sourceSize;

  BoundingBoxPainter({required this.detections, required this.sourceSize});

  @override
  void paint(Canvas canvas, Size size) {
    if (detections.isEmpty || sourceSize.isEmpty) return;

    final boxPaint = Paint()
      ..color = const Color(0xFF00FF88)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;

    // Match Image.memory(fit: BoxFit.cover), including the centre crop. The
    // prior direct widget-size mapping did not account for this transform.
    final scale = math.max(size.width / sourceSize.width, size.height / sourceSize.height);
    final renderedWidth = sourceSize.width * scale;
    final renderedHeight = sourceSize.height * scale;
    final offsetX = (size.width - renderedWidth) / 2;
    final offsetY = (size.height - renderedHeight) / 2;

    for (final det in detections) {
      final rect = Rect.fromLTRB(
        offsetX + det.boundingBox.left * renderedWidth,
        offsetY + det.boundingBox.top * renderedHeight,
        offsetX + det.boundingBox.right * renderedWidth,
        offsetY + det.boundingBox.bottom * renderedHeight,
      );

      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(6));
      canvas.drawRRect(rrect, boxPaint);
    }
  }

  @override
  bool shouldRepaint(covariant BoundingBoxPainter oldDelegate) => true;
}



import 'risk_level.dart';

/// Structured, deterministic alert explanation built strictly from verified
/// tracking, TempoRisk, RoadGuard, motion, and environmental state.
///
/// Designed as the single source of truth so HUD visual messages and TTS audio
/// messages describe the same hazard and driver action without contradiction.
class AlertExplanation {
  final RiskLevel level;
  final String domain;
  final String hazardClass;
  final String title;
  final String direction;
  final String approachDescription;
  final Duration? trackedDuration;
  /// Detector confidence in [0, 1] kept strictly for diagnostic metadata.
  /// Must never be presented to the driver as collision probability.
  final double? detectionConfidence;
  final String visualMessage;
  final String audioMessage;
  final String? recommendedAction;
  final bool isPassive;
  /// Distinct simultaneous secondary hazard labels (e.g., `['Pothole']` when a
  /// vehicle closing in is the primary alert) so drivers see every active threat.
  final List<String> secondaryHazardLabels;

  const AlertExplanation({
    required this.level,
    required this.domain,
    required this.hazardClass,
    required this.title,
    this.direction = '',
    this.approachDescription = '',
    this.trackedDuration,
    this.detectionConfidence,
    required this.visualMessage,
    required this.audioMessage,
    this.recommendedAction,
    this.isPassive = false,
    this.secondaryHazardLabels = const [],
  });

  /// Returns a copy carrying additional simultaneous hazard labels in both the
  /// badge metadata and the visual/audio alert messages. Returns `this`
  /// unchanged when [labels] is empty.
  AlertExplanation withSecondaryHazards(List<String> labels) {
    if (labels.isEmpty) return this;
    final merged = <String>[...secondaryHazardLabels];
    final existingLower = <String>{
      hazardClass.toLowerCase(),
      title.toLowerCase(),
      ...merged.map((e) => e.toLowerCase()),
    };
    final added = <String>[];
    for (final raw in labels) {
      final clean = raw.trim();
      if (clean.isEmpty) continue;
      final lower = clean.toLowerCase();
      if (existingLower.contains(lower)) continue;
      // Skip if the primary title already mentions this exact hazard word.
      if (title.toLowerCase().contains(lower)) continue;
      existingLower.add(lower);
      merged.add(clean);
      added.add(clean);
    }
    if (added.isEmpty) return this;
    final suffix = added.join(', ');
    final nextVisual = visualMessage.contains('Also: $suffix')
        ? visualMessage
        : '$visualMessage Also: $suffix.';
    final nextAudio = (audioMessage.isEmpty || level == RiskLevel.low)
        ? audioMessage
        : (audioMessage.contains('Also: $suffix')
            ? audioMessage
            : '$audioMessage Also: $suffix ahead.');
    return AlertExplanation(
      level: level,
      domain: domain,
      hazardClass: hazardClass,
      title: title,
      direction: direction,
      approachDescription: approachDescription,
      trackedDuration: trackedDuration,
      detectionConfidence: detectionConfidence,
      visualMessage: nextVisual,
      audioMessage: nextAudio,
      recommendedAction: recommendedAction,
      isPassive: isPassive,
      secondaryHazardLabels: List.unmodifiable(merged),
    );
  }

  /// Factory for passive road-condition logging and dashboard use (never emits audio).
  factory AlertExplanation.passiveRoadCondition({
    required String sentenceCaseClass,
    String direction = '',
    Duration? trackedDuration,
    double? detectionConfidence,
  }) {
    return AlertExplanation(
      level: RiskLevel.low,
      domain: 'road',
      hazardClass: sentenceCaseClass,
      title: '$sentenceCaseClass Recorded',
      direction: direction,
      approachDescription: 'passive surface defect',
      trackedDuration: trackedDuration,
      detectionConfidence: detectionConfidence,
      visualMessage: '$sentenceCaseClass detected. Road condition recorded.',
      audioMessage: '',
      recommendedAction: null,
      isPassive: true,
    );
  }

  Map<String, dynamic> toMap() => {
        'level': level.name,
        'domain': domain,
        'hazardClass': hazardClass,
        'title': title,
        'direction': direction,
        'approachDescription': approachDescription,
        if (trackedDuration != null) 'trackedSeconds': trackedDuration!.inMilliseconds / 1000.0,
        if (detectionConfidence != null) 'detectionConfidence': detectionConfidence,
        'visualMessage': visualMessage,
        'audioMessage': audioMessage,
        if (recommendedAction != null) 'recommendedAction': recommendedAction,
        'isPassive': isPassive,
        if (secondaryHazardLabels.isNotEmpty)
          'secondaryHazardLabels': secondaryHazardLabels,
      };
}

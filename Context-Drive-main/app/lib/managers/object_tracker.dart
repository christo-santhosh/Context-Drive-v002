import 'dart:math';
import 'dart:ui';
import '../models/detected_object.dart';
import '../models/tracked_object.dart';

class ObjectTracker {
  int _nextTrackId = 1;
  final List<TrackedObject> _tracks = [];

  final double iouThreshold;
  final int maxMissedFrames;
  static const maxTrackAge = Duration(milliseconds: 900);

  ObjectTracker({
    this.iouThreshold = 0.3,
    this.maxMissedFrames = 3,
  });

  List<TrackedObject> get activeTracks => List.unmodifiable(_tracks);

  List<TrackedObject> updateTracks(
    List<DetectedObject> detections, {
    DateTime? observationTime,
  }) {
    final now = observationTime ?? DateTime.now();
    expireStale(now);

    // Suppress duplicate same-frame overlapping proposals (e.g., high NMS IoU)
    // while keeping the highest-confidence box per physical object.
    final deduped = _deduplicateDetections(detections);
    final matchedDetections = List.filled(deduped.length, false);
    final matchedTracks = List.filled(_tracks.length, false);

    // Score all plausible (track, detection) pairs and assign best global matches
    // first so older neighboring tracks cannot steal high-IoU matches.
    final candidates = <({int trackIdx, int detIdx, double score, int age})>[];
    for (int t = 0; t < _tracks.length; t++) {
      final track = _tracks[t];
      for (int i = 0; i < deduped.length; i++) {
        final det = deduped[i];
        if (det.type != track.type) continue;
        if (det.trackingGroup != track.trackingGroup) continue;

        final iou = _calculateIoU(track.smoothedBox, det.boundingBox);
        final isIoUMatch = iou > iouThreshold;
        final isApproachMatch =
            !isIoUMatch && _isPlausibleApproachMatch(track, det, iou);
        if (!isIoUMatch && !isApproachMatch) continue;

        candidates.add((
          trackIdx: t,
          detIdx: i,
          score: isIoUMatch ? iou + 1.0 : iou,
          age: track.visibleFrames,
        ));
      }
    }

    candidates.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      if (cmp != 0) return cmp;
      return b.age.compareTo(a.age);
    });

    for (final c in candidates) {
      if (matchedTracks[c.trackIdx] || matchedDetections[c.detIdx]) continue;
      _tracks[c.trackIdx].updateWithDetection(deduped[c.detIdx], now);
      matchedTracks[c.trackIdx] = true;
      matchedDetections[c.detIdx] = true;
    }

    for (int t = 0; t < _tracks.length; t++) {
      if (!matchedTracks[t]) {
        _tracks[t].framesMissed++;
      }
    }

    for (int i = 0; i < deduped.length; i++) {
      if (!matchedDetections[i]) {
        _tracks.add(TrackedObject(
          trackId: _nextTrackId++,
          type: deduped[i].type,
          label: deduped[i].label,
          trackingGroup: deduped[i].trackingGroup,
          smoothedBox: deduped[i].boundingBox,
          confidence: deduped[i].confidence,
          lastSeen: now,
        ));
      }
    }

    _tracks.removeWhere((t) => t.framesMissed >= maxMissedFrames);
    return _tracks;
  }

  List<DetectedObject> _deduplicateDetections(List<DetectedObject> raw) {
    if (raw.length <= 1) return raw;
    final sorted = List<DetectedObject>.from(raw)
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    final kept = <DetectedObject>[];
    for (final det in sorted) {
      final duplicate = kept.any(
        (k) =>
            k.type == det.type &&
            k.trackingGroup == det.trackingGroup &&
            _calculateIoU(k.boundingBox, det.boundingBox) > 0.50,
      );
      if (!duplicate) {
        kept.add(det);
      }
    }
    return kept;
  }

  /// Expires tracks by wall-clock age as well as missed inference frames.
  void expireStale(DateTime now) {
    _tracks.removeWhere((track) => now.difference(track.lastSeen) > maxTrackAge);
  }

  bool _isPlausibleApproachMatch(
    TrackedObject track,
    DetectedObject detection,
    double iou,
  ) {
    if (track.trackingGroup != detection.trackingGroup ||
        track.type != detection.type) {
      return false;
    }
    // Without normal IoU overlap, require same label and non-zero overlap
    // (or tight concentric containment) so adjacent lane vehicles never merge.
    if (track.label.toLowerCase() != detection.label.toLowerCase()) {
      return false;
    }
    if (iou < 0.05) {
      return false;
    }
    final oldArea = track.area;
    final newArea = detection.boundingBox.width * detection.boundingBox.height;
    if (oldArea <= 0 || newArea <= 0) return false;
    final ratio = newArea / oldArea;
    if (ratio < 0.35 || ratio > 4.0) return false;
    final dx = track.smoothedBox.center.dx - detection.boundingBox.center.dx;
    final dy = track.smoothedBox.center.dy - detection.boundingBox.center.dy;
    return dx * dx + dy * dy <= 0.0081; // centre movement <= 9% of frame
  }

  double _calculateIoU(Rect boxA, Rect boxB) {
    final xA = max(boxA.left, boxB.left);
    final yA = max(boxA.top, boxB.top);
    final xB = min(boxA.right, boxB.right);
    final yB = min(boxA.bottom, boxB.bottom);

    final intersectionArea = max(0.0, xB - xA) * max(0.0, yB - yA);
    final boxAArea = boxA.width * boxA.height;
    final boxBArea = boxB.width * boxB.height;
    final union = boxAArea + boxBArea - intersectionArea;
    if (union <= 0) return 0.0;
    return intersectionArea / union;
  }

  void reset() {
    _tracks.clear();
    _nextTrackId = 1;
  }
}

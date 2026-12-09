import 'dart:math' as math;

import '../../../core/time/rational_time.dart';

/// Configuration constants for manual playhead drag edge auto-scrolling.
class TimelineAutoScrollConfig {
  const TimelineAutoScrollConfig({
    this.maxEdgeZonePx = 64.0,
    this.edgeZoneViewportFraction = 0.20,
    this.minSpeedPxPerSec = 90.0,
    this.borderSpeedPxPerSec = 520.0,
    this.maxSpeedPxPerSec = 1600.0,
    this.maxOvershootMultiplier = 2.5,
  });

  /// Maximum width of the left/right edge activation zone in logical pixels.
  final double maxEdgeZonePx;

  /// Caps the edge zone width on narrow/resized viewports.
  final double edgeZoneViewportFraction;

  /// Gentle scroll speed right as the pointer enters the edge zone.
  final double minSpeedPxPerSec;

  /// Scroll speed when the pointer sits directly on the viewport edge.
  final double borderSpeedPxPerSec;

  /// Hard upper bound for scroll speed when dragged far outside the viewport.
  final double maxSpeedPxPerSec;

  /// Normalized depth at which [maxSpeedPxPerSec] is reached (1.0 = edge).
  final double maxOvershootMultiplier;
}

/// Computes the signed horizontal auto-scroll velocity (in viewport px/sec)
/// for manual playhead dragging.
///
/// - Returns `> 0` when scrolling right (pointer near/past right edge).
/// - Returns `< 0` when scrolling left (pointer near/past left edge).
/// - Returns `0` when the pointer is comfortably inside the visible viewport.
double computePlayheadEdgeScrollVelocityPxPerSec({
  required double viewportLocalX,
  required double viewportWidth,
  TimelineAutoScrollConfig config = const TimelineAutoScrollConfig(),
}) {
  if (viewportWidth <= 0) return 0.0;

  final edgeZone = math.min(
    config.maxEdgeZonePx,
    viewportWidth * config.edgeZoneViewportFraction,
  );
  if (edgeZone <= 0) return 0.0;

  double depth = 0.0;
  double direction = 0.0;

  final rightThreshold = viewportWidth - edgeZone;
  if (viewportLocalX > rightThreshold) {
    depth = viewportLocalX - rightThreshold;
    direction = 1.0;
  } else if (viewportLocalX < edgeZone) {
    depth = edgeZone - viewportLocalX;
    direction = -1.0;
  } else {
    return 0.0;
  }

  final t = (depth / edgeZone).clamp(0.0, config.maxOvershootMultiplier);
  final double speed;
  if (t <= 1.0) {
    // Smooth quadratic ease-in inside the edge zone for precise control.
    speed = config.minSpeedPxPerSec +
        (config.borderSpeedPxPerSec - config.minSpeedPxPerSec) * (t * t);
  } else {
    // Smooth ramp beyond the viewport border up to maxSpeedPxPerSec.
    final overshootSpan = math.max(0.01, config.maxOvershootMultiplier - 1.0);
    final extra = ((t - 1.0) / overshootSpan).clamp(0.0, 1.0);
    speed = config.borderSpeedPxPerSec +
        (config.maxSpeedPxPerSec - config.borderSpeedPxPerSec) * extra;
  }

  return direction * speed;
}

/// Computes the next horizontal scroll offset for a single auto-scroll step,
/// strictly bounded to `[0, maxScrollExtent]` to prevent infinite scrolling.
double computeNextAutoScrollOffset({
  required double currentOffset,
  required double maxScrollExtent,
  required double velocityPxPerSec,
  required double dtSec,
}) {
  if (maxScrollExtent <= 0 || dtSec <= 0 || velocityPxPerSec == 0.0) {
    return currentOffset.clamp(0.0, math.max(0.0, maxScrollExtent));
  }
  final clampedDt = dtSec.clamp(0.0, 0.05);
  return (currentOffset + velocityPxPerSec * clampedDt)
      .clamp(0.0, maxScrollExtent);
}

/// Computes the frame-accurate, clamped timeline timestamp (in microseconds)
/// for a manual playhead scrub position.
///
/// Accounts for `zoomPxPerSec`, `RationalTime` (`FrameRate`), project timeline
/// boundaries (`0 .. maxTimelineUs`), and optional snapping to clip edges.
int computeScrubTargetUs({
  required double contentX,
  required double zoomPxPerSec,
  required int maxTimelineUs,
  required FrameRate fps,
  bool snapEnabled = false,
  bool isAutoScrolling = false,
  Iterable<int> clipBoundaryPointsUs = const [],
  double snapRadiusPx = 6.0,
}) {
  if (zoomPxPerSec <= 0 || maxTimelineUs <= 0) return 0;

  final clampedX = math.max(0.0, contentX);
  final rawUs = ((clampedX / zoomPxPerSec) * 1000000.0).round();
  final boundedUs = rawUs.clamp(0, maxTimelineUs);

  // During manual scrubbing inside the viewport (not auto-scrolling), allow
  // snapping to clip boundaries when Snap is enabled.
  if (snapEnabled && !isAutoScrolling && clipBoundaryPointsUs.isNotEmpty) {
    final snapRadiusUs = ((snapRadiusPx / zoomPxPerSec) * 1000000.0).round();
    int? bestSnap;
    var bestDist = snapRadiusUs + 1;
    for (final pt in clipBoundaryPointsUs) {
      final d = (pt - boundedUs).abs();
      if (d < bestDist) {
        bestDist = d;
        bestSnap = pt;
      }
    }
    if (bestSnap != null && bestDist <= snapRadiusUs) {
      return bestSnap.clamp(0, maxTimelineUs);
    }
  }

  return fps.snapToFrameUs(boundedUs).clamp(0, maxTimelineUs);
}

/// Computes the target horizontal scroll offset for optional follow-playhead
/// during normal playback using predictable page-turn stepping (no constant
/// per-frame jitter or abrupt micro-jumps).
///
/// Returns `null` when the playhead is already comfortably visible inside the
/// viewport and no scroll adjustment is needed.
double? computePlaybackFollowOffset({
  required double playheadX,
  required double currentScrollOffset,
  required double viewportWidth,
  required double maxScrollExtent,
  double rightTriggerMarginPx = 72.0,
  double leftLandingMarginPx = 80.0,
}) {
  if (viewportWidth <= 0 || maxScrollExtent <= 0) return null;

  final effectiveRightMargin = math.min(
    rightTriggerMarginPx,
    viewportWidth * 0.18,
  );
  final effectiveLeftLanding = math.min(
    leftLandingMarginPx,
    viewportWidth * 0.15,
  );

  final visibleRightTrigger =
      currentScrollOffset + viewportWidth - effectiveRightMargin;
  final visibleLeft = currentScrollOffset;

  if (playheadX > visibleRightTrigger) {
    final next = (playheadX - effectiveLeftLanding).clamp(0.0, maxScrollExtent);
    if ((next - currentScrollOffset).abs() < 1.0) return null;
    return next;
  }

  if (playheadX < visibleLeft) {
    final next = (playheadX - effectiveLeftLanding).clamp(0.0, maxScrollExtent);
    if ((next - currentScrollOffset).abs() < 1.0) return null;
    return next;
  }

  return null;
}

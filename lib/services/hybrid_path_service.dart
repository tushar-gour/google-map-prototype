import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../config/env_config.dart';

// ═══════════════════════════════════════════════════════════════════════════════
//  HYBRID PATH RECONSTRUCTION — with full edge-case handling
//
//  Combines raw GPS, filtered/smoothed, and road-snapped data to produce
//  the single most accurate path. Handles:
//
//  EC4  — Mid-road crossing detection (keeps straight line, no snap)
//  EC5  — Sidewalk offset detection (uses filtered when offset is consistent)
//  EC7  — Tunnel/gap bridging (straight-line bridge)
//  EC10 — Narrow parallel streets (detour ratio guard)
//  EC12 — Park/off-road (uses filtered when snap deviation is high)
//
//  Pipeline:
//  1. CLUSTER  — merge stationary points within a radius into one centroid
//  2. CLASSIFY — tag each segment with type (on-road, off-road, crossing,
//                sidewalk, gap-bridge)
//  3. ASSEMBLE — choose best source per classification
//  4. DETOUR   — guard against snap sending path around entire blocks
//  5. TURNS    — detect significant bearing changes and anchor those points
//  6. SMOOTH   — light moving average for visual quality (turn-aware)
// ═══════════════════════════════════════════════════════════════════════════════

/// Segment classification types
enum SegmentType { onRoad, offRoad, crossing, sidewalk, gapBridge, stationary }

class HybridPathService {
  static const double onRoadMaxSnapDist = EnvConfig.hybridOnRoadThreshold;
  static const double clusterRadius = EnvConfig.hybridClusterRadius;
  static const double turnAngleThreshold = EnvConfig.hybridTurnAngle;

  List<LatLng> buildBestPath({
    required List<LatLng> raw,
    required List<LatLng> filtered,
    required List<LatLng> snapped,
    List<LatLng>? gapBridgePoints,
  }) {
    if (filtered.length < 2) return List.of(filtered);
    if (snapped.isEmpty) return List.of(filtered);

    // ── Step 1: Cluster filtered points ──────────────────────────────────
    final clustered = _clusterPoints(filtered, clusterRadius);
    debugPrint(
      '🔗 Hybrid: ${filtered.length} filtered → '
      '${clustered.length} clustered',
    );

    // ── Step 2: Classify each segment ────────────────────────────────────
    final classified = _classifySegments(clustered, snapped);

    // ── Step 3: Assemble hybrid path based on classification ─────────────
    final hybrid = _assembleHybrid(classified, snapped);

    // ── Step 4: Detour ratio guard ───────────────────────────────────────
    final guarded = _applyDetourGuard(hybrid, filtered);

    // ── Step 5: Detect and anchor turns ──────────────────────────────────
    final withTurns = _anchorTurns(guarded, turnAngleThreshold);

    // ── Step 6: Final smooth (turn-aware) ────────────────────────────────
    final smoothed = _smoothPath(withTurns);

    // Insert gap bridge points if any
    final result = gapBridgePoints != null && gapBridgePoints.isNotEmpty
        ? _insertGapBridge(smoothed, gapBridgePoints)
        : smoothed;

    final typeCounts = <SegmentType, int>{};
    for (final c in classified) {
      typeCounts[c.type] = (typeCounts[c.type] ?? 0) + 1;
    }
    debugPrint('🔗 Hybrid path: ${result.length} points — $typeCounts');

    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 1 — CLUSTERING
  // ═══════════════════════════════════════════════════════════════════════════

  List<LatLng> _clusterPoints(List<LatLng> points, double radius) {
    if (points.isEmpty) return [];
    final result = <LatLng>[];
    final cluster = <LatLng>[points.first];

    for (int i = 1; i < points.length; i++) {
      final centroid = _centroid(cluster);
      final dist = _haversine(
        centroid.latitude,
        centroid.longitude,
        points[i].latitude,
        points[i].longitude,
      );

      if (dist <= radius) {
        cluster.add(points[i]);
      } else {
        result.add(_centroid(cluster));
        cluster
          ..clear()
          ..add(points[i]);
      }
    }

    if (cluster.isNotEmpty) {
      result.add(_centroid(cluster));
    }

    return result;
  }

  LatLng _centroid(List<LatLng> pts) {
    if (pts.length == 1) return pts.first;
    double lat = 0, lng = 0;
    for (final p in pts) {
      lat += p.latitude;
      lng += p.longitude;
    }
    return LatLng(lat / pts.length, lng / pts.length);
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 2 — SEGMENT CLASSIFICATION (EC4, EC5, EC12)
  // ═══════════════════════════════════════════════════════════════════════════

  List<_ClassifiedPoint> _classifySegments(
    List<LatLng> clustered,
    List<LatLng> snapped,
  ) {
    final result = <_ClassifiedPoint>[];

    for (int i = 0; i < clustered.length; i++) {
      final pt = clustered[i];

      // Find nearest snapped point (edge-aware: perpendicular to segment)
      final nearestSnap = _findNearestOnEdge(pt, snapped);
      final snapDist = _haversine(
        pt.latitude,
        pt.longitude,
        nearestSnap.latitude,
        nearestSnap.longitude,
      );

      SegmentType type;

      if (snapDist <= onRoadMaxSnapDist) {
        // ── EC5: Sidewalk detection ──────────────────────────────────────
        // If offset is consistent and > sidewalk threshold, mark as sidewalk
        if (snapDist >= EnvConfig.sidewalkMinOffset &&
            _isConsistentOffset(i, clustered, snapped)) {
          type = SegmentType.sidewalk;
        } else {
          type = SegmentType.onRoad;
        }
      } else if (snapDist > EnvConfig.offRoadSnapDeviation) {
        // ── EC12: Far from any road — off-road (park, open ground) ──────
        type = SegmentType.offRoad;
      } else {
        // ── EC4: Mid-road crossing detection ────────────────────────────
        // Short segment that goes perpendicular to the road
        if (i > 0 &&
            i < clustered.length - 1 &&
            _isCrossingSegment(
              clustered[i - 1],
              pt,
              clustered[i + 1],
              snapped,
            )) {
          type = SegmentType.crossing;
        } else {
          type = SegmentType.offRoad;
        }
      }

      result.add(
        _ClassifiedPoint(
          filtered: pt,
          nearestSnapped: nearestSnap,
          snapDistance: snapDist,
          type: type,
        ),
      );
    }

    return result;
  }

  /// EC4: Check if this is a road crossing — short perpendicular segment.
  bool _isCrossingSegment(
    LatLng prev,
    LatLng curr,
    LatLng next,
    List<LatLng> snapped,
  ) {
    // Segment length must be short (crossing a road is < 50m)
    final segLen = _haversine(
      prev.latitude,
      prev.longitude,
      next.latitude,
      next.longitude,
    );
    if (segLen > EnvConfig.crossingMaxSegmentLength) return false;

    // Find the road bearing at this point
    final nearSnap = _findNearestOnEdge(curr, snapped);
    final snapIdx = _findNearestIndex(nearSnap, snapped);
    if (snapIdx <= 0 || snapIdx >= snapped.length - 1) return false;

    final roadBearing = _bearing(
      snapped[snapIdx - 1].latitude,
      snapped[snapIdx - 1].longitude,
      snapped[snapIdx + 1].latitude,
      snapped[snapIdx + 1].longitude,
    );

    // User's bearing across this segment
    final userBearing = _bearing(
      prev.latitude,
      prev.longitude,
      next.latitude,
      next.longitude,
    );

    // Check if crossing is roughly perpendicular to road
    final angleDiff = _angleDiff(roadBearing, userBearing);
    return angleDiff >= EnvConfig.crossingMinPerpendicularAngle &&
        angleDiff <= (180 - EnvConfig.crossingMinPerpendicularAngle);
  }

  /// EC5: Check if nearby points have consistent offset from road (sidewalk).
  bool _isConsistentOffset(
    int index,
    List<LatLng> clustered,
    List<LatLng> snapped,
  ) {
    int consistent = 0;
    int checked = 0;
    const windowSize = 3;

    for (
      int i = max(0, index - windowSize);
      i < min(clustered.length, index + windowSize + 1);
      i++
    ) {
      final snap = _findNearestOnEdge(clustered[i], snapped);
      final dist = _haversine(
        clustered[i].latitude,
        clustered[i].longitude,
        snap.latitude,
        snap.longitude,
      );
      checked++;
      if (dist >= EnvConfig.sidewalkMinOffset && dist <= onRoadMaxSnapDist) {
        consistent++;
      }
    }

    // Most nearby points should also be offset (>60%)
    return checked > 0 && consistent / checked > 0.6;
  }

  /// Find nearest point on snapped path edge (perpendicular projection).
  LatLng _findNearestOnEdge(LatLng target, List<LatLng> snapped) {
    if (snapped.length < 2) return _findNearest(target, snapped);

    LatLng best = snapped.first;
    double bestDist = double.infinity;

    for (int i = 0; i < snapped.length - 1; i++) {
      final projected = _projectOnSegment(target, snapped[i], snapped[i + 1]);
      final d = _haversine(
        target.latitude,
        target.longitude,
        projected.latitude,
        projected.longitude,
      );
      if (d < bestDist) {
        bestDist = d;
        best = projected;
      }
    }
    return best;
  }

  /// Project a point onto a line segment, returning the closest point on the segment.
  LatLng _projectOnSegment(LatLng point, LatLng a, LatLng b) {
    final dx = b.longitude - a.longitude;
    final dy = b.latitude - a.latitude;
    if (dx == 0 && dy == 0) return a;

    final t =
        ((point.longitude - a.longitude) * dx +
            (point.latitude - a.latitude) * dy) /
        (dx * dx + dy * dy);
    final ct = t.clamp(0.0, 1.0);
    return LatLng(a.latitude + ct * dy, a.longitude + ct * dx);
  }

  LatLng _findNearest(LatLng target, List<LatLng> candidates) {
    LatLng best = candidates.first;
    double bestDist = double.infinity;
    for (final c in candidates) {
      final d = _haversine(
        target.latitude,
        target.longitude,
        c.latitude,
        c.longitude,
      );
      if (d < bestDist) {
        bestDist = d;
        best = c;
      }
    }
    return best;
  }

  int _findNearestIndex(LatLng target, List<LatLng> candidates) {
    int bestIdx = 0;
    double bestDist = double.infinity;
    for (int i = 0; i < candidates.length; i++) {
      final d = _haversine(
        target.latitude,
        target.longitude,
        candidates[i].latitude,
        candidates[i].longitude,
      );
      if (d < bestDist) {
        bestDist = d;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 3 — HYBRID ASSEMBLY
  // ═══════════════════════════════════════════════════════════════════════════

  List<LatLng> _assembleHybrid(
    List<_ClassifiedPoint> classified,
    List<LatLng> snapped,
  ) {
    final result = <LatLng>[];

    for (final cp in classified) {
      switch (cp.type) {
        case SegmentType.onRoad:
          // Use snapped position — on-road travel
          result.add(cp.nearestSnapped);
          break;
        case SegmentType.crossing:
          // EC4: Keep the filtered straight-line path for crossings
          result.add(cp.filtered);
          break;
        case SegmentType.sidewalk:
          // EC5: Keep filtered position (it's on the sidewalk, not the road)
          result.add(cp.filtered);
          break;
        case SegmentType.offRoad:
          // EC12: Keep filtered — user is in park/open ground
          result.add(cp.filtered);
          break;
        case SegmentType.gapBridge:
        case SegmentType.stationary:
          result.add(cp.filtered);
          break;
      }
    }

    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 4 — DETOUR RATIO GUARD (EC10: narrow streets)
  // ═══════════════════════════════════════════════════════════════════════════

  /// If the snapped path between two points is > 3× the direct distance,
  /// the snap likely picked the wrong road or routed around a block.
  /// Fall back to the filtered path for that segment.
  List<LatLng> _applyDetourGuard(List<LatLng> hybrid, List<LatLng> filtered) {
    if (hybrid.length < 3 || filtered.length < 3) return hybrid;

    final result = <LatLng>[hybrid.first];

    for (int i = 1; i < hybrid.length; i++) {
      final directDist = _haversine(
        hybrid[i - 1].latitude,
        hybrid[i - 1].longitude,
        hybrid[i].latitude,
        hybrid[i].longitude,
      );

      // Check cumulative snapped distance between these two points
      // by looking at intermediate snapped points. If we only have
      // consecutive pairs, check their ratio.
      if (directDist > 0) {
        // Find corresponding filtered point
        final filteredPt = _findNearest(hybrid[i], filtered);
        final filteredDist = _haversine(
          hybrid[i - 1].latitude,
          hybrid[i - 1].longitude,
          filteredPt.latitude,
          filteredPt.longitude,
        );

        // If the hybrid point creates a huge detour compared to the
        // straight line, something is wrong with the snap
        if (directDist > 0 && filteredDist > 0) {
          final ratio = directDist / filteredDist;
          if (ratio > EnvConfig.detourRatioMax) {
            debugPrint(
              '⚠️ Detour guard: ratio=${ratio.toStringAsFixed(1)}× '
              '(max=${EnvConfig.detourRatioMax}×) — using filtered',
            );
            result.add(filteredPt);
            continue;
          }
        }
      }

      result.add(hybrid[i]);
    }

    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 5 — TURN ANCHORING
  // ═══════════════════════════════════════════════════════════════════════════

  List<LatLng> _anchorTurns(List<LatLng> path, double angleThreshold) {
    if (path.length < 3) return path;

    final result = <LatLng>[path.first];

    for (int i = 1; i < path.length - 1; i++) {
      final prev = path[i - 1];
      final curr = path[i];
      final next = path[i + 1];

      final bearingIn = _bearing(
        prev.latitude,
        prev.longitude,
        curr.latitude,
        curr.longitude,
      );
      final bearingOut = _bearing(
        curr.latitude,
        curr.longitude,
        next.latitude,
        next.longitude,
      );
      final turn = _angleDiff(bearingIn, bearingOut);

      final distPrev = _haversine(
        result.last.latitude,
        result.last.longitude,
        curr.latitude,
        curr.longitude,
      );

      if (turn >= angleThreshold || distPrev >= clusterRadius) {
        result.add(curr);
      }
    }

    result.add(path.last);
    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 6 — FINAL SMOOTHING (turn-aware)
  // ═══════════════════════════════════════════════════════════════════════════

  List<LatLng> _smoothPath(List<LatLng> path) {
    if (path.length <= 3) return path;

    final result = <LatLng>[path.first];

    for (int i = 1; i < path.length - 1; i++) {
      final prev = path[i - 1];
      final curr = path[i];
      final next = path[i + 1];

      final bearingIn = _bearing(
        prev.latitude,
        prev.longitude,
        curr.latitude,
        curr.longitude,
      );
      final bearingOut = _bearing(
        curr.latitude,
        curr.longitude,
        next.latitude,
        next.longitude,
      );
      final turn = _angleDiff(bearingIn, bearingOut);

      if (turn >= turnAngleThreshold) {
        // Keep turn point exactly as is
        result.add(curr);
      } else {
        // Smooth: weighted average (center gets more weight)
        final lat = (prev.latitude + curr.latitude * 2 + next.latitude) / 4;
        final lng = (prev.longitude + curr.longitude * 2 + next.longitude) / 4;
        result.add(LatLng(lat, lng));
      }
    }

    result.add(path.last);
    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  GAP BRIDGING (EC7: tunnel)
  // ═══════════════════════════════════════════════════════════════════════════

  /// Insert gap bridge points (straight line from last-before-tunnel to
  /// first-after-tunnel) at the appropriate position in the path.
  List<LatLng> _insertGapBridge(List<LatLng> path, List<LatLng> bridgePoints) {
    if (bridgePoints.length < 2 || path.isEmpty) return path;

    // Find where in the path the gap bridge should be inserted
    // (nearest point to the start of the bridge)
    final bridgeStart = bridgePoints.first;
    int insertIdx = _findNearestIndex(bridgeStart, path);

    final result = <LatLng>[];
    result.addAll(path.sublist(0, insertIdx + 1));
    result.addAll(bridgePoints);
    if (insertIdx + 1 < path.length) {
      result.addAll(path.sublist(insertIdx + 1));
    }
    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  GEOMETRY HELPERS
  // ═══════════════════════════════════════════════════════════════════════════

  static double _haversine(double lat1, double lng1, double lat2, double lng2) {
    const R = 6371000.0;
    final dLat = _rad(lat2 - lat1);
    final dLng = _rad(lng2 - lng1);
    final a =
        sin(dLat / 2) * sin(dLat / 2) +
        cos(_rad(lat1)) * cos(_rad(lat2)) * sin(dLng / 2) * sin(dLng / 2);
    return R * 2 * atan2(sqrt(a), sqrt(1 - a));
  }

  static double _bearing(double lat1, double lng1, double lat2, double lng2) {
    final dLng = _rad(lng2 - lng1);
    final y = sin(dLng) * cos(_rad(lat2));
    final x =
        cos(_rad(lat1)) * sin(_rad(lat2)) -
        sin(_rad(lat1)) * cos(_rad(lat2)) * cos(dLng);
    return (_deg(atan2(y, x)) + 360) % 360;
  }

  static double _angleDiff(double a, double b) {
    double d = (a - b).abs() % 360;
    return d > 180 ? 360 - d : d;
  }

  static double _rad(double d) => d * pi / 180;
  static double _deg(double r) => r * 180 / pi;
}

/// Internal: a filtered point with its segment classification.
class _ClassifiedPoint {
  final LatLng filtered;
  final LatLng nearestSnapped;
  final double snapDistance;
  final SegmentType type;

  const _ClassifiedPoint({
    required this.filtered,
    required this.nearestSnapped,
    required this.snapDistance,
    required this.type,
  });
}

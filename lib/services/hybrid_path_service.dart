import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../config/env_config.dart';

// ═══════════════════════════════════════════════════════════════════════════════
//  HYBRID PATH RECONSTRUCTION
//
//  Combines raw GPS, filtered/smoothed, and road-snapped data to produce
//  the single most accurate path. The algorithm:
//
//  1. CLUSTER  — merge stationary points within a radius into one centroid
//  2. CLASSIFY — tag each segment as on-road or off-road based on how far
//                snap moved the point vs. the filtered point
//  3. ASSEMBLE — use snapped coords for on-road, filtered for off-road
//  4. TURNS    — detect significant bearing changes and anchor those points
//  5. SMOOTH   — light Douglas-Peucker + moving average for visual quality
// ═══════════════════════════════════════════════════════════════════════════════

class HybridPathService {
  /// Max distance (m) between raw/filtered and snapped point to consider
  /// the segment "on road". Beyond this the snapper is likely wrong
  /// (flyover, footpath, mid-road crossing, etc.).
  static const double onRoadMaxSnapDist = EnvConfig.hybridOnRoadThreshold;

  /// Radius (m) within which consecutive points are collapsed into one
  /// cluster centroid.
  static const double clusterRadius = EnvConfig.hybridClusterRadius;

  /// Minimum bearing change (degrees) to treat a point as a turn anchor.
  static const double turnAngleThreshold = EnvConfig.hybridTurnAngle;

  /// Build the best-estimate path from all three data sources.
  ///
  /// [filtered] — Kalman-smoothed points (the user's actual positions).
  /// [snapped]  — Google Roads API snapped points (on-road fit).
  /// [raw]      — Original GPS readings (for cluster detection).
  ///
  /// Returns the hybrid "best" path as a list of [LatLng].
  List<LatLng> buildBestPath({
    required List<LatLng> raw,
    required List<LatLng> filtered,
    required List<LatLng> snapped,
  }) {
    if (filtered.length < 2) return List.of(filtered);
    if (snapped.isEmpty) return List.of(filtered);

    // ── Step 1: Cluster raw points ────────────────────────────────────────
    final clustered = _clusterPoints(filtered, clusterRadius);
    debugPrint(
      '🔗 Hybrid: ${filtered.length} filtered → '
      '${clustered.length} clustered',
    );

    // ── Step 2: Classify each clustered point as on/off road ─────────────
    final classified = _classifySegments(clustered, snapped);

    // ── Step 3: Assemble hybrid path ─────────────────────────────────────
    final hybrid = _assembleHybrid(classified, snapped);

    // ── Step 4: Detect and anchor turns ──────────────────────────────────
    final withTurns = _anchorTurns(hybrid, turnAngleThreshold);

    // ── Step 5: Final smooth ─────────────────────────────────────────────
    final smoothed = _smoothPath(withTurns);

    debugPrint(
      '🔗 Hybrid path: ${smoothed.length} points '
      '(on-road: ${classified.where((c) => c.onRoad).length}, '
      'off-road: ${classified.where((c) => !c.onRoad).length})',
    );

    return smoothed;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 1 — CLUSTERING
  // ═══════════════════════════════════════════════════════════════════════════

  /// Merge consecutive points within [radius] metres into single centroids.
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
        // Still inside the cluster radius
        cluster.add(points[i]);
      } else {
        // Emit cluster centroid and start new cluster
        result.add(_centroid(cluster));
        cluster
          ..clear()
          ..add(points[i]);
      }
    }

    // Emit last cluster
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
  //  STEP 2 — ON-ROAD / OFF-ROAD CLASSIFICATION
  // ═══════════════════════════════════════════════════════════════════════════

  List<_ClassifiedPoint> _classifySegments(
    List<LatLng> clustered,
    List<LatLng> snapped,
  ) {
    final result = <_ClassifiedPoint>[];

    for (final pt in clustered) {
      // Find the nearest snapped point
      final nearestSnap = _findNearest(pt, snapped);
      final snapDist = _haversine(
        pt.latitude,
        pt.longitude,
        nearestSnap.latitude,
        nearestSnap.longitude,
      );

      // If snap moved the point less than threshold → user was on road
      final onRoad = snapDist <= onRoadMaxSnapDist;

      result.add(
        _ClassifiedPoint(
          filtered: pt,
          nearestSnapped: nearestSnap,
          snapDistance: snapDist,
          onRoad: onRoad,
        ),
      );
    }

    return result;
  }

  /// Find the nearest point in [candidates] to [target].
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

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 3 — HYBRID ASSEMBLY
  // ═══════════════════════════════════════════════════════════════════════════

  /// For on-road points → use the snapped coordinate.
  /// For off-road points → keep the filtered coordinate.
  List<LatLng> _assembleHybrid(
    List<_ClassifiedPoint> classified,
    List<LatLng> snapped,
  ) {
    final result = <LatLng>[];

    for (int i = 0; i < classified.length; i++) {
      final cp = classified[i];

      if (cp.onRoad) {
        // Use snapped position — on-road travel
        result.add(cp.nearestSnapped);
      } else {
        // Off-road: use the filtered (Kalman-smoothed) position
        result.add(cp.filtered);
      }
    }

    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STEP 4 — TURN ANCHORING
  // ═══════════════════════════════════════════════════════════════════════════

  /// Ensure significant turns are preserved — don't smooth them away.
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

      // Always keep turn points, and keep points that are far enough apart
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
  //  STEP 5 — FINAL SMOOTHING
  // ═══════════════════════════════════════════════════════════════════════════

  /// Light 3-point moving average, but skip turn anchors.
  List<LatLng> _smoothPath(List<LatLng> path) {
    if (path.length <= 3) return path;

    final result = <LatLng>[path.first];

    for (int i = 1; i < path.length - 1; i++) {
      final prev = path[i - 1];
      final curr = path[i];
      final next = path[i + 1];

      // Check if this is a significant turn — don't smooth it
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

/// Internal: a filtered point with its road classification.
class _ClassifiedPoint {
  final LatLng filtered;
  final LatLng nearestSnapped;
  final double snapDistance;
  final bool onRoad;

  const _ClassifiedPoint({
    required this.filtered,
    required this.nearestSnapped,
    required this.snapDistance,
    required this.onRoad,
  });
}

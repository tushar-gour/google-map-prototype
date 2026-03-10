import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../config/env_config.dart';

// ═══════════════════════════════════════════════════════════════════════════════
//  BEST PATH ENGINE — Production-grade pedestrian path reconstruction
//
//  7-stage pipeline that dynamically selects the optimal data source
//  (filtered/Kalman, snap-to-road, or straight-line reconstruction)
//  for each path segment based on movement context.
//
//  Stages:
//   1. ENRICH    — Annotate filtered points with snap deviation, bearing, etc.
//   2. SEGMENT   — Break path at transition boundaries
//   3. MERGE     — Collapse tiny segments into neighbours
//   4. CLASSIFY  — Label each segment:
//                    stationary / roadWalk / roadCrossing /
//                    sidewalk / gpsDrift / offRoad
//   5. SCORE     — Confidence per source per segment (diagnostic + fallback)
//   6. ASSEMBLE  — Select source per segment, reconstruct geometry
//   7. FINALIZE  — Smooth transitions, deduplicate, preserve turns
//
//  Source selection per segment type:
//   ┌──────────────────┬───────────────────────────────────────────────┐
//   │ Segment Type     │ Path Source                                  │
//   ├──────────────────┼───────────────────────────────────────────────┤
//   │ STATIONARY       │ Single centroid of clustered points          │
//   │ ROAD_WALKING     │ Snapped polyline (with detour-ratio guard)   │
//   │ ROAD_CROSSING    │ Straight line first→last (reconstructed)     │
//   │ SIDEWALK_WALKING │ Filtered/Kalman positions                    │
//   │ GPS_DRIFT        │ Filtered + extra 5-pt weighted smooth        │
//   │ OFF_ROAD         │ Filtered/Kalman positions                    │
//   └──────────────────┴───────────────────────────────────────────────┘
// ═══════════════════════════════════════════════════════════════════════════════

/// Movement classification for a path segment.
enum SegmentType {
  /// GPS jitter while user is standing still → collapse to centroid.
  stationary,

  /// Walking along a mapped road/path → use snap-to-road.
  roadWalking,

  /// Direct mid-block road crossing → straight-line reconstruction.
  roadCrossing,

  /// Walking on sidewalk/footpath parallel to road → use filtered.
  sidewalkWalking,

  /// Erratic GPS drift (multipath, urban canyon) → filtered + extra smooth.
  gpsDrift,

  /// Off any mapped road (park, field, etc.) → use filtered.
  offRoad,
}

class BestPathEngine {
  // ── Thresholds ────────────────────────────────────────────────────────────

  /// Max snap deviation (m) to consider a point "on road".
  final double onRoadThreshold;

  /// Radius (m) for collapsing stationary clusters.
  final double clusterRadius;

  /// Min bearing change (°) to anchor a turn point (skip smoothing).
  final double turnAngleThreshold;

  /// Max filtered points in a segment to consider it a road crossing.
  final int crossingMaxPoints;

  /// Angle tolerance (°) for parallel detection (sidewalk).
  final double parallelAngleTolerance;

  /// Min angle (°) between movement bearing and road bearing for crossing.
  final double crossingMinAngle;

  /// Circular-variance threshold (°) for GPS drift detection.
  final double driftBearingThreshold;

  /// Segments smaller than this are merged into neighbours.
  final int minSegmentPoints;

  /// Snap detour-ratio above which we fall back from snapped → filtered.
  final double maxDetourRatio;

  BestPathEngine({
    double? onRoadThreshold,
    double? clusterRadius,
    double? turnAngleThreshold,
    int? crossingMaxPoints,
    double? parallelAngleTolerance,
    double? crossingMinAngle,
    double? driftBearingThreshold,
    int? minSegmentPoints,
    double? maxDetourRatio,
  }) : onRoadThreshold = onRoadThreshold ?? EnvConfig.bpOnRoadThreshold,
       clusterRadius = clusterRadius ?? EnvConfig.bpClusterRadius,
       turnAngleThreshold = turnAngleThreshold ?? EnvConfig.bpTurnAngle,
       crossingMaxPoints = crossingMaxPoints ?? 5,
       parallelAngleTolerance = parallelAngleTolerance ?? 25.0,
       crossingMinAngle = crossingMinAngle ?? 45.0,
       driftBearingThreshold = driftBearingThreshold ?? 90.0,
       minSegmentPoints = minSegmentPoints ?? 2,
       maxDetourRatio = maxDetourRatio ?? 3.0;

  // ═══════════════════════════════════════════════════════════════════════════
  //  PUBLIC API
  // ═══════════════════════════════════════════════════════════════════════════

  /// Build the single most accurate ("best") path from all three sources.
  ///
  /// [raw]      — Original GPS readings (informational; unused directly).
  /// [filtered] — Kalman-smoothed points.
  /// [snapped]  — Google Roads API snapped polyline.
  List<LatLng> buildBestPath({
    required List<LatLng> raw,
    required List<LatLng> filtered,
    required List<LatLng> snapped,
  }) {
    if (filtered.length < 2) return List.of(filtered);
    if (snapped.isEmpty) return List.of(filtered);

    // Stage 1 — enrich each filtered point with snap metadata
    final enriched = _enrichPoints(filtered, snapped);

    // Stage 2 — break into segments at transition boundaries
    final segments = _buildSegments(enriched);

    // Stage 3 — merge segments that are too small to classify
    final merged = _mergeSmallSegments(segments);

    // Stage 4 — classify each segment
    for (final seg in merged) {
      _classifySegment(seg, snapped);
    }

    // Stage 5 — compute confidence scores (diagnostic + detour fallback)
    for (final seg in merged) {
      _scoreConfidence(seg);
    }

    // Stage 6 — assemble per-segment path with source selection
    final assembled = _assembleAll(merged, snapped);

    // Stage 7 — smooth transitions, deduplicate, preserve turns
    final result = _finalize(assembled);

    _logDiagnostics(merged, result);
    return result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 1 — ENRICH
  //
  //  Annotate every filtered point with:
  //    • snapDeviation — perpendicular distance to nearest snapped edge (m)
  //    • nearestSnapped — closest point on the snapped polyline
  //    • bearing / distFromPrev — from consecutive filtered points
  //
  //  Uses a progressive scan along the snapped polyline for O(n + m).
  // ═══════════════════════════════════════════════════════════════════════════

  List<_EnrichedPoint> _enrichPoints(
    List<LatLng> filtered,
    List<LatLng> snapped,
  ) {
    final result = <_EnrichedPoint>[];
    int scanStart = 0;

    // How many snapped points to search per filtered point
    final window = _snapSearchWindow(filtered.length, snapped.length);

    for (int i = 0; i < filtered.length; i++) {
      final pt = filtered[i];

      // Bearing & inter-point distance (proxy for speed)
      double bearing = 0, distPrev = 0;
      if (i > 0) {
        bearing = _bearing(
          filtered[i - 1].latitude,
          filtered[i - 1].longitude,
          pt.latitude,
          pt.longitude,
        );
        distPrev = _hav(filtered[i - 1], pt);
      }

      // --- Find nearest point on snapped polyline (edge-aware) -----------
      double minDist = double.infinity;
      int bestIdx = scanStart;
      LatLng bestSnap = snapped[scanStart.clamp(0, snapped.length - 1)];

      final lo = max(0, scanStart - 3);
      final hi = min(snapped.length, scanStart + window);

      for (int j = lo; j < hi; j++) {
        // Check edge j → j+1
        if (j < snapped.length - 1) {
          final eDist = _ptSegDist(pt, snapped[j], snapped[j + 1]);
          if (eDist < minDist) {
            minDist = eDist;
            bestIdx = j;
            bestSnap = _ptSegProject(pt, snapped[j], snapped[j + 1]);
          }
        }
        // Check vertex j
        final vDist = _hav(pt, snapped[j]);
        if (vDist < minDist) {
          minDist = vDist;
          bestIdx = j;
          bestSnap = snapped[j];
        }
      }

      scanStart = max(0, bestIdx - 1);

      result.add(
        _EnrichedPoint(
          position: pt,
          index: i,
          snapDeviation: minDist,
          nearestSnapped: bestSnap,
          nearestSnappedIdx: bestIdx,
          bearing: bearing,
          distFromPrev: distPrev,
        ),
      );
    }

    return result;
  }

  int _snapSearchWindow(int fLen, int sLen) {
    if (fLen == 0) return sLen;
    return max(20, (sLen / fLen * 3).ceil());
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 2 — SEGMENTATION
  //
  //  Split at:
  //    • Snap-deviation state change (on-road ↔ off-road, with 5 m hysteresis)
  //    • Large bearing change (> 1.5× turnAngleThreshold)
  // ═══════════════════════════════════════════════════════════════════════════

  List<_Segment> _buildSegments(List<_EnrichedPoint> pts) {
    if (pts.isEmpty) return [];
    final segs = <_Segment>[];
    var buf = <_EnrichedPoint>[pts.first];

    for (int i = 1; i < pts.length; i++) {
      if (_isBoundary(pts[i - 1], pts[i])) {
        segs.add(_Segment(points: List.of(buf)));
        buf = [pts[i]];
      } else {
        buf.add(pts[i]);
      }
    }
    if (buf.isNotEmpty) segs.add(_Segment(points: buf));
    return segs;
  }

  bool _isBoundary(_EnrichedPoint prev, _EnrichedPoint curr) {
    final prevOn = prev.snapDeviation < onRoadThreshold;
    final currOn = curr.snapDeviation < onRoadThreshold;

    // Hysteresis: only trigger if deviation crosses threshold ± 5 m
    if (prevOn && curr.snapDeviation > onRoadThreshold + 5) return true;
    if (!prevOn && curr.snapDeviation < onRoadThreshold - 5) return true;
    if (prevOn != currOn &&
        (prev.snapDeviation - curr.snapDeviation).abs() > 10) {
      return true;
    }

    // Large turn
    if (prev.bearing != 0 && curr.bearing != 0) {
      if (_angleDiff(prev.bearing, curr.bearing) > turnAngleThreshold * 1.5) {
        return true;
      }
    }
    return false;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 3 — MERGE SMALL SEGMENTS
  // ═══════════════════════════════════════════════════════════════════════════

  List<_Segment> _mergeSmallSegments(List<_Segment> segs) {
    if (segs.length <= 1) return segs;
    final out = <_Segment>[segs.first];

    for (int i = 1; i < segs.length; i++) {
      if (segs[i].points.length < minSegmentPoints) {
        out.last.points.addAll(segs[i].points);
      } else if (out.last.points.length < minSegmentPoints) {
        out.last.points.addAll(segs[i].points);
      } else {
        out.add(segs[i]);
      }
    }
    return out;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 4 — CLASSIFY
  //
  //  Decision tree per segment:
  //
  //    bbox < clusterRadius?
  //      YES → STATIONARY
  //      NO  → avgSnapDev < onRoadThreshold?
  //              YES → bearing erratic? → GPS_DRIFT
  //                    else             → ROAD_WALKING
  //              NO  → short + high detour + perpendicular? → ROAD_CROSSING
  //                    short + very high detour?            → ROAD_CROSSING
  //                    parallel to road + consistent offset? → SIDEWALK
  //                    bearing erratic?                      → GPS_DRIFT
  //                    else                                  → OFF_ROAD
  // ═══════════════════════════════════════════════════════════════════════════

  void _classifySegment(_Segment seg, List<LatLng> snapped) {
    final pts = seg.points;
    if (pts.isEmpty) {
      seg.type = SegmentType.offRoad;
      return;
    }

    final avgDev = _mean(pts.map((p) => p.snapDeviation));
    final bbox = _bboxDiameter(pts.map((p) => p.position).toList());
    final bVar = _bearingVariance(pts);

    // ── STATIONARY ──────────────────────────────────────────────────────
    if (bbox < clusterRadius && pts.length >= 2) {
      seg.type = SegmentType.stationary;
      return;
    }

    // ── ON-ROAD (low snap deviation) ────────────────────────────────────
    if (avgDev < onRoadThreshold) {
      seg.type = (bVar > driftBearingThreshold && pts.length >= 3)
          ? SegmentType.gpsDrift
          : SegmentType.roadWalking;
      return;
    }

    // ── OFF-ROAD — refine sub-type ──────────────────────────────────────

    // 4a  ROAD CROSSING — short segment, snap creates big detour
    if (pts.length <= crossingMaxPoints) {
      final detour = _detourRatio(seg, snapped);
      if (detour > 2.5) {
        final roadBrg = _roadBearing(seg, snapped);
        final moveBrg = _segBearing(seg);
        final crossAng = _angleDiff(roadBrg, moveBrg);
        if (crossAng > crossingMinAngle &&
            crossAng < (180 - crossingMinAngle)) {
          seg.type = SegmentType.roadCrossing;
          return;
        }
        // Very high detour ⇒ crossing regardless of angle
        if (detour > 4.0) {
          seg.type = SegmentType.roadCrossing;
          return;
        }
      }
    }

    // 4b  SIDEWALK — consistent parallel offset from road
    if (avgDev > 5 && avgDev < 50) {
      final roadBrg = _roadBearing(seg, snapped);
      final moveBrg = _segBearing(seg);
      final parAng = _angleDiff(roadBrg, moveBrg);
      final isParallel =
          parAng < parallelAngleTolerance ||
          (180 - parAng).abs() < parallelAngleTolerance;
      if (isParallel) {
        final devStd = _stdDev(pts.map((p) => p.snapDeviation).toList());
        if (devStd < avgDev * 0.5) {
          seg.type = SegmentType.sidewalkWalking;
          return;
        }
      }
    }

    // 4c  GPS DRIFT — erratic bearing
    if (bVar > driftBearingThreshold) {
      seg.type = SegmentType.gpsDrift;
      return;
    }

    // 4d  default OFF-ROAD
    seg.type = SegmentType.offRoad;
  }

  // ── Classification helpers ────────────────────────────────────────────────

  double _detourRatio(_Segment seg, List<LatLng> snapped) {
    if (seg.points.length < 2) return 1.0;
    final direct = _hav(seg.points.first.position, seg.points.last.position);
    if (direct < 1.0) return 1.0;

    final si = min(
      seg.points.first.nearestSnappedIdx,
      seg.points.last.nearestSnappedIdx,
    );
    final ei = max(
      seg.points.first.nearestSnappedIdx,
      seg.points.last.nearestSnappedIdx,
    );
    if (si == ei) return 1.0;

    double snapDist = 0;
    for (int j = si; j < ei && j < snapped.length - 1; j++) {
      snapDist += _hav(snapped[j], snapped[j + 1]);
    }
    return snapDist / direct;
  }

  double _roadBearing(_Segment seg, List<LatLng> snapped) {
    final mid = seg.points[seg.points.length ~/ 2].nearestSnappedIdx;
    final a = max(0, mid - 3);
    final b = min(snapped.length - 1, mid + 3);
    return _bearing(
      snapped[a].latitude,
      snapped[a].longitude,
      snapped[b].latitude,
      snapped[b].longitude,
    );
  }

  double _segBearing(_Segment seg) {
    if (seg.points.length < 2) return 0;
    return _bearing(
      seg.points.first.position.latitude,
      seg.points.first.position.longitude,
      seg.points.last.position.latitude,
      seg.points.last.position.longitude,
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 5 — CONFIDENCE SCORING  (diagnostic + detour-fallback trigger)
  // ═══════════════════════════════════════════════════════════════════════════

  void _scoreConfidence(_Segment seg) {
    final avgDev = _mean(seg.points.map((p) => p.snapDeviation));

    switch (seg.type) {
      case SegmentType.stationary:
        seg.confidence = _Confidence(
          snapped: 0.10,
          filtered: 0.30,
          reconstructed: 0.90,
        );
      case SegmentType.roadWalking:
        final snapC = (1.0 - avgDev / onRoadThreshold).clamp(0.50, 0.95);
        seg.confidence = _Confidence(
          snapped: snapC,
          filtered: 0.60,
          reconstructed: 0.0,
        );
      case SegmentType.roadCrossing:
        seg.confidence = _Confidence(
          snapped: 0.10,
          filtered: 0.50,
          reconstructed: 0.85,
        );
      case SegmentType.sidewalkWalking:
        seg.confidence = _Confidence(
          snapped: 0.20,
          filtered: 0.85,
          reconstructed: 0.0,
        );
      case SegmentType.gpsDrift:
        seg.confidence = _Confidence(
          snapped: 0.40,
          filtered: 0.50,
          reconstructed: 0.0,
        );
      case SegmentType.offRoad:
        seg.confidence = _Confidence(
          snapped: 0.15,
          filtered: 0.80,
          reconstructed: 0.0,
        );
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 6 — ASSEMBLE
  //
  //  For each segment, produce the output points using the source
  //  dictated by its SegmentType.
  // ═══════════════════════════════════════════════════════════════════════════

  List<LatLng> _assembleAll(List<_Segment> segs, List<LatLng> snapped) {
    final out = <LatLng>[];
    for (final s in segs) {
      out.addAll(_assembleOne(s, snapped));
    }
    return out;
  }

  List<LatLng> _assembleOne(_Segment seg, List<LatLng> snapped) {
    switch (seg.type) {
      case SegmentType.stationary:
        return _asmStationary(seg);
      case SegmentType.roadWalking:
        return _asmRoadWalk(seg, snapped);
      case SegmentType.roadCrossing:
        return _asmCrossing(seg);
      case SegmentType.sidewalkWalking:
        return _asmSidewalk(seg, snapped);
      case SegmentType.gpsDrift:
        return _asmDrift(seg);
      case SegmentType.offRoad:
        return _asmFiltered(seg);
    }
  }

  /// Collapse all cluster points to a single centroid.
  List<LatLng> _asmStationary(_Segment seg) {
    return [_centroid(seg.points.map((p) => p.position).toList())];
  }

  /// Use the snapped polyline between segment start and end.
  /// Falls back to filtered if the snap creates an unreasonable detour.
  List<LatLng> _asmRoadWalk(_Segment seg, List<LatLng> snapped) {
    if (seg.points.isEmpty) return [];

    final si = seg.points.first.nearestSnappedIdx;
    final ei = seg.points.last.nearestSnappedIdx;
    final lo = min(si, ei);
    final hi = max(si, ei);

    if (lo == hi) return [seg.points.first.nearestSnapped];

    final slice = <LatLng>[];
    for (int j = lo; j <= hi && j < snapped.length; j++) {
      slice.add(snapped[j]);
    }

    // Detour guard: if snapped path is > maxDetourRatio × direct, fall back
    final direct = _hav(seg.points.first.position, seg.points.last.position);
    if (direct > 0) {
      double snapLen = 0;
      for (int j = 0; j < slice.length - 1; j++) {
        snapLen += _hav(slice[j], slice[j + 1]);
      }
      if (snapLen / direct > maxDetourRatio) {
        return seg.points.map((p) => p.position).toList();
      }
    }
    return slice;
  }

  /// Straight line from first to last using Linear Regression orthogonal projection.
  List<LatLng> _asmCrossing(_Segment seg) {
    if (seg.points.length <= 2) {
      return seg.points.map((p) => p.position).toList();
    }

    // Linear regression on local coordinates (relative to first point)
    final origin = seg.points.first.position;
    final cosLat = cos(_rad(origin.latitude));
    const mLat = 111320.0;
    final mLng = 111320.0 * cosLat;

    double sumX = 0, sumY = 0, sumXY = 0, sumX2 = 0;
    int n = seg.points.length;

    final localPtsX = <double>[];
    for (final p in seg.points) {
      final x = (p.position.longitude - origin.longitude) * mLng;
      final y = (p.position.latitude - origin.latitude) * mLat;
      localPtsX.add(x);
      sumX += x;
      sumY += y;
      sumXY += x * y;
      sumX2 += x * x;
    }

    final denom = n * sumX2 - sumX * sumX;
    if (denom.abs() < 1e-6) {
      // vertical line
      return [seg.points.first.position, seg.points.last.position];
    }

    final m = (n * sumXY - sumX * sumY) / denom;
    final b = (sumY - m * sumX) / n;

    final startX = localPtsX.first;
    final endX = localPtsX.last;

    final startY = m * startX + b;
    final endY = m * endX + b;

    final startLat = origin.latitude + startY / mLat;
    final startLng = origin.longitude + startX / mLng;
    final endLat = origin.latitude + endY / mLat;
    final endLng = origin.longitude + endX / mLng;

    return [LatLng(startLat, startLng), LatLng(endLat, endLng)];
  }

  /// Sidewalk: Uniform offset applied to snapped polyline
  List<LatLng> _asmSidewalk(_Segment seg, List<LatLng> snapped) {
    if (seg.points.length < 2) {
      return seg.points.map((p) => p.position).toList();
    }

    // Calculate mean offset vector from nearest snapped
    double dLat = 0, dLng = 0;
    for (final p in seg.points) {
      dLat += (p.position.latitude - p.nearestSnapped.latitude);
      dLng += (p.position.longitude - p.nearestSnapped.longitude);
    }
    dLat /= seg.points.length;
    dLng /= seg.points.length;

    // Apply offset to snapped slice
    final si = seg.points.first.nearestSnappedIdx;
    final ei = seg.points.last.nearestSnappedIdx;
    final lo = min(si, ei);
    final hi = max(si, ei);

    if (lo == hi) return _asmFiltered(seg);

    final slice = <LatLng>[];
    for (int j = lo; j <= hi && j < snapped.length; j++) {
      slice.add(
        LatLng(snapped[j].latitude + dLat, snapped[j].longitude + dLng),
      );
    }
    return slice;
  }

  /// Use filtered positions as-is.
  List<LatLng> _asmFiltered(_Segment seg) {
    return seg.points.map((p) => p.position).toList();
  }

  /// Constrained Spline: Cubic Bezier interpolating across the drift gap.
  List<LatLng> _asmDrift(_Segment seg) {
    final pts = seg.points.map((p) => p.position).toList();
    if (pts.length <= 4) return pts;

    // Instead of using all erratic drift points, we rebuild a smooth curve
    // from segment start to end.
    final p0 = pts.first;
    final p3 = pts.last;

    // Control points at 1/3 and 2/3 along the straight line, pulled towards the smoothed midpoints
    final mid1 = pts[pts.length ~/ 3];
    final mid2 = pts[(pts.length * 2) ~/ 3];

    // Weighted control points: part linear interpolation, part actual noisy path
    final c1Lat =
        (p0.latitude * 2 + p3.latitude) / 3 * 0.5 + mid1.latitude * 0.5;
    final c1Lng =
        (p0.longitude * 2 + p3.longitude) / 3 * 0.5 + mid1.longitude * 0.5;

    final c2Lat =
        (p0.latitude + p3.latitude * 2) / 3 * 0.5 + mid2.latitude * 0.5;
    final c2Lng =
        (p0.longitude + p3.longitude * 2) / 3 * 0.5 + mid2.longitude * 0.5;

    final p1 = LatLng(c1Lat, c1Lng);
    final p2 = LatLng(c2Lat, c2Lng);

    final out = <LatLng>[];
    for (int i = 0; i <= pts.length; i++) {
      final t = i / pts.length;
      final u = 1 - t;
      final lat =
          u * u * u * p0.latitude +
          3 * u * u * t * p1.latitude +
          3 * u * t * t * p2.latitude +
          t * t * t * p3.latitude;
      final lng =
          u * u * u * p0.longitude +
          3 * u * u * t * p1.longitude +
          3 * u * t * t * p2.longitude +
          t * t * t * p3.longitude;
      out.add(LatLng(lat, lng));
    }
    return out;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  STAGE 7 — FINALIZE
  //
  //  • Remove duplicates (< 1 m apart)
  //  • Light 3-point weighted smooth, preserving turn anchors
  // ═══════════════════════════════════════════════════════════════════════════

  List<LatLng> _finalize(List<LatLng> path) {
    if (path.length <= 2) return path;

    // ── Deduplicate ─────────────────────────────────────────────────────
    final dd = <LatLng>[path.first];
    for (int i = 1; i < path.length; i++) {
      if (_hav(dd.last, path[i]) > 1.0) dd.add(path[i]);
    }
    if (dd.length <= 2) return dd;

    // ── Smooth (preserve turns) ─────────────────────────────────────────
    final out = <LatLng>[dd.first];
    for (int i = 1; i < dd.length - 1; i++) {
      final p = dd[i - 1], c = dd[i], n = dd[i + 1];
      final bIn = _bearing(p.latitude, p.longitude, c.latitude, c.longitude);
      final bOut = _bearing(c.latitude, c.longitude, n.latitude, n.longitude);
      if (_angleDiff(bIn, bOut) > turnAngleThreshold) {
        out.add(c); // keep turn
      } else {
        out.add(
          LatLng(
            (p.latitude + c.latitude * 2 + n.latitude) / 4,
            (p.longitude + c.longitude * 2 + n.longitude) / 4,
          ),
        );
      }
    }
    out.add(dd.last);
    return out;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  DIAGNOSTICS
  // ═══════════════════════════════════════════════════════════════════════════

  void _logDiagnostics(List<_Segment> segs, List<LatLng> result) {
    final counts = <SegmentType, int>{};
    for (final s in segs) {
      counts[s.type] = (counts[s.type] ?? 0) + 1;
    }
    final summary = counts.entries
        .map((e) => '${e.key.name}=${e.value}')
        .join(', ');
    debugPrint(
      '🏗 BestPath: ${segs.length} segments [$summary] '
      '→ ${result.length} output points',
    );

    for (int i = 0; i < segs.length; i++) {
      final s = segs[i];
      final c = s.confidence;
      final ad = _mean(s.points.map((p) => p.snapDeviation));
      debugPrint(
        '  [$i] ${s.type.name.padRight(16)} '
        '${s.points.length.toString().padLeft(3)} pts  '
        'avgDev=${ad.toStringAsFixed(1)}m  '
        'conf: snap=${c.snapped.toStringAsFixed(2)} '
        'filt=${c.filtered.toStringAsFixed(2)} '
        'recon=${c.reconstructed.toStringAsFixed(2)}',
      );
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  GEOMETRY HELPERS
  // ═══════════════════════════════════════════════════════════════════════════

  // ---- Haversine --------------------------------------------------------

  static double _haversine(double lat1, double lng1, double lat2, double lng2) {
    const R = 6371000.0;
    final dLat = _rad(lat2 - lat1);
    final dLng = _rad(lng2 - lng1);
    final a =
        sin(dLat / 2) * sin(dLat / 2) +
        cos(_rad(lat1)) * cos(_rad(lat2)) * sin(dLng / 2) * sin(dLng / 2);
    return R * 2 * atan2(sqrt(a), sqrt(1 - a));
  }

  /// Shorthand for LatLng pairs.
  static double _hav(LatLng a, LatLng b) =>
      _haversine(a.latitude, a.longitude, b.latitude, b.longitude);

  // ---- Bearing ----------------------------------------------------------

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

  // ---- Point-to-segment (equirectangular projection, fast at local scale) -

  /// Perpendicular distance (m) from [p] to the segment [a]→[b].
  static double _ptSegDist(LatLng p, LatLng a, LatLng b) {
    final cosLat = cos(_rad(p.latitude));
    const mLat = 111320.0;
    final mLng = 111320.0 * cosLat;

    final px = (p.longitude - a.longitude) * mLng;
    final py = (p.latitude - a.latitude) * mLat;
    final bx = (b.longitude - a.longitude) * mLng;
    final by = (b.latitude - a.latitude) * mLat;

    final lenSq = bx * bx + by * by;
    if (lenSq < 0.01) return sqrt(px * px + py * py);

    final t = ((px * bx + py * by) / lenSq).clamp(0.0, 1.0);
    final dx = px - t * bx;
    final dy = py - t * by;
    return sqrt(dx * dx + dy * dy);
  }

  /// Project [p] onto segment [a]→[b] and return the nearest LatLng.
  static LatLng _ptSegProject(LatLng p, LatLng a, LatLng b) {
    final cosLat = cos(_rad(p.latitude));
    const mLat = 111320.0;
    final mLng = 111320.0 * cosLat;

    final bx = (b.longitude - a.longitude) * mLng;
    final by = (b.latitude - a.latitude) * mLat;
    final px = (p.longitude - a.longitude) * mLng;
    final py = (p.latitude - a.latitude) * mLat;

    final lenSq = bx * bx + by * by;
    if (lenSq < 0.01) return a;

    final t = ((px * bx + py * by) / lenSq).clamp(0.0, 1.0);
    return LatLng(
      a.latitude + t * (b.latitude - a.latitude),
      a.longitude + t * (b.longitude - a.longitude),
    );
  }

  // ---- Aggregates -------------------------------------------------------

  static LatLng _centroid(List<LatLng> pts) {
    if (pts.length == 1) return pts.first;
    double lat = 0, lng = 0;
    for (final p in pts) {
      lat += p.latitude;
      lng += p.longitude;
    }
    return LatLng(lat / pts.length, lng / pts.length);
  }

  /// Diagonal of the bounding box in metres.
  static double _bboxDiameter(List<LatLng> pts) {
    if (pts.length < 2) return 0;
    double mnLa = double.infinity, mxLa = -double.infinity;
    double mnLo = double.infinity, mxLo = -double.infinity;
    for (final p in pts) {
      mnLa = min(mnLa, p.latitude);
      mxLa = max(mxLa, p.latitude);
      mnLo = min(mnLo, p.longitude);
      mxLo = max(mxLo, p.longitude);
    }
    return _haversine(mnLa, mnLo, mxLa, mxLo);
  }

  /// Circular variance of bearing values (degrees).
  /// High value ⇒ erratic direction changes (drift / jitter).
  static double _bearingVariance(List<_EnrichedPoint> pts) {
    if (pts.length < 3) return 0;
    final bs = <double>[];
    for (int i = 1; i < pts.length; i++) {
      if (pts[i].distFromPrev > 2.0) bs.add(pts[i].bearing);
    }
    if (bs.length < 2) return 0;
    double ss = 0, sc = 0;
    for (final b in bs) {
      ss += sin(_rad(b));
      sc += cos(_rad(b));
    }
    final r = sqrt(ss * ss + sc * sc) / bs.length;
    return _deg(acos(r.clamp(0.0, 1.0))) * 2;
  }

  static double _mean(Iterable<double> v) {
    if (v.isEmpty) return 0;
    return v.reduce((a, b) => a + b) / v.length;
  }

  static double _stdDev(List<double> v) {
    if (v.length < 2) return 0;
    final m = _mean(v);
    final s = v.map((x) => (x - m) * (x - m)).reduce((a, b) => a + b);
    return sqrt(s / v.length);
  }

  static double _rad(double d) => d * pi / 180;
  static double _deg(double r) => r * 180 / pi;
}

// ═══════════════════════════════════════════════════════════════════════════════
//  Internal data structures
// ═══════════════════════════════════════════════════════════════════════════════

class _EnrichedPoint {
  final LatLng position;
  final int index;
  final double snapDeviation;
  final LatLng nearestSnapped;
  final int nearestSnappedIdx;
  final double bearing;
  final double distFromPrev;

  const _EnrichedPoint({
    required this.position,
    required this.index,
    required this.snapDeviation,
    required this.nearestSnapped,
    required this.nearestSnappedIdx,
    required this.bearing,
    required this.distFromPrev,
  });
}

class _Segment {
  final List<_EnrichedPoint> points;
  SegmentType type;
  _Confidence confidence;

  _Segment({required this.points, _Confidence? confidence})
    : type = SegmentType.offRoad,
      confidence = confidence ?? _Confidence();
}

class _Confidence {
  double snapped;
  double filtered;
  double reconstructed;

  _Confidence({
    this.snapped = 0.0,
    this.filtered = 0.0,
    this.reconstructed = 0.0,
  });
}

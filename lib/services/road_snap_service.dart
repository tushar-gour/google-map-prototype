import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import '../config/env_config.dart';
import '../models/track_point.dart';

// ═══════════════════════════════════════════════════════════════════════════════
//  ROAD SNAP SERVICE — Google Roads API only
// ═══════════════════════════════════════════════════════════════════════════════

class RoadSnapService {
  final String _apiKey = EnvConfig.googleMapsApiKey;

  /// Snap a list of points to the nearest roads via Google Roads API.
  /// Applies Douglas-Peucker simplification first to reduce API calls.
  Future<List<LatLng>> snapToRoads(
    List<LatLng> points, {
    double simplifyEpsilon = 0.00003,
  }) async {
    if (points.length < 2) return points;
    if (_apiKey.isEmpty || _apiKey == 'YOUR_GOOGLE_MAPS_API_KEY_HERE') {
      debugPrint('⚠ Google Maps API key not set — skipping snap');
      return points;
    }

    try {
      final simplified = douglasPeucker(points, simplifyEpsilon);
      debugPrint(
        '🗺 Snapping ${points.length} pts → ${simplified.length} simplified → Google Roads API',
      );
      final result = await _snapViaGoogle(simplified);
      return result.isNotEmpty ? result : points;
    } catch (e) {
      debugPrint('🗺 Snap error: $e');
      return points;
    }
  }

  /// Snap TrackPoint objects and return with PointSource.snapped.
  Future<List<TrackPoint>> snapTrackPoints(List<TrackPoint> points) async {
    if (points.length < 2) return points;

    final latLngs = points.map((p) => LatLng(p.latitude, p.longitude)).toList();
    final snapped = await snapToRoads(latLngs);

    if (snapped.length == latLngs.length) {
      return List.generate(points.length, (i) {
        return points[i].copyWith(
          latitude: snapped[i].latitude,
          longitude: snapped[i].longitude,
          source: PointSource.snapped,
        );
      });
    }

    return snapped.map((s) {
      return TrackPoint(
        id: '${points.first.trackId}_snap_${s.latitude}_${s.longitude}',
        trackId: points.first.trackId,
        latitude: s.latitude,
        longitude: s.longitude,
        timestamp: points.first.timestamp,
        source: PointSource.snapped,
      );
    }).toList();
  }

  /// Call Google Roads API in batches of 100 points.
  Future<List<LatLng>> _snapViaGoogle(List<LatLng> points) async {
    final allSnapped = <LatLng>[];
    const batchSize = 100;

    for (int i = 0; i < points.length; i += batchSize) {
      final batch = points.sublist(i, min(i + batchSize, points.length));

      final pathParam = batch
          .map((p) => '${p.latitude},${p.longitude}')
          .join('|');

      final url = Uri.parse(
        'https://roads.googleapis.com/v1/snapToRoads'
        '?path=$pathParam'
        '&interpolate=true'
        '&key=$_apiKey',
      );

      final response = await http.get(url).timeout(const Duration(seconds: 15));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final snapped = data['snappedPoints'] as List<dynamic>? ?? [];
        for (final sp in snapped) {
          final loc = sp['location'];
          allSnapped.add(
            LatLng(loc['latitude'] as double, loc['longitude'] as double),
          );
        }
      } else {
        debugPrint('Google Roads API ${response.statusCode}: ${response.body}');
        allSnapped.addAll(batch);
      }
    }
    return allSnapped;
  }
}

// ── Douglas-Peucker path simplification ────────────────────────────────────

List<LatLng> douglasPeucker(List<LatLng> points, double epsilon) {
  if (points.length <= 2) return List.from(points);

  double maxDist = 0;
  int index = 0;
  final first = points.first;
  final last = points.last;

  for (int i = 1; i < points.length - 1; i++) {
    final d = _perpDist(points[i], first, last);
    if (d > maxDist) {
      maxDist = d;
      index = i;
    }
  }

  if (maxDist > epsilon) {
    final left = douglasPeucker(points.sublist(0, index + 1), epsilon);
    final right = douglasPeucker(points.sublist(index), epsilon);
    return [...left.sublist(0, left.length - 1), ...right];
  } else {
    return [first, last];
  }
}

double _perpDist(LatLng point, LatLng a, LatLng b) {
  final dx = b.longitude - a.longitude;
  final dy = b.latitude - a.latitude;
  if (dx == 0 && dy == 0) {
    final ddx = point.longitude - a.longitude;
    final ddy = point.latitude - a.latitude;
    return sqrt(ddx * ddx + ddy * ddy);
  }
  final t =
      ((point.longitude - a.longitude) * dx +
          (point.latitude - a.latitude) * dy) /
      (dx * dx + dy * dy);
  final ct = t.clamp(0.0, 1.0);
  final nearLng = a.longitude + ct * dx;
  final nearLat = a.latitude + ct * dy;
  final ddx = point.longitude - nearLng;
  final ddy = point.latitude - nearLat;
  return sqrt(ddx * ddx + ddy * ddy);
}

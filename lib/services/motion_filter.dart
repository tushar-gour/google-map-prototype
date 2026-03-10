import 'dart:math';
import 'package:flutter/foundation.dart';
import '../models/track_point.dart';
import '../config/env_config.dart';
import 'kalman_filter.dart';
import 'edge_case_manager.dart';

//

//

class MotionFilterService {
  double maxAccuracy;
  double maxSpeedMps;
  double maxAccelMps2;
  double maxBearingRateDegPerSec;
  double minDistanceMeters;
  int medianWindowSize;
  int movingAverageWindow;

  TrackPoint? _lastAccepted;
  double? _lastBearing;
  double? _lastSpeed;
  int _consecutiveRejects = 0;
  static const int _maxConsecutiveRejects = 25;

  final List<TrackPoint> _recentWindow = [];

  final List<_LatLng> _maBuffer = [];

  final KalmanFilter2D _kalman;

  final StopDetector _stopDetector = StopDetector();
  final EdgeCaseManager _edgeCaseManager = EdgeCaseManager();

  /// Track whether we already emitted the anchor point for the current stop
  bool _anchorEmitted = false;

  int totalProcessed = 0;
  int accepted = 0;
  int rejectedAccuracy = 0;
  int rejectedTimestamp = 0;
  int rejectedDuplicate = 0;
  int rejectedSpeed = 0;
  int rejectedAcceleration = 0;
  int rejectedBearing = 0;
  int rejectedMedian = 0;
  int frozenByStop = 0;
  int suppressedByUserMode = 0;
  int suppressedBySignalLoss = 0;
  int suppressedByBuilding = 0;

  TransportMode _detectedMode = TransportMode.unknown;
  final List<double> _recentSpeeds = [];

  MotionFilterService({
    this.maxAccuracy = EnvConfig.maxAccuracyMeters,
    this.maxSpeedMps = EnvConfig.maxSpeedMps,
    this.maxAccelMps2 = EnvConfig.maxAccelerationMps2,
    this.maxBearingRateDegPerSec = EnvConfig.maxBearingChangeDegPerSec,
    this.minDistanceMeters = EnvConfig.minDistanceMeters,
    this.medianWindowSize = EnvConfig.medianWindowSize,
    this.movingAverageWindow = EnvConfig.movingAverageWindow,
  }) : _kalman = KalmanFilter2D(
         processNoise: EnvConfig.kalmanProcessNoise / 100000,
         measurementNoise: EnvConfig.kalmanMeasurementNoise / 100000,
       );

  TransportMode get detectedMode => _detectedMode;

  TrackPoint? process(TrackPoint raw) {
    totalProcessed++;

    // ── EC2/EC17: User-activated mode suppression ──────────────────────────
    if (_edgeCaseManager.shouldSuppressGps) {
      suppressedByUserMode++;
      return null;
    }

    // ── EC7/EC16: Signal loss / tunnel detection ───────────────────────────
    final signalStatus = _edgeCaseManager.updateSignalStatus(raw);
    if (signalStatus == SignalStatus.noSignal) {
      suppressedBySignalLoss++;
      return null;
    }

    // ── EC6: Building entry/exit detection ─────────────────────────────────
    final inBuilding = _edgeCaseManager.checkBuildingEntry(raw);
    if (inBuilding) {
      suppressedByBuilding++;
      return null;
    }

    if (raw.accuracy > maxAccuracy && raw.accuracy > 0) {
      rejectedAccuracy++;
      _consecutiveRejects++;
      debugPrint('🚫 [S1 Accuracy] ${raw.accuracy.toStringAsFixed(1)}m');
      return null;
    }

    if (_lastAccepted != null) {
      final dtMs = raw.timestamp
          .difference(_lastAccepted!.timestamp)
          .inMilliseconds;
      if (dtMs <= 0) {
        rejectedTimestamp++;
        _consecutiveRejects++;
        debugPrint('🚫 [S2 Timestamp] dtMs=$dtMs');
        return null;
      }
      if (dtMs < 200) {
        rejectedTimestamp++;
        return null;
      }
    }

    if (_lastAccepted != null &&
        raw.latitude == _lastAccepted!.latitude &&
        raw.longitude == _lastAccepted!.longitude) {
      rejectedDuplicate++;
      return null;
    }

    double computedSpeed = 0;
    double dist = 0;
    double dtSec = 0;
    if (_lastAccepted != null) {
      dtSec =
          raw.timestamp.difference(_lastAccepted!.timestamp).inMilliseconds /
          1000.0;
      dist = _haversine(
        _lastAccepted!.latitude,
        _lastAccepted!.longitude,
        raw.latitude,
        raw.longitude,
      );
      computedSpeed = dtSec > 0 ? dist / dtSec : 0;

      final effectiveMaxSpeed = _getMaxSpeedForMode();
      if (computedSpeed > effectiveMaxSpeed &&
          _consecutiveRejects < _maxConsecutiveRejects) {
        rejectedSpeed++;
        _consecutiveRejects++;
        debugPrint(
          '🚫 [S4 Speed] ${computedSpeed.toStringAsFixed(1)} m/s = '
          '${(computedSpeed * 3.6).toStringAsFixed(0)} km/h '
          '(max ${(effectiveMaxSpeed * 3.6).toStringAsFixed(0)} km/h)',
        );
        return null;
      }
    }

    if (_lastSpeed != null && dtSec > 0) {
      final accel = (computedSpeed - _lastSpeed!).abs() / dtSec;
      if (accel > maxAccelMps2 &&
          _consecutiveRejects < _maxConsecutiveRejects) {
        rejectedAcceleration++;
        _consecutiveRejects++;
        debugPrint(
          '🚫 [S5 Accel] ${accel.toStringAsFixed(1)} m/s² '
          '(max $maxAccelMps2)',
        );
        return null;
      }
    }

    if (_lastAccepted != null && _lastBearing != null && dist > 10.0) {
      final newBearing = _bearing(
        _lastAccepted!.latitude,
        _lastAccepted!.longitude,
        raw.latitude,
        raw.longitude,
      );
      if (dtSec > 0) {
        final bearingRate = _angleDiff(newBearing, _lastBearing!) / dtSec;

        if (bearingRate > maxBearingRateDegPerSec &&
            computedSpeed > 2.0 &&
            _consecutiveRejects < _maxConsecutiveRejects) {
          rejectedBearing++;
          _consecutiveRejects++;
          debugPrint('🚫 [S6 Bearing] ${bearingRate.toStringAsFixed(1)}°/s');
          return null;
        }
      }
    }

    _recentWindow.add(raw);
    if (_recentWindow.length > medianWindowSize) {
      _recentWindow.removeAt(0);
    }
    if (_recentWindow.length >= 3) {
      final medLat = _median(_recentWindow.map((p) => p.latitude).toList());
      final medLng = _median(_recentWindow.map((p) => p.longitude).toList());
      final devFromMedian = _haversine(
        raw.latitude,
        raw.longitude,
        medLat,
        medLng,
      );

      final threshold = max(raw.accuracy * 3, 50.0);
      if (devFromMedian > threshold &&
          _consecutiveRejects < _maxConsecutiveRejects) {
        rejectedMedian++;
        _consecutiveRejects++;
        debugPrint(
          '🚫 [S7 Median] deviation ${devFromMedian.toStringAsFixed(1)}m '
          '(threshold ${threshold.toStringAsFixed(0)}m)',
        );
        return null;
      }
    }

    final smoothed = _kalman.update(
      raw.latitude,
      raw.longitude,
      raw.timestamp,
      raw.accuracy,
    );

    // ---- Stop detection: use GPS-reported speed, NOT position-derived ----
    // GPS hardware reports speed ≈ 0 when stationary even though positions
    // jitter by several metres. Position-derived computedSpeed is inflated
    // by that noise and never drops below the threshold.
    // Use the lower of GPS speed and computed speed for best detection.
    final gpsSpeed = raw.speed.abs(); // GPS-reported speed
    final stopSpeed = min(gpsSpeed, computedSpeed);
    final isStopped = _stopDetector.update(
      smoothed.lat,
      smoothed.lng,
      stopSpeed,
      raw.timestamp,
    );

    double finalLat, finalLng;
    if (isStopped && _lastAccepted != null) {
      // If we already emitted the anchor point, just skip — don't create
      // duplicate points or accumulate phantom distance.
      if (_anchorEmitted) {
        frozenByStop++;
        return null;
      }

      // First stop point — emit the anchor once
      finalLat = _stopDetector.anchorLat;
      finalLng = _stopDetector.anchorLng;
      _anchorEmitted = true;
      frozenByStop++;
    } else {
      finalLat = smoothed.lat;
      finalLng = smoothed.lng;
      if (!isStopped) {
        _anchorEmitted = false; // reset when moving
      }
    }

    // ── EC11: Turn-aware moving average ──────────────────────────────────
    // Clear MA buffer when bearing changes sharply so the average doesn't
    // drag the path through the building at corners.
    bool atTurn = false;
    if (_lastAccepted != null && dist > 3.0) {
      final newBearing = _bearing(
        _lastAccepted!.latitude,
        _lastAccepted!.longitude,
        finalLat,
        finalLng,
      );
      atTurn = _edgeCaseManager.isSharpTurn(newBearing);
      if (atTurn) {
        _maBuffer.clear();
        debugPrint('🔄 Turn detected — MA buffer cleared');
      }
    }

    _maBuffer.add(_LatLng(finalLat, finalLng));
    if (_maBuffer.length > movingAverageWindow) {
      _maBuffer.removeAt(0);
    }
    if (_maBuffer.length >= 2) {
      finalLat =
          _maBuffer.map((p) => p.lat).reduce((a, b) => a + b) /
          _maBuffer.length;
      finalLng =
          _maBuffer.map((p) => p.lng).reduce((a, b) => a + b) /
          _maBuffer.length;
    }

    // ── EC14: Adaptive min distance per transport mode ─────────────────
    // ── EC11: Halve min distance at turns to capture the apex ──────────
    final effectiveMinDist = _edgeCaseManager.getEffectiveMinDistance(
      _detectedMode,
      atTurn,
    );
    if (_lastAccepted != null) {
      final finalDist = _haversine(
        _lastAccepted!.latitude,
        _lastAccepted!.longitude,
        finalLat,
        finalLng,
      );
      if (finalDist < effectiveMinDist &&
          _consecutiveRejects < _maxConsecutiveRejects) {
        return null;
      }
    }

    if (_lastAccepted != null) {
      _lastBearing = _bearing(
        _lastAccepted!.latitude,
        _lastAccepted!.longitude,
        finalLat,
        finalLng,
      );
    }
    _lastSpeed = computedSpeed;

    final filtered = raw.copyWith(
      latitude: finalLat,
      longitude: finalLng,
      speed: computedSpeed,
      isFiltered: true,
      source: PointSource.filtered,
    );

    _lastAccepted = filtered;
    _consecutiveRejects = 0;
    accepted++;

    _updateTransportMode(computedSpeed);

    return filtered;
  }

  void _updateTransportMode(double speedMps) {
    _recentSpeeds.add(speedMps);
    if (_recentSpeeds.length > 20) _recentSpeeds.removeAt(0);
    if (_recentSpeeds.length < 5) return;

    final avgSpeed =
        _recentSpeeds.reduce((a, b) => a + b) / _recentSpeeds.length;

    if (avgSpeed < EnvConfig.stopSpeedThresholdMps) {
      _detectedMode = TransportMode.stationary;
    } else if (avgSpeed < EnvConfig.maxWalkSpeedMps) {
      _detectedMode = TransportMode.walking;
    } else if (avgSpeed < EnvConfig.maxCycleSpeedMps) {
      _detectedMode = TransportMode.cycling;
    } else {
      _detectedMode = TransportMode.vehicle;
    }
  }

  double _getMaxSpeedForMode() {
    switch (_detectedMode) {
      case TransportMode.walking:
        return EnvConfig.maxWalkSpeedMps * 2;
      case TransportMode.cycling:
        return EnvConfig.maxCycleSpeedMps * 1.5;
      case TransportMode.vehicle:
        return EnvConfig.maxVehicleSpeedMps;
      default:
        return maxSpeedMps;
    }
  }

  void reset() {
    _lastAccepted = null;
    _lastBearing = null;
    _lastSpeed = null;
    _consecutiveRejects = 0;
    _anchorEmitted = false;
    _recentWindow.clear();
    _maBuffer.clear();
    _kalman.reset();
    _stopDetector.reset();
    _edgeCaseManager.reset();
    _recentSpeeds.clear();
    _detectedMode = TransportMode.unknown;
    totalProcessed = 0;
    accepted = 0;
    rejectedAccuracy = 0;
    rejectedTimestamp = 0;
    rejectedDuplicate = 0;
    rejectedSpeed = 0;
    rejectedAcceleration = 0;
    rejectedBearing = 0;
    rejectedMedian = 0;
    frozenByStop = 0;
    suppressedByUserMode = 0;
    suppressedBySignalLoss = 0;
    suppressedByBuilding = 0;
  }

  Map<String, int> get stats => {
    'totalProcessed': totalProcessed,
    'accepted': accepted,
    'rejectedAccuracy': rejectedAccuracy,
    'rejectedTimestamp': rejectedTimestamp,
    'rejectedDuplicate': rejectedDuplicate,
    'rejectedSpeed': rejectedSpeed,
    'rejectedAcceleration': rejectedAcceleration,
    'rejectedBearing': rejectedBearing,
    'rejectedMedian': rejectedMedian,
    'frozenByStop': frozenByStop,
    'suppressedByUserMode': suppressedByUserMode,
    'suppressedBySignalLoss': suppressedBySignalLoss,
    'suppressedByBuilding': suppressedByBuilding,
  };

  static double _haversine(double lat1, double lng1, double lat2, double lng2) {
    const R = 6371000.0;
    final dLat = _rad(lat2 - lat1);
    final dLng = _rad(lng2 - lng1);
    final a =
        sin(dLat / 2) * sin(dLat / 2) +
        cos(_rad(lat1)) * cos(_rad(lat2)) * sin(dLng / 2) * sin(dLng / 2);
    return R * 2 * atan2(sqrt(a), sqrt(1 - a));
  }

  static double distanceBetween(
    double lat1,
    double lng1,
    double lat2,
    double lng2,
  ) => _haversine(lat1, lng1, lat2, lng2);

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

  static double _median(List<double> values) {
    final sorted = List<double>.from(values)..sort();
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) return sorted[mid];
    return (sorted[mid - 1] + sorted[mid]) / 2;
  }

  static double _rad(double d) => d * pi / 180;
  static double _deg(double r) => r * 180 / pi;
}

class StopDetector {
  double _anchorLat = 0;
  double _anchorLng = 0;
  int _slowCount = 0;
  bool _isStopped = false;

  double get anchorLat => _anchorLat;
  double get anchorLng => _anchorLng;
  bool get isStopped => _isStopped;

  bool update(double lat, double lng, double speedMps, DateTime timestamp) {
    if (speedMps < EnvConfig.stopSpeedThresholdMps) {
      _slowCount++;
      // Detect stops after just 2 slow readings (fast since we now
      // use GPS-reported speed which is reliable at 0).
      if (_slowCount >= 2 && !_isStopped) {
        _isStopped = true;
        _anchorLat = lat;
        _anchorLng = lng;
        debugPrint('⏸ Stop detected — anchoring at ($lat, $lng)');
      }
    } else {
      if (_isStopped) {
        debugPrint('▶ Movement resumed');
      }
      _slowCount = 0;
      _isStopped = false;
    }
    return _isStopped;
  }

  void reset() {
    _slowCount = 0;
    _isStopped = false;
    _anchorLat = 0;
    _anchorLng = 0;
  }
}

class _LatLng {
  final double lat;
  final double lng;
  const _LatLng(this.lat, this.lng);
}

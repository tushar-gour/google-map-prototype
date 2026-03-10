import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../config/env_config.dart';
import '../models/track_point.dart';

/// Centralised edge-case detector and state manager.
///
/// Handles:
///  EC1  — Stationary user (GPS drift → anchor)
///  EC2  — Metro mode (user-marked boarding/alighting)
///  EC3  — Tall buildings / urban canyon (accuracy degradation)
///  EC4  — Mid-road crossing detection
///  EC5  — Sidewalk offset detection
///  EC6  — Building entry/exit detection
///  EC7  — Tunnel / underpass (signal loss)
///  EC8  — Flyover vs road below (altitude ambiguity — logged only)
///  EC9  — GPS cold-start warm-up (handled by LocationService)
///  EC10 — Narrow parallel streets (handled by Directions snap)
///  EC11 — Sharp turn corner cutting (turn-aware filter)
///  EC12 — Park / off-road detection
///  EC13 — Phone in pocket (handled by existing filter)
///  EC14 — Mode switch mid-trip (adaptive min distance)
///  EC15 — Budget phone GPS (forceLocationManager=false)
///  EC16 — Connection lost (offline queue + gap bridging)
///  EC17 — Long manual stop (user-marked)
class EdgeCaseManager {
  // ── Singleton ────────────────────────────────────────────────────────────
  static final EdgeCaseManager _instance = EdgeCaseManager._();
  factory EdgeCaseManager() => _instance;
  EdgeCaseManager._();

  // ═══════════════════════════════════════════════════════════════════════════
  //  USER-ACTIVATED MODES (EC2, EC17)
  // ═══════════════════════════════════════════════════════════════════════════
  UserTrackingMode _userMode = UserTrackingMode.normal;
  UserTrackingMode get userMode => _userMode;

  /// EC2: Metro boarding — store boarding point, pause GPS tracking
  LatLng? _metroBoardingPoint;
  LatLng? get metroBoardingPoint => _metroBoardingPoint;

  /// EC17: Manual stop — store the anchor and suppress path
  LatLng? _manualStopAnchor;
  LatLng? get manualStopAnchor => _manualStopAnchor;
  DateTime? _manualStopTime;

  /// Start metro mode — user marks boarding
  void startMetroMode(LatLng currentPosition) {
    _userMode = UserTrackingMode.metro;
    _metroBoardingPoint = currentPosition;
    debugPrint('🚇 Metro mode ON — boarded at $currentPosition');
  }

  /// End metro mode — user marks alighting, returns the two endpoints
  /// so the controller can draw a straight line between them.
  ({LatLng boarding, LatLng alighting}) endMetroMode(LatLng currentPosition) {
    final boarding = _metroBoardingPoint ?? currentPosition;
    _userMode = UserTrackingMode.normal;
    _metroBoardingPoint = null;
    debugPrint('🚇 Metro mode OFF — alighted at $currentPosition');
    return (boarding: boarding, alighting: currentPosition);
  }

  /// Start manual stop — user marks they are stopped (EC17)
  void startManualStop(LatLng currentPosition) {
    _userMode = UserTrackingMode.manualStop;
    _manualStopAnchor = currentPosition;
    _manualStopTime = DateTime.now();
    debugPrint('⏸ Manual stop ON at $currentPosition');
  }

  /// End manual stop — user marks they are moving again
  void endManualStop() {
    _userMode = UserTrackingMode.normal;
    _manualStopAnchor = null;
    _manualStopTime = null;
    debugPrint('▶ Manual stop OFF — resumed');
  }

  Duration? get manualStopDuration => _manualStopTime != null
      ? DateTime.now().difference(_manualStopTime!)
      : null;

  /// Whether GPS points should be suppressed (metro or manual stop active)
  bool get shouldSuppressGps =>
      _userMode == UserTrackingMode.metro ||
      _userMode == UserTrackingMode.manualStop;

  // ═══════════════════════════════════════════════════════════════════════════
  //  SIGNAL LOSS / TUNNEL DETECTION (EC7, EC16)
  // ═══════════════════════════════════════════════════════════════════════════
  DateTime? _lastGoodFixTime;
  LatLng? _lastGoodFixPosition;
  bool _inSignalLoss = false;
  bool get inSignalLoss => _inSignalLoss;
  LatLng? get lastGoodFixPosition => _lastGoodFixPosition;

  /// Called every time we get a GPS reading. Detects signal gaps.
  SignalStatus updateSignalStatus(TrackPoint point) {
    final now = point.timestamp;

    // Very poor accuracy = signal degraded
    if (point.accuracy > EnvConfig.signalLossAccuracyThreshold) {
      if (!_inSignalLoss && _lastGoodFixTime != null) {
        _inSignalLoss = true;
        debugPrint(
          '📡 Signal loss detected — accuracy=${point.accuracy.toStringAsFixed(0)}m',
        );
        return SignalStatus.lostSignal;
      }
      return SignalStatus.noSignal;
    }

    // Check time gap from last good fix
    if (_lastGoodFixTime != null) {
      final gap = now.difference(_lastGoodFixTime!);
      if (gap > EnvConfig.gpsGapThreshold && _inSignalLoss) {
        // We just regained signal after a gap
        _inSignalLoss = false;
        final result = SignalStatus.regainedAfterGap;
        _lastGoodFixTime = now;
        _lastGoodFixPosition = LatLng(point.latitude, point.longitude);
        debugPrint('📡 Signal regained after ${gap.inSeconds}s gap');
        return result;
      }
    }

    // Normal good fix
    if (_inSignalLoss) {
      _inSignalLoss = false;
      debugPrint('📡 Signal restored');
    }
    _lastGoodFixTime = now;
    _lastGoodFixPosition = LatLng(point.latitude, point.longitude);
    return SignalStatus.good;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  BUILDING ENTRY/EXIT DETECTION (EC6)
  // ═══════════════════════════════════════════════════════════════════════════
  bool _inBuilding = false;
  bool get inBuilding => _inBuilding;
  int _degradedAccuracyCount = 0;
  double _preEntryAccuracy = 10.0;

  /// Returns true if we think the user entered a building.
  /// Detection: accuracy degrades significantly + speed drops to near zero.
  bool checkBuildingEntry(TrackPoint point) {
    if (_inBuilding) {
      // Check if exiting: accuracy improves back to pre-entry level
      if (point.accuracy < _preEntryAccuracy * 1.5 &&
          point.accuracy < EnvConfig.maxAccuracyMeters) {
        _inBuilding = false;
        _degradedAccuracyCount = 0;
        debugPrint(
          '🏢 Building EXIT detected — accuracy restored to ${point.accuracy.toStringAsFixed(0)}m',
        );
        return false;
      }
      return true; // still inside
    }

    // Not in building — check for entry
    if (point.accuracy > EnvConfig.maxAccuracyMeters && point.speed < 1.0) {
      _degradedAccuracyCount++;
      if (_degradedAccuracyCount >= 3) {
        _inBuilding = true;
        debugPrint(
          '🏢 Building ENTRY detected — accuracy=${point.accuracy.toStringAsFixed(0)}m, speed=${point.speed.toStringAsFixed(1)}m/s',
        );
        return true;
      }
    } else {
      _degradedAccuracyCount = max(0, _degradedAccuracyCount - 1);
      _preEntryAccuracy = point.accuracy;
    }
    return false;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  ADAPTIVE MIN DISTANCE (EC14: mode switch)
  // ═══════════════════════════════════════════════════════════════════════════
  double getMinDistanceForMode(TransportMode mode) {
    switch (mode) {
      case TransportMode.walking:
        return EnvConfig.minDistanceWalking;
      case TransportMode.cycling:
        return EnvConfig.minDistanceCycling;
      case TransportMode.vehicle:
        return EnvConfig.minDistanceVehicle;
      case TransportMode.stationary:
        return EnvConfig.minDistanceWalking;
      case TransportMode.unknown:
        return EnvConfig.minDistanceMeters;
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  TURN-AWARE MIN DISTANCE (EC11: sharp turns)
  // ═══════════════════════════════════════════════════════════════════════════
  double? _prevBearing;

  /// Returns true if the bearing change indicates a sharp turn.
  bool isSharpTurn(double currentBearing) {
    if (_prevBearing == null) {
      _prevBearing = currentBearing;
      return false;
    }
    final diff = _angleDiff(currentBearing, _prevBearing!);
    _prevBearing = currentBearing;
    return diff > EnvConfig.turnBearingThreshold;
  }

  /// Get the effective min distance, halved during sharp turns.
  double getEffectiveMinDistance(TransportMode mode, bool atTurn) {
    final base = getMinDistanceForMode(mode);
    return atTurn ? base * EnvConfig.turnMinDistanceMultiplier : base;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  GAP BRIDGING (EC7: tunnel, EC16: connection lost)
  // ═══════════════════════════════════════════════════════════════════════════

  /// When signal is regained after a gap, bridge the gap with a straight
  /// line from last good position to current position.
  List<LatLng> bridgeGap(LatLng from, LatLng to) {
    // Simple straight line — the hybrid path service will later
    // decide whether to snap this to road or keep it as-is.
    debugPrint('🌉 Bridging gap: $from → $to');
    return [from, to];
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  RESET
  // ═══════════════════════════════════════════════════════════════════════════
  void reset() {
    _userMode = UserTrackingMode.normal;
    _metroBoardingPoint = null;
    _manualStopAnchor = null;
    _manualStopTime = null;
    _lastGoodFixTime = null;
    _lastGoodFixPosition = null;
    _inSignalLoss = false;
    _inBuilding = false;
    _degradedAccuracyCount = 0;
    _preEntryAccuracy = 10.0;
    _prevBearing = null;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  GEOMETRY HELPERS
  // ═══════════════════════════════════════════════════════════════════════════
  static double _angleDiff(double a, double b) {
    double d = (a - b).abs() % 360;
    return d > 180 ? 360 - d : d;
  }
}

/// Signal quality status returned by updateSignalStatus.
enum SignalStatus { good, lostSignal, noSignal, regainedAfterGap }

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import '../models/track_point.dart';
import '../config/env_config.dart';
import 'package:uuid/uuid.dart';

/// GPS signal quality level
enum GpsSignalQuality { none, poor, fair, good, excellent }

class LocationService {
  static final LocationService _instance = LocationService._();
  factory LocationService() => _instance;
  LocationService._();

  final _uuid = const Uuid();

  StreamSubscription<Position>? _positionSub;
  final _controller = StreamController<TrackPoint>.broadcast();

  String _currentTrackId = '';
  bool _isListening = false;
  bool _isWarmedUp = false;

  /// Warm-up state: collect samples before accepting
  final List<Position> _warmupSamples = [];
  static const int _warmupMinSamples = EnvConfig.warmupMinSamples;
  static const int _warmupMaxSamples = EnvConfig.warmupMaxSamples;
  static const double _warmupTargetAccuracy = EnvConfig.maxAccuracyMeters;
  DateTime? _warmupStartTime;
  static const Duration _warmupTimeout = EnvConfig.warmupTimeout;

  /// Current GPS accuracy (latest reading)
  double _currentAccuracy = 999.0;
  final int _satelliteCount = 0;
  GpsSignalQuality _signalQuality = GpsSignalQuality.none;
  bool _isPreciseMode = true;

  bool get isListening => _isListening;
  bool get isWarmedUp => _isWarmedUp;
  double get currentAccuracy => _currentAccuracy;
  int get satelliteCount => _satelliteCount;
  GpsSignalQuality get signalQuality => _signalQuality;
  bool get isPreciseMode => _isPreciseMode;

  Stream<TrackPoint> get positionStream => _controller.stream;

  Future<String?> ensurePermissions() async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      return 'Location services are disabled. Please enable them.';
    }

    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
      if (perm == LocationPermission.denied) {
        return 'Location permission denied.';
      }
    }
    if (perm == LocationPermission.deniedForever) {
      return 'Location permission permanently denied. Open app settings.';
    }

    return null;
  }

  /// Check if device is in Precise or Approximate location mode
  Future<void> checkLocationAccuracyStatus() async {
    try {
      final status = await Geolocator.getLocationAccuracy();
      _isPreciseMode = status == LocationAccuracyStatus.precise;
      if (!_isPreciseMode) {
        debugPrint(
          '⚠️ Location accuracy is APPROXIMATE — '
          'GPS will be degraded. Ask user to enable Precise location.',
        );
      } else {
        debugPrint('✅ Location accuracy is PRECISE');
      }
    } catch (e) {
      debugPrint('⚠️ Could not check location accuracy status: $e');
      _isPreciseMode = true; // assume fine
    }
  }

  Future<void> startListening(String trackId) async {
    if (_isListening) return;

    _currentTrackId = trackId;
    _isListening = true;
    _isWarmedUp = false;
    _warmupSamples.clear();
    _warmupStartTime = DateTime.now();
    _currentAccuracy = 999.0;
    _signalQuality = GpsSignalQuality.none;

    // Check precision mode before starting
    await checkLocationAccuracyStatus();

    // Pre-seed position cache by requesting a single fix
    try {
      final lastKnown = await Geolocator.getLastKnownPosition();
      if (lastKnown != null) {
        debugPrint(
          '📍 Last known position: '
          '(${lastKnown.latitude}, ${lastKnown.longitude}) '
          'acc=${lastKnown.accuracy}m',
        );
      }
    } catch (_) {}

    late final LocationSettings settings;

    if (defaultTargetPlatform == TargetPlatform.android) {
      settings = AndroidSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
        forceLocationManager: false,
        // ---- 1s interval: 3x more samples for Kalman filter ----
        intervalDuration: const Duration(seconds: 1),
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'Location Tracker',
          notificationText: 'Tracking your route in the background',
          notificationIcon: AndroidResource(
            name: 'ic_launcher',
            defType: 'mipmap',
          ),
          enableWakeLock: true,
          setOngoing: true,
        ),
      );
    } else if (defaultTargetPlatform == TargetPlatform.iOS) {
      settings = AppleSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
        activityType: ActivityType.fitness,
        pauseLocationUpdatesAutomatically: false,
        showBackgroundLocationIndicator: true,
        allowBackgroundLocationUpdates: true,
      );
    } else {
      settings = const LocationSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
      );
    }

    _positionSub = Geolocator.getPositionStream(locationSettings: settings)
        .listen(
          _onPosition,
          onError: (error) {
            debugPrint('⚠ LocationService stream error: $error');
          },
        );

    debugPrint('📍 LocationService: started listening (track=$trackId)');
    debugPrint('📍 GPS warm-up phase started — waiting for satellite lock…');
  }

  void _onPosition(Position pos) {
    // Always update live accuracy/signal metrics
    _currentAccuracy = pos.accuracy;
    _updateSignalQuality(pos);

    // ---------- WARM-UP PHASE ----------
    if (!_isWarmedUp) {
      _warmupSamples.add(pos);

      final elapsed = DateTime.now().difference(_warmupStartTime!);
      final hasGoodSample = pos.accuracy <= _warmupTargetAccuracy;
      final hasEnoughSamples = _warmupSamples.length >= _warmupMinSamples;
      final timedOut = elapsed > _warmupTimeout;
      final tooManySamples = _warmupSamples.length >= _warmupMaxSamples;

      debugPrint(
        '🛰 Warm-up sample ${_warmupSamples.length}: '
        'acc=${pos.accuracy.toStringAsFixed(1)}m '
        'speed=${pos.speed.toStringAsFixed(1)}m/s '
        '(target: <${_warmupTargetAccuracy}m, '
        'elapsed: ${elapsed.inSeconds}s)',
      );

      // End warm-up when: enough samples with at least one good one,
      // or timeout reached, or max samples collected
      if ((hasEnoughSamples && hasGoodSample) || timedOut || tooManySamples) {
        _finalizeWarmup();
      }
      return;
    }

    // ---------- NORMAL TRACKING ----------
    _emitTrackPoint(pos);
  }

  void _finalizeWarmup() {
    _isWarmedUp = true;

    // Pick the best sample (lowest accuracy value = most accurate)
    _warmupSamples.sort((a, b) => a.accuracy.compareTo(b.accuracy));
    final bestSample = _warmupSamples.first;

    debugPrint(
      '✅ GPS warm-up complete! '
      'Best sample: acc=${bestSample.accuracy.toStringAsFixed(1)}m '
      'out of ${_warmupSamples.length} samples. '
      'Emitting best as first point.',
    );

    // Emit the best warm-up sample as the starting point
    _emitTrackPoint(bestSample);

    // Also emit any other warm-up samples that meet the accuracy threshold
    // so the Kalman filter has data to converge on
    for (int i = 1; i < _warmupSamples.length; i++) {
      if (_warmupSamples[i].accuracy <= _warmupTargetAccuracy) {
        _emitTrackPoint(_warmupSamples[i]);
      }
    }

    _warmupSamples.clear();
  }

  void _emitTrackPoint(Position pos) {
    final point = TrackPoint(
      id: _uuid.v4(),
      trackId: _currentTrackId,
      latitude: pos.latitude,
      longitude: pos.longitude,
      altitude: pos.altitude,
      accuracy: pos.accuracy,
      speed: pos.speed,
      heading: pos.heading,
      timestamp: pos.timestamp,
      source: PointSource.raw,
    );
    _controller.add(point);
  }

  void _updateSignalQuality(Position pos) {
    final acc = pos.accuracy;
    if (acc <= 5) {
      _signalQuality = GpsSignalQuality.excellent;
    } else if (acc <= 15) {
      _signalQuality = GpsSignalQuality.good;
    } else if (acc <= 30) {
      _signalQuality = GpsSignalQuality.fair;
    } else if (acc <= 100) {
      _signalQuality = GpsSignalQuality.poor;
    } else {
      _signalQuality = GpsSignalQuality.none;
    }
  }

  Future<void> stopListening() async {
    await _positionSub?.cancel();
    _positionSub = null;
    _isListening = false;
    _isWarmedUp = false;
    _warmupSamples.clear();
    _signalQuality = GpsSignalQuality.none;
    _currentAccuracy = 999.0;
    debugPrint('📍 LocationService: stopped listening');
  }

  Future<Position> getCurrentPosition() async {
    return Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.bestForNavigation,
      ),
    );
  }

  Future<void> dispose() async {
    await stopListening();
    await _controller.close();
  }
}

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:uuid/uuid.dart';
import '../models/track_point.dart';
import '../config/env_config.dart';
import '../services/location_service.dart';
import '../services/motion_filter.dart';
import '../services/road_snap_service.dart';
import '../services/hybrid_path_service.dart';
import '../storage/storage_repository.dart';
import '../sync/sync_manager.dart';

class TrackingController extends ChangeNotifier {
  final LocationService _locationService = LocationService();
  final MotionFilterService _motionFilter = MotionFilterService();
  final RoadSnapService _roadSnapService = RoadSnapService();
  final HybridPathService _hybridPathService = HybridPathService();
  final StorageRepository _storage = StorageRepository();
  final SyncManager _syncManager = SyncManager();
  final _uuid = const Uuid();

  TrackMeta? _currentTrack;
  bool _isTracking = false;
  bool _isSnapping = false;

  final List<LatLng> _rawPoints = [];
  final List<LatLng> _filteredPoints = [];
  List<LatLng> _snappedPoints = [];
  List<LatLng> _bestPoints = [];

  double _totalDistanceM = 0;
  StreamSubscription<TrackPoint>? _locationSub;
  Timer? _gpsStatusTimer;

  bool get isTracking => _isTracking;
  bool get isSnapping => _isSnapping;
  List<LatLng> get rawPoints => List.unmodifiable(_rawPoints);
  List<LatLng> get filteredPoints => List.unmodifiable(_filteredPoints);
  List<LatLng> get snappedPoints => List.unmodifiable(_snappedPoints);
  List<LatLng> get bestPoints => List.unmodifiable(_bestPoints);
  double get totalDistanceM => _totalDistanceM;
  TrackMeta? get currentTrack => _currentTrack;
  TransportMode get detectedMode => _motionFilter.detectedMode;
  Map<String, int> get filterStats => _motionFilter.stats;
  String? _lastSyncError;

  bool get isOnline => _syncManager.isOnline;
  int get pendingSyncCount => _syncManager.pendingCount;
  String? get lastSyncError => _lastSyncError;

  /// GPS status properties
  bool get isGpsWarming =>
      _locationService.isListening && !_locationService.isWarmedUp;
  double get currentGpsAccuracy => _locationService.currentAccuracy;
  GpsSignalQuality get gpsSignalQuality => _locationService.signalQuality;
  bool get isPreciseLocationMode => _locationService.isPreciseMode;

  String get distanceText {
    final km = _totalDistanceM / 1000;
    if (km >= 1) return '${km.toStringAsFixed(2)} km';
    return '${_totalDistanceM.toStringAsFixed(0)} m';
  }

  String get durationText {
    if (_currentTrack == null) return '00:00';
    final dur = DateTime.now().difference(_currentTrack!.startTime);
    final h = dur.inHours;
    final m = dur.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = dur.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  String get modeText {
    switch (_motionFilter.detectedMode) {
      case TransportMode.walking:
        return '🚶 Walking';
      case TransportMode.cycling:
        return '🚴 Cycling';
      case TransportMode.vehicle:
        return '🚗 Vehicle';
      case TransportMode.stationary:
        return '⏸ Stationary';
      default:
        return '—';
    }
  }

  Future<void> init() async {
    await _storage.init();
    await _syncManager.init();

    _syncManager.onSyncProgress = (synced, remaining) {
      debugPrint('🔄 Sync progress: $synced synced, $remaining remaining');
      notifyListeners();
    };

    _syncManager.onSyncError = (error) {
      debugPrint('🔄 Sync error: $error');
      _lastSyncError = error;
      notifyListeners();
    };

    debugPrint('🎮 TrackingController initialized');
  }

  Future<String?> startTracking() async {
    final error = await _locationService.ensurePermissions();
    if (error != null) return error;

    _motionFilter.reset();
    _rawPoints.clear();
    _filteredPoints.clear();
    _snappedPoints.clear();
    _bestPoints.clear();
    _totalDistanceM = 0;

    final trackId = _uuid.v4();
    _currentTrack = TrackMeta(trackId: trackId, startTime: DateTime.now());
    await _storage.saveTrackMeta(_currentTrack!);

    await _locationService.startListening(trackId);

    _locationSub = _locationService.positionStream.listen(_onRawPoint);

    // Poll GPS status during warm-up (update UI every 500ms)
    _gpsStatusTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      notifyListeners();
      // Stop polling once warmed up
      if (_locationService.isWarmedUp) {
        _gpsStatusTimer?.cancel();
        _gpsStatusTimer = null;
      }
    });

    _isTracking = true;
    notifyListeners();

    debugPrint('▶ Tracking started (track=$trackId)');
    return null;
  }

  void _onRawPoint(TrackPoint raw) {
    _rawPoints.add(LatLng(raw.latitude, raw.longitude));
    _storage.saveRawPoint(raw);

    _syncManager.enqueue(raw);

    if (_currentTrack != null) {
      _currentTrack!.rawPointCount++;
    }

    final filtered = _motionFilter.process(raw);

    if (filtered == null) {
      notifyListeners();
      return;
    }

    if (_filteredPoints.isNotEmpty) {
      final segmentDist = MotionFilterService.distanceBetween(
        _filteredPoints.last.latitude,
        _filteredPoints.last.longitude,
        filtered.latitude,
        filtered.longitude,
      );

      // Only accumulate distance for genuine movement, not GPS jitter.
      // Segments smaller than the stationary radius are noise.
      if (segmentDist >= EnvConfig.stationaryRadiusMeters) {
        _totalDistanceM += segmentDist;
      }
    }

    _filteredPoints.add(LatLng(filtered.latitude, filtered.longitude));

    _storage.saveFilteredPoint(filtered);

    if (_currentTrack != null) {
      _currentTrack!.filteredPointCount++;
      _currentTrack!.totalDistanceMeters = _totalDistanceM;
      _currentTrack!.totalDuration = DateTime.now().difference(
        _currentTrack!.startTime,
      );
      _currentTrack!.detectedMode = _motionFilter.detectedMode;
    }

    notifyListeners();
  }

  Future<void> stopTracking() async {
    await _locationSub?.cancel();
    _locationSub = null;
    _gpsStatusTimer?.cancel();
    _gpsStatusTimer = null;
    await _locationService.stopListening();

    _isTracking = false;

    if (_currentTrack != null) {
      _currentTrack!.endTime = DateTime.now();
      _currentTrack!.totalDuration = _currentTrack!.endTime!.difference(
        _currentTrack!.startTime,
      );
      _currentTrack!.totalDistanceMeters = _totalDistanceM;
      await _storage.saveTrackMeta(_currentTrack!);
      _syncManager.syncTrackMeta(_currentTrack!);
    }

    _syncManager.forceSync();

    notifyListeners();
    debugPrint(
      '⏹ Tracking stopped — '
      '${_rawPoints.length} raw, ${_filteredPoints.length} filtered, '
      '$distanceText',
    );
    debugPrint('📊 Filter stats: ${_motionFilter.stats}');
  }

  Future<bool> snapToRoads() async {
    if (_filteredPoints.length < 2) return false;
    if (!_syncManager.isOnline) return false;

    _isSnapping = true;
    notifyListeners();

    try {
      final snapped = await _roadSnapService.snapToRoads(_filteredPoints);
      if (snapped.isNotEmpty && snapped.length >= 2) {
        _snappedPoints = snapped;

        // Build hybrid best-path combining all three sources
        _bestPoints = _hybridPathService.buildBestPath(
          raw: _rawPoints,
          filtered: _filteredPoints,
          snapped: _snappedPoints,
        );
        debugPrint(
          '🔗 Best path: ${_bestPoints.length} points '
          '(raw=${_rawPoints.length}, filtered=${_filteredPoints.length}, '
          'snapped=${_snappedPoints.length})',
        );

        _isSnapping = false;
        notifyListeners();
        return true;
      }
    } catch (e) {
      debugPrint('🗺 Snap error: $e');
    }

    _isSnapping = false;
    notifyListeners();
    return false;
  }

  void clearSnappedPath() {
    _snappedPoints.clear();
    _bestPoints.clear();
    notifyListeners();
  }

  Future<LatLng> getCurrentLatLng() async {
    final pos = await _locationService.getCurrentPosition();
    return LatLng(pos.latitude, pos.longitude);
  }

  List<TrackMeta> getAllTracks() => _storage.getAllTracks();

  Future<List<LatLng>> loadFilteredTrack(String trackId) async {
    final points = _storage.getFilteredPointsForTrack(trackId);
    return points.map((p) => LatLng(p.latitude, p.longitude)).toList();
  }

  Future<List<LatLng>> loadRawTrack(String trackId) async {
    final points = _storage.getRawPointsForTrack(trackId);
    return points.map((p) => LatLng(p.latitude, p.longitude)).toList();
  }

  @override
  void dispose() {
    _locationSub?.cancel();
    _gpsStatusTimer?.cancel();
    _locationService.dispose();
    _syncManager.dispose();
    super.dispose();
  }
}

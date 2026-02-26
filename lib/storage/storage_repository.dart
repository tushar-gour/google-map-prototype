import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';
import '../config/env_config.dart';
import '../models/track_point.dart';

// ═══════════════════════════════════════════════════════════════════════════════
//  STORAGE REPOSITORY — Hive-based local persistence
// ═══════════════════════════════════════════════════════════════════════════════
//
//  Stores:
//    • Raw GPS points       → truth layer, never modified
//    • Filtered points      → display layer
//    • Pending sync queue   → points waiting to be sent to backend
//    • Track metadata       → session info (start, end, distance, etc.)
//
//  All data survives app kill, restart, crash.
//  Each point is stored as a JSON string keyed by its UUID.
// ═══════════════════════════════════════════════════════════════════════════════

class StorageRepository {
  static final StorageRepository _instance = StorageRepository._();
  factory StorageRepository() => _instance;
  StorageRepository._();

  late Box<String> _rawBox;
  late Box<String> _filteredBox;
  late Box<String> _pendingSyncBox;
  late Box<String> _trackMetaBox;

  bool _isInitialized = false;

  // ── Init ─────────────────────────────────────────────────────────────────

  Future<void> init() async {
    if (_isInitialized) return;

    await Hive.initFlutter();
    _rawBox = await Hive.openBox<String>(EnvConfig.hiveRawPointsBox);
    _filteredBox = await Hive.openBox<String>(EnvConfig.hiveFilteredPointsBox);
    _pendingSyncBox = await Hive.openBox<String>(EnvConfig.hivePendingSyncBox);
    _trackMetaBox = await Hive.openBox<String>(EnvConfig.hiveTrackMetaBox);
    _isInitialized = true;

    debugPrint(
      '💾 StorageRepository initialized — '
      'raw=${_rawBox.length}, filtered=${_filteredBox.length}, '
      'pending=${_pendingSyncBox.length}, tracks=${_trackMetaBox.length}',
    );
  }

  // ═══════════════════════════════════════════════════════════════════════
  //  RAW POINTS
  // ═══════════════════════════════════════════════════════════════════════

  Future<void> saveRawPoint(TrackPoint point) async {
    await _rawBox.put(point.id, point.toJsonString());
  }

  Future<void> saveRawPoints(List<TrackPoint> points) async {
    final entries = {for (var p in points) p.id: p.toJsonString()};
    await _rawBox.putAll(entries);
  }

  List<TrackPoint> getRawPointsForTrack(String trackId) {
    return _rawBox.values
        .map((s) => TrackPoint.fromJsonString(s))
        .where((p) => p.trackId == trackId)
        .toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  int get rawPointCount => _rawBox.length;

  // ═══════════════════════════════════════════════════════════════════════
  //  FILTERED POINTS
  // ═══════════════════════════════════════════════════════════════════════

  Future<void> saveFilteredPoint(TrackPoint point) async {
    await _filteredBox.put(point.id, point.toJsonString());
  }

  Future<void> saveFilteredPoints(List<TrackPoint> points) async {
    final entries = {for (var p in points) p.id: p.toJsonString()};
    await _filteredBox.putAll(entries);
  }

  List<TrackPoint> getFilteredPointsForTrack(String trackId) {
    return _filteredBox.values
        .map((s) => TrackPoint.fromJsonString(s))
        .where((p) => p.trackId == trackId)
        .toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  int get filteredPointCount => _filteredBox.length;

  // ═══════════════════════════════════════════════════════════════════════
  //  PENDING SYNC QUEUE
  // ═══════════════════════════════════════════════════════════════════════

  /// Add a point to the sync queue.
  Future<void> enqueueForSync(TrackPoint point) async {
    await _pendingSyncBox.put(point.id, point.toJsonString());
  }

  /// Add multiple points.
  Future<void> enqueueBatchForSync(List<TrackPoint> points) async {
    final entries = {for (var p in points) p.id: p.toJsonString()};
    await _pendingSyncBox.putAll(entries);
  }

  /// Get all pending points (ordered by timestamp).
  List<TrackPoint> getPendingSyncPoints() {
    return _pendingSyncBox.values
        .map((s) => TrackPoint.fromJsonString(s))
        .toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  /// Get a batch of pending points.
  List<TrackPoint> getPendingSyncBatch(int batchSize) {
    final all = getPendingSyncPoints();
    return all.take(batchSize).toList();
  }

  /// Remove synced points from queue.
  Future<void> removeSyncedPoints(List<String> ids) async {
    for (final id in ids) {
      await _pendingSyncBox.delete(id);
    }
  }

  int get pendingSyncCount => _pendingSyncBox.length;
  bool get hasPendingSync => _pendingSyncBox.isNotEmpty;

  // ═══════════════════════════════════════════════════════════════════════
  //  TRACK METADATA
  // ═══════════════════════════════════════════════════════════════════════

  Future<void> saveTrackMeta(TrackMeta meta) async {
    await _trackMetaBox.put(meta.trackId, jsonEncode(meta.toJson()));
  }

  TrackMeta? getTrackMeta(String trackId) {
    final s = _trackMetaBox.get(trackId);
    if (s == null) return null;
    return TrackMeta.fromJson(jsonDecode(s) as Map<String, dynamic>);
  }

  List<TrackMeta> getAllTracks() {
    return _trackMetaBox.values
        .map((s) => TrackMeta.fromJson(jsonDecode(s) as Map<String, dynamic>))
        .toList()
      ..sort((a, b) => b.startTime.compareTo(a.startTime));
  }

  // ═══════════════════════════════════════════════════════════════════════
  //  CLEANUP
  // ═══════════════════════════════════════════════════════════════════════

  /// Delete all data for a specific track.
  Future<void> deleteTrack(String trackId) async {
    final rawKeys = _rawBox.keys.where((k) {
      final s = _rawBox.get(k);
      if (s == null) return false;
      return TrackPoint.fromJsonString(s).trackId == trackId;
    }).toList();
    for (final k in rawKeys) {
      await _rawBox.delete(k);
    }

    final filteredKeys = _filteredBox.keys.where((k) {
      final s = _filteredBox.get(k);
      if (s == null) return false;
      return TrackPoint.fromJsonString(s).trackId == trackId;
    }).toList();
    for (final k in filteredKeys) {
      await _filteredBox.delete(k);
    }

    await _trackMetaBox.delete(trackId);
  }

  /// Clear everything.
  Future<void> clearAll() async {
    await _rawBox.clear();
    await _filteredBox.clear();
    await _pendingSyncBox.clear();
    await _trackMetaBox.clear();
    debugPrint('💾 StorageRepository: all data cleared');
  }
}

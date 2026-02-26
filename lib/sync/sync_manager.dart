import 'dart:async';
import 'dart:math';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:mongo_dart/mongo_dart.dart' as mongo;
import '../config/env_config.dart';
import '../models/track_point.dart';
import '../services/user_session.dart';
import '../storage/storage_repository.dart';

// ═══════════════════════════════════════════════════════════════════════════════
//  SYNC MANAGER — Direct MongoDB connection via mongo_dart
// ═══════════════════════════════════════════════════════════════════════════════

class SyncManager {
  static final SyncManager _instance = SyncManager._();
  factory SyncManager() => _instance;
  SyncManager._();

  final StorageRepository _storage = StorageRepository();
  final Connectivity _connectivity = Connectivity();

  mongo.Db? _db;
  Timer? _syncTimer;
  StreamSubscription? _connectivitySub;
  bool _isSyncing = false;
  int _currentRetryAttempt = 0;
  bool _isOnline = false;

  void Function(int synced, int remaining)? onSyncProgress;
  void Function(String error)? onSyncError;

  // ── Init ──────────────────────────────────────────────────────────────────

  Future<void> init() async {
    final result = await _connectivity.checkConnectivity();
    _isOnline = !result.contains(ConnectivityResult.none);

    _connectivitySub = _connectivity.onConnectivityChanged.listen((results) {
      final wasOnline = _isOnline;
      _isOnline = !results.contains(ConnectivityResult.none);

      if (!wasOnline && _isOnline) {
        debugPrint('🌐 SyncManager: network restored — triggering sync');
        _triggerSync();
      }

      // Close DB when going offline to free resources
      if (wasOnline && !_isOnline) {
        _closeDb();
      }
    });

    _syncTimer = Timer.periodic(EnvConfig.syncInterval, (_) {
      if (_isOnline && _storage.hasPendingSync) {
        _triggerSync();
      }
    });

    debugPrint(
      '🔄 SyncManager initialized — online=$_isOnline, '
      'pending=${_storage.pendingSyncCount}',
    );

    if (_isOnline && _storage.hasPendingSync) {
      _triggerSync();
    }
  }

  // ── DB connection ─────────────────────────────────────────────────────────

  Future<mongo.Db> _getDb() async {
    if (_db != null && _db!.isConnected) return _db!;

    // Use Db.create() for mongodb+srv:// SRV connection strings
    _db = await mongo.Db.create(
      '${EnvConfig.mongoDbConnectionString}${EnvConfig.mongoDbDatabase}',
    );
    await _db!.open();
    debugPrint('🗄 MongoDB connected');
    return _db!;
  }

  Future<void> _closeDb() async {
    if (_db != null && _db!.isConnected) {
      await _db!.close();
      debugPrint('🗄 MongoDB disconnected');
    }
    _db = null;
  }

  // ── Public API ────────────────────────────────────────────────────────────

  bool get isOnline => _isOnline;
  int get pendingCount => _storage.pendingSyncCount;

  Future<void> enqueue(TrackPoint point) async {
    await _storage.enqueueForSync(point);
    if (_isOnline && !_isSyncing) {
      _triggerSync();
    }
  }

  Future<void> enqueueBatch(List<TrackPoint> points) async {
    await _storage.enqueueBatchForSync(points);
    if (_isOnline && !_isSyncing) {
      _triggerSync();
    }
  }

  // ── Sync engine ───────────────────────────────────────────────────────────

  void _triggerSync() {
    if (_isSyncing) return;
    _syncBatch();
  }

  Future<void> _syncBatch() async {
    if (_isSyncing || !_isOnline) return;
    _isSyncing = true;

    try {
      while (_storage.hasPendingSync && _isOnline) {
        final batch = _storage.getPendingSyncBatch(EnvConfig.syncBatchSize);
        if (batch.isEmpty) break;

        final success = await _insertPoints(batch);

        if (success) {
          await _storage.removeSyncedPoints(batch.map((p) => p.id).toList());
          _currentRetryAttempt = 0;
          onSyncProgress?.call(batch.length, _storage.pendingSyncCount);
          debugPrint(
            '✅ Synced ${batch.length} points, '
            '${_storage.pendingSyncCount} remaining',
          );
        } else {
          _currentRetryAttempt++;
          if (_currentRetryAttempt >= EnvConfig.syncRetryMaxAttempts) {
            debugPrint('❌ Max retry attempts reached. Will retry later.');
            onSyncError?.call('Sync failed after max retries');
            break;
          }

          final delay =
              EnvConfig.syncRetryBaseDelay *
              pow(2, _currentRetryAttempt).toInt();
          debugPrint('⏳ Retry #$_currentRetryAttempt in ${delay.inSeconds}s');
          await Future.delayed(delay);
        }
      }
    } catch (e) {
      debugPrint('🔄 Sync error: $e');
      onSyncError?.call(e.toString());
    } finally {
      _isSyncing = false;
    }
  }

  // ── MongoDB operations ────────────────────────────────────────────────────

  Future<bool> _insertPoints(List<TrackPoint> batch) async {
    try {
      final db = await _getDb();
      final collection = db.collection(UserSession().dataPointsCollection);

      final documents = batch.map((p) {
        final doc = p.toJson();
        doc['_id'] = p.id;
        doc['createdAt'] = p.timestamp.toUtc();
        return doc;
      }).toList();

      // insertMany so duplicates don't block remaining docs
      await collection.insertMany(documents);
      return true;
    } on mongo.MongoDartError catch (e) {
      // Duplicate key errors (code 11000) are fine — means already synced
      if (e.message.contains('11000')) {
        debugPrint('⚠ Duplicate points — treating as synced');
        return true;
      }
      debugPrint('MongoDB error: ${e.message}');
      return false;
    } catch (e) {
      debugPrint('MongoDB exception: $e');
      // Connection might be stale — close so next attempt reconnects
      await _closeDb();
      return false;
    }
  }

  Future<bool> syncTrackMeta(TrackMeta meta) async {
    if (!_isOnline) return false;

    try {
      final db = await _getDb();
      final collection = db.collection(UserSession().tracksCollection);

      await collection.updateOne(
        mongo.where.eq('trackId', meta.trackId),
        mongo.modify
            .set('trackId', meta.trackId)
            .set('startTime', meta.startTime.toUtc().toIso8601String())
            .set('endTime', meta.endTime?.toUtc().toIso8601String())
            .set('totalDistanceMeters', meta.totalDistanceMeters)
            .set('totalDurationSec', meta.totalDuration.inSeconds)
            .set('rawPointCount', meta.rawPointCount)
            .set('filteredPointCount', meta.filteredPointCount)
            .set('detectedMode', meta.detectedMode.name)
            .set('updatedAt', DateTime.now().toUtc()),
        upsert: true,
      );
      return true;
    } catch (e) {
      debugPrint('Track meta sync error: $e');
      return false;
    }
  }

  Future<void> forceSync() async {
    if (!_isOnline) {
      debugPrint('🔄 Force sync skipped — offline');
      return;
    }
    await _syncBatch();
  }

  void dispose() {
    _syncTimer?.cancel();
    _connectivitySub?.cancel();
    _closeDb();
  }
}

class EnvConfig {
  EnvConfig._();

  // ── API & Storage ────────────────────────────────────────────────────────
  static const String googleMapsApiKey = ''; // add your google map api
  static const String mongoDbConnectionString =
      'mongodb+srv://'; // add your mongodb url
  static const String mongoDbDatabase = 'tracker';
  static const String mongoDbCollection = 'data_points_test';
  static const String mongoDbTracksCollection = 'tracks_test';
  static const String hiveRawPointsBox = 'raw_points';
  static const String hiveFilteredPointsBox = 'filtered_points';
  static const String hivePendingSyncBox = 'pending_sync';
  static const String hiveTrackMetaBox = 'track_meta';

  // ── Core Filter Thresholds ───────────────────────────────────────────────
  static const double maxAccuracyMeters = 30.0;
  static const double maxSpeedMps = 50.0;
  static const double maxWalkSpeedMps = 3.0;
  static const double maxCycleSpeedMps = 15.0;
  static const double maxVehicleSpeedMps = 50.0;
  static const double maxAccelerationMps2 = 12.0;
  static const double maxBearingChangeDegPerSec = 90.0;
  static const double stopSpeedThresholdMps = 0.5;

  // ── Adaptive Min Distance per Mode (EC14: mode switch mid-trip) ──────────
  static const double minDistanceWalking = 5.0;
  static const double minDistanceCycling = 8.0;
  static const double minDistanceVehicle = 15.0;
  static const double minDistanceMeters = 5.0; // fallback default

  // ── Kalman Filter (EC3: tall buildings, EC11: sharp turns) ───────────────
  static const double kalmanProcessNoise = 2.0;
  static const double kalmanMeasurementNoise = 3.0;

  // ── Hybrid Path ──────────────────────────────────────────────────────────
  static const double stationaryRadiusMeters = 8.0;
  static const double hybridOnRoadThreshold = 20.0;
  static const double hybridClusterRadius = 12.0;
  static const double hybridTurnAngle = 30.0;

  // ── Best Path Engine (7-stage pipeline) ─────────────────────────────────
  static const double bpOnRoadThreshold = 20.0;
  static const double bpClusterRadius = 12.0;
  static const double bpTurnAngle = 30.0;

  // ── Turn-Aware (EC11: sharp turn corner cutting) ─────────────────────────
  static const double turnBearingThreshold = 20.0;
  static const double turnMinDistanceMultiplier = 0.5;

  // ── Stop Detection (EC1: user still, EC17: long stop) ────────────────────
  static const int stopConfirmationCount = 5;
  static const double stopAnchorRadiusMeters = 15.0;

  // ── Signal Loss Detection (EC7: tunnel, EC6: building, EC16: connection)──
  static const double signalLossAccuracyThreshold = 100.0;
  static const Duration signalLossTimeout = Duration(seconds: 10);
  static const Duration gpsGapThreshold = Duration(seconds: 15);

  // ── Off-Road Detection (EC12: park, EC4: crossing, EC5: sidewalk) ────────
  static const double offRoadSnapDeviation = 30.0;
  static const double crossingMaxSegmentLength = 50.0;
  static const double crossingMinPerpendicularAngle = 45.0;
  static const double sidewalkMinOffset = 8.0;
  static const double detourRatioMax = 3.0;

  // ── Median / Moving Average ──────────────────────────────────────────────
  static const int medianWindowSize = 5;
  static const int movingAverageWindow = 3;

  // ── Sync ─────────────────────────────────────────────────────────────────
  static const int syncBatchSize = 50;
  static const int syncRetryMaxAttempts = 5;
  static const Duration syncRetryBaseDelay = Duration(seconds: 2);
  static const Duration syncInterval = Duration(seconds: 30);

  // ── Warm-up (EC9: cold start) ────────────────────────────────────────────
  static const int warmupMinSamples = 5;
  static const int warmupMaxSamples = 15;
  static const Duration warmupTimeout = Duration(seconds: 30);
}

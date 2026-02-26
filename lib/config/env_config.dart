class EnvConfig {
  EnvConfig._();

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

  static const double maxAccuracyMeters = 30.0;
  static const double maxSpeedMps = 50.0;
  static const double maxWalkSpeedMps = 3.0;
  static const double maxCycleSpeedMps = 15.0;
  static const double maxVehicleSpeedMps = 50.0;
  static const double maxAccelerationMps2 = 12.0;
  static const double maxBearingChangeDegPerSec = 90.0;
  static const double minDistanceMeters = 30.0;
  static const double stopSpeedThresholdMps = 0.5;
  static const double kalmanProcessNoise = 0.5;
  static const double kalmanMeasurementNoise = 3.0;
  static const double stationaryRadiusMeters = 8.0;
  static const double hybridOnRoadThreshold = 20.0;
  static const double hybridClusterRadius = 12.0;
  static const double hybridTurnAngle = 30.0;

  static const int stopConfirmationCount = 5;
  static const int medianWindowSize = 5;
  static const int movingAverageWindow = 3;
  static const int syncBatchSize = 50;
  static const int syncRetryMaxAttempts = 5;

  static const Duration syncRetryBaseDelay = Duration(seconds: 2);
  static const Duration syncInterval = Duration(seconds: 30);
}

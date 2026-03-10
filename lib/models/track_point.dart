import 'dart:convert';

class TrackPoint {
  final String id;
  final String trackId;
  final double latitude;
  final double longitude;
  final double altitude;
  final double accuracy;
  final double speed;
  final double heading;
  final DateTime timestamp;
  final bool isFiltered;
  final bool isSynced;
  final PointSource source;

  const TrackPoint({
    required this.id,
    required this.trackId,
    required this.latitude,
    required this.longitude,
    this.altitude = 0.0,
    this.accuracy = 0.0,
    this.speed = 0.0,
    this.heading = 0.0,
    required this.timestamp,
    this.isFiltered = false,
    this.isSynced = false,
    this.source = PointSource.raw,
  });

  TrackPoint copyWith({
    String? id,
    String? trackId,
    double? latitude,
    double? longitude,
    double? altitude,
    double? accuracy,
    double? speed,
    double? heading,
    DateTime? timestamp,
    bool? isFiltered,
    bool? isSynced,
    PointSource? source,
  }) {
    return TrackPoint(
      id: id ?? this.id,
      trackId: trackId ?? this.trackId,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      altitude: altitude ?? this.altitude,
      accuracy: accuracy ?? this.accuracy,
      speed: speed ?? this.speed,
      heading: heading ?? this.heading,
      timestamp: timestamp ?? this.timestamp,
      isFiltered: isFiltered ?? this.isFiltered,
      isSynced: isSynced ?? this.isSynced,
      source: source ?? this.source,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'trackId': trackId,
    'latitude': latitude,
    'longitude': longitude,
    'altitude': altitude,
    'accuracy': accuracy,
    'speed': speed,
    'heading': heading,
    'timestamp': timestamp.toUtc().toIso8601String(),
    'isFiltered': isFiltered,
    'isSynced': isSynced,
    'source': source.name,
  };

  factory TrackPoint.fromJson(Map<String, dynamic> json) => TrackPoint(
    id: json['id'] as String,
    trackId: json['trackId'] as String,
    latitude: (json['latitude'] as num).toDouble(),
    longitude: (json['longitude'] as num).toDouble(),
    altitude: (json['altitude'] as num?)?.toDouble() ?? 0.0,
    accuracy: (json['accuracy'] as num?)?.toDouble() ?? 0.0,
    speed: (json['speed'] as num?)?.toDouble() ?? 0.0,
    heading: (json['heading'] as num?)?.toDouble() ?? 0.0,
    timestamp: DateTime.parse(json['timestamp'] as String),
    isFiltered: json['isFiltered'] as bool? ?? false,
    isSynced: json['isSynced'] as bool? ?? false,
    source: PointSource.values.firstWhere(
      (e) => e.name == (json['source'] as String? ?? 'raw'),
      orElse: () => PointSource.raw,
    ),
  );

  String toJsonString() => jsonEncode(toJson());

  factory TrackPoint.fromJsonString(String s) =>
      TrackPoint.fromJson(jsonDecode(s) as Map<String, dynamic>);

  @override
  String toString() =>
      'TrackPoint($latitude, $longitude, acc=$accuracy, spd=$speed, src=${source.name})';
}

enum PointSource { raw, filtered, snapped }

enum UserTrackingMode { normal, metro, manualStop }

class TrackMeta {
  final String trackId;
  final DateTime startTime;
  DateTime? endTime;
  double totalDistanceMeters;
  Duration totalDuration;
  int rawPointCount;
  int filteredPointCount;
  TransportMode detectedMode;
  bool isSynced;

  TrackMeta({
    required this.trackId,
    required this.startTime,
    this.endTime,
    this.totalDistanceMeters = 0.0,
    this.totalDuration = Duration.zero,
    this.rawPointCount = 0,
    this.filteredPointCount = 0,
    this.detectedMode = TransportMode.unknown,
    this.isSynced = false,
  });

  Map<String, dynamic> toJson() => {
    'trackId': trackId,
    'startTime': startTime.toUtc().toIso8601String(),
    'endTime': endTime?.toUtc().toIso8601String(),
    'totalDistanceMeters': totalDistanceMeters,
    'totalDurationSeconds': totalDuration.inSeconds,
    'rawPointCount': rawPointCount,
    'filteredPointCount': filteredPointCount,
    'detectedMode': detectedMode.name,
    'isSynced': isSynced,
  };

  factory TrackMeta.fromJson(Map<String, dynamic> json) => TrackMeta(
    trackId: json['trackId'] as String,
    startTime: DateTime.parse(json['startTime'] as String),
    endTime: json['endTime'] != null
        ? DateTime.parse(json['endTime'] as String)
        : null,
    totalDistanceMeters:
        (json['totalDistanceMeters'] as num?)?.toDouble() ?? 0.0,
    totalDuration: Duration(
      seconds: (json['totalDurationSeconds'] as int?) ?? 0,
    ),
    rawPointCount: (json['rawPointCount'] as int?) ?? 0,
    filteredPointCount: (json['filteredPointCount'] as int?) ?? 0,
    detectedMode: TransportMode.values.firstWhere(
      (e) => e.name == (json['detectedMode'] as String? ?? 'unknown'),
      orElse: () => TransportMode.unknown,
    ),
    isSynced: json['isSynced'] as bool? ?? false,
  );
}

enum TransportMode { walking, cycling, vehicle, stationary, unknown }

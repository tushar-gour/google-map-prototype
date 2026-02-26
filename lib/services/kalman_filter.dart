//

//

class KalmanFilter1D {
  double _x;
  double _v;
  double _p00;
  double _p01;
  double _p10;
  double _p11;
  DateTime? _lastTimestamp;
  final double _baseProcessNoise;
  final double _baseMeasurementNoise;

  KalmanFilter1D({
    double processNoise = 0.00001,
    double measurementNoise = 0.00005,
  }) : _x = 0,
       _v = 0,
       _p00 = 1,
       _p01 = 0,
       _p10 = 0,
       _p11 = 1,
       _baseProcessNoise = processNoise,
       _baseMeasurementNoise = measurementNoise;

  bool get isInitialized => _lastTimestamp != null;

  double update(
    double measurement,
    DateTime timestamp, [
    double accuracyMeters = 10.0,
  ]) {
    if (_lastTimestamp == null) {
      _x = measurement;
      _v = 0;
      _lastTimestamp = timestamp;
      // Start with high uncertainty so next readings can refine
      _p00 = _baseMeasurementNoise * 10;
      return measurement;
    }

    final dt = timestamp.difference(_lastTimestamp!).inMilliseconds / 1000.0;
    if (dt <= 0) return _x;

    _lastTimestamp = timestamp;

    final xPred = _x + _v * dt;
    final vPred = _v;

    final speedFactor = 1.0 + _v.abs() * 100;
    final q = _baseProcessNoise * dt * dt * speedFactor;

    final p00 = _p00 + dt * (_p10 + _p01) + dt * dt * _p11 + q;
    final p01 = _p01 + dt * _p11;
    final p10 = _p10 + dt * _p11;
    final p11 = _p11 + q * 0.1;

    // ---- Accuracy-weighted measurement noise ----
    // Use accuracy² as variance (proper statistical approach).
    // Low accuracy value = precise reading = low noise = trust more.
    // High accuracy value (e.g. 50m) = noisy reading = high noise = trust less.
    // Convert meter-level accuracy to coordinate-level noise:
    //   ~111,000m per degree of latitude
    //   accuracyDeg ≈ accuracyMeters / 111000
    //   variance ≈ accuracyDeg²
    final accuracyDeg = accuracyMeters / 111000.0;
    final r = accuracyDeg * accuracyDeg;

    final innovation = measurement - xPred;
    final s = p00 + r;

    final k0 = p00 / s;
    final k1 = p10 / s;

    _x = xPred + k0 * innovation;
    _v = vPred + k1 * innovation;

    _p00 = (1 - k0) * p00;
    _p01 = (1 - k0) * p01;
    _p10 = p10 - k1 * p00;
    _p11 = p11 - k1 * p01;

    return _x;
  }

  double get position => _x;
  double get velocity => _v;

  void reset() {
    _x = 0;
    _v = 0;
    _p00 = 1;
    _p01 = 0;
    _p10 = 0;
    _p11 = 1;
    _lastTimestamp = null;
  }
}

class KalmanFilter2D {
  final KalmanFilter1D _latFilter;
  final KalmanFilter1D _lngFilter;

  KalmanFilter2D({
    double processNoise = 0.00001,
    double measurementNoise = 0.00005,
  }) : _latFilter = KalmanFilter1D(
         processNoise: processNoise,
         measurementNoise: measurementNoise,
       ),
       _lngFilter = KalmanFilter1D(
         processNoise: processNoise,
         measurementNoise: measurementNoise,
       );

  bool get isInitialized => _latFilter.isInitialized;

  ({double lat, double lng}) update(
    double lat,
    double lng,
    DateTime timestamp, [
    double accuracyMeters = 10.0,
  ]) {
    final sLat = _latFilter.update(lat, timestamp, accuracyMeters);
    final sLng = _lngFilter.update(lng, timestamp, accuracyMeters);
    return (lat: sLat, lng: sLng);
  }

  void reset() {
    _latFilter.reset();
    _lngFilter.reset();
  }
}

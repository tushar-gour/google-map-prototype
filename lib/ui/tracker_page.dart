import 'dart:async';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../controller/tracking_controller.dart';
import '../models/track_point.dart';
import '../services/location_service.dart';
import '../services/user_session.dart';

class TrackerPage extends StatefulWidget {
  const TrackerPage({super.key});

  @override
  State<TrackerPage> createState() => _TrackerPageState();
}

class _TrackerPageState extends State<TrackerPage> with WidgetsBindingObserver {
  final TrackingController _ctrl = TrackingController();
  GoogleMapController? _mapCtrl;
  Timer? _uiTimer;
  bool _isInit = false;
  String? _initError;
  LatLng _camPos = const LatLng(0, 0);

  bool _showRaw = true;
  bool _showFiltered = true;
  bool _showSnapped = true;
  bool _showBest = true;
  bool _followCam = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  Future<void> _init() async {
    try {
      await _ctrl.init();
      _ctrl.addListener(_onControllerUpdate);

      // Request location permissions immediately on app open
      final permError = await LocationService().ensurePermissions();
      if (permError != null && mounted) {
        _showPermissionDialog(permError);
      }

      try {
        _camPos = await _ctrl.getCurrentLatLng();
      } catch (_) {}

      setState(() => _isInit = true);
    } catch (e) {
      setState(() => _initError = e.toString());
    }
  }

  void _showPermissionDialog(String message) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('Location Permission Required'),
        content: Text(message),
        actions: [
          if (message.contains('settings'))
            TextButton(
              onPressed: () {
                Geolocator.openAppSettings();
                Navigator.pop(context);
              },
              child: const Text('Open Settings'),
            ),
          if (message.contains('enable'))
            TextButton(
              onPressed: () {
                Geolocator.openLocationSettings();
                Navigator.pop(context);
              },
              child: const Text('Enable Location'),
            ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              _init(); // Retry
            },
            child: const Text('Retry'),
          ),
        ],
      ),
    );
  }

  void _onControllerUpdate() {
    if (!mounted) return;
    setState(() {});
    _moveCamera();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _ctrl.isTracking) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _uiTimer?.cancel();
    _ctrl.removeListener(_onControllerUpdate);
    _ctrl.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onMapCreated(GoogleMapController c) {
    _mapCtrl = c;
    if (_camPos.latitude != 0) {
      _mapCtrl?.animateCamera(CameraUpdate.newLatLngZoom(_camPos, 16));
    }
  }

  void _moveCamera() {
    if (!_followCam || _mapCtrl == null) return;

    LatLng? target;
    if (_showBest && _ctrl.bestPoints.isNotEmpty) {
      target = _ctrl.bestPoints.last;
    } else if (_showSnapped && _ctrl.snappedPoints.isNotEmpty) {
      target = _ctrl.snappedPoints.last;
    } else if (_showFiltered && _ctrl.filteredPoints.isNotEmpty) {
      target = _ctrl.filteredPoints.last;
    } else if (_ctrl.rawPoints.isNotEmpty) {
      target = _ctrl.rawPoints.last;
    }

    if (target != null) {
      _mapCtrl!.animateCamera(CameraUpdate.newLatLng(target));
    }
  }

  Set<Polyline> _buildPolylines() {
    final Set<Polyline> lines = {};

    if (_showRaw && _ctrl.rawPoints.length >= 2) {
      lines.add(
        Polyline(
          polylineId: const PolylineId('raw'),
          points: _ctrl.rawPoints,
          color: Colors.red.withValues(alpha: 0.5),
          width: 3,
          patterns: [PatternItem.dash(10), PatternItem.gap(6)],
        ),
      );
    }

    if (_showFiltered && _ctrl.filteredPoints.length >= 2) {
      lines.add(
        Polyline(
          polylineId: const PolylineId('filtered'),
          points: _ctrl.filteredPoints,
          color: Colors.blue,
          width: 5,
        ),
      );
    }

    if (_showSnapped && _ctrl.snappedPoints.length >= 2) {
      lines.add(
        Polyline(
          polylineId: const PolylineId('snapped'),
          points: _ctrl.snappedPoints,
          color: Colors.green.withValues(alpha: 0.5),
          width: 3,
          patterns: [PatternItem.dash(8), PatternItem.gap(4)],
        ),
      );
    }

    if (_showBest && _ctrl.bestPoints.length >= 2) {
      lines.add(
        Polyline(
          polylineId: const PolylineId('best'),
          points: _ctrl.bestPoints,
          color: Colors.purple,
          width: 6,
        ),
      );
    }

    return lines;
  }

  Set<Marker> _buildMarkers() {
    final markers = <Marker>{};
    final pts = _showFiltered ? _ctrl.filteredPoints : _ctrl.rawPoints;
    if (pts.isEmpty) return markers;

    markers.add(
      Marker(
        markerId: const MarkerId('start'),
        position: pts.first,
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueGreen),
        infoWindow: const InfoWindow(title: 'Start'),
      ),
    );

    if (_ctrl.isTracking && pts.length > 1) {
      markers.add(
        Marker(
          markerId: const MarkerId('current'),
          position: pts.last,
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueAzure,
          ),
          infoWindow: const InfoWindow(title: 'Current'),
        ),
      );
    }

    if (!_ctrl.isTracking && pts.length > 1) {
      markers.add(
        Marker(
          markerId: const MarkerId('end'),
          position: pts.last,
          icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
          infoWindow: const InfoWindow(title: 'End'),
        ),
      );
    }

    return markers;
  }

  Future<void> _toggleTracking() async {
    if (_ctrl.isTracking) {
      await _ctrl.stopTracking();
      _uiTimer?.cancel();
    } else {
      final err = await _ctrl.startTracking();
      if (err != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $err'), backgroundColor: Colors.red),
        );
        return;
      }

      _uiTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  Future<void> _onSnapToRoads() async {
    final ok = await _ctrl.snapToRoads();
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Snap failed — not enough points or offline'),
          backgroundColor: Colors.orange,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_initError != null) return _buildError(_initError!);
    if (!_isInit) return _buildLoading();

    return Scaffold(
      body: Stack(
        children: [
          GoogleMap(
            initialCameraPosition: CameraPosition(target: _camPos, zoom: 16),
            onMapCreated: _onMapCreated,
            myLocationEnabled: true,
            myLocationButtonEnabled: false,
            zoomControlsEnabled: false,
            mapToolbarEnabled: false,
            polylines: _buildPolylines(),
            markers: _buildMarkers(),
            onCameraMoveStarted: () => _followCam = false,
          ),

          if (_ctrl.isTracking || _ctrl.filteredPoints.isNotEmpty)
            Positioned(
              top: MediaQuery.of(context).padding.top + 8,
              left: 12,
              right: 12,
              child: _buildStatsCard(),
            ),

          Positioned(
            top: MediaQuery.of(context).padding.top + 8,
            right: 12,
            child: _buildLayerButton(),
          ),

          Positioned(
            bottom: 32,
            left: 0,
            right: 0,
            child: _buildBottomControls(),
          ),

          if (_ctrl.pendingSyncCount > 0 || _ctrl.lastSyncError != null)
            Positioned(
              top: MediaQuery.of(context).padding.top + 80,
              right: 16,
              child: _buildSyncBadge(),
            ),

          // GPS signal quality indicator (visible during tracking)
          if (_ctrl.isTracking)
            Positioned(
              top: MediaQuery.of(context).padding.top + 80,
              left: 16,
              child: _buildGpsSignalIndicator(),
            ),

          // Edge case status indicator (signal loss, building, metro, stop)
          if (_ctrl.isTracking && _ctrl.edgeCaseStatusText.isNotEmpty)
            Positioned(
              top: MediaQuery.of(context).padding.top + 116,
              left: 16,
              child: _buildEdgeCaseStatusBadge(),
            ),

          // Metro / Manual Stop mode controls
          if (_ctrl.isTracking)
            Positioned(bottom: 140, right: 16, child: _buildModeControls()),

          // GPS warm-up overlay
          if (_ctrl.isGpsWarming) _buildWarmupOverlay(),

          // Approximate location mode warning
          if (_ctrl.isTracking && !_ctrl.isPreciseLocationMode)
            Positioned(
              bottom: 140,
              left: 24,
              right: 24,
              child: _buildApproximateModeWarning(),
            ),
        ],
      ),
    );
  }

  Widget _buildStatsCard() {
    return Card(
      elevation: 4,
      color: Colors.white.withValues(alpha: 0.92),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              UserSession().displayName,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: Colors.black87,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _stat('Distance', _ctrl.distanceText),
                _stat('Duration', _ctrl.durationText),
                _stat('Mode', _ctrl.modeText),
                _stat(
                  'Points',
                  '${_ctrl.filteredPoints.length}/${_ctrl.rawPoints.length}',
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _stat(String label, String value) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: const TextStyle(fontSize: 11, color: Colors.grey)),
        const SizedBox(height: 2),
        Text(
          value,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }

  Widget _buildLayerButton() {
    return PopupMenuButton<String>(
      icon: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.15),
              blurRadius: 4,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: const Icon(Icons.layers, color: Colors.black87),
      ),
      onSelected: (v) {
        setState(() {
          switch (v) {
            case 'raw':
              _showRaw = !_showRaw;
              break;
            case 'filtered':
              _showFiltered = !_showFiltered;
              break;
            case 'snapped':
              _showSnapped = !_showSnapped;
              break;
            case 'best':
              _showBest = !_showBest;
              break;
            case 'follow':
              _followCam = !_followCam;
              break;
          }
        });
      },
      itemBuilder: (_) => [
        CheckedPopupMenuItem(
          value: 'raw',
          checked: _showRaw,
          child: const Text('Raw GPS (red)'),
        ),
        CheckedPopupMenuItem(
          value: 'filtered',
          checked: _showFiltered,
          child: const Text('Filtered (blue)'),
        ),
        CheckedPopupMenuItem(
          value: 'snapped',
          checked: _showSnapped,
          child: const Text('Snapped (green)'),
        ),
        CheckedPopupMenuItem(
          value: 'best',
          checked: _showBest,
          child: const Text('Best path (purple)'),
        ),
        const PopupMenuDivider(),
        CheckedPopupMenuItem(
          value: 'follow',
          checked: _followCam,
          child: const Text('Follow camera'),
        ),
      ],
    );
  }

  Widget _buildBottomControls() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!_ctrl.isTracking && _ctrl.filteredPoints.length >= 2)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ElevatedButton.icon(
              onPressed: _ctrl.isSnapping ? null : _onSnapToRoads,
              icon: _ctrl.isSnapping
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.route),
              label: Text(_ctrl.isSnapping ? 'Snapping…' : 'Snap to Roads'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 12,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24),
                ),
              ),
            ),
          ),

        SizedBox(
          width: 72,
          height: 72,
          child: FloatingActionButton(
            heroTag: 'startStop',
            onPressed: _toggleTracking,
            backgroundColor: _ctrl.isTracking ? Colors.red : Colors.green,
            child: Icon(
              _ctrl.isTracking ? Icons.stop : Icons.play_arrow,
              size: 36,
              color: Colors.white,
            ),
          ),
        ),

        if (_ctrl.isTracking)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: FloatingActionButton.small(
              heroTag: 'recentre',
              onPressed: () {
                _followCam = true;
                _moveCamera();
              },
              backgroundColor: Colors.white,
              child: const Icon(Icons.my_location, color: Colors.black87),
            ),
          ),
      ],
    );
  }

  Widget _buildSyncBadge() {
    final hasError = _ctrl.lastSyncError != null;
    return GestureDetector(
      onTap: hasError
          ? () {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('Sync error: ${_ctrl.lastSyncError}'),
                  backgroundColor: Colors.red,
                  duration: const Duration(seconds: 5),
                ),
              );
            }
          : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: hasError
              ? Colors.red
              : _ctrl.isOnline
              ? Colors.orange
              : Colors.grey,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              hasError
                  ? Icons.cloud_off
                  : _ctrl.isOnline
                  ? Icons.cloud_upload
                  : Icons.cloud_off,
              size: 14,
              color: Colors.white,
            ),
            const SizedBox(width: 4),
            Text(
              hasError ? 'Error' : '${_ctrl.pendingSyncCount}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGpsSignalIndicator() {
    final quality = _ctrl.gpsSignalQuality;
    final accuracy = _ctrl.currentGpsAccuracy;

    Color color;
    IconData icon;
    String label;

    switch (quality) {
      case GpsSignalQuality.excellent:
        color = Colors.green;
        icon = Icons.signal_cellular_4_bar;
        label = '${accuracy.toStringAsFixed(0)}m';
        break;
      case GpsSignalQuality.good:
        color = Colors.lightGreen;
        icon = Icons.signal_cellular_4_bar;
        label = '${accuracy.toStringAsFixed(0)}m';
        break;
      case GpsSignalQuality.fair:
        color = Colors.orange;
        icon = Icons.signal_cellular_alt_2_bar;
        label = '${accuracy.toStringAsFixed(0)}m';
        break;
      case GpsSignalQuality.poor:
        color = Colors.red;
        icon = Icons.signal_cellular_alt_1_bar;
        label = '${accuracy.toStringAsFixed(0)}m';
        break;
      case GpsSignalQuality.none:
        color = Colors.grey;
        icon = Icons.signal_cellular_0_bar;
        label = 'No fix';
        break;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.15),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWarmupOverlay() {
    final accuracy = _ctrl.currentGpsAccuracy;
    final accText = accuracy < 900
        ? '${accuracy.toStringAsFixed(0)}m'
        : 'Searching…';

    return Positioned.fill(
      child: Container(
        color: Colors.black.withValues(alpha: 0.45),
        child: Center(
          child: Card(
            elevation: 8,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 48,
                    height: 48,
                    child: CircularProgressIndicator(strokeWidth: 3),
                  ),
                  const SizedBox(height: 20),
                  const Text(
                    'Acquiring GPS Signal…',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Current accuracy: $accText',
                    style: TextStyle(fontSize: 14, color: Colors.grey[600]),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Waiting for < 30m accuracy',
                    style: TextStyle(fontSize: 12, color: Colors.grey[400]),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'For best results:\n'
                    '• Move outdoors or near a window\n'
                    '• Hold the phone upright\n'
                    '• Wait for satellite lock',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.grey[500],
                      height: 1.5,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildApproximateModeWarning() {
    return Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(12),
      color: Colors.orange.shade800,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            const Icon(Icons.warning_amber, color: Colors.white, size: 20),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                'Approximate location mode active.\n'
                'Switch to Precise for better accuracy.',
                style: TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
            TextButton(
              onPressed: () => Geolocator.openAppSettings(),
              child: const Text(
                'Fix',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEdgeCaseStatusBadge() {
    final text = _ctrl.edgeCaseStatusText;
    Color bgColor;
    if (_ctrl.inSignalLoss) {
      bgColor = Colors.red.shade700;
    } else if (_ctrl.inBuilding) {
      bgColor = Colors.orange.shade700;
    } else {
      bgColor = Colors.grey;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.info_outline, size: 14, color: Colors.white),
          const SizedBox(width: 4),
          Text(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModeControls() {
    final mode = _ctrl.userMode;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // ── Metro Mode Button ──
        _buildModeButton(
          icon: Icons.subway,
          label: mode == UserTrackingMode.metro ? 'Alight' : 'Metro',
          color: mode == UserTrackingMode.metro
              ? Colors.deepPurple
              : Colors.blueGrey,
          isActive: mode == UserTrackingMode.metro,
          onTap: () {
            if (mode == UserTrackingMode.metro) {
              _ctrl.endMetroMode();
            } else if (mode == UserTrackingMode.normal) {
              _ctrl.startMetroMode();
            }
          },
          disabled: mode == UserTrackingMode.manualStop,
        ),
        const SizedBox(height: 8),
        // ── Manual Stop Button ──
        _buildModeButton(
          icon: mode == UserTrackingMode.manualStop
              ? Icons.play_arrow
              : Icons.pause,
          label: mode == UserTrackingMode.manualStop ? 'Resume' : 'Stop',
          color: mode == UserTrackingMode.manualStop
              ? Colors.green.shade700
              : Colors.blueGrey,
          isActive: mode == UserTrackingMode.manualStop,
          onTap: () {
            if (mode == UserTrackingMode.manualStop) {
              _ctrl.endManualStop();
            } else if (mode == UserTrackingMode.normal) {
              _ctrl.startManualStop();
            }
          },
          disabled: mode == UserTrackingMode.metro,
        ),
      ],
    );
  }

  Widget _buildModeButton({
    required IconData icon,
    required String label,
    required Color color,
    required bool isActive,
    required VoidCallback onTap,
    bool disabled = false,
  }) {
    return GestureDetector(
      onTap: disabled ? null : onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: disabled
              ? Colors.grey.shade300
              : isActive
              ? color
              : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: disabled ? Colors.grey : color, width: 2),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.15),
              blurRadius: 4,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 18,
              color: disabled
                  ? Colors.grey
                  : isActive
                  ? Colors.white
                  : color,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: disabled
                    ? Colors.grey
                    : isActive
                    ? Colors.white
                    : color,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoading() {
    return const Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Initialising…'),
          ],
        ),
      ),
    );
  }

  Widget _buildError(String msg) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 48, color: Colors.red),
              const SizedBox(height: 16),
              Text(msg, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: () {
                  setState(() {
                    _initError = null;
                    _isInit = false;
                  });
                  _init();
                },
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

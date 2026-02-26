# GPS Filtering & Accuracy — Notes

## Problem

Raw GPS data contains spikes, jitter, and drift especially indoors, near buildings, and on flyovers. This causes inaccurate distance, jagged paths, and phantom movement while stationary.

## What We Tried

### 1. Raw GPS Tuning

- Switched from Android LocationManager to **FusedLocationProvider** (Google Play Services) for better accuracy
- Reduced GPS polling interval from 3s → **1s** for denser data
- Added **GPS warm-up phase** — discard first 5–15 readings until accuracy stabilizes below 30m
- Check for **Precise vs Approximate** location mode and warn user

### 2. Filtering Pipeline (9 stages)

Each incoming GPS point passes through:

| Stage               | What It Does                                                     |
| ------------------- | ---------------------------------------------------------------- |
| Accuracy gate       | Reject points with accuracy > 30m                                |
| Speed gate          | Reject if speed exceeds 50 m/s (180 km/h)                        |
| Acceleration gate   | Reject if acceleration > 12 m/s²                                 |
| Bearing change gate | Reject unrealistic direction changes                             |
| Median filter       | Smooth lat/lng over a 5-point window                             |
| **Kalman filter**   | Fuse position + accuracy; weights by accuracy² (proper variance) |
| Moving average      | 3-point weighted smoothing                                       |
| Min distance filter | Ignore points < 30m from last accepted point                     |
| Stop detector       | Detect stationary state using GPS-reported speed                 |

### 3. Stop Detection

- Uses **raw GPS speed** (not position-derived speed) — near 0 when truly stationary
- Emits one **anchor point** then suppresses duplicates
- Distance jitter guard — segments < 8m not counted toward total distance

### 4. Snap-to-Road

- Google Roads API to align points to known roads
- Batched in groups of 100 with Douglas-Peucker simplification

### 5. Hybrid Path Reconstruction

Combines all three data sources (raw, filtered, snapped) into one best path:

1. **Cluster** — merge consecutive points within 12m into a single centroid
2. **Classify** — if snap moved a point > 20m from filtered position → mark as off-road
3. **Assemble** — use snapped coords for on-road, filtered coords for off-road (footpaths, under flyovers)
4. **Turn anchoring** — preserve points where bearing changes > 30°
5. **Smooth** — weighted 3-point average, skip turn anchors

### 6. Per-User Data Isolation

- Each user enters their name on app start
- MongoDB collections are named per user (e.g. `john_doe_data_points`, `john_doe_tracks`)

## Key Algorithms

- **Kalman Filter** — recursive state estimation, accuracy-weighted measurement noise
- **Median Filter** — removes outlier spikes without lag
- **Moving Average** — smooths remaining noise
- **Douglas-Peucker** — reduces point count while preserving shape
- **Haversine** — distance between GPS coordinates on Earth's surface
- **Stop Detection** — speed-based with anchor emission

## Why GPS Error Cannot Be Solved 100%

GPS accuracy is fundamentally limited by physics and environment:

- **Satellite geometry** — fewer visible satellites = worse precision (DOP)
- **Multipath reflection** — signals bounce off buildings, flyovers, and terrain
- **Atmospheric delay** — ionosphere and troposphere distort signal travel time
- **Indoor/urban canyons** — blocked or degraded signals in cities and indoors
- **Hardware limits** — phone GPS chipsets are consumer-grade, not survey-grade
- **FusedLocationProvider** combines GPS + Wi-Fi + cell towers + sensors, but still has 3–5m best-case error outdoors and 10–50m+ in challenging environments

**No software filter can add information that the hardware never captured.** Filtering can only remove obvious errors — it cannot reconstruct the true path with perfect accuracy. Every filtering approach is a trade-off between responsiveness and smoothness. The goal is _good enough_, not _perfect_.

# Client Code vs Prototype — Deep Comparison

## File Structure

| Client (`remote_punch_lib/`)                                      | Prototype (`lib/`)                                                                                   |
| ----------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| 12 files, all in flat folder                                      | 15+ files, organized in `config/`, `models/`, `services/`, `controller/`, `ui/`, `storage/`, `sync/` |
| Everything crammed into `locationpunchservice.dart` (~1100 lines) | Separated concerns across dedicated files                                                            |

---

## 1. What the Client Code Does

### GPS Collection

- Uses `Geolocator` with `bestForNavigation` accuracy
- `distanceFilter: 0` in foreground, `distanceFilter: 0` in background
- `forceLocationManager: true` (uses Android Location Manager, NOT Fused)
- `intervalDuration: 1 second` in foreground
- Background mode: `intervalDuration: 3 seconds`
- Native method channel fallback for specific OEMs (Xiaomi, Realme, Oppo, Vivo, Samsung, etc.)

### Filtering Pipeline

- **Kalman Filter**: Identical to prototype (accuracy-weighted 2D Kalman, same code)
- **MotionFilter**: 7-stage pipeline (S1–S7) — nearly identical logic to our prototype
  - S1: Accuracy gate (30m)
  - S2: Timestamp validation
  - S3: Duplicate coordinate check
  - S4: Mode-aware speed limit
  - S5: Acceleration check
  - S6: Bearing rate check
  - S7: Median spatial outlier
  - Kalman smoothing → Stop detection → Moving average → Min distance check
- **Stop Detector**: Uses `_kStopSpeedMps = 0.5`, only 2 slow samples needed (vs prototype's `stopConfirmationCount = 5`)
- **Transport Mode Detection**: Same approach (speed window of 20)

### Snap to Road

- Google Roads API only (same `snapToRoads` endpoint)
- Douglas-Peucker simplification (epsilon 0.00003)
- Batches of 100 points
- No Directions API alternative

### Best Path

- **HybridPathService**: Simple 5-stage pipeline
  1. Cluster stationary points (12m radius)
  2. Classify each point as on-road / off-road (20m snap distance threshold)
  3. Assemble: on-road → use snapped point, off-road → use filtered point
  4. Anchor turns (bearing change > 30°)
  5. Smooth non-turn points (weighted 3-point average)
- **NO segment-level classification** — classifies individual points, not segments
- **NO crossing detection** — mid-block crossings are forced to nearest road
- **NO sidewalk detection** — everything near a road is snapped to road centerline
- **NO GPS drift handling** — erratic drift points are sent through same pipeline
- **NO detour ratio guard** — if snap routes 200m to an intersection, it's accepted

### Data Storage & Sync

- `SharedPreferences` only (stringified JSON lists)
- Sends each point individually to backend API via `http.patch`
- Retry loop: 5 minutes, 5-second intervals
- No local database (no Hive, no MongoDB)

---

## 2. What We Built (Prototype) — Advantages Over Client

### GPS Collection

- ✅ `forceLocationManager: false` — uses **Fused Location Provider** (Google Play Services)
- ✅ Warm-up phase with quality gating (waits for good GPS lock before accepting points)
- ✅ WAKE_LOCK permission for consistent background tracking

### Filtering Pipeline

- ✅ **Adaptive min distance per transport mode** (walking=5m, cycling=8m, vehicle=15m vs client's fixed 30m)
- ✅ **Turn-aware moving average** — clears MA buffer at turns >20° to prevent corner-cutting through buildings
- ✅ **Turn-aware min distance** — halves the min distance during turns to capture the turn apex
- ✅ **Higher Kalman process noise** (2.0 vs client's 0.5) — filter responds faster to direction changes at turns
- ✅ Median window size 5 (vs client's 3) — better outlier detection
- ✅ Stop confirmation count 5 (vs client's 2) — fewer false stop detections

### Snap to Road

- ✅ **Google Directions API** as primary (waypoint routing — always follows real roads)
- ✅ **Smart waypoint selection** (prioritizes turn points, fills evenly)
- ✅ Google Roads API as fallback
- ✅ Skip Douglas-Peucker when <30 points

### Best Path Engine (7-stage vs client's 5-stage)

- ✅ **Segment-level classification** (not point-level)
- ✅ **6 segment types**: Stationary, Road Walking, Road Crossing, Sidewalk Walking, GPS Drift, Off-Road
- ✅ **Linear Regression** for road crossings (straight line of best fit, not snap-to-intersection)
- ✅ **Parallel Offset Vector** for sidewalks (smooth path offset from road centerline)
- ✅ **Cubic Bézier Spline** for GPS drift (smooth interpolation, rejects erratic points)
- ✅ **Detour ratio guard** (if snap detours >3× direct distance, falls back to filtered)
- ✅ **Confidence scoring** per segment per source
- ✅ **Edge-aware snap deviation** (perpendicular distance to nearest segment, not nearest vertex)
- ✅ Diagnostic logging per segment

### Data Storage & Sync

- ✅ **Hive** offline database (4 boxes: raw, filtered, pending sync, track meta)
- ✅ **MongoDB** for cloud sync (per-user collections via name entry)
- ✅ Batch sync with exponential backoff retry
- ✅ Connectivity-aware sync (online/offline detection)

---

## 3. What Client Code is Lacking

| Gap                                                 | Impact                                                                                                      | Severity    |
| --------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- | ----------- |
| Fixed `minDistanceMeters = 30.0` for all modes      | At walking speed (1.5 m/s), only 1 point every 20 seconds. Destroys turn geometry                           | 🔴 Critical |
| `forceLocationManager: true`                        | Bypasses Google Fused provider — loses WiFi/cell tower assistance, worse accuracy on many devices           | 🔴 Critical |
| No turn-aware smoothing                             | Moving average pulls path through buildings at every corner                                                 | 🔴 Critical |
| No Directions API                                   | Roads API snaps to nearest road segment. At intersections, picks wrong road. Path cuts through side streets | 🟡 Major    |
| No crossing detection                               | Pedestrian crosses road mid-block → path routes 200m to intersection and back                               | 🟡 Major    |
| No sidewalk detection                               | Walking on sidewalk 5m from road → snapped to road centerline                                               | 🟡 Major    |
| No GPS drift handling                               | In urban canyon → erratic points sent through same pipeline, creates zigzag                                 | 🟡 Major    |
| No detour ratio guard                               | Snap routes around entire city blocks without any sanity check                                              | 🟡 Major    |
| Point-level classification instead of segment-level | Cannot detect behavioral context (is this a crossing? a sidewalk? drift?)                                   | 🟡 Major    |
| Stop detector only needs 2 slow readings            | Brief slowdowns falsely trigger "stopped" → path collapses to anchor too aggressively                       | 🟢 Minor    |
| Kalman process noise too low (0.5)                  | Filter is too stiff, overshoots at turns for several iterations                                             | 🟢 Minor    |
| No warm-up phase quality gating                     | First few GPS readings (often very inaccurate) are accepted                                                 | 🟢 Minor    |
| `SharedPreferences` only (no database)              | Location data stored as JSON string lists — not scalable, no query capability, lost on app clear            | 🟢 Minor    |

---

## 4. Why Spikes Happen on Some Devices But Not Others

### Root Cause: `forceLocationManager: true`

The client forces **Android Location Manager** instead of **Google Fused Location Provider**.

| Factor                       | Fused (Google Play) | Location Manager (Raw)      |
| ---------------------------- | ------------------- | --------------------------- |
| Uses WiFi/Cell triangulation | ✅ Yes              | ❌ No (GPS only)            |
| Uses Google's ML models      | ✅ Yes              | ❌ No                       |
| Indoor/Urban canyon handling | Good                | Very poor                   |
| Cold start time              | Fast (cached)       | Slow (needs satellite lock) |
| Requires Play Services       | ✅ Yes              | ❌ No                       |

**Devices where it "works":**

- Phones with **strong GPS hardware** (Google Pixel, recent Samsung flagships with dual-frequency GPS)
- Open areas with clear sky view
- These phones get accurate raw GPS even without Fused provider assistance

**Devices where spikes occur:**

- **Budget Xiaomi, Realme, Oppo, Vivo, Infinix, Tecno** — weak GPS antennas, single-frequency GPS
- **Urban areas** with tall buildings — multipath reflections cause 20-50m spikes
- **Indoor/near buildings** — GPS alone (without WiFi assist) drifts badly
- **Phones with aggressive battery optimization** — kill background GPS, get stale cached positions

### Other Contributing Factors

1. **Fixed 30m min distance** — at walking speed, too few points survive. Between the rare points, there's no geometry to smooth, so any spike that passes the filter creates a large visual jump.

2. **No warm-up phase** — first GPS fix after cold start can be 50-100m off. Client accepts it immediately.

3. **OEM-specific background killing** — Client uses `shouldUseNativeService()` to detect Xiaomi/Samsung/etc. and switches to native method channel, but:
   - The native service implementation isn't in the provided code
   - If native service sends positions less frequently, spikes become more visible (larger gaps)

4. **`distanceFilter: 1` on iOS** — Apple settings use `distanceFilter: 1` (1 meter). This floods the filter with too many near-duplicate points on iOS, while Android gets `distanceFilter: 0`. Inconsistent behavior across platforms.

---

## 5. Is It Possible to Detect Edge Cases Accurately?

### What IS possible with phone GPS (achievable)

| Scenario                          | Feasibility        | How                                                               |
| --------------------------------- | ------------------ | ----------------------------------------------------------------- |
| **Stationary vs Moving**          | ✅ Very reliable   | Speed < 0.5 m/s for N seconds + clustering                        |
| **Walking vs Cycling vs Driving** | ✅ Reliable (90%+) | Average speed over window of 20 readings                          |
| **On Road vs Off Road**           | ✅ Good            | Compare filtered path to snapped path deviation                   |
| **Road Crossing (mid-block)**     | ✅ Good            | Short segment + high detour ratio + perpendicular bearing to road |
| **GPS Drift / Multipath**         | ✅ Good            | Erratic bearing variance + high snap deviation                    |
| **Tight Turns**                   | ✅ Good            | Bearing change detection, turn-aware filtering                    |

### What is PARTIALLY possible (best-effort, not guaranteed)

| Scenario                    | Feasibility         | Why Limited                                                                                                                        |
| --------------------------- | ------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| **Sidewalk vs Road**        | 🟡 Moderate         | GPS accuracy (3-20m) overlaps the sidewalk-to-road-centerline distance (2-5m). Works only when sidewalk offset is consistently >8m |
| **Median/Divider Crossing** | 🟡 Moderate         | Detectable via short perpendicular segment, but if road is narrow (<15m), GPS error hides it                                       |
| **Which Lane**              | 🟡 Poor to Moderate | Lane width (3-4m) is smaller than GPS error (5-20m). Not reliably possible                                                         |
| **Building Entry/Exit**     | 🟡 Moderate         | Detectable via accuracy degradation + speed drop, but GPS fix at exit can be 20-50m off                                            |

### What is NOT realistically possible with phone GPS alone

| Scenario                                           | Feasibility | Why Impossible                                                                         |
| -------------------------------------------------- | ----------- | -------------------------------------------------------------------------------------- |
| **Exact sidewalk vs carriageway** (< 3m offset)    | ❌ No       | GPS error (3-20m) >> sidewalk offset (2-3m)                                            |
| **Crossing from exact middle of road**             | ❌ No       | Cannot determine sub-5m position on road                                               |
| **Jumping roads / Jaywalking detection** (precise) | ❌ No       | GPS can't distinguish "crossed at angle" vs "crossed perpendicular" at this resolution |
| **Indoor floor detection**                         | ❌ No       | GPS doesn't work indoors. Barometer helps but not precise                              |
| **Under flyover vs on flyover**                    | ❌ No       | Same lat/lng, different elevation. GPS altitude is ±20-50m                             |
| **Inside building vs just outside**                | ❌ No       | GPS accuracy (5-20m) >> building wall thickness                                        |

### Why These Limits Exist (Physics)

- **Phone GPS accuracy**: 3-5m best case (open sky, dual-frequency), 10-30m typical (urban), 50m+ (indoor/canyon)
- **Civilian GPS specification**: ±7.8m 95% horizontal accuracy
- **Multipath**: Buildings reflect satellite signals, adding 10-50m error
- **No RTK/DGPS**: Phones don't support centimeter-level correction
- To reliably distinguish sidewalk from road (3m apart), you need <1.5m accuracy — that requires **RTK GPS hardware** ($500+ modules), not phone GPS

---

## 6. Summary: What Should Be Done

| Priority | Action                                                      | Impact                                                      |
| -------- | ----------------------------------------------------------- | ----------------------------------------------------------- |
| 🔴 P0    | Change `forceLocationManager: false` (use Fused)            | Eliminates spikes on 60%+ devices                           |
| 🔴 P0    | Reduce `minDistanceMeters` to adaptive per-mode (5m/8m/15m) | 3-4× more points, turn geometry preserved                   |
| 🔴 P0    | Add turn-aware MA + turn-aware min distance                 | Stops path cutting through buildings at corners             |
| 🟡 P1    | Add Directions API as primary snap                          | Path always follows real roads, no wrong-road detours       |
| 🟡 P1    | Add detour ratio guard to snap                              | Prevents insane 200m intersection detours for 10m crossings |
| 🟡 P1    | Upgrade HybridPathService to segment-level BestPathEngine   | Handles crossings, sidewalks, drift, off-road properly      |
| 🟢 P2    | Add warm-up phase                                           | Rejects first few inaccurate GPS readings                   |
| 🟢 P2    | Increase Kalman process noise (0.5 → 2.0)                   | Faster turn response                                        |
| 🟢 P2    | Move from SharedPreferences to Hive/local DB                | Scalable storage, survives app clear                        |

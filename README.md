# RoomPulse — iPhone 17 Pro Sensor Sandbox

Native SwiftUI + RealityKit app for exploring what the iPhone 17 Pro can sense:

- **Live LiDAR neon room mesh**: ARKit scene reconstruction (mesh with classification) drawn as a wireframe over your real walls, floor and furniture, with physics and collision on the real geometry. X-Ray is on by default so 3D markers stay visible through walls.
- **Physics orbs**: tap anywhere to launch a glowing orb that bounces off your real LiDAR surfaces and disappears behind real furniture.
- **COD-style Heartbeat Sensor** (bottom-left, tap to expand): phosphor radar with a sweeping arc, 2 m / 5 m / 10 m rings, nearest-target distance, target count, and a synthesized ping when the sweep crosses a target. Gold/red diamonds = UWB-locked iPhones, cyan/green dots = passive Bluetooth devices.
- **Through-wall phone detector**:
  - *Passive BLE*: scans all nearby advertising Bluetooth devices (no pairing), flags Apple devices (company ID 0x004C), smooths signal strength, estimates distance, and remembers the direction you were facing when each device was loudest. Filter chip switches between Apple-only and all BLE.
  - *UWB lock*: two iPhones running RoomPulse find each other automatically over the local network (MultipeerConnectivity) and use Ultra Wideband (Nearby Interaction) for precise distance and direction, shown as a locked through-wall beacon.
- **Acoustic sonar** (top bar toggle): plays a 15 ms 18–20 kHz chirp every 0.6 s, listens for the echo, estimates rough distance to the wall in front of you, and shows a mini oscilloscope.
- Through-wall target reticles are drawn as a 2D overlay on top of the AR view. 3D BLE markers, locked targets, and persisted room meshes also stay visible through real walls.

## Round 2 additions

- **RoomPulse Friend Beacon (BLE transmit)**: the phone broadcasts the RoomPulse service `7A4E91B0-4F12-4C8A-9E31-5D82A4F0B1C3` with the name `RP:CALLSIGN:SEQ`. Other iPhones running RoomPulse show it as a high-priority **RP FRIEND** target. Tap **PING** to bump the counter; friends get a flashing alert ring and a double chime. Tap **CALL:** to change your callsign (saved). **Beacon TX** turns broadcasting on/off. Note: iOS only broadcasts while RoomPulse is open on screen.
- **Magnetometer + barometer**: live µT reading with a room baseline; a change over 25 µT flags a **Magnetic Anomaly** and (Auto MAG Mark) drops a glowing orange marker on the wall you are pointing at. **PIN MAG** drops one manually. Barometer shows relative altitude and flags pressure spikes (door opening / stairs).
- **Sensor fusion**: **FUSION** bar shows a fused front wall range from LiDAR + sonar with a confidence %, active sensor chips, and the telemetry card lists fused targets with source tags (`UWB`, `UWB+BLE`, `RP-BEACON`, `BLE-APPLE`, `BLE`) and confidence.
- **Clear Orbs** also clears magnetic markers (renamed **Clear** in Round 3).

## Round 3 additions

- **3D RF Heatmap**: tap **RF Map** in the top bar, then walk around the room. Every ~0.35 m you move, RoomPulse drops a translucent glowing cloud ~0.6 m in front of the phone (standing still does not stack clouds). Each cloud's color and size shows the live RF strength from nearby Bluetooth devices and RoomPulse friend beacons:
  - Weak (< 33%): cool deep blue, smallest
  - Medium (33-66%): electric cyan / neon green
  - Strong (> 66%): hot orange / magenta, largest (0.28 m)
- RF strength combines the strongest smoothed signal (RSSI) with how many devices are nearby, smoothed over time. The FUSION bar shows live RF % + cloud count, an RF intensity bar, the band (Weak / Medium / Strong) and which sources back it, plus an **RF-MAP** sensor chip. The telemetry card shows RF MAP on/off, cloud count and RF %.
- Up to 120 clouds are kept (oldest recycled) to hold 60 fps. **Clear** removes orbs, magnetic markers and RF clouds together.
- No NFC entitlements were added, so free Sideloadly signing keeps working. NFC can be enabled later with the paid developer account.

## Round 4 additions

- **Tactical Mod Menu**: tap the orange **MODS** button at the top-right of the HUD to slide out a dark translucent panel. It has grouped sections with an independent ON/OFF toggle and live sliders (each showing its exact current value) for every function. Changes apply immediately while you drag. **Reset Defaults** restores everything; **Done** (or tapping outside) closes it. All settings are saved and restored on the next launch.
  - **LiDAR & Orbs**: LiDAR neon mesh on/off, orb launch speed (2-16 m/s, default 7.5), orb bounce strength (0.1-1.0, default 0.72).
  - **Passive BLE Scanner**: scan on/off, Apple-only filter, RSSI smoothing (0.05-0.90, default 0.25), path-loss exponent that scales estimated meters (1.6-4.0, default 2.4).
  - **Friend Beacon TX**: transmit on/off, PING burst count (1-6 advertising restarts, default 3).
  - **UWB 3D Lock**: on/off.
  - **Acoustic Sonar**: on/off, chirp gain (0.1-1.0, default 0.55), echo sensitivity (0.2-2.5x, default 1.0; higher accepts weaker echoes).
  - **Magnetometer**: on/off, auto-pin MAG markers on/off, anomaly threshold (5-100 uT, default 25).
  - **Barometer**: on/off, pressure spike threshold (0.005-0.10 kPa, default 0.02).
  - **3D RF Heatmap**: on/off, cloud opacity (10-80%, default 35%; restyles clouds already placed), cloud spacing (0.15-1.0 m, default 0.35).
  - **Sensor Fusion & Heartbeat HUD**: LiDAR/Sonar fusion weight (0% = pure sonar, 100% = pure LiDAR, default 80% LiDAR), agreement window (0.10-1.50 m, default 0.35), radar max range (3-25 m, default 12), radar sweep speed (0.3-2.5x, default 1.0).
- The top-bar quick toggles (LiDAR Mesh, BLE Phones, Filter, UWB Lock, Sonar, RF Map) and the Beacon TX / Auto MAG Mark chips read and write the same `ModMenuSettings`, so they always stay in sync with the MODS menu.
- Small default changes from Round 3: orbs launch a bit faster (about 6 m/s before, 7.5 m/s now), sonar chirp volume is 55% instead of full, RF cloud opacity is 35% instead of 38%, and the heartbeat radar range is 12 m with rings at 2.4 / 6 / 12 m instead of 10 m with 2 / 5 / 10 m rings. Adjust any of these in MODS.
- No NFC entitlements were added, so free Sideloadly signing keeps working.

## Free sideload in 3 steps (Windows, no Mac, no paid dev account)

1. **Push this folder to a GitHub repo** (branch `main`). The included workflow `.github/workflows/build-ios-ipa.yml` runs automatically on push (or manually from the Actions tab via "Run workflow").
2. **Download the IPA**: open the repo's **Actions** tab, click the latest run, and download the **RoomPulse-unsigned** artifact. Unzip it to get `RoomPulse-unsigned.ipa`.
3. **Install with Sideloadly**: plug in the iPhone 17 Pro, open Sideloadly on Windows, drag in `RoomPulse-unsigned.ipa`, sign in with your free Apple ID, and press Start. On the iPhone, trust the developer under Settings > General > VPN & Device Management. A free Apple ID signature lasts 7 days; re-run Sideloadly (or use SideStore/AltStore auto-refresh) to renew. With the paid developer account the same project can go to TestFlight.

On first launch, allow Camera, Bluetooth, Local Network and (for sonar) Microphone.

## Build locally on a Mac

```bash
brew install xcodegen
xcodegen generate
open RoomPulse.xcodeproj
```

## Notes / limits

- Bluetooth distance is a rough estimate from signal strength; walls and bodies weaken signals. Bluetooth direction is estimated from where the signal peaked as you sweep, so sweep slowly around the room.
- UWB direction needs both phones running RoomPulse and works best with a clear-ish path; expect reduced accuracy through heavy walls.
- Sonar distance is approximate and works best facing a large flat wall.
## Live BLE triggers

- The passive scanner keeps `AllowDuplicates` on so CoreBluetooth delivers a live RSSI packet stream, ignores invalid readings such as `127`, and tracks a rolling 2.5 s baseline, delta, and jitter per device.
- A red trigger fires when a tracked device (or a tripwire anchor) crosses the Sensitivity threshold (2–10 dBm, default 4.8). The HUD holds the red highlight, then decays it as the signal settles, and a haptic thump fires with a short cooldown.
- Startup stays quiet: packets are scored in the background, the main screen shows a Scanning indicator plus a live dBm delta pulse line, and devices appear on the AR view / radar only when they trigger or when you lock a target. **LOCK TARGET** opens a picker; Unlock returns to smart filtering. **DEVICES** still opens the full lab list.
- **Tripwire Mode** baselines stationary ambient BLE devices and watches for body-absorption dips (about 2–6 dBm, scaled by Sensitivity), flashing red only when a tripwire trips.

## Build 3

- **Sure + static 3D BLE boxes**: the AR scene stays clear while BLE positions are still noisy. A device gets a locked 3D box only after high position confidence (enough live RSSI samples, multiple camera angles, and low triangulation residual). After lock, the box stays anchored and only nudges if confidence genuinely improves. **Clear** / rescan releases the locks.
- **25-device phone isolation**: after a ~3 s baseline, stationary gadgets (TVs, plugs, speakers, routers) are muted from the phone-finder view and kept as Tripwire anchors. The finder ranks the top 1–3 Apple Continuity (`0x004C`) / Android phones with a Hot / Cold bar. **Tap-Near Lock** holds for ~2 s on an ultra-close `> -50 dBm` signature and tracks that phone by Continuity / payload fingerprint.
- **Tripwire tab**: dedicated HUD tab with live stationary-anchor status, red body-absorption dip triggers, sensitivity, and the dBm delta pulse line.
- **Barometer room view**: the scanned LiDAR mesh stays visible. Pressure / movement events drop a fading 3D after-image trail through the room.
- **PULSE tab**: sits to the right of the existing RADAR scanner tab. Left pane is a live BLE heartbeat ECG (red on trigger). Right pane is a live barometer movement monitor, shown over the scanned room.

## Build 4

- **Collapsed HUD tabs**: TRIGGER / tripwire controls live in the **TRIPWIRE** tab, phone finder lives in **PHONES**, and every panel starts closed. The live AR camera view stays open with only the top bar and tab pills.
- **Dual heartbeat radars**: bottom-left **RADAR** still opens the BLE **HB SENSOR**. Bottom **BARO HB** opens a matching circular radar in the bottom-right for barometer, LiDAR, sonar, magnetometer, and fused-range movement, with sweep, rings, after-image pings, and a red flash on spikes.
- **Clear camera view**: barometer after-images are small world-space pings on scanned surfaces. They no longer spawn as giant translucent blobs in front of the lens.

## Build 5

- **True see-through-walls**: RealityKit scene-understanding occlusion is off. Physics, lighting, and collision stay on so raycasts and orbs still hit real walls, while 3D BLE markers, locked targets, persisted room meshes, and HUD distance tags remain visible through those walls.
- **No fake cyan circles**: barometer spikes no longer drop camera-center cyan spheres or auto `G` pins. Nothing is placed wherever the crosshair happens to aim.
- **Real LiDAR movement after-images**: opening **BARO HB** keeps the scanned room mesh as the static baseline. Live `sceneDepth` is compared against that baseline at about 8 Hz. Only high-confidence points that move closer / change by more than 0.18 m, sit farther than 0.4 m from the lens, and survive camera-jitter filtering spawn fading 3D ghosts at the actual world position of the moving person, hand, or object. Ghosts stay in world space and fade over about 3 seconds.
- **Honest BARO HB**: the bottom-right radar shows only real movement blips. The footer and BARO HB panel show live ambient pressure delta in Pa, the real waveform, and a door-draft / pressure-wave trigger. **Re-Lock Baseline** snapshots the static room again.

## Build 6

- **One-tap BLE spam toggle**: a prominent **BLE: CLEAN** / **BLE: ALL** pill sits on the main HUD. CLEAN (default) keeps the filtered high-confidence static 3D markers and quiet startup. ALL disables that static/high-confidence filter so every live BLE device from `BLEScannerManager` renders immediately in 3D AR, HUD overlays, and the BLE radar.
- **Rainbow LiDAR wireframe**: Build 6 tried a custom CPU rainbow mesh. That path is removed in Build 7.

## Build 7

- **Native LiDAR wireframe restored**: Wireframe mode uses Apple's hardware-accelerated `ARView.debugOptions.showSceneUnderstanding` overlay. ARKit draws the iconic multi-colored LiDAR triangles on the GPU with no CPU `MeshResource` rebuilds on `ARMeshAnchor` updates.
- **X-Ray stays see-through**: scene-understanding `.occlusion` remains off, so BLE / UWB / MAG pins and movement after-images stay visible through walls. Physics, lighting, and collision stay on.
- **Build 5 after-images kept**: BARO HB still compares live `sceneDepth` against a throttled static-room baseline, with **Re-Lock Baseline** and the honest live `Pa` readout.
- **Build 6 BLE toggle kept**: the one-tap **BLE: CLEAN** / **BLE: ALL** pill stays on the main HUD and in TOOLS / MODS. Marker meshes and materials are cached so raw BLE spam does not rebuild boxes every HUD tick.

## Build 8

- **PHONE FINDER tab**: collapsible HUD tab to pick the target phone. Existing PHONES / BLE CLEAN / ALL / UWB Lock / rainbow LiDAR wireframe / see-through-walls / movement after-images stay as they were.
- **Same-Wi-Fi pairing**: when the lost phone also runs RoomPulse, Bonjour / MultipeerConnectivity (`_roompulse-uwb`) discovers it, exchanges Nearby Interaction tokens, and runs an `NISession` with camera assistance on the shared ARSession for UWB distance, direction, and world position.
- **Be Found**: the lost phone turns on **Be Found**, keeps advertising, and chirps + flashes (screen + torch) when the finder taps **PING**.
- **No app on the lost phone**: BLE RSSI samples tagged with ARKit camera positions update a probability grid over the scanned room. Walking tightens the posterior.
- **Pixel fog**: a soft glowing voxel cloud anchored in world space at the estimate. Size equals uncertainty and shrinks to a tight bright cluster when UWB locks. Low opacity, visible through walls, gentle pulse. Distance readout, off-screen edge arrow, density and color sliders.
- People-through-walls (BARO HB LiDAR after-images) is unchanged.

### Test Phone Finder with two iPhones

1. Install Build 8 on two iPhone 17 Pros. Put both on the same Wi-Fi. Allow Camera, Bluetooth, Local Network, and Nearby Interaction.
2. **UWB path**: on the lost phone open RoomPulse, open **PHONE FINDER**, turn **Be Found** on, and leave the phone in a couch or another room. On the finder, open **PHONE FINDER**, wait for the peer name, tap it. Sweep the finder phone slowly so camera assistance can converge. Pixel fog should collapse onto the lost phone and stay visible through walls. Tap **PING**: the lost phone chirps and flashes.
3. **BLE path**: turn RoomPulse off on the lost phone (or use a phone without the app). On the finder, pick that phone in **PHONE FINDER**, then walk a few meters around the room. The fog starts wide and tightens as RSSI samples from new camera poses arrive. The distance pill and edge arrow track the estimate when it is off screen.
4. Confirm the rainbow LiDAR wireframe, X-Ray markers, BLE CLEAN/ALL, BARO HB after-images, and collapsible tabs still behave as in Build 7.

- Bundle ID: `com.drewfelldown.roompulse` · iOS 17.0+ · Swift 5.9.

# How Airband Works

Technical details on how Airband interacts with macOS CoreAudio, Bluetooth, App Sandbox, Sparkle updates, and battery benchmarking.

## Stereo HFP and CoreAudio (`BTAudioHALPlugin`)

AirPods Pro 2 (and later), AirPods 4, and AirPods Max 2 (USB-C) support Apple's Stereo HFP mode, which carries 48 kHz wideband stereo output alongside microphone input instead of falling back to 16 kHz mono or 24 kHz low-stereo SCO.

Airband talks directly to Apple's `BTAudioHALPlugin` through its CoreAudio properties:

- **`shsp` (`kBluetoothAudioDevicePropertyStereoHFPSupported`):** Headset capability flag.
- **`shal` (`kBluetoothAudioDevicePropertyStereoHFPAllowed`):** Drops to `0` while macOS blocks Stereo HFP due to a connected Bluetooth HID accessory.
- **`btfo` (`kBluetoothAudioDevicePropertyFormat`):** `1` requests Stereo HFP (`tsco`), `0` returns the headset to standard A2DP (`tacl`).
- **`avcp` (`kBluetoothAudioDevicePropertyCurrentAudioProfile`):** Current active profile (`tacl` for A2DP, `tsco` for SCO/Stereo HFP).

### Avoiding 24 kHz Low Stereo

On some macOS and AirPods combinations, Apple's Bluetooth audio plugin only upgrades to 48 kHz High Stereo when output audio is idle at the moment `btfo = 1` is written; writing `btfo = 1` while audio is playing lands in 24 kHz Low Stereo. On other Macs it lands in 48 kHz anyway, and apps like Spotify or Electron helpers can hold output IO open even while paused.

Airband tries sending `btfo = 1` once even if output IO is running. If that attempt lands in 24 kHz, Airband releases once, remembers that headset UID for the session, and waits for a brief playback pause before engaging from then on. If a headset ever drops to 24 kHz later, Airband cycles `btfo` once output goes idle to recover 48 kHz.

### Volume and stereo balance protection

Across A2DP (`tacl`) and Stereo HFP (`tsco`) transitions, `bluetoothd` can push a stale cached HFP volume or skew left/right channel balance. Airband snapshots your A2DP volume before switching, fades out cleanly on entry, and writes explicit left and right channel volumes to keep output level and centered.

### Instant Mic (zero-stream `IOProc`)

On standard macOS, opening the AirPods mic switches profiles from `tacl` to `tsco` on demand, adding roughly 1.2 seconds of startup delay. With **Instant Mic** enabled, Airband attaches a silent, zero-stream CoreAudio `IOProc` (`InputKeeper`) to the paired AirPods input device once `avcp` reaches `tsco`. That keeps the Bluetooth mic transport warm so dictation and calls start in under 100 ms without recording, storing audio, or lighting up the macOS orange microphone dot.

After a Bluetooth reconnect, the AirPods output device can appear before the paired input device. Airband adopts the late-appearing input device ID automatically and starts `InputKeeper` once it registers (so closing a mic app later does not make `BTAudioHALPlugin` tear down and rebuild eSCO mid-playback).

On release (`btfo = 0`), Airband stops `InputKeeper` and waits for input IO to drain before writing `btfo = 0` (otherwise `BTAudioHALPlugin` ignores the release), then waits for `avcp` to return to `tacl` before allowing any subsequent engage.

## Known hardware and firmware constraints

- **Stem press remapping:** While `tsco` is active, AirPods firmware remaps a single stem squeeze from media play/pause to call mute/unmute (with its built-in chime). This happens in headset firmware and cannot be changed over CoreAudio.
- **Sound signature and Spatial Audio:** While `tsco` is active, AirPods firmware switches from A2DP media tuning to its bidirectional SCO DSP pipeline and macOS disables Spatial Audio (`spmd = 0`).
- **Bluetooth HID blocking (`shal = 0`):** Connected Bluetooth keyboards, mice, trackpads, and game controllers cause macOS to block Stereo HFP or drop SCO to 16 kHz mono. Airband inspects `IOServiceMatching("IOHIDDevice")` in the IORegistry (matching Bluetooth transport + Generic Desktop input usages or Digitizer usage page) to identify blocking accessories by name inside the App Sandbox without requiring Bluetooth permissions.
- **Playback deferral cap:** `Keep Active While Playing` defers idle pauses while audio output is running, capped at 30 minutes so a stuck silent browser tab cannot prevent idle pause indefinitely.

## App Sandbox and Sparkle updates

Airband runs inside the macOS App Sandbox with only `com.apple.security.device.audio-input` on the main app (plus Mach lookup exceptions for Sparkle's XPC services). The main app has no network entitlement and no Bluetooth entitlement.

Updates are opt-in: `Check for Updates Automatically` and `Install Updates Automatically` default to off, so Airband makes zero network requests until you click **Check for Updates…** or opt in.

When checking for updates:

1. Sparkle 2's sandboxed `Downloader.xpc` (`network.client` only) fetches the EdDSA-signed appcast (`https://kaeden.codes/apps/airband/appcast.xml`, redirecting to Tangled's `releases` branch).
2. Sparkle's unsandboxed `Installer.xpc` handles installation after signature verification.
3. Background checks never open a Sparkle window; state surfaces only through the menu bar dot and the top menu row.

## Battery benchmarking

To measure drain on your own AirPods without adding Bluetooth entitlements to `Airband.app`, run the standalone CLI logger alongside Airband:

```sh
swift scripts/battery-logger.swift
```

It logs Bluetooth profile (`avcp`), sample rate, `shsp`/`shal`/`shen`, media playback state, mic state, volume, listening mode (`lstm`), AirPods L/R/Case battery percentage, and Mac battery percentage to CSV.

### Reference idle benchmark (AirPods Pro 2, ANC)

Controlled same-session idle run on AirPods Pro 2 (`75% -> 51%` battery, ANC active throughout, no background playback, 60 s polling):

| Mode | Duration | OLS Drain (Avg) | Implied Idle Life | Delta vs Normal Audio |
|---|---:|---:|---:|---:|
| Normal Audio (`tacl`, Airband Off) | 31.1 min | 9.7%/hr | ~10.3 h | Baseline |
| High Stereo (`tsco`, Instant Mic Off) | 36.2 min | 14.0%/hr | ~7.1 h | +4.3%/hr |
| High Stereo + Instant Mic (`tsco`, `IOProc` active) | 29.1 min | 13.6%/hr | ~7.4 h | +3.9%/hr (~0% vs High Stereo) |

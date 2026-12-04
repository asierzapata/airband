<img src="Resources/icon-readme.png" alt="Airband" width="96" height="96" />

# Airband

**[Download from Tangled Releases](https://tangled.org/kaeden.codes/airband/tags)** · macOS 26+ (Apple silicon) · AirPods Pro 2+ & AirPods 4

Keep your AirPods sounding great when you use the microphone.

Normally on macOS, the moment any app opens your AirPods microphone (a call, voice chat, or dictation), your music and system audio drop into muffled call mode and the mic takes a beat to wake up. Airband sits in your menu bar and keeps your audio in full-range stereo while the mic stays ready to start almost instantly.

<img src="Resources/screenshot.png" alt="Airband menu bar popover" width="320" />

## How it works

AirPods Pro 2 (and later) and AirPods 4 support Apple's Stereo HFP mode, which carries 48 kHz wideband stereo output alongside microphone input instead of falling back to 16 kHz mono or 24 kHz low-stereo SCO. Airband talks directly to Apple's `BTAudioHALPlugin` via its CoreAudio format selector (`btfo`) to keep supported AirPods in 48 kHz High Stereo whenever output audio is idle at handoff, waiting briefly for a playback pause if needed so macOS does not fall back to 24 kHz. With `Instant Mic (<100ms)` enabled, Airband also attaches a silent, zero-stream CoreAudio `IOProc` to the paired AirPods input device so the Bluetooth mic transport stays warm without recording or storing any audio. Across A2DP and Stereo HFP transitions, Airband snapshots your A2DP volume, writes explicit left and right channel levels so `bluetoothd` cannot blast cached HFP volume or skew stereo balance, and automatically releases High Stereo when your Mac sleeps or sits idle.

## Install

Download `Airband.dmg` from the [latest release on Tangled](https://tangled.org/kaeden.codes/airband/tags) and drag Airband to Applications. Release builds are Developer ID signed and notarized.

## Menu and behavior

The top row switches Airband on or off and shows the current audio state. Below it, the device row shows the active headset and sample rate, or turns into a picker when more than one Bluetooth headset is connected.

- `Instant Mic (<100ms)` holds a silent, zero-stream CoreAudio input on the AirPods so the microphone starts in under 100 ms. It needs macOS Microphone permission, never records or stores audio, and is optional.
- `Idle Pause` releases High Stereo after a period of inactivity. It defaults to 10 minutes, with `Keep Active While Playing` on so active audio playback defers the pause.
- `Options` has `Auto-enable on Connect`, `Pause on Sleep` (on by default), and `Pause on Screen Lock` (off by default, so locking your screen does not drop High Stereo unless you turn it on). It also holds `Show Rate in Menu Bar`, `Launch at Login`, update controls, and a `Diagnostics` submenu for device state and the event log.

## Known limitations

- **Play/Pause stem press:** While Stereo HFP (`tsco`) is active, AirPods firmware remaps a single stem squeeze from media play/pause to call mute/unmute (playing its built-in chime). This happens in AirPods firmware rather than macOS and cannot be disabled over CoreAudio.
- **Slightly lighter bass / sound signature:** While Stereo HFP (`tsco`) is active, AirPods firmware switches from A2DP media tuning to its bidirectional SCO DSP pipeline and macOS disables Spatial Audio (`spmd = 0`), which makes the low end sound slightly thinner than A2DP.
- **Switching while audio is playing:** Apple's Bluetooth audio plugin only upgrades to 48 kHz High Stereo when output audio is idle at the moment Stereo HFP engages; if audio is playing, Airband waits for a brief pause before switching so it does not drop to 24 kHz.
- **Bluetooth HID devices:** Some Bluetooth mice or controllers can force macOS's Bluetooth stack down to 16 kHz mono during SCO; Airband detects this and shows a warning in the menu.

## Updates

Airband checks for updates silently in the background via Sparkle 2 without showing a window. When an update is available, a small dot appears on the menu bar icon and `Update Available (vX.Y.Z) — Install & Restart` appears at the top of the menu. Updates are never installed on quit unless you click install or opt into `Install Updates Automatically` under `Options`; `Check for Updates…` lives there too.

The update feed is at `https://kaeden.codes/apps/airband/appcast.xml`, which redirects to the signed `appcast.xml` on Tangled. Both the updates and the feed itself are EdDSA-signed.

## Building from source

Requires Xcode 27.2.

```sh
swift test
./scripts/build-app.sh
./scripts/make-dmg.sh
```

`build-app.sh` writes `dist/Airband.app`. It signs with the Developer ID identity if that certificate is in your keychain and falls back to ad-hoc signing otherwise; set `SIGN_IDENTITY=-` to force ad-hoc signing. `make-dmg.sh` packages `dist/Airband.app` into `dist/Airband.dmg`.

## Contributing and releases

If anything doesn't work as expected, please open an issue on either [Tangled](https://tangled.org/kaeden.codes/airband/issues) or [GitHub](https://github.com/kaedendev/airband/issues), or open a pull request on [Tangled](https://tangled.org/kaeden.codes/airband/pulls). The primary repo and releases live on Tangled at [tangled.org/kaeden.codes/airband](https://tangled.org/kaeden.codes/airband); [github.com/kaedendev/airband](https://github.com/kaedendev/airband) is a read-only mirror for GitHub Issues, so send patches and pull requests on Tangled rather than GitHub.

Releases are built, signed, notarized, and published locally from a Mac with `./scripts/release.sh 1.0.0`, which runs `swift test`, signs and notarizes the app and DMG with the local Keychain, pushes the tag and artifact to Tangled, and updates the signed Sparkle `appcast.xml` on the `releases` branch.

## Credits

Inspired by [Superwhisper Pods](https://github.com/superultrainc/pods), which solves the same AirPods mic and playback quality problem on Linux.

## License

MIT. See [LICENSE](LICENSE).

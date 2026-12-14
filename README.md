<h1 align="center"><img src="docs/images/audio-mark.svg" width="36" height="36" align="absmiddle" alt="Blue A with three dots on a white rounded square"> mac-bt-audio</h1>

<p align="center">English · <a href="README_CN.md">简体中文</a></p>

<p align="center"><strong>One source. Multiple outputs.</strong><br>System audio routing for macOS · Menu bar + command line</p>

<p align="center"><img src="docs/images/audio-routing-banner.svg" width="960" alt="Black and white illustration of one system audio waveform branching into three aligned output waveforms"></p>

mac-bt-audio captures system audio through CoreAudio Process Tap and forwards it in sync to selected Bluetooth, built-in, wired or USB outputs. Each output has independent volume, mute and delay controls.

| Requirement | Interface |
| --- | --- |
| macOS 14.2 or later · Swift 6-capable toolchain | Menu bar app · Command line |

## 01 / Menu bar app

### Build and open

```sh
./scripts/build-app.sh
```

Open the project's `dist` folder in Finder and double-click `MacBTAudio.app`. The app opens its control panel automatically and places a speaker icon in the menu bar, with no Dock icon. If the menu bar icon is hidden by the notch or limited space, the control window appears at the top right of the main screen; drag it or press Esc to close it. Open MacBTAudio again through Finder or Spotlight at any time to bring up the running app's control panel.

To install in Applications, run `./scripts/build-app.sh --install`, then double-click `/Applications/MacBTAudio.app`.

The build script prefers the first valid local Apple Development certificate, signs the app and verifies it. Rebuilding with the same certificate lets macOS identify the app by its bundle identifier and certificate chain, helping prevent Screen & System Audio Recording permission from becoming invalid when the `cdhash` changes. Set `SIGN_IDENTITY` to a certificate name or hash to choose a certificate. When none is specified and no valid local Apple Development certificate is available, the script falls back to ad-hoc signing.

### Start, adjust, stop

1. **Select outputs.** Check the devices you want and click **Start Sync** (「开始同步」). The menu bar speaker icon also opens the panel. A single device is supported. During sync, checking or unchecking devices immediately switches the active outputs. Unchecking the last device stops sync and restores the previous macOS output.
2. **Play audio.** Once audible frames are captured and all selected routes are running, the panel shows a green syncing status (「正在同步」). Adjust volume and mute independently in each device row. Use the arrow at the end of a row to expand the 0–500 ms delay calibration: automatic alignment always uses device-reported values, and the slider adds a further 0–500 ms trim. Click `Auto` to clear the trim. Expand live status (「实时状态」) to inspect capture rate, nonzero output frames, smoothed buffer level, correction ppm and counters.
3. **Reconnect if needed.** A disconnected device or format change stops sync and displays the reason at the top of the panel. Reconnecting restores the previous selection and per-device settings; click **Start Sync** again.
4. **Return to the system output.** Click **Stop Sync** (「停止同步」) or **Quit** (「退出」) to restore the previous macOS output. If a device row reports that the system is muted (「系统已静音」) or its volume is too low, check that device in macOS Sound settings.

### Audio recording permission

At the first sync, allow system audio recording when prompted. The panel remains responsive while waiting for confirmation. If CoreAudio times out waiting for authorization, the app cleans up and retries once.

If permission is denied, or audio is playing but no audible frames have been captured five seconds after the session starts, use **Open Privacy Settings** (「打开隐私设置」) or go to **System Settings → Privacy & Security → Screen & System Audio Recording** and allow MacBTAudio. Quit and reopen the app after granting access.

If permission becomes invalid after rebuilding and ad-hoc signing the `.app`, turn MacBTAudio off and back on in **System Settings → Privacy & Security → Screen & System Audio Recording**, then restart the app.

## 02 / Command line

### Build and permissions

```sh
swift build -c release
.build/release/mac-bt-audio list
swift test
```

Use the Release build for playback on real devices so that real-time resampling follows the optimized code path.

On the first `run`, allow system audio recording when prompted. If permission is denied or capture remains all-zero during playback, open **System Settings → Privacy & Security → Screen & System Audio Recording** and allow the program or terminal host named in the prompt, then exit and restart the command. The CLI embeds `CFBundleIdentifier` and `NSAudioCaptureUsageDescription` to help verify which program owns the permission and why it requests access.

### Verify on real devices

1. **Find the devices.** Connect two outputs and run `.build/release/mac-bt-audio list`. Note their numeric IDs or use UIDs. An asterisk marks the current default output; numeric IDs may change after reconnecting.
2. **Start the session.** Replace `85` and `92` with the actual IDs and run `.build/release/mac-bt-audio run --device 85 --device 92`. Startup prints the PID, device details and automatic delay table.
3. **Listen and adjust.** Play music or a metronome. Enter `volume 85 50`, `mute 85` and `unmute 85` to confirm that only the selected device changes. Use `status` to inspect the automatic baseline and add 1–5 ms of trim. For a 143 ms baseline, for example, `delay 85 2` gives a total of 145 ms; `delay 85 auto` restores the automatic value. Put both devices near each other, listen to the beat and watch correction ppm, smoothed and target buffer levels, and underrun, overflow and resync counters. Raw buffer levels vary as callbacks write and read in batches. When investigating noise, also check the PCM formats of the Process Tap and each stream, the AudioBufferList buffer count, left/right channel strides and invalid callback counters. Global capture includes other apps playing at the same time; leave only the test source playing when comparing results.
4. **Check cleanup.** Enter `quit` or press Ctrl-C. Any system audio still playing should immediately return to the previous macOS output path. You can also send SIGTERM to the PID printed at startup to verify exit cleanup.

| Control | Behavior |
| --- | --- |
| `delay <ID> <0-500>` | Adds 0–500 ms of trim on top of automatic alignment, in 1 ms steps. |
| `delay <ID> auto` | Clears the trim and restores the automatic value. |
| `run --device <ID\|UID> --allow-single` | Runs a single output for troubleshooting. |
| `help` | Lists all interactive commands. |

Automatic mode compares the total reported latency of each device, its main-channel stream, safety offset and one buffer period. The slowest device receives 0 ms of added delay; values above 500 ms are clamped with a warning.

## 03 / Audio engine

- **Control and rendering.** Swift handles device enumeration, session lifecycle and interaction. C runs the IOProc, lock-free SPSC, polyphase band-limited FIR resampling, crossfading delay lines and volume ramps. CoreAudio timestamps establish a common starting point; a PI controller adjusts the resampling step using the target buffer level.
- **Rates and clocks.** The nominal sample rate comes from the validated HAL PCM format and determines the initial resampling ratio. Measured per-route frame rates use the number of frames actually processed by callbacks and the host clock for IO periods. HAL's actual sample-rate property is estimated from device timestamps; output sample time and rate scalar describe the device timeline. Persistent buffer-level error directly reflects the gap between production and consumption, which the PI controller corrects.
- **Alignment limits.** Automatic alignment uses CoreAudio-reported values. Bluetooth codec and internal buffering latency can change; perceived alignment and long-term drift with two Bluetooth devices still require testing on real hardware.
- **Formats and lifecycle.** Native Float32 PCM virtual streams are required. Device disconnection or a selected device/capture format change stops the session and releases capture. Run `list` again before starting a new session.
- **Recovery.** A route that underruns or overflows fades out, prefills again and fades back in. `status` counts resyncs; check the perceived alignment of both outputs again after a resync.

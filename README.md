<img src="https://github.com/Roenbaeck/tubeist/blob/8dc94e3895936ae2c1c6d8ac17cb4d7cbd5aedec/Tubeist/Assets.xcassets/AppIcon.appiconset/TubeistIcon.png" alt="Tubeist icon" width="110" height="110">&nbsp;&nbsp;&nbsp;<a href="https://apps.apple.com/us/app/tubeist/id6740208994"><img src="https://github.com/Roenbaeck/tubeist/blob/a706314e3155cb0dbda8ef6c0ac0965b5883a55b/Download_AppStore.svg" alt="Download Tubeist on the App Store"></a>

# Tubeist

Tubeist is a native Swift 6 camera app for recording and streaming HDR video from an iPhone. It sends 10-bit HEVC HLG video and AAC audio to YouTube over HLS. VideoToolbox and an AAC encoder feed MPEG-2 TS segments directly. When local recording is enabled, AVAssetWriter saves the same compressed samples as fragmented MP4 without another encode.

Tubeist is designed for events, sports, education, performances, and other long-form productions where image quality matters more than conversational latency. Watch [Tubeist demos on YouTube](https://youtube.com/playlist?list=PLFnkPgO2HxdAp_YiFVSWVpyak--0y6m5U&si=b2vjD-jVe0FY2egZ).

![Tubeist camera interface without effects](screenshots/6.3-inch/iPhone16_Pro_Without_effects.PNG)

## Features

- YouTube HLS streaming from the iPhone
- HEVC HLG video and AAC audio, preserving 10-bit 4:2:2 when both the camera and hardware encoder support it, with 4:2:0 fallback and a Settings switch to stay on 4:2:0
- Record-only, stream-only, and simultaneous stream-and-record modes
- Fragmented MP4 local recordings using the original encoded media
- Built-in presets from 540p through 4K, subject to the selected camera's capabilities
- Manual focus, exposure, white balance, zoom, stabilization, and camera controls
- Local and external monitoring options
- Live bandwidth, buffer, CPU, battery, and thermal information
- Gradual bitrate reduction for sustained congestion, with a quality floor and prompt recovery
- Optional 15-, 30-, or 60-second disk buffering to preserve more footage during slow uploads
- Web overlays for graphics and live information
- Apple Watch stream controls and an optional separate, centered status page
  with bold, italic, and monospaced Markdown from any compatible HTTP/HTTPS
  service; see [external status setup and formatting](Docs/ExternalStatus.md)
- Built-in image styles and effects
- Optional Google sign-in for YouTube broadcast discovery and management

## Website and support

Visit the [Tubeist website](https://www.uptochange.com/tubeist/) for an overview
and the [support guide](https://www.uptochange.com/tubeist/support.html) for setup
and troubleshooting. You can contact [support@uptochange.com](mailto:support@uptochange.com).
Personal and commercial use are welcome; see
[use and licensing](https://www.uptochange.com/tubeist/licence.html).

## Installation

Tubeist is available on the [App Store](https://apps.apple.com/us/app/tubeist/id6740208994), and public builds are also distributed through [TestFlight](https://testflight.apple.com/join/atDHXHWy).

To build from source:

1. Clone this repository.
2. Open `Tubeist.xcodeproj` in Xcode 26 or later (CI uses Xcode 26.2).
3. Select your development team and a connected iPhone.
4. Build and run.

Tubeist requires iOS 18 or later and a physical iPhone with an HDR-capable capture format. The project has no external framework dependencies.

## Streaming to YouTube

The selected video bitrate is a ceiling. During sustained congestion, Tubeist
adjusts it at two-second segment boundaries and restores quality as soon as the
connection improves. Simultaneous recordings follow these bitrate changes;
recording-only sessions keep the selected bitrate target. Preservation mode can
temporarily reduce quality further when bandwidth cannot sustain the normal floor.
See the [controller design and validation](Docs/AdaptiveBitrate.md)
for tuning assumptions and limitations.

In Tubeist Settings, **Sign in with Google**, then choose **Create stream key**. Tubeist creates a reusable HLS stream and fills in the key. Set your title, visibility, audience, and other broadcast preferences, then Save. Your first broadcast is created and attached to the stream when you tap Start. New broadcast drafts default to private. Your YouTube channel must already be eligible and enabled for live streaming; Google account verification and channel activation cannot be performed through the streaming API.

You can also paste an existing **HLS** stream key. An RTMP or RTMPS key is not interchangeable with an HLS key. **Use a Tubeist stream key** switches the draft to the reusable key Tubeist created for the signed-in account, creating one if necessary. That explicit action creates the key on YouTube immediately, but it only becomes the app's saved key when you press Save. Repeating the action reuses its remembered key.

Manual-key streaming does not require Google sign-in. Signing in is optional and lets Tubeist discover the matching HLS ingestion resource, display broadcast state, and apply supported metadata and broadcast settings. For signed-in streaming, Start reuses a ready broadcast or creates and binds one using your saved preferences when no current broadcast exists. App-created events start automatically when ingestion begins, and YouTube's automatic stop is enabled. Discovery searches active and upcoming events, checks each page before requesting another, and remembers stream IDs within the Google authorization so later loads can validate them directly. Completed broadcast history is not enumerated. If only an unfamiliar pasted key is available, its stream resource is located once, stopping at the first matching page. Tubeist's Stop drains and acknowledges every accepted media segment, waits ten seconds from the final media acknowledgement, publishes and acknowledges the terminal HLS playlist, and then closes ingestion. For signed-in streams it polls YouTube every five seconds and requests broadcast completion after two consecutive inactive responses from requests begun after ENDLIST acknowledgement, with a 120-second fallback if that signal does not arrive. Other statuses or failed health lookups reset the consecutive count. If YouTube already reports completion, Tubeist skips the request. The waits and completion request respect the overall shutdown deadline; insufficient time leaves completion to YouTube auto-stop rather than forcing an early transition. Upload acknowledgement does not prove that YouTube has archived the full ending. The monochrome YouTube indicator is shown only while signed in and remains red until YouTube reports that the broadcast is no longer live. Manual-key-only users must prepare and complete the broadcast in YouTube. Settings uses standard Cancel/Save semantics: Cancel discards the staged edits, while Save stores them locally. Saving never creates or modifies a YouTube event; the saved broadcast preferences are sent during the next explicit Start preflight.

Signed-in streams also check YouTube's ingest health for the stream selected at Start. Polling runs every ten seconds during the first two minutes, then once per minute while healthy or every thirty seconds when health is uncertain or problematic. Failed API checks back off to five minutes and do not stop uploads. Fresh YouTube errors turn the stream health indicator red; warnings turn it yellow. Missing or stale health is shown as unknown rather than healthy, with a one-minute startup grace period. Changed issues and recovery are logged, and a brief on-screen message points to the log when attention is needed. Tap the YouTube indicator to refresh both broadcast status and ingest health. This works in release builds and Battery Saving Mode, requires Google sign-in, and does not change encoding or bitrate settings. These API reports describe ingest health, not acknowledgement that each segment has reached playback or the archive.

Open the log and use the **Debug**, **Info**, **Warning**, and **Error** filters to show any combination of severities. All are selected initially; leave only Warning and Error selected to focus on problems. **Copy log** copies the matching retained entries as text, including timestamps, severity, repeat counts, and app/iOS version details. Filters affect viewing and copying; the logging settings control which messages are collected. Enable debug logging before starting a diagnostic stream to include the detailed YouTube responses. The log retains up to 1,000 distinct messages and coalesces repeated messages, so copy it soon after a problem occurs.

Debug builds offer an opt-in [manual stream-ending experiment](Tools/Acceptance/README.md#manual-stream-ending-experiment-debug-only) for investigating missing final seconds. It disables ENDLIST and automatic completion and requires ending the broadcast manually in YouTube Studio.

If Tubeist is accidentally sent to the background while live, returning within three seconds resumes the same capture session instead of ending the YouTube event. Opening the screenshot editor immediately after taking a screenshot allows up to ten seconds to return. iOS pauses the camera while Tubeist is in the background. Remaining there beyond the grace period commits the stream to a normal, fully drained Stop; returning afterward restores camera monitoring.

See YouTube's official [HLS ingestion guide](https://developers.google.com/youtube/v3/live/guides/hls-ingestion) for help creating a compatible stream.

### Output modes and presets

Tubeist supports:

- local recording without streaming;
- YouTube streaming without a local recording; and
- YouTube streaming with a simultaneous local recording.

Built-in presets cover 540p, 720p, 1080p, 1440p, and 4K at frame rates supported by the selected iPhone camera. Custom presets are limited to formats that the camera reports as HDR-capable. Available combinations depend on the device, selected lens, thermal state, storage, and network capacity.

### Starting and stopping

Before starting, confirm that Tubeist has Camera and Microphone access, the selected camera supports the chosen preset, and the phone has sufficient upload bandwidth and free storage.

Stopping is complete when enabled outputs have finalized. Keep Tubeist open while the control shows the orange stopping state so the recording can close cleanly and the accepted streaming tail can finish uploading.

In **Settings → Upload Buffering**, choose **Stay live** (the default) or preserve
up to **15, 30, or 60 seconds** of waiting footage on disk. Uploads start immediately.
Preservation allows extra delay during network trouble, removes only the oldest
excess when the buffer fills, and drains the remaining footage on Stop within the
shutdown time limit. On weak links, the emergency video rate adapts to measured
bandwidth after reserving room for audio, overhead and draining queued footage.
This can also lower quality in simultaneous recordings. Tap **Save** to apply the choice to the next stream. Temporary
buffer files are cleaned up automatically; they are not a saved recording. If the
iPhone's storage fills up, the stream continues with a shorter buffer in memory
and Tubeist warns that some footage may be lost.

## Camera interface

Tubeist uses a fixed landscape interface with a central 16:9 preview and a compact control rail. Pinch the preview to zoom, tap to position focus or exposure, and use the rail for camera selection, stabilization, monitoring, styles, focus, exposure, white balance, overlays, and streaming.

Open the camera menu to select a microphone before streaming or recording. **Automatic** follows iOS audio routing; the other choices use the available input names, including the built-in microphone, connected USB microphones, and paired Bluetooth microphones that support the Hands-Free Profile (HFP). The picker shows the microphone actually in use. If a selected microphone disconnects, iOS supplies an available fallback and Tubeist restores the selection when it reconnects. Existing installations start with Automatic. Bluetooth high-quality recording is not enabled.

For the built-in microphone, AVFoundation chooses the microphone direction and polar pattern to match the active camera, whether the microphone is selected explicitly or through Automatic. Tubeist enables stereo capture where supported, plus audio zoom on supported devices running iOS 26.4 or later. Audio zoom adjusts the sound field with the camera's zoom; it does not identify individual subjects to listen to. Unsupported devices retain their default capture mode, and external microphones use their own channel configuration. The preset still determines whether the stream and recording contain mono or stereo AAC.

Camera/microphone, stabilization, and style/effect choices share compact panels with aligned rows. Opening one closes the other panels. The zoom readout uses the camera's display scale relative to the main wide camera, rather than treating every lens as 1×. It turns yellow when the active lens needs digital upscaling for the capture format; native sensor readout modes remain white. On a virtual camera, this also follows lens changes and fallback to another lens.

The interface displays operational information—including current throughput, upload utilization, buffered media, CPU load, battery level, and thermal state—without covering the primary camera controls.

Choose **Settings → Monitoring → System health bar position** to place the bar at the top or bottom, then tap **Save**. At the top, the order is audio meter, system health, and fading messages; at the bottom, the order is reversed. The adaptive video bitrate appears yellow whenever it is below the selected preset's target. Bandwidth below the quality threshold produces a fading warning instead of widening the health bar.

Tubeist derives a bitrate ladder from the selected preset. It reduces quality when uploads fall behind, holds that target while the queue drains, and restores a recently proven bitrate faster than it explores new capacity. Uploads drain continuously. Stay live mode skips older waiting segments when its ten-second allowance is exceeded; preservation mode retains footage up to its chosen limit. Connectivity recovery can wake a waiting network retry immediately. Encoder feedback corrects sustained bitrate overshoot while retaining pictures. See [adaptive delivery](Docs/AdaptiveBitrate.md) for the controller, recovery policy, and verification details.


### Experimental HDR capture

Choose **Settings → HDR capture** before streaming or recording. **Native HDR** is free, uses the iPhone's built-in HLG processing and is the default. **Apple Log** and all six LUTs are included in **Styles and Effects Lifetime Access**. Existing owners get them automatically on supported cameras.

Choose **Apple Log** and tap **Save** to open the **Output** monitor and see the graded video. **Input** shows the camera feed. If the lens or preset lacks Apple Log support, Tubeist reports the fallback to Native HDR and hides the LUT control.

With Apple Log active, open **Style and effects → LUT** to switch looks without restarting the camera, even during a stream or recording. Tubeist remembers your last selection.

| LUT | What to look for |
| --- | --- |
| Natural | Neutral color and a gentle transition into bright highlights |
| Cinematic | Deep, cool shadows with warm midtones and rich reds |
| Golden | Honey-colored light, warm skin tones and leafy greens |
| Nordic | Cool shadows, crisp blues and restrained warm colors |
| Vintage | Lifted blacks, softer contrast and muted colors |
| Silver | High contrast with just a trace of color |

Both capture modes deliver 10-bit HLG/BT.2020. Styles, effects and overlays run after grading. LUT changes appear in the stream and recording as well as the Output monitor.

For a comparison, use **Record only**, keep the lens, exposure, white balance, frame rate and bitrate consistent, and disable styles and overlays. Try a backlit face, bright signs at night and a move from daylight into shade. Compare the recordings on an HDR display and check the journal for dropped frames. See the [on-device test](#testing-apple-log) for a short performance check.

## Overlays, styles, and effects

Web overlays can add live graphics and information to the encoded output. Tubeist also includes visual styles and effects that can be combined with overlays while recording or streaming. Some styles and effects are available through an in-app purchase.

**Afterglow** replaces Space in the Style menu. Use the ST slider to light up the edges of the scene in cyan and pink above zero, or give bright areas a warm glow with teal shadows below zero. At zero, the style leaves the picture unchanged. The selected effect and overlays still apply.

In Settings, overlays are listed from front to back: the top row appears above the others in both INPUT and OUTPUT. New overlays start on top. Tap **Reorder overlays** in the Overlays section, drag the handles, and tap **Done**, then **Save** to apply the order. **Cancel** in Settings discards the draft changes.

### Nearby overlays

Open **Settings → Overlays → Nearby Overlay** to pair a companion. You can
also touch and hold **Overlays** on the camera screen and choose **Nearby
Overlay**, including during a stream. Tap **Start receiving** and open a
compatible companion app on a second device,
enter the pairing code shown in Tubeist, and select Tubeist. After the package
arrives, tap **Done** to return to the camera. The companion can keep updating
the overlay while you record or stream. If the companion is still looking
for Tubeist, tap **Refresh discovery** in the receiver panel to advertise
again with the same code.

Tubeist mounts one nearby overlay above its web overlays. It holds the latest
graphic while the companion reconnects. If the scorer needs to pair again,
tap **New pairing code** in Tubeist and enter it in the companion. Use
**Stop receiving** to end the Bluetooth session or **Remove overlay** to
take the graphic off the video. The package lives in Tubeist for the current
app session.

Nearby overlay pages use a 1280 × 720 layout canvas. The monitors and encoded
output scale the whole canvas to fit their video frame.

## iOS behavior

iOS does not permit indefinite camera capture in the background. If Tubeist moves to the background during capture, it stops capture and uses finite background execution time to finalize the local recording and accepted YouTube tail. Keep the app in the foreground for an active stream. When no stream is running, Tubeist stops capture and releases its audio session after the three-second background grace period, retaining the camera configuration for foreground resumption. Backgrounding also unmounts overlay web pages and stops their snapshots, retries and media playback, pauses system metrics, and cancels view-owned YouTube polling. Overlays reload on return. Battery Saving Mode while Tubeist remains in the foreground continues updating overlays for the broadcast.

Battery-saving mode can reduce display power use during long sessions while leaving the capture pipeline active.

Settings is available only while idle. Opening it suspends camera and microphone
capture, removes overlay web pages and the output preview, and stops the hidden
audio meters and system-metrics updates. Normal screen auto-lock is allowed while
the form is open. Save validates the selected capture settings and releases the
hardware again until dismissal; Cancel and swipe-to-dismiss also restore the
preview and reload the applied overlays. Watch Start is unavailable until Settings
closes. Returning from the background with Settings still open keeps capture paused.

## Privacy and credentials

Stream keys and authentication credentials are stored using iOS-provided secure storage. Tubeist redacts stream keys, complete ingestion URLs, and OAuth tokens from its diagnostic output. Never include those credentials—or private recordings—in an issue or bug report.

See the [privacy policy](https://www.uptochange.com/tubeist/privacy-policy.html) for details about data handling.

## Troubleshooting

If Start is unavailable or a stream fails:

1. Confirm Camera and Microphone access in iOS Settings.
2. Confirm that the channel is enabled for live streaming. Use **Create stream key** or **Use a Tubeist stream key** in Settings, or verify that a pasted key uses HLS, not RTMP.
3. Select a preset supported by the current camera and lens.
4. Check upload bandwidth, device temperature, and available storage.
5. Read the persistent in-app error first, then open the journal for additional detail.

After a successful stop, YouTube may need additional time to process the live archive before every quality level is available.

For Google sign-in or YouTube configuration errors, enable **Debug**, **Warning**,
and **Error** under Settings' journal options and save. Reproduce the problem,
then open **Journal** and capture the entries beginning with **YouTube**, including
the authorized channel and the failing request. Normal Info logging contains only
one configuration-load summary; request and discovery details require Debug.
These entries identify OAuth stages, API operations, HTTP status, Google's error
reason, request timing, and discovery counts. Settings also performs a brief,
best-effort lookup of the authorized channel's public name and ID so it can be
compared with the intended channel in YouTube Studio. Credentials and complete
request URLs are omitted or redacted. A generic Google internal error may still
require investigation by Google; the journal identifies where it occurred.

## Development and verification

Tubeist's capture, encoding, remuxing, and delivery pipeline is implemented in Swift and Apple media frameworks. Repository tooling provides deterministic checks for the media and network boundaries:

- [Remux fixture](Tools/RemuxFixture/README.md) validates generated HLG MPEG-2 TS output.
- [YouTube HLS mock](Tools/YouTubeHLSMock/README.md) exercises uploader behavior against loopback HTTPS.
- [Apple fMP4 fixture](Tools/AppleFMP4Fixture/README.md) checks Apple's `mpeg4AppleHLS` box layout.
- [Device fMP4 fixture](Tools/DeviceFMP4Fixture/README.md) validates exported physical-device captures.
- [Media comparison tools](Tools/Acceptance/README.md) produce redacted evidence summaries and scan them for credential canaries.

Continuous integration enforces the YouTube-only source boundary, Swift parsing, property-list validation, unit and UI tests, static analysis, Debug and Release builds, and the offline media validators.

### Testing Apple Log

On a supported iPhone with camera permission, launch a Debug build with the `-apple-log-probe` argument. The probe uses the rear wide camera for a few seconds. It checks Native HDR, then switches through all six LUTs in a single Apple Log session at 4K60, or 4K30 if needed. It encodes HEVC 4:2:0 at 20 Mbps in memory and reports camera drops, frame counts, HDR metadata checks and GPU timings after ten warmup frames per LUT. It never saves or uploads video. Launch normally to return to the camera controls.

This short test checks the capture and encoding path. Assess sustained temperature, battery drain and playback quality separately. The simulator tests in `AppleLogGradingTests` use a reference chart to check signal levels, chroma, timestamps and processing order.

## Contributing

Bug reports, feature proposals, documentation improvements, test results, and pull requests are welcome. For useful bug reports, include reproducible steps, iPhone model, iOS version, selected preset, and redacted screenshots or journal output. Do not include stream keys, complete ingestion URLs, OAuth tokens, or private recordings.

For code changes, fork the repository, create a focused branch, include relevant tests, and open a pull request explaining the behavior and motivation.

Join the [Tubeist Discord server](https://discord.gg/W48k2rSvr8) for discussion and support.

## Acknowledgements

Tubeist was inspired by the work on [Moblin](https://github.com/eerimoq/moblin), another open-source live-streaming application. Tubeist began as a Swift learning project, with significant early development aided by large language models.

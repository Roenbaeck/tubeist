# Capture and network resilience validation

Run `zsh Tools/ResilienceProbe/validate.sh` on a Mac with Xcode, hardware HEVC
encoding, FFmpeg and Python 3. It uses generated 10-bit BT.2020 HLG camera frames
and 48 kHz PCM audio. No camera, phone, credentials or internet connection is used.

The executable compiles the production live pipeline, HEVC/AAC encoders, segment
assembler, MPEG-TS muxer, recording writer, upload queue, uploader and playlist.
Only application services and HTTP transport are replaced. A controllable clock
makes capture faults deterministic; recording and encoding use the real frameworks.

The scenarios cover:

- Normal capture and local recording.
- A second stream on the same pipeline after Stop and a simulated two-hour
  idle interval. Queued audio and video from the first session and an idle
  preview frame reach the second session before its own media. Both recordings
  and both sets of uploaded segments must contain exactly their own frames.
- Audio beginning before the first video frame, requiring a partial PCM block
  to be trimmed without relying on sample-size metadata.
- Missing 200 ms of audio/video, duplicate samples and late samples.
- Sustained frame coalescing under processing pressure, without manufacturing
  duplicate catch-up work or interrupting healthy audio.
- Three-second loss of both tracks, or either track independently, with mono
  and stereo recording coverage.
- A 27-second loss followed by recovery, exercising bounded recording padding.
- A 61-second loss first observed by a watchdog tick 37 seconds late. Capture
  must still recover, and the recording must keep the whole gap as silence.
- A backward capture-clock reset while capture callbacks continue.
- A three-second jump inside the buffered audio considered for recovery.
  The pipeline must wait for a new match, then resume both outputs. Repeated
  jumps with no usable match must still expire at the original deadline.
- Repeated stabilization changes, including video arriving 1.2 seconds behind
  audio and then switching to a shorter delay on the same stream.
- Audio delivered 120 ms behind video through a timestamp discontinuity.
  Recovery must hold one video frame until matching audio arrives, and that
  ordinary lag must not start recovery.
- Video or audio that pauses for 500 ms and then keeps arriving 400 ms later than
  before. Concealment must hand back to live capture without a recovery, and no
  uploaded frame may be missing from the stream.
- An encoder that iOS invalidates while capture runs, while the app is suspended,
  or just before Stop. The first two must recover with a new encoder, and all
  three must finish both the stream and the recording.
- Startup and recovery with only 16 capture-owned audio buffers available;
  holding the originals must not starve the simulated microphone.
- A network outage long enough to overflow the local segment queue.
- Disk buffering preserving all 50 seconds of waiting footage through Stop,
  plus a 70-second outage that removes only the excess over the 60-second budget.
  Both cases verify decoded video, audio timing and temporary-file cleanup.
- An independent watchdog that starts only once capture intake is enabled and
  detects total silence. A late first tick still starts a full recovery window,
  and a delayed check near the recovery deadline gets one bounded recheck. The
  watchdog stays active across encoder recovery, reports a terminal stall once,
  and stops between sessions.

Every uploaded segment and MP4 recording is independently decoded with FFmpeg.
The `stop-boundary` case freezes microphone input just before a GOP boundary
while video drains through the next keyframe. It verifies that finalization
keeps the complete ending in a muxed segment and preserves every recorded and
uploaded frame, rather than leaving an invalid video-only remainder.
The verifier checks HLG metadata, that uploaded video pixels match the recording,
that healthy/briefly repaired capture loses no frames, and that silence replaces
missing microphone samples without removing surrounding audio. Recovered segments
must start with aligned audio even when stabilization delays video delivery. Network overflow
must preserve the complete recording while resuming upload with a small backlog.
Every uploaded AAC payload must also be present unchanged in the MP4, with its
timestamp agreeing with the shared video/transport clock to within one AAC packet.
This check rejects recordings that decode correctly but collapse recovery gaps.
Artifacts are retained in the printed temporary directory.

The app allows 200 ms for delayed capture delivery, conceals missing media for up
to two seconds, then waits for both tracks to deliver fresh, increasing timestamps
before restarting the encoders on one shared timeline. Recovery normally times
out after 30 seconds. If at least 500 ms elapsed between watchdog checks and
the deadline is less than two seconds away or has passed, the watchdog allows
two seconds from that check for queued or newly arriving samples to align.
It grants this once per recovery. The watchdog probe exercises both callback
orders, a missing track, and the final cutoff.

On a phone, enable Debug under Settings → Journal before reproducing a stall.
Entries beginning with `Capture configuration` identify the operation and its
elapsed time, including time spent waiting for a camera lock. Operations taking
at least 100 ms and watchdog intervals of at least 500 ms appear as warnings.
Use **Copy log** in the Journal to compare these with recovery start and timeout.

Healthy samples retain their timestamps and original HLG pixel buffers.
Concealment only supplies missing content. Long recovery
may omit an incomplete live GOP, while retaining its encoded samples in the recording.

Video processing and encoding overlap through bounded queues that preserve arrival order.
Normal video queues retain about 100 ms of media, with a hard cap of six waiting
frames per stage. Audio keeps a larger FIFO of 32 waiting blocks (about 0.7 seconds
for 1,024-sample blocks), without the short video age cutoff. Video carries its
original callback arrival time through both stages, so its age allowance does not
restart at the encoder queue. Queues start draining immediately without waiting to
fill. Serial capture callbacks and queue consumers preserve sample order; timestamp
discontinuities are handled by the live pipeline. Expired video is discarded on
both arrival and dequeue, while in-flight work is allowed to finish. Original
pixel buffers and sample timestamps are preserved without an extra video copy.
The simulator mailbox tests exercise these limits with a controlled clock.

Short timestamp skips during ongoing delivery retain their real timing instead of adding
encoding work to an already busy pipeline. Actual delivery pauses can be concealed,
but each batch has a one-frame-time work budget so it cannot monopolize microphone
processing. A single hardware encoder call may itself exceed that budget.

Recovery retains up to five seconds of audio (at most 512 buffers) to match fresh
stabilized video with its original audio timestamps. It does not require the latest
audio and video callbacks to describe the same instant, and does not shift audio
independently of video. Startup and recovery history own independent PCM copies,
releasing scarce capture-pool storage promptly; normal encoding does not use this
extra copy. The pool fixture tracks release of the original byte storage, so a
shallow sample-buffer copy cannot pass. Run a selected scenario with, for example,
`zsh Tools/ResilienceProbe/validate.sh stabilization-changes`.

The live upload path retries transient failures until stopped, including HTTP 408
and 429. Permanent HTTP errors still fail visibly. Retry filenames and media bytes
remain fixed until acknowledged. Once the local queue exceeds 30 fragments or ten
seconds, old complete segments are discarded. After the active upload finishes,
delivery resumes with the newest complete queued segment. This limit is a local latency policy, not a promise about YouTube's
playback buffer. HLS and MPEG-TS discontinuity signaling accompanies any skipped media.

Simulator unit tests separately cover timestamp arithmetic and clock drift,
playlist discontinuity history, immutable target duration, bounded segment ordering,
retry exhaustion/recovery/cancellation, and transport-stream payload preservation.
Actual YouTube playback and phone capture interruptions remain device acceptance checks.

## Recording audio across recovery

AVAssetWriter's compressed AAC passthrough path does not preserve empty audio
intervals merely from the resumed packet timestamps. Recording fills these
missing intervals with encoded silence, without decoding or re-encoding captured
audio/video. A silent AAC-LC packet is generated and cached only when first
needed for a format. Both mono and stereo use their own matching packet.

The writer tracks elapsed packet duration from the first audio timestamp and
pads toward the next real timestamp. This carries fractional-packet rounding
across recoveries rather than accumulating a new error each time. Rounding is
bounded by half a packet (about 11.6 ms at 44.1 kHz), plus container time-base
quantization. A simulator test covers 1,000 fractional-packet recoveries.
Padding is generated lazily with a limit of 64 packets per drain call, reuses
compressed bytes, and respects writer backpressure. It cannot enqueue seconds
of PCM or run an encoder continuously. The YouTube path receives the original
encoded samples and retains its existing discontinuity handling.

A gap longer than 60 seconds ends the recording, so a malformed timestamp cannot
cause unbounded padding. Capture recovery is the exception: it places the new
epoch at elapsed wall time and authorizes the gap up to that point. A late
watchdog tick can therefore lead to a longer outage that is still padded.

The verifier checks packet payloads and timing in every media scenario, and
also decodes the middle of a long recording gap to ensure that it is silence.
The original three-second-stall recording fails this check by about 1.29 seconds;
the fixed recording is within 11.1 ms in the same fixture. Repeated stabilization
changes measured a maximum error of 6.94 ms, and the 27-second interruption
measured 2.72 ms. All 22 scenarios pass, alongside twelve focused simulator
tests and the iOS Release build. Physical-phone/YouTube acceptance
remains separate from these real-framework offline checks.

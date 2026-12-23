//
//  Streamer.swift
//  Tubeist
//
//  Created by Lars Rönnbäck on 2024-12-06.
//
import CoreMedia
import UIKit

enum StreamHealth: Equatable {
    case silenced   // When stream is not running
    case awaiting   // Health has not been determined
    case unusable   // Stream is too bad to watch
    case degraded   // Noticeable quality issues
    case pristine   // Perfect viewing experience

    var statusDescription: String {
        switch self {
        case .silenced: "Not streaming"
        case .awaiting: "Waiting for stream health"
        case .unusable: "Stream failure"
        case .degraded: "Stream degraded"
        case .pristine: "Stream healthy"
        }
    }
}

enum StreamSessionState: Equatable, Sendable {
    case idle
    case preparing
    case live
    case stopping
    case failed(String)

    var isLive: Bool {
        if case .live = self { true } else { false }
    }

    var isTransitioning: Bool {
        switch self {
        case .preparing, .stopping: true
        case .idle, .live, .failed: false
        }
    }

    var ownsMediaPipeline: Bool {
        switch self {
        case .preparing, .live, .stopping: true
        case .idle, .failed: false
        }
    }

    /// Start and Live keep the capture graph running for the stream, and iOS
    /// resumes it after a brief interruption. Stop releases capture once its
    /// media has drained, and may suspend it while uploads finish in the
    /// background, so foreground setup must restart it.
    var keepsCaptureRunning: Bool {
        switch self {
        case .preparing, .live: true
        case .idle, .stopping, .failed: false
        }
    }
}

enum StreamSessionError: LocalizedError, Equatable {
    case sessionBusy(StreamSessionState)
    case invalidTransition(from: StreamSessionState, to: StreamSessionState)

    var errorDescription: String? {
        switch self {
        case .sessionBusy(let state):
            "The streaming session is already \(state.statusDescription)"
        case .invalidTransition(let from, let to):
            "The streaming session cannot change from \(from.statusDescription) to \(to.statusDescription)"
        }
    }
}

extension StreamSessionState {
    var statusDescription: String {
        switch self {
        case .idle: "idle"
        case .preparing: "preparing"
        case .live: "live"
        case .stopping: "stopping"
        case .failed: "failed"
        }
    }
}

/// A Watch Start refers to the last session it saw, including nil before
/// the first Start. Another session may start and finish while it waits.
struct StreamStartSnapshot: Sendable {
    let previousSessionID: UUID?

    @MainActor func matches(_ appState: AppState) -> Bool {
        !appState.isStreamSessionRunning && appState.activitySession?.id == previousSessionID
    }
}

struct StreamOutputPlan: Sendable, Equatable {
    let streamsToYouTube: Bool
    let recordsLocally: Bool
    let highlightsEnabled: Bool

    init(streamsToYouTube: Bool, recordsLocally: Bool, highlightsEnabled: Bool = false) {
        self.streamsToYouTube = streamsToYouTube
        self.recordsLocally = recordsLocally
        self.highlightsEnabled = highlightsEnabled
    }

    var routesEncodedFragments: Bool { streamsToYouTube }
    var remuxesToTransportStream: Bool { streamsToYouTube }
    var producesMP4Fragments: Bool { recordsLocally || highlightsEnabled }

    static func resolve(
        stream: Bool,
        record: Bool,
        highlightsEnabled: Bool = false
    ) throws -> StreamOutputPlan {
        guard stream || record else {
            throw StreamStartError.noOutputSelected
        }
        return StreamOutputPlan(streamsToYouTube: stream, recordsLocally: record,
                                highlightsEnabled: highlightsEnabled)
    }
}

enum CaptureTailAlignment {
    static let maximumVideoCatchUpSeconds = 5.0

    static func videoHasReached(
        stopTimestamp: CMTime,
        videoTimestamp: CMTime?
    ) -> Bool {
        guard let videoTimestamp else { return false }
        let stopSeconds = CMTimeGetSeconds(stopTimestamp)
        let videoSeconds = CMTimeGetSeconds(videoTimestamp)
        guard stopSeconds.isFinite, videoSeconds.isFinite else { return false }
        return CMTimeCompare(videoTimestamp, stopTimestamp) >= 0
    }
}

enum YouTubeCompletionGrace {
    // Fallback when YouTube never reports sustained inactivity after ENDLIST.
    static let duration: Duration = .seconds(120)
    static let requestTimeout: Duration = .seconds(8)

    /// Call only after ENDLIST is acknowledged. An early completion signal may
    /// shorten the wait; an expiring shutdown budget must not do so.
    static func wait(
        deadline: ContinuousClock.Instant,
        now: @Sendable () -> ContinuousClock.Instant = { .now },
        canCompleteEarly: @Sendable () async -> Bool = { false },
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> ContinuousClock.Instant {
        try Task.checkCancellation()
        let readyAt = now().advanced(by: duration)
        while true {
            try Task.checkCancellation()
            guard now() < deadline else { throw URLError(.timedOut) }
            let ready = await canCompleteEarly()
            try Task.checkCancellation()
            let instant = now()
            guard instant < deadline else { throw URLError(.timedOut) }
            if ready || instant >= readyAt {
                return min(deadline, instant.advanced(by: requestTimeout))
            }
            let nextCheck = min(readyAt, deadline, instant.advanced(by: .seconds(1)))
            try await sleep(instant.duration(to: nextCheck))
        }
    }
}

/// Capture delegates read this synchronously before a sample enters any mailbox.
/// StreamingActor is the sole writer and keeps intake open through the Stop drain.
private final class CaptureIntake: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: UUID?
    var sessionID: UUID? { lock.withLock { owner } }
    func setSession(_ id: UUID?) { lock.withLock { owner = id } }
}

actor StreamingActor {
    private var appState: AppState?
    private var state: StreamSessionState = .idle
    private let intake = CaptureIntake()
    nonisolated var captureSessionID: UUID? { intake.sessionID }
    private var isHandlingRuntimeFailure = false
    private var outputPlan: StreamOutputPlan?
    private var youTubeCompletionTarget: YouTubeBroadcastCompletionTarget?
    private var youTubeHealthTarget: YouTubeHealthTarget?
    private var youTubeUploadFailure: String?
    private(set) var sessionID: UUID?
    /// Stop waits in the command queue behind a preparing Start. Recording it
    /// lets Start abandon preflight and never enable output or go live.
    private var stopRequestedDuringPreparation = false
    private var cancelPreflight: (@Sendable () -> Void)?

    func setAppState(_ appState: AppState) {
        self.appState = appState
    }

    func presentAlert(_ message: String) async {
        let appState = self.appState
        await MainActor.run {
            appState?.activeAlert = message
        }
    }

    func beginPreparing(sessionID: UUID = UUID(), snapshot: StreamStartSnapshot? = nil) async throws {
        switch state {
        case .idle, .failed:
            let previousState = state
            // requestStop can re-enter while the main actor publishes Preparing.
            stopRequestedDuringPreparation = false
            cancelPreflight = nil
            state = .preparing
            let appState = self.appState
            // Reserve the media pipeline and check Settings in the same UI
            // turn, closing the race between a queued Watch Start and the gear.
            let rejection: StreamStartError? = await MainActor.run {
                if let snapshot {
                    guard let appState, snapshot.matches(appState) else { return .sessionChanged }
                }
                if appState?.streamKeySetup.isActive == true { return .keySetupInProgress }
                if appState?.isSettingsPresented == true { return .settingsPresented }
                appState?.setStreamSessionState(.preparing)
                return nil
            }
            if let rejection {
                state = previousState
                stopRequestedDuringPreparation = false
                throw rejection
            }
            self.sessionID = sessionID
            outputPlan = nil
            youTubeCompletionTarget = nil
            youTubeHealthTarget = nil
            youTubeUploadFailure = nil
        case .preparing, .live, .stopping:
            throw StreamSessionError.sessionBusy(state)
        }
    }

    /// Called before Stop joins the command queue. A live session is stopped
    /// by the queued command; a preparing one is told not to go live.
    func requestStop() {
        guard state == .preparing else { return }
        stopRequestedDuringPreparation = true
        let cancel = cancelPreflight
        cancelPreflight = nil
        cancel?()
    }

    /// Registers how to abandon the network preflight of the preparing session.
    func setPreflightCancellation(_ cancel: (@Sendable () -> Void)?) {
        guard state == .preparing, !stopRequestedDuringPreparation else {
            cancelPreflight = nil
            cancel?()
            return
        }
        cancelPreflight = cancel
    }

    func throwIfStopRequested() throws {
        if stopRequestedDuringPreparation { throw StreamStartError.stoppedDuringPreparation }
    }

    func wasStopRequestedDuringPreparation() -> Bool {
        stopRequestedDuringPreparation
    }

    func markLive() async throws {
        guard state == .preparing else {
            throw StreamSessionError.invalidTransition(from: state, to: .live)
        }
        // Checked in the same actor turn as the transition, so a Stop request
        // either prevents Live or arrives afterwards and stops the session.
        try throwIfStopRequested()
        cancelPreflight = nil
        intake.setSession(sessionID)
        await transition(to: .live)
    }

    func setOutputPlan(_ outputPlan: StreamOutputPlan) async {
        self.outputPlan = outputPlan
        let appState = self.appState
        await MainActor.run {
            appState?.activitySession?.streamsToYouTube = outputPlan.streamsToYouTube
            appState?.activitySession?.highlightsEnabled = outputPlan.highlightsEnabled
        }
    }

    func setYouTubeBroadcast(
        id: String?, status: String?, completionTarget: YouTubeBroadcastCompletionTarget? = nil,
        healthTarget: YouTubeHealthTarget? = nil
    ) async {
        youTubeCompletionTarget = completionTarget
        youTubeHealthTarget = healthTarget
        let appState = self.appState
        await MainActor.run {
            appState?.isYouTubeSignedIn = id != nil
            appState?.youtubeBroadcastId = id
            appState?.youtubeStatus = status
            appState?.youtubeHealth.configure(healthTarget)
        }
    }

    func activeOutputPlan() -> StreamOutputPlan? {
        outputPlan
    }

    func activeYouTubeCompletionTarget() -> YouTubeBroadcastCompletionTarget? {
        youTubeCompletionTarget
    }

    func activeYouTubeHealthTarget() -> YouTubeHealthTarget? {
        youTubeHealthTarget
    }

    func activitySessionID() async -> UUID? {
        await appState?.activitySession?.id
    }

    /// Records the first permanent upload failure of a running session and
    /// returns its output plan, or nil if it was already reported or the
    /// session is stopping, when Stop reports it instead.
    func noteYouTubeUploadFailure(_ message: String, sessionID: UUID) -> StreamOutputPlan? {
        guard self.sessionID == sessionID,
              youTubeUploadFailure == nil, state == .preparing || state == .live,
              let outputPlan, outputPlan.streamsToYouTube else { return nil }
        youTubeUploadFailure = message
        return outputPlan
    }

    func reportedYouTubeUploadFailure() -> String? {
        youTubeUploadFailure
    }

    func confirmYouTubeCompletion(_ target: YouTubeBroadcastCompletionTarget) async {
        guard state == .stopping, youTubeCompletionTarget == target else { return }
        let appState = self.appState
        await MainActor.run {
            guard appState?.youtubeBroadcastId == target.id else { return }
            appState?.youtubeStatus = "complete"
        }
    }

    func beginStopping() async -> Bool {
        switch state {
        case .preparing, .live:
            await transition(to: .stopping)
            return true
        case .idle, .failed, .stopping:
            return false
        }
    }

    func closeMediaIntake() {
        intake.setSession(nil)
    }

    func completeStop() async {
        sessionID = nil
        closeMediaIntake()
        stopRequestedDuringPreparation = false
        cancelPreflight = nil
        isHandlingRuntimeFailure = false
        outputPlan = nil
        youTubeCompletionTarget = nil
        youTubeHealthTarget = nil
        youTubeUploadFailure = nil
        await transition(to: .idle)
    }

    func fail(_ error: Error) async {
        sessionID = nil
        closeMediaIntake()
        stopRequestedDuringPreparation = false
        cancelPreflight = nil
        isHandlingRuntimeFailure = false
        outputPlan = nil
        youTubeCompletionTarget = nil
        youTubeHealthTarget = nil
        youTubeUploadFailure = nil
        await transition(to: .failed(error.localizedDescription))
    }

    func claimRuntimeFailure() -> Bool {
        guard !isHandlingRuntimeFailure else { return false }
        switch state {
        case .preparing, .live:
            isHandlingRuntimeFailure = true
            return true
        case .idle, .stopping, .failed:
            return false
        }
    }

    func sessionState() -> StreamSessionState {
        state
    }

    func setStreamHealth(_ health: StreamHealth) async {
        let appState = self.appState
        await MainActor.run {
            appState?.streamHealth = health
        }
    }

    func getStreamHealth() async -> StreamHealth {
        let appState = self.appState
        return await appState?.streamHealth ?? .awaiting
    }

    func isStreaming() async -> Bool {
        captureSessionID != nil
    }

    func toggleBatterySaving() async {
        let appState = self.appState
        await MainActor.run {
            appState?.isBatterySavingOn.toggle()
        }
    }

    func refreshCameraView() async {
        let appState = self.appState
        await MainActor.run {
            appState?.refreshCameraView()
        }
    }

    func getMonitor() async -> Monitor {
        let appState = self.appState
        return await appState?.activeMonitor ?? DEFAULT_MONITOR
    }

    func isBatterySavingOn() async -> Bool {
        await appState?.isBatterySavingOn ?? false
    }

    func isSettingsPresented() async -> Bool {
        await appState?.isSettingsPresented ?? false
    }

    private func transition(to newState: StreamSessionState) async {
        state = newState
        let appState = self.appState
        await MainActor.run {
            appState?.setStreamSessionState(newState)
        }
    }
}

actor StreamCommandQueue {
    private var tail: Task<Void, Never>?

    func run<Result: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let predecessor = tail
        let operationTask = Task<Result, Error> {
            if let predecessor {
                await predecessor.value
            }
            return try await operation()
        }
        tail = Task {
            _ = try? await operationTask.value
        }
        return try await operationTask.value
    }
}

final class Streamer: Sendable {
    typealias PreparedOutput = (serviceName: String, restart: PlannedStreamSelection?)
    typealias OutputPreflight = @Sendable (_ streamID: String, _ sessionID: UUID,
                                           _ plan: StreamOutputPlan) async throws -> PreparedOutput
    public static let shared = Streamer()
    private let streamingActor: StreamingActor
    var captureSessionID: UUID? { streamingActor.captureSessionID }
    private let commandQueue: StreamCommandQueue
    private let startCapture: @Sendable () async throws -> Void
    /// Replace the Settings-based output plan and the YouTube and recording
    /// preflight in tests.
    private let outputPlan: (@Sendable () throws -> StreamOutputPlan)?
    private let outputPreflight: OutputPreflight?
    init(streamingActor: StreamingActor = StreamingActor(),
         commandQueue: StreamCommandQueue = StreamCommandQueue(),
         startCapture: @escaping @Sendable () async throws -> Void = { try await CaptureDirector.shared.startSessions() },
         outputPlan: (@Sendable () throws -> StreamOutputPlan)? = nil,
         outputPreflight: OutputPreflight? = nil) {
        self.streamingActor = streamingActor
        self.commandQueue = commandQueue
        self.startCapture = startCapture
        self.outputPlan = outputPlan
        self.outputPreflight = outputPreflight
    }
    private static let streamIDFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    static func makeStreamID(at date: Date = Date(), uuid: UUID = UUID()) -> String {
        let suffix = uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
        return "\(streamIDFormatter.string(from: date))_\(suffix)"
    }
    
    func setAppState(_ appState: AppState) async {
        await self.streamingActor.setAppState(appState)
    }
    func cycleSessions() async throws {
        guard !CommandLine.arguments.contains("-ui-testing") else { return }
        try await commandQueue.run { [self] in
            try await performSessionCycle()
        }
    }

    // A refund can arrive while a camera graph is already configured. Keep
    // an active stream intact and change formats once the camera is idle.
    func restoreNativeHDRIfIdle() async throws {
        try await commandQueue.run { [self] in
            guard await !streamingActor.sessionState().ownsMediaPipeline,
                  await !streamingActor.isSettingsPresented(),
                  await MainActor.run(body: { UIApplication.shared.applicationState == .active }) else { return }
            try await restoreNativeHDRAfterRevocation()
        }
    }

    private func restoreNativeHDRAfterRevocation() async throws {
        guard await CaptureDirector.shared.activeHDRMode() == .appleLog,
              await !Purchaser.shared.hasStyling else { return }
        try await performSessionCycle()
    }

    private func performSessionCycle() async throws {
        let outputting = await CaptureDirector.shared.isOutputting()
        if outputting {
            await CaptureDirector.shared.stopOutput()
        }
        await FrameGrabber.shared.resetTinkerer()
        // Save still validates the new hardware configuration, then releases
        // it before returning to the form (including a later Save failure).
        try await CaptureDirector.shared.cycleSessions { [streamingActor] in
            await streamingActor.isSettingsPresented()
        }
        await streamingActor.refreshCameraView()
        OverlayBundler.shared.refreshCombinedImage()
        if outputting, await !streamingActor.isSettingsPresented() {
            try await CaptureDirector.shared.startOutput()
        }
    }
    func startSessions() async throws {
        // Stop releases capture after draining it, and suspends the camera if
        // the app is in the background then. Restart it now rather than behind
        // the upload drain, which can take minutes. SessionController serializes
        // this with that suspension, which a foreground app skips. Before the
        // release, capture is running or resuming by itself, so this is a no-op.
        if await streamingActor.sessionState() == .stopping {
            guard await !streamingActor.isSettingsPresented() else { throw CancellationError() }
            try await startCapture()
            return
        }
        try await commandQueue.run { [self] in
            guard await !streamingActor.isSettingsPresented() else { throw CancellationError() }
            try await startCapture()
        }
    }
    func stopSessions() async {
        await CaptureDirector.shared.stopSessions()
    }
    func suspendPreviewForSettings() async {
        guard !CommandLine.arguments.contains("-ui-testing") else { return }
        try? await commandQueue.run { [self] in
            // Recheck after earlier camera/monitor work finishes. Dismissing
            // Settings before this runs must not stop the resumed preview.
            guard await streamingActor.isSettingsPresented(),
                  await !streamingActor.sessionState().ownsMediaPipeline else { return }
            await CaptureDirector.shared.stopOutput()
            await FrameGrabber.shared.terminateGrabbing()
            await CaptureDirector.shared.suspendSessions()
            LOG("Idle capture and preview suspended for Settings", level: .debug)
        }
    }
    func suspendPreviewInBackground() async {
        try? await commandQueue.run { [self] in
            guard await MainActor.run(body: { UIApplication.shared.applicationState == .background }),
                  await !streamingActor.isStreaming() else { return }
            await CaptureDirector.shared.stopOutput()
            await FrameGrabber.shared.terminateGrabbing()
            await CaptureDirector.shared.suspendSessionsInBackground()
            LOG("Background capture and preview suspended", level: .debug)
        }
    }
    func startStream(streamID: String, snapshot: StreamStartSnapshot? = nil) async throws {
        try await commandQueue.run { [self] in
            try await performStart(streamID: streamID, snapshot: snapshot)
        }
    }

    func endStream(
        resumePreviewAfterStop: Bool = true,
        // Up to 120s to drain, then 120s observation and a bounded API request.
        shutdownTimeout: TimeInterval = 260
    ) async throws -> StreamStopResult {
        // Stop queues behind a preparing Start. Tell that Start now, so it
        // abandons preflight instead of enabling capture and going live first.
        await streamingActor.requestStop()
        return try await commandQueue.run { [self] in
            try await performStop(
                resumePreviewAfterStop: resumePreviewAfterStop,
                shutdownTimeout: shutdownTimeout
            )
        }
    }

    func handleRuntimeFailure(_ error: Error, sessionID: UUID? = nil) async {
        let failedSessionID = if let sessionID { sessionID } else { await streamingActor.sessionID }
        try? await commandQueue.run { [self] in
            // Stop/Start may have run while the failure was being delivered.
            guard await streamingActor.sessionID == failedSessionID else { return }
            guard await streamingActor.claimRuntimeFailure() else {
                if sessionID == nil { await streamingActor.presentAlert(error.localizedDescription) }
                return
            }
            LOG("Streaming pipeline failed: \(error.localizedDescription)", level: .error)
            await streamingActor.setStreamHealth(.unusable)
            _ = try? await performStop(resumePreviewAfterStop: true, shutdownTimeout: 260)
            await streamingActor.fail(error)
        }
    }

    /// YouTube permanently stopped accepting this session's uploads, e.g. by
    /// rejecting its stream key, so no later segment can reach the broadcast.
    /// Report it once. A simultaneous local recording continues until Stop,
    /// which does not report it again; a stream-only session ends now.
    func handleYouTubeUploadFailure(_ error: Error, sessionID: UUID) async {
        // Validate and act inside the Start/Stop queue. A callback may have
        // waited behind Stop and a new Start before reaching this point.
        try? await commandQueue.run { [self] in
            let message = error.localizedDescription
            guard let plan = await streamingActor.noteYouTubeUploadFailure(message, sessionID: sessionID) else { return }
            await streamingActor.setStreamHealth(.unusable)
            if plan.recordsLocally {
                await streamingActor.presentAlert("\(message)\n\nThe local recording continues until you stop it.")
            } else {
                LOG("Streaming pipeline failed: \(message)", level: .error)
                _ = try? await performStop(resumePreviewAfterStop: true, shutdownTimeout: 260)
                await streamingActor.fail(error)
            }
        }
    }

    /// The stream itself is healthy and continues, so this only informs.
    private func handleUploadBufferProblem(_ message: String, sessionID: UUID) async {
        guard await streamingActor.sessionID == sessionID else { return }
        await streamingActor.presentAlert(message)
    }

    func handleCaptureSessionInterruption(reason: Int? = nil) async {
        let state = await streamingActor.sessionState()
        switch state {
        case .preparing, .live:
            // A notification can reach this task after the app is active again
            // or the interruption has already ended. Interruption isn't a
            // runtime failure: retain capture and let delivery recovery handle
            // the pause. Its existing timeout still catches persistent loss.
            LOG("Camera session temporarily paused; waiting for capture to resume (reason: \(reason.map(String.init) ?? "unknown"))", level: .debug)
        case .idle, .stopping, .failed:
            // iOS normally interrupts an idle preview when the app moves to the
            // background. The session resumes on return, so this is not an
            // end-user failure and must not be promoted to an alert.
            LOG("Camera preview session was interrupted", level: .debug)
        }
    }

    func handleMediaServicesReset() async {
        let resetError = CaptureSetupError.configuration("Camera media services were reset")
        await handleRuntimeFailure(resetError)
        guard await MainActor.run(body: { UIApplication.shared.applicationState != .background }) else {
            // Release an invalid graph now; foreground startup will rebuild it.
            await stopSessions()
            return
        }
        do {
            try await cycleSessions()
            await streamingActor.presentAlert(
                "Camera media services were reset. Capture has been restored; review the preview before restarting."
            )
        } catch {
            await streamingActor.presentAlert(
                "Camera media services could not be restored: \(error.localizedDescription)"
            )
        }
    }

    private func performStart(streamID: String, snapshot: StreamStartSnapshot?) async throws {
        guard await !streamingActor.isSettingsPresented() else { throw StreamStartError.settingsPresented }
        let sessionID = UUID()
        try await streamingActor.beginPreparing(sessionID: sessionID, snapshot: snapshot)
        var packagingStarted = false
        var videoStarted = false
        var outputStarted = false

        do {
            guard await !ContentPackager.shared.isPackaging() else {
                throw ContentPackagingError.alreadyEncoding
            }
            let outputPlan = try self.outputPlan?() ?? StreamOutputPlan.resolve(
                stream: Settings.stream,
                record: Settings.record,
                highlightsEnabled: Settings.highlightsEnabled
            )
            await streamingActor.setOutputPlan(outputPlan)
            try await streamingActor.throwIfStopRequested()
            // YouTube preflight can take many seconds. Run it as a task a Stop
            // request can cancel; YouTubeService propagates the cancellation.
            let preflight = Task { [self, outputPreflight] in
                if let outputPreflight {
                    return try await outputPreflight(streamID, sessionID, outputPlan)
                }
                return try await prepareEncodedOutput(streamID: streamID, sessionID: sessionID, plan: outputPlan)
            }
            await streamingActor.setPreflightCancellation { preflight.cancel() }
            let prepared = try await preflight.value
            await streamingActor.setPreflightCancellation(nil)
            try await streamingActor.throwIfStopRequested()
            // A Start from the watch or a long preflight can race the idle
            // preview's entitlement check. Recheck before accepting media.
            try await restoreNativeHDRAfterRevocation()
            try await ContentPackager.shared.beginPackaging(
                plan: outputPlan,
                serviceName: prepared.serviceName,
                sessionID: sessionID, highlightSessionID: await streamingActor.activitySessionID() ?? sessionID
            )
            packagingStarted = true
            await SoundGrabber.shared.resetDropCount()
            await FrameGrabber.shared.commenceGrabbing()
            videoStarted = true
            await FrameGrabber.shared.resetDroppedFrameCount()
            try await streamingActor.throwIfStopRequested()
            try await CaptureDirector.shared.startOutput()
            outputStarted = true
            try await streamingActor.markLive()
            // Packaging is prepared before the capture delegates can deliver
            // to it. Start the watchdog only once media intake is enabled.
            await ContentPackager.shared.beginCaptureMonitoring { [self] error in
                await handleRuntimeFailure(error, sessionID: sessionID)
            }
            if let restart = prepared.restart {
                // Only once live: a Start that fails before this keeps the pick.
                Settings.plannedStreamSelection = restart
            }
        } catch {
            if outputStarted {
                await CaptureDirector.shared.stopOutput()
            }
            if videoStarted {
                await FrameGrabber.shared.terminateGrabbing()
            }
            if packagingStarted {
                _ = try? await ContentPackager.shared.endPackaging()
            }
            await EncodedOutputRouter.shared.cancel()
            if await streamingActor.wasStopRequestedDuringPreparation() {
                // The user's Stop, not a failure: return to idle without an
                // alert. The queued Stop then finds nothing left to clean up.
                if !(error is StreamStartError) {
                    LOG("Start preflight ended after Stop: \(error.localizedDescription)", level: .debug)
                }
                LOG("Start cancelled by Stop before going live", level: .info)
                await streamingActor.completeStop()
                if videoStarted || outputStarted {
                    // Cleanup also stopped any output preview; restore the monitor.
                    await performMonitorChange(await streamingActor.getMonitor())
                }
                throw StreamStartError.stoppedDuringPreparation
            }
            await streamingActor.fail(error)
            throw error
        }
    }

    private func performStop(
        resumePreviewAfterStop: Bool,
        shutdownTimeout: TimeInterval
    ) async throws -> StreamStopResult {
        guard await streamingActor.beginStopping() else {
            return .alreadyIdle
        }
        await ContentPackager.shared.beginFinalization()
        let clock = ContinuousClock()
        let stoppedAt = clock.now
        let shutdownDeadline = stoppedAt.advanced(by: .seconds(max(1, shutdownTimeout)))
        // Longer observation must not increase how long stalled uploads drain.
        let deadline = min(shutdownDeadline, stoppedAt.advanced(by: .seconds(120)))
        let shutdownMonitor = await YouTubeShutdownMonitor(stoppedAt: stoppedAt)
        let healthTarget = await streamingActor.activeYouTubeHealthTarget()
        let observationTask: Task<Void, Never>? = healthTarget.map { target in
            Task { @MainActor in
                let service = YouTubeService(diagnostics: YouTubeDiagnostics().forStatusMonitoring())
                await shutdownMonitor.run(target: target, fetchHealth: service.fetchIngestHealth,
                    fetchBroadcast: service.fetchBroadcastStatus)
            }
        }
        defer { observationTask?.cancel() }
        if healthTarget != nil {
            await shutdownMonitor.event("Stop requested; draining media; observing YouTube every 5 seconds", level: .info)
        }
        let outputPlan = await streamingActor.activeOutputPlan()
        let monitor = await streamingActor.getMonitor()

        // Audio is effectively real-time, while camera stabilization can delay
        // video presentation timestamps. Freeze audio at Stop, then keep only
        // video capture alive until it reaches that same instant. Waiting while
        // both tracks continued (the old behavior) could never close the gap.
        let stopTimestamp = await CaptureDirector.shared.beginOutputFinalization()
        var captureFailures: [String] = []
        if let stopTimestamp {
            let maximumCatchUpDeadline = clock.now.advanced(
                by: .seconds(CaptureTailAlignment.maximumVideoCatchUpSeconds)
            )
            let catchUpDeadline = min(deadline, maximumCatchUpDeadline)
            var videoTimestamp = await FrameGrabber.shared.getCurrentPresentationTimestamp()
            while !CaptureTailAlignment.videoHasReached(
                stopTimestamp: stopTimestamp,
                videoTimestamp: videoTimestamp
            ), clock.now < catchUpDeadline {
                do {
                    let remaining = max(.zero, clock.now.duration(to: catchUpDeadline))
                    try await Task.sleep(for: min(.milliseconds(10), remaining))
                } catch {
                    break
                }
                videoTimestamp = await FrameGrabber.shared.getCurrentPresentationTimestamp()
            }
            if !CaptureTailAlignment.videoHasReached(
                stopTimestamp: stopTimestamp,
                videoTimestamp: videoTimestamp
            ) {
                captureFailures.append(
                    "Stabilized video did not reach the Stop timestamp before its alignment deadline"
                )
                LOG(
                    "Stabilized video did not reach the Stop timestamp before capture was detached",
                    level: .error
                )
            }
        } else {
            LOG(
                "The capture clock was unavailable during Stop; detaching video without tail alignment",
                level: .warning
            )
        }
        await CaptureDirector.shared.finishOutputFinalization()

        // Detach capture callbacks first, then drain every sample already
        // accepted by the bounded mailboxes before closing media intake.
        async let framesDrained = FrameGrabber.shared.drainSubmittedFrames(deadline: deadline)
        async let audioDrained = SoundGrabber.shared.drainSubmittedAudio(deadline: deadline)
        let captureDrainResults = await (framesDrained, audioDrained)
        // Capture is detached, so this includes the stream's final frames and
        // excludes any output preview that resumes after Stop.
        await FrameGrabber.shared.logDroppedFrameCount()
        switch captureDrainResults {
        case (true, true):
            break
        case (false, true):
            captureFailures.append("Accepted video samples did not drain before the shutdown deadline")
        case (true, false):
            captureFailures.append("Accepted audio samples did not drain before the shutdown deadline")
        case (false, false):
            captureFailures.append("Accepted video and audio samples did not drain before the shutdown deadline")
        }
        let captureStatus: ShutdownComponentStatus = captureFailures.isEmpty
            ? .completed
            : .failed(captureFailures.joined(separator: "; "))
        await streamingActor.closeMediaIntake()
        let savingBattery = await streamingActor.isBatterySavingOn()
        let resumeOutputPreview = monitor == .output && resumePreviewAfterStop && !savingBattery
        if !resumeOutputPreview {
            await FrameGrabber.shared.terminateGrabbing()
        }
        // Capture is no longer needed while uploads/YouTube completion drain.
        // The check is serialized with foreground session resumption.
        await CaptureDirector.shared.suspendSessionsInBackground()
        var packagingReport = ContentPackagingShutdownReport.notRequested
        do {
            packagingReport = try await ContentPackager.shared.endPackaging(deadline: deadline)
        } catch let error as ContentPackagingShutdownError {
            packagingReport = error.report
            LOG("Local output shutdown failed: \(error.localizedDescription)", level: .error)
        } catch {
            packagingReport = ContentPackagingShutdownReport(
                mediaEncoding: .failed(error.localizedDescription),
                fragmentDispatch: .notRequested,
                recording: outputPlan?.recordsLocally == true
                    ? .failed("Recording completion could not be determined")
                    : .notRequested
            )
            LOG("Local output shutdown failed: \(error.localizedDescription)", level: .error)
        }
        var youTubeStatus: ShutdownComponentStatus = outputPlan?.streamsToYouTube == true
            ? .completed
            : .notRequested
        var endListAcknowledged = false
        do {
            let finish = try await EncodedOutputRouter.shared.finish(deadline: deadline)
            endListAcknowledged = finish.endListAcknowledged
            if endListAcknowledged {
                await shutdownMonitor.endListAcknowledged()
            }
            youTubeStatus = .youTubeUpload(requested: outputPlan?.streamsToYouTube == true, finish: finish)
            if let message = youTubeStatus.failedMessage {
                LOG("YouTube output shutdown: \(message)", level: .error)
            }
        } catch {
            if let reported = await streamingActor.reportedYouTubeUploadFailure() {
                // Surfaced when uploads stopped; closing the already stopped
                // uploader is not a second failure. Local outputs still count.
                LOG("YouTube uploads had already stopped: \(reported)", level: .debug)
            } else {
                youTubeStatus = .failed(error.localizedDescription)
                LOG("Encoded output shutdown failed: \(error.localizedDescription)", level: .error)
            }
        }
        if endListAcknowledged,
           let target = await streamingActor.activeYouTubeCompletionTarget() {
            do {
                let completionDeadline = try await YouTubeCompletionGrace.wait(
                    deadline: shutdownDeadline,
                    canCompleteEarly: { await shutdownMonitor.canCompleteEarly }
                )
                observationTask?.cancel()
                if await shutdownMonitor.observedCompletion {
                    await shutdownMonitor.event("Observation finished; broadcast already complete; no completion request needed", level: .info)
                } else {
                    let reason = await shutdownMonitor.consecutiveInactivePolls >= 2
                        ? "Two consecutive inactive polls after ENDLIST" : "120-second observation finished"
                    await shutdownMonitor.event("\(reason); requesting broadcast completion", level: .info)
                    let service = await YouTubeService()
                    try await service.completeBroadcastAfterUpload(
                        target, deadline: completionDeadline
                    )
                    await shutdownMonitor.event("Broadcast completion request confirmed", level: .info)
                }
                await streamingActor.confirmYouTubeCompletion(target)
            } catch {
                // Uploads and local recording are already finalized. Leave the
                // remote status truthful and let auto-stop/polling finish it.
                await shutdownMonitor.event("Completion was not confirmed; leaving YouTube auto-stop in control (\(YouTubeDiagnostics.failure(error)))", level: .warning)
            }
        }
        let result = StreamStopResult(
            outcome: .stopped,
            captureIntake: captureStatus,
            packaging: packagingReport,
            youTubeUpload: youTubeStatus
        )
        if !result.succeeded {
            let shutdownError = StreamShutdownError(report: result)
            await streamingActor.setStreamHealth(.unusable)
            await streamingActor.fail(shutdownError)
            throw shutdownError
        }
        await streamingActor.completeStop()
        if resumeOutputPreview,
           await MainActor.run(body: { UIApplication.shared.applicationState != .background }) {
            do {
                try await CaptureDirector.shared.startOutput()
            } catch {
                LOG("Stream stopped, but output preview could not resume: \(error.localizedDescription)", level: .error)
            }
        }
        return result
    }
    func isStreaming() async -> Bool {
        await streamingActor.isStreaming()
    }
    func sessionState() async -> StreamSessionState {
        await streamingActor.sessionState()
    }
    func setStreamHealth(_ health: StreamHealth) async {
        await streamingActor.setStreamHealth(health)
    }
    func getStreamHealth() async -> StreamHealth {
        await streamingActor.getStreamHealth()
    }
    func toggleBatterySaving() async {
        await streamingActor.toggleBatterySaving()
    }
    func getMonitor() async -> Monitor {
        await streamingActor.getMonitor()
    }
    func setMonitor(_ monitor: Monitor) async {
        // Preview setup must not reopen capture callbacks while Start or Stop
        // is suspended in encoding, network preflight, or finalization.
        try? await commandQueue.run { [self] in
            await performMonitorChange(monitor)
        }
    }

    private func performMonitorChange(_ monitor: Monitor) async {
        guard await MainActor.run(body: { UIApplication.shared.applicationState != .background }) else { return }
        guard await !streamingActor.isSettingsPresented() else { return }
        LOG("Setting monitor to \(monitor)", level: .debug)
        let savingBattery = await streamingActor.isBatterySavingOn()
        if monitor == .output, !savingBattery, await !isStreaming() {
            LOG("Starting half the streaming pipeline", level: .debug)
            await FrameGrabber.shared.commenceGrabbing()
            do {
                try await CaptureDirector.shared.startOutput()
            } catch {
                await FrameGrabber.shared.terminateGrabbing()
                LOG("Could not start output monitoring: \(error.localizedDescription)", level: .error)
            }
        }
        else if monitor == .camera || savingBattery, await !isStreaming() {
            LOG("Stopping half the streaming pipeline", level: .debug)
            await CaptureDirector.shared.stopOutput()
            await FrameGrabber.shared.terminateGrabbing()
        }
    }

    /// `restart` is the Restart entry to save once the stream is live, for a planned Start.
    private func prepareEncodedOutput(
        streamID: String, sessionID: UUID, plan: StreamOutputPlan
    ) async throws -> (serviceName: String, restart: PlannedStreamSelection?) {
        if let warning = StorageForecast.current()?.warning(
            recordsLocally: plan.recordsLocally,
            buffering: plan.streamsToYouTube ? Settings.streamBuffering : .stayLive
        ) {
            // The privacy manifest allows showing free space, not exporting it
            // in a Journal the user may share.
            LOG("Free storage is low for the selected outputs", level: .warning)
            await streamingActor.presentAlert(warning)
        }
        var serviceName = Settings.youtubeBroadcastPreferences?.title ?? MPEGTransportStreamMuxer.defaultServiceName
        guard plan.streamsToYouTube else {
            await EncodedOutputRouter.shared.prepareForRecordingOnly()
            return (serviceName, nil)
        }

#if DEBUG
        if HLSLiveDiagnostic.isRequested {
            let endpoint = try await HLSLiveDiagnostic.shared.takeEndpoint()
            // This explicit diagnostic broadcast is managed in Studio. Do not
            // prepare or complete a different broadcast using saved credentials.
            await streamingActor.setYouTubeBroadcast(id: nil, status: nil)
            let model = await MainActor.run { UIDevice.current.model.replacingOccurrences(of: " ", with: "_") }
            try await EncodedOutputRouter.shared.prepareYouTube(
                endpoint: endpoint, sessionIdentifier: streamID,
                userAgent: "Apple / \(model) / Tubeist-\(Bundle.main.appVersion ?? "unknown")",
                serviceName: serviceName,
                reportUploadsStopped: { [self] in await handleYouTubeUploadFailure($0, sessionID: sessionID) },
                reportBufferProblem: { [self] in await handleUploadBufferProblem($0, sessionID: sessionID) }
            )
            return (serviceName, nil)
        }
#endif

        guard let streamKey = Settings.streamKey, !streamKey.isEmpty else {
            throw StreamStartError.missingStreamKey
        }

        let endingPolicy = Settings.hlsStreamEndingPolicy
        if endingPolicy == .manualDiagnostic, Settings.youtubeRefreshToken == nil {
            // Without API access we cannot guarantee auto-stop is disabled.
            throw StreamStartError.endingTestRequiresSignIn
        }
        let endpoint: YouTubeHLSEndpoint
        let signedInPreparation: YouTubeStreamingPreparation?
        var restart: PlannedStreamSelection?
        if Settings.youtubeRefreshToken != nil {
            let service = await YouTubeService()
            let preferences = Settings.youtubeBroadcastPreferences
            let thumbnailData = preferences == nil
                ? nil
                : try Settings.loadYouTubeThumbnailData()
            let plannedSelection = Settings.plannedStreamSelection
            let plannedThumbnail = plannedSelection == nil
                ? nil
                : try Settings.loadPlannedStreamThumbnailData()
            let preparation = try await service.prepareForStreaming(
                streamKey: streamKey,
                preferences: preferences,
                thumbnailData: thumbnailData,
                endingPolicy: endingPolicy,
                plannedSelection: plannedSelection,
                plannedThumbnail: plannedThumbnail
            )
            if let plannedSelection {
                // Next Start restarts this broadcast with the details just applied.
                restart = plannedSelection.restarting(after: preparation.broadcast)
                for warning in preparation.warnings {
                    await streamingActor.presentAlert(warning)
                }
            }
            endpoint = preparation.endpoint
            // Use the title resolved for this broadcast, including Settings
            // preferences, rather than an unrelated channel's saved template.
            serviceName = preparation.broadcast.title
            signedInPreparation = preparation
        } else {
            endpoint = try YouTubeHLSEndpoint.manualPrimary(streamKey: streamKey)
            signedInPreparation = nil
        }
        let model = await MainActor.run { UIDevice.current.model.replacingOccurrences(of: " ", with: "_") }
        let userAgent = "Apple / \(model) / Tubeist-\(Bundle.main.appVersion ?? "unknown")"
        let playlistFilename = try await EncodedOutputRouter.shared.prepareYouTube(
            endpoint: endpoint,
            sessionIdentifier: streamID,
            userAgent: userAgent,
            serviceName: serviceName,
            endingPolicy: endingPolicy,
            reportUploadsStopped: { [self] in await handleYouTubeUploadFailure($0, sessionID: sessionID) },
            reportBufferProblem: { [self] in await handleUploadBufferProblem($0, sessionID: sessionID) }
        )
        var healthTarget = signedInPreparation?.healthTarget
        healthTarget?.playlistFilename = playlistFilename
        await streamingActor.setYouTubeBroadcast(
            id: signedInPreparation?.broadcast.id,
            status: signedInPreparation?.broadcast.lifeCycleStatus,
            completionTarget: signedInPreparation?.completionTarget,
            healthTarget: healthTarget
        )
        if endingPolicy == .manualDiagnostic {
            LOG("YouTube ending test: auto-stop disabled; no ENDLIST or automatic completion. End this broadcast manually in YouTube Studio.", level: .info)
        }
        return (serviceName, restart)
    }
}

enum StreamStartError: LocalizedError, Equatable {
    case keySetupInProgress
    case missingStreamKey
    case noOutputSelected
    case endingTestRequiresSignIn
    case settingsPresented
    case sessionChanged
    case stoppedDuringPreparation

    var errorDescription: String? {
        switch self {
        case .keySetupInProgress: "Stream key setup is still in progress on your iPhone"
        case .missingStreamKey: "Enter a YouTube HLS stream key before starting"
        case .noOutputSelected: "Enable YouTube streaming, local recording, or both"
        case .endingTestRequiresSignIn: "Sign in to YouTube before using the stream ending test, or turn the test off in Settings"
        case .settingsPresented: "Close Settings on your iPhone before starting"
        case .sessionChanged: "Session changed. Wait for the Watch to update"
        case .stoppedDuringPreparation: "Start was cancelled by Stop"
        }
    }
}

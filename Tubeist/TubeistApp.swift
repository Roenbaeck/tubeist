//
//  TubeistApp.swift
//  Tubeist
//
//  Created by Lars Rönnbäck on 2024-11-10.
//

import SwiftUI
import Observation
import AVFoundation
import StoreKit

@MainActor
protocol BackgroundTaskManaging: Sendable {
    func beginTask(
        named name: String,
        expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier
    func endTask(_ identifier: UIBackgroundTaskIdentifier)
}

@MainActor
struct UIKitBackgroundTaskManager: BackgroundTaskManaging {
    func beginTask(
        named name: String,
        expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(
            withName: name,
            expirationHandler: expirationHandler
        )
    }

    func endTask(_ identifier: UIBackgroundTaskIdentifier) {
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

@MainActor
final class BackgroundExecutionLease {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var finalizationTask: Task<Void, Never>?
    private let manager: any BackgroundTaskManaging
    private var generation = UUID()

    init(manager: any BackgroundTaskManaging = UIKitBackgroundTaskManager()) {
        self.manager = manager
    }

    var isActive: Bool {
        identifier != .invalid || finalizationTask != nil
    }

    @discardableResult
    func run(
        name: String,
        operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        guard !isActive else { return nil }
        let generation = UUID()
        self.generation = generation
        identifier = manager.beginTask(named: name) { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                LOG("iOS background execution time expired while finalizing the stream", level: .error)
                self.finalizationTask?.cancel()
                self.end()
            }
        }
        finalizationTask = Task {
            await operation()
            guard self.generation == generation else { return }
            end()
        }
        return finalizationTask
    }

    func end() {
        generation = UUID()
        let endingIdentifier = identifier
        identifier = .invalid
        finalizationTask = nil
        if endingIdentifier != .invalid {
            manager.endTask(endingIdentifier)
        }
    }

    func cancel() {
        finalizationTask?.cancel()
        end()
    }
}

struct BackgroundStreamPolicy {
    private var screenshotAt: ContinuousClock.Instant?
    private var backgroundStartedAt: ContinuousClock.Instant?
    private var graceDeadline: ContinuousClock.Instant?
    private var streamRunningInBackground = false
    static let stopGracePeriod: Duration = .seconds(3)
    static let screenshotGracePeriod: Duration = .seconds(10)

    mutating func didTakeScreenshot(at time: ContinuousClock.Instant = .now) {
        if streamRunningInBackground, let backgroundStartedAt,
           backgroundStartedAt <= time, backgroundStartedAt.duration(to: time) <= Self.stopGracePeriod {
            // UIKit can deliver the screenshot notification after scenePhase.
            // Extend this pending window, never beyond ten seconds from entry.
            graceDeadline = backgroundStartedAt.advanced(by: Self.screenshotGracePeriod)
            return
        }
        screenshotAt = time
    }

    @discardableResult
    mutating func beginBackground(streamRunning: Bool, at time: ContinuousClock.Instant = .now) -> Duration {
        defer { screenshotAt = nil }
        backgroundStartedAt = time
        streamRunningInBackground = streamRunning
        let recentScreenshot = screenshotAt.map { $0 <= time && $0.duration(to: time) <= Self.stopGracePeriod } ?? false
        let grace = streamRunning && recentScreenshot ? Self.screenshotGracePeriod : Self.stopGracePeriod
        graceDeadline = time.advanced(by: grace)
        // Reserve time for bounded shutdown if the editor is left open.
        // This exception is consumed once and cannot extend later app switches.
        return grace
    }

    func remainingGracePeriod(at time: ContinuousClock.Instant = .now) -> Duration {
        guard let graceDeadline else { return .zero }
        return max(.zero, time.duration(to: graceDeadline))
    }

    mutating func endBackground() {
        screenshotAt = nil
        backgroundStartedAt = nil
        graceDeadline = nil
        streamRunningInBackground = false
    }
}

// these are my shared variables
@Observable @MainActor
final class AppState {
    let streamKeySetup = StreamKeySetup()
    var isBatterySavingOn = false
    var isSettingsPresented = false
    var streamSessionState: StreamSessionState = .idle
    var isStreamActive: Bool { streamSessionState.isLive }
    var activitySession: StreamActivitySession?
    var activityPreferences = StreamActivityPreferences.saved
    var highlightsAvailable = false
    var highlightStatus: HighlightStatus?
    var highlightStatusExpiresAt: Date?
    var highlightFailureMessage: String?
    var localUploadHealth: StreamHealth { localStreamHealth }
    var isStreamSessionRunning: Bool { streamSessionState.ownsMediaPipeline }
    var isAudioLevelRunning = true
    var isStabilizationOn = true
    var isFocusLocked = false
    var isExposureLocked = false
    var isWhiteBalanceLocked = false
    var areOverlaysHidden = Settings.hideOverlays
    var isAppInitialization = true
    var soonGoingToBackground = false
    var justCameFromBackground = false
    var hadToStopStreaming = false
    var isBackgroundStopCommitted = false
    private var localStreamHealth = StreamHealth.silenced
    let youtubeHealth = YouTubeStreamHealthMonitor()
    var streamHealth: StreamHealth {
        get {
            guard isStreamActive, youtubeHealth.target != nil else { return localStreamHealth }
            return youtubeHealth.assessment.combining(localStreamHealth)
        }
        set { localStreamHealth = newValue }
    }
    var isYouTubeSignedIn = false
    var youtubeStatus: String? = nil
    var youtubeBroadcastId: String? = nil
    var isWaitingForPreviousYouTubeStream: Bool {
        Settings.stream && PreviousYouTubeStream.blocksStart(youtubeStatus)
    }
    var youtubeBroadcastStatusSource: YouTubeBroadcastStatusSource? {
        switch streamSessionState {
        case .live:
            return youtubeHealth.target.map(YouTubeBroadcastStatusSource.session)
        case .idle, .failed:
            guard let key = Settings.streamKey, !key.isEmpty else { return nil }
            return .savedKey(key)
        case .preparing, .stopping:
            return nil
        }
    }
    var activeAlert: String?
    var availableProducts: [String: Product] = [:]
    var lastKnownBrightness: CGFloat = UIScreen.main.brightness

    var activeMonitor: Monitor = Settings.hdrCaptureMode == .native ? DEFAULT_MONITOR : .output
    func setStreamSessionState(_ state: StreamSessionState) {
        let now = Date()
        if state == .preparing, streamSessionState != .preparing {
            activitySession = .init(id: UUID(), requestedAt: now, streamsToYouTube: Settings.stream)
            highlightsAvailable = false
            highlightStatus = nil
            highlightStatusExpiresAt = nil
            highlightFailureMessage = nil
        }
        if state == .live, activitySession?.startedAt == nil { activitySession?.startedAt = now }
        switch state {
        case .stopping, .idle, .failed:
            if activitySession?.stoppedAt == nil { activitySession?.stoppedAt = now }
        case .preparing, .live: break
        }
        streamSessionState = state
        if !state.isLive { youtubeHealth.configure(nil) }
        switch state {
        case .preparing, .live:
            streamHealth = .awaiting
        case .idle:
            streamHealth = .silenced
        case .stopping:
            break
        case .failed:
            streamHealth = .unusable
            if case .failed(let message) = state {
                activeAlert = message
            }
        }
    }
    var cameraMonitorId = UUID()
    func refreshCameraView() {
        cameraMonitorId = UUID()
    }
    var outputMonitorId = UUID()
    func refreshOutputView() {
        outputMonitorId = UUID()
    }

    func configureHighlightControls() async {
        HighlightRequestBridge.handler = { [weak self] sessionID in
            guard let self, self.isStreamActive, !self.soonGoingToBackground, self.highlightsAvailable,
                  self.activitySession?.highlightsEnabled == true,
                  self.activitySession?.id == sessionID else { throw HighlightIntentError.unavailable }
            try await HighlightRecorder.shared.requestHighlight(sessionID: sessionID)
        }
        await HighlightRecorder.shared.setOnEvent { [weak self] sessionID, event in
            Task { @MainActor in
                guard let self, self.activitySession?.id == sessionID else { return }
                switch event {
                case .ready: self.highlightsAvailable = true
                case .unavailable: self.highlightsAvailable = false
                case .requested:
                    self.highlightStatus = .saving
                    self.highlightStatusExpiresAt = nil
                case .saved:
                    self.highlightStatus = .saved
                    self.highlightStatusExpiresAt = Date().addingTimeInterval(10)
                case .failed(let error):
                    self.highlightStatus = .failed
                    self.highlightFailureMessage = error.localizedDescription
                    self.highlightStatusExpiresAt = Date().addingTimeInterval(10)
                }
            }
        }
    }
}

@main
struct TubeistApp: App {
    @State private var appState = AppState()
    @State private var backgroundExecutionLease = BackgroundExecutionLease()
    @State private var backgroundStreamPolicy = BackgroundStreamPolicy()
    @Environment(\.scenePhase) private var scenePhase
    private let startupAlert: String?
    
    var body: some Scene {
        WindowGroup {
#if DEBUG
            if AppleLogProbe.isRequested {
                AppleLogProbeView()
            } else if StreamActivityDemoView.isRequested {
                StreamActivityDemoView()
            } else if HEVC422Probe.isRequested {
                HEVC422ProbeView()
            } else if HLSUploadReplay.isRequested {
                HLSUploadReplayView()
            } else {
                applicationView
            }
#else
            applicationView
#endif
        }
        .onChange(of: scenePhase) { oldValue, newValue in
#if DEBUG
            guard !AppleLogProbe.isRequested, !HLSUploadReplay.isRequested, !HEVC422Probe.isRequested, !StreamActivityDemoView.isRequested else { return }
#endif
            handleScenePhase(oldValue, newValue)
        }
    }

    private var applicationView: some View {
            TubeistView().environment(appState)
                .readingVerticalBarEdge()
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                    backgroundStreamPolicy.didTakeScreenshot()
                }
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = !appState.isSettingsPresented
                    // State is installed here. Accessing it in App.init can
                    // create temporary instances instead of the shared model.
                    guard appState.isAppInitialization else { return }
                    if let startupAlert { appState.activeAlert = startupAlert }
                    // scenePhase triggers on app init - distinguish this from backgrounding the app
                    appState.isAppInitialization = false
                    if CommandLine.arguments.contains("-ui-testing") {
#if DEBUG
                        if CommandLine.arguments.contains("-ui-testing-key-setup") {
                            appState.streamKeySetup.begin(title: "Planned stream", operation: {
                                try await Task.sleep(for: .seconds(60))
                            }, start: {}, failure: { _ in })
                        }
#endif
                        return
                    }
                    Task { await appState.configureHighlightControls() }
                    WatchSessionManager.shared.start(appState: appState)
                    Task { [appState] in
                        let products = await Purchaser.shared.fetchProducts()
                        for product in products {
                            LOG("Available product \(product.id)", level: .debug)
                            appState.availableProducts[product.id] = product
                        }
                    }
                    Task {
                        LOG("Checking for previously made purchases", level: .debug)
                        await Purchaser.shared.verifyPurchases()
                    }
                }
                .onDisappear {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
    }

    private func handleScenePhase(_ oldValue: ScenePhase, _ newValue: ScenePhase) {
            UIApplication.shared.isIdleTimerDisabled = newValue == .active && !appState.isSettingsPresented
            switch (oldValue, newValue) {
            case (.inactive, .background), (.active, .background):
                if !appState.soonGoingToBackground, !appState.isAppInitialization {
                    appState.soonGoingToBackground = true
                    appState.justCameFromBackground = false
                    appState.isBackgroundStopCommitted = false
                    LOG("App is entering background", level: .debug)
                    let gracePeriod = backgroundStreamPolicy.beginBackground(streamRunning: appState.isStreamSessionRunning)
                    if gracePeriod == BackgroundStreamPolicy.screenshotGracePeriod {
                        LOG("Allowing 10 seconds to return from the screenshot editor", level: .debug)
                    }
                    OutputMonitorView.stop()
                    CameraMonitorView.deletePreviewLayer()
                    backgroundExecutionLease.run(name: "Finalize Tubeist stream") {
                        do {
                            while true {
                                let remaining = await MainActor.run { backgroundStreamPolicy.remainingGracePeriod() }
                                guard remaining > .zero else { break }
                                try await Task.sleep(for: remaining)
                            }
                        } catch {
                            LOG("Cancelled pending background stream stop", level: .info)
                            return
                        }
                        let sessionState = await Streamer.shared.sessionState()
                        let canCommitStop = switch sessionState {
                        case .preparing, .live: true
                        case .idle, .stopping, .failed: false
                        }
                        guard canCommitStop else {
                            await Streamer.shared.suspendPreviewInBackground()
                            return
                        }
                        let shouldStop = await MainActor.run {
                            guard appState.soonGoingToBackground,
                                  UIApplication.shared.applicationState == .background else {
                                return false
                            }
                            appState.isBackgroundStopCommitted = true
                            return true
                        }
                        guard shouldStop else { return }
                        await MainActor.run {
                            LOG("Stopping stream after the background grace period", level: .warning)
                            appState.hadToStopStreaming = true
                        }
                        do {
                            _ = try await Streamer.shared.endStream(
                                resumePreviewAfterStop: false,
                                shutdownTimeout: 18
                            )
                        } catch {
                            LOG("Background stream shutdown failed: \(error.localizedDescription)", level: .error)
                            await MainActor.run {
                                appState.activeAlert = "Stream finalization failed in the background: \(error.localizedDescription)"
                            }
                        }
                        await Streamer.shared.suspendPreviewInBackground()
                    }
                }
            case (.background, .inactive), (.background, .active):
                backgroundStreamPolicy.endBackground()
                if !appState.justCameFromBackground, !appState.isAppInitialization {
                    let stopWasCommitted = appState.isBackgroundStopCommitted
                    let graceWasPending = backgroundExecutionLease.isActive
                    if !stopWasCommitted {
                        backgroundExecutionLease.cancel()
                    } else {
                        // The media pipeline is already finalizing and cannot be
                        // reopened safely. It no longer needs a background lease
                        // now that the app is active again.
                        backgroundExecutionLease.end()
                    }
                    appState.justCameFromBackground = true
                    appState.soonGoingToBackground = false
                    appState.isBackgroundStopCommitted = false
                    appState.isBatterySavingOn = false
                    if stopWasCommitted {
                        LOG("App returned after background stream finalization began", level: .debug)
                    } else if graceWasPending {
                        LOG("App returned within the background stop grace period", level: .info)
                    } else {
                        LOG("App returned from background; resuming camera preview", level: .debug)
                    }
                    if appState.activeMonitor == .output {
                        appState.refreshOutputView()
                    }
                }
            default: break
            }
    }
    
    init() {
#if DEBUG
        if AppleLogProbe.isRequested || HLSUploadReplay.isRequested || HEVC422Probe.isRequested {
            startupAlert = nil
            UIApplication.shared.isIdleTimerDisabled = true
            return
        }
#endif
        // Keep migration before view creation, but carry its result as plain
        // initialization data until SwiftUI installs appState.
        var startupAlert: String?
        do {
            let migration = try Settings.migrateLegacySettings()
            if migration.performed {
                LOG("Migrated legacy streaming settings to the YouTube-only schema", level: .info)
            }
            if migration.requiresYouTubeSetup {
                startupAlert = "YouTube streaming needs setup. Open Settings and enter a YouTube HLS stream key, or choose local recording."
            }
        } catch {
            LOG("Could not migrate legacy streaming credentials; legacy values were preserved", level: .error)
        }
        if CommandLine.arguments.contains("-ui-testing") {
            try? Settings.setStreamKey(nil)
            try? Settings.clearYouTubeAuthorization()
            Settings.stream = true
            Settings.record = false
            if CommandLine.arguments.contains("-reset-highlights-setting") {
                UserDefaults.standard.removeObject(forKey: "HighlightsEnabled")
            }
            if CommandLine.arguments.contains("-reset-buffer-setting") {
                UserDefaults.standard.removeObject(forKey: "StreamBuffering")
            }
            if CommandLine.arguments.contains("-reset-hdr-capture") {
                UserDefaults.standard.removeObject(forKey: "HDRCaptureMode")
                UserDefaults.standard.removeObject(forKey: "AppleLogLUT")
            }
            startupAlert = nil
        }
        self.startupAlert = startupAlert
        LOG("Starting Tubeist version \(VERSION_BUILD)", level: .info)
        UIApplication.shared.isIdleTimerDisabled = true
    }
}



 
 

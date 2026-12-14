//
//  TubeistView.swift
//  Tubeist
//
//  Created by Lars Rönnbäck on 2024-12-05.
//

import SwiftUI

@Observable @MainActor
class Interaction {
    var location = CGPoint(x: 0, y: 0)
    private var actionTask: Task<Void, Never>?
    
    func scheduleAction(seconds: Double = 3.0, action: @escaping () -> Void) {
        actionTask?.cancel()
        actionTask = Task(priority: .utility) { @MainActor in
            do {
                try await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled {
                    action()
                }
            } catch {
                // this is where we end up when actionTask?.cancel() actually cancels a Task
            }
        }
    }
}

extension EnvironmentValues {
    /// The edge holding the system's vertical bar (status bar, Dynamic Island) on
    /// devices like the foldable iPhone Duo. `nil` where no vertical bar is used.
    @Entry var verticalBarEdge: HorizontalEdge? = nil
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct VerticalBarEdgeReader: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

    func body(content: Content) -> some View {
        content.environment(\.verticalBarEdge, toolbarVerticalEdge)
    }
}
#endif

extension View {
    /// Publishes the system's vertical bar edge as `verticalBarEdge` to this
    /// view, since the system value requires iOS 27.1.
    @ViewBuilder
    func readingVerticalBarEdge() -> some View {
        // Xcode 26's SDK does not declare toolbarVerticalEdge. Availability
        // checks alone cannot hide that symbol from its compiler.
#if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            modifier(VerticalBarEdgeReader())
        } else {
            self
        }
#else
        self
#endif
    }
}

// different views for the iPhone display
enum Monitor {
    case camera
    case output
}

struct TubeistView: View {
    @Environment(AppState.self) var appState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalBarEdge) private var verticalBarEdge
    @State private var showHorizonLevel = Settings.showHorizonLevel
    @State private var areSystemMetricsAtTop = Settings.areSystemMetricsAtTop
    @State private var overlayManager = OverlaySettingsManager()
    @State private var nearbyOverlay = NearbyOverlayReceiver()
    @State private var showNearbyOverlay = false
    /// Read-only Settings while a stream runs. It never sets
    /// `appState.isSettingsPresented`, so the running pipeline, Start and the
    /// Watch behave as if Settings were closed.
    @State private var showReadOnlySettings = false
    /// Fixed when Settings opens: a running stream gets a read-only sheet whose
    /// opening and closing leave the camera, overlays and YouTube status alone.
    @State private var settingsReadOnly = false
    @State private var showStabilizationConfirmation = false
    @State private var showBatterySavingConfirmation = false
    @State private var pendingKeyConflict: YouTubeKeyConflict?
    @State private var showFocusAndExposureArea = false
    @State private var showCameraPicker = false
    @State private var showStylingPicker = false
    @State private var showStabilizationPicker = false
    @State private var showJournal = false
    @State private var focusCapabilities = (canLock: false, canPositionLens: false)
    private var enableFocusAndExposureTap: Bool { appState.isExposureLocked || appState.isFocusLocked }
    @State private var cameraZoom = CameraZoomState()
    @State private var exposureBias: Float = 0.0
    @State private var lensPosition: Float = 1.0
    @State private var selectedCamera = DEFAULT_CAMERA
    @State private var selectedStabilization = "Off"
    @State private var cameras: [String] = []
    @State private var stabilizations: [String] = []
    @State private var style: String = Settings.style ?? NO_STYLE
    @State private var styleStrength: Float = 1.0
    @State private var effect: String = Settings.effect ?? NO_EFFECT
    @State private var effectStrength: Float = 1.0
    @State private var activeHDRMode: HDRCaptureMode = .native
    @State private var appleLogLUT = Settings.appleLogLUT

    private var stylingUnlocked: Bool { Purchaser.shared.hasStyling }
    private var needsNativeHDR: Bool {
        activeHDRMode == .appleLog && !stylingUnlocked && isCameraReady && canPrepareCamera
            && !appState.isStreamSessionRunning
    }

    @State private var interaction = Interaction()
    @State private var youtubePollingTask: Task<Void, Never>? = nil
    @State private var youtubeStatusGeneration = UUID()
    @State private var youtubeService = YouTubeService(diagnostics: YouTubeDiagnostics().forStatusMonitoring())
    @State private var streamActivityCoordinator = StreamActivityCoordinator()
    @State private var isCameraReady = false
    @State private var showSplashScreen = true
    @State private var splashOpacity: Double = 1.0
    @State private var fadeMessage: String?
    @State private var fading: Bool = false
    @State private var fadeTask: Task<Void, Never>?
    @State private var isYouTubeRefreshCoolingDown: Bool = false
    @State private var isRecheckingPreviousYouTubeStream = false

    private var youtubeHealthPollingTarget: YouTubeHealthTarget? {
        appState.isStreamActive && !appState.soonGoingToBackground ? appState.youtubeHealth.target : nil
    }

    private func refreshYouTubeIngestHealth() async {
        guard let target = youtubeHealthPollingTarget else { return }
        await appState.youtubeHealth.refresh(target: target, fetch: youtubeService.fetchIngestHealth) {
            fade($0)
        }
    }

    private var canPrepareCamera: Bool {
        scenePhase == .active && !appState.soonGoingToBackground && !showSettings
    }

    private var showSettings: Bool { appState.isSettingsPresented }

    private var settingsPresentation: Binding<Bool> {
        Binding(get: { appState.isSettingsPresented || showReadOnlySettings }, set: { isPresented in
            guard !isPresented else { return }
            appState.isSettingsPresented = false
            showReadOnlySettings = false
        })
    }

    private var isUITesting: Bool {
        CommandLine.arguments.contains("-ui-testing")
    }
    
    @State private var gestureStartZoom: Double?
    @State private var gestureCameraID: String?
    private var magnification: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if gestureStartZoom == nil {
                    gestureStartZoom = cameraZoom.factor
                    gestureCameraID = cameraZoom.deviceID
                }
                applyMagnification(value.magnification)
            }
            .onEnded { value in
                applyMagnification(value.magnification)
                gestureStartZoom = nil
                gestureCameraID = nil
            }
    }

    private func applyMagnification(_ magnification: Double) {
        guard let initial = gestureStartZoom, gestureCameraID == cameraZoom.deviceID else { return }
        let factor = cameraZoom.clamped(initial * magnification)
        let deviceID = cameraZoom.deviceID
        Task { await CaptureDirector.shared.setZoomFactor(factor, deviceID: deviceID) }
    }

    /// The Start button while idle. The cached YouTube status can outlive the
    /// previous broadcast, so recheck it with YouTube before refusing.
    private func requestStart() {
        guard !isRecheckingPreviousYouTubeStream else { return }
        guard appState.isWaitingForPreviousYouTubeStream else {
            startIfCaptureIsReady()
            return
        }
        isRecheckingPreviousYouTubeStream = true
        fade("Checking YouTube…")
        let service = youtubeService
        Task {
            let active = await PreviousYouTubeStream.isStillActive(appState: appState) { broadcastID in
                try await service.fetchBroadcastStatus(broadcastId: broadcastID)
            }
            isRecheckingPreviousYouTubeStream = false
            // The session may have changed while YouTube answered.
            guard !appState.isStreamSessionRunning else { return }
            if active {
                fade("YouTube is still finishing the previous stream")
            } else {
                startIfCaptureIsReady()
            }
        }
    }

    private func startIfCaptureIsReady() {
        if isCameraReady && Settings.hasCameraPermission() && Settings.hasMicrophonePermission() {
            startStreamNow()
        }
        else if !Settings.hasCameraPermission() || !Settings.hasMicrophonePermission() {
            Settings.openSystemSettings()
        }
        else {
            fade("The camera is not ready")
        }
    }

    /// Starts a stream with a fresh stream ID. A key conflict opens the
    /// confirmation dialog instead of failing; other errors fade as before.
    private func startStreamNow() {
        guard !appState.streamKeySetup.isActive else { return }
        let streamID = Streamer.makeStreamID()
        Task {
            showCameraPicker = false
            do {
                try await Streamer.shared.startStream(streamID: streamID)
                LOG("Started streaming engine", level: .info)
            } catch YouTubeError.keyConflict(let conflict) {
                pendingKeyConflict = conflict
            } catch StreamStartError.stoppedDuringPreparation {
                fade("Stream start cancelled")
            } catch {
                fade(error.localizedDescription)
                LOG("Could not start streaming engine: \(error.localizedDescription)", level: .error)
            }
        }
    }

    /// Confirmed fix: move the planned broadcasts to their own keys, then Start
    /// again through the same checks as the button.
    private func resolveKeyConflict(_ conflict: YouTubeKeyConflict) {
        appState.streamKeySetup.begin(title: conflict.broadcastToSetUp) {
            try await YouTubeService().moveToOwnBroadcastKeys(broadcastIDs: conflict.broadcastIDsToMove)
        } start: {
            startStreamNow()
        } failure: { error in
            appState.activeAlert = error.localizedDescription
            LOG("Could not move to dedicated stream keys: \(error.localizedDescription)", level: .error)
        }
    }

    func fade(_ message: String) {
        LOG(message, level: .debug)
        fadeTask?.cancel()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            fading = false
            fadeMessage = message
        }
        // Keep important warnings visible without animating the saving screen.
        guard !appState.isBatterySavingOn else { return }
        fadeTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(1))
                withAnimation(.easeInOut(duration: 2)) {
                    fading = true
                }
                try await Task.sleep(for: .seconds(2))
                fadeMessage = nil
            } catch {
                // A newer message owns the display and its fade timing.
            }
        }
    }

    private var setupMessage: String? {
        appState.streamKeySetup.title.map { "Setting up '\($0)'…" }
    }

    @ViewBuilder
    private var fadingMessage: some View {
        if let message = setupMessage ?? fadeMessage {
            Text(message)
                .fontWeight(.bold)
                .font(.system(size: 24))
                .foregroundColor(ULTRAYELLOW)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .opacity(appState.streamKeySetup.isActive ? 1 : (fading ? 0 : 1))
                .allowsHitTesting(false)
        }
    }

    private var systemMetrics: some View {
        SystemMetricsView {
            fade("Bandwidth too low for selected quality")
        }
        .opacity(showJournal ? 0 : 1)
    }
    
    func updateCameraProperties() async {
        await CaptureDirector.shared.bind(
            zoom: $cameraZoom,
            exposureBias: $exposureBias,
            style: $style,
            effect: $effect
        )
        let capabilities = await CaptureDirector.shared.focusCapabilities()
        let mode = await CaptureDirector.shared.activeHDRMode()
        guard !Task.isCancelled else { return }
        activeHDRMode = mode
        if mode == .native, Settings.hdrCaptureMode == .appleLog {
            fade("Apple Log unavailable. Using Native HDR.")
        }
        focusCapabilities = capabilities
        if !capabilities.canLock { appState.isFocusLocked = false }
        selectedStabilization = Settings.cameraStabilization ?? "Off"
        appState.isStabilizationOn = selectedStabilization != "Off"
    }

    private func prepareCamera() async {
        // This stable view owns capture startup. Replacing a preview controller
        // must never stop or restart the capture session.
        await Streamer.shared.setAppState(appState)
        guard !Task.isCancelled else { return }
        if isUITesting {
            activeHDRMode = Settings.hdrCaptureMode
            isCameraReady = true
            showSplashScreen = false
            splashOpacity = 0
            return
        }
#if targetEnvironment(simulator)
        // The simulator has no camera. Skip capture startup so the controls
        // and layout can still be exercised instead of ending on an error alert.
        activeHDRMode = Settings.hdrCaptureMode
        isCameraReady = true
        showSplashScreen = false
        splashOpacity = 0
        LOG("Simulator has no camera; skipping capture startup", level: .info)
        return
#else
        do {
            // A preparing or live stream owns its capture graph. Brief system
            // UI interruptions resume automatically; don't restart it on return.
            // Stop may have suspended the camera for a background upload drain,
            // so resume it then, before the camera is reported ready.
            if !appState.streamSessionState.keepsCaptureRunning {
                try await Streamer.shared.startSessions()
            }
            try Task.checkCancellation()
            await CameraMonitorView.createPreviewLayer()
            try Task.checkCancellation()
            // attachAll resolves saved device IDs before starting the session.
            // Reflect that choice in the UI instead of racing it with another
            // task that writes the camera selection.
            cameras = await CaptureDirector.shared.getCameras()
            try Task.checkCancellation()
            selectedCamera = Settings.selectedCamera
            await updateCameraProperties()
            try Task.checkCancellation()
            guard !appState.soonGoingToBackground, !showSettings else { return }
            isCameraReady = true
            appState.refreshCameraView()
            await Streamer.shared.setMonitor(appState.activeMonitor)
            LOG("Viewing camera monitor", level: .debug)
#if DEBUG
            await HLSLiveDiagnostic.shared.startIfRequested()
#endif
        } catch is CancellationError {
            // The next foreground task will finish setup when capture is allowed.
        } catch {
            guard !Task.isCancelled else { return }
            isCameraReady = false
            // A denied permission or failed camera must not leave Settings
            // hidden behind the startup screen.
            showSplashScreen = false
            splashOpacity = 0
            fade(error.localizedDescription)
            appState.activeAlert = error.localizedDescription
            LOG("Could not start camera monitoring: \(error.localizedDescription)", level: .error)
        }
#endif
    }
    
    func focusAndExposureTap(_ location: CGPoint) {
        interaction.location = location
        Task {
            guard let previewLayer = CameraMonitorView.previewLayer else {
                LOG("Cannot determine tap location because the preview layer is unavailable", level: .debug)
                return
            }
            let normalizedLocation = previewLayer.captureDevicePointConverted(fromLayerPoint: location)
            if appState.isExposureLocked {
                await CaptureDirector.shared.setExposure(at: normalizedLocation)
                LOG("Probing exposure at \(location)", level: .debug)
            }
            if appState.isFocusLocked {
                await CaptureDirector.shared.setFocus(at: normalizedLocation)
                LOG("Probing focus at \(location)", level: .debug)
            }
        }
        showFocusAndExposureArea = true
        // Schedule hide with a method that cancels and reschedules
        interaction.scheduleAction {
            showFocusAndExposureArea = false
        }
    }

    func bootstrapYouTubeStatus() {
        guard appState.youtubeStatus == nil else {
            return
        }

        Task {
            await refreshCurrentYouTubeBroadcastStatus(logContext: "bootstrap")
        }
    }

    func refreshCurrentYouTubeBroadcastStatus(logContext: String) async {
#if DEBUG
        guard !HLSLiveDiagnostic.isRequested else { return }
#endif
        // A canceled poll must not invalidate a newer refresh's generation.
        guard !Task.isCancelled else { return }
        guard youtubeService.isSignedIn, let source = appState.youtubeBroadcastStatusSource else {
            if !appState.isStreamSessionRunning {
                appState.youtubeStatus = nil
                appState.youtubeBroadcastId = nil
            }
            return
        }

        let service = youtubeService
        let generation = UUID()
        youtubeStatusGeneration = generation
        let sessionState = appState.streamSessionState
        let broadcastID = appState.youtubeBroadcastId
        do {
            let result = try await service.broadcastStatus(for: source)
            guard let result, !Task.isCancelled,
                  generation == youtubeStatusGeneration,
                  service === youtubeService,
                  appState.youtubeBroadcastStatusSource == source,
                  appState.streamSessionState == sessionState,
                  appState.youtubeBroadcastId == broadcastID else { return }
            appState.youtubeBroadcastId = result.id
            appState.youtubeStatus = result.status
        } catch YouTubeError.noBroadcastFound {
            // Not a transient failure: the saved key has no active or upcoming
            // broadcast, so a cached live or testing status has ended. Keeping
            // it would refuse Start until the app relaunches.
            guard !Task.isCancelled,
                  generation == youtubeStatusGeneration,
                  service === youtubeService,
                  appState.youtubeBroadcastStatusSource == source,
                  appState.streamSessionState == sessionState,
                  appState.youtubeBroadcastId == broadcastID else { return }
            appState.youtubeBroadcastId = nil
            appState.youtubeStatus = nil
        } catch {
            guard !Task.isCancelled, !YouTubeDiagnostics.isCancellation(error) else { return }
            LOG("YouTube \(logContext) status failed: \(error.localizedDescription)", level: .debug)
            // A transient status request must not make the YouTube indicator
            // disappear. Keep the last known state until a successful refresh
            // replaces it or the user signs out/removes the stream key.
        }
    }

    func refreshYouTubeStatusFromIcon() async {
        // Live, or idle with a status that may be stale. Start and Stop own
        // the transitions in between.
        guard !Task.isCancelled, !appState.streamSessionState.isTransitioning,
              !isYouTubeRefreshCoolingDown else {
            return
        }

        isYouTubeRefreshCoolingDown = true
        defer {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                isYouTubeRefreshCoolingDown = false
            }
        }

        await refreshCurrentYouTubeBroadcastStatus(logContext: "manual refresh")
        await refreshYouTubeIngestHealth()
    }

    func startYouTubePolling() {
#if DEBUG
        guard !HLSLiveDiagnostic.isRequested else { return }
#endif
        youtubePollingTask?.cancel()
        youtubePollingTask = nil
        guard !appState.soonGoingToBackground, youtubeService.isSignedIn,
              youtubeHealthPollingTarget != nil else {
            return
        }
        youtubePollingTask = Task {
            await refreshCurrentYouTubeBroadcastStatus(logContext: "startup")
            guard !Task.isCancelled else { return }
            let startTime = Date()

            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(startTime)
                let interval: Double = elapsed < 120 ? 10 : 120

                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    break
                }

                guard !Task.isCancelled else { break }

                guard youtubeHealthPollingTarget != nil else { break }
                await refreshCurrentYouTubeBroadcastStatus(logContext: "poll")
            }
        }
    }

    func stopYouTubePolling() {
        youtubePollingTask?.cancel()
        youtubePollingTask = nil
        // Stop owns the final transition. Do not let an older status response
        // replace its confirmed completion or add another polling delay.
        guard !appState.isStreamSessionRunning,
              appState.youtubeStatus != "complete" else { return }
        // Keychain-protected OAuth credentials may become unavailable after the
        // device locks. The explicit Stop path owns completion; status polling
        // resumes when Tubeist becomes active again.
        guard !appState.soonGoingToBackground, !showSettings else { return }
        guard let broadcastId = appState.youtubeBroadcastId else {
            appState.youtubeStatus = nil
            return
        }
        youtubePollingTask = Task {
            let windDownEnd = Date().addingTimeInterval(180)
            while !Task.isCancelled, Date() < windDownEnd {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                do {
                    if let status = try await youtubeService.fetchBroadcastStatus(broadcastId: broadcastId) {
                        try Task.checkCancellation()
                        guard appState.youtubeBroadcastId == broadcastId,
                              appState.youtubeStatus != "complete" else { return }
                        appState.youtubeStatus = status
                        if status == "complete" { break }
                    }
                } catch {
                    guard !Task.isCancelled, !YouTubeDiagnostics.isCancellation(error) else { return }
                    LOG("YouTube wind-down poll failed: \(error.localizedDescription)", level: .debug)
                }
            }
            guard !Task.isCancelled else { return }
            await refreshCurrentYouTubeBroadcastStatus(logContext: "wind-down")
        }
    }
    
    /// Exposure, focus, style and effect sliders. Must be 64 or wider to
    /// register the drag gesture.
    private func sliderColumn(height: CGFloat) -> some View {
        VStack {
            if appState.isExposureLocked {
                CameraControlSlider(
                    value: $exposureBias,
                    range: -2.0...2.0,
                    step: 0.1,
                    format: "%+.1f\u{202F}EV"
                )
                .frame(height: height * 0.50)
                .padding(.leading, 10)
                .onChange(of: exposureBias) { _, newValue in
                    Task {
                        await CaptureDirector.shared.setExposureBias(to: newValue)
                    }
                }
            }
            else if appState.isFocusLocked && focusCapabilities.canPositionLens {
                CameraControlSlider(
                    value: $lensPosition,
                    range: 0...1.0,
                    step: 0.02,
                    format: "%+.2f"
                )
                .frame(height: height * 0.50)
                .padding(.leading, 10)
                .onChange(of: lensPosition) { _, newValue in
                    Task {
                        await CaptureDirector.shared.setLensPosition(to: newValue)
                    }
                }
            }
            else if stylingUnlocked, style != NO_STYLE || effect != NO_EFFECT {
                VStack {
                    HStack {
                        Image(systemName: "camera.filters")
                            .resizable()
                            .frame(width: 20, height: 20)
                            .padding(.leading, 15)
                            .foregroundColor(.yellow)
                        Spacer()
                    }
                    if style != NO_STYLE {
                        CameraControlSlider(
                            value: $styleStrength,
                            range: -1.0...1.0,
                            step: 0.1,
                            format: "%+.1f\u{202F}ST"
                        )
                        .frame(height: height * 0.33)
                        .padding(.leading, 10)
                        .padding(.bottom, 15)
                        .onChange(of: styleStrength) { _, newValue in
                            Task {
                                await FrameGrabber.shared.setStyleStrength(to: newValue)
                            }
                        }
                    }
                    if effect != NO_EFFECT {
                        CameraControlSlider(
                            value: $effectStrength,
                            range: -1.0...1.0,
                            step: 0.1,
                            format: "%+.1f\u{202F}EF"
                        )
                        .frame(height: height * 0.33)
                        .padding(.leading, 10)
                        .padding(.bottom, 15)
                        .onChange(of: effectStrength) { _, newValue in
                            Task {
                                await FrameGrabber.shared.setEffectStrength(to: newValue)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 64) // Must be 64 or larger to register drag gesture
        .opacity(1 - splashOpacity) // Invert opacity of the splash screen
        .disabled(showSplashScreen)
    }

    var body: some View {
        GeometryReader { geometry in
            // The small button column (30 + 10 leading) and the slider column (64)
            // sit beside the 16:9 content area.
            let sideColumnsWidth: CGFloat = 104
            // The small button column plus trailing room for its wider symbols.
            let buttonColumnWidth: CGFloat = 50
            // Phones are wider than 16:9, so the content area is as tall as the
            // screen. Squarer screens (e.g. the foldable iPhone Duo) must fit
            // the width instead, otherwise the 16:9 area overflows the screen.
            // With a vertical bar the safe area already excludes the bar, and
            // the side columns must fit in what remains.
            // If the content area is still limited by width (the Duo's outer
            // screen), it also takes the slider column's space and the space
            // under the vertical bar: sliders then float over the content and
            // the stats sit in the empty band below it.
            let isWidthLimited = verticalBarEdge != nil
                && geometry.size.width - sideColumnsWidth < geometry.size.height * (16.0/9.0)
            let availableWidth = verticalBarEdge == nil
                ? geometry.size.width
                : max(geometry.size.width - (isWidthLimited ? buttonColumnWidth : sideColumnsWidth), 0)
            let width = min(availableWidth, geometry.size.height * (16.0/9.0))
            let height = width * (9.0/16.0)
            
            HStack(spacing: 0) {
                // No minimum: a width-limited content area leaves no slack.
                Spacer(minLength: 0)
                // 16:9 Content Area
                ZStack {
                    CameraMonitorView(isPreviewEnabled: appState.activeMonitor == .camera
                        && !showSettings && !appState.isBatterySavingOn && !appState.soonGoingToBackground)
                        .id(appState.cameraMonitorId)
                        .gesture(magnification)
                        .frame(width: width, height: height)
                        .onTapGesture { location in
                            if enableFocusAndExposureTap {
                                focusAndExposureTap(location)
                            }
                        }
                    
                    // Unmount covered pages so their JavaScript, media,
                    // retry loops and bitmap snapshots cannot keep working.
                    if !appState.soonGoingToBackground, !showSettings {
                        ForEach(overlayManager.overlays) { overlay in
                            if let url = URL(string: overlay.url) {
                                OverlayView(url: url, scale: overlay.scale)
                                    .opacity(appState.areOverlaysHidden ? 0 : 1)
                            }
                        }
                        if let document = nearbyOverlay.document {
                            OverlayView(url: NearbyOverlayDocument.sourceURL,
                                        localDocument: document,
                                        nearbyPayload: nearbyOverlay.update)
                                .frame(width: width, height: height)
                                .id(document.id)
                                .opacity(appState.areOverlaysHidden ? 0 : 1)
                        }
                    }
                    
                    if showSplashScreen {
                        ZStack {
                            Image("SplashScreen")
                                .resizable()
                                .frame(width: width, height: height)
                                .scaledToFill()
                            Text("Hiding some ugly looking device setup...")
                                .font(.system(size: 12))
                                .offset(y: 30)
                        }
                        .opacity(splashOpacity) // Apply the opacity
                        .onChange(of: isCameraReady) { _, newValue in
                            if newValue {
                                withAnimation(.easeInOut(duration: 2.0)) {
                                    splashOpacity = 0.0
                                } completion: {
                                    showSplashScreen = false // Hide the splash screen after animation
                                }
                            }
                        }
                    }
                    
                    if appState.activeMonitor == .output, !appState.isBatterySavingOn,
                       !appState.soonGoingToBackground, !showSettings {
                        OutputMonitorView()
                            .id(appState.outputMonitorId)
                            .gesture(magnification)
                            .frame(width: width, height: height)
                            .onAppear {
                                LOG("Viewing output monitor", level: .debug)
                            }
                            .onTapGesture { location in
                                if enableFocusAndExposureTap {
                                    focusAndExposureTap(location)
                                }
                            }
                    }
                    
                    if showFocusAndExposureArea {
                        FocusExposureIndicator(
                            position: interaction.location,
                            isExposureLocked: appState.isExposureLocked,
                            isFocusLocked: appState.isFocusLocked
                        )
                    }

                    if showHorizonLevel, isCameraReady, !showSplashScreen,
                       !showSettings, !showJournal, !appState.isBatterySavingOn,
                       !appState.soonGoingToBackground, scenePhase == .active {
                        HorizonLevelView(width: min(320, width * 0.45))
                    }
                    
                    if showJournal, !appState.isBatterySavingOn, !showSettings {
                        JournalView()
                            .frame(width: width, height: height)
                            .fixedSize()
                    }
                    
                    if !appState.isBatterySavingOn, !showSettings {
                        VStack {
                            if areSystemMetricsAtTop {
                                AudioMonitorView(width: width, height: AUDIO_METER_HEIGHT)
                                    .frame(width: width, height: AUDIO_METER_HEIGHT)
                                if !isWidthLimited {
                                    systemMetrics
                                }
                                fadingMessage
                                Spacer()
                            }
                            else {
                                Spacer()
                            }
                            if !areSystemMetricsAtTop {
                                fadingMessage
                                if !isWidthLimited {
                                    systemMetrics
                                }
                                AudioMonitorView(width: width, height: AUDIO_METER_HEIGHT)
                                    .frame(width: width, height: AUDIO_METER_HEIGHT)
                            }
                        }
                    }

                    VStack(spacing: 0) {
                        Spacer()
                        
                        if showCameraPicker {
                            CaptureControlsPanel(
                                cameras: cameras,
                                selectedCamera: $selectedCamera,
                                selectedMonitor: Binding(
                                    get: { appState.activeMonitor },
                                    set: { appState.activeMonitor = $0 }
                                ),
                                isDisabled: appState.isStreamSessionRunning
                            ) { error in
                                fade(error.localizedDescription)
                                appState.activeAlert = error.localizedDescription
                            }
                            .frame(width: min(420, width - 24))
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .onChange(of: selectedCamera) { _, newCamera in
                                guard newCamera != Settings.selectedCamera else { return }
                                LOG("Selected camera: \(newCamera)", level: .debug)
                                Task {
                                    do {
                                        guard await CaptureDirector.shared.selectCamera(named: newCamera) else {
                                            throw CaptureSetupError.videoDeviceUnavailable
                                        }
                                        try await Streamer.shared.cycleSessions()
                                    } catch {
                                        fade(error.localizedDescription)
                                        appState.activeAlert = error.localizedDescription
                                        LOG("Could not change camera: \(error.localizedDescription)", level: .error)
                                    }
                                }
                            }
                        }
                        if showStabilizationPicker {
                            StabilizationControlsPanel(
                                modes: stabilizations,
                                selectedMode: $selectedStabilization,
                                showHorizonLevel: $showHorizonLevel
                            )
                            .frame(width: min(420, width - 24))
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .onChange(of: selectedStabilization) { _, newStabilization in
                                Task {
                                    await CaptureDirector.shared.setCameraStabilization(to: newStabilization)
                                    appState.refreshCameraView()
                                    appState.isStabilizationOn = newStabilization != "Off"
                                }
                            }
                            .onChange(of: showHorizonLevel) { _, enabled in
                                Settings.showHorizonLevel = enabled
                            }
                        }
                        if showStylingPicker && stylingUnlocked {
                            StylingControlsPanel(style: $style, effect: $effect,
                                                 lut: activeHDRMode == .appleLog ? $appleLogLUT : nil)
                                .frame(width: min(420, width - 24))
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .onAppear {
                                    style = Settings.style ?? NO_STYLE
                                    effect = Settings.effect ?? NO_EFFECT
                                    if appState.activeMonitor == .camera {
                                        fade("Switch to output view to preview styling")
                                    }
                                }
                                .onChange(of: style) { _, newStyle in
                                    LOG("Selected style: \(newStyle)", level: .debug)
                                    Settings.style = newStyle
                                    Task { await FrameGrabber.shared.refreshStyle() }
                                }
                                .onChange(of: effect) { _, newEffect in
                                    LOG("Selected effect: \(newEffect)", level: .debug)
                                    Settings.effect = newEffect
                                    Task { await FrameGrabber.shared.refreshEffect() }
                                }
                                .onChange(of: appleLogLUT) { _, lut in
                                    Settings.appleLogLUT = lut
                                    Task { await FrameGrabber.shared.refreshAppleLogLUT() }
                                }
                        }

                        Spacer()
                    }
                    
                    if appState.activeMonitor == .output {
                        HStack {
                            VStack {
                                Spacer()
                                Text("OUTPUT MONITORING")
                                    .accessibilityIdentifier("output-preview-label")
                                    .font(.system(size: 10))
                                    .foregroundColor(BRIGHTER_THAN_WHITE)
                                    .fontWeight(.black)
                                    .rotationEffect(.degrees(-90))
                                    .fixedSize()
                                    .frame(width: 15)
                                    .padding(3)
                                Spacer()
                            }
                            Spacer()
                        }
                    }
                    
                    // Controls now positioned relative to 16:9 frame
                    HStack {
                        Spacer()
                        
                        VStack(alignment: .center, spacing: 0) {
                            
                            Button(action: {
                                settingsReadOnly = appState.isStreamSessionRunning
                                if settingsReadOnly {
                                    showReadOnlySettings = true
                                } else {
                                    appState.isSettingsPresented = true
                                }
                            }) {
                                Image(systemName: "gear")
                                    .font(.system(size: 24))
                                    .foregroundColor(appState.isStreamSessionRunning ? .yellow.opacity(0.5) : .white)
                                    .frame(width: 50, height: 50)
                            }
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(25)
                            .disabled(appState.streamKeySetup.isActive)
                            .accessibilityLabel("Settings")
                            .accessibilityHint("Opens streaming, recording, camera, and overlay settings")
                            .sheet(isPresented: settingsPresentation, onDismiss: {
                                // Nothing can change in read-only Settings, so
                                // nothing running is reloaded or recreated.
                                guard !settingsReadOnly else { return }
                                youtubeStatusGeneration = UUID()
                                areSystemMetricsAtTop = Settings.areSystemMetricsAtTop
                                // Overlay views remount using the applied URLs
                                // on Save, Cancel, and swipe-to-dismiss.
                                youtubeService = YouTubeService(diagnostics: YouTubeDiagnostics().forStatusMonitoring())
                                appState.isYouTubeSignedIn = youtubeService.isSignedIn
                                if youtubeService.isSignedIn {
                                    bootstrapYouTubeStatus()
                                } else {
                                    appState.youtubeStatus = nil
                                    appState.youtubeBroadcastId = nil
                                }
                            }) {
                                SettingsView(overlayManager: overlayManager, nearbyOverlay: nearbyOverlay,
                                             isReadOnly: settingsReadOnly)
                            }
                            .padding(.bottom, 10)
                            
                            Text(cameraZoom.label)
                                .font(.system(size: 17))
                                .fontWeight(.semibold)
                                .foregroundColor(cameraZoom.requiresUpscaling ? .yellow : .white)
                                .accessibilityLabel("Zoom")
                                .accessibilityValue(cameraZoom.label + (cameraZoom.requiresUpscaling ? ", digital upscaling" : ""))
                            
                            Spacer()
                            
                            // Computed property to determine the color based on streamHealth
                            var streamHealthColor: Color {
                                switch appState.streamHealth {
                                case .silenced:
                                    return .white.opacity(0.5)
                                case .awaiting:
                                    return .white
                                case .unusable:
                                    return .red
                                case .degraded:
                                    return .yellow
                                case .pristine:
                                    return .green
                                }
                            }
                            
                            if appState.isYouTubeSignedIn,
                               let ytStatus = appState.youtubeStatus {
                                var ytColor: Color {
                                    if appState.streamSessionState == .stopping, ytStatus != "complete" {
                                        return .orange
                                    }
                                    switch ytStatus {
                                    case "live", "liveStarting": return .red
                                    case "testing", "testStarting": return .orange
                                    case "ready": return .green
                                    default: return .gray
                                    }
                                }
                                Button {
                                    Task {
                                        await refreshYouTubeStatusFromIcon()
                                    }
                                } label: {
                                    Image(systemName: "play.rectangle.fill")
                                        .symbolRenderingMode(.monochrome)
                                        .foregroundStyle(ytColor)
                                        .font(.system(size: 27, weight: .semibold))
                                    .frame(width: 44, height: 44)
                                    .opacity(isYouTubeRefreshCoolingDown ? 0.6 : 1)
                                }
                                .buttonStyle(.plain)
                                .disabled(appState.streamSessionState.isTransitioning || isYouTubeRefreshCoolingDown)
                                .padding(.bottom, 10)
                                .accessibilityLabel("YouTube status")
                                .accessibilityValue(YouTubeBroadcast.label(for: ytStatus))
                                .accessibilityHint("Refreshes YouTube broadcast status")
                            }

                            Image(systemName: "dot.radiowaves.right")
                                .rotationEffect(.degrees(-90)) // Rotate the symbol by 90 degrees
                                .foregroundColor(streamHealthColor)
                                .font(.system(size: 25)) // Adjust the size as needed
                                .padding(.bottom, 10)
                                .accessibilityLabel("Stream health")
                                .accessibilityValue(appState.streamHealth.statusDescription)
                            
                            Button(action: {
                                switch appState.streamSessionState {
                                case .preparing, .live:
                                    Task {
                                        do {
                                            let result = try await Streamer.shared.endStream()
                                            if result.outcome == .stopped {
                                                LOG("Stopped streaming engine", level: .info)
                                            }
                                        } catch {
                                            fade(error.localizedDescription)
                                            LOG("Could not stop streaming engine: \(error.localizedDescription)", level: .error)
                                        }
                                    }
                                case .idle, .failed:
                                    requestStart()
                                case .stopping:
                                    break
                                }
                            }) {
                                Image(systemName: appState.isStreamSessionRunning ? "record.circle.fill" : "record.circle")
                                    .font(.system(size: 24))
                                    .foregroundColor(
                                        appState.isStreamActive ? .red :
                                        appState.streamSessionState == .preparing ? .blue :
                                        appState.streamSessionState == .stopping ? .orange :
                                        .white
                                    )
                                    .frame(width: 50, height: 50)
                            }
                            .disabled(appState.streamSessionState == .stopping || appState.streamKeySetup.isActive)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(25)
                            .confirmationDialog(
                                "Stream key",
                                isPresented: Binding(
                                    get: { pendingKeyConflict != nil },
                                    set: { if !$0 { pendingKeyConflict = nil } }
                                ),
                                titleVisibility: .hidden,
                                presenting: pendingKeyConflict
                            ) { conflict in
                                Button(conflict.kind == .plannedNeedsOwnKey ? "Give it its own key" : "Move it") {
                                    resolveKeyConflict(conflict)
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: { conflict in
                                Text(conflict.prompt)
                            }
                            .accessibilityLabel(appState.isStreamSessionRunning ? "Stop stream" : "Start stream")
                            .accessibilityValue(appState.streamSessionState.statusDescription)
                            .accessibilityHint(appState.isStreamSessionRunning ? "Finalizes recording and YouTube uploads" : "Starts the selected streaming and recording outputs")
                        }
                        .padding()
                    }
                    .opacity(1 - splashOpacity) // Invert opacity of the splash screen
                    .disabled(showSplashScreen)
                }
                .frame(width: width, height: height)
                .overlay(alignment: .top) {
                    // Hang the stats below the content area, in the empty band.
                    if isWidthLimited, !appState.isBatterySavingOn, !showSettings {
                        systemMetrics
                            .padding(.top, height + 8)
                    }
                }
                .overlay(alignment: .trailing) {
                    if isWidthLimited {
                        sliderColumn(height: height)
                            // Clear the controls column (50 wide plus padding).
                            .padding(.trailing, 82)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if appState.isStreamActive && appState.activitySession?.highlightsEnabled == true {
                        Button {
                            guard let id = appState.activitySession?.id else { return }
                            Task {
                                do { try await HighlightRequestBridge.request(sessionID: id) }
                                catch { fade(error.localizedDescription) }
                            }
                        } label: {
                            Image(systemName: "bolt.badge.clock")
                                .font(.system(size: 20))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                        }
                        .background(.black.opacity(0.5), in: Circle())
                        .disabled(showSplashScreen || !appState.highlightsAvailable || appState.highlightStatus == .saving)
                        .opacity((appState.highlightsAvailable ? 1 : 0.4) * (1 - splashOpacity))
                        .accessibilityLabel("Save highlight")
                        .accessibilityHint("Saves about 10 seconds before and 5 seconds after this moment on the iPhone")
                        .padding(24)
                    }
                }
                
                // Vertical Small Button Column
                VStack {
                    
                    SmallButton(imageName: appState.isBatterySavingOn ? "sunrise.fill" : "sunset",
                                foregroundColor: appState.isBatterySavingOn ? .yellow : .white) {
                        showBatterySavingConfirmation = true
                    }
                                .confirmationDialog("Change Battery Saving Mode?", isPresented: $showBatterySavingConfirmation) {
                                    Button(appState.isBatterySavingOn ? "Turn Off" : "Turn On") {
                                        Task {
                                            await Streamer.shared.toggleBatterySaving()
                                        }
                                    }
                                    Button("Cancel", role: .cancel) {} // Do nothing
                                } message: {
                                    Text(appState.isBatterySavingOn ? "Restore the preview, controls, and previous screen brightness." : "Show essential status on a dim, black screen. Streaming, recording, and overlay updates continue at full quality.")
                                }
                    
                    SmallButton(imageName: appState.isStreamSessionRunning ? "camera.fill" : "camera",
                                foregroundColor: appState.isStreamSessionRunning || showCameraPicker ? .yellow : .white) {
                        if !appState.isStreamSessionRunning {
                            showCameraPicker.toggle()
                            if showCameraPicker {
                                showStabilizationPicker = false
                                showStylingPicker = false
                            }
                        }
                    }
                    
                    SmallButton(imageName: appState.isStabilizationOn ? "hand.raised.fill" : "hand.raised.slash",
                                foregroundColor: showStabilizationPicker ? .yellow : .white) {
                        if showStabilizationPicker {
                            // Closing a UI menu must not wait for capture or
                            // encoder recovery to release the pipeline actor.
                            showStabilizationPicker = false
                        } else {
                            showStabilizationPicker = true
                            showCameraPicker = false
                            showStylingPicker = false
                            Task { stabilizations = await CaptureDirector.shared.getStabilizations() }
                        }
                    }
                    
                    SmallButton(imageName: appState.activeMonitor == .output ? "square.and.line.vertical.and.square.filled" : "square.filled.and.line.vertical.and.square",
                                foregroundColor: appState.activeMonitor == .output ? .yellow : .white) {
                        appState.activeMonitor = switch appState.activeMonitor {
                        case .output: .camera
                        case .camera: .output
                        }
                        fade("Switching to \(appState.activeMonitor) monitor")
                    }
                    .accessibilityValue(appState.activeMonitor == .output ? "Output" : "Input")
                    .accessibilityHint("Tap to switch input and output.")
                    
                    SmallButton(imageName: "camera.filters",
                                foregroundColor: stylingUnlocked ? (showStylingPicker ? .yellow : .white) : .red) {
                        guard stylingUnlocked else {
                            fade("Unlock styles, effects and Apple Log in Settings")
                            return
                        }
                        showStylingPicker.toggle()
                        if showStylingPicker {
                            showCameraPicker = false
                            showStabilizationPicker = false
                        }
                    }
                    
                    SmallButton(imageName: appState.isFocusLocked ? "viewfinder.circle.fill" : "viewfinder.circle",
                                foregroundColor: appState.isFocusLocked ? .yellow : .white) {
                        appState.isFocusLocked.toggle()
                        if appState.isFocusLocked {
                            fade("Focus locked: tap to set focus")
                            Task {
                                await CaptureDirector.shared.lockFocus()
                            }
                        }
                        else {
                            fade("Focus unlocked: autofocusing")
                            Task {
                                await CaptureDirector.shared.autoFocus()
                            }
                        }
                    }
                    .disabled(!focusCapabilities.canLock)
                    
                    SmallButton(imageName: appState.isExposureLocked ? "sun.max.fill" : "sun.max",
                                foregroundColor: appState.isExposureLocked ? .yellow : .white) {
                        appState.isExposureLocked.toggle()
                        if appState.isExposureLocked {
                            fade("Exposure locked: tap to set exposure")
                            Task {
                                await CaptureDirector.shared.lockExposure()
                            }
                        }
                        else {
                            fade("Exposure unlocked: automatic exposure")
                            Task {
                                await CaptureDirector.shared.autoExposure()
                            }
                        }
                    }
                    
                    SmallButton(imageName: appState.isWhiteBalanceLocked ? "lightbulb.fill" : "lightbulb",
                                foregroundColor: appState.isWhiteBalanceLocked ? .yellow : .white) {
                        appState.isWhiteBalanceLocked.toggle()
                        if appState.isWhiteBalanceLocked {
                            fade("White balance locked at current value")
                            Task {
                                await CaptureDirector.shared.lockWhiteBalance()
                            }
                        }
                        else {
                            fade("Automatically adjusted white balance")
                            Task {
                                await CaptureDirector.shared.autoWhiteBalance()
                            }
                        }
                    }
                    
                    SmallButton(imageName: appState.areOverlaysHidden ? "rectangle.on.rectangle" : "rectangle.on.rectangle.fill",
                                foregroundColor: appState.areOverlaysHidden ? .yellow : .white) {
                        appState.areOverlaysHidden.toggle()
                        fade(appState.areOverlaysHidden ? "Overlays are now hidden" : "Overlays are now visible")
                        Settings.hideOverlays = appState.areOverlaysHidden
                        OverlayBundler.shared.refreshCombinedImage()
                    }
                    .contextMenu {
                        Button("Nearby Overlay", systemImage: "antenna.radiowaves.left.and.right") {
                            showNearbyOverlay = true
                        }
                    }

                    SmallButton(imageName: "text.quote",
                                foregroundColor: showJournal ? .yellow : Journal.publisher.hasErrors ? .red : .white) {
                        showJournal.toggle()
                    }
                }
                .frame(width: 30) // Width based on button size and padding
                .padding(.leading, 10)
                .padding(.trailing, isWidthLimited ? 10 : 0)
                .opacity(1 - splashOpacity) // Invert opacity of the splash screen
                .disabled(showSplashScreen)

                if !isWidthLimited {
                    sliderColumn(height: geometry.size.height)
                }
            }
            // On squarer screens the content area is shorter than the screen
            // (and than the button column), so center it vertically.
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        // Keep the overlay web views mounted underneath this opaque screen:
        // removing or hiding them can suspend pages needed by the broadcast.
        .allowsHitTesting(!appState.isBatterySavingOn)
        .accessibilityHidden(appState.isBatterySavingOn)
        .overlay {
            if appState.isBatterySavingOn {
                BatterySavingView(
                    onRestore: {
                        Task { await Streamer.shared.toggleBatterySaving() }
                    },
                    onBandwidthWarning: { fade("Bandwidth too low for selected quality") },
                    message: setupMessage ?? fadeMessage
                )
            }
        }
        .onCameraCaptureEvent { event in
            if event.phase == .ended, isCameraReady, !showSettings {
                Task { await Streamer.shared.toggleBatterySaving() }
            }
        }
        // Where the system places a vertical bar (iPhone Duo), keep the controls
        // inside the safe area so the status bar and Command Center don't cover
        // them, and let a black backdrop fill the screen behind them. Only the
        // content area extends under a leading bar; the button column stays clear.
        .background {
            if verticalBarEdge != nil {
                Color.black.ignoresSafeArea()
            }
        }
        .ignoresSafeArea(edges: verticalBarEdge == nil ? .all : verticalBarEdge == .leading ? .leading : [])
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showNearbyOverlay) {
            NearbyOverlayPanel(receiver: nearbyOverlay)
        }
        .task(id: canPrepareCamera) {
            if showSettings {
                await Streamer.shared.suspendPreviewForSettings()
                return
            }
            // Unlock first passes through .inactive, where camera access may
            // still be unavailable. Wait for .active before resuming capture.
            guard canPrepareCamera, !isCameraReady else { return }
            await prepareCamera()
        }
        .task(id: StreamActivityRunKey(sessionID: appState.activitySession?.id, preferences: appState.activityPreferences)) {
            guard !isUITesting else { return }
            let preferences = appState.activityPreferences
            await streamActivityCoordinator.run(preferences: preferences, read: {
                appState.activitySnapshot(preferences: preferences)
            }, fetchViewers: youtubeService.fetchConcurrentViewers, bitrate: {
                await EncodedOutputRouter.shared.metrics().videoBitrate
            })
        }
        .task(id: youtubeHealthPollingTarget) {
            guard let target = youtubeHealthPollingTarget else { return }
            await appState.youtubeHealth.run(target: target, fetch: youtubeService.fetchIngestHealth) {
                fade($0)
            }
        }
        .task(id: appState.cameraMonitorId) {
            guard isCameraReady, !isUITesting, !appState.soonGoingToBackground, !showSettings else { return }
            await updateCameraProperties()
        }
        .task(id: needsNativeHDR) {
            guard needsNativeHDR, !isUITesting else { return }
            do {
                try await Streamer.shared.restoreNativeHDRIfIdle()
            } catch {
                appState.activeAlert = error.localizedDescription
            }
        }
        .onChange(of: stylingUnlocked) { _, unlocked in
            if !unlocked { showStylingPicker = false }
        }
        .onDisappear {
            fadeTask?.cancel()
            appState.streamKeySetup.cancel()
        }
        .onChange(of: appState.soonGoingToBackground) { _, background in
            if background { appState.streamKeySetup.cancel() }
        }
        .onChange(of: overlayManager.overlays) {
            // Reordering existing views does not take a new WebKit snapshot.
            Task { await OverlayBundler.shared.combineOverlayImages() }
        }
        .onChange(of: showSettings) { _, isPresented in
            // Save can rebuild the camera graph. Refresh it when Settings
            // closes, while transient inactive states retain the ready graph.
            UIApplication.shared.isIdleTimerDisabled = scenePhase == .active && !isPresented
            if isPresented {
                isCameraReady = false
                CameraMonitorView.setPreviewEnabled(false)
                OutputMonitorView.stop()
                youtubeStatusGeneration = UUID()
                youtubePollingTask?.cancel()
                youtubePollingTask = nil
                fadeTask?.cancel()
                fadeMessage = nil
            }
        }
        .onChange(of: appState.isBatterySavingOn) { oldValue, newValue in
            appState.isAudioLevelRunning = !appState.isBatterySavingOn
            CameraMonitorView.setPreviewEnabled(!newValue && appState.activeMonitor == .camera
                && !appState.soonGoingToBackground && !showSettings)
            fadeTask?.cancel()
            fadeMessage = nil
            if newValue {
                OutputMonitorView.stop()
                showJournal = false
                showCameraPicker = false
                showStabilizationPicker = false
                showStylingPicker = false
                showFocusAndExposureArea = false
                appState.lastKnownBrightness = UIScreen.main.brightness
                UIScreen.main.brightness = min(appState.lastKnownBrightness, BATTERY_SAVING_BRIGHTNESS)
            }
            else {
                UIScreen.main.brightness = appState.lastKnownBrightness
            }
            Task { await Streamer.shared.setMonitor(appState.activeMonitor) }
            LOG("Battery saving is \(appState.isBatterySavingOn ? "on" : "off")", level: .debug)
        }
        .onChange(of: appState.justCameFromBackground) { oldValue, newValue in
            if newValue && appState.hadToStopStreaming {
                appState.activeAlert = "The stream was stopped because Tubeist entered the background."
                appState.hadToStopStreaming = false
            }
        }
        .onChange(of: appState.soonGoingToBackground) { _, isBackgrounded in
            if isBackgrounded {
                isCameraReady = false
                youtubeStatusGeneration = UUID()
                youtubePollingTask?.cancel()
                youtubePollingTask = nil
            } else if appState.isStreamActive {
                startYouTubePolling()
            } else if appState.youtubeBroadcastId != nil {
                stopYouTubePolling()
            }
        }
        .onChange(of: appState.activeMonitor) { _, newMonitor in
            Task {
                await Streamer.shared.setMonitor(newMonitor)
            }
        }
        .onChange(of: appState.streamSessionState) { _, state in
            youtubeStatusGeneration = UUID()
            if state == .stopping, Settings.stream {
                fade("Finishing YouTube stream…")
            }
            if state.isLive {
                startYouTubePolling()
            }
            else {
                stopYouTubePolling()
            }
        }
        .onChange(of: appState.highlightStatus) { _, status in
            guard let status else { return }
            fade(status == .failed ? appState.highlightFailureMessage ?? status.label : status.label)
        }
        .onAppear {
            if isUITesting, CommandLine.arguments.contains("-highlight-layout-test") {
                // Install the layout fixture after SwiftUI owns its State,
                // independently of simulator foreground/camera startup timing.
                appState.setStreamSessionState(.preparing)
                appState.activitySession?.highlightsEnabled = CommandLine.arguments.contains("-show-test-highlight")
                appState.setStreamSessionState(.live)
                appState.highlightsAvailable = true
                activeHDRMode = Settings.hdrCaptureMode
                isCameraReady = true
                showSplashScreen = false
                splashOpacity = 0
            }
            guard !isUITesting else { return }
            selectedStabilization = Settings.cameraStabilization ?? "Off"
            bootstrapYouTubeStatus()
            appState.isYouTubeSignedIn = youtubeService.isSignedIn
            if appState.isStreamActive {
                startYouTubePolling()
            }
        }
        .onDisappear {
            youtubePollingTask?.cancel()
            youtubeStatusGeneration = UUID()
        }
        .alert(
            "Tubeist",
            isPresented: Binding(
                get: { appState.activeAlert != nil },
                set: { if !$0 { appState.activeAlert = nil } }
            )
        ) {
            Button("OK") { appState.activeAlert = nil }
        } message: {
            Text(appState.activeAlert ?? "")
        }
    }
    
    func loadOverlaysFromStorage() -> [OverlaySetting] {
        guard let overlaysData = Settings.overlaysData,
              let decodedOverlays = try? JSONDecoder().decode([OverlaySetting].self, from: overlaysData) else {
            return []
        }
        return decodedOverlays
    }
}

// Helper View for Small Buttons
struct SmallButton: View {
    let imageName: String
    let action: () -> Void
    let foregroundColor: Color?  // New optional parameter
    
    // Initialize with an optional color parameter that defaults to nil
    init(imageName: String, foregroundColor: Color? = nil, action: @escaping () -> Void) {
        self.imageName = imageName
        self.foregroundColor = foregroundColor
        self.action = action
    }
    
    var body: some View {
        Button(action: action) {
            Image(systemName: imageName)
                .font(.system(size: 20))
                .foregroundColor(foregroundColor ?? .white)  // Use provided color or default to white
                .frame(width: 30, height: 30)
        }
        .background(Color.black)
        .contentShape(Rectangle())
        .accessibilityLabel(accessibilityName)
        .accessibilityHint("Activates \(accessibilityName.lowercased()) controls")
    }

    private var accessibilityName: String {
        switch imageName {
        case "sunrise.fill", "sunset": "Battery saving"
        case "camera.fill", "camera": "Camera selection"
        case "hand.raised.fill", "hand.raised.slash": "Video stabilization"
        case "square.and.line.vertical.and.square.filled", "square.filled.and.line.vertical.and.square": "Monitor selection"
        case "camera.filters": "Style and effects"
        case "viewfinder.circle.fill", "viewfinder.circle": "Focus lock"
        case "sun.max.fill", "sun.max": "Exposure lock"
        case "lightbulb.fill", "lightbulb": "White balance lock"
        case "rectangle.on.rectangle", "rectangle.on.rectangle.fill": "Overlays"
        case "text.quote": "Journal"
        default: "Control"
        }
    }
}

struct FocusExposureIndicator: View {
    let position: CGPoint
    let isExposureLocked: Bool
    let isFocusLocked: Bool
    
    @State private var scale: CGFloat = 1.2
    @State private var opacity: Double = 1.0
    
    var body: some View {
        ZStack {
            // Corner elements
            ForEach(0..<4) { index in
                Path { path in
                    let isTop = index < 2
                    let isLeft = index % 2 == 0
                    let x = isLeft ? 0 : 80
                    let y = isTop ? 0 : 80
                    
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(
                        x: x + (isLeft ? 20 : -20),
                        y: y
                    ))
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(
                        x: x,
                        y: y + (isTop ? 20 : -20)
                    ))
                }
                .stroke(Color.yellow, lineWidth: 2)
            }
            
            // Center crosshair
            Circle()
                .fill(Color.yellow)
                .frame(width: 4, height: 4)
            
            // Labels
            if isExposureLocked {
                Text("EXPSR")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.3))
                    .foregroundColor(.white)
                    .cornerRadius(4)
                    .offset(y: -54)
            }
            
            if isFocusLocked {
                Text("FOCUS")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.3))
                    .foregroundColor(.white)
                    .cornerRadius(4)
                    .offset(y: 54)
            }
        }
        .frame(width: 80, height: 80)
        .position(position)
        .scaleEffect(scale)
        .opacity(opacity)
        .onAppear {
            withAnimation(.spring(response: 0.3)) {
                scale = 1.0
            }
        }
        .onDisappear {
            withAnimation(.easeOut.delay(1.5)) {
                opacity = 0
            }
        }
    }
}

struct CameraControlSlider: View {
    @Binding var value: Float
    var range: ClosedRange<Double>
    var step: Double
    var format: String?
    
    var body: some View {
        VStack(spacing: 0) {
            if format != nil {
                HStack {
                    Text("\(String(format: format!, value))")
                        .font(.system(size: 10)).monospacedDigit()
                        .foregroundColor(.yellow)
                    Spacer()
                }
            }
            
            GeometryReader { geometry in
                let stepSize = geometry.size.height / Double(range.upperBound - range.lowerBound)
                let zero = geometry.size.height * (range.upperBound / (range.upperBound - range.lowerBound))
                
                ZStack(alignment: .leading) { // Align ZStack to the leading edge
                    Image(systemName: "arrowtriangle.left.fill")
                        .font(.system(size: 16))
                        .fontWeight(.bold)
                        .foregroundColor(.yellow)
                        .offset(x: 15, y: zero - CGFloat(value) * stepSize - 0.5)
                        .padding(2)
                    
                    // Scale Markers
                    ForEach(Array(stride(from: range.lowerBound, through: range.upperBound, by: step)), id: \.self) { position in
                        let atValue = Int((position * 100).rounded()) == Int((value * 100).rounded())
                        let width: CGFloat = {
                            switch Int((position * 100).rounded()) % 100 {
                            case 0:
                                return 8
                            case -50, 50:
                                return 5
                            default:
                                return 2
                            }
                        }()
                        HStack {
                            Rectangle()
                                .fill(atValue ? Color.yellow : Color.gray)
                                .frame(width: atValue ? 5 : width, height: atValue ? 2 : 1)
                        }
                        .offset(y: zero - CGFloat(position) * stepSize)
                    }
                }
                .frame(alignment: .leading) // Ensure the ZStack takes full width and aligns content to leading
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let y = gesture.location.y
                            let draggedValue = range.upperBound - (y / geometry.size.height) * (range.upperBound - range.lowerBound)
                            let roundedDraggedValue = (draggedValue / step).rounded() * step
                            value = Float(min(range.upperBound, max(range.lowerBound, roundedDraggedValue)))
                        }
                )
            }
        }
    }
}

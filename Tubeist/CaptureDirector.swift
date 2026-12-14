//
//  CaptureDirector.swift
//  Tubeist
//
//  Created by Lars Rönnbäck on 2024-12-04.
//

// @preconcurrency needed to suppress errors about non-Sendable instances
@preconcurrency import AVFoundation
import SwiftUI
import AVKit

#if canImport(AVFoundation)
extension AVCaptureAudioChannel: @retroactive @unchecked Sendable {}
#endif

/// Measure the synchronous AVFoundation call, including time waiting for a device lock.
func measureCaptureConfiguration<Result>(_ operation: String, _ body: () throws -> Result) rethrows -> Result {
    let started = ProcessInfo.processInfo.systemUptime
    defer {
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let slow = elapsed >= 0.1
        if slow || Settings.journalDebug {
            let duration = String(format: "%.1f ms", elapsed * 1_000)
            LOG("Capture configuration: \(operation) took \(duration)", level: slow ? .warning : .debug)
        }
    }
    return try body()
}

enum CaptureSetupError: LocalizedError, Equatable {
    case cameraPermissionDenied
    case microphonePermissionDenied
    case controlInProgress
    case noCamera
    case noMicrophone
    case videoDeviceUnavailable
    case formatUnavailable
    case cannotAddVideoInput
    case cannotAddVideoOutput
    case cannotAddAudioInput
    case cannotAddAudioOutput
    case videoOutputUnavailable
    case audioOutputUnavailable
    case configuration(String)
    case audioSession(String)
    case sessionDidNotStart

    var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied: "Allow Camera access in iPhone Settings to use Tubeist"
        case .microphonePermissionDenied: "Allow Microphone access in iPhone Settings to use Tubeist"
        case .controlInProgress: "Camera configuration is already in progress"
        case .noCamera: "No compatible camera is available"
        case .noMicrophone: "No compatible microphone is available"
        case .videoDeviceUnavailable: "The selected camera is unavailable"
        case .formatUnavailable: "The selected camera does not support the requested HDR format"
        case .cannotAddVideoInput: "The camera input cannot be added to the capture session"
        case .cannotAddVideoOutput: "The video output cannot be added to the capture session"
        case .cannotAddAudioInput: "The microphone input cannot be added to the capture session"
        case .cannotAddAudioOutput: "The audio output cannot be added to the capture session"
        case .videoOutputUnavailable: "The video output is not configured"
        case .audioOutputUnavailable: "The audio output is not configured"
        case .configuration(let message): "Camera configuration failed: \(message)"
        case .audioSession(let message): "Microphone session configuration failed: \(message)"
        case .sessionDidNotStart: "The camera session did not start"
        }
    }
}

@PipelineActor
private class DeviceActor {
    // video device
    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private(set) var hdrCaptureMode: HDRCaptureMode = .native
    private var frameRate = DEFAULT_FRAMERATE
    private var zoomObservations: [NSKeyValueObservation] = []
    private var zoomReferenceScale: Double?
    private var zoomRevision: UInt64 = 0
    private var resolution = Resolution(DEFAULT_CAPTURE_WIDTH, DEFAULT_CAPTURE_HEIGHT)
    // audio device
    private var audioDevice: AVCaptureDevice?
    private var audioInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?
    // UI bindings
    private var zoom: Binding<CameraZoomState>?
    private var exposureBias: Binding<Float>?
    private var style: Binding<String>?
    private var effect: Binding<String>?
    // capabilties
    private var cameras: [String: String]
    private var stabilizations: [String: AVCaptureVideoStabilizationMode] = [:]
    // states
    private var isOutputting: Bool = false
    
    func setOutputting(_ isOutputting: Bool) {
        self.isOutputting = isOutputting
    }
    func getOutputting() -> Bool {
        return self.isOutputting
    }

    init() {
        cameras = Self.discoverCameras()
        LOG("Cameras: \(cameras.keys.sorted())", level: .info)
    }

    func getStabilizations() -> [String] {
        return Array(stabilizations.keys)
    }
    func getStabilizationMode(_ stabilization: String) -> AVCaptureVideoStabilizationMode? {
        stabilizations[stabilization]
    }
    func getCameras() -> [String] {
        refreshDevices()
        return Array(cameras.keys)
    }
    func getCameraID(_ camera: String) -> String? {
        cameras[camera]
    }
    func getCameraName(_ cameraID: String) -> String? {
        cameras.first { $0.value == cameraID }?.key
    }
    func getFirstCameraName() -> String? {
        cameras.keys.first
    }
    func getFirstCameraID() -> String? {
        return cameras.values.first
    }

    func frameRateLookup(for camera: String) -> [Resolution: Double] {
        guard let cameraID = cameras[camera], let device = AVCaptureDevice(uniqueID: cameraID) else {
            return [:]
        }
        var lookup: [Resolution: Double] = [:]
        for format in device.formats where format.isVideoHDRSupported {
            let dimensions = format.formatDescription.dimensions
            guard dimensions.width * 9 == dimensions.height * 16 else { continue }
            let resolution = Resolution(Int(dimensions.width), Int(dimensions.height))
            for range in format.videoSupportedFrameRateRanges where range.maxFrameRate > lookup[resolution] ?? 0 {
                lookup[resolution] = range.maxFrameRate
            }
        }
        return lookup
    }

    private func refreshDevices() {
        // Setup and the device pickers both refresh discovery. Only report an
        // inventory change, comparing device IDs as well as display names.
        let discoveredCameras = Self.discoverCameras()
        if cameras != discoveredCameras {
            cameras = discoveredCameras
            LOG("Cameras: \(cameras.keys.sorted())", level: .info)
        }
    }

    private static func discoverCameras() -> [String: String] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInTelephotoCamera, .builtInTripleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        return devicesByDisplayName(discovery.devices)
    }

    private static func devicesByDisplayName(_ devices: [AVCaptureDevice]) -> [String: String] {
        var result: [String: String] = [:]
        for device in devices {
            var displayName = device.localizedName
            if result[displayName] != nil {
                displayName += " (\(device.uniqueID.suffix(6)))"
            }
            result[displayName] = device.uniqueID
        }
        return result
    }
        
    func findSupportedStabilizationModes() {
        guard let format = videoDevice?.activeFormat else { return }
        var supportedModes: [String: AVCaptureVideoStabilizationMode] = [:]
        
        if format.isVideoStabilizationModeSupported(.off) {
            supportedModes["Off"] = .off
        }
        if format.isVideoStabilizationModeSupported(.standard) {
            supportedModes["Standard"] = .standard
        }
        if format.isVideoStabilizationModeSupported(.cinematic) {
            supportedModes["Cinematic"] = .cinematic
        }
        if format.isVideoStabilizationModeSupported(.cinematicExtended) {
            supportedModes["Cinematic Extended"] = .cinematicExtended
        }
        if format.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) {
            supportedModes["Cinematic Extended Enhanced"] = .cinematicExtendedEnhanced
        }
        if format.isVideoStabilizationModeSupported(.previewOptimized) {
            supportedModes["Preview Optimized"] = .previewOptimized
        }
        if #available(iOS 26.0, *) {
            if format.isVideoStabilizationModeSupported(.lowLatency) {
                supportedModes["Low Latency"] = .lowLatency
            }
        }
        if format.isVideoStabilizationModeSupported(.auto) {
            supportedModes["Auto"] = .auto
        }
        stabilizations = supportedModes
    }
    
    func setup(cameraDevice videoDevice: AVCaptureDevice, microphoneDevice: AVCaptureDevice, session: AVCaptureSession) throws {
        // Fetch frame rate from settings
        self.frameRate = Settings.selectedPreset.frameRate

        let requested = Settings.hdrCaptureMode
        guard let (format, mode) = videoDevice.captureFormat(for: requested, frameRate: frameRate) else {
            throw CaptureSetupError.formatUnavailable
        }

        do {
            let videoInput = try measureCaptureConfiguration("Create camera input") {
                try AVCaptureDeviceInput(device: videoDevice)
            }
            let videoOutput = AVCaptureVideoDataOutput()
            let audioInput = try measureCaptureConfiguration("Create microphone input") {
                try AVCaptureDeviceInput(device: microphoneDevice)
            }
            let audioOutput = AVCaptureAudioDataOutput()

            videoOutput.alwaysDiscardsLateVideoFrames = true

            do {
                let audioSession = AVAudioSession.sharedInstance()
                try measureCaptureConfiguration("Set microphone category and mode") {
                    try audioSession.setCategory(
                        .playAndRecord,
                        mode: .videoRecording,
                        // HFP uses the same option bit as the older allowBluetooth
                        // name and works on all iOS versions supported by Tubeist.
                        options: [.mixWithOthers, .overrideMutedMicrophoneInterruption, .allowBluetoothHFP]
                    )
                }
                try measureCaptureConfiguration("Set preferred microphone sample rate") {
                    try audioSession.setPreferredSampleRate(AUDIO_SAMPLE_RATE)
                }
                try measureCaptureConfiguration("Activate microphone session") { try audioSession.setActive(true) }
            } catch {
                throw CaptureSetupError.audioSession(error.localizedDescription)
            }

            session.beginConfiguration()
            session.sessionPreset = .inputPriority
            session.automaticallyConfiguresCaptureDeviceForWideColor = false
            // Let capture choose a microphone data source and polar pattern
            // matching the camera. Establish our category/preferences above,
            // before capture applies its configuration. The AAC encoder uses
            // the actual PCM sample rate and resamples to its output rate.
            session.automaticallyConfiguresApplicationAudioSession = true
            session.configuresApplicationAudioSessionToMixWithOthers = true
            var addedInputs: [AVCaptureInput] = []
            var addedOutputs: [AVCaptureOutput] = []
            do {
                guard session.canAddInput(videoInput) else { throw CaptureSetupError.cannotAddVideoInput }
                session.addInput(videoInput)
                addedInputs.append(videoInput)
                guard session.canAddOutput(videoOutput) else { throw CaptureSetupError.cannotAddVideoOutput }
                session.addOutput(videoOutput)
                addedOutputs.append(videoOutput)
                guard session.canAddInput(audioInput) else { throw CaptureSetupError.cannotAddAudioInput }
                session.addInput(audioInput)
                addedInputs.append(audioInput)
                guard session.canAddOutput(audioOutput) else { throw CaptureSetupError.cannotAddAudioOutput }
                session.addOutput(audioOutput)
                addedOutputs.append(audioOutput)
                // This mode applies only to the built-in microphone; external
                // microphones keep their own channel configuration. Capture
                // stereo even for mono presets, which the AAC encoder downmixes.
                if audioInput.isMultichannelAudioModeSupported(.stereo) {
                    audioInput.multichannelAudioMode = .stereo
                    // Audio zoom defaults to enabled on supported devices/OS
                    // versions when multichannel capture has a video input.
                    // Rely on that default so older SDKs can build this path.
                }
                // Adding the video input resets both frame-duration limits. Apply the
                // format, HDR color space and cadence together on the attached device.
                try videoDevice.applyCaptureFormat(format, frameRate: frameRate, colorSpace: mode.colorSpace)
                session.commitTimedConfiguration()
            } catch {
                for output in addedOutputs { session.removeOutput(output) }
                for input in addedInputs { session.removeInput(input) }
                session.commitTimedConfiguration()
                throw error
            }

            // Restore the user's port preference after automatic configuration;
            // selecting the built-in port still leaves its direction to capture.
            AudioInputRouter.shared.activate()

            self.videoDevice = videoDevice
            self.videoInput = videoInput
            self.videoOutput = videoOutput
            hdrCaptureMode = mode
            if requested != mode {
                LOG("Apple Log unavailable for this camera and preset. Using Native HDR.", level: .warning)
            } else {
                LOG("HDR capture: \(mode.title)", level: .info)
            }
            self.audioDevice = microphoneDevice
            self.audioInput = audioInput
            self.audioOutput = audioOutput
            zoomReferenceScale = Self.referenceZoomScale(for: videoDevice)
            observeZoom(on: videoDevice)
            resolution = Resolution(
                Int(videoDevice.activeFormat.formatDescription.dimensions.width),
                Int(videoDevice.activeFormat.formatDescription.dimensions.height)
            )
            LOG("Found format:\n\(String(describing: format))", level: .debug)
            LOG("Devices set up successfully", level: .info)
        } catch let error as CaptureSetupError {
            throw error
        } catch {
            throw CaptureSetupError.configuration(error.localizedDescription)
        }
    }
    
    func bind(zoom: Binding<CameraZoomState>, exposureBias: Binding<Float>, style: Binding<String>, effect: Binding<String>) async {
        self.zoom = zoom
        self.exposureBias = exposureBias
        self.style = style
        self.effect = effect
        await publishZoomState()
    }
    
    func addCameraControls(session: AVCaptureSession) async {
        if session.supportsControls {
            // remove controls so they don't get added over and over
            session.controls.forEach({ session.removeControl($0) })
            
            guard let videoDevice else { return }
            // This system control sets videoZoomFactor itself. KVO below keeps
            // the label in sync; writing a display-scaled factor back here would
            // apply the multiplier a second time and change the user's framing.
            let zoomSlider = AVCaptureSystemZoomSlider(device: videoDevice)
            if session.canAddControl(zoomSlider) {
                LOG("Adding system zoom slider camera control", level: .debug)
                session.addControl(zoomSlider)
            }
            let exposureBiasSlider = AVCaptureSystemExposureBiasSlider(device: videoDevice) { exposureBias in
                Task {
                    await self.exposureBias?.wrappedValue = exposureBias
                }
            }
            if session.canAddControl(exposureBiasSlider) {
                LOG("Adding system exposure bias slider camera control", level: .debug)
                session.addControl(exposureBiasSlider)
            }
            
            // custom controls must be added in a nonisolated context
            if await Purchaser.shared.isProductPurchased("tubeist_lifetime_styling") {
                self.addCustomCameraControls(to: session)
            }
            
            Task { @PipelineActor in
                session.setControlsDelegate(CaptureDirector.shared, queue: CAMERA_CONTROL_QUEUE)
            }
        }
    }
    
    nonisolated func addCustomCameraControls(to session: AVCaptureSession) {
        // styles
        let stylePicker = AVCaptureIndexPicker(
            "Style",
            symbolName: "camera.filters",
            localizedIndexTitles: AVAILABLE_STYLES
        )
        stylePicker.setActionQueue(CAMERA_CONTROL_QUEUE) { index in
            let style = AVAILABLE_STYLES[index]
            Settings.style = style
            Task { @PipelineActor in
                self.style?.wrappedValue = style
                await FrameGrabber.shared.refreshStyle()
            }
        }
        if session.canAddControl(stylePicker) {
            LOG("Adding style picker camera control", level: .debug)
            session.addControl(stylePicker)
            // the picker is very picky on being accessed on its designated queue
            CAMERA_CONTROL_QUEUE.async {
                let selectedIndex = AVAILABLE_STYLES.firstIndex(of: Settings.style ?? NO_STYLE) ?? 0
                stylePicker.selectedIndex = selectedIndex
            }
        }
        // effects
        let effectPicker = AVCaptureIndexPicker(
            "Effect",
            symbolName: "circle.bottomrighthalf.pattern.checkered",
            localizedIndexTitles: AVAILABLE_EFFECTS
        )
        effectPicker.setActionQueue(CAMERA_CONTROL_QUEUE) { index in
            let effect = AVAILABLE_EFFECTS[index]
            Settings.effect = effect
            Task { @PipelineActor in
                self.effect?.wrappedValue = effect
                await FrameGrabber.shared.refreshEffect()
            }
        }
        if session.canAddControl(effectPicker) {
            LOG("Adding effect picker camera control", level: .debug)
            session.addControl(effectPicker)
            // the picker is very picky on being accessed on its designated queue
            CAMERA_CONTROL_QUEUE.async {
                let selectedIndex = AVAILABLE_EFFECTS.firstIndex(of: Settings.effect ?? NO_EFFECT) ?? 0
                effectPicker.selectedIndex = selectedIndex
            }
        }
    }
    
    func getCameraFrameRate() -> Double {
        return self.frameRate
    }
        
    func setCameraStabilization(to stabilization: AVCaptureVideoStabilizationMode) -> Bool {
        guard let videoOutput = videoOutput else {
            LOG("Cannot set stabilization on unconfigured video output", level: .warning)
            return false
        }
        // Find the video connection and enable stabilization
        if let connection = videoOutput.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                // Update the video stabilization mode on the connection.
                measureCaptureConfiguration("Set camera stabilization") {
                    connection.preferredVideoStabilizationMode = stabilization
                }
            } else {
                LOG("Video stabilization is not supported for this connection", level: .warning)
                return false
            }
        } else {
            LOG("Failed to get video connection", level: .error)
            return false
        }
        return true
    }

    func setZoomFactor(_ zoomFactor: Double, deviceID: String) {
        guard let device = videoDevice, device.uniqueID == deviceID,
              zoomFactor.isFinite else { return }
        do {
            try device.withTimedConfigurationLock("Set camera zoom") {
                device.videoZoomFactor = zoomState(for: device).clamped(zoomFactor)
            }
        } catch {
            LOG("Failed to set zoom factor: \(error)", level: .error)
        }
    }

    private static func referenceZoomScale(for device: AVCaptureDevice) -> Double? {
        let candidates = device.isVirtualDevice ? [device] : AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera],
            mediaType: .video, position: device.position
        ).devices.sorted { $0.constituentDevices.count > $1.constituentDevices.count }
        for reference in candidates {
            let lenses = reference.constituentDevices
            let factors = [1.0] + reference.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
            guard let wideIndex = lenses.firstIndex(where: { $0.deviceType == .builtInWideAngleCamera }) else { continue }
            let selectedIndex: Int
            if device.isVirtualDevice {
                selectedIndex = 0
            } else if let index = lenses.firstIndex(where: { $0.uniqueID == device.uniqueID }) {
                selectedIndex = index
            } else {
                continue
            }
            return CameraZoomState.lensScale(nativeFactors: factors, wideIndex: wideIndex, selectedIndex: selectedIndex)
        }
        return nil
    }

    private func zoomState(for device: AVCaptureDevice) -> CameraZoomState {
        let multiplier = CameraZoomState.displayScale(
            reported: device.displayVideoZoomFactorMultiplier, lensScale: zoomReferenceScale
        )
        let minimum = device.minAvailableVideoZoomFactor
        let maximum = max(minimum, min(device.maxAvailableVideoZoomFactor,
                                      device.activeFormat.videoMaxZoomFactor, ZOOM_LIMIT / multiplier))
        var lensBase = 1.0
        var format = device.activeFormat
        if device.isVirtualDevice, let active = device.activePrimaryConstituent,
           let index = device.constituentDevices.firstIndex(where: { $0.uniqueID == active.uniqueID }) {
            let factors = [1.0] + device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
            if factors.indices.contains(index) {
                lensBase = factors[index]
                format = active.activeFormat
            }
        }
        return CameraZoomState(
            revision: zoomRevision, deviceID: device.uniqueID, factor: device.videoZoomFactor,
            minimum: minimum, maximum: maximum, displayMultiplier: multiplier,
            activeLensBaseFactor: lensBase, upscaleThreshold: format.videoZoomFactorUpscaleThreshold,
            secondaryNativeFactors: format.secondaryNativeResolutionZoomFactors.map(Double.init)
        )
    }

    private func observeZoom(on device: AVCaptureDevice) {
        stopObservingZoom()
        let deviceID = device.uniqueID
        let update: @Sendable () -> Void = { [weak self] in
            Task { await self?.publishZoomState(deviceID: deviceID) }
        }
        // Observe only configuration changes, never poll on video frames.
        zoomObservations = [
            device.observe(\.videoZoomFactor) { _, _ in update() },
            device.observe(\.displayVideoZoomFactorMultiplier) { _, _ in update() },
            device.observe(\.minAvailableVideoZoomFactor) { _, _ in update() },
            device.observe(\.maxAvailableVideoZoomFactor) { _, _ in update() },
            device.observe(\.activeFormat) { _, _ in update() }
        ]
        if device.isVirtualDevice {
            zoomObservations.append(device.observe(\.activePrimaryConstituent) { _, _ in update() })
            for lens in device.constituentDevices {
                zoomObservations.append(lens.observe(\.activeFormat) { _, _ in update() })
            }
        }
        update()
    }

    func stopObservingZoom() { zoomObservations.removeAll() }

    private func publishZoomState(deviceID: String? = nil) async {
        guard let device = videoDevice, deviceID == nil || deviceID == device.uniqueID,
              let zoom else { return }
        zoomRevision &+= 1
        let state = zoomState(for: device)
        await MainActor.run {
            // Older callbacks must not overwrite the label after a camera switch.
            if state.revision > zoom.wrappedValue.revision { zoom.wrappedValue = state }
        }
    }

    var focusCapabilities: (canLock: Bool, canPositionLens: Bool) {
        guard let device = videoDevice else { return (false, false) }
        return (device.isFocusModeSupported(.locked), device.isLockingFocusWithCustomLensPositionSupported)
    }

    func setFocus(at point: CGPoint) {
        guard let device = videoDevice, device.isFocusPointOfInterestSupported,
              device.isFocusModeSupported(.autoFocus) else { return }
        
        do {
            try device.withTimedConfigurationLock("Set camera focus point") {
                device.focusPointOfInterest = point
                device.focusMode = .autoFocus
            }
        } catch {
            LOG("Focus configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func autoFocus() {
        guard let device = videoDevice else { return }
        let mode: AVCaptureDevice.FocusMode = device.isFocusModeSupported(.continuousAutoFocus) ? .continuousAutoFocus : .autoFocus
        guard device.isFocusModeSupported(mode) else { return }
        
        do {
            try device.withTimedConfigurationLock("Set camera autofocus") {
                device.focusMode = mode
            }
        } catch {
            LOG("Focus configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func lockFocus() {
        guard let device = videoDevice, device.isFocusModeSupported(.locked) else { return }
        
        do {
            try device.withTimedConfigurationLock("Lock camera focus") {
                device.focusMode = .locked
            }
        } catch {
            LOG("Focus configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func setLensPosition(to lensPosition: Float) {
        guard let device = videoDevice, device.isFocusModeSupported(.locked),
              device.isLockingFocusWithCustomLensPositionSupported, (0...1).contains(lensPosition) else { return }
        
        do {
            try device.withTimedConfigurationLock("Set camera lens position") {
                device.setFocusModeLocked(lensPosition: lensPosition)
            }
        } catch {
            LOG("Focus configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    
    func setExposure(at point: CGPoint) {
        guard let device = videoDevice else { return }
        
        do {
            try device.withTimedConfigurationLock("Set camera exposure point") {
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .autoExpose
                }
            }
        } catch {
            LOG("Exposure configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func autoExposure() {
        guard let device = videoDevice else { return }
        
        do {
            try device.withTimedConfigurationLock("Set camera autoexposure") {
                device.exposureMode = .continuousAutoExposure
            }
        } catch {
            LOG("Exposure configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func lockExposure() {
        guard let device = videoDevice else { return }
        
        do {
            try device.withTimedConfigurationLock("Lock camera exposure") {
                device.exposureMode = .locked
            }
        } catch {
            LOG("Exposure configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func setExposureBias(to bias: Float) {
        guard let device = videoDevice else { return }
        
        do {
            try device.withTimedConfigurationLock("Set camera exposure bias") {
                device.setExposureTargetBias(bias)
            }
        } catch {
            LOG("Exposure configuration error: \(error.localizedDescription)", level: .error)
        }
    }

    func lockWhiteBalance() {
        guard let device = videoDevice else { return }
        
        do {
            try device.withTimedConfigurationLock("Lock camera white balance") {
                device.whiteBalanceMode = .locked
            }
        } catch {
            LOG("White balance configuration error: \(error.localizedDescription)", level: .error)
        }
    }
    func autoWhiteBalance() {
        guard let device = videoDevice else { return }

        do {
            try device.withTimedConfigurationLock("Set camera auto white balance") {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } catch {
            LOG("White balance configuration error: \(error.localizedDescription)", level: .error)
        }
    }

    func startVideoOutput() async throws {
        guard let videoOutput = videoOutput else {
            throw CaptureSetupError.videoOutputUnavailable
        }
        try await FrameGrabber.shared.prepareHDR(hdrCaptureMode)
        videoOutput.setSampleBufferDelegate(FrameGrabber.shared, queue: PipelineActor.captureCallbackQueue)
        LOG("Starting video output", level: .debug)
    }
    
    func stopVideoOutput() {
        guard let videoOutput = videoOutput else {
            LOG("Cannot stop output, since video is unavailable", level: .warning)
            return
        }
        videoOutput.setSampleBufferDelegate(nil, queue: nil)
        LOG("Stopping video output", level: .debug)
    }
    func getResolution() -> Resolution? {
        resolution
    }

    func startAudioOutput() throws {
        guard let audioOutput = audioOutput else {
            throw CaptureSetupError.audioOutputUnavailable
        }
        if audioOutput.sampleBufferDelegate == nil {
            audioOutput.setSampleBufferDelegate(SoundGrabber.shared, queue: PipelineActor.captureCallbackQueue)
            LOG("Starting audio output", level: .debug)
        }
        else {
            LOG("Audio output already started", level: .debug)
        }
    }
    
    func stopAudioOutput() {
        guard let audioOutput = audioOutput else {
            LOG("Cannot stop output, since audio is unavailable", level: .warning)
            return
        }
        if audioOutput.sampleBufferDelegate != nil {
            audioOutput.setSampleBufferDelegate(nil, queue: nil)
            LOG("Stopping audio output", level: .debug)
        }
        else {
            LOG("Audio output already stopped", level: .debug)
        }
    }
    
    func getAudioChannels() -> [AVCaptureAudioChannel] {
        guard let audioOutput = audioOutput,
              let channels = audioOutput.connections.first?.audioChannels else {
            return []
        }
        return channels
    }

}

/// Separates capture configuration from the OS-owned running state, and allows
/// interruption/recovery to be tested without a physical camera.
protocol CaptureSessionDriving: Sendable {
    var isRunning: Bool { get async }
    var isInterrupted: Bool { get async }
    func configure() async throws
    func startRunning() async throws
    func stopRunning() async
    func detach() async
}

@PipelineActor
private final class CaptureSessionDriver: CaptureSessionDriving {
    private let session: AVCaptureSession

    init(session: AVCaptureSession) { self.session = session }
    var isRunning: Bool { session.isRunning }
    var isInterrupted: Bool { session.isInterrupted }
    func configure() async throws { try await CaptureDirector.shared.attachAll() }
    func startRunning() throws {
        try measureCaptureConfiguration("Activate microphone session") {
            try AVAudioSession.sharedInstance().setActive(true)
        }
        measureCaptureConfiguration("Start capture session") { session.startRunning() }
        AudioInputRouter.shared.activate()
    }
    func stopRunning() {
        AudioInputRouter.shared.suspend()
        measureCaptureConfiguration("Stop capture session") { session.stopRunning() }
        do {
            try measureCaptureConfiguration("Deactivate microphone session") {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        } catch {
            LOG("Could not release the audio session: \(error.localizedDescription)", level: .warning)
        }
    }
    func detach() async { await CaptureDirector.shared.detachAll() }
}

actor SessionController {
    private let commands = StreamCommandQueue()
    private let driver: any CaptureSessionDriving
    private var isConfigured = false
    private var hasStartRequest = false

    init(driver: any CaptureSessionDriving) {
        self.driver = driver
    }

    func startSessions() async throws {
        try await commands.run { [self] in try await start() }
    }

    private func start() async throws {
        guard await !driver.isRunning else { return }
        // AVCaptureSession preserves its start request through an interruption.
        // Calling stop/detach here would prevent the system from resuming it.
        if hasStartRequest, await driver.isInterrupted { return }
        do {
            // Locking the phone can stop capture without removing its inputs,
            // outputs, or sample delegates. Resume that same configuration.
            if !isConfigured {
                try await driver.configure()
                isConfigured = true
            }
            try await driver.startRunning()
            hasStartRequest = true
            // On foreground return the ended notification can precede the
            // running state. Give automatic resumption a short time to settle.
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while await !driver.isRunning {
                if await driver.isInterrupted { return }
                guard ContinuousClock.now < deadline else { throw CaptureSetupError.sessionDidNotStart }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            // The OS can interrupt between the checks and startRunning().
            // Preserve an already-configured graph in that race too.
            if isConfigured, await driver.isInterrupted { return }
            await driver.stopRunning()
            await driver.detach()
            isConfigured = false
            hasStartRequest = false
            throw error
        }
    }

    func stopSessions() async {
        try? await commands.run { [self] in await stop() }
    }

    func suspendSessions(if shouldSuspend: @escaping @Sendable () async -> Bool = { true }) async {
        try? await commands.run { [self] in
            guard await shouldSuspend() else { return }
            await suspend()
        }
    }

    private func suspend() async {
        // Release the hardware but retain its configuration for unlock.
        await driver.stopRunning()
        hasStartRequest = false
    }

    private func stop() async {
        // Explicitly stop even during an OS interruption, cancelling automatic
        // resumption before removing the configuration.
        await driver.stopRunning()
        // An interrupted/stopped session may still own all its inputs.
        await driver.detach()
        isConfigured = false
        hasStartRequest = false
    }

    func cycleSessions(suspendAfterStartIf shouldSuspend: @escaping @Sendable () async -> Bool = { false }) async throws {
        try await commands.run { [self] in
            await stop()
            try await start()
            if await shouldSuspend() { await suspend() }
        }
    }
}

extension CaptureDirector: AVCaptureSessionControlsDelegate {
    // minimal AVCaptureSessionControlsDelegate compliance
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) { return }
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) { return }
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) { return }
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) { return }
}

final class CaptureDirector: NSObject, Sendable {
    @PipelineActor public static let shared = CaptureDirector()
    @PipelineActor private static let session = AVCaptureSession()
    @PipelineActor private let deviceActor = DeviceActor()
    @PipelineActor private let sessionController = SessionController(driver: CaptureSessionDriver(session: CaptureDirector.session))
    private let eventMonitor = CaptureEventMonitor()

    func bind(zoom: Binding<CameraZoomState>, exposureBias: Binding<Float>, style: Binding<String>, effect: Binding<String>) async {
        await deviceActor.bind(zoom: zoom, exposureBias: exposureBias, style: style, effect: effect)
    }
    func getStabilizations() async -> [String] {
        return await deviceActor.getStabilizations()
    }
    func getCameras() async -> [String] {
        return await deviceActor.getCameras()
    }
    func selectCamera(named camera: String) async -> Bool {
        guard let cameraID = await deviceActor.getCameraID(camera) else { return false }
        Settings.selectedCamera = camera
        Settings.selectedCameraID = cameraID
        return true
    }
    func getSession() async -> AVCaptureSession {
        await CaptureDirector.session
    }
    func getSessionTime() async -> CMTime? {
        await CaptureDirector.session.synchronizationClock?.time
    }
    func detachAll() async {
        await deviceActor.stopObservingZoom()
        await CaptureDirector.session.beginConfiguration()
        for output in await CaptureDirector.session.outputs {
            await CaptureDirector.session.removeOutput(output)
        }
        for input in await CaptureDirector.session.inputs {
            await CaptureDirector.session.removeInput(input)
        }
        await CaptureDirector.session.commitTimedConfiguration()
    }
    func attachAll() async throws {
        // set up video and audio session
        _ = await deviceActor.getCameras()
        let camera = Settings.selectedCamera
        var resolvedCamera = camera
        var cameraID = Settings.selectedCameraID.flatMap { savedID in
            AVCaptureDevice(uniqueID: savedID) == nil ? nil : savedID
        }
        if let cameraID, let currentName = await deviceActor.getCameraName(cameraID) {
            resolvedCamera = currentName
        } else {
            cameraID = await deviceActor.getCameraID(camera)
        }
        if cameraID == nil {
            LOG("Cannot find designated camera \(camera), using first available camera", level: .warning)
            if await deviceActor.getCameraID(DEFAULT_CAMERA) != nil {
                resolvedCamera = DEFAULT_CAMERA
                cameraID = await deviceActor.getCameraID(DEFAULT_CAMERA)
            }
            else if let firstCamera = await deviceActor.getFirstCameraName() {
                resolvedCamera = firstCamera
                cameraID = await deviceActor.getCameraID(firstCamera)
            }
        }
        guard let cameraID, let cameraDevice = AVCaptureDevice(uniqueID: cameraID) else {
            throw CaptureSetupError.noCamera
        }
        if Settings.selectedCamera != resolvedCamera {
            Settings.selectedCamera = resolvedCamera
        }
        Settings.selectedCameraID = cameraID
        
        // The iOS capture device follows AVAudioSession's selected input route.
        // Its ID is not the UID of the built-in/USB microphone in our picker.
        guard let microphoneDevice = AVCaptureDevice.default(for: .audio) else {
            throw CaptureSetupError.noMicrophone
        }

        try await deviceActor.setup(
            cameraDevice: cameraDevice,
            microphoneDevice: microphoneDevice,
            session: CaptureDirector.session
        )
        await deviceActor.addCameraControls(session: CaptureDirector.session)
        await deviceActor.findSupportedStabilizationModes()
        let selectedStabilization = Settings.cameraStabilization ?? "Off"
        await setCameraStabilization(to: selectedStabilization)
    }
    func startSessions() async throws {
        try await CaptureAuthorization.ensureAccess()
        try Task.checkCancellation()
        await eventMonitor.startMonitoring(session: CaptureDirector.session)
        try await sessionController.startSessions()
    }
    func stopSessions() async {
        await sessionController.stopSessions()
    }
    func suspendSessionsInBackground() async {
        await sessionController.suspendSessions {
            await MainActor.run { UIApplication.shared.applicationState == .background }
        }
    }
    func suspendSessions() async {
        await sessionController.suspendSessions()
    }
    func cycleSessions(suspendAfterStartIf shouldSuspend: @escaping @Sendable () async -> Bool = { false }) async throws {
        try await CaptureAuthorization.ensureAccess()
        try Task.checkCancellation()
        await eventMonitor.startMonitoring(session: CaptureDirector.session)
        try await sessionController.cycleSessions(suspendAfterStartIf: shouldSuspend)
    }
    func startOutput() async throws {
        guard await CaptureDirector.session.isRunning else {
            throw CaptureSetupError.sessionDidNotStart
        }
        do {
            try await deviceActor.startAudioOutput() // start audio first, to ensure we get audio samples with the video
            try await deviceActor.startVideoOutput()
            await deviceActor.setOutputting(true)
        } catch {
            await deviceActor.stopVideoOutput()
            await deviceActor.stopAudioOutput()
            await deviceActor.setOutputting(false)
            throw error
        }
    }
    func stopOutput() async {
        _ = await beginOutputFinalization()
        await finishOutputFinalization()
    }
    /// Freezes the audio tail at the user's Stop action while leaving the
    /// delayed, stabilized video callback attached long enough to catch up.
    func beginOutputFinalization() async -> CMTime? {
        let stopTimestamp = await CaptureDirector.session.synchronizationClock?.time
        await deviceActor.setOutputting(false)
        await deviceActor.stopAudioOutput()
        return stopTimestamp
    }
    func finishOutputFinalization() async {
        await deviceActor.stopVideoOutput()
    }
    func isOutputting() async -> Bool {
        await deviceActor.getOutputting()
    }
    func getAudioChannels() async -> [AVCaptureAudioChannel] {
        return await deviceActor.getAudioChannels()
    }
    func setCameraStabilization(to stabilization: String) async {
        guard let stabilizationMode = await deviceActor.getStabilizationMode(stabilization) else {
            LOG("Unsupported stabilization mode \(stabilization)", level: .error)
            return
        }
        if await deviceActor.setCameraStabilization(to: stabilizationMode) {
            Settings.cameraStabilization = stabilization
            LOG("Video stabilization set to \(stabilization)", level: .debug)
        }
    }
    func setZoomFactor(_ zoomFactor: Double, deviceID: String) async {
        await deviceActor.setZoomFactor(zoomFactor, deviceID: deviceID)
    }
    func setFocus(at point: CGPoint) async {
        await deviceActor.setFocus(at: point)
    }
    func focusCapabilities() async -> (canLock: Bool, canPositionLens: Bool) {
        await deviceActor.focusCapabilities
    }
    func autoFocus() async {
        await deviceActor.autoFocus()
    }
    func lockFocus() async {
        await deviceActor.lockFocus()
    }
    func setLensPosition(to lensPosition: Float) async {
        await deviceActor.setLensPosition(to: lensPosition)
    }
    func setExposure(at point: CGPoint) async {
        await deviceActor.setExposure(at: point)
    }
    func autoExposure() async {
        await deviceActor.autoExposure()
    }
    func lockExposure() async {
        await deviceActor.lockExposure()
    }
    func setExposureBias(to bias: Float) async {
        await deviceActor.setExposureBias(to: bias)
    }
    func lockWhiteBalance() async {
        await deviceActor.lockWhiteBalance()
    }
    func autoWhiteBalance() async {
        await deviceActor.autoWhiteBalance()
    }
    func getCameraFrameRate() async -> Double {
        await deviceActor.getCameraFrameRate()
    }
    func getResolution() async -> Resolution? {
        await deviceActor.getResolution()
    }
    func activeHDRMode() async -> HDRCaptureMode {
        await deviceActor.hdrCaptureMode
    }
    func frameRateLookup() async -> [Resolution: Double] {
        await deviceActor.frameRateLookup(for: Settings.selectedCamera)
    }
}

private final class CaptureEventMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    func startMonitoring(session: AVCaptureSession) {
        lock.lock()
        defer { lock.unlock() }
        guard observers.isEmpty else { return }

        let center = NotificationCenter.default
        var newObservers: [NSObjectProtocol] = []
        newObservers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { notification in
            let nsError = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let message: String
            if nsError?.domain == AVFoundationErrorDomain,
               nsError?.code == AVError.mediaServicesWereReset.rawValue {
                message = "Camera media services were reset"
            } else {
                message = nsError?.localizedDescription ?? "The camera session failed"
            }
            let mediaServicesWereReset = nsError?.domain == AVFoundationErrorDomain &&
                nsError?.code == AVError.mediaServicesWereReset.rawValue
            Task {
                if mediaServicesWereReset {
                    await Streamer.shared.handleMediaServicesReset()
                } else {
                    await Streamer.shared.handleRuntimeFailure(
                        CaptureSetupError.configuration(message)
                    )
                }
            }
        })
        newObservers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { notification in
            let reason = (notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            LOG("Capture session interrupted: \(Self.interruptionDescription(reason))", level: .warning)
            Task {
                await Streamer.shared.handleCaptureSessionInterruption(reason: reason)
            }
        })
        newObservers.append(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: nil
        ) { _ in
            LOG("Capture session interruption ended", level: .info)
        })
        newObservers.append(center.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard let device = notification.object as? AVCaptureDevice else { return }
            let disconnectedID = device.uniqueID
            Task {
                if Settings.selectedCameraID == disconnectedID {
                    await Streamer.shared.handleRuntimeFailure(
                        CaptureSetupError.configuration("The selected capture device was disconnected")
                    )
                }
            }
        })
        newObservers.append(center.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: nil
        ) { _ in
            LOG("A capture device was connected; the device list will refresh when opened", level: .info)
        })

        // Route changes cover USB/headset plug/unplug on all supported iOS
        // versions. iOS 26 also reports changes to inactive available inputs.
        var audioNotifications = [AVAudioSession.routeChangeNotification]
        if #available(iOS 26.0, *) {
            audioNotifications.append(AVAudioSession.availableInputsChangeNotification)
        }
        for name in audioNotifications {
            newObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @PipelineActor in AudioInputRouter.shared.refresh() }
            })
        }

        observers = newObservers
    }

    private static func interruptionDescription(_ value: Int?) -> String {
        guard let value else { return "reason unavailable" }
        // Raw values also describe newer reasons when built with an older SDK.
        let description: String
        switch value {
        case 1: description = "camera unavailable in background"
        case 2: description = "audio hardware temporarily unavailable (in use by another client)"
        case 3: description = "camera in use by another client"
        case 4: description = "camera unavailable with multiple foreground apps"
        case 5: description = "camera unavailable due to system pressure"
        case 6: description = "sensitive-content mitigation active"
        default: description = "unknown reason"
        }
        return "\(description) (\(value))"
    }

    deinit {
        let center = NotificationCenter.default
        observers.forEach { center.removeObserver($0) }
    }
}


struct CaptureFormatCandidate {
    let width: Int
    let height: Int
    let frameRate: Double
    let format: AVCaptureDevice.Format
}

private extension AVCaptureSession {
    func commitTimedConfiguration() {
        measureCaptureConfiguration("Commit capture session configuration") { commitConfiguration() }
    }
}

extension AVCaptureDevice {
    fileprivate func withTimedConfigurationLock(_ operation: String, configure: () -> Void) throws {
        try measureCaptureConfiguration(operation) {
            try lockForConfiguration()
            defer { unlockForConfiguration() }
            configure()
        }
    }

    func applyCaptureFormat(_ format: AVCaptureDevice.Format, frameRate: Double,
                            colorSpace: AVCaptureColorSpace = AV_COLOR_SPACE) throws {
        guard format.supportedColorSpaces.contains(colorSpace),
              let range = format.videoSupportedFrameRateRanges.first(where: {
            $0.minFrameRate <= frameRate && frameRate <= $0.maxFrameRate
        }) else { throw CaptureSetupError.formatUnavailable }
        let requested = CMTime(seconds: 1 / frameRate, preferredTimescale: 600_000)
        let duration = min(max(requested, range.minFrameDuration), range.maxFrameDuration)
        try withTimedConfigurationLock("Set camera format and frame rate") {
            activeFormat = format
            activeColorSpace = colorSpace
            if isAutoVideoFrameRateEnabled { isAutoVideoFrameRateEnabled = false }
            activeVideoMinFrameDuration = duration
            activeVideoMaxFrameDuration = duration
        }
    }

    func captureFormat(for mode: HDRCaptureMode, frameRate: Double) -> (AVCaptureDevice.Format, HDRCaptureMode)? {
        if let format = findFormat(frameRate: frameRate, colorSpace: mode.colorSpace) { return (format, mode) }
        // A saved preference may outlive a lens, frame rate or device change.
        guard mode != .native, let fallback = findFormat(frameRate: frameRate) else { return nil }
        return (fallback, .native)
    }

    func findFormat(frameRate: Double, colorSpace: AVCaptureColorSpace = AV_COLOR_SPACE,
                    width: Int = Settings.isInputSyncedWithOutput ? Settings.selectedPreset.width : DEFAULT_CAPTURE_WIDTH,
                    height: Int = Settings.isInputSyncedWithOutput ? Settings.selectedPreset.height : DEFAULT_CAPTURE_HEIGHT) -> AVCaptureDevice.Format? {
        LOG("Searching for best capture format with resolution \(width)x\(height) and \(frameRate) FPS.", level: .debug)
        var candidates: [CaptureFormatCandidate] = []
        let pixelFormats = [
            // Prefer 'x422' for HDR capture, since 4:2:2 gives the best possible color fidelity on current phones.
            // Within each sampling, prefer video range: the encoder takes video-range input, so a
            // full-range source would be range-converted on every frame.
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
            // Fall back to 'x420' for HDR capture, which has less fidelity due to 4:2:0 chroma subsampling
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        ]
        for pixelFormat in pixelFormats {
            for captureFormat in formats {
                if captureFormat.formatDescription.mediaSubType.rawValue == pixelFormat {
                    let description = captureFormat.formatDescription as CMFormatDescription
                    let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                    if dimensions.width >= width && dimensions.height >= height,
                       dimensions.width * 9 == dimensions.height * 16,
                       // A format may list several ranges; any that contains the rate will do.
                       let frameRateRange = captureFormat.videoSupportedFrameRateRanges
                           .filter({ $0.minFrameRate <= frameRate && $0.maxFrameRate >= frameRate })
                           .min(by: { $0.maxFrameRate < $1.maxFrameRate }),
                       captureFormat.supportedColorSpaces.contains(colorSpace) {
                        candidates.append(
                            CaptureFormatCandidate(
                                width: Int(dimensions.width),
                                height: Int(dimensions.height),
                                frameRate: frameRateRange.maxFrameRate,
                                format: captureFormat
                            )
                        )
                    }
                }
            }
            if !candidates.isEmpty {
                LOG("Found \(candidates.count) pixel format candidates", level: .debug)
                // The smallest format that satisfies the request: no larger
                // sensor readout or higher maximum rate than the preset needs.
                candidates.sort {
                    if $0.width != $1.width {
                        return $0.width < $1.width          // Sort by width primarily
                    } else {
                        return $0.frameRate < $1.frameRate  // Sort by frameRate secondarily if widths are equal
                    }
                }
                return candidates.first?.format
            }
        }
        return nil
    }
}

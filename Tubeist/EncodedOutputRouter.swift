//
//  EncodedOutputRouter.swift
//  Tubeist
//

import Foundation
import Synchronization

enum YouTubeHLSPackagingError: LocalizedError, CustomStringConvertible {
    case notPrepared
    case initializationMissing
    case segmentDurationMismatch(reported: Double, parsed: Double)
    case packagingFailed
    case shutdownTimedOut
    /// Uploads stopped permanently during the session, e.g. rejected ingestion.
    case uploadsStopped(reason: String)

    var description: String {
        switch self {
        case .notPrepared: "YouTube HLS output was not prepared"
        case .initializationMissing: "A media fragment arrived before its initialization segment"
        case .segmentDurationMismatch(let reported, let parsed):
            "Fragment duration mismatch (writer \(reported)s, parsed \(parsed)s)"
        case .packagingFailed: "YouTube HLS packaging failed before shutdown completed"
        case .shutdownTimedOut: "YouTube HLS output did not drain before its shutdown deadline"
        case .uploadsStopped(let reason): reason
        }
    }

    var errorDescription: String? { description }
}

/// How the YouTube output ended. Delivery is tracked apart from ENDLIST:
/// manual ending mode never sends one, and an empty session has none to send.
struct YouTubeOutputFinish: Sendable, Equatable {
    var endListAcknowledged = false
    /// YouTube acknowledged at least one media segment of this session.
    var deliveredMedia = false
}

struct YouTubeHLSPackagingMetrics: Sendable, Equatable {
    let networkMbps: Int
    let networkUtilization: Int
    let queuedFragments: Int
    let queuedDuration: Double
    let lastAcceptedMediaSequence: Int?
    let droppedFragments: Int
    let failure: String?
    var videoBitrate: Int? = nil
    var belowQualityFloor: Bool = false
}

struct EncodedOutputMetrics: Sendable, Equatable {
    let networkMbps: Int
    let networkUtilization: Int
    let bufferedFragments: Int
    let queuedDuration: Double
    let hasFailure: Bool
    var videoBitrate: Int? = nil
    var belowQualityFloor: Bool = false
}

struct StreamEncoderFeedback: Sendable, Equatable {
    var uploadsStopped = false
    var videoBitrate: Int?
}

actor YouTubeHLSStreamSink {
    static let shared = YouTubeHLSStreamSink()

    // Local live-latency policy, independent of outstanding playlist entries.
    // The count cap also bounds memory for unusually short segments.
    static let maximumQueuedFragments = 30
    static let maximumQueuedDuration: TimeInterval = 10
    private let reader = ISOBMFFReader()
    private var initialization: ISOBMFFInitialization?
    private var muxer = MPEGTransportStreamMuxer()
    private var uploader: YouTubeHLSUploader?
    private var queue: [BufferedStreamFragment] = []
    private var buffering: StreamBuffering = .stayLive
    private var diskBuffer: StreamDiskBuffer?
    private var isProcessing = false
    private var currentFragmentType: Fragment.SegmentType?
    private var isUploadingFinalization = false
    private var isPrepared = false
    private var currentDuration = 0.0
    private var pendingDiscontinuity = false
    private var finalizationSamples: [ISOBMFFSample] = []
    private var finalizationSequenceNumber: UInt32?
    private var finalizationFragmentCount = 0
    private var finalizationReportedDuration = 0.0
    private var finalizationDiscontinuity = false
    private var droppedFragments = 0
    private var lastAcceptedMediaSequence: Int?
    private var failure: String?
    private var sessionGeneration: UInt64 = 0
    private var bitrateController: AdaptiveBitrateController?
    private let encoderFeedback = Mutex(StreamEncoderFeedback())
    private var currentBytes = 0
    private var uploadStartedAt: TimeInterval?
    private var processingTask: Task<Void, Never>?
    private var uploadWatchdog: Task<Void, Never>?
    private var needsLiveCatchup = false
    private var uploadNow: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var reportUploadsStopped: @Sendable (any Error) async -> Void = { _ in }
    private var reportBufferProblem: @Sendable (String) async -> Void = { _ in }
    private var hasReportedBufferProblem = false
#if DEBUG
    private var acceptanceSessionIdentifier = ""
    private var dropReportingTask: Task<Void, Never>?
#endif

    @discardableResult
    func prepare(
        endpoint: YouTubeHLSEndpoint,
        sessionIdentifier: String,
        userAgent: String,
        serviceName: String = MPEGTransportStreamMuxer.defaultServiceName,
        endingPolicy: HLSStreamEndingPolicy = .automatic,
        transport: (any YouTubeHLSHTTPTransport)? = nil,
        bitrateController: AdaptiveBitrateController? = nil,
        buffering: StreamBuffering = .stayLive,
        bufferDirectory: URL? = nil,
        retryPolicy: YouTubeHLSRetryPolicy = .default,
        sleeper: @escaping YouTubeHLSUploader.Sleeper = { try await Task.sleep(for: $0) },
        uploadNow: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        reportUploadsStopped: @escaping @Sendable (any Error) async -> Void = { _ in },
        reportBufferProblem: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> String {
        sessionGeneration &+= 1
        let generation = sessionGeneration
        let previousUploader = uploader
        processingTask?.cancel()
        uploadWatchdog?.cancel()
        uploadWatchdog = nil
        self.uploadNow = uploadNow
        self.reportUploadsStopped = reportUploadsStopped
        self.reportBufferProblem = reportBufferProblem
        hasReportedBufferProblem = false
        processingTask = nil
        uploader = nil
        isPrepared = false
        publishEncoderFeedback()
        initialization = nil
        muxer = MPEGTransportStreamMuxer(serviceName: serviceName)
        queue.removeAll(keepingCapacity: true)
        diskBuffer = nil
        self.buffering = buffering
        isProcessing = false
        currentFragmentType = nil
        isUploadingFinalization = false
        currentDuration = 0
        pendingDiscontinuity = false
        needsLiveCatchup = false
#if DEBUG
        dropReportingTask?.cancel()
        dropReportingTask = nil
        acceptanceSessionIdentifier = sessionIdentifier
#endif
        clearFinalizationBuffer()
        droppedFragments = 0
        lastAcceptedMediaSequence = nil
        failure = nil
        self.bitrateController = bitrateController
        currentBytes = 0
        uploadStartedAt = nil
        if let previousUploader {
            await previousUploader.stop()
        }
        guard generation == sessionGeneration else {
            throw YouTubeHLSPackagingError.notPrepared
        }
        if buffering.preservesFootage {
            diskBuffer = try StreamDiskBuffer(parentDirectory: bufferDirectory)
        }
        var uploadTransport: any YouTubeHLSHTTPTransport = transport ?? URLSessionYouTubeHLSHTTPTransport(
            minimumThroughput: bitrateController?.minimumWireRate)
#if DEBUG
        if let directory = await HLSAcceptanceRecorder.shared.begin(
            sessionIdentifier: sessionIdentifier,
            enabled: Settings.recordHLSAcceptance || endingPolicy == .manualDiagnostic
        ) {
            let capture = HLSRequestCapture(directory: directory)
            await capture.start(endingPolicy: endingPolicy)
            uploadTransport = HLSCapturingHTTPTransport(underlying: uploadTransport, capture: capture)
        }
#endif
        guard generation == sessionGeneration else {
            await uploadTransport.invalidate()
            throw YouTubeHLSPackagingError.notPrepared
        }
        let preparedUploader = try YouTubeHLSUploader(
            endpoint: endpoint, sessionIdentifier: sessionIdentifier, userAgent: userAgent,
            transport: uploadTransport, retryPolicy: retryPolicy, keepRetrying: true,
            endingPolicy: endingPolicy, sleeper: sleeper
        )
        uploader = preparedUploader
        isPrepared = true
        publishEncoderFeedback()
        LOG("Prepared YouTube HLS output (playlist=\(preparedUploader.playlistFilename))", level: .info)
        return preparedUploader.playlistFilename
    }

    /// Uploads cannot resume after a failure; the pipeline stops producing
    /// segments at its next boundary while any local recording continues.
    var hasStoppedAcceptingSegments: Bool { isPrepared && failure != nil }

    /// The capture mailbox can read this while the sink is doing file I/O.
    nonisolated var latestEncoderFeedback: StreamEncoderFeedback {
        encoderFeedback.withLock { $0 }
    }

    func enqueue(_ fragment: Fragment) async {
        guard isPrepared, failure == nil else {
            // A permanent failure was already reported once; do not repeat it
            // for each segment still in flight before the pipeline stops.
            LOG("Ignoring an encoded fragment because YouTube HLS output is unavailable",
                level: failure == nil ? .warning : .debug)
            return
        }
        do {
            if let diskBuffer {
                // Make room before writing so a full buffer never needs an
                // extra segment's worth of free disk space to roll forward.
                queue.append(BufferedStreamFragment(fragment))
                try trimPreservedMedia()
                // The idle worker takes this fragment directly. Only footage
                // waiting behind another transaction needs disk storage.
                if isProcessing { saveNewestMedia(fragment, to: diskBuffer) }
            } else {
                if queue.count >= Self.maximumQueuedFragments ||
                    queue.reduce(fragment.duration, { $0 + $1.duration }) > Self.maximumQueuedDuration ||
                    uploadWouldExceedLiveLatency(adding: fragment) {
                    needsLiveCatchup = true
                    discardQueuedMedia(before: fragment.type == .finalization
                        ? (queue.lastIndex(where: { $0.type == .separable }) ?? 0) : queue.count)
                }
                queue.append(BufferedStreamFragment(fragment))
            }
        } catch {
            await handleProcessingFailure(error, sessionGeneration: sessionGeneration)
            return
        }
        updateBitrateController()
        if !isProcessing {
            isProcessing = true
            let generation = sessionGeneration
            processingTask = Task(priority: .utility) {
                await self.drainQueue(sessionGeneration: generation)
            }
        }
    }

    /// Keep as much footage as the selected budget allows. Never skip ahead
    /// just because the estimated upload time is long. The active transaction
    /// is already announced and remains untouched, including its retry bytes.
    private func trimPreservedMedia() throws {
        var duration = queue.reduce(0) { $0 + $1.duration }
        var bytes = queue.reduce(0) { $0 + $1.byteCount }
        var count = queue.count
        var end = 0
        let lastComplete = queue.lastIndex(where: { $0.type == .separable }) ?? 0
        func exceedsBudget() -> Bool {
            duration > buffering.duration + 0.000001 || bytes > StreamDiskBuffer.maximumBytes ||
                count > StreamDiskBuffer.maximumFragments
        }
        // Retain the latest complete fragment and its MP4 finalization tail.
        // Initialization metadata is never thrown away by overflow.
        while exceedsBudget(), end < lastComplete {
            let item = queue[end]
            if item.type != .initialization {
                duration -= item.duration
                bytes -= item.byteCount
                count -= 1
            }
            end += 1
        }
        guard !exceedsBudget() else { throw StreamBufferError.oversized }
        discardQueuedMedia(before: end)
    }

    /// A full or failing disk must not end a healthy broadcast. Hold the newest
    /// footage in memory instead, within the same limits as Stay live. Footage
    /// saved earlier is still uploaded, and every later fragment tries the disk
    /// again, so preservation resumes once there is space.
    private func saveNewestMedia(_ fragment: Fragment, to diskBuffer: StreamDiskBuffer) {
        do { queue[queue.count - 1] = try diskBuffer.store(fragment) }
        catch {
            noteBufferProblem(error)
            while true {
                let inMemory = queue.indices.filter { queue[$0].fileURL == nil && queue[$0].type != .initialization }
                guard inMemory.count > Self.maximumQueuedFragments ||
                        inMemory.reduce(0, { $0 + queue[$1].duration }) > Self.maximumQueuedDuration,
                      let oldest = inMemory.first,
                      oldest < queue.lastIndex(where: { $0.type == .separable }) ?? 0 else { return }
                discardQueuedMedia(in: oldest..<(oldest + 1), reason: "limit memory use while storage is unavailable")
            }
        }
    }

    /// The user chose to preserve footage, so say once that some may be lost.
    private func noteBufferProblem(_ error: any Error) {
        LOG("Upload buffering problem: \(error)", level: .warning)
        guard !hasReportedBufferProblem else { return }
        hasReportedBufferProblem = true
        let report = reportBufferProblem
        Task {
            await report("Tubeist can't use this iPhone's storage for footage waiting to upload. The stream continues, but some footage may be lost while uploads are slow. Check the iPhone's free storage.")
        }
    }

    private func discardQueuedMedia(before endIndex: Int) {
        discardQueuedMedia(in: 0..<endIndex, reason: buffering.preservesFootage
            ? "stay within the footage buffer limit" : "recover live latency after overflow")
    }

    private func discardQueuedMedia(in range: Range<Int>, reason: String) {
        guard !range.isEmpty else { return }
        let keepsOlderMedia = queue[..<range.lowerBound].contains { $0.type != .initialization }
        var next: Int?
        var discarded = 0
#if DEBUG
        var events: [(sequence: Int, total: Int)] = []
#endif
        // Select by position, not summed duration: retain the latest complete
        // segment AND any finalization callbacks after it when Stop is draining.
        var retained: [BufferedStreamFragment] = []
        for (index, fragment) in queue.enumerated() {
            if range.contains(index), fragment.type != .initialization {
                fragment.removeFile()
#if DEBUG
                events.append((fragment.sequence, droppedFragments + discarded + 1))
#endif
                discarded += 1
            } else {
                if index >= range.upperBound, next == nil { next = retained.count }
                retained.append(fragment)
            }
        }
        queue = retained
        if discarded > 0 {
            droppedFragments += discarded
            // The gap belongs to the next upload, unless older saved footage
            // is still waiting to go first.
            if keepsOlderMedia, let next { queue[next].followsGap = true }
            else { pendingDiscontinuity = true }
            bitrateController?.discardedBacklog(now: uploadNow())
            LOG("Discarded \(discarded) queued segments to \(reason)", level: .warning)
#if DEBUG
            let previous = dropReportingTask
            let identifier = acceptanceSessionIdentifier
            dropReportingTask = Task {
                await previous?.value
                guard !Task.isCancelled else { return }
                await HLSAcceptanceRecorder.shared.segmentsDropped(events, sessionIdentifier: identifier)
            }
#endif
        }
    }

    @discardableResult
    func finish(timeout: TimeInterval = 120) async throws -> Bool {
        let clock = ContinuousClock()
        return try await finish(deadline: clock.now.advanced(by: .seconds(timeout)))
    }

    /// Kept after `finish` until the next session is prepared. An empty session
    /// finishes without error and without a playlist, so check this as well.
    var hasDeliveredMedia: Bool { lastAcceptedMediaSequence != nil }

    @discardableResult
    func finish(deadline: ContinuousClock.Instant) async throws -> Bool {
        let generation = sessionGeneration
        let clock = ContinuousClock()
        while generation == sessionGeneration,
              (isProcessing || !queue.isEmpty),
              clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard generation == sessionGeneration else {
            throw YouTubeHLSPackagingError.notPrepared
        }
        guard !isProcessing, queue.isEmpty else {
            await cancel()
            throw YouTubeHLSPackagingError.shutdownTimedOut
        }
        if !finalizationSamples.isEmpty {
            isProcessing = true
            processingTask = Task(priority: .utility) {
                await self.drainFinalization(sessionGeneration: generation)
            }
            while generation == sessionGeneration,
                  isProcessing,
                  clock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard generation == sessionGeneration else {
                throw YouTubeHLSPackagingError.notPrepared
            }
            guard !isProcessing else {
                await cancel()
                throw YouTubeHLSPackagingError.shutdownTimedOut
            }
        }
        let finishingUploader = uploader
        uploader = nil
        diskBuffer = nil
        isPrepared = false
        publishEncoderFeedback()
        let finishingFailure = failure
        var endListAcknowledged = false
        if let finishingUploader {
            if finishingFailure == nil {
                do {
                    if let sequence = lastAcceptedMediaSequence {
                        LOG("YouTube upload queue drained; final acknowledged media sequence \(sequence)", level: .debug)
                    }
                    endListAcknowledged = try await finishingUploader.finish(deadline: deadline)
                    if finishingUploader.endingPolicy == .manualDiagnostic {
                        LOG("YouTube ending test: uploads finished; no ENDLIST or completion sent. End the broadcast manually in YouTube Studio after checking the ending.", level: .info)
                    }
                } catch {
                    failure = String(describing: error)
                    LOG("YouTube final playlist publication failed: \(error)", level: .error)
                    throw YouTubeHLSPackagingError.packagingFailed
                }
            } else {
                await finishingUploader.stop()
            }
        }
        guard generation == sessionGeneration else {
            throw YouTubeHLSPackagingError.notPrepared
        }
        if finishingFailure != nil {
            // The detailed failure was already journaled without an ingestion
            // URL. Keep the public shutdown error stable and non-secret.
            throw YouTubeHLSPackagingError.packagingFailed
        }
#if DEBUG
        await dropReportingTask?.value
        await HLSAcceptanceRecorder.shared.stopped()
#endif
        LOG("YouTube HLS output stopped", level: .debug)
        return endListAcknowledged
    }

    func cancel() async {
        sessionGeneration &+= 1
        processingTask?.cancel()
        uploadWatchdog?.cancel()
        uploadWatchdog = nil
        processingTask = nil
        let cancelledUploader = uploader
        uploader = nil
        queue.removeAll(keepingCapacity: true)
        diskBuffer = nil
        isPrepared = false
        publishEncoderFeedback()
        isProcessing = false
        currentFragmentType = nil
        isUploadingFinalization = false
        currentDuration = 0
        currentBytes = 0
        uploadStartedAt = nil
        bitrateController = nil
        clearFinalizationBuffer()
        if let cancelledUploader {
            await cancelledUploader.stop()
        }
#if DEBUG
        await dropReportingTask?.value
        await HLSAcceptanceRecorder.shared.cancelled()
#endif
    }

    func metrics() async -> YouTubeHLSPackagingMetrics {
        let uploadDuration = await uploader?.queuedDuration ?? 0
        let performance = await uploader?.performance ?? (0, 0)
        let reconnecting = await uploader?.diagnostics.isReconnecting ?? false
        let queuedSeparableFragments = queue.lazy.filter { $0.type == .separable }.count
        let currentSeparableFragment = currentFragmentType == .separable ? 1 : 0
        let hasFinalizationSegment = isUploadingFinalization
            || currentFragmentType == .finalization
            || !finalizationSamples.isEmpty
            || queue.contains { $0.type == .finalization }
        return YouTubeHLSPackagingMetrics(
            networkMbps: reconnecting ? 0 : performance.0,
            networkUtilization: reconnecting ? max(100, performance.1) : performance.1,
            queuedFragments: queuedSeparableFragments
                + currentSeparableFragment
                + (hasFinalizationSegment ? 1 : 0),
            queuedDuration: queue.reduce(
                max(currentDuration, uploadDuration, finalizationReportedDuration)
            ) { $0 + $1.duration },
            lastAcceptedMediaSequence: lastAcceptedMediaSequence,
            droppedFragments: droppedFragments,
            failure: failure,
            videoBitrate: bitrateController?.targetBitrate,
            belowQualityFloor: bitrateController?.state == .capacityBelowQualityFloor
        )
    }

    private func publishEncoderFeedback() {
        let feedback = StreamEncoderFeedback(uploadsStopped: hasStoppedAcceptingSegments,
            videoBitrate: isPrepared ? bitrateController?.targetBitrate : nil)
        encoderFeedback.withLock { $0 = feedback }
    }

    private var waitingUploadBytes: Int {
        queue.reduce(0) { $0 + ($1.type == .initialization ? 0 : $1.byteCount) }
    }

    /// Queued media duration understates latency when segments were encoded far
    /// above capacity, e.g. at the selected ceiling before the first measurement.
    private func uploadWouldExceedLiveLatency(adding fragment: Fragment?) -> Bool {
        guard !buffering.preservesFootage else { return false }
        let waiting = waitingUploadBytes
        guard waiting > 0, let drain = bitrateController?.estimatedDrainSeconds(
            waitingBytes: waiting + (fragment.map { $0.type == .initialization ? 0 : $0.segment.count } ?? 0),
            inFlightBytes: currentBytes,
            inFlightSeconds: uploadStartedAt.map { max(0, uploadNow() - $0) } ?? 0
        ) else { return false }
        return drain > Self.maximumQueuedDuration
    }

    private func updateBitrateController() {
        let previous = bitrateController?.state
        let now = uploadNow()
        bitrateController?.update(
            waitingBytes: waitingUploadBytes,
            waitingMediaSeconds: queue.reduce(0) { $0 + $1.duration },
            inFlightBytes: currentBytes,
            inFlightDuration: currentDuration,
            inFlightSeconds: uploadStartedAt.map { max(0, now - $0) } ?? 0,
            now: now
        )
        publishEncoderFeedback()
        if bitrateController?.state == .capacityBelowQualityFloor, previous != .capacityBelowQualityFloor {
            LOG(buffering.preservesFootage
                ? "Available bandwidth is below the normal quality floor; reducing picture quality to preserve footage"
                : "Available bandwidth is below the quality floor for this preset; choose a lower resolution for the next stream", level: .warning)
        }
    }

    private func drainQueue(sessionGeneration generation: UInt64) async {
        while generation == sessionGeneration,
              !Task.isCancelled,
              isPrepared,
              failure == nil,
              !queue.isEmpty {
            do {
                if needsLiveCatchup || uploadWouldExceedLiveLatency(adding: nil), uploadStartedAt == nil {
                    // The stalled transaction may have outlived several overflow
                    // trims, or its ACK may reveal that the waiting media cannot
                    // arrive in time. Resume with the newest complete segment.
                    discardQueuedMedia(before: queue.lastIndex(where: { $0.type == .separable }) ?? 0)
                    needsLiveCatchup = false
                }
                guard !queue.isEmpty else { break }
                let fragment: Fragment
                do { fragment = try queue[0].read() }
                catch where queue[0].type != .initialization {
                    // Saved footage that cannot be read back costs only itself.
                    noteBufferProblem(error)
                    discardQueuedMedia(in: 0..<1, reason: "skip saved footage that could not be read")
                    updateBitrateController()
                    continue
                }
                queue.removeFirst().removeFile()
                currentFragmentType = fragment.type
                currentDuration = fragment.duration
                currentBytes = fragment.segment.count
                try await process(fragment, sessionGeneration: generation)
                guard generation == sessionGeneration else { return }
            } catch {
                guard generation == sessionGeneration else { return }
                await handleProcessingFailure(error, sessionGeneration: generation)
            }
            guard generation == sessionGeneration else { return }
            currentDuration = 0
            currentBytes = 0
            uploadStartedAt = nil
            currentFragmentType = nil
            updateBitrateController()
        }
        if generation == sessionGeneration {
            isProcessing = false
        }
    }

    private func process(_ fragment: Fragment, sessionGeneration generation: UInt64) async throws {
        if fragment.container == .mpegTransportStream {
            try await uploadTransportData(fragment.segment, duration: fragment.duration,
                                          discontinuity: fragment.discontinuity, sessionGeneration: generation)
            return
        }
        switch fragment.type {
        case .initialization:
            initialization = try reader.parseInitializationSegment(fragment.segment)
#if DEBUG
            await HLSAcceptanceRecorder.shared.initializationParsed()
#endif
            LOG("Parsed YouTube HLS initialization metadata", level: .debug)

        case .separable, .finalization:
            guard let initialization else {
                throw YouTubeHLSPackagingError.initializationMissing
            }
            let media = try reader.parseMediaSegment(fragment.segment, initialization: initialization)
            if fragment.type == .finalization {
                finalizationSamples.append(contentsOf: media.samples)
                if finalizationSequenceNumber == nil {
                    finalizationSequenceNumber = media.sequenceNumber
                }
                finalizationFragmentCount += 1
                finalizationReportedDuration = max(
                    finalizationReportedDuration,
                    fragment.duration
                )
                finalizationDiscontinuity = finalizationDiscontinuity || fragment.discontinuity
                return
            }
            try await upload(
                media,
                reportedDuration: fragment.duration,
                validateReportedDuration: true,
                discontinuity: fragment.discontinuity,
                sessionGeneration: generation
            )
        }
    }

    private func drainFinalization(sessionGeneration generation: UInt64) async {
        guard generation == sessionGeneration, isPrepared, failure == nil else {
            return
        }
        let samples = finalizationSamples
        let sequenceNumber = finalizationSequenceNumber
        let fragmentCount = finalizationFragmentCount
        let reportedDuration = finalizationReportedDuration
        let discontinuity = finalizationDiscontinuity
        isUploadingFinalization = true
        clearFinalizationBuffer()
        currentDuration = reportedDuration

        let hasVideo = samples.contains { $0.kind == .video }
        let hasAudio = samples.contains { $0.kind == .audio }
        if hasVideo, hasAudio {
            do {
                try await upload(
                    ISOBMFFMediaSegment(
                        sequenceNumber: sequenceNumber,
                        samples: samples
                    ),
                    reportedDuration: reportedDuration,
                    validateReportedDuration: false,
                    discontinuity: discontinuity,
                    sessionGeneration: generation
                )
                if fragmentCount > 1 {
                    LOG(
                        "Coalesced \(fragmentCount) final AVAssetWriter callbacks into one muxed audio/video segment",
                        level: .debug
                    )
                }
            } catch {
                await handleProcessingFailure(error, sessionGeneration: generation)
            }
        } else if !samples.isEmpty {
            let mediaKind = hasVideo ? "video" : "audio"
            LOG(
                "AVAssetWriter ended with an unmatched \(mediaKind)-only tail; all complete audio/video media was uploaded",
                level: .warning
            )
        }
        guard generation == sessionGeneration else { return }
        currentDuration = 0
        isUploadingFinalization = false
        if generation == sessionGeneration {
            isProcessing = false
        }
    }

    private func upload(
        _ media: ISOBMFFMediaSegment,
        reportedDuration: Double,
        validateReportedDuration: Bool,
        discontinuity: Bool,
        sessionGeneration generation: UInt64
    ) async throws {
        guard let initialization else {
            throw YouTubeHLSPackagingError.initializationMissing
        }
        let transportSegment = try muxer.mux(media, initialization: initialization)
        let duration = transportSegment.duration
        let tolerance = max(0.1, reportedDuration / 20)
        if validateReportedDuration,
           reportedDuration > 0,
           abs(reportedDuration - duration) > tolerance {
            throw YouTubeHLSPackagingError.segmentDurationMismatch(
                reported: reportedDuration,
                parsed: duration
            )
        }
        try await uploadTransportData(transportSegment.data, duration: duration,
                                      discontinuity: discontinuity, sessionGeneration: generation)
    }

    private func uploadTransportData(
        _ data: Data, duration: Double, discontinuity: Bool, sessionGeneration generation: UInt64
    ) async throws {
        guard let uploader else { throw YouTubeHLSPackagingError.notPrepared }
        let signalDiscontinuity = discontinuity || pendingDiscontinuity
        // Consume only the gap known at upload start. An overflow while this
        // request is in flight belongs to the next segment and must survive ACK.
        pendingDiscontinuity = false
        let uploadData = signalDiscontinuity ? try MPEGTransportStreamMuxer.markingDiscontinuity(data) : data
        currentBytes = uploadData.count
        currentDuration = duration
        uploadStartedAt = uploadNow()
        // ACKs and segment boundaries alone can be several seconds apart.
        // Observe a stuck transaction promptly, without counting polls as samples.
        let watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                guard !Task.isCancelled, let self,
                      await self.observeActiveUpload(sessionGeneration: generation) else { return }
            }
        }
        uploadWatchdog = watchdog
        defer {
            watchdog.cancel()
            if generation == sessionGeneration { uploadWatchdog = nil }
        }
#if DEBUG
        let deliveryDetail = String(format: "rate=unpaced;pacingReason=workConserving;pacingWait=0;videoTarget=%ld;mediaMbps=%.3f",
                                    locale: Locale(identifier: "en_US_POSIX"),
                                    bitrateController?.targetBitrate ?? 0,
                                    Double(data.count) * 8 / max(duration, 0.001) / 1_000_000)
#endif
        let receipt = try await uploader.upload(
            segment: uploadData,
            duration: duration,
            discontinuity: signalDiscontinuity
        )
        guard generation == sessionGeneration else { return }
        currentBytes = 0
        currentDuration = 0
        uploadStartedAt = nil
        bitrateController?.delivered(bytes: uploadData.count, elapsed: receipt.elapsedSeconds,
                                     mediaDuration: duration, now: uploadNow())
        updateBitrateController()
        lastAcceptedMediaSequence = receipt.sequence
        let diagnostics = await uploader.diagnostics
        guard generation == sessionGeneration else { return }
        // The uploader has just acknowledged its single outstanding segment;
        // the remaining backlog lives here, not in its playlist bookkeeping.
        let queuedDuration = queue.reduce(0) { $0 + $1.duration }
#if DEBUG
        await HLSAcceptanceRecorder.shared.segmentAccepted(
            sequence: receipt.sequence,
            duration: duration,
            queuedDuration: queuedDuration,
            retryCount: diagnostics.retryCount,
            httpStatus: diagnostics.lastHTTPStatus,
            detail: deliveryDetail
        )
#endif
        let queuedDurationDescription = String(format: "%.2f", queuedDuration)
        let status = diagnostics.lastHTTPStatus.map(String.init) ?? "network"
        LOG(
            "YouTube direct accepted media sequence \(receipt.sequence); queued \(queuedDurationDescription)s; retries \(diagnostics.retryCount); HTTP \(status)",
            level: .debug
        )
    }

    private func observeActiveUpload(sessionGeneration generation: UInt64) -> Bool {
        guard generation == sessionGeneration, isPrepared, uploadStartedAt != nil else { return false }
        updateBitrateController()
        return true
    }

    private func handleProcessingFailure(
        _ error: Error,
        sessionGeneration generation: UInt64
    ) async {
        guard generation == sessionGeneration, failure == nil else { return }
        let report = reportUploadsStopped
        let failedUploader = uploader
        failure = String(describing: error)
        publishEncoderFeedback()
        queue.removeAll(keepingCapacity: true)
        diskBuffer = nil
        clearFinalizationBuffer()
#if DEBUG
        await HLSAcceptanceRecorder.shared.failed(String(describing: error))
#endif
        LOG("YouTube HLS packaging stopped: \(error)", level: .error)
        await failedUploader?.stop()
        guard generation == sessionGeneration else { return }
        // A rejection (HTTP 4xx) already explains itself to the user. Report
        // from a separate task: ending a stream-only session waits for this
        // sink to become idle.
        let stopped = YouTubeHLSPackagingError.uploadsStopped(reason: error is YouTubeHLSUploadError
            ? String(describing: error) : "YouTube uploads stopped: \(error)")
        Task { await report(stopped) }
    }

    private func clearFinalizationBuffer() {
        finalizationSamples.removeAll(keepingCapacity: true)
        finalizationSequenceNumber = nil
        finalizationFragmentCount = 0
        finalizationReportedDuration = 0
        finalizationDiscontinuity = false
    }
}

actor EncodedOutputRouter {
    static let shared = EncodedOutputRouter()

    private enum Mode {
        case none
        case direct
    }

    private var mode: Mode = .none
    private var pendingFragments = FragmentReorderBuffer()
    private var isRouting = false
    private var routingGeneration: UInt64 = 0
    private var routingTask: Task<Void, Never>?

    func prepareForRecordingOnly() {
        resetOrdering()
        mode = .none
    }

    @discardableResult
    func prepareYouTube(
        endpoint: YouTubeHLSEndpoint,
        sessionIdentifier: String,
        userAgent: String,
        serviceName: String = MPEGTransportStreamMuxer.defaultServiceName,
        endingPolicy: HLSStreamEndingPolicy = .automatic,
        reportUploadsStopped: @escaping @Sendable (any Error) async -> Void = { _ in },
        reportBufferProblem: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> String {
        resetOrdering()
        let generation = routingGeneration
        mode = .none
        let buffering = Settings.streamBuffering
        let playlistFilename = try await YouTubeHLSStreamSink.shared.prepare(
            endpoint: endpoint,
            sessionIdentifier: sessionIdentifier,
            userAgent: userAgent,
            serviceName: serviceName,
            endingPolicy: endingPolicy,
            bitrateController: Self.makeBitrateController(buffering: buffering),
            buffering: buffering,
            reportUploadsStopped: reportUploadsStopped,
            reportBufferProblem: reportBufferProblem
        )
        guard generation == routingGeneration else {
            throw YouTubeHLSPackagingError.notPrepared
        }
        mode = .direct
        return playlistFilename
    }

    static func makeBitrateController(for preset: Preset = Settings.selectedPreset,
                                     buffering: StreamBuffering = .stayLive) -> AdaptiveBitrateController {
        AdaptiveBitrateController(ladder: preset.bitrateLadder,
                                         audioBitrate: preset.audioBitrate * preset.audioChannels,
                                         policy: .init(rampsUpAtStartup: preset.rampsUpAtStartup,
                                                       emergencyMinimumBitrate: buffering.preservesFootage ? 250_000 : nil))
    }

    func route(_ fragment: Fragment) {
        guard case .direct = mode else { return }
        pendingFragments.insert(fragment)
        if !isRouting {
            isRouting = true
            let generation = routingGeneration
            routingTask = Task(priority: .utility) {
                await self.drainOrderedFragments(routingGeneration: generation)
            }
        }
    }

    private func routeInCurrentMode(_ fragment: Fragment) async {
        switch mode {
        case .none:
            break
        case .direct:
            await YouTubeHLSStreamSink.shared.enqueue(fragment)
        }
    }

    @discardableResult
    func finish(timeout: TimeInterval = 120) async throws -> YouTubeOutputFinish {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        return try await finish(deadline: deadline)
    }

    @discardableResult
    func finish(deadline: ContinuousClock.Instant) async throws -> YouTubeOutputFinish {
        let generation = routingGeneration
        let clock = ContinuousClock()
        while generation == routingGeneration,
              (isRouting || !pendingFragments.isEmpty),
              clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard generation == routingGeneration else {
            throw YouTubeHLSPackagingError.notPrepared
        }
        guard !isRouting, pendingFragments.isEmpty else {
            await cancel()
            throw YouTubeHLSPackagingError.shutdownTimedOut
        }
        var result = YouTubeOutputFinish()
        switch mode {
        case .none:
            break
        case .direct:
            result.endListAcknowledged = try await YouTubeHLSStreamSink.shared.finish(deadline: deadline)
            result.deliveredMedia = await YouTubeHLSStreamSink.shared.hasDeliveredMedia
        }
        if generation == routingGeneration {
            mode = .none
        }
        return result
    }

    func cancel() async {
        let wasDirect = if case .direct = mode { true } else { false }
        resetOrdering()
        mode = .none
        if wasDirect {
            await YouTubeHLSStreamSink.shared.cancel()
        }
    }

    func metrics() async -> EncodedOutputMetrics {
        switch mode {
        case .none:
            return EncodedOutputMetrics(
                networkMbps: 0,
                networkUtilization: 0,
                bufferedFragments: 0,
                queuedDuration: 0,
                hasFailure: false
            )
        case .direct:
            let metrics = await YouTubeHLSStreamSink.shared.metrics()
            return EncodedOutputMetrics(
                networkMbps: metrics.networkMbps,
                networkUtilization: metrics.queuedFragments > 1
                    ? max(100, metrics.networkUtilization)
                    : metrics.networkUtilization,
                bufferedFragments: metrics.queuedFragments,
                queuedDuration: metrics.queuedDuration,
                hasFailure: metrics.failure != nil,
                videoBitrate: metrics.videoBitrate,
                belowQualityFloor: metrics.belowQualityFloor
            )
        }
    }

    private func drainOrderedFragments(routingGeneration generation: UInt64) async {
        do {
            while generation == routingGeneration, !pendingFragments.isEmpty, !Task.isCancelled {
                if let fragment = try pendingFragments.takeNext(now: ProcessInfo.processInfo.systemUptime) {
                    await routeInCurrentMode(fragment)
                } else {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        } catch {
            guard generation == routingGeneration, !Task.isCancelled else { return }
            await cancel()
            await Streamer.shared.handleRuntimeFailure(error)
        }
        if generation == routingGeneration {
            isRouting = false
        }
    }

    private func resetOrdering() {
        routingGeneration &+= 1
        routingTask?.cancel()
        routingTask = nil
        pendingFragments = FragmentReorderBuffer()
        isRouting = false
    }
}

//
//  RecordingActorTests.swift
//  TubeistTests
//

import Foundation
import AVFoundation
import Testing
@testable import Tubeist

enum InjectedRecordingIOError: Error, Equatable {
    case write
    case synchronize
    case close
}

final class InjectedRecordingFile: RecordingFileWriting, @unchecked Sendable {
    private let lock = NSLock()
    let writeDelay: TimeInterval
    let beforeWrite: (@Sendable () -> Void)?
    let failure: InjectedRecordingIOError?
    private var storedData = Data()
    private var storedSynchronizeCount = 0
    private var storedCloseCount = 0

    var data: Data { lock.withLock { storedData } }
    var synchronizeCount: Int { lock.withLock { storedSynchronizeCount } }
    var closeCount: Int { lock.withLock { storedCloseCount } }

    init(writeDelay: TimeInterval = 0, failure: InjectedRecordingIOError? = nil,
         beforeWrite: (@Sendable () -> Void)? = nil) {
        self.beforeWrite = beforeWrite
        self.writeDelay = writeDelay
        self.failure = failure
    }

    func write(_ data: Data) throws {
        beforeWrite?()
        if writeDelay > 0 {
            Thread.sleep(forTimeInterval: writeDelay)
        }
        if failure == .write {
            throw InjectedRecordingIOError.write
        }
        lock.withLock {
            storedData.append(data)
        }
    }

    func synchronize() throws {
        lock.withLock { storedSynchronizeCount += 1 }
        if failure == .synchronize {
            throw InjectedRecordingIOError.synchronize
        }
    }

    func close() throws {
        lock.withLock { storedCloseCount += 1 }
        if failure == .close {
            throw InjectedRecordingIOError.close
        }
    }
}

struct InjectedRecordingFileFactory: RecordingFileCreating {
    let file: InjectedRecordingFile

    func createFile(at url: URL) throws -> any RecordingFileWriting {
        file
    }
}

struct RecordingActorTests {
    @Test @PipelineActor
    func diskWriteFailureStopsTheMP4WriterBeforeItAcceptsMoreMedia() async throws {
        let delegate = RecordingTestDelegate()
        let writer = try RecordingAssetWriter(delegate: delegate, finalizationFlag: AssetWriterFinalizationFlag())
        let file = InjectedRecordingFile(failure: .write)
        let recording = RecordingActor(recordingFolder: FileManager.default.temporaryDirectory,
                                       fileFactory: InjectedRecordingFileFactory(file: file))
        await recording.prepareForNewSession(fileFailure: writer.fileFailure)
        await recording.enqueueFragment(Fragment(sequence: 0, segment: Data("init".utf8), duration: 0, type: .initialization))
        #expect(file.closeCount == 1, "Release the failed file immediately, without waiting for Stop")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let sample = try AACTestAudio.pcm(format, frames: 1024, pts: 0) { _, _ in 0 }
        do {
            try writer.append(sample, kind: .audio)
            Issue.record("A failed file must stop MP4 packaging")
        } catch {
            #expect(error.localizedDescription.contains("Could not write recording fragment 0"))
        }
        await writer.finishAfterFailure(deadline: ContinuousClock().now.advanced(by: .seconds(1)))
        await #expect(throws: RecordingError.self) { try await recording.finish() }
        #expect(file.closeCount == 1)
        withExtendedLifetime(delegate) {}
    }

    @Test func aNewRecordingDoesNotInheritThePreviousFileFailure() async throws {
        let file = InjectedRecordingFile()
        let recording = RecordingActor(recordingFolder: FileManager.default.temporaryDirectory,
                                       fileFactory: InjectedRecordingFileFactory(file: file))
        let old = RecordingFileFailure()
        await recording.prepareForNewSession(fileFailure: old)
        // Missing init simulates a failing recording callback.
        await recording.enqueueFragment(Fragment(sequence: 1, segment: Data(), duration: 2, type: .separable))
        #expect(throws: MediaEncodingError.self) { try old.check() }
        let current = RecordingFileFailure()
        await recording.prepareForNewSession(fileFailure: current)
        old.report("delayed failure")
        await recording.enqueueFragment(Fragment(sequence: 0, segment: Data("init".utf8), duration: 0, type: .initialization))
        try current.check()
        try await recording.finish()
        #expect(file.data == Data("init".utf8))
    }

    @Test func obsoleteRecordingCallbacksCannotEnterANewSession() {
        let firstWriter = NSObject()
        let nextWriter = NSObject()
        let callbacks = RecordingCallbackState()
        callbacks.prepare(writerID: ObjectIdentifier(firstWriter))
        let old = callbacks.next(writerID: ObjectIdentifier(firstWriter))!
        #expect(old.sequence == 0)
        callbacks.prepare(writerID: ObjectIdentifier(nextWriter))
        #expect(!callbacks.isCurrent(old.generation))
        #expect(callbacks.next(writerID: ObjectIdentifier(firstWriter)) == nil)
        #expect(callbacks.next(writerID: ObjectIdentifier(nextWriter))?.sequence == 0)
        #expect(callbacks.next(writerID: ObjectIdentifier(nextWriter))?.sequence == 1)
    }

    @Test func finishClosesTheCompleteRecording() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeist-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let recording = RecordingActor(recordingFolder: folder)
        await recording.prepareForNewSession()
        await recording.enqueueFragment(Fragment(
            sequence: 0,
            segment: Data("init".utf8),
            duration: 0,
            type: .initialization
        ))
        await recording.enqueueFragment(Fragment(
            sequence: 1,
            segment: Data("media".utf8),
            duration: 2,
            type: .separable
        ))
        await recording.enqueueFragment(Fragment(
            sequence: 2,
            segment: Data("tail".utf8),
            duration: 0.5,
            type: .finalization
        ))

        try await recording.finish()
        let url = try #require(await recording.recordingURL())
        #expect(try Data(contentsOf: url) == Data("initmediatail".utf8))
    }

    @Test func finishClosesARecordingWithoutAFinalizationFragment() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeist-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let recording = RecordingActor(recordingFolder: folder)
        await recording.prepareForNewSession()
        await recording.enqueueFragment(Fragment(
            sequence: 0,
            segment: Data("init".utf8),
            duration: 0,
            type: .initialization
        ))
        await recording.enqueueFragment(Fragment(
            sequence: 1,
            segment: Data("media".utf8),
            duration: 2,
            type: .separable
        ))

        try await recording.finish()
        let url = try #require(await recording.recordingURL())
        #expect(try Data(contentsOf: url) == Data("initmedia".utf8))
    }

    @Test func multipleFinalCallbacksRemainOrderedUntilTheFinishBarrier() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeist-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let recording = RecordingActor(recordingFolder: folder)
        let dispatcher = OrderedFragmentDispatcher()
        let signal = RecordingFileFailure()
        await recording.prepareForNewSession(fileFailure: signal)
        await dispatcher.prepare(stream: false, record: true, fileFailure: signal)

        await dispatcher.enqueue(Fragment(
            sequence: 1,
            segment: Data("video-tail".utf8),
            duration: 0.2,
            type: .finalization
        ), recording: recording)
        await dispatcher.enqueue(Fragment(
            sequence: 0,
            segment: Data("init".utf8),
            duration: 0,
            type: .initialization
        ), recording: recording)
        await dispatcher.enqueue(Fragment(
            sequence: 2,
            segment: Data("audio-tail".utf8),
            duration: 0.2,
            type: .finalization
        ), recording: recording)

        try await recording.finish()
        let url = try #require(await recording.recordingURL())
        #expect(try Data(contentsOf: url) == Data("initvideo-tailaudio-tail".utf8))
    }

    @Test func finishReportsAMissingInitializationFragment() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeist-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let recording = RecordingActor(recordingFolder: folder)
        await recording.prepareForNewSession()

        await #expect(throws: RecordingError.self) {
            try await recording.finish()
        }
    }

    @Test func writeFailureIsRetainedUntilTheFinishBarrier() async throws {
        let file = InjectedRecordingFile(failure: .write)
        let recording = RecordingActor(
            recordingFolder: FileManager.default.temporaryDirectory,
            fileFactory: InjectedRecordingFileFactory(file: file)
        )
        await recording.prepareForNewSession()
        await recording.enqueueFragment(Fragment(
            sequence: 0,
            segment: Data("init".utf8),
            duration: 0,
            type: .initialization
        ))

        do {
            try await recording.finish()
            Issue.record("Expected the injected write error to fail finalization")
        } catch let error as RecordingError {
            guard case .writeFailed(sequence: 0, _) = error else {
                Issue.record("Unexpected recording error: \(error)")
                return
            }
        }
    }

    @Test(arguments: [
        InjectedRecordingIOError.synchronize,
        InjectedRecordingIOError.close,
    ])
    func finalDurabilityFailureIsReported(_ failure: InjectedRecordingIOError) async throws {
        let file = InjectedRecordingFile(failure: failure)
        let recording = RecordingActor(
            recordingFolder: FileManager.default.temporaryDirectory,
            fileFactory: InjectedRecordingFileFactory(file: file)
        )
        await recording.prepareForNewSession()
        await recording.enqueueFragment(Fragment(
            sequence: 0,
            segment: Data("init".utf8),
            duration: 0,
            type: .initialization
        ))

        await #expect(throws: RecordingError.self) {
            try await recording.finish()
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func stalledFileBoundsTheQueueByCountAndBytes(largeFragments: Bool) async throws {
        let (entered, ready) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let file = InjectedRecordingFile {
            ready.yield()
            ready.finish()
            if resume.wait(timeout: .now() + 10) != .success { Issue.record("File stall timed out") }
        }
        let recording = RecordingActor(recordingFolder: FileManager.default.temporaryDirectory,
                                       fileFactory: InjectedRecordingFileFactory(file: file))
        let signal = RecordingFileFailure()
        let dispatcher = OrderedFragmentDispatcher()
        await recording.prepareForNewSession(fileFailure: signal)
        await dispatcher.prepare(stream: false, record: true, fileFailure: signal)
        let head = Task {
            await dispatcher.enqueue(Fragment(sequence: 0, segment: Data([1]), duration: 0, type: .initialization),
                                     recording: recording)
        }
        defer { resume.signal() }
        for await _ in entered { break }
        // Three 11 MiB fragments exceed the byte limit before the count limit.
        let payload = Data(repeating: 2, count: largeFragments ? 11 * 1024 * 1024 : 65_536)
        let capacity = largeFragments ? 2 : 4
        for sequence in 1...100 {
            await dispatcher.enqueue(Fragment(sequence: sequence, segment: payload, duration: 2), recording: recording)
            if sequence == capacity { try signal.check() }
            if sequence == capacity + 1 { #expect(throws: MediaEncodingError.self) { try signal.check() } }
        }
        resume.signal()
        await head.value
        try await dispatcher.finish()
        await #expect(throws: MediaEncodingError.self) { try await recording.finish() }
        #expect(file.data == Data([1]))
        #expect(file.closeCount == 1)

        let next = RecordingFileFailure()
        await dispatcher.prepare(stream: false, record: true, fileFailure: next)
        await recording.prepareForNewSession(fileFailure: next)
        resume.signal()
        await dispatcher.enqueue(Fragment(sequence: 0, segment: Data([3]), duration: 0, type: .initialization),
                                 recording: recording)
        try await recording.finish()
        #expect(file.data == Data([1, 3]))
    }

    @Test func slowStorageAppliesBackpressureToFragmentDelivery() async throws {
        let delay: TimeInterval = 0.05
        let file = InjectedRecordingFile(writeDelay: delay)
        let recording = RecordingActor(
            recordingFolder: FileManager.default.temporaryDirectory,
            fileFactory: InjectedRecordingFileFactory(file: file)
        )
        await recording.prepareForNewSession()
        let clock = ContinuousClock()
        let start = clock.now
        await recording.enqueueFragment(Fragment(
            sequence: 0,
            segment: Data("init".utf8),
            duration: 0,
            type: .initialization
        ))

        #expect(start.duration(to: clock.now) >= .milliseconds(40))
        try await recording.finish()
        #expect(file.data == Data("init".utf8))
    }

    @Test func durabilitySyncOccursOnceAtTheFinalBarrier() async throws {
        let file = InjectedRecordingFile()
        let recording = RecordingActor(
            recordingFolder: FileManager.default.temporaryDirectory,
            fileFactory: InjectedRecordingFileFactory(file: file)
        )
        await recording.prepareForNewSession()
        for sequence in 0..<20 {
            await recording.enqueueFragment(Fragment(
                sequence: sequence,
                segment: Data("fragment-\(sequence)".utf8),
                duration: sequence == 0 ? 0 : 2,
                type: sequence == 0 ? .initialization : .separable
            ))
            #expect(file.synchronizeCount == 0)
        }

        try await recording.finish()
        #expect(file.synchronizeCount == 1)
        #expect(file.closeCount == 1)
    }
}

private final class RecordingTestDelegate: NSObject, AVAssetWriterDelegate {}

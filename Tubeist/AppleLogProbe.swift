#if DEBUG
import AVFoundation
import Metal
import SwiftUI

/// A short, opt-in camera test. No microphone, files, account or network.
enum AppleLogProbe {
    static var isRequested: Bool { CommandLine.arguments.contains("-apple-log-probe") }

    static func run() throws -> String {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw CaptureSetupError.cameraPermissionDenied
        }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CaptureSetupError.noCamera
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: camera)
        let output = AVCaptureVideoDataOutput()
        session.sessionPreset = .inputPriority
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        guard session.canAddInput(input) else { throw CaptureSetupError.cannotAddVideoInput }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw CaptureSetupError.cannotAddVideoOutput }
        session.addOutput(output)
        output.alwaysDiscardsLateVideoFrames = true
        let rates = [60.0, 30.0]
        guard let fps = rates.first(where: { rate in
            [.appleLog, .HLG_BT2020].allSatisfy {
                camera.findFormat(frameRate: rate, colorSpace: $0, width: 3840, height: 2160) != nil
            }
        }) else { throw CaptureSetupError.formatUnavailable }

        let queue = DispatchQueue(label: "Tubeist.AppleLogProbe", qos: .userInitiated)
        var report = ["4K at \(Int(fps)) fps, HEVC 4:2:0 at 20 Mbps"]
        for mode in HDRCaptureMode.allCases {
            try Task.checkCancellation()
            let colorSpace = mode.colorSpace
            guard let format = camera.findFormat(frameRate: fps, colorSpace: colorSpace, width: 3840, height: 2160) else {
                throw CaptureSetupError.formatUnavailable
            }
            try camera.applyCaptureFormat(format, frameRate: fps, colorSpace: colorSpace)
            let receiver = try Receiver(mode: mode, fps: fps)
            output.setSampleBufferDelegate(receiver, queue: queue)
            session.startRunning()
            let duration = Double(receiver.totalFrames) / fps
            let finished = receiver.done.wait(timeout: .now() + duration + 5)
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
            guard finished == .success else { throw MediaEncodingError.invalid("Camera timed out") }
            report += try queue.sync { try receiver.finish() }
        }
        return report.joined(separator: "\n")
    }

    /// The serial capture queue owns all processing and drains before finish().
    private final class Receiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
        let done = DispatchSemaphore(value: 0)
        let luts: [AppleLogLUT]
        let grader: AppleLogGrader?
        let gpu: MTLCommandQueue
        let encoder: HEVCVideoEncoder
        let framesPerGrade: Int
        var totalFrames: Int { max(1, luts.count) * framesPerGrade }
        var count = 0, encoded = 0, dropped = 0
        var timings: [AppleLogLUT: [Double]] = [:]
        var error: Error?
        var inputSummary = ""

        init(mode: HDRCaptureMode, fps: Double) throws {
            guard let device = MTLCreateSystemDefaultDevice(), let gpu = device.makeCommandQueue(),
                  let library = device.makeDefaultLibrary() else { throw OutputPreviewError.unavailable }
            var cache: CVMetalTextureCache?
            guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
                throw OutputPreviewError.unavailable
            }
            luts = mode == .appleLog ? AppleLogLUT.allCases : []
            self.gpu = gpu
            framesPerGrade = Int(fps) + 10
            grader = mode == .appleLog ? try AppleLogGrader(library: library, cache: cache) : nil
            encoder = try HEVCVideoEncoder(width: 3840, height: 2160, frameRate: fps, bitrate: 20_000_000)
        }

        func captureOutput(_ output: AVCaptureOutput, didDrop sample: CMSampleBuffer, from connection: AVCaptureConnection) {
            if count > 0 && count < totalFrames { dropped += 1 }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard error == nil, count < totalFrames else { return }
            do {
                guard let input = sample.imageBuffer, CVPixelBufferGetWidth(input) == 3840,
                      CVPixelBufferGetHeight(input) == 2160 else { throw CaptureSetupError.formatUnavailable }
                if count == 0 {
                    let profile = CVBufferCopyAttachment(input, kCVImageBufferLogTransferFunctionKey, nil) as? String
                    let matrix = CVBufferCopyAttachment(input, kCVImageBufferYCbCrMatrixKey, nil) as? String
                    let type = withUnsafeBytes(of: CVPixelBufferGetPixelFormatType(input).bigEndian) {
                        String(decoding: $0, as: UTF8.self)
                    }
                    inputSummary = "\(profile ?? "HLG"), \(type), matrix \(matrix ?? "missing")"
                    print("APPLE_LOG_INPUT \(inputSummary)")
                }
                var pixels = input
                if let grader {
                    let lut = luts[count / framesPerGrade]
                    guard let commands = gpu.makeCommandBuffer() else { throw OutputPreviewError.unavailable }
                    let graded = try grader.encode(sample, lut: lut, into: commands).sample
                    commands.commit()
                    commands.waitUntilCompleted()
                    guard commands.status == .completed, let image = graded.imageBuffer,
                          graded.presentationTimeStamp == sample.presentationTimeStamp else {
                        throw MediaEncodingError.invalid("Grading failed")
                    }
                    pixels = image
                    if count % framesPerGrade >= 10 {
                        timings[lut, default: []].append((commands.gpuEndTime - commands.gpuStartTime) * 1000)
                    }
                }
                _ = try OutputPreviewArguments(pixelBuffer: pixels)
                try encoder.encode(pixels, presentationTime: sample.presentationTimeStamp,
                                   forceKeyframe: count % framesPerGrade == 0)
                count += 1
                try inspect(encoder.takeOutput())
                if count == totalFrames { done.signal() }
            } catch {
                self.error = error
                done.signal()
            }
        }

        func inspect(_ samples: [CMSampleBuffer]) throws {
            for sample in samples {
                guard let format = sample.formatDescription, format.mediaSubType.rawValue == kCMVideoCodecType_HEVC,
                      CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String,
                      CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String == kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String,
                      CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String == kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String,
                      CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_LogTransferFunction) == nil else {
                    throw MediaEncodingError.invalid("Unexpected HEVC HDR metadata")
                }
                encoded += 1
            }
        }

        func finish() throws -> [String] {
            if let error { throw error }
            try inspect(encoder.finish())
            guard encoded == count else { throw MediaEncodingError.invalid("Encoded \(encoded) of \(count) frames") }
            var lines = [inputSummary, "\(encoded)/\(count) HLG/BT.2020 HEVC frames, \(dropped) camera drops"]
            for lut in luts {
                guard let ms = timings[lut]?.sorted(), !ms.isEmpty else { continue }
                lines.append(String(format: "%@ GPU median %.2f ms, p95 %.2f ms",
                                    lut.title, ms[ms.count / 2], ms[ms.count * 95 / 100]))
            }
            return lines
        }
    }
}

struct AppleLogProbeView: View {
    @State private var message = "Checking HDR camera output in memory…"
    var body: some View {
        ScrollView {
            Text(message).font(.system(.caption, design: .monospaced)).padding()
        }
        .task {
            do {
                let worker = Task.detached { try AppleLogProbe.run() }
                let report = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                message = "PASS\n" + report
            } catch {
                message = "FAIL \(error.localizedDescription)"
            }
            print("APPLE_LOG_PROBE \(message)\nAPPLE_LOG_DONE")
        }
    }
}
#endif

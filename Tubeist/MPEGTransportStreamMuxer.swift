//
//  MPEGTransportStreamMuxer.swift
//  Tubeist
//
//  A focused HEVC/AAC MPEG-2 Transport Stream muxer for Tubeist's YouTube HLS
//  output. Continuity counters and the timestamp epoch intentionally survive
//  across media segments.
//

import Foundation

extension MPEGTransportStreamMuxer {
    /// Signal jumps in both the HLS playlist and the underlying TS. Adaptation-
    /// only packets leave every elementary-stream payload byte untouched.
    static func markingDiscontinuity(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count.isMultiple(of: packetSize) else {
            throw MPEGTransportStreamError.malformedSample("Invalid TS segment at discontinuity")
        }
        var result = Data()
        var seen = Set<UInt16>()
        let bytes = [UInt8](data)
        for offset in stride(from: 0, to: bytes.count, by: packetSize) {
            var packet = Array(bytes[offset..<(offset + packetSize)])
            guard bytes[offset] == 0x47 else {
                throw MPEGTransportStreamError.malformedSample("Invalid TS sync at discontinuity")
            }
            let pid = UInt16(bytes[offset + 1] & 0x1f) << 8 | UInt16(bytes[offset + 2])
            if pid != 0x1fff, seen.insert(pid).inserted {
                if packet[3] & 0x20 != 0, packet[4] >= 1, packet[4] <= 183 {
                    packet[5] |= 0x80
                } else if (pid == programAssociationPID || pid == programMapPID),
                          packet[3] & 0x30 == 0x10, packet.suffix(2).allSatisfy({ $0 == 0xff }) {
                    // Our program tables fit in one packet. Replace two stuffing
                    // bytes with an adaptation field, keeping PAT/PMT first.
                    packet[3] |= 0x20
                    packet = Array(packet.prefix(4)) + [1, 0x80] + Array(packet[4..<186])
                } else {
                    let counter = (packet[3] &+ 15) & 0x0f
                    result.append(contentsOf: [0x47, UInt8(pid >> 8), UInt8(pid & 255), 0x20 | counter, 183, 0x80])
                    result.append(Data(repeating: 0xff, count: packetSize - 6))
                }
            }
            result.append(contentsOf: packet)
        }
        return result
    }
}

enum MPEGTransportStreamError: LocalizedError, Equatable, CustomStringConvertible {
    case missingConfiguration(String)
    case malformedSample(String)
    case timestamp(String)

    var description: String {
        switch self {
        case .missingConfiguration(let detail): "Missing TS configuration: \(detail)"
        case .malformedSample(let detail): "Malformed TS sample: \(detail)"
        case .timestamp(let detail): "Invalid TS timestamp: \(detail)"
        }
    }

    var errorDescription: String? { description }
}

struct MPEGTransportStreamSegment: Sendable, Equatable {
    let data: Data
    let duration: Double
    let startsWithRandomAccess: Bool
    let firstPresentationTimestamp: UInt64
    let lastPresentationTimestamp: UInt64
}

struct MPEGTransportStreamMuxer {
    static let defaultServiceName = "Tubeist live stream"
    static let packetSize = 188
    private static let payloadCapacity = packetSize - 4
    static let programAssociationPID: UInt16 = 0x0000
    static let serviceDescriptionPID: UInt16 = 0x0011
    static let videoPID: UInt16 = 0x0100
    static let audioPID: UInt16 = 0x0101
    static let programMapPID: UInt16 = 0x1000

    private static let clockRate: Int64 = 90_000
    private static let initialTimestamp: Int64 = 90_000
    // PCR describes arrival time, while DTS is the decode deadline. Leave
    // 700 ms for receiver buffering, as in FFmpeg's default MPEG-TS muxing.
    // Subtract before 33-bit wrapping; the one-second initial epoch keeps the
    // first PCR positive. Media PTS/DTS and actual upload timing are unchanged.
    private static let decoderBufferMargin: Int64 = 63_000
    private static let timestampMask: UInt64 = (1 << 33) - 1
    private static let tableRepeatInterval: Int64 = 9_000

    private var continuityCounters: [UInt16: UInt8] = [:]
    private var timestampShift: Int64?
    private var lastDecodeTimeByTrack: [UInt32: Int64] = [:]
    private let serviceDescription: Data

    init(serviceName: String = Self.defaultServiceName) {
        // Freeze the title for this session; construct and checksum it only once.
        serviceDescription = Self.serviceDescriptionTable(serviceName: serviceName)
    }

    mutating func reset() {
        continuityCounters.removeAll(keepingCapacity: true)
        timestampShift = nil
        lastDecodeTimeByTrack.removeAll(keepingCapacity: true)
    }

    mutating func mux(
        _ segment: ISOBMFFMediaSegment,
        initialization: ISOBMFFInitialization
    ) throws -> MPEGTransportStreamSegment {
        // Compatibility adapter for archived Apple-writer fixtures. Live
        // streaming supplies encoded samples directly, without parsing MP4.
        guard let videoTrack = initialization.videoTrack,
              let hevc = videoTrack.hevc else {
            throw MPEGTransportStreamError.missingConfiguration("HEVC track and hvcC")
        }
        guard let audioTrack = initialization.audioTrack,
              let aac = audioTrack.aac else {
            throw MPEGTransportStreamError.missingConfiguration("AAC track and AudioSpecificConfig")
        }
        let samples = try segment.samples.map { sample in
            guard let track = initialization.tracks[sample.trackID],
                  let decodeTime = Int64(exactly: sample.decodeTime) else {
                throw MPEGTransportStreamError.timestamp("invalid source track or DTS")
            }
            return EncodedMediaSample(trackID: sample.trackID, kind: sample.kind, timescale: track.timescale,
                decodeTime: decodeTime, presentationTime: sample.presentationTime, duration: Int64(sample.duration),
                isRandomAccess: sample.isRandomAccess, data: sample.data)
        }
        return try mux(EncodedMediaSegment(samples: samples, hevc: hevc, aac: aac))
    }

    mutating func mux(_ segment: EncodedMediaSegment) throws -> MPEGTransportStreamSegment {
        var candidate = self
        let output = try candidate.makeSegment(segment)
        self = candidate
        return output
    }

    private mutating func makeSegment(_ segment: EncodedMediaSegment) throws -> MPEGTransportStreamSegment {
        let hevc = segment.hevc
        let aac = segment.aac
        guard !segment.samples.isEmpty else {
            throw MPEGTransportStreamError.malformedSample("empty media segment")
        }
        guard segment.samples.contains(where: { $0.kind == .video }),
              segment.samples.contains(where: { $0.kind == .audio }) else {
            throw MPEGTransportStreamError.malformedSample(
                "media segment must contain muxed video and audio"
            )
        }

        try validateMonotonicDecodeTimes(segment.samples)
        var encoded = try segment.samples.enumerated().map { order, sample in
            let decodeTime = try rescale(sample.decodeTime, from: sample.timescale)
            let presentationTime = try rescale(sample.presentationTime, from: sample.timescale)
            let duration = try rescale(sample.duration, from: sample.timescale)
            guard duration > 0 else {
                throw MPEGTransportStreamError.timestamp("sample duration rounded to zero")
            }
            return EncodedSample(
                order: order,
                source: sample,
                decodeTime: decodeTime,
                presentationTime: presentationTime,
                duration: duration
            )
        }

        if timestampShift == nil {
            let firstTimestamp = encoded.reduce(Int64.max) {
                min($0, $1.decodeTime, $1.presentationTime)
            }
            let (shift, overflow) = Self.initialTimestamp.subtractingReportingOverflow(firstTimestamp)
            guard !overflow else {
                throw MPEGTransportStreamError.timestamp("initial epoch overflow")
            }
            timestampShift = shift
        }
        guard let timestampShift else {
            throw MPEGTransportStreamError.timestamp("missing timestamp epoch")
        }

        encoded = try encoded.map { sample in
            let decodeTime = try shifted(sample.decodeTime, by: timestampShift)
            let presentationTime = try shifted(sample.presentationTime, by: timestampShift)
            return EncodedSample(
                order: sample.order,
                source: sample.source,
                decodeTime: decodeTime,
                presentationTime: presentationTime,
                duration: sample.duration
            )
        }
        encoded.sort {
            if $0.decodeTime != $1.decodeTime { return $0.decodeTime < $1.decodeTime }
            if $0.source.kind != $1.source.kind { return $0.source.kind == .video }
            return $0.order < $1.order
        }
        guard let firstVideo = encoded.first(where: { $0.source.kind == .video }),
              firstVideo.source.isRandomAccess else {
            throw MPEGTransportStreamError.malformedSample(
                "segment does not begin with a random-access video sample"
            )
        }

        var output = Data()
        // Allow for transport headers, a partial packet per sample and the
        // initial program tables. Data can still grow for extra tables and SEI.
        let sourceBytes = segment.samples.reduce(0) { $0 + $1.data.count }
        let estimatedPackets = sourceBytes / Self.payloadCapacity + segment.samples.count + 3
        output.reserveCapacity(estimatedPackets * Self.packetSize)
        appendProgramTables(to: &output)
        // One SDT per segment, as in FFmpeg's HLS output. Keep PAT/PMT first
        // as recommended by YouTube, and leave media timing/packetization alone.
        appendServiceDescription(to: &output)
        var nextTableTimestamp = encoded[0].decodeTime + Self.tableRepeatInterval

        for sample in encoded {
            if sample.decodeTime >= nextTableTimestamp {
                appendProgramTables(to: &output)
                nextTableTimestamp = sample.decodeTime + Self.tableRepeatInterval
            }

            switch sample.source.kind {
            case .video:
                guard sample.decodeTime >= Self.decoderBufferMargin else {
                    throw MPEGTransportStreamError.timestamp("video DTS precedes decoder buffering margin")
                }
                let elementaryStream = try annexB(
                    sample.source.data,
                    configuration: hevc,
                    prependParameterSets: sample.source.isRandomAccess
                )
                let pes = makePES(
                    streamID: 0xe0,
                    payload: elementaryStream,
                    presentationTime: UInt64(sample.presentationTime),
                    decodeTime: UInt64(sample.decodeTime),
                    unboundedLength: true
                )
                packetizePES(
                    pes,
                    pid: Self.videoPID,
                    randomAccess: sample.source.isRandomAccess,
                    pcr: UInt64(sample.decodeTime - Self.decoderBufferMargin),
                    into: &output
                )

            case .audio:
                let elementaryStream = try adtsFrame(sample.source.data, configuration: aac)
                let pes = makePES(
                    streamID: 0xc0,
                    payload: elementaryStream,
                    presentationTime: UInt64(sample.presentationTime),
                    decodeTime: nil,
                    unboundedLength: false
                )
                packetizePES(
                    pes,
                    pid: Self.audioPID,
                    randomAccess: false,
                    pcr: nil,
                    into: &output
                )
            }
        }

        guard let firstPresentation = encoded.map(\.presentationTime).min(),
              let lastPresentation = encoded.map({ $0.presentationTime + $0.duration }).max() else {
            throw MPEGTransportStreamError.malformedSample("empty encoded timeline")
        }
        return MPEGTransportStreamSegment(
            data: output,
            duration: segment.presentationDuration ?? Double(lastPresentation - firstPresentation) / Double(Self.clockRate),
            startsWithRandomAccess: true,
            firstPresentationTimestamp: UInt64(firstPresentation),
            lastPresentationTimestamp: UInt64(lastPresentation)
        )
    }
}

// MARK: - Elementary streams

private struct EncodedSample {
    let order: Int
    let source: EncodedMediaSample
    let decodeTime: Int64
    let presentationTime: Int64
    let duration: Int64
}

private extension MPEGTransportStreamMuxer {
    func annexB(
        _ sample: Data,
        configuration: HEVCDecoderConfiguration,
        prependParameterSets: Bool
    ) throws -> Data {
        let lengthSize = configuration.nalUnitLengthSize
        guard (1...4).contains(lengthSize) else {
            throw MPEGTransportStreamError.malformedSample("invalid HEVC NAL length size")
        }
        var units: [(type: UInt8, data: Data)] = []
        var cursor = 0
        while cursor < sample.count {
            guard lengthSize <= sample.count - cursor else {
                throw MPEGTransportStreamError.malformedSample("truncated HEVC NAL length")
            }
            var length = 0
            for byte in sample[cursor..<(cursor + lengthSize)] {
                guard length <= (Int.max >> 8) else {
                    throw MPEGTransportStreamError.malformedSample("HEVC NAL length overflow")
                }
                length = (length << 8) | Int(byte)
            }
            cursor += lengthSize
            guard length > 0, length <= sample.count - cursor else {
                throw MPEGTransportStreamError.malformedSample("HEVC NAL exceeds sample")
            }
            let unit = sample.subdata(in: cursor..<(cursor + length))
            guard let firstByte = unit.first else {
                throw MPEGTransportStreamError.malformedSample("empty HEVC NAL unit")
            }
            units.append(((firstByte >> 1) & 0x3f, unit))
            cursor += length
        }
        guard !units.isEmpty else {
            throw MPEGTransportStreamError.malformedSample("HEVC access unit has no NAL units")
        }

        // H.222.0 section 2.17.1 requires an AUD first in every HEVC access
        // unit carried in TS. VideoToolbox's MP4 samples can omit it. Match
        // FFmpeg's all-slice-types delimiter without changing picture data.
        let delimiters = units.filter { $0.type == 35 }
        guard delimiters.count <= 1 else {
            throw MPEGTransportStreamError.malformedSample("multiple HEVC access unit delimiters")
        }
        var output = Data([0, 0, 0, 1])
        output.append(delimiters.first?.data ?? Data([0x46, 0x01, 0x50]))
        func appendUnit(_ unit: Data) {
            output.append(contentsOf: [0, 0, 0, 1])
            output.append(unit)
        }
        var pendingSEI: [Data] = []
        if prependParameterSets {
            let inBandTypes = Set(units.map(\.type))
            let configuredSets: [(UInt8, [Data])] = [
                (32, configuration.videoParameterSets),
                (33, configuration.sequenceParameterSets),
                (34, configuration.pictureParameterSets),
            ]
            for (type, parameterSets) in configuredSets where !inBandTypes.contains(type) {
                parameterSets.forEach(appendUnit)
            }
            // Every sample already carries its own prefix SEI (Apple user
            // data), so match configured SEI by content rather than NAL type.
            let inBandUnits = Set(units.map(\.data))
            pendingSEI = configuration.prefixSEIUnits.filter { !inBandUnits.contains($0) }
        }
        for unit in units where unit.type != 35 {
            // Keep configured SEI after any in-band parameter sets.
            if !pendingSEI.isEmpty, !(32...34).contains(unit.type) {
                pendingSEI.forEach(appendUnit)
                pendingSEI.removeAll()
            }
            appendUnit(unit.data)
        }
        pendingSEI.forEach(appendUnit)
        return output
    }

    func adtsFrame(_ sample: Data, configuration: AACDecoderConfiguration) throws -> Data {
        guard !sample.isEmpty else {
            throw MPEGTransportStreamError.malformedSample("empty AAC access unit")
        }
        guard (1...4).contains(configuration.audioObjectType) else {
            throw MPEGTransportStreamError.malformedSample("AAC object type cannot be represented by ADTS")
        }
        let adtsSampleRates: [UInt32] = [
            96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000,
            22_050, 16_000, 12_000, 11_025, 8_000, 7_350,
        ]
        let frequency: UInt8
        if configuration.samplingFrequencyIndex < 13 {
            frequency = configuration.samplingFrequencyIndex
        } else if let index = adtsSampleRates.firstIndex(of: configuration.sampleRate) {
            frequency = UInt8(index)
        } else {
            throw MPEGTransportStreamError.malformedSample("AAC frequency cannot be represented by ADTS")
        }
        guard (1...7).contains(configuration.channelConfiguration) else {
            throw MPEGTransportStreamError.malformedSample("AAC channel layout cannot be represented by ADTS")
        }
        let frameLength = sample.count + 7
        guard frameLength <= 0x1fff else {
            throw MPEGTransportStreamError.malformedSample("AAC frame is too large for ADTS")
        }

        let profile = configuration.audioObjectType - 1
        let channels = configuration.channelConfiguration
        var output = Data([
            0xff,
            0xf1,
            (profile << 6) | (frequency << 2) | (channels >> 2),
            ((channels & 0x03) << 6) | UInt8((frameLength >> 11) & 0x03),
            UInt8((frameLength >> 3) & 0xff),
            UInt8((frameLength & 0x07) << 5) | 0x1f,
            0xfc,
        ])
        output.append(sample)
        return output
    }
}

// MARK: - Program tables

private extension MPEGTransportStreamMuxer {
    mutating func appendProgramTables(to output: inout Data) {
        output.append(psiPacket(pid: Self.programAssociationPID, section: programAssociationTable()))
        output.append(psiPacket(pid: Self.programMapPID, section: programMapTable()))
    }

    func programAssociationTable() -> Data {
        var section = Data([
            0x00,       // table_id
            0xb0, 0x0d, // section_syntax_indicator and section_length
            0x00, 0x01, // transport_stream_id
            0xc1,       // version 0, current_next_indicator
            0x00, 0x00, // section numbers
            0x00, 0x01, // program_number
            0xf0 | UInt8((Self.programMapPID >> 8) & 0x1f),
            UInt8(Self.programMapPID & 0xff),
        ])
        Self.appendCRC(to: &section)
        return section
    }

    func programMapTable() -> Data {
        let sectionLength = 9 + 5 + 5 + 4
        var section = Data([
            0x02, // table_id
            0xb0 | UInt8((sectionLength >> 8) & 0x0f),
            UInt8(sectionLength & 0xff),
            0x00, 0x01, // program_number
            0xc1,       // version 0, current_next_indicator
            0x00, 0x00, // section numbers
            0xe0 | UInt8((Self.videoPID >> 8) & 0x1f),
            UInt8(Self.videoPID & 0xff), // PCR_PID
            0xf0, 0x00, // program_info_length
            0x24,       // HEVC stream_type
            0xe0 | UInt8((Self.videoPID >> 8) & 0x1f),
            UInt8(Self.videoPID & 0xff),
            0xf0, 0x00,
            0x0f,       // AAC ADTS stream_type
            0xe0 | UInt8((Self.audioPID >> 8) & 0x1f),
            UInt8(Self.audioPID & 0xff),
            0xf0, 0x00,
        ])
        Self.appendCRC(to: &section)
        return section
    }

    static func serviceDescriptionTable(serviceName: String) -> Data {
        let provider = Data("Tubeist".utf8)
        // DVB strings use an encoding selector for non-ASCII text. The entire
        // service descriptor has a one-byte length, including both names.
        let cleaned = serviceName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let title = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.isEmpty ? defaultServiceName : title
        var encodedName = Data()
        if !name.utf8.allSatisfy({ $0 < 0x80 }) { encodedName.append(0x15) } // UTF-8
        let maximumNameBytes = 255 - 3 - provider.count
        for character in name {
            let bytes = String(character).utf8
            guard encodedName.count + bytes.count <= maximumNameBytes else { break }
            encodedName.append(contentsOf: bytes)
        }
        let descriptorLength = 3 + provider.count + encodedName.count
        let descriptorsLength = 2 + descriptorLength
        let sectionLength = 8 + 5 + descriptorsLength + 4
        var section = Data([
            0x42, // SDT for this transport stream
            0xf0 | UInt8(sectionLength >> 8), UInt8(sectionLength & 0xff),
            0x00, 0x01, // transport_stream_id, matching PAT
            0xc1, 0x00, 0x00, // version 0, current, section 0 of 0
            0xff, 0x01, 0xff, // original_network_id (FFmpeg default), reserved
            0x00, 0x01, // service_id, matching PAT/PMT program_number
            0xfc, // no EIT schedule/present-following information
            0x80 | UInt8(descriptorsLength >> 8), UInt8(descriptorsLength & 0xff), // running, no CA
            0x48, UInt8(descriptorLength), // service_descriptor
            0x01, UInt8(provider.count), // digital television service
        ])
        section.append(provider)
        section.append(UInt8(encodedName.count))
        section.append(encodedName)
        appendCRC(to: &section)
        return section
    }

    mutating func appendServiceDescription(to output: inout Data) {
        var cursor = 0
        while cursor < serviceDescription.count {
            let first = cursor == 0
            var packet = transportHeader(pid: Self.serviceDescriptionPID,
                                         payloadUnitStart: first, adaptationFieldControl: 1)
            if first { packet.append(0) } // pointer_field only on the first packet
            let count = min(Self.packetSize - packet.count, serviceDescription.count - cursor)
            packet.append(serviceDescription[cursor..<(cursor + count)])
            packet.append(Data(repeating: 0xff, count: Self.packetSize - packet.count))
            output.append(packet)
            cursor += count
        }
    }

    mutating func psiPacket(pid: UInt16, section: Data) -> Data {
        precondition(section.count + 1 <= 184)
        var packet = transportHeader(
            pid: pid,
            payloadUnitStart: true,
            adaptationFieldControl: 1
        )
        packet.append(0) // pointer_field
        packet.append(section)
        packet.append(Data(repeating: 0xff, count: Self.packetSize - packet.count))
        return packet
    }

    static func appendCRC(to section: inout Data) {
        var crc: UInt32 = 0xffff_ffff
        for byte in section {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 {
                crc = crc & 0x8000_0000 != 0
                    ? (crc << 1) ^ 0x04c1_1db7
                    : crc << 1
            }
        }
        section.append(contentsOf: [
            UInt8((crc >> 24) & 0xff),
            UInt8((crc >> 16) & 0xff),
            UInt8((crc >> 8) & 0xff),
            UInt8(crc & 0xff),
        ])
    }
}

// MARK: - PES and TS packets

private extension MPEGTransportStreamMuxer {
    func makePES(
        streamID: UInt8,
        payload: Data,
        presentationTime: UInt64,
        decodeTime: UInt64?,
        unboundedLength: Bool
    ) -> Data {
        let hasDecodeTime = decodeTime != nil && decodeTime != presentationTime
        let timestampBytes = hasDecodeTime ? 10 : 5
        let boundedLength = 3 + timestampBytes + payload.count
        let packetLength: UInt16 = unboundedLength || boundedLength > Int(UInt16.max)
            ? 0
            : UInt16(boundedLength)

        var pes = Data([0x00, 0x00, 0x01, streamID])
        pes.append(contentsOf: [UInt8(packetLength >> 8), UInt8(packetLength & 0xff)])
        pes.append(0x80) // MPEG-2 PES, no scrambling
        pes.append(hasDecodeTime ? 0xc0 : 0x80)
        pes.append(UInt8(timestampBytes))
        pes.append(contentsOf: encodedTimestamp(presentationTime, prefix: hasDecodeTime ? 0x03 : 0x02))
        if let decodeTime, hasDecodeTime {
            pes.append(contentsOf: encodedTimestamp(decodeTime, prefix: 0x01))
        }
        pes.append(payload)
        return pes
    }

    func encodedTimestamp(_ timestamp: UInt64, prefix: UInt8) -> [UInt8] {
        let value = timestamp & Self.timestampMask
        return [
            (prefix << 4) | UInt8((value >> 29) & 0x0e) | 0x01,
            UInt8((value >> 22) & 0xff),
            UInt8((value >> 14) & 0xfe) | 0x01,
            UInt8((value >> 7) & 0xff),
            UInt8((value << 1) & 0xfe) | 0x01,
        ]
    }

    mutating func packetizePES(
        _ pes: Data,
        pid: UInt16,
        randomAccess: Bool,
        pcr: UInt64?,
        into output: inout Data
    ) {
        var cursor = 0
        var firstPacket = true
        while cursor < pes.count {
            // Only the first packet carries the start flag and optional PCR.
            // Write all full continuation packets together, then stuff the tail.
            if !firstPacket, pes.count - cursor >= Self.payloadCapacity {
                let count = (pes.count - cursor) / Self.payloadCapacity
                appendPayloadPackets(pes, from: cursor, count: count, pid: pid, into: &output)
                cursor += count * Self.payloadCapacity
                continue
            }
            let packetPCR = firstPacket ? pcr : nil
            let packetRandomAccess = firstPacket && randomAccess
            let minimumAdaptationSize = packetPCR != nil ? 8 : (packetRandomAccess ? 2 : 0)
            let maximumPayloadSize = Self.payloadCapacity - minimumAdaptationSize
            let payloadSize = min(pes.count - cursor, maximumPayloadSize)
            let adaptationSize = Self.payloadCapacity - payloadSize
            let adaptationFieldControl: UInt8 = adaptationSize == 0 ? 1 : 3
            var packet = transportHeader(
                pid: pid,
                payloadUnitStart: firstPacket,
                adaptationFieldControl: adaptationFieldControl
            )
            if adaptationSize > 0 {
                appendAdaptationField(
                    totalSize: adaptationSize,
                    randomAccess: packetRandomAccess,
                    pcr: packetPCR,
                    to: &packet
                )
            }
            precondition(packet.count + payloadSize == Self.packetSize)
            output.append(packet)
            pes.withUnsafeBytes { bytes in
                let payload = UnsafeRawBufferPointer(rebasing: bytes[cursor..<(cursor + payloadSize)])
                output.append(contentsOf: payload)
            }
            cursor += payloadSize
            firstPacket = false
        }
    }

    /// One buffer growth and one continuity-counter update per run. Both
    /// buffers are borrowed only after the output has its final size for the run.
    mutating func appendPayloadPackets(
        _ pes: Data, from offset: Int, count: Int, pid: UInt16, into output: inout Data
    ) {
        let start = output.count
        output.count += count * Self.packetSize
        let pidHigh = UInt8((pid >> 8) & 0x1f)
        let pidLow = UInt8(pid & 0xff)
        var counter = continuityCounters[pid, default: 0]
        output.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            pes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                for index in 0..<count {
                    let packet = start + index * Self.packetSize
                    bytes[packet] = 0x47
                    bytes[packet + 1] = pidHigh
                    bytes[packet + 2] = pidLow
                    bytes[packet + 3] = 0x10 | counter
                    counter = (counter + 1) & 0x0f

                    let input = offset + index * Self.payloadCapacity
                    let payload = UnsafeRawBufferPointer(rebasing: source[input..<(input + Self.payloadCapacity)])
                    let target = UnsafeMutableRawBufferPointer(rebasing: bytes[(packet + 4)..<(packet + Self.packetSize)])
                    target.copyMemory(from: payload)
                }
            }
        }
        continuityCounters[pid] = counter
    }

    mutating func transportHeader(
        pid: UInt16,
        payloadUnitStart: Bool,
        adaptationFieldControl: UInt8
    ) -> Data {
        let continuityCounter = continuityCounters[pid, default: 0]
        continuityCounters[pid] = (continuityCounter + 1) & 0x0f
        return Data([
            0x47,
            (payloadUnitStart ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1f),
            UInt8(pid & 0xff),
            (adaptationFieldControl << 4) | continuityCounter,
        ])
    }

    func appendAdaptationField(
        totalSize: Int,
        randomAccess: Bool,
        pcr: UInt64?,
        to packet: inout Data
    ) {
        precondition(totalSize > 0)
        packet.append(UInt8(totalSize - 1))
        guard totalSize > 1 else { return }

        var flags: UInt8 = randomAccess ? 0x40 : 0x00
        if pcr != nil { flags |= 0x10 }
        packet.append(flags)
        var written = 2
        if let pcr {
            let base = pcr & Self.timestampMask
            packet.append(contentsOf: [
                UInt8((base >> 25) & 0xff),
                UInt8((base >> 17) & 0xff),
                UInt8((base >> 9) & 0xff),
                UInt8((base >> 1) & 0xff),
                UInt8((base & 0x01) << 7) | 0x7e,
                0x00,
            ])
            written += 6
        }
        if written < totalSize {
            packet.append(Data(repeating: 0xff, count: totalSize - written))
        }
    }
}

// MARK: - Timeline

private extension MPEGTransportStreamMuxer {
    mutating func validateMonotonicDecodeTimes(_ samples: [EncodedMediaSample]) throws {
        let grouped = Dictionary(grouping: samples, by: \.trackID)
        for (trackID, trackSamples) in grouped {
            let times = try trackSamples.map { try rescale($0.decodeTime, from: $0.timescale) }.sorted()
            guard let first = times.first, let last = times.last else { continue }
            guard zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else {
                throw MPEGTransportStreamError.timestamp(
                    "track \(trackID) contains repeated decode times"
                )
            }
            if let previous = lastDecodeTimeByTrack[trackID], first <= previous {
                throw MPEGTransportStreamError.timestamp(
                    "track \(trackID) decode time moved backwards or repeated"
                )
            }
            lastDecodeTimeByTrack[trackID] = last
        }
    }

    func rescale(_ value: Int64, from timescale: UInt32) throws -> Int64 {
        guard timescale > 0 else {
            throw MPEGTransportStreamError.timestamp("zero source timescale")
        }
        let divisor = Int64(timescale)
        let quotient = value / divisor
        let remainder = value % divisor
        let (whole, wholeOverflow) = quotient.multipliedReportingOverflow(by: Self.clockRate)
        let (partialNumerator, partialOverflow) = remainder.multipliedReportingOverflow(by: Self.clockRate)
        guard !wholeOverflow, !partialOverflow else {
            throw MPEGTransportStreamError.timestamp("timescale conversion overflow")
        }
        let partial = partialNumerator / divisor
        let (result, resultOverflow) = whole.addingReportingOverflow(partial)
        guard !resultOverflow else {
            throw MPEGTransportStreamError.timestamp("timescale conversion overflow")
        }
        return result
    }

    func shifted(_ timestamp: Int64, by shift: Int64) throws -> Int64 {
        let (result, overflow) = timestamp.addingReportingOverflow(shift)
        guard !overflow, result >= 0 else {
            throw MPEGTransportStreamError.timestamp("normalized timestamp is negative or overflowing")
        }
        return result
    }
}

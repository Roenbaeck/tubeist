import Foundation

/// Advises before Start when storage may run out. It never blocks Start: the
/// user can free space meanwhile, and a stream survives a full disk.
struct StorageForecast {
    static let minimumRecordingMinutes = 10
    let availableBytes: Int64
    let bitsPerSecond: Int

    /// Nil when iOS cannot tell. It reports zero for an unknown capacity.
    static func current(preset: Preset = Settings.selectedPreset) -> StorageForecast? {
        let values = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage, available > 0 else { return nil }
        return StorageForecast(availableBytes: available,
                               bitsPerSecond: preset.videoBitrate + preset.audioBitrate * preset.audioChannels)
    }

    func warning(recordsLocally: Bool, buffering: StreamBuffering) -> String? {
        guard bitsPerSecond > 0 else { return nil }
        let seconds = Double(availableBytes) * 8 / Double(bitsPerSecond)
        if recordsLocally {
            let minutes = Int(seconds / 60)
            guard minutes < Self.minimumRecordingMinutes else { return nil }
            let remaining = minutes < 1 ? "less than a minute" : "about \(minutes) minute\(minutes == 1 ? "" : "s")"
            return "This iPhone has space for \(remaining) of recording at the selected quality. Free up storage to record longer."
        }
        // Leave room for the footage itself and for other apps.
        guard buffering.preservesFootage, seconds < buffering.duration * 2 else { return nil }
        return "This iPhone may not have enough free storage to preserve \(buffering.rawValue) seconds of footage during slow uploads."
    }
}

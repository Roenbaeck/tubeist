//
//  YouTubeService.swift
//  Tubeist
//
//  YouTube Data API v3 integration for managing stream settings.
//  Handles OAuth2 authentication and broadcast/playlist management.
//

import Foundation
import Observation
import AuthenticationServices
import CryptoKit
import Security
import UIKit

// MARK: - Models

struct YouTubeBroadcast: Identifiable, Sendable, Equatable {
    let id: String
    var title: String
    var privacyStatus: String
    let boundStreamId: String?
    let scheduledStartTime: String?
    let actualStartTime: String?
    let publishedAt: String?
    var lifeCycleStatus: String?
    var enableDvr: Bool
    var latencyPreference: String
    var enableMonitorStream: Bool
    var broadcastStreamDelayMs: Int
    var enableEmbed: Bool
    var recordFromStart: Bool
    var enableAutoStart: Bool
    var enableAutoStop: Bool

    var selfDeclaredMadeForKids: Bool? = nil
    var thumbnailURL: String? = nil
    var isDefaultBroadcast: Bool = false
    var broadcastDescription: String? = nil
    var etag: String? = nil
    var categoryId: String? = nil
    var scheduledEndTime: String? = nil
    var closedCaptionsType: String? = nil
    var projection: String? = nil
    var mesh: String? = nil
    var stereoLayout: String? = nil
    var availabilityConfig: YouTubeBroadcastAvailability? = nil

    /// A local template, never a remote broadcast ID or a status-polling target.
    static func draft(for stream: YouTubeStream) -> YouTubeBroadcast {
        YouTubeBroadcast(
            id: "", title: "Tubeist live stream", privacyStatus: "private",
            boundStreamId: stream.id, scheduledStartTime: nil, actualStartTime: nil,
            publishedAt: nil, lifeCycleStatus: "draft", enableDvr: true,
            latencyPreference: "normal", enableMonitorStream: false,
            broadcastStreamDelayMs: 0, enableEmbed: false, recordFromStart: true,
            enableAutoStart: true, enableAutoStop: true, selfDeclaredMadeForKids: false
        )
    }

    var isLive: Bool { lifeCycleStatus == "live" }
    var isTesting: Bool { lifeCycleStatus == "testing" }
    var isStarting: Bool {
        lifeCycleStatus == "liveStarting" || lifeCycleStatus == "testStarting"
    }
    var isActive: Bool { isLive || isTesting || isStarting }

    var statusLabel: String {
        Self.label(for: lifeCycleStatus)
    }

    static func label(for status: String?) -> String {
        switch status {
        case "draft": return "Created when you start"
        case "ready": return "Ready"
        case "testing": return "Testing"
        case "testStarting": return "Starting test"
        case "live": return "Live"
        case "liveStarting": return "Starting live stream"
        case "complete": return "Complete"
        case "revoked": return "Revoked"
        case "created": return "Created"
        default: return status ?? "Unknown"
        }
    }

    var statusColor: String {
        switch lifeCycleStatus {
        case "live": return "red"
        case "liveStarting": return "red"
        case "testing": return "orange"
        case "testStarting": return "orange"
        case "ready": return "green"
        case "complete": return "gray"
        default: return "secondary"
        }
    }
}

struct YouTubePlaylist: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
}

struct YouTubeStream: Sendable, Equatable {
    let id: String
    let streamName: String
    let publishedAt: String?
    let ingestionType: String
    let ingestionAddress: String
    let backupIngestionAddress: String?
    var isReceiving: Bool = false
}

struct YouTubePlannedStreams: Sendable, Equatable {
    let streamTitle: String?
    let broadcasts: [YouTubeBroadcast]
    /// Broadcast IDs of listed streams that share a key or need a dedicated key.
    let needsOwnKey: Set<String>
    /// Stream ID to YouTube title, for read-only display and labels.
    let keyTitles: [String: String]

    init(streamTitle: String?, broadcasts: [YouTubeBroadcast],
         needsOwnKey: Set<String> = [], keyTitles: [String: String] = [:]) {
        self.streamTitle = streamTitle
        self.broadcasts = broadcasts
        self.needsOwnKey = needsOwnKey
        self.keyTitles = keyTitles
    }
}

struct BroadcastKeyFailure: Sendable, Equatable {
    let title: String
    let reason: String
}

struct BroadcastKeyAssignmentResult: Sendable, Equatable {
    let total: Int
    let moved: Int
    let alreadySet: Int
    let failures: [BroadcastKeyFailure]

    var summary: String {
        let headline = total == 0
            ? "No upcoming streams to set up."
            : "\(total) planned streams, each with its own key. \(moved) moved, \(alreadySet) already set up."
        return ([headline]
            + failures.map { "Could not give '\($0.title)' its own key: \($0.reason)." })
            .joined(separator: "\n")
    }
}

struct YouTubeStreamingPreparation: Sendable, Equatable {
    let endpoint: YouTubeHLSEndpoint
    let broadcast: YouTubeBroadcast
    let completionTarget: YouTubeBroadcastCompletionTarget?
    let healthTarget: YouTubeHealthTarget
    /// Non-blocking problems the user should check in YouTube Studio.
    var warnings: [String] = []
}

enum YouTubeBroadcastStatusSource: Equatable {
    case session(YouTubeHealthTarget)
    case savedKey(String)
}

/// Captured at Start; completion must never follow a later Settings selection.
struct YouTubeBroadcastCompletionTarget: Sendable, Equatable {
    let id: String
    let authorizationScope: String
}

/// Tubeist's saved template for the next broadcast on a particular reusable
/// YouTube stream. Saving this value is local-only; YouTube is mutated only as
/// part of the explicit Start preflight.
struct YouTubeBroadcastPreferences: Codable, Sendable, Equatable {
    let streamId: String
    var title: String
    var privacyStatus: String
    var enableDvr: Bool
    var latencyPreference: String
    var enableMonitorStream: Bool
    var broadcastStreamDelayMs: Int
    var enableEmbed: Bool
    var recordFromStart: Bool
    var enableAutoStart: Bool
    var enableAutoStop: Bool
    var playlistId: String?
    var selfDeclaredMadeForKids: Bool? = nil

    func applying(to broadcast: YouTubeBroadcast) -> YouTubeBroadcast {
        var updated = broadcast
        updated.title = title
        updated.privacyStatus = privacyStatus
        updated.enableDvr = enableDvr
        updated.latencyPreference = latencyPreference
        updated.enableMonitorStream = enableMonitorStream
        updated.broadcastStreamDelayMs = broadcastStreamDelayMs
        updated.enableEmbed = enableEmbed
        updated.recordFromStart = recordFromStart
        updated.enableAutoStart = enableAutoStart
        updated.enableAutoStop = enableAutoStop
        updated.selfDeclaredMadeForKids = selfDeclaredMadeForKids ?? broadcast.selfDeclaredMadeForKids
        return updated
    }
}

struct YouTubeListResponse<Item: Decodable & Sendable>: Decodable, Sendable {
    let items: [Item]
    let nextPageToken: String?
}

struct YouTubeChannelResource: Decodable, Sendable {
    struct Snippet: Decodable, Sendable { let title: String? }
    let id: String?
    let snippet: Snippet?
}

struct YouTubeLiveStreamResource: Decodable, Sendable {
    struct CDN: Decodable, Sendable {
        struct IngestionInfo: Decodable, Sendable {
            let streamName: String?
            let ingestionAddress: String?
            let backupIngestionAddress: String?
        }

        let ingestionType: String?
        let ingestionInfo: IngestionInfo?
    }

    struct Snippet: Decodable, Sendable {
        let publishedAt: String?
        let title: String?
    }

    struct Status: Decodable, Sendable {
        let streamStatus: String?
    }

    let id: String?
    let snippet: Snippet?
    let cdn: CDN?
    let status: Status?
}

struct YouTubeBroadcastResource: Decodable, Sendable {
    struct Snippet: Decodable, Sendable {
        struct Thumbnail: Decodable, Sendable {
            let url: String?
        }

        struct Thumbnails: Decodable, Sendable {
            let maxres: Thumbnail?
            let standard: Thumbnail?
            let high: Thumbnail?
            let medium: Thumbnail?
            let `default`: Thumbnail?

            var bestURL: String? {
                [maxres, standard, high, medium, `default`].lazy.compactMap { $0?.url }.first
            }
        }

        let title: String?
        let scheduledStartTime: String?
        let scheduledEndTime: String?
        let categoryId: String?
        let actualStartTime: String?
        let publishedAt: String?
        let thumbnails: Thumbnails?
        let isDefaultBroadcast: Bool?
        let description: String?
    }

    struct Status: Decodable, Sendable {
        let privacyStatus: String?
        let lifeCycleStatus: String?
        let selfDeclaredMadeForKids: Bool?
    }

    struct ContentDetails: Decodable, Sendable {
        struct MonitorStream: Codable, Sendable, Equatable {
            let enableMonitorStream: Bool?
            let broadcastStreamDelayMs: Int?
        }

        let boundStreamId: String?
        let enableDvr: Bool?
        let latencyPreference: String?
        let enableLowLatency: Bool?
        let monitorStream: MonitorStream?
        let enableEmbed: Bool?
        let recordFromStart: Bool?
        let enableAutoStart: Bool?
        let enableAutoStop: Bool?
        let closedCaptionsType: String?
        let enableClosedCaptions: Bool?
        let projection: String?
        let mesh: String?
        let stereoLayout: String?
        let availabilityConfig: YouTubeBroadcastAvailability?
    }

    let id: String?
    let snippet: Snippet?
    let status: Status?
    let contentDetails: ContentDetails?
    let etag: String?

    var broadcast: YouTubeBroadcast? {
        guard let id, let snippet else {
            return nil
        }
        let latencyPreference: String = {
            if let preference = contentDetails?.latencyPreference,
               ["normal", "low", "ultraLow"].contains(preference) {
                return preference
            }
            if contentDetails?.enableLowLatency == true {
                return "low"
            }
            return "normal"
        }()
        return YouTubeBroadcast(
            id: id,
            title: snippet.title ?? "",
            privacyStatus: status?.privacyStatus ?? "public",
            boundStreamId: contentDetails?.boundStreamId,
            scheduledStartTime: snippet.scheduledStartTime,
            actualStartTime: snippet.actualStartTime,
            publishedAt: snippet.publishedAt,
            lifeCycleStatus: status?.lifeCycleStatus,
            enableDvr: contentDetails?.enableDvr ?? true,
            latencyPreference: latencyPreference,
            enableMonitorStream: contentDetails?.monitorStream?.enableMonitorStream ?? false,
            broadcastStreamDelayMs: contentDetails?.monitorStream?.broadcastStreamDelayMs ?? 0,
            enableEmbed: contentDetails?.enableEmbed ?? true,
            recordFromStart: contentDetails?.recordFromStart ?? true,
            enableAutoStart: contentDetails?.enableAutoStart ?? true,
            enableAutoStop: contentDetails?.enableAutoStop ?? true,
            selfDeclaredMadeForKids: status?.selfDeclaredMadeForKids,
            thumbnailURL: snippet.thumbnails?.bestURL,
            isDefaultBroadcast: snippet.isDefaultBroadcast ?? false,
            broadcastDescription: snippet.description,
            etag: etag,
            categoryId: snippet.categoryId,
            scheduledEndTime: snippet.scheduledEndTime,
            closedCaptionsType: contentDetails?.closedCaptionsType ?? contentDetails?.enableClosedCaptions.map {
                $0 ? "closedCaptionsHttpPost" : "closedCaptionsDisabled"
            },
            projection: contentDetails?.projection,
            mesh: contentDetails?.mesh,
            stereoLayout: contentDetails?.stereoLayout,
            availabilityConfig: contentDetails?.availabilityConfig
        )
    }
}

struct YouTubeBroadcastAvailability: Codable, Equatable, Sendable {
    struct Interval: Codable, Equatable, Sendable {
        let startTime: String?
        let endTime: String?
    }
    struct GlobalConfig: Codable, Equatable, Sendable {
        let excludedRegionCodes: [String]?
        let interval: Interval?
    }
    struct RegionInterval: Codable, Equatable, Sendable {
        let regionCode: String?
        let interval: Interval?
    }
    struct RegionsConfig: Codable, Equatable, Sendable {
        let regionIntervals: [RegionInterval]?
    }
    let globalConfig: GlobalConfig?
    let regionsConfig: RegionsConfig?
}

// YouTube replaces the writable fields of each part named in a PUT.
private struct YouTubeBroadcastUpdate: Encodable {
    struct Status: Encodable, Equatable {
        let privacyStatus: String
        let selfDeclaredMadeForKids: Bool?
    }

    struct ContentDetails: Encodable, Equatable {
        let enableDvr: Bool
        let latencyPreference: String
        let monitorStream: YouTubeBroadcastResource.ContentDetails.MonitorStream
        let enableEmbed: Bool
        let recordFromStart: Bool
        let enableAutoStart: Bool
        let enableAutoStop: Bool
        let closedCaptionsType: String?
        let projection: String?
        let mesh: String?
        let stereoLayout: String?
        let availabilityConfig: YouTubeBroadcastAvailability?
    }

    let id: String
    var snippet: [String: String]?
    var status: Status?
    var contentDetails: ContentDetails?

    var parts: [String] {
        [snippet == nil ? nil : "snippet", status == nil ? nil : "status",
         contentDetails == nil ? nil : "contentDetails"].compactMap { $0 }
    }

    init(_ broadcast: YouTubeBroadcast) {
        id = broadcast.id
        snippet = ["title": broadcast.title, "description": broadcast.broadcastDescription,
                   "categoryId": broadcast.categoryId, "scheduledStartTime": broadcast.scheduledStartTime,
                   "scheduledEndTime": broadcast.scheduledEndTime].compactMapValues { $0 }
        status = Status(privacyStatus: broadcast.privacyStatus, selfDeclaredMadeForKids: broadcast.selfDeclaredMadeForKids)
        contentDetails = ContentDetails(
            enableDvr: broadcast.enableDvr, latencyPreference: broadcast.latencyPreference,
            monitorStream: .init(enableMonitorStream: broadcast.enableMonitorStream,
                                 broadcastStreamDelayMs: broadcast.broadcastStreamDelayMs),
            enableEmbed: broadcast.enableEmbed, recordFromStart: broadcast.recordFromStart,
            enableAutoStart: broadcast.enableAutoStart, enableAutoStop: broadcast.enableAutoStop,
            closedCaptionsType: broadcast.closedCaptionsType, projection: broadcast.projection,
            mesh: broadcast.mesh, stereoLayout: broadcast.stereoLayout,
            availabilityConfig: broadcast.availabilityConfig)
    }

    init(from original: YouTubeBroadcast, to updated: YouTubeBroadcast) {
        self.init(updated)
        let previous = Self(original)
        if snippet == previous.snippet { snippet = nil }
        if status == previous.status { status = nil }
        if contentDetails == previous.contentDetails { contentDetails = nil }
    }
}

struct YouTubePlaylistResource: Decodable, Sendable {
    struct Snippet: Decodable, Sendable {
        let title: String?
    }

    let id: String?
    let snippet: Snippet?
}

struct YouTubeIdentifierResource: Decodable, Sendable {
    let id: String?
}

struct YouTubeTokenResponse: Decodable, Sendable {
    let accessToken: String?
    let refreshToken: String?
    let expiresIn: Int?
    let error: String?
    let errorDescription: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case error
        case errorDescription = "error_description"
        case scope
    }
}

protocol YouTubeTokenStoring {
    var accessToken: String? { get }
    var refreshToken: String? { get }
    var expiry: Date? { get set }

    func setAccessToken(_ value: String?) throws
    func setRefreshToken(_ value: String?) throws
    func clearAuthorization() throws
}

struct SettingsYouTubeTokenStore: YouTubeTokenStoring {
    var accessToken: String? { Settings.youtubeAccessToken }
    var refreshToken: String? { Settings.youtubeRefreshToken }
    var expiry: Date? {
        get { Settings.youtubeTokenExpiry }
        nonmutating set { Settings.youtubeTokenExpiry = newValue }
    }

    func setAccessToken(_ value: String?) throws {
        try Settings.setYouTubeAccessToken(value)
    }

    func setRefreshToken(_ value: String?) throws {
        try Settings.setYouTubeRefreshToken(value)
    }

    func clearAuthorization() throws {
        try Settings.clearYouTubeAuthorization()
    }
}

enum YouTubeStreamDiscovery {
    static func findStream(in data: Data, matchingStreamKey streamKey: String) throws -> YouTubeStream {
        guard let response = try? JSONDecoder().decode(
            YouTubeListResponse<YouTubeLiveStreamResource>.self,
            from: data
        ) else {
            throw YouTubeError.invalidResponse
        }

        return try findStream(in: response.items, matchingStreamKey: streamKey)
    }

    static func findStream(
        in items: [YouTubeLiveStreamResource],
        matchingStreamKey streamKey: String
    ) throws -> YouTubeStream {
        var matchingStreams: [YouTubeStream] = []
        var foundMatchingKey = false

        for item in items {
            guard let cdn = item.cdn,
                  let ingestionInfo = cdn.ingestionInfo,
                  let streamName = ingestionInfo.streamName,
                  streamName == streamKey else {
                continue
            }
            foundMatchingKey = true
            guard let ingestionType = cdn.ingestionType,
                  let ingestionAddress = ingestionInfo.ingestionAddress,
                  let id = item.id else {
                continue
            }
            matchingStreams.append(YouTubeStream(
                id: id,
                streamName: streamName,
                publishedAt: item.snippet?.publishedAt,
                ingestionType: ingestionType,
                ingestionAddress: ingestionAddress,
                backupIngestionAddress: ingestionInfo.backupIngestionAddress,
                isReceiving: item.status?.streamStatus == "active"
            ))
        }

        if let newest = matchingStreams.max(by: { lhs, rhs in
            let lhsDate = lhs.publishedAt.flatMap(YouTubeTimestamp.parse) ?? .distantPast
            let rhsDate = rhs.publishedAt.flatMap(YouTubeTimestamp.parse) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            return lhs.id < rhs.id
        }) {
            return newest
        }

        throw foundMatchingKey ? YouTubeError.invalidResponse : YouTubeError.noStreamFound
    }

    static func hlsEndpoint(for stream: YouTubeStream) throws -> YouTubeHLSEndpoint {
        guard stream.ingestionType.lowercased() == "hls" else {
            throw YouTubeError.incompatibleIngestionType(stream.ingestionType)
        }
        guard let url = URL(string: stream.ingestionAddress) else {
            throw YouTubeError.invalidIngestionAddress
        }
        do {
            return try YouTubeHLSEndpoint(url)
        } catch {
            throw YouTubeError.invalidIngestionAddress
        }
    }
}

enum YouTubeTimestamp {
    static func parse(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        return ISO8601DateFormatter().date(from: value)
    }
}

/// Which upcoming (ready/created) broadcasts discovery may adopt. Active
/// broadcasts are always eligible.
enum YouTubeUpcomingPolicy: Sendable, Equatable {
    case any
    /// Only the upcoming broadcast with this ID (nil admits none).
    case only(String?)
}

enum YouTubeBroadcastDiscovery {
    static func selectCurrentOrUpcoming(
        from broadcasts: [YouTubeBroadcast],
        upcoming: YouTubeUpcomingPolicy = .any
    ) -> YouTubeBroadcast? {
        let eligible = broadcasts.filter {
            if $0.isActive { return true }
            guard $0.lifeCycleStatus == "ready" || $0.lifeCycleStatus == "created" else { return false }
            switch upcoming {
            case .any: return true
            case .only(let id): return id != nil && $0.id == id
            }
        }
        let active = eligible.filter(\.isActive)
        if let current = active.max(by: isOlder) {
            return current
        }
        // Prefer a ready event over an unconfigured upcoming broadcast.
        let ready = eligible.filter { $0.lifeCycleStatus == "ready" }
        if let upcoming = ready.max(by: isOlder) {
            return upcoming
        }
        return eligible.max(by: isOlder)
    }

    private static func isOlder(_ lhs: YouTubeBroadcast, _ rhs: YouTubeBroadcast) -> Bool {
        let lhsDate = recencyDate(for: lhs)
        let rhsDate = recencyDate(for: rhs)
        if lhsDate != rhsDate {
            return (lhsDate ?? .distantPast) < (rhsDate ?? .distantPast)
        }

        let lhsPriority = statusPriority(lhs.lifeCycleStatus)
        let rhsPriority = statusPriority(rhs.lifeCycleStatus)
        if lhsPriority != rhsPriority {
            return lhsPriority < rhsPriority
        }
        return lhs.id < rhs.id
    }

    private static func recencyDate(for broadcast: YouTubeBroadcast) -> Date? {
        [
            broadcast.actualStartTime,
            broadcast.scheduledStartTime,
            broadcast.publishedAt,
        ]
        .compactMap { $0 }
        .compactMap(YouTubeTimestamp.parse)
        .first
    }

    private static func statusPriority(_ status: String?) -> Int {
        switch status {
        case "live": return 5
        case "liveStarting": return 4
        case "testing": return 3
        case "testStarting": return 2
        case "ready": return 1
        case "created": return 0
        default: return -2
        }
    }
}

/// Stores identifiers only. OAuth grants isolate Google/Brand accounts; hashes
/// keep refresh tokens and stream keys out of UserDefaults and diagnostics.
@MainActor
final class YouTubeDiscoveryCache {
    static let shared = YouTubeDiscoveryCache(defaults: .standard)
    private let defaults: UserDefaults?
    private var identifiers: [String: String]
    var preparations: [String: Task<YouTubeStreamingPreparation, Error>] = [:]
    var streamSetups: [String: Task<YouTubeStream, Error>] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        identifiers = defaults?.dictionary(forKey: "YouTubeDiscoveryIDs") as? [String: String] ?? [:]
    }

    static func scope(refreshToken: String) -> String {
        SHA256.hash(data: Data(refreshToken.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func key(scope: String, streamKey: String) -> String {
        scope + "/" + SHA256.hash(data: Data(streamKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func id(_ kind: String, for key: String) -> String? { identifiers[key + "/" + kind] }

    func setID(_ value: String?, kind: String, for key: String) {
        identifiers[key + "/" + kind] = value
        defaults?.set(identifiers, forKey: "YouTubeDiscoveryIDs")
    }

    /// Broadcasts this phone created, across all of its stream keys.
    func rememberedCreatedBroadcastIDs(scope: String) -> Set<String> {
        Set(identifiers.filter { $0.key.hasPrefix(scope + "/") && $0.key.hasSuffix("/createdBroadcast") }.values)
    }

    func clear(scope: String) {
        for (key, task) in preparations where key.hasPrefix(scope + "/") { task.cancel() }
        streamSetups[scope]?.cancel()
        identifiers = identifiers.filter { !$0.key.hasPrefix(scope + "/") }
        defaults?.set(identifiers, forKey: "YouTubeDiscoveryIDs")
    }
}

/// The upcoming broadcasts "New stream" discovery read, so the phone-key
/// check needs no extra request when discovery read every page.
@MainActor
final class PhoneKeyScan {
    var upcoming: [YouTubeBroadcast] = []
    var upcomingComplete = false
}

// MARK: - YouTubeService

@Observable
@MainActor
final class YouTubeService {
    var isSignedIn: Bool = false
    private(set) var isLoading: Bool = false
    var errorMessage: String?
    private var channelName: String?
    private var channelAuthorizationScope: String?
    private var channelLookupGeneration = UUID()
    // Last authorization this service read. Settings redraws compare against
    // it instead of reading the Keychain and hashing the refresh token.
    private var currentAuthorizationScope: String?

    var authorizedChannelName: String? {
        guard let channelAuthorizationScope,
              channelAuthorizationScope == currentAuthorizationScope else { return nil }
        return channelName
    }

    private var loadingOperationCount = 0
    private let requestExecutor: YouTubeAPIRequestExecutor
    private let diagnostics: YouTubeDiagnostics
    private var tokenStore: any YouTubeTokenStoring
    private let discoveryCache: YouTubeDiscoveryCache
    private let now: @Sendable () -> Date
    /// A random index below the given count; tests inject a fixed one.
    private let randomIndex: @Sendable (Int) -> Int
    /// Waits between checks for a just-moved key; tests inject no wait.
    private let sleep: @Sendable (Duration) async throws -> Void
    private var authenticationSession: ASWebAuthenticationSession?
    private var tokenRefresh: (scope: String, task: Task<String, Error>)?

    init(
        transport: any YouTubeAPITransport = URLSessionYouTubeAPITransport(),
        tokenStore: any YouTubeTokenStoring = SettingsYouTubeTokenStore(),
        discoveryCache: YouTubeDiscoveryCache = .shared,
        now: @escaping @Sendable () -> Date = Date.init,
        diagnostics: YouTubeDiagnostics = YouTubeDiagnostics(),
        randomIndex: @escaping @Sendable (Int) -> Int = { Int.random(in: 0..<$0) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        requestExecutor = YouTubeAPIRequestExecutor(transport: transport, diagnostics: diagnostics)
        self.diagnostics = diagnostics
        self.tokenStore = tokenStore
        self.discoveryCache = discoveryCache
        self.now = now
        self.randomIndex = randomIndex
        self.sleep = sleep
        isSignedIn = tokenStore.refreshToken != nil
    }

    private func beginLoading() {
        loadingOperationCount += 1
        isLoading = true
        errorMessage = nil
    }

    private func endLoading() {
        loadingOperationCount = max(0, loadingOperationCount - 1)
        isLoading = loadingOperationCount > 0
    }

    private func matchingSelection(
        on page: [YouTubeBroadcastResource], streamKey: String, token: String,
        upcoming: YouTubeUpcomingPolicy = .any
    ) async throws -> (broadcast: YouTubeBroadcast, stream: YouTubeStream)? {
        let broadcasts = page.compactMap(\.broadcast).filter {
            $0.isActive || $0.lifeCycleStatus == "ready" || $0.lifeCycleStatus == "created"
        }
        let streamIDs = Set(broadcasts.compactMap(\.boundStreamId).filter { !$0.isEmpty })
        guard !streamIDs.isEmpty else { return nil }

        // A broadcast page contains at most 50 distinct bound stream IDs.
        // Resolve only these streams, rather than enumerating the channel's history.
        var components = URLComponents(string: "\(YOUTUBE_API_BASE)/liveStreams")!
        components.queryItems = [
            URLQueryItem(name: "part", value: "cdn,snippet,status"),
            URLQueryItem(name: "id", value: streamIDs.sorted().joined(separator: ",")),
            URLQueryItem(name: "maxResults", value: "50"),
        ]
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw YouTubeError.invalidResponse }
        let resources: YouTubeListResponse<YouTubeLiveStreamResource> = try await apiGet(
            url: url.absoluteString, token: token, operation: .streams
        )
        let matches = resources.items.filter {
            guard let id = $0.id, streamIDs.contains(id) else { return false }
            return $0.cdn?.ingestionInfo?.streamName == streamKey
        }
        diagnostics.log("YouTube stream discovery: \(resources.items.count) streams; \(matches.count) match the configured key", .debug)
        let matchingIDs = Set(matches.compactMap(\.id))
        let matchingBroadcasts = broadcasts.filter {
            $0.boundStreamId.map { matchingIDs.contains($0) } == true
        }
        diagnostics.log("YouTube broadcast discovery: \(page.count) broadcasts; \(matchingBroadcasts.count) bound to the matching stream", .debug)
        guard let broadcast = YouTubeBroadcastDiscovery.selectCurrentOrUpcoming(from: matchingBroadcasts, upcoming: upcoming) else {
            return nil
        }
        let stream = try YouTubeStreamDiscovery.findStream(
            in: matches.filter { $0.id == broadcast.boundStreamId }, matchingStreamKey: streamKey
        )
        return (broadcast, stream)
    }

    // MARK: - OAuth2 Authentication

    func signIn() async {
        diagnostics.log("YouTube OAuth: starting sign-in (shared browser session; consent requested)", .debug)
        guard YOUTUBE_CLIENT_ID != "YOUR_GOOGLE_OAUTH2_CLIENT_ID" else {
            errorMessage = "YouTube Client ID not configured in Constants.swift"
            LOG("YouTube Client ID not configured", level: .error)
            return
        }

        authenticationSession?.cancel()
        authenticationSession = nil

        let codeVerifier: String
        let oauthState: String
        do {
            codeVerifier = try generateCodeVerifier()
            oauthState = try generateRandomURLSafeString(byteCount: 32)
        } catch {
            errorMessage = error.localizedDescription
            LOG("YouTube sign-in could not generate secure random data", level: .error)
            return
        }
        let codeChallenge = generateCodeChallenge(from: codeVerifier)

        var components = URLComponents(string: YOUTUBE_AUTH_URL)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: YOUTUBE_CLIENT_ID),
            URLQueryItem(name: "redirect_uri", value: YOUTUBE_REDIRECT_URI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: YOUTUBE_SCOPES),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: oauthState),
        ]

        guard let authURL = components.url else {
            errorMessage = "Failed to construct auth URL"
            return
        }

        do {
            let callbackURL = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    let continuationGate = AuthenticationContinuation(continuation)
                    let session = ASWebAuthenticationSession(
                        url: authURL,
                        callbackURLScheme: YOUTUBE_REDIRECT_SCHEME
                    ) { url, error in
                        if let error = error {
                            continuationGate.resume(throwing: error)
                        } else if let url = url {
                            continuationGate.resume(returning: url)
                        } else {
                            continuationGate.resume(throwing: YouTubeError.authFailed("No URL returned"))
                        }
                    }
                    session.prefersEphemeralWebBrowserSession = false
                    session.presentationContextProvider = ASWebAuthPresentationContext.shared
                    authenticationSession = session
                    guard session.start() else {
                        authenticationSession = nil
                        continuationGate.resume(
                            throwing: YouTubeError.authFailed("Could not start the authentication session")
                        )
                        return
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.authenticationSession?.cancel()
                    self?.authenticationSession = nil
                }
            }
            authenticationSession = nil

            let callbackComponents = URLComponents(
                url: callbackURL,
                resolvingAgainstBaseURL: false
            )
            guard callbackComponents?.queryItems?.first(where: { $0.name == "state" })?.value == oauthState else {
                throw YouTubeError.authFailed("The authentication response could not be verified")
            }
            if let callbackError = callbackComponents?.queryItems?.first(where: { $0.name == "error" })?.value {
                throw YouTubeError.authFailed(callbackError)
            }

            guard let code = callbackComponents?.queryItems?
                .first(where: { $0.name == "code" })?.value else {
                throw YouTubeError.authFailed("No authorization code received")
            }

            diagnostics.log("YouTube OAuth: callback verified; authorization code received", .debug)
            try await exchangeCodeForTokens(code: code, codeVerifier: codeVerifier)
            clearAuthorizedChannel()
            isSignedIn = true
            errorMessage = nil
            LOG("Signed in to YouTube successfully", level: .debug)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            authenticationSession = nil
            LOG("YouTube sign-in cancelled by user", level: .debug)
        } catch {
            authenticationSession = nil
            let message = YouTubeDiagnostics.text(error.localizedDescription, secrets: [
                codeVerifier, oauthState, tokenStore.accessToken ?? "", tokenStore.refreshToken ?? "",
            ])
            errorMessage = message
            LOG("YouTube sign-in failed: \(message)", level: .error)
        }
    }

    @discardableResult
    func signOut() -> Bool {
        authenticationSession?.cancel()
        authenticationSession = nil
        tokenRefresh?.task.cancel()
        tokenRefresh = nil
        do {
            let scope = try? authorizationScope()
            try tokenStore.clearAuthorization()
            if let scope { discoveryCache.clear(scope: scope) }
            clearAuthorizedChannel()
            isSignedIn = false
            errorMessage = nil
            LOG("Signed out of YouTube", level: .debug)
            return true
        } catch {
            errorMessage = "Could not remove YouTube authorization: \(error.localizedDescription)"
            LOG("Could not remove YouTube authorization from Keychain", level: .error)
            return false
        }
    }

    // MARK: - Token Management

    private func exchangeCodeForTokens(code: String, codeVerifier: String) async throws {
        let body: [String: String] = [
            "code": code,
            "client_id": YOUTUBE_CLIENT_ID,
            "redirect_uri": YOUTUBE_REDIRECT_URI,
            "grant_type": "authorization_code",
            "code_verifier": codeVerifier,
        ]

        let tokenData = try await postForm(url: YOUTUBE_TOKEN_URL, body: body, operation: .exchangeCode)
        try parseAndStoreTokens(from: tokenData, operation: .exchangeCode)
    }

    private func performAccessTokenRefresh(refreshToken: String, scope: String) async throws -> String {
        try Task.checkCancellation()
        let body: [String: String] = [
            "client_id": YOUTUBE_CLIENT_ID,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token",
        ]

        let tokenData = try await postForm(url: YOUTUBE_TOKEN_URL, body: body, operation: .refreshToken)
        // Settings and status monitoring share the store, but own separate
        // refresh tasks. Check the original grant in the same turn as the write.
        try checkAuthorization(scope)
        try parseAndStoreTokens(from: tokenData, operation: .refreshToken)
        guard let token = tokenStore.accessToken else {
            throw YouTubeError.tokenRefreshFailed
        }
        return token
    }

    private func refreshAccessToken() async throws -> String {
        try Task.checkCancellation()
        guard let refreshToken = tokenStore.refreshToken else { throw YouTubeError.notSignedIn }
        let scope = YouTubeDiscoveryCache.scope(refreshToken: refreshToken)
        let task: Task<String, Error>
        if let pending = tokenRefresh, pending.scope == scope, !pending.task.isCancelled {
            task = pending.task
        } else {
            tokenRefresh?.task.cancel()
            task = Task { @MainActor in
                try await self.performAccessTokenRefresh(refreshToken: refreshToken, scope: scope)
            }
            tokenRefresh = (scope, task)
        }
        defer { if tokenRefresh?.task == task { tokenRefresh = nil } }
        let token = try await task.value
        try checkAuthorization(scope)
        return token
    }

    private func parseAndStoreTokens(from data: Data, operation: YouTubeAPIOperation) throws {
        let response = try requestExecutor.decode(YouTubeTokenResponse.self, from: data, operation: operation)
        if let error = response.error {
            let description = response.errorDescription ?? error
            throw YouTubeError.authFailed(description)
        }
        guard let accessToken = response.accessToken else {
            throw YouTubeError.invalidResponse
        }
        let expiresIn = response.expiresIn ?? 3600

        // Refresh token is only returned on initial authorization, not on refresh
        if let refreshToken = response.refreshToken {
            try tokenStore.setRefreshToken(refreshToken)
        }
        try tokenStore.setAccessToken(accessToken)
        tokenStore.expiry = now().addingTimeInterval(TimeInterval(expiresIn - 60))
        let granted = response.scope.map { Set($0.split(separator: " ").map(String.init)) }
        let requested = Set(YOUTUBE_SCOPES.split(separator: " ").map(String.init))
        let scopeStatus = granted.map { requested.isSubset(of: $0) ? "all requested scopes granted" : "some requested scopes missing" }
            ?? "granted scopes not returned"
        diagnostics.log("YouTube \(operation.rawValue): credentials stored; refresh token present=\(tokenStore.refreshToken != nil); \(scopeStatus)", .debug)
    }

    private func getValidAccessToken() async throws -> String {
        if let token = tokenStore.accessToken,
           let expiry = tokenStore.expiry,
           now() < expiry {
            return token
        }
        return try await refreshAccessToken()
    }

    // MARK: - YouTube API: Streams

    /// The extra channel lookup identifies the signed-in channel in Settings.
    /// It must not prevent normal discovery or change streaming preflight.
    func loadSettingsConfiguration(forStreamKey streamKey: String) async throws
        -> (broadcast: YouTubeBroadcast, playlists: [YouTubePlaylist]) {
        beginLoading()
        defer { endLoading() }
        diagnostics.log("YouTube Settings: loading configuration; saved authorization present=\(tokenStore.refreshToken != nil)", .debug)
        let scope = try authorizationScope()
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        try await fetchAuthorizedChannel(token: token, scope: scope, streamKey: streamKey)
        try checkAuthorization(scope)
        let selection = try await selectedBroadcast(forStreamKey: streamKey)
        let broadcast = selection.broadcast ?? .draft(for: selection.stream)
        let playlists = try await listPlaylists()
        diagnostics.log("YouTube Settings: configuration loaded; broadcast=\(YouTubeDiagnostics.text(broadcast.statusLabel)); \(playlists.count) playlists", .info)
        return (broadcast, playlists)
    }

    /// Read-only Settings: the broadcast a running stream uses, found by its ID,
    /// with the YouTube title of the key it is bound to (never the key itself).
    func loadBroadcastInUse(id: String) async throws
        -> (broadcast: YouTubeBroadcast, playlists: [YouTubePlaylist], keyTitle: String?) {
        beginLoading()
        defer { endLoading() }
        let scope = try authorizationScope()
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        try await fetchAuthorizedChannel(token: token, scope: scope, streamKey: "")
        try checkAuthorization(scope)
        guard let broadcast = try await plannedBroadcast(id: id, scope: scope) else {
            throw YouTubeError.broadcastInUseUnavailable
        }
        var keyTitle: String?
        if let streamID = broadcast.boundStreamId, !streamID.isEmpty {
            let resource = try await streamByID(streamID, token: token)
            try checkAuthorization(scope)
            keyTitle = resource?.snippet?.title
        }
        let playlists = try await listPlaylists()
        return (broadcast, playlists, keyTitle)
    }

    /// Also used before the user has chosen or created a stream key.
    func loadAuthorizedChannel() async throws {
        beginLoading()
        defer { endLoading() }
        let scope = try authorizationScope()
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        try await fetchAuthorizedChannel(token: token, scope: scope, streamKey: "")
    }

    private func clearAuthorizedChannel() {
        channelLookupGeneration = UUID()
        channelName = nil
        channelAuthorizationScope = nil
    }

    private func fetchAuthorizedChannel(token: String, scope: String, streamKey: String) async throws {
        let generation = UUID()
        channelLookupGeneration = generation
        // Keep a verified name while the same authorization refreshes it.
        if channelAuthorizationScope != scope {
            channelAuthorizationScope = scope
            channelName = nil
        }
        do {
            let url = URL(string: "\(YOUTUBE_API_BASE)/channels?part=snippet&mine=true&maxResults=50&fields=items(id,snippet/title),nextPageToken")!
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 5
            // Observe the current authorization without refreshing or retrying
            // solely for this optional lookup. Normal discovery owns recovery.
            let channels = try await requestExecutor.decode(
                YouTubeListResponse<YouTubeChannelResource>.self,
                for: request, operation: .channels
            )
            try checkAuthorization(scope)
            guard generation == channelLookupGeneration else { throw CancellationError() }
            // Do not guess which channel is selected if a response is ambiguous.
            if channels.items.count == 1, channels.nextPageToken == nil,
               let title = channels.items.first?.snippet?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                channelName = title
            } else {
                channelName = nil
            }
            let secrets = [streamKey, tokenStore.accessToken ?? "", tokenStore.refreshToken ?? ""]
            diagnostics.log("YouTube authorized channel lookup: \(channels.items.count) returned; more pages=\(channels.nextPageToken != nil)", .debug)
            for channel in channels.items.prefix(50) {
                let name = YouTubeDiagnostics.text(channel.snippet?.title ?? "(no title)", secrets: secrets)
                let id = YouTubeDiagnostics.text(channel.id ?? "(no ID)", secrets: secrets)
                diagnostics.log("YouTube authorized channel: \(name) [\(id)]", .debug)
            }
            if channels.items.isEmpty {
                diagnostics.log("YouTube: no channel returned for this authorization; check the channel selected in Google sign-in", .warning)
            }
        } catch {
            try checkAuthorization(scope)
            guard generation == channelLookupGeneration else { throw CancellationError() }
            if YouTubeDiagnostics.failure(error) == "cancelled" { throw error }
            channelName = nil
            diagnostics.log("YouTube authorized channel check unavailable (\(YouTubeDiagnostics.failure(error))); continuing normal stream discovery", .warning)
        }
    }

    func findHLSIngestionEndpoint(forStreamKey streamKey: String) async throws -> YouTubeHLSEndpoint {
        beginLoading()
        defer { endLoading() }

        let selection = try await selectedBroadcast(forStreamKey: streamKey)
        return try YouTubeStreamDiscovery.hlsEndpoint(for: selection.stream)
    }

    func findBroadcastForStreamKey(_ streamKey: String) async throws -> YouTubeBroadcast {
        beginLoading()
        defer { endLoading() }

        guard let broadcast = try await selectedBroadcast(forStreamKey: streamKey).broadcast else {
            throw YouTubeError.noBroadcastFound
        }
        return broadcast
    }

    func prepareForStreaming(
        streamKey: String,
        preferences: YouTubeBroadcastPreferences? = nil,
        thumbnailData: Data? = nil,
        endingPolicy: HLSStreamEndingPolicy = .automatic,
        plannedSelection: PlannedStreamSelection? = nil,
        plannedThumbnail: Data? = nil,
        calendar: Calendar = .current
    ) async throws -> YouTubeStreamingPreparation {
        beginLoading()
        defer { endLoading() }

        let scope = try authorizationScope()
        let key = YouTubeDiscoveryCache.key(scope: scope, streamKey: streamKey)
        if let existing = discoveryCache.preparations[key] {
            let result = try await existing.value
            guard result.broadcast.enableAutoStop == endingPolicy.automaticallyEndsBroadcast else {
                throw YouTubeError.invalidResponse
            }
            return result
        }
        let task = Task { @MainActor in
            try await self.performStreamingPreparation(
                streamKey: streamKey, preferences: preferences, thumbnailData: thumbnailData,
                scope: scope, endingPolicy: endingPolicy,
                plannedSelection: plannedSelection, plannedThumbnail: plannedThumbnail, calendar: calendar
            )
        }
        discoveryCache.preparations[key] = task
        defer { discoveryCache.preparations[key] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performStreamingPreparation(
        streamKey: String, preferences: YouTubeBroadcastPreferences?, thumbnailData: Data?, scope: String,
        endingPolicy: HLSStreamEndingPolicy, plannedSelection: PlannedStreamSelection? = nil,
        plannedThumbnail: Data? = nil, calendar: Calendar = .current
    ) async throws -> YouTubeStreamingPreparation {
        if let plannedSelection {
            return try await performPlannedPreparation(
                streamKey: streamKey, selection: plannedSelection, thumbnail: plannedThumbnail,
                scope: scope, endingPolicy: endingPolicy, calendar: calendar
            )
        }
        let scan = PhoneKeyScan()
        let selection = try await selectedBroadcast(forStreamKey: streamKey, scan: scan)
        let endpoint = try YouTubeStreamDiscovery.hlsEndpoint(for: selection.stream)
        try checkAuthorization(scope)
        // An active broadcast on the phone key is handled as before (refused below).
        if selection.broadcast?.isActive != true {
            guard !selection.stream.isReceiving else {
                throw YouTubeError.keyInUse(selection.broadcast?.title ?? "this phone's key")
            }
            try await checkPhoneKey(selection.stream, current: selection.broadcast, scan: scan, scope: scope)
        }
        var broadcast: YouTubeBroadcast
        if let current = selection.broadcast {
            broadcast = current
        } else {
            var template = YouTubeBroadcast.draft(for: selection.stream)
            if let preferences, preferences.streamId == selection.stream.id {
                template = preferences.applying(to: template)
            }
            template.enableAutoStop = endingPolicy.automaticallyEndsBroadcast
            broadcast = try await createOrResumeBroadcast(template: template, stream: selection.stream, scope: scope)
        }
        guard broadcast.lifeCycleStatus == "ready" else {
            throw YouTubeError.broadcastNotReady(broadcast.statusLabel.lowercased())
        }
        let applicablePreferences = preferences?.streamId == selection.stream.id
            ? preferences
            : nil
        var preparedBroadcast = applicablePreferences?.applying(to: broadcast) ?? broadcast
        if selection.broadcast == nil {
            // App-created events go live on ingestion without a Studio preview
            // or manual transition, even if an older saved template used one.
            preparedBroadcast.enableAutoStart = true
            preparedBroadcast.enableMonitorStream = false
            preparedBroadcast.broadcastStreamDelayMs = 0
        }
        // Normal streams keep auto-stop as a fallback. The ending experiment
        // must disable it, including on a reused event or saved preferences.
        preparedBroadcast.enableAutoStop = endingPolicy.automaticallyEndsBroadcast
        stampOwnership(on: &preparedBroadcast, scope: scope)
        if preparedBroadcast != broadcast {
            broadcast = try await updateBroadcast(from: broadcast, to: preparedBroadcast,
                                                  verifyAutoStop: endingPolicy == .manualDiagnostic)
        }
        if let preferences = applicablePreferences {
            // Optional extras must not block Start, e.g. a channel without
            // custom thumbnails or a saved playlist deleted in YouTube.
            if let thumbnailData {
                let key = YouTubeDiscoveryCache.key(scope: scope, streamKey: streamKey)
                let digest = SHA256.hash(data: thumbnailData).map { String(format: "%02x", $0) }.joined()
                let applied = broadcast.id + "/" + digest
                // A reused ready event already has this image from an earlier Start.
                if discoveryCache.id("thumbnail", for: key) != applied {
                    do {
                        try await uploadThumbnail(videoId: broadcast.id, imageData: thumbnailData)
                        try checkAuthorization(scope)
                        discoveryCache.setID(applied, kind: "thumbnail", for: key)
                    } catch {
                        try checkAuthorization(scope)
                        if YouTubeDiagnostics.failure(error) == "cancelled" { throw error }
                        diagnostics.log("YouTube thumbnail could not be set (\(YouTubeDiagnostics.failure(error))); starting without it", .warning)
                    }
                }
            }
            if let playlistId = preferences.playlistId {
                do {
                    try await addToPlaylist(playlistId: playlistId, videoId: broadcast.id)
                } catch {
                    try checkAuthorization(scope)
                    if YouTubeDiagnostics.failure(error) == "cancelled" { throw error }
                    diagnostics.log("YouTube broadcast could not be added to the saved playlist (\(YouTubeDiagnostics.failure(error))); starting without it", .warning)
                }
            }
        }
        try checkAuthorization(scope)
        return YouTubeStreamingPreparation(
            endpoint: endpoint,
            broadcast: broadcast,
            completionTarget: endingPolicy.automaticallyEndsBroadcast
                ? YouTubeBroadcastCompletionTarget(id: broadcast.id, authorizationScope: scope) : nil,
            healthTarget: YouTubeHealthTarget(streamID: selection.stream.id, broadcastID: broadcast.id,
                                              authorizationScope: scope)
        )
    }

    /// Start on a broadcast picked in Settings (`.planned`) or a new one with
    /// the same details (`.restart`). Never falls back to another broadcast.
    private func performPlannedPreparation(
        streamKey: String, selection planned: PlannedStreamSelection, thumbnail: Data?, scope: String,
        endingPolicy: HLSStreamEndingPolicy, calendar: Calendar
    ) async throws -> YouTubeStreamingPreparation {
        let unavailable = YouTubeError.plannedBroadcastUnavailable(planned.edited.title)
        // A pick from another day must not touch YouTube. The saved stream ID
        // is not checked: Start follows the broadcast to its current key.
        guard PlannedStreams.isScheduledToday(planned.scheduledStartTime, now: now(), calendar: calendar) else {
            throw unavailable
        }
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        let edited = planned.edited
        let stream: YouTubeStream
        let endpoint: YouTubeHLSEndpoint
        var broadcast: YouTubeBroadcast
        var prepared: YouTubeBroadcast
        var reusesOriginal = false
        switch planned.kind {
        case .planned:
            guard let fetched = try await plannedBroadcast(id: planned.broadcastId, scope: scope),
                  PlannedStreams.isScheduledToday(fetched.scheduledStartTime, now: now(), calendar: calendar),
                  ["created", "ready"].contains(fetched.lifeCycleStatus ?? "") else {
                throw unavailable
            }
            guard let keyID = fetched.boundStreamId else {
                diagnostics.log("YouTube key check: '\(edited.title)' (\(fetched.lifeCycleStatus ?? "unknown")) has no stream key bound", .debug)
                throw YouTubeError.keyConflict(YouTubeKeyConflict(
                    kind: .plannedNeedsOwnKey, broadcastTitle: edited.title, otherTitle: nil,
                    broadcastIDsToMove: [fetched.id]))
            }
            guard fetched.lifeCycleStatus == "ready",
                  let key = try await keyStream(id: keyID, token: token, scope: scope) else {
                throw unavailable
            }
            // Key safety first: a pick on Studio's RTMP default key is offered its own key.
            try await checkKeySafety(
                streamID: keyID, keyTitle: key.title, pick: fetched, broadcastTitle: edited.title,
                receiving: key.stream.isReceiving, token: token, scope: scope)
            stream = key.stream
            endpoint = try YouTubeStreamDiscovery.hlsEndpoint(for: stream)
            broadcast = fetched
            // Only what the user changed; Studio edits since the pick survive.
            let loaded = planned.loaded
            prepared = fetched
            if edited.title != loaded.title { prepared.title = edited.title }
            if edited.privacyStatus != loaded.privacyStatus { prepared.privacyStatus = edited.privacyStatus }
            if edited.selfDeclaredMadeForKids != loaded.selfDeclaredMadeForKids {
                prepared.selfDeclaredMadeForKids = edited.selfDeclaredMadeForKids
            }
            if edited.enableDvr != loaded.enableDvr { prepared.enableDvr = edited.enableDvr }
            if edited.enableEmbed != loaded.enableEmbed { prepared.enableEmbed = edited.enableEmbed }
            if edited.latencyPreference != loaded.latencyPreference { prepared.latencyPreference = edited.latencyPreference }
        case .restart:
            // Start then a quick Stop leaves the broadcast ready, because
            // auto-start waits for ingest. Reuse it instead of a duplicate.
            let original = try await plannedBroadcast(id: planned.broadcastId, scope: scope)
            if let original, original.lifeCycleStatus == "ready" {
                guard PlannedStreams.isScheduledToday(original.scheduledStartTime, now: now(), calendar: calendar),
                      let keyID = original.boundStreamId,
                      let key = try await keyStream(id: keyID, token: token, scope: scope) else {
                    throw unavailable
                }
                try await checkKeySafety(
                    streamID: keyID, keyTitle: key.title, pick: original, broadcastTitle: edited.title,
                    receiving: key.stream.isReceiving, token: token, scope: scope)
                stream = key.stream
                endpoint = try YouTubeStreamDiscovery.hlsEndpoint(for: stream)
                broadcast = original
                prepared = original
                Self.apply(edited, to: &prepared)
                reusesOriginal = true
                break
            }
            // Only an ended or deleted broadcast is recreated.
            if let original, !["complete", "revoked"].contains(original.lifeCycleStatus ?? "") {
                throw unavailable
            }
            // The ended broadcast's key as YouTube reports it; the saved one
            // only when the original no longer exists.
            var restartStream = try await restartKey(
                endedKeyID: original == nil ? planned.streamId : original?.boundStreamId, token: token, scope: scope)
            var restartEndpoint = try YouTubeStreamDiscovery.hlsEndpoint(for: restartStream)
            var template = YouTubeBroadcast.draft(for: restartStream)
            Self.apply(edited, to: &template)
            template.enableAutoStop = endingPolicy.automaticallyEndsBroadcast
            broadcast = try await createOrResumeBroadcast(template: template, stream: restartStream, scope: scope)
            if let moved = try await moveRestartOffTakenKey(broadcast, from: restartStream, token: token, scope: scope) {
                (broadcast, restartStream) = moved
                restartEndpoint = try YouTubeStreamDiscovery.hlsEndpoint(for: restartStream)
            }
            stream = restartStream
            endpoint = restartEndpoint
            guard broadcast.lifeCycleStatus == "ready" else {
                throw YouTubeError.broadcastNotReady(broadcast.statusLabel.lowercased())
            }
            // A resumed Tubeist broadcast ignores the template, so apply every edited field.
            prepared = broadcast
            Self.apply(edited, to: &prepared)
        }
        prepared.enableAutoStart = true
        prepared.enableMonitorStream = false
        prepared.broadcastStreamDelayMs = 0
        prepared.enableAutoStop = endingPolicy.automaticallyEndsBroadcast
        stampOwnership(on: &prepared, scope: scope)
        if prepared != broadcast {
            broadcast = try await updateBroadcast(from: broadcast, to: prepared,
                                                  verifyAutoStop: endingPolicy == .manualDiagnostic)
            try checkAuthorization(scope)
        }
        var warnings: [String] = []
        // Optional extras must not block Start.
        let createdForRestart = planned.kind == .restart && !reusesOriginal
        let uploadsThumbnail = createdForRestart || planned.thumbnailChanged
        if uploadsThumbnail, let thumbnail {
            do {
                try await uploadThumbnail(videoId: broadcast.id, imageData: thumbnail)
                try checkAuthorization(scope)
            } catch {
                try checkAuthorization(scope)
                if YouTubeDiagnostics.failure(error) == "cancelled" { throw error }
                diagnostics.log("YouTube thumbnail could not be set (\(YouTubeDiagnostics.failure(error))); starting without it", .warning)
            }
        }
        let playlistChanged = createdForRestart || edited.playlistId != planned.loaded.playlistId
        if reusesOriginal, playlistChanged, planned.loaded.playlistId != nil {
            // The restart entry keeps no playlist item to remove.
            warnings.append("'\(broadcast.title)' may still be in its previous playlist. Check it in YouTube Studio.")
        }
        if planned.kind == .planned, playlistChanged, let membership = planned.loadedMembership {
            do {
                try await removeFromPlaylist(itemId: membership.itemId)
            } catch {
                try checkAuthorization(scope)
                if YouTubeDiagnostics.failure(error) == "cancelled" { throw error }
                diagnostics.log("YouTube broadcast could not be removed from its previous playlist (\(YouTubeDiagnostics.failure(error))); starting anyway", .warning)
                warnings.append("Could not remove '\(broadcast.title)' from its previous playlist. Check it in YouTube Studio.")
            }
        }
        if playlistChanged, let playlistId = edited.playlistId {
            do {
                try await addToPlaylist(playlistId: playlistId, videoId: broadcast.id)
            } catch {
                try checkAuthorization(scope)
                if YouTubeDiagnostics.failure(error) == "cancelled" { throw error }
                diagnostics.log("YouTube broadcast could not be added to the saved playlist (\(YouTubeDiagnostics.failure(error))); starting without it", .warning)
            }
        }
        try checkAuthorization(scope)
        return YouTubeStreamingPreparation(
            endpoint: endpoint,
            broadcast: broadcast,
            completionTarget: endingPolicy.automaticallyEndsBroadcast
                ? YouTubeBroadcastCompletionTarget(id: broadcast.id, authorizationScope: scope) : nil,
            healthTarget: YouTubeHealthTarget(streamID: stream.id, broadcastID: broadcast.id,
                                              authorizationScope: scope),
            warnings: warnings
        )
    }

    private func plannedBroadcast(id: String, scope: String) async throws -> YouTubeBroadcast? {
        let token = try await getValidAccessToken()
        let url = try resourceURL("liveBroadcasts", query: [
            .init(name: "id", value: id), .init(name: "part", value: "snippet,status,contentDetails")
        ])
        let page: YouTubeListResponse<YouTubeBroadcastResource> = try await apiGet(url: url, token: token, operation: .broadcasts)
        try checkAuthorization(scope)
        return page.items.first(where: { $0.id == id })?.broadcast
    }

    /// A stream by ID with its YouTube title, or nil when it is gone.
    private func keyStream(id: String, token: String, scope: String) async throws
        -> (stream: YouTubeStream, title: String?)? {
        let resource = try await streamByID(id, token: token)
        try checkAuthorization(scope)
        guard let resource else { return nil }
        guard let name = resource.cdn?.ingestionInfo?.streamName else { throw YouTubeError.invalidResponse }
        return (try YouTubeStreamDiscovery.findStream(in: [resource], matchingStreamKey: name), resource.snippet?.title)
    }

    /// The key for a recreated Restart broadcast, which never prompts: the
    /// ended broadcast's key while it is still a free broadcast key, otherwise the
    /// first free broadcast key, otherwise a new `Tubeist stream N`. A free key has
    /// nothing live or upcoming bound to it (checks 1 and 2 hold by choice).
    private func restartKey(endedKeyID: String?, token: String, scope: String) async throws -> YouTubeStream {
        let listing = try await broadcastKeyListing(token: token, scope: scope)
        // Receiving video may precede a broadcast going live. Even just after
        // Stop, choose another free key until this one reports idle.
        if let endedKeyID, let ended = try await keyStream(id: endedKeyID, token: token, scope: scope),
           BroadcastKeys.isBroadcastKey(title: ended.title),
           !listing.receiving.contains(endedKeyID) {
            // This phone's pending broadcast for the key is the one Restart resumes.
            let resumable = discoveryCache.id(
                "createdBroadcast", for: YouTubeDiscoveryCache.key(scope: scope, streamKey: ended.stream.streamName))
            if !(listing.upcoming + listing.active).contains(where: {
                $0.boundStreamId == endedKeyID && $0.id != resumable
            }) {
                return ended.stream
            }
        }
        diagnostics.log("YouTube restart: the ended broadcast's key is taken; using a free broadcast key", .debug)
        return try await freeBroadcastKeyStream(listing, token: token, scope: scope)
    }

    /// A random free broadcast key, or a new `Tubeist stream N` when none is free.
    private func freeBroadcastKeyStream(_ listing: BroadcastKeyListing, token: String, scope: String) async throws -> YouTubeStream {
        var free = listing.freeKeys
        let chosen = free.isEmpty
            ? try await createBroadcastKey(
                number: BroadcastKeys.nextNumber(existingTitles: listing.streams.map(\.title)), token: token, scope: scope)
            : takeRandomKey(from: &free)
        guard let key = try await keyStream(id: chosen.id, token: token, scope: scope) else {
            throw YouTubeError.noStreamFound
        }
        return key.stream
    }

    /// Two phones may pick the same free key at once. After a recreated
    /// Restart is bound, moves it once to another free key if anything else
    /// is now on its key. Returns nil when the key is still its own.
    private func moveRestartOffTakenKey(
        _ broadcast: YouTubeBroadcast, from stream: YouTubeStream, token: String, scope: String
    ) async throws -> (broadcast: YouTubeBroadcast, stream: YouTubeStream)? {
        let listing = try await broadcastKeyListing(token: token, scope: scope)
        guard listing.receiving.contains(stream.id) || (listing.upcoming + listing.active).contains(where: {
            $0.boundStreamId == stream.id && $0.id != broadcast.id
        }) else { return nil }
        diagnostics.log("YouTube restart: another broadcast took the same key; moving to another free broadcast key", .warning)
        let next = try await freeBroadcastKeyStream(listing, token: token, scope: scope)
        let rebound = try await bind(broadcastID: broadcast.id, to: next.id, token: token, scope: scope)
        // A later Restart resumes this broadcast on its new key.
        discoveryCache.setID(nil, kind: "createdBroadcast",
                             for: YouTubeDiscoveryCache.key(scope: scope, streamKey: stream.streamName))
        discoveryCache.setID(broadcast.id, kind: "createdBroadcast",
                             for: YouTubeDiscoveryCache.key(scope: scope, streamKey: next.streamName))
        return (rebound, next)
    }

    private func takeRandomKey(from free: inout [BroadcastKeyStream]) -> BroadcastKeyStream {
        free.remove(at: min(max(randomIndex(free.count), 0), free.count - 1))
    }

    /// Start checks 2 and 3 for a planned pick or a Restart that reuses its
    /// still-ready original. Read-only: the fix is the UI's call to
    /// `moveToOwnBroadcastKeys`.
    private func checkKeySafety(
        streamID: String, keyTitle: String?, pick: YouTubeBroadcast, broadcastTitle: String,
        receiving: Bool, token: String, scope: String
    ) async throws {
        let remembered = discoveryCache.rememberedCreatedBroadcastIDs(scope: scope)
        let active = try await listBroadcasts("active", token: token, scope: scope)
            .filter { $0.boundStreamId == streamID && $0.isActive }
        if let own = active.first(where: { remembered.contains($0.id) }) {
            // This phone's previous broadcast is still finishing.
            throw YouTubeError.broadcastNotReady(own.statusLabel.lowercased())
        }
        if receiving || !active.isEmpty {
            diagnostics.log("YouTube key check: the key is receiving video or has an active broadcast", .warning)
            throw YouTubeError.keyInUse(broadcastTitle)
        }
        let others = try await listBroadcasts("upcoming", token: token, scope: scope).filter {
            $0.boundStreamId == streamID && $0.id != pick.id && !$0.isDefaultBroadcast
        }
        // Tubeist broadcasts and planned broadcasts alike: moving the pick
        // never rebinds the other broadcast.
        let sharing = others.filter {
            BroadcastKeys.isTubeistOwn($0, remembered: remembered) || BroadcastKeys.isPlannedBroadcast($0, remembered: remembered)
        }
        // A pick must sit alone on a broadcast key. Tubeist's own pick (a Restart
        // an earlier version left on the phone key) cannot be moved, so it
        // keeps its key.
        let needsBroadcastKey = !BroadcastKeys.isBroadcastKey(title: keyTitle) && !BroadcastKeys.isTubeistOwn(pick, remembered: remembered)
        guard !sharing.isEmpty || needsBroadcastKey else { return }
        // Titles only, never the secret key, so a Journal screenshot shows why.
        let shared = sharing.map { "'\($0.title)' (\($0.lifeCycleStatus ?? "unknown"))" }.joined(separator: ", ")
        diagnostics.log(
            "YouTube key check: '\(broadcastTitle)' is on key '\(keyTitle ?? "untitled")'; "
                + "Tubeist key: \(BroadcastKeys.isBroadcastKey(title: keyTitle) ? "yes" : "no"); "
                + "Tubeist broadcast: \(BroadcastKeys.isTubeistOwn(pick, remembered: remembered) ? "yes" : "no"); "
                + "also on the key: \(shared.isEmpty ? "nothing" : shared)", .warning)
        throw YouTubeError.keyConflict(YouTubeKeyConflict(
            kind: .plannedNeedsOwnKey, broadcastTitle: broadcastTitle, otherTitle: sharing.first?.title,
            broadcastIDsToMove: [pick.id]
        ))
    }

    /// "New stream" check 3, from the upcoming pages discovery already read.
    /// Lists again only when discovery stopped before the last page.
    private func checkPhoneKey(
        _ stream: YouTubeStream, current: YouTubeBroadcast?, scan: PhoneKeyScan, scope: String
    ) async throws {
        var upcoming = scan.upcoming
        if !scan.upcomingComplete {
            let token = try await getValidAccessToken()
            upcoming = try await listBroadcasts("upcoming", token: token, scope: scope)
        }
        let remembered = discoveryCache.rememberedCreatedBroadcastIDs(scope: scope)
        var seen: Set<String> = []
        // Any planned broadcast on the phone key counts, auto-start or not.
        let others = upcoming.filter {
            $0.boundStreamId == stream.id && $0.id != current?.id
                && !$0.isDefaultBroadcast && seen.insert($0.id).inserted
        }
        if let foreign = others.first(where: {
            $0.enableAutoStart && !remembered.contains($0.id) && BroadcastKeys.isTubeistOwn($0, remembered: remembered)
        }) {
            diagnostics.log("YouTube key check: another Tubeist broadcast waits on this phone's key", .warning)
            throw YouTubeError.keyBlocked(foreign.title)
        }
        let planned = others.filter { BroadcastKeys.isPlannedBroadcast($0, remembered: remembered) }
        guard let first = planned.first else { return }
        diagnostics.log("YouTube key check: \(planned.count) planned broadcasts on this phone's key", .warning)
        // The title is only for the prompt; never the secret key.
        var title: String?
        if let token = try? await getValidAccessToken() {
            title = try? await streamByID(stream.id, token: token)?.snippet?.title
        }
        try checkAuthorization(scope)
        throw YouTubeError.keyConflict(YouTubeKeyConflict(
            kind: .newStreamKeyTaken, broadcastTitle: title.flatMap { $0.isEmpty ? nil : $0 } ?? "this phone's key",
            otherTitle: first.title, broadcastIDsToMove: planned.map(\.id)
        ))
    }

    /// The returned ID is available after insertion/binding. Reuse the Start
    /// update to stamp it, including retries and broadcasts from older builds.
    private func stampOwnership(on broadcast: inout YouTubeBroadcast, scope: String) {
        guard discoveryCache.rememberedCreatedBroadcastIDs(scope: scope).contains(broadcast.id),
              broadcast.broadcastDescription == nil || broadcast.broadcastDescription == BroadcastKeys.broadcastDescription else { return }
        broadcast.broadcastDescription = BroadcastKeys.ownershipDescription(broadcastID: broadcast.id)
    }

    private static func apply(_ details: PlannedStreamDetails, to broadcast: inout YouTubeBroadcast) {
        broadcast.title = details.title
        broadcast.privacyStatus = details.privacyStatus
        broadcast.selfDeclaredMadeForKids = details.selfDeclaredMadeForKids
        broadcast.enableDvr = details.enableDvr
        broadcast.enableEmbed = details.enableEmbed
        broadcast.latencyPreference = details.latencyPreference
    }

    private func authorizationScope() throws -> String {
        let scope = tokenStore.refreshToken.map(YouTubeDiscoveryCache.scope(refreshToken:))
        // Assign only on change so unchanged checks do not redraw observers.
        if currentAuthorizationScope != scope { currentAuthorizationScope = scope }
        guard let scope else { throw YouTubeError.notSignedIn }
        return scope
    }

    private func checkAuthorization(_ scope: String) throws {
        try Task.checkCancellation()
        guard try authorizationScope() == scope else { throw YouTubeError.notSignedIn }
    }

    private func resourceURL(_ resource: String, query: [URLQueryItem]) throws -> String {
        var components = URLComponents(string: "\(YOUTUBE_API_BASE)/\(resource)")!
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw YouTubeError.invalidResponse }
        return url.absoluteString
    }

    private func streamByID(_ id: String, token: String) async throws -> YouTubeLiveStreamResource? {
        let url = try resourceURL("liveStreams", query: [
            .init(name: "part", value: "cdn,snippet,status"), .init(name: "id", value: id)
        ])
        let page: YouTubeListResponse<YouTubeLiveStreamResource> = try await apiGet(url: url, token: token, operation: .streams)
        return page.items.first { $0.id == id }
    }

    private func selectedBroadcast(
        forStreamKey streamKey: String, scan: PhoneKeyScan? = nil
    ) async throws -> (broadcast: YouTubeBroadcast?, stream: YouTubeStream) {
        let scope = try authorizationScope()
        let key = YouTubeDiscoveryCache.key(scope: scope, streamKey: streamKey)
        let token = try await getValidAccessToken()
        var knownStream: YouTubeStream?
        if let id = discoveryCache.id("stream", for: key) {
            // Validate ownership/access and the exact key; stale entries are hints only.
            if let resource = try await streamByID(id, token: token), resource.cdn?.ingestionInfo?.streamName == streamKey {
                knownStream = try YouTubeStreamDiscovery.findStream(in: [resource], matchingStreamKey: streamKey)
                diagnostics.log("YouTube stream discovery: validated remembered stream ID", .debug)
            } else {
                try checkAuthorization(scope)
                discoveryCache.setID(nil, kind: "stream", for: key)
            }
        }
        // New stream adopts only a broadcast Tubeist created for this key.
        let upcomingPolicy = YouTubeUpcomingPolicy.only(discoveryCache.id("createdBroadcast", for: key))
        // Never enumerate completed broadcasts. Active broadcasts take precedence.
        for status in ["active", "upcoming"] {
            diagnostics.log("YouTube broadcast discovery: searching \(status) broadcasts", .debug)
            let url = "\(YOUTUBE_API_BASE)/liveBroadcasts?part=snippet,contentDetails,status&broadcastStatus=\(status)&broadcastType=all&maxResults=50"
            var selection: (broadcast: YouTubeBroadcast, stream: YouTubeStream)?
            if status == "upcoming" { scan?.upcomingComplete = true }
            let _: [YouTubeBroadcastResource] = try await paginatedItems(
                url: url, token: token, operation: .broadcasts,
                stopAfterPage: { page in
                    if status == "upcoming" { scan?.upcoming += page.compactMap(\.broadcast) }
                    if let knownStream {
                        if let broadcast = YouTubeBroadcastDiscovery.selectCurrentOrUpcoming(
                            from: page.compactMap(\.broadcast).filter { $0.boundStreamId == knownStream.id },
                            upcoming: upcomingPolicy
                        ) {
                            selection = (broadcast, knownStream)
                        }
                    } else {
                        selection = try await self.matchingSelection(on: page, streamKey: streamKey, token: token, upcoming: upcomingPolicy)
                    }
                    return selection != nil
                },
                stoppedEarly: { morePages in if status == "upcoming", morePages { scan?.upcomingComplete = false } }
            )
            if let selection {
                try checkAuthorization(scope)
                discoveryCache.setID(selection.stream.id, kind: "stream", for: key)
                diagnostics.log("YouTube broadcast selected; status=\(YouTubeDiagnostics.text(selection.broadcast.statusLabel))", .debug)
                return selection
            }
        }
        // A pasted key may have no current broadcast. Resolve it once, checking
        // each page before advancing; subsequent loads use the remembered ID.
        if knownStream == nil {
            var found: YouTubeStream?
            let _: [YouTubeLiveStreamResource] = try await paginatedItems(
                url: "\(YOUTUBE_API_BASE)/liveStreams?part=cdn,snippet,status&mine=true&maxResults=50",
                token: token, operation: .streams, stopAfterPage: { page in
                    guard page.contains(where: { $0.cdn?.ingestionInfo?.streamName == streamKey }) else { return false }
                    found = try YouTubeStreamDiscovery.findStream(in: page, matchingStreamKey: streamKey)
                    return true
                }
            )
            knownStream = found
        }
        guard let stream = knownStream else { throw YouTubeError.noStreamFound }
        try checkAuthorization(scope)
        discoveryCache.setID(stream.id, kind: "stream", for: key)
        return (nil, stream)
    }

    /// Explicit Settings action. Reuses the app-created key, including after a
    /// cancelled Settings edit, rather than creating another key on each visit.
    func setUpStream() async throws -> YouTubeStream {
        beginLoading()
        defer { endLoading() }
        let scope = try authorizationScope()
        if let task = discoveryCache.streamSetups[scope] { return try await task.value }
        let task = Task { @MainActor in try await self.performStreamSetup(scope: scope) }
        discoveryCache.streamSetups[scope] = task
        defer { discoveryCache.streamSetups[scope] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performStreamSetup(scope: String) async throws -> YouTubeStream {
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        var resource: YouTubeLiveStreamResource?
        if let id = discoveryCache.id("managedStream", for: scope) {
            resource = try await streamByID(id, token: token)
        }
        if resource == nil {
            try checkAuthorization(scope)
            resource = try await insertReusableHLSStream(title: "Tubeist", token: token)
        }
        try checkAuthorization(scope)
        guard let resource, let id = resource.id, !id.isEmpty,
              let streamKey = resource.cdn?.ingestionInfo?.streamName, !streamKey.isEmpty else {
            throw YouTubeError.invalidResponse
        }
        let stream = try YouTubeStreamDiscovery.findStream(in: [resource], matchingStreamKey: streamKey)
        _ = try YouTubeStreamDiscovery.hlsEndpoint(for: stream)
        discoveryCache.setID(id, kind: "managedStream", for: scope)
        discoveryCache.setID(id, kind: "stream", for: YouTubeDiscoveryCache.key(scope: scope, streamKey: streamKey))
        diagnostics.log("YouTube: reusable HLS stream configured", .debug)
        return stream
    }

    private func insertReusableHLSStream(title: String, token: String) async throws -> YouTubeLiveStreamResource {
        try await apiPost(
            url: "\(YOUTUBE_API_BASE)/liveStreams?part=snippet,cdn,contentDetails",
            token: token, jsonBody: JSONSerialization.data(withJSONObject: [
                "snippet": ["title": title],
                "cdn": ["ingestionType": "hls", "resolution": "variable", "frameRate": "variable"],
                "contentDetails": ["isReusable": true]
            ]), operation: .createStream
        )
    }

    private func createOrResumeBroadcast(template: YouTubeBroadcast, stream: YouTubeStream, scope: String) async throws -> YouTubeBroadcast {
        let key = YouTubeDiscoveryCache.key(scope: scope, streamKey: stream.streamName)
        let token = try await getValidAccessToken()
        var pending: YouTubeBroadcast?
        if let id = discoveryCache.id("createdBroadcast", for: key) {
            // A successful insert followed by a failed bind must not create a
            // duplicate on retry. Read only that known event, never its history.
            let url = try resourceURL("liveBroadcasts", query: [
                .init(name: "part", value: "snippet,status,contentDetails"), .init(name: "id", value: id)
            ])
            let page: YouTubeListResponse<YouTubeBroadcastResource> = try await apiGet(url: url, token: token, operation: .broadcasts)
            pending = page.items.first { $0.id == id }?.broadcast
            if let broadcast = pending, broadcast.lifeCycleStatus == "complete" || broadcast.lifeCycleStatus == "revoked" {
                pending = nil
            }
        }
        try checkAuthorization(scope)
        if let broadcast = pending, broadcast.boundStreamId == stream.id {
            return broadcast
        }
        if let broadcast = pending {
            guard broadcast.lifeCycleStatus == "created", broadcast.boundStreamId == nil else {
                throw YouTubeError.broadcastNotReady(broadcast.statusLabel.lowercased())
            }
        } else {
            var status: [String: Any] = ["privacyStatus": template.privacyStatus]
            if let madeForKids = template.selfDeclaredMadeForKids { status["selfDeclaredMadeForKids"] = madeForKids }
            let inserted: YouTubeBroadcastResource = try await apiPost(
                url: "\(YOUTUBE_API_BASE)/liveBroadcasts?part=snippet,status,contentDetails", token: token,
                jsonBody: JSONSerialization.data(withJSONObject: [
                    "snippet": ["title": template.title, "description": BroadcastKeys.broadcastDescription,
                                "scheduledStartTime": ISO8601DateFormatter().string(from: now().addingTimeInterval(10))],
                    "status": status,
                    "contentDetails": [
                        "enableDvr": template.enableDvr, "latencyPreference": template.latencyPreference,
                        "monitorStream": ["enableMonitorStream": false, "broadcastStreamDelayMs": 0],
                        "enableEmbed": template.enableEmbed, "recordFromStart": template.recordFromStart,
                        "enableAutoStart": true, "enableAutoStop": template.enableAutoStop
                    ]
                ]), operation: .createBroadcast
            )
            try checkAuthorization(scope)
            guard let id = inserted.id, !id.isEmpty else { throw YouTubeError.invalidResponse }
            discoveryCache.setID(id, kind: "createdBroadcast", for: key)
            guard let broadcast = inserted.broadcast else { throw YouTubeError.invalidResponse }
            pending = broadcast
        }
        guard let pending else { throw YouTubeError.invalidResponse }
        let broadcast = try await bind(broadcastID: pending.id, to: stream.id, token: token, scope: scope)
        diagnostics.log("YouTube: created and bound the next broadcast", .debug)
        return broadcast
    }

    /// Binds and verifies that YouTube reports the requested binding.
    private func bind(broadcastID: String, to streamID: String, token: String, scope: String) async throws -> YouTubeBroadcast {
        try checkAuthorization(scope)
        let url = try resourceURL("liveBroadcasts/bind", query: [
            .init(name: "id", value: broadcastID), .init(name: "streamId", value: streamID),
            .init(name: "part", value: "snippet,status,contentDetails")
        ])
        let bound: YouTubeBroadcastResource = try await apiPost(url: url, token: token, jsonBody: Data(), operation: .bindBroadcast)
        try checkAuthorization(scope)
        guard let broadcast = bound.broadcast, broadcast.id == broadcastID, broadcast.boundStreamId == streamID else {
            throw YouTubeError.invalidResponse
        }
        return broadcast
    }

    // MARK: - YouTube API: Update Broadcast

    @discardableResult
    func updateBroadcast(from original: YouTubeBroadcast, to updated: YouTubeBroadcast,
                         verifyAutoStop: Bool = false) async throws -> YouTubeBroadcast {
        guard original.id == updated.id else { throw YouTubeError.invalidResponse }
        let update = YouTubeBroadcastUpdate(from: original, to: updated)
        let parts = update.parts
        guard !parts.isEmpty else { return original }
        beginLoading()
        defer { endLoading() }

        let token = try await getValidAccessToken()
        let url = try resourceURL("liveBroadcasts", query: [.init(name: "part", value: parts.joined(separator: ","))])
        let resource: YouTubeBroadcastResource
        do {
            resource = try await apiPut(url: url, token: token, jsonBody: JSONEncoder().encode(update),
                                        etag: original.etag, operation: .updateBroadcast)
        } catch YouTubeError.apiError(412, _) where original.etag != nil {
            throw YouTubeError.broadcastChangedDuringSetup
        }
        guard resource.id == updated.id else {
            throw YouTubeError.invalidResponse
        }
        if verifyAutoStop, update.contentDetails != nil, resource.contentDetails?.enableAutoStop != updated.enableAutoStop {
            throw YouTubeError.invalidResponse
        }

        LOG("Updated YouTube broadcast: \(updated.title) (\(updated.privacyStatus))", level: .debug)
        var result = updated
        result.etag = resource.etag
        return result
    }

    // MARK: - YouTube API: Broadcast Status (lightweight, 1 unit)

    /// Uses the stream chosen at Start, not a fresh scan of the channel's streams.
    func fetchIngestHealth(target: YouTubeHealthTarget) async throws -> YouTubeIngestStatus {
        try Task.checkCancellation()
        try checkAuthorization(target.authorizationScope)
        let token = try await getValidAccessToken()
        try checkAuthorization(target.authorizationScope)
        let url = try resourceURL("liveStreams", query: [
            .init(name: "part", value: "status"), .init(name: "id", value: target.streamID)
        ])
        guard let requestURL = URL(string: url) else { throw YouTubeError.invalidResponse }
        var request = URLRequest(url: requestURL)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        struct Resource: Decodable, Sendable {
            let id: String?
            let status: YouTubeIngestStatus?
        }
        let data = try await authenticatedData(for: request, fallbackToken: token, operation: .streamHealth)
        let response = try requestExecutor.decode(YouTubeListResponse<Resource>.self, from: data, operation: .streamHealth)
        try Task.checkCancellation()
        try checkAuthorization(target.authorizationScope)
        guard let status = response.items.first(where: { $0.id == target.streamID })?.status else {
            throw YouTubeError.invalidResponse
        }
        return status.sanitized(secrets: [token, tokenStore.accessToken ?? "", tokenStore.refreshToken ?? "", Settings.streamKey ?? ""])
    }

    /// Optional display-only query, pinned to the active broadcast and account.
    func fetchConcurrentViewers(target: YouTubeHealthTarget) async throws -> Int? {
        try Task.checkCancellation()
        try checkAuthorization(target.authorizationScope)
        let token = try await getValidAccessToken()
        try checkAuthorization(target.authorizationScope)
        let url = try resourceURL("videos", query: [
            .init(name: "part", value: "liveStreamingDetails"), .init(name: "id", value: target.broadcastID)
        ])
        guard let requestURL = URL(string: url) else { throw YouTubeError.invalidResponse }
        var request = URLRequest(url: requestURL)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let data = try await authenticatedData(for: request, fallbackToken: token, operation: .videoLiveDetails)
        let response = try requestExecutor.decode(YouTubeListResponse<YouTubeViewerResource>.self,
            from: data, operation: .videoLiveDetails)
        try Task.checkCancellation()
        try checkAuthorization(target.authorizationScope)
        return response.items.first(where: { $0.id == target.broadcastID })?.liveStreamingDetails?.concurrentViewers
    }

    func fetchBroadcastStatus(broadcastId: String) async throws -> String? {
        let token = try await getValidAccessToken()
        let url = "\(YOUTUBE_API_BASE)/liveBroadcasts?part=status&id=\(broadcastId)"
        let response: YouTubeListResponse<YouTubeBroadcastResource> = try await apiGet(
            url: url,
            token: token,
            operation: .broadcastStatus
        )
        return response.items.first(where: { $0.id == broadcastId })?.status?.lifeCycleStatus
    }

    func broadcastStatus(for source: YouTubeBroadcastStatusSource) async throws -> (id: String, status: String?)? {
        switch source {
        case .session(let target):
            guard let status = try await fetchBroadcastStatus(target: target) else { return nil }
            return (target.broadcastID, status)
        case .savedKey(let key):
            let broadcast = try await findBroadcastForStreamKey(key)
            return (broadcast.id, broadcast.lifeCycleStatus)
        }
    }

    /// Shutdown must observe the broadcast/account selected at Start, even if
    /// Settings or authorization change while the two-minute wait is running.
    func fetchBroadcastStatus(target: YouTubeHealthTarget) async throws -> String? {
        try Task.checkCancellation()
        try checkAuthorization(target.authorizationScope)
        let status = try await fetchBroadcastStatus(broadcastId: target.broadcastID)
        try Task.checkCancellation()
        try checkAuthorization(target.authorizationScope)
        return status.map { YouTubeDiagnostics.text($0) }
    }

    // MARK: - YouTube API: Transition (Stop)

    /// Best-effort completion after ENDLIST has been acknowledged. The caller
    /// keeps auto-stop/status polling if this bounded request cannot confirm it.
    func completeBroadcastAfterUpload(
        _ target: YouTubeBroadcastCompletionTarget,
        deadline: ContinuousClock.Instant
    ) async throws {
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        let completion = Task { @MainActor in
            try self.checkAuthorization(target.authorizationScope)
            let token = try await self.getValidAccessToken()
            try self.checkAuthorization(target.authorizationScope)
            do {
                try await self.transitionBroadcastToComplete(id: target.id, token: token)
            } catch {
                // Auto-stop can win the race, or the response can be lost after
                // a successful transition. Only a confirmed status counts.
                try self.checkAuthorization(target.authorizationScope)
                guard try await self.fetchBroadcastStatus(broadcastId: target.id) == "complete" else {
                    throw error
                }
            }
            try self.checkAuthorization(target.authorizationScope)
        }
        let timeout = Task { @MainActor in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            completion.cancel()
            self.tokenRefresh?.task.cancel()
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await completion.value
        } onCancel: {
            completion.cancel()
            Task { @MainActor in self.tokenRefresh?.task.cancel() }
        }
    }

    func stopBroadcast(id: String) async throws {
        beginLoading()
        defer { endLoading() }

        let token = try await getValidAccessToken()
        try await transitionBroadcastToComplete(id: id, token: token)
    }

    private func transitionBroadcastToComplete(id: String, token: String) async throws {
        let url = "\(YOUTUBE_API_BASE)/liveBroadcasts/transition?broadcastStatus=complete&id=\(id)&part=status"
        let resource: YouTubeBroadcastResource = try await apiPost(
            url: url,
            token: token,
            jsonBody: Data(),
            operation: .transitionBroadcast
        )
        guard resource.id == id,
              resource.status?.lifeCycleStatus == "complete" else {
            throw YouTubeError.invalidResponse
        }

        LOG("Stopped YouTube broadcast \(id)", level: .debug)
    }

    // MARK: - YouTube API: Thumbnail

    func uploadThumbnail(videoId: String, imageData: Data) async throws {
        beginLoading()
        defer { endLoading() }

        let token = try await getValidAccessToken()
        let urlString = "https://www.googleapis.com/upload/youtube/v3/thumbnails/set?videoId=\(videoId)&uploadType=media"
        guard let url = URL(string: urlString) else {
            throw YouTubeError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue("\(imageData.count)", forHTTPHeaderField: "Content-Length")
        request.httpBody = imageData

        request.timeoutInterval = 30
        _ = try await authenticatedData(for: request, fallbackToken: token, operation: .thumbnail)

        LOG("Uploaded thumbnail for broadcast \(videoId)", level: .debug)
    }

    // MARK: - YouTube API: Playlists

    func listPlaylists() async throws -> [YouTubePlaylist] {
        beginLoading()
        defer { endLoading() }

        let token = try await getValidAccessToken()
        let url = "\(YOUTUBE_API_BASE)/playlists?part=snippet&mine=true&maxResults=50"
        let items: [YouTubePlaylistResource] = try await paginatedItems(
            url: url,
            token: token,
            operation: .playlists
        )

        return items.compactMap { item in
            guard let id = item.id,
                  let title = item.snippet?.title else {
                return nil
            }
            return YouTubePlaylist(id: id, title: title)
        }
    }

    func addToPlaylist(playlistId: String, videoId: String) async throws {
        beginLoading()
        defer { endLoading() }

        let token = try await getValidAccessToken()
        var lookupComponents = URLComponents(string: "\(YOUTUBE_API_BASE)/playlistItems")
        lookupComponents?.queryItems = [
            URLQueryItem(name: "part", value: "id"),
            URLQueryItem(name: "playlistId", value: playlistId),
            URLQueryItem(name: "videoId", value: videoId),
            URLQueryItem(name: "maxResults", value: "1"),
        ]
        guard let lookupURL = lookupComponents?.url else {
            throw YouTubeError.invalidResponse
        }
        let existing: YouTubeListResponse<YouTubeIdentifierResource> = try await apiGet(
            url: lookupURL.absoluteString,
            token: token,
            operation: .playlistItems
        )
        if !existing.items.isEmpty {
            LOG("Broadcast is already in playlist \(playlistId)", level: .debug)
            return
        }

        let url = "\(YOUTUBE_API_BASE)/playlistItems?part=snippet"

        let body: [String: Any] = [
            "snippet": [
                "playlistId": playlistId,
                "resourceId": [
                    "kind": "youtube#video",
                    "videoId": videoId,
                ],
            ],
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: body)
        LOG("Adding video \(videoId) to playlist \(playlistId)", level: .debug)
        let inserted: YouTubeIdentifierResource = try await apiPost(
            url: url,
            token: token,
            jsonBody: jsonData,
            operation: .insertPlaylistItem
        )
        guard inserted.id != nil else {
            throw YouTubeError.invalidResponse
        }

        LOG("Added broadcast to playlist \(playlistId)", level: .debug)
    }

    // MARK: - YouTube API: Planned streams

    /// Today's planned broadcasts across the channel, whatever key they are bound
    /// to, excluding Tubeist's own. `streamKey` only names the phone's stream.
    func loadPlannedBroadcasts(forStreamKey streamKey: String, calendar: Calendar = .current) async throws -> YouTubePlannedStreams {
        beginLoading()
        defer { endLoading() }

        let scope = try authorizationScope()
        let stream = try await selectedBroadcast(forStreamKey: streamKey).stream
        let token = try await getValidAccessToken()
        let title = try await streamByID(stream.id, token: token)?.snippet?.title
        try checkAuthorization(scope)
        let streams = try await listBroadcastKeyStreams(token: token, scope: scope).streams
        let items: [YouTubeBroadcastResource] = try await paginatedItems(
            url: "\(YOUTUBE_API_BASE)/liveBroadcasts?part=snippet,contentDetails,status&broadcastStatus=upcoming&broadcastType=all&maxResults=50",
            token: token, operation: .broadcasts
        )
        try checkAuthorization(scope)
        let upcoming = items.compactMap(\.broadcast)
        let remembered = discoveryCache.rememberedCreatedBroadcastIDs(scope: scope)
        let broadcasts = PlannedStreams.today(upcoming, remembered: remembered, now: now(), calendar: calendar)
        let listed = Set(broadcasts.map(\.id))
        for broadcast in upcoming where !listed.contains(broadcast.id) {
            let reason = PlannedStreams.exclusionReason(broadcast, remembered: remembered, now: now(), calendar: calendar)
            diagnostics.log("YouTube planned streams: '\(broadcast.title)' not listed: \(reason)", .debug)
        }
        let needing = BroadcastKeys.broadcastsNeedingOwnKey(upcoming: upcoming, streams: streams, remembered: remembered)
        return YouTubePlannedStreams(
            streamTitle: title, broadcasts: broadcasts,
            needsOwnKey: Set(needing.map(\.id)).intersection(listed),
            keyTitles: Dictionary(streams.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        )
    }

    /// The first of `playlists` (in order) that contains `videoId`.
    func playlistMembership(videoId: String, among playlists: [YouTubePlaylist]) async throws -> YouTubePlaylistMembership? {
        beginLoading()
        defer { endLoading() }

        let scope = try authorizationScope()
        let token = try await getValidAccessToken()
        for playlist in playlists {
            let url = try resourceURL("playlistItems", query: [
                .init(name: "part", value: "id"), .init(name: "playlistId", value: playlist.id),
                .init(name: "videoId", value: videoId), .init(name: "maxResults", value: "1"),
            ])
            let found: YouTubeListResponse<YouTubeIdentifierResource> = try await apiGet(
                url: url, token: token, operation: .playlistItems)
            try checkAuthorization(scope)
            if let itemId = found.items.first?.id {
                return YouTubePlaylistMembership(playlistId: playlist.id, itemId: itemId)
            }
        }
        return nil
    }

    /// Public thumbnail image: no credentials are attached.
    func downloadThumbnail(from url: String) async throws -> Data {
        guard let requestURL = URL(string: url) else { throw YouTubeError.invalidResponse }
        var request = URLRequest(url: requestURL)
        request.timeoutInterval = 30
        let data = try await requestExecutor.data(for: request, operation: .thumbnailDownload)
        guard data.count <= 2_000_000 else { throw YouTubeError.thumbnailTooLarge }
        return data
    }

    func removeFromPlaylist(itemId: String) async throws {
        beginLoading()
        defer { endLoading() }

        let scope = try authorizationScope()
        let token = try await getValidAccessToken()
        guard let url = URL(string: try resourceURL("playlistItems", query: [.init(name: "id", value: itemId)])) else {
            throw YouTubeError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30
        _ = try await authenticatedData(for: request, fallbackToken: token, operation: .deletePlaylistItem)
        try checkAuthorization(scope)
    }

    // MARK: - YouTube API: Broadcast keys

    /// Settings action: gives every upcoming planned broadcast its own broadcast key,
    /// then lists again to verify, with one more pass for anything still sharing.
    func assignBroadcastKeys() async throws -> BroadcastKeyAssignmentResult {
        beginLoading()
        defer { endLoading() }

        let scope = try authorizationScope()
        let remembered = discoveryCache.rememberedCreatedBroadcastIDs(scope: scope)
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        var listing = try await broadcastKeyListing(token: token, scope: scope)
        var pending = Self.broadcastsToMove(listing, remembered: remembered)
        diagnostics.log("YouTube stream keys: \(listing.upcoming.count) upcoming broadcasts; \(pending.count) broadcasts need their own key", .debug)
        var moved: Set<String> = []
        var reasons: [String: String] = [:]
        for _ in 1...2 where !pending.isEmpty {
            var free = listing.freeKeys
            for broadcast in pending {
                do {
                    _ = try await moveToOwnKey(broadcast, free: &free, streams: &listing.streams, token: token, scope: scope)
                    moved.insert(broadcast.id)
                    reasons[broadcast.id] = nil
                } catch where !Self.endsBroadcastKeyAssignment(error) {
                    let failure = YouTubeDiagnostics.failure(error)
                    diagnostics.log("YouTube stream keys: could not move a broadcast; \(failure)", .warning)
                    reasons[broadcast.id] = failure
                }
            }
            listing.upcoming = try await listBroadcasts("upcoming", token: token, scope: scope)
            pending = Self.broadcastsToMove(listing, remembered: remembered)
        }

        let planned = Set(listing.upcoming.filter { BroadcastKeys.isPlannedBroadcast($0, remembered: remembered) }.map(\.id))
        // Never moved: someone may be streaming to that key right now.
        let held = Self.broadcastsOnReceivingKeys(listing, remembered: remembered)
        let failures = pending.map { BroadcastKeyFailure(title: $0.title, reason: reasons[$0.id] ?? "still shares a key") }
            + held.map { BroadcastKeyFailure(title: $0.title, reason: "its key is receiving video") }
        let failed = Set((pending + held).map(\.id))
        let movedCount = planned.intersection(moved).subtracting(failed).count
        diagnostics.log("YouTube stream keys: \(planned.count) broadcasts; \(movedCount) moved; \(failures.count) failed", .debug)
        return BroadcastKeyAssignmentResult(
            total: planned.count, moved: movedCount,
            alreadySet: planned.count - movedCount - planned.intersection(failed).count, failures: failures
        )
    }

    /// Start fixes: moves the given planned broadcasts off a shared or non-broadcast
    /// key. A broadcast already alone on a broadcast key is left as it is.
    func moveToOwnBroadcastKeys(broadcastIDs: [String]) async throws {
        beginLoading()
        defer { endLoading() }

        let scope = try authorizationScope()
        let remembered = discoveryCache.rememberedCreatedBroadcastIDs(scope: scope)
        let token = try await getValidAccessToken()
        try checkAuthorization(scope)
        var listing = try await broadcastKeyListing(token: token, scope: scope)
        let needing = Set(BroadcastKeys.broadcastsNeedingOwnKey(
            upcoming: listing.upcoming, streams: listing.streams, remembered: remembered).map(\.id))
        var free = listing.freeKeys
        var moved: [String] = []
        var targets: [String: String] = [:]
        for id in broadcastIDs {
            let broadcast = listing.upcoming.first { $0.id == id }
            guard let broadcast = broadcast, BroadcastKeys.isPlannedBroadcast(broadcast, remembered: remembered) else {
                throw YouTubeError.plannedBroadcastUnavailable(broadcast?.title ?? id)
            }
            guard !listing.receiving.contains(broadcast.boundStreamId ?? ""),
                  !listing.active.contains(where: { $0.boundStreamId == broadcast.boundStreamId && broadcast.boundStreamId != nil }) else {
                throw YouTubeError.keyInUse(broadcast.title)
            }
            guard needing.contains(id) else {
                diagnostics.log("YouTube stream keys: '\(broadcast.title)' is already alone on a Tubeist key", .debug)
                continue
            }
            targets[id] = try await moveToOwnKey(broadcast, free: &free, streams: &listing.streams, token: token, scope: scope)
            moved.append(id)
        }
        // Another phone may have picked the same free key at the same moment:
        // list again and move once more; a key taken a second time ends it.
        for attempt in 1...2 where !moved.isEmpty {
            listing = try await listingAfterMoves(targets.filter { moved.contains($0.key) }, token: token, scope: scope)
            let taken = Self.movedBroadcastsOnTakenKeys(moved, listing: listing)
            moved = []
            guard let first = taken.first else { break }
            guard attempt == 1 else {
                diagnostics.log("YouTube stream keys: \(taken.count) moved broadcasts lost their key again", .warning)
                throw YouTubeError.keyInUse(first.title)
            }
            diagnostics.log("YouTube stream keys: \(taken.count) moved broadcasts share their new key; moving again", .warning)
            free = listing.freeKeys
            for broadcast in taken {
                targets[broadcast.id] = try await moveToOwnKey(
                    broadcast, free: &free, streams: &listing.streams, token: token, scope: scope)
                moved.append(broadcast.id)
            }
        }
    }

    static let keyMoveConfirmationAttempts = 6

    /// Lists until YouTube reports every moved broadcast on its new key, both in
    /// the listing and by ID as Start reads it. Reads just after a bind can
    /// still show the old key, which would look like a conflict again.
    private func listingAfterMoves(
        _ targets: [String: String], token: String, scope: String
    ) async throws -> BroadcastKeyListing {
        var attempt = 1
        while true {
            let listing = try await broadcastKeyListing(token: token, scope: scope)
            var stale: [String] = []
            for (id, key) in targets.sorted(by: { $0.key < $1.key }) {
                let listed = listing.upcoming.first { $0.id == id }?.boundStreamId
                let fetched = listed == key ? try await plannedBroadcast(id: id, scope: scope)?.boundStreamId : listed
                if fetched != key { stale.append(listing.upcoming.first { $0.id == id }?.title ?? id) }
            }
            guard let first = stale.first else { return listing }
            guard attempt < Self.keyMoveConfirmationAttempts else {
                diagnostics.log("YouTube stream keys: YouTube still reports '\(first)' on its old key", .debug)
                throw YouTubeError.keyMoveUnconfirmed(first)
            }
            diagnostics.log("YouTube stream keys: '\(first)' not yet reported on its new key; checking again", .debug)
            attempt += 1
            try await sleep(.seconds(2))
        }
    }

    /// Of the broadcasts just moved, those whose new key has anything else bound
    /// to it or is receiving video.
    private static func movedBroadcastsOnTakenKeys(_ ids: [String], listing: BroadcastKeyListing) -> [YouTubeBroadcast] {
        ids.compactMap { id in
            guard let broadcast = listing.upcoming.first(where: { $0.id == id }), let key = broadcast.boundStreamId else {
                return nil
            }
            let shared = (listing.upcoming + listing.active).contains { $0.id != id && $0.boundStreamId == key }
            return shared || listing.receiving.contains(key) ? broadcast : nil
        }
    }

    private struct BroadcastKeyListing {
        var upcoming: [YouTubeBroadcast]
        let active: [YouTubeBroadcast]
        var streams: [BroadcastKeyStream]
        /// Streams receiving video are never free, whatever is bound to them.
        let receiving: Set<String>

        var freeKeys: [BroadcastKeyStream] {
            BroadcastKeys.freeKeys(streams.filter { !receiving.contains($0.id) }, upcoming: upcoming, active: active)
        }
    }

    private func broadcastKeyListing(token: String, scope: String) async throws -> BroadcastKeyListing {
        let upcoming = try await listBroadcasts("upcoming", token: token, scope: scope)
        let active = try await listBroadcasts("active", token: token, scope: scope)
        let (streams, receiving) = try await listBroadcastKeyStreams(token: token, scope: scope)
        return BroadcastKeyListing(upcoming: upcoming, active: active, streams: streams, receiving: receiving)
    }

    /// The channel's reusable streams by ID and title, and which receive video now.
    private func listBroadcastKeyStreams(token: String, scope: String) async throws
        -> (streams: [BroadcastKeyStream], receiving: Set<String>) {
        let resources: [YouTubeLiveStreamResource] = try await paginatedItems(
            url: "\(YOUTUBE_API_BASE)/liveStreams?part=snippet,status&mine=true&maxResults=50",
            token: token, operation: .streams
        )
        try checkAuthorization(scope)
        // Only IDs, titles and status; the secret ingestion key is never fetched.
        let streams = resources.compactMap { resource in
            resource.id.map { BroadcastKeyStream(id: $0, title: resource.snippet?.title ?? "") }
        }
        let receiving = Set(resources.filter { $0.status?.streamStatus == "active" }.compactMap(\.id))
        return (streams, receiving)
    }

    private func listBroadcasts(_ status: String, token: String, scope: String) async throws -> [YouTubeBroadcast] {
        let items: [YouTubeBroadcastResource] = try await paginatedItems(
            url: "\(YOUTUBE_API_BASE)/liveBroadcasts?part=snippet,contentDetails,status&broadcastStatus=\(status)&broadcastType=all&maxResults=50",
            token: token, operation: .broadcasts
        )
        try checkAuthorization(scope)
        return items.compactMap(\.broadcast)
    }

    /// Broadcasts that need their own key, except any whose key receives video.
    /// Where only planned broadcasts share a broadcast key, one of them stays (the
    /// one with auto-start on), so the others' moves leave it alone there.
    private static func broadcastsToMove(_ listing: BroadcastKeyListing, remembered: Set<String>) -> [YouTubeBroadcast] {
        let needing = BroadcastKeys.broadcastsNeedingOwnKey(
            upcoming: listing.upcoming, streams: listing.streams, remembered: remembered)
            .filter { !listing.receiving.contains($0.boundStreamId ?? "") }
        let needingIDs = Set(needing.map(\.id))
        let broadcastKeyIDs = Set(listing.streams.filter { BroadcastKeys.isBroadcastKey(title: $0.title) }.map(\.id))
        var staying: Set<String> = []
        var seenKeys: Set<String> = []
        for broadcast in needing {
            guard let key = broadcast.boundStreamId, broadcastKeyIDs.contains(key), seenKeys.insert(key).inserted else { continue }
            let onKey = listing.upcoming.filter { $0.boundStreamId == key }
            guard onKey.allSatisfy({ needingIDs.contains($0.id) }) else { continue }
            if let keep = onKey.first(where: \.enableAutoStart) ?? onKey.first { staying.insert(keep.id) }
        }
        return needing.filter { !staying.contains($0.id) }
    }

    /// Broadcasts needing their own key that Assign leaves alone because their
    /// key is receiving video.
    private static func broadcastsOnReceivingKeys(_ listing: BroadcastKeyListing, remembered: Set<String>) -> [YouTubeBroadcast] {
        BroadcastKeys.broadcastsNeedingOwnKey(upcoming: listing.upcoming, streams: listing.streams, remembered: remembered)
            .filter { listing.receiving.contains($0.boundStreamId ?? "") }
    }

    private func moveToOwnKey(
        _ broadcast: YouTubeBroadcast, free: inout [BroadcastKeyStream], streams: inout [BroadcastKeyStream],
        token: String, scope: String
    ) async throws -> String {
        let key: BroadcastKeyStream
        if free.isEmpty {
            key = try await createBroadcastKey(
                number: BroadcastKeys.nextNumber(existingTitles: streams.map(\.title)), token: token, scope: scope)
            streams.append(key)
        } else {
            // At random, so two phones fixing at once rarely pick the same key.
            key = takeRandomKey(from: &free)
        }
        do {
            _ = try await bind(broadcastID: broadcast.id, to: key.id, token: token, scope: scope)
        } catch {
            // The key is still free; offer it to the next broadcast.
            free.insert(key, at: 0)
            throw error
        }
        let from = streams.first { $0.id == broadcast.boundStreamId }?.title ?? "no key"
        diagnostics.log("YouTube stream keys: moved '\(broadcast.title)' from '\(from)' to '\(key.title)'", .debug)
        return key.id
    }

    private func createBroadcastKey(number: Int, token: String, scope: String) async throws -> BroadcastKeyStream {
        let title = BroadcastKeys.title(number: number)
        try checkAuthorization(scope)
        let resource = try await insertReusableHLSStream(title: title, token: token)
        try checkAuthorization(scope)
        guard let id = resource.id, !id.isEmpty else { throw YouTubeError.invalidResponse }
        diagnostics.log("YouTube stream keys: created a reusable HLS broadcast key", .debug)
        return BroadcastKeyStream(id: id, title: title)
    }

    /// Sign-in problems and cancellation end the whole action; anything else
    /// is reported against the one broadcast.
    private static func endsBroadcastKeyAssignment(_ error: Error) -> Bool {
        if YouTubeDiagnostics.isCancellation(error) { return true }
        switch error as? YouTubeError {
        case .notSignedIn, .noClientId, .authFailed, .tokenRefreshFailed, .apiError(401, _): return true
        default: return false
        }
    }

    // MARK: - HTTP Helpers

    private func apiGet<Response: Decodable & Sendable>(
        url: String,
        token: String,
        operation: YouTubeAPIOperation
    ) async throws -> Response {
        guard let requestURL = URL(string: url) else {
            throw YouTubeError.invalidResponse
        }
        var request = URLRequest(url: requestURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let data = try await authenticatedData(for: request, fallbackToken: token, operation: operation)
        return try requestExecutor.decode(Response.self, from: data, operation: operation)
    }

    private func paginatedItems<Item: Decodable & Sendable>(
        url: String,
        token: String,
        operation: YouTubeAPIOperation,
        stopAfterPage: @MainActor ([Item]) async throws -> Bool = { _ in false },
        stoppedEarly: @MainActor (_ morePages: Bool) -> Void = { _ in }
    ) async throws -> [Item] {
        guard let baseComponents = URLComponents(string: url) else {
            throw YouTubeError.invalidResponse
        }

        var items: [Item] = []
        var pageToken: String?
        var seenPageTokens: Set<String> = []
        var pageNumber = 0

        repeat {
            var components = baseComponents
            if let pageToken {
                components.queryItems = (components.queryItems ?? []) + [
                    URLQueryItem(name: "pageToken", value: pageToken),
                ]
            }
            // Page tokens are opaque. URLComponents leaves '+' literal, but
            // form-style query decoders interpret it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
            guard let pageURL = components.url else {
                throw YouTubeError.invalidResponse
            }

            let page: YouTubeListResponse<Item>
            do {
                page = try await apiGet(url: pageURL.absoluteString, token: token, operation: operation)
            } catch {
                let failure = YouTubeDiagnostics.failure(error)
                if failure != "cancelled" {
                    // Report token characteristics, never the token itself.
                    diagnostics.log("YouTube \(operation.rawValue): page \(pageNumber + 1) failed after \(items.count) items; page token present=\(pageToken != nil); token contains plus=\(pageToken?.contains("+") == true); \(failure)", .error)
                }
                throw error
            }
            pageNumber += 1
            diagnostics.log("YouTube \(operation.rawValue): page \(pageNumber), \(page.items.count) items; more pages=\(page.nextPageToken?.isEmpty == false)", .debug)
            items.append(contentsOf: page.items)
            if try await stopAfterPage(page.items) {
                stoppedEarly(page.nextPageToken?.isEmpty == false)
                diagnostics.log("YouTube \(operation.rawValue): matched on page \(pageNumber); stopping discovery", .debug)
                break
            }

            guard let nextPageToken = page.nextPageToken,
                  !nextPageToken.isEmpty else {
                pageToken = nil
                continue
            }
            guard seenPageTokens.insert(nextPageToken).inserted else {
                diagnostics.log("YouTube \(operation.rawValue): repeated pagination token", .error)
                throw YouTubeError.invalidResponse
            }
            pageToken = nextPageToken
        } while pageToken != nil

        return items
    }

    private func apiPut<Response: Decodable & Sendable>(
        url: String,
        token: String,
        jsonBody: Data,
        etag: String?,
        operation: YouTubeAPIOperation
    ) async throws -> Response {
        guard let requestURL = URL(string: url) else {
            throw YouTubeError.invalidResponse
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let etag, !etag.isEmpty {
            // A Studio edit after preflight must win over this stale copy.
            let quoted = etag.hasPrefix("\"") || etag.hasPrefix("W/\"") ? etag : "\"\(etag)\""
            request.setValue(quoted, forHTTPHeaderField: "If-Match")
        }
        request.httpBody = jsonBody
        request.timeoutInterval = 30
        let data = try await authenticatedData(for: request, fallbackToken: token, operation: operation)
        return try requestExecutor.decode(Response.self, from: data, operation: operation)
    }

    private func apiPost<Response: Decodable & Sendable>(
        url: String,
        token: String,
        jsonBody: Data,
        operation: YouTubeAPIOperation
    ) async throws -> Response {
        guard let requestURL = URL(string: url) else {
            throw YouTubeError.invalidResponse
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonBody
        request.timeoutInterval = 30
        let data = try await authenticatedData(for: request, fallbackToken: token, operation: operation)
        return try requestExecutor.decode(Response.self, from: data, operation: operation)
    }

    private func postForm(url: String, body: [String: String], operation: YouTubeAPIOperation) async throws -> Data {
        guard let requestURL = URL(string: url) else {
            throw YouTubeError.invalidResponse
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = FormURLEncoder.encode(body)
        request.timeoutInterval = 30
        return try await requestExecutor.data(for: request, operation: operation)
    }

    private func authenticatedData(
        for originalRequest: URLRequest,
        fallbackToken: String,
        operation: YouTubeAPIOperation
    ) async throws -> Data {
        var request = originalRequest
        var token = fallbackToken

        for attempt in 0...1 {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            do {
                return try await requestExecutor.data(for: request, operation: operation)
            } catch YouTubeError.apiError(let statusCode, _) where statusCode == 401 && attempt == 0 {
                // Never replay an old account's request using a new login.
                guard tokenStore.accessToken == token else { throw YouTubeError.notSignedIn }
                diagnostics.log("YouTube \(operation.rawValue): HTTP 401; refreshing authorization before one retry", .warning)
                token = try await refreshAccessToken()
            }
        }
        throw YouTubeError.tokenRefreshFailed
    }

    // MARK: - PKCE Helpers

    private func generateCodeVerifier() throws -> String {
        try generateRandomURLSafeString(byteCount: 32)
    }

    private func generateRandomURLSafeString(byteCount: Int) throws -> String {
        var buffer = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) == errSecSuccess else {
            throw YouTubeError.authFailed("Secure random generation failed")
        }
        return Data(buffer).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func generateCodeChallenge(from verifier: String) -> String {
        guard let data = verifier.data(using: .utf8) else { return verifier }
        let hash = SHA256.hash(data: data)
        return Data(hash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - UIImage Thumbnail Resizing

extension UIImage {
    func scaledToFit(maxWidth: CGFloat, maxHeight: CGFloat) -> UIImage? {
        let width = size.width * scale
        let height = size.height * scale
        guard width > 0, height > 0, maxWidth >= 1, maxHeight >= 1 else { return nil }
        let ratio = min(maxWidth / width, maxHeight / height)
        guard ratio < 1 else { return self }
        let newSize = CGSize(width: max(1, floor(width * ratio)), height: max(1, floor(height * ratio)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    func jpegDataWithinLimit(maxBytes: Int) -> Data? {
        guard maxBytes > 0 else { return nil }
        var quality: CGFloat = 0.9
        while quality >= 0.1 {
            if let data = jpegData(compressionQuality: quality), data.count <= maxBytes {
                return data
            }
            quality -= 0.1
        }
        return nil
    }
}

private final class AuthenticationContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?

    init(_ continuation: CheckedContinuation<URL, Error>) {
        self.continuation = continuation
    }

    func resume(returning url: URL) {
        take()?.resume(returning: url)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<URL, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let value = continuation
        continuation = nil
        return value
    }
}

// MARK: - ASWebAuthenticationSession Presentation Context

@MainActor
final class ASWebAuthPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding, Sendable {
    static let shared = ASWebAuthPresentationContext()

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                  let window = windowScene.windows.first else {
                return ASPresentationAnchor()
            }
            return window
        }
    }
}

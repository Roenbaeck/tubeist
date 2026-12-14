// Covers the parts of WatchSessionManager's command handling that don't
// require a real camera/network session: decode failures and the guards
// that return before ever touching Streamer.shared, plus highlight
// bridging (which goes through the fakeable HighlightRequestBridge.handler
// closure, the same seam SaveHighlightIntent already uses).
import Foundation
import Testing
@testable import Tubeist

private func decode(_ reply: WatchCommandReply) -> (success: Bool, message: String?) {
    (reply.success, reply.message)
}

@MainActor
private final class RecheckCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@Suite(.serialized)
struct WatchSessionManagerTests {
    @Test @MainActor
    func settingsDisablesWatchStartUntilDismissal() async {
        let manager = WatchSessionManager(isAppActive: { true })
        let app = AppState()
        app.isAppInitialization = false
        app.isSettingsPresented = true
        manager.appState = app
        #expect(!manager.currentSnapshot(appState: app).isAppActive)
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(decode(reply) == (false, "Close Settings on your iPhone before starting"))
        #expect(app.streamSessionState == .idle)
        app.isSettingsPresented = false
        #expect(manager.currentSnapshot(appState: app).isAppActive)
    }

    @Test @MainActor
    func keyConflictFromWatchStartAsksForThePhone() async {
        let conflict = YouTubeKeyConflict(
            kind: .plannedNeedsOwnKey, broadcastTitle: "Match 5", otherTitle: "Match 6", broadcastIDsToMove: ["b5"]
        )
        let manager = WatchSessionManager(isAppActive: { true }, startStream: { _ in
            throw YouTubeError.keyConflict(conflict)
        })
        let app = AppState()
        app.isAppInitialization = false
        manager.appState = app
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(reply.success)
        for _ in 0..<200 where app.activeAlert == nil { await Task.yield() }
        #expect(app.activeAlert == "Open Tubeist on the phone to set up 'Match 5'.")
    }

    @Test @MainActor
    func otherWatchStartErrorsKeepTheirOwnMessage() async {
        let manager = WatchSessionManager(isAppActive: { true }, startStream: { _ in
            throw YouTubeError.keyBlocked("Match 5")
        })
        let app = AppState()
        app.isAppInitialization = false
        manager.appState = app
        _ = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        for _ in 0..<200 where app.activeAlert == nil { await Task.yield() }
        #expect(app.activeAlert == YouTubeError.keyBlocked("Match 5").localizedDescription)
    }

    @Test @MainActor
    func startIsRejectedWhenPhoneIsInactive() async {
        let manager = WatchSessionManager(isAppActive: { false })
        let appState = AppState()
        appState.isAppInitialization = false
        manager.appState = appState
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(reply.success == false)
        #expect(reply.message == "Open Tubeist on your iPhone before starting")
    }

    @Test @MainActor
    func unrecognizedCommandIsRejected() async throws {
        let manager = WatchSessionManager()
        manager.appState = AppState()
        let reply = await manager.handle(rawCommand: "not-a-real-command")
        #expect(decode(reply) == (false, "Unrecognized command"))
    }

    @Test @MainActor
    func missingCommandIsRejected() async throws {
        let manager = WatchSessionManager()
        manager.appState = AppState()
        let reply = await manager.handle(rawCommand: nil)
        #expect(decode(reply) == (false, "Unrecognized command"))
    }

    @Test @MainActor
    func commandsAreRejectedBeforeAppStateIsInstalled() async throws {
        let manager = WatchSessionManager()
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(decode(reply) == (false, "Tubeist is not ready"))
    }

    @Test(arguments: ["live", "testing"], [true, false]) @MainActor
    func previousYouTubeBroadcastBlocksOnlyStreamingStarts(status: String, streaming: Bool) async {
        let defaults = UserDefaults.standard
        let previousStream = defaults.object(forKey: "Stream")
        let previousRecord = defaults.object(forKey: "Record")
        defer {
            defaults.set(previousStream, forKey: "Stream")
            defaults.set(previousRecord, forKey: "Record")
        }
        Settings.stream = streaming
        Settings.record = true
        let app = AppState()
        app.isAppInitialization = false
        app.youtubeStatus = status
        let manager = WatchSessionManager(isAppActive: { true }, startStream: { _ in })
        manager.appState = app
        #expect(app.isWaitingForPreviousYouTubeStream == streaming)
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(reply.success == !streaming)
        #expect(reply.message == (streaming ? "YouTube is still finishing the previous stream" : nil))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) @MainActor
    func startRechecksACachedPreviousBroadcastBeforeRefusing(stillActive: Bool) async {
        let defaults = UserDefaults.standard
        let previousStream = defaults.object(forKey: "Stream")
        defer { defaults.set(previousStream, forKey: "Stream") }
        Settings.stream = true
        let app = AppState()
        app.isAppInitialization = false
        app.youtubeStatus = "live"
        app.youtubeBroadcastId = "previous"
        let rechecks = RecheckCounter()
        let starts = RecheckCounter()
        let manager = WatchSessionManager(isAppActive: { true }, startStream: { _ in starts.increment() },
                                          previousYouTubeStreamIsActive: { _ in
            rechecks.increment()
            return stillActive
        })
        manager.appState = app
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(rechecks.count == 1)
        #expect(reply.success == !stillActive)
        #expect(reply.message == (stillActive ? "YouTube is still finishing the previous stream" : nil))
        if reply.success {
            while starts.count == 0 { await Task.yield() }
        }
    }

    @Test @MainActor
    func startRequiresAnIdlePhoneAndTheLastSessionSeenByTheWatch() async throws {
        let app = AppState()
        app.isAppInitialization = false
        let manager = WatchSessionManager(isAppActive: { true }, startStream: { _ in })
        manager.appState = app
        app.setStreamSessionState(.preparing)
        let id = try #require(app.activitySession?.id)
        for state in [StreamSessionState.preparing, .live, .stopping] {
            app.setStreamSessionState(state)
            let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue, sessionID: id)
            #expect(!reply.success)
        }
        app.setStreamSessionState(.idle)
        for stale in [nil, UUID()] as [UUID?] {
            let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue, sessionID: stale)
            #expect(!reply.success)
        }
        let current = await manager.handle(rawCommand: WatchCommand.start.rawValue, sessionID: id)
        #expect(current.success)
    }

    @Test @MainActor
    func startRevalidatesTheSessionAfterTheYouTubeRecheck() async {
        let defaults = UserDefaults.standard
        let previousStream = defaults.object(forKey: "Stream")
        defer { defaults.set(previousStream, forKey: "Stream") }
        Settings.stream = true
        let app = AppState()
        app.isAppInitialization = false
        app.youtubeStatus = "live"
        let manager = WatchSessionManager(isAppActive: { true }, startStream: { _ in
            Issue.record("Stale Start was dispatched")
        }, previousYouTubeStreamIsActive: { app in
            app.setStreamSessionState(.preparing)
            app.setStreamSessionState(.stopping)
            app.setStreamSessionState(.idle)
            return false
        })
        manager.appState = app
        let reply = await manager.handle(rawCommand: WatchCommand.start.rawValue)
        #expect(!reply.success)
    }

    @Test @MainActor
    func highlightIsRejectedWithoutAnActiveSession() async throws {
        let manager = WatchSessionManager()
        let appState = AppState()
        appState.activitySession = nil
        manager.appState = appState
        let reply = await manager.handle(rawCommand: WatchCommand.saveHighlight.rawValue, sessionID: appState.activitySession?.id)
        #expect(decode(reply) == (false, "No active session"))
    }

    @Test @MainActor
    func highlightBridgesToTheSameHandlerTheLiveActivityUses() async throws {
        let manager = WatchSessionManager()
        let appState = AppState()
        let sessionID = UUID()
        appState.activitySession = StreamActivitySession(
            id: sessionID, requestedAt: Date(), streamsToYouTube: true
        )
        manager.appState = appState
        defer { HighlightRequestBridge.handler = nil }

        var requestedSessionID: UUID?
        HighlightRequestBridge.handler = { id in requestedSessionID = id }
        let reply = await manager.handle(rawCommand: WatchCommand.saveHighlight.rawValue, sessionID: appState.activitySession?.id)
        #expect(decode(reply) == (true, nil))
        #expect(requestedSessionID == sessionID)
    }

    @Test @MainActor
    func highlightFailureIsSurfacedRatherThanSwallowed() async throws {
        let manager = WatchSessionManager()
        let appState = AppState()
        appState.activitySession = StreamActivitySession(
            id: UUID(), requestedAt: Date(), streamsToYouTube: true
        )
        manager.appState = appState
        defer { HighlightRequestBridge.handler = nil }

        HighlightRequestBridge.handler = { _ in throw HighlightIntentError.unavailable }
        let reply = await manager.handle(rawCommand: WatchCommand.saveHighlight.rawValue, sessionID: appState.activitySession?.id)
        #expect(reply.success == false)
        #expect(reply.message == HighlightIntentError.unavailable.errorDescription)
    }

    @Test @MainActor
    func oldSessionCommandsCannotAffectANewSession() async {
        let manager = WatchSessionManager()
        let appState = AppState()
        appState.activitySession = StreamActivitySession(id: UUID(), requestedAt: Date(), streamsToYouTube: true)
        manager.appState = appState
        for command in [WatchCommand.stop, .saveHighlight] {
            let reply = await manager.handle(rawCommand: command.rawValue, sessionID: UUID())
            #expect(reply.success == false)
            #expect(reply.message == "Session changed; wait for the Watch to update")
        }
    }

    @Test func replyStructRoundTripsThroughPropertyListEncoding() throws {
        let data = try PropertyListEncoder().encode(WatchCommandReply.failure("nope"))
        let decoded = try PropertyListDecoder().decode(WatchCommandReply.self, from: data)
        #expect(decode(decoded) == (false, "nope"))
    }
}

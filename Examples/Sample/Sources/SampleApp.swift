import PurpleumeRTC
import SwiftUI

// Minimal purpleUMe sample: join with a token, local preview, remote grid, camera switch,
// mute, in-app screen share, stats.
//
// The token comes from your own backend (POST /v1/tokens with an API key). For a quick try,
// paste one into the text field. Never ship an API key in an app.

@main
struct SampleApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

/// Owns the room and turns its events into a short log.
@MainActor
final class CallModel: ObservableObject {
    @Published var room: Room?
    @Published var connecting = false
    @Published var errorText: String?
    @Published var log: [String] = []
    @Published var statsText = ""
    @Published var microphoneMuted = false
    @Published var cameraMuted = false
    @Published var sharingScreen = false

    private var eventTask: Task<Void, Never>?

    func join(token: String, rtcUrl: String) async {
        guard room == nil, !connecting else { return }
        connecting = true
        errorText = nil
        defer { connecting = false }
        do {
            var options = ConnectOptions()
            if !rtcUrl.isEmpty { options.rtcUrl = rtcUrl }
            options.logLevel = .info
            let room = try await Room.connect(token: token, options: options)
            self.room = room
            eventTask = Task { [weak self] in
                for await event in room.events {
                    self?.handle(event)
                }
            }
            try await room.localParticipant.publishMicrophone()
            try await room.localParticipant.publishCamera()
        } catch let error as PurpleumeError {
            errorText = "\(error.code.rawValue): \(error.message)"
        } catch {
            errorText = "unexpected error"
        }
    }

    func leave() async {
        await room?.disconnect()
        eventTask?.cancel()
        eventTask = nil
        room = nil
        microphoneMuted = false
        cameraMuted = false
        sharingScreen = false
        statsText = ""
    }

    func toggleMicrophone() async {
        guard let local = room?.localParticipant else { return }
        do {
            try await local.setMuted(source: .microphone, muted: !microphoneMuted)
            microphoneMuted.toggle()
        } catch {
            note("mute failed")
        }
    }

    func toggleCamera() async {
        guard let local = room?.localParticipant else { return }
        do {
            try await local.setMuted(source: .camera, muted: !cameraMuted)
            cameraMuted.toggle()
        } catch {
            note("mute failed")
        }
    }

    func switchCamera() async {
        do {
            try await room?.localParticipant.switchCamera()
        } catch {
            note("camera switch failed")
        }
    }

    func toggleScreenShare() async {
        guard let local = room?.localParticipant else { return }
        do {
            if sharingScreen {
                try await local.unpublish(source: .screen)
            } else {
                try await local.publishScreen()
            }
            sharingScreen.toggle()
        } catch let error as PurpleumeError {
            note("screen share: \(error.code.rawValue)")
        } catch {
            note("screen share failed")
        }
    }

    func toggleSpeaker() {
        guard let audio = room?.audio else { return }
        do {
            try audio.setOutput(audio.route == .speaker ? .receiver : .speaker)
        } catch {
            note("audio route change failed")
        }
    }

    func refreshStats() async {
        guard let room = room else { return }
        do {
            let s = try await room.stats()
            let rtt = s.rttMs.map { String(format: "%.0f ms", $0) } ?? "-"
            let loss = s.packetLoss.map { String(format: "%.1f %%", $0 * 100) } ?? "-"
            statsText = "rtt \(rtt)  loss \(loss)  up \(s.bitrateUp / 1000) kbps  down \(s.bitrateDown / 1000) kbps  \(s.connectionType?.rawValue ?? "-")"
        } catch {
            statsText = "no stats"
        }
    }

    private func note(_ line: String) {
        // Also on the console, so that a device test can be followed from the Mac
        // (`devicectl device process launch --console`). These lines carry no token.
        print("[sample] " + line)
        log.append(line)
        if log.count > 50 { log.removeFirst(log.count - 50) }
    }

    private func handle(_ event: RoomEvent) {
        switch event {
        case .participantJoined(let participant):
            note("\(participant.identity) joined")
        case .participantLeft(let participant, let reason):
            note("\(participant.identity) left (\(reason ?? "-"))")
        case .trackPaused(let participant, _, _):
            note("\(participant.identity): video paused (poor connection)")
        case .trackResumed(let participant, _, _):
            note("\(participant.identity): video resumed")
        case .moderation(let participant, _, let state, let category, let action, _, let reason, _):
            if state == .paused || state == .resumed {
                note("moderation \(state.rawValue) \(reason ?? "") for \(participant.identity)")
            } else {
                note("moderation \(state.rawValue) (\(category.rawValue), \(action.rawValue)) for \(participant.identity)")
            }
        case .trackModerationStatus(let participant, _, let moderation, let reason, _):
            note("moderation of \(participant.identity)'s video: \(moderation.rawValue) \(reason ?? "")")
        case .moderationStatus(let status):
            note("moderation \(status.available ? "available" : "unavailable") in \(status.processedIn ?? "-")")
        case .reconnecting(let attempt, _):
            note("reconnecting (attempt \(attempt))")
        case .reconnected(let resumed):
            note(resumed ? "reconnected" : "reconnected (rejoined)")
        case .disconnected(let reason, _):
            note("disconnected: \(reason.rawValue)")
            room = nil
        case .audioRouteChanged(let route):
            note("audio route: \(route)")
        default:
            break
        }
    }
}

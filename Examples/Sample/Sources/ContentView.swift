import PurpleumeRTC
import SwiftUI

struct ContentView: View {
    @StateObject private var model = CallModel()
    // For device tests the token can be handed over at launch instead of being pasted:
    //   xcrun devicectl device process launch --device <id> \
    //     --environment-variables '{"PURPLEUME_TOKEN":"<token>"}' com.purpleume.sample
    // The field is only prefilled; joining still takes a tap on Join.
    @State private var token = ProcessInfo.processInfo.environment["PURPLEUME_TOKEN"] ?? ""
    @State private var rtcUrl = ProcessInfo.processInfo.environment["PURPLEUME_RTC_URL"] ?? ""

    var body: some View {
        if let room = model.room {
            CallView(model: model, room: room, local: room.localParticipant)
        } else {
            joinForm
        }
    }

    private var joinForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("purpleUMe sample").font(.title2)
            Text("Connection token (from your backend)").font(.caption)
            TextEditor(text: $token)
                .font(.system(.footnote, design: .monospaced))
                .frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary))
                .autocapitalization(.none)
                .disableAutocorrection(true)
            TextField("Server URL override (optional, e.g. ws://192.168.1.10:7880)", text: $rtcUrl)
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            Button(model.connecting ? "Joining..." : "Join") {
                let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await model.join(token: trimmed, rtcUrl: rtcUrl) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.connecting || token.isEmpty)
            if let error = model.errorText {
                Text(error).foregroundColor(.red).font(.footnote)
            }
            Spacer()
        }
        .padding()
    }
}

struct CallView: View {
    @ObservedObject var model: CallModel
    @ObservedObject var room: Room
    @ObservedObject var local: LocalParticipant

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 8)]

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("\(room.name) (\(room.region))").font(.headline)
                Spacer()
                Text(room.state.rawValue).font(.caption).foregroundColor(.secondary)
            }
            if !local.videoModerated, let reason = local.unmoderatedReason {
                Text("Your video is not moderated (\(reason))").font(.caption).foregroundColor(.orange)
            }
            // An error after joining (a publication that failed): the room stays open.
            if let error = model.errorText {
                Text(error).font(.footnote).foregroundColor(.red)
            }

            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    LocalTile(local: local)
                    ForEach(Array(room.remoteParticipants.values), id: \.id) { participant in
                        RemoteTile(participant: participant)
                    }
                }
            }

            Text(model.statsText).font(.system(.caption2, design: .monospaced))
            HStack {
                Button(model.microphoneMuted ? "Unmute" : "Mute") { Task { await model.toggleMicrophone() } }
                Button(model.cameraMuted ? "Camera on" : "Camera off") { Task { await model.toggleCamera() } }
                Button("Flip") { Task { await model.switchCamera() } }
                Button(model.sharingScreen ? "Stop share" : "Share") { Task { await model.toggleScreenShare() } }
            }
            HStack {
                Button("Speaker") { model.toggleSpeaker() }
                Button("Stats") { Task { await model.refreshStats() } }
                Button("Leave", role: .destructive) { Task { await model.leave() } }
            }
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 80)
        }
        .buttonStyle(.bordered)
        .padding()
    }
}

struct LocalTile: View {
    @ObservedObject var local: LocalParticipant

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // The self-view: the camera publication's track. Mirrored automatically for the front camera.
            TrackVideoView(track: local.getPublication(.camera)?.track)
                .aspectRatio(3 / 4, contentMode: .fit)
                .cornerRadius(8)
            Text("You").font(.caption).padding(4).background(Color.black.opacity(0.5)).foregroundColor(.white)
        }
    }
}

struct RemoteTile: View {
    @ObservedObject var participant: RemoteParticipant

    var body: some View {
        let screen = participant.getPublication(.screen)
        let camera = participant.getPublication(.camera)
        VStack(spacing: 4) {
            if let screen = screen {
                PublicationTile(publication: screen, label: "\(participant.identity) (screen)", fit: .fit)
            }
            if let camera = camera {
                PublicationTile(publication: camera, label: participant.identity, fit: .fill)
            } else if screen == nil {
                Text(participant.identity)
                    .frame(maxWidth: .infinity)
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .background(Color.gray.opacity(0.3))
                    .cornerRadius(8)
            }
        }
    }
}

struct PublicationTile: View {
    @ObservedObject var publication: RemoteTrackPublication
    let label: String
    let fit: VideoView.Fit

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            TrackVideoView(track: publication.track, fit: fit)
                .aspectRatio(3 / 4, contentMode: .fit)
                .cornerRadius(8)
            if publication.paused {
                // The server paused the video to protect audio: show a hint instead of a frozen frame.
                Color.black.opacity(0.6).cornerRadius(8)
                Text("Poor connection").foregroundColor(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 4) {
                Text(label)
                if publication.muted { Text("(muted)") }
                if publication.moderation == .flagged { Text("(flagged)") }
            }
            .font(.caption).padding(4).background(Color.black.opacity(0.5)).foregroundColor(.white)
        }
        .contextMenu {
            Button("Quality: low") { publication.setQuality(.low) }
            Button("Quality: auto") { publication.setQuality(.auto) }
            Button("Prioritise") { publication.setPriority(10) }
        }
    }
}

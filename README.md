# PurpleumeRTC for iOS

The purpleUMe WebRTC SDK for iOS: join a room with a connection token, publish camera,
microphone and screen, subscribe to everyone else.

The first published version supports the region `global`: a token for `global` connects to
`wss://global.rtc.purpleume.com/rtc`.

> Status: beta. The API can change between beta versions.

| | |
| --- | --- |
| Package | `PurpleumeRTC` (Swift Package, tools 5.9) |
| Platforms | iOS 15+. macOS 12 is declared only so that the logic tests run with `swift test` |
| WebRTC | [`webrtc-sdk/Specs`](https://github.com/webrtc-sdk/Specs) `144.7559.15` (Chromium M144), pinned exactly |
| Protocol | purpleUMe [signaling protocol](https://purpleume.com/docs/protocol/) v1 |
| Public contract | Same concepts, names, events, error codes and disconnect reasons as the [Web SDK](https://github.com/purple-computer/purpleume-js-sdk) |

## Install

In Xcode: *File > Add Package Dependencies...*, enter
`https://github.com/purple-computer/purpleume-ios-sdk` and choose *Exact Version* `0.1.0-beta.1`.
Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/purple-computer/purpleume-ios-sdk", exact: "0.1.0-beta.1"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "PurpleumeRTC", package: "purpleume-ios-sdk"),
    ]),
]
```

SwiftPM picks a beta version only when it is named, so `from: "0.1.0"` does not find it.

## Permissions (Info.plist)

| Key | Needed for | Without it |
| --- | --- | --- |
| `NSCameraUsageDescription` | `publishCamera()` | iOS terminates the app on first camera access |
| `NSMicrophoneUsageDescription` | `publishMicrophone()` | iOS terminates the app on first microphone access |
| `UIBackgroundModes` = `audio` | Call audio while the app is in the background | iOS suspends the app; the SDK reconnects when it returns |
| `NSLocalNetworkUsageDescription` | Only for a development server on the LAN (`rtcUrl`) | The connection to the local server is blocked |

Screen sharing with ReplayKit and Bluetooth headsets need no key. A copy-ready fragment is in
[`Examples/Sample/Info.plist`](Examples/Sample/Info.plist).

## Quickstart

```swift
import PurpleumeRTC
import SwiftUI

// 1. Get a connection token from YOUR backend (POST /v1/tokens). Never put an API key in the app.
let token = try await myBackend.fetchToken(room: "standup")

// 2. Join. The server is chosen from the token's region.
let room = try await Room.connect(token: token)

// 3. Publish. Each call prompts for permission the first time.
try await room.localParticipant.publishMicrophone()
try await room.localParticipant.publishCamera()        // front camera, 720p, simulcast

// 4. React to what happens.
Task {
    for await event in room.events {
        switch event {
        case .trackSubscribed(let participant, _, let track) where track.kind == .video:
            print("video from \(participant.identity)")
        case .disconnected(let reason, _):
            print("left: \(reason.rawValue)")
        default:
            break   // new cases are added in minor versions
        }
    }
}

// 5. Leave.
await room.disconnect()
```

Rendering in SwiftUI (`Room`, participants and publications are `ObservableObject`s):

```swift
struct Tile: View {
    @ObservedObject var publication: RemoteTrackPublication
    var body: some View {
        TrackVideoView(track: publication.track)   // UIKit: VideoView().track = publication.track
            .overlay(publication.paused ? Text("Poor connection") : nil)
    }
}
```

Remote audio needs no view: it plays as soon as its track is subscribed.

### The contract in short

| Web (`@purpleume/rtc`) | iOS |
| --- | --- |
| `Room.connect(token, options)` | `Room.connect(token:options:) async throws -> Room` |
| `room.on("event", fn)` | `for await event in room.events` (an `AsyncStream<RoomEvent>`), or `room.delegate` |
| `room.getStats()` | `room.stats()` |
| `localParticipant.publishCamera / publishMicrophone / publishScreen` | same names |
| `localParticipant.publishTrack(track, {source})` | `localParticipant.publish(track:source:options:)` (takes an `RTCMediaStreamTrack`) |
| `unpublish`, `setMuted` | `unpublish(_:)` / `unpublish(source:)`, `setMuted(_:muted:)` / `setMuted(source:muted:)` |
| `publication.subscribe() / unsubscribe() / setQuality() / setPriority()` | same names |
| `publication.paused / quality / priority / layers / moderation / muted` | same names |
| `track.attach(element)` | `videoView.track = track` (or `track.attach(view)`), `TrackVideoView(track:)` |
| `PurpleumeError.code` (`"not_connected"`, ...) | `PurpleumeError.code.rawValue` is the same string |
| `getToken` | `ConnectOptions.tokenProvider` |
| `reconnect: false` | `ConnectOptions.reconnect = nil` |
| `AbortSignal` | cancel the task that awaits `Room.connect` |
| `listRegions()`, `measureRtt(...)` | free functions with the same names |

iOS-only: `localParticipant.switchCamera()`, `room.audio` (speaker / receiver / Bluetooth),
the events `audioRouteChanged` and `audioInterruption`. Web-only: `playbackBlocked`,
`trackRestarted`, `trackEnded`, `devicesChanged`, adaptive stream.

## Camera

```swift
try await room.localParticipant.publishCamera(CameraOptions(position: .back, width: 1280, height: 720))
try await room.localParticipant.switchCamera()                         // same publication, same sid
try await room.localParticipant.setMuted(source: .camera, muted: true) // stays published, sends nothing
```

The simulator has no camera: `publishCamera()` throws `deviceNotFound` there.

### Simulcast

Cameras are published as simulcast by default (`CameraOptions.simulcast`): up to three layers of
the same picture, so that the server can give each subscriber a resolution its downlink carries.

| Short side of the capture | Layers | rids | Scale |
| --- | --- | --- | --- |
| below 270 px | 1 | none | none |
| 270 to 539 px | 2 | `h`, `f` | 2, 1 |
| 540 px and up | 3 | `q`, `h`, `f` | 4, 2, 1 |

The layers share the publication's bitrate budget 1:3:11 (1:3 for two layers) and add up to
exactly that budget, which is never above the server's `maxCameraBitrate`. The rule is the one
of protocol section 4.10 and is the same on every platform. Screen shares are always a single encoding. Simulcast cannot be
switched on a live publication: unpublish and publish again.

As a subscriber:

```swift
publication.setQuality(.low)     // cap what the server forwards; no renegotiation
publication.setPriority(10)      // gets bandwidth first when the downlink is short
publication.paused               // true while the server holds the video back (poor downlink)
videoView.onVideoSizeChange = { size in ... }   // the resolution changes while it plays
```

## Screen share

```swift
try await room.localParticipant.publishScreen()          // system prompt, then this app's screens
try await room.localParticipant.unpublish(source: .screen)
```

`publishScreen()` uses ReplayKit's in-app capture (`RPScreenRecorder.startCapture`). It records
**this app only**, and only while the app is in the foreground. Sharing the whole device (other
apps, the home screen) needs a Broadcast Upload Extension with its own process and an app group;
that is the next step and not part of this version.

## Audio

The SDK configures `AVAudioSession` when the room connects: category `playAndRecord`, mode
`videoChat` (or `voiceChat`), Bluetooth allowed, speaker by default. A headset that is plugged in
or connected takes over automatically.

```swift
try room.audio.setOutput(.speaker)     // .receiver, .bluetooth, .automatic
room.audio.route                       // .speaker, .receiver, .headphones, .bluetooth, .other(...)
room.audio.availableOutputs
```

Using CallKit or managing the session yourself: `ConnectOptions(audio: AudioOptions(manageSession: false))`.

### Background

- With the `audio` background mode, call audio continues in the background.
- The camera cannot run in the background on iOS. The SDK stops capturing and marks the camera
  as muted for the others; it restarts and unmutes when the app returns (unless the user muted it).
- Without the `audio` background mode iOS suspends the app. When it returns, the SDK notices the
  dead connection and resumes the session, or joins afresh when the 60 s resume window has passed.

## Reconnection

Handled by the SDK; the room stays the same object.

| What happened | What the SDK does | Event |
| --- | --- | --- |
| Socket dropped, Wi-Fi to cellular | Reconnects with backoff (300 ms, doubling, 5 s cap, full jitter, 10 attempts) and resumes: same sids, ICE restart | `reconnecting`, `reconnected(resumed: true)` |
| Resume not possible, server restart | Joins afresh: new sids, republishes, resubscribes | `reconnected(resumed: false)` plus `trackUnpublished` / `trackPublished` / `trackSubscribed` |
| Connected through an edge, the room moves to the other core | Nothing: the edge follows the room and keeps the connection | none |
| Connected to a core directly (only while no edge answered) and that connection is lost | Chooses again (normally an edge, the lost core left out) and joins afresh | `reconnected(resumed: false)`; `room.connectionInfo` changes |
| While the socket was down the server muted or unmuted one of your tracks, or one stopped being analysed / is analysed again | On a resume, takes the state of your own tracks from the server's reply. Your own mute always stands (it is sent again if the server missed it): a reconnect never unmutes you | `trackMuted`, `trackModerationStatus` for your own publications, before `reconnected`; previews get the blur or placeholder |
| Token expired or rejected | Asks `tokenProvider` for a new one | none; without a provider the room ends with `unauthorized` |
| Kicked, room closed, replaced, banned | Nothing: these are final | `disconnected(reason:error:)` |

## Moderation

Video can be analysed server-side. The SDK applies what the server announces:

| Server says | SDK |
| --- | --- |
| `moderation` flagged with action `blur` | `VideoView`s of the track are blurred (`ConnectOptions.moderation.autoBlur`, default on), the local preview included |
| flagged with `block` | The server stops forwarding the track; its `VideoView`s show the placeholder (`VideoView.placeholderContent`) until the flag is cleared, the local preview included |
| flagged with `disconnect` | Enforced by the server; you get the event, then the participant leaves |
| A track cannot be analysed and the project's fail mode is `closed` | The track's `VideoView`s show a placeholder (`VideoView.placeholderContent`) until it is analysed again |

`autoBlur: false` turns off only the blur. The placeholder for `block` and for a track that is
not analysed under fail mode `closed` is always shown, whatever `autoBlur` says; Web and Android
follow the same rule.
| Moderation moved to another region | `room.moderationStatus.processedIn` changes, `moderationStatus` event |
| Moderation was requested but is not applied to your video | `localParticipant.unmoderatedReason` is set and `videoModerated` is false: tell the user |

## Limits

`RoomEvent.limitExceeded(limit:message:)` and `PurpleumeError.limit` carry the identifier the
server names: `publish_tracks`, `subscribe_tracks` (a refused publish or subscribe),
`room_participants`, `project_participants` (a refused `Room.connect`, code `limitExceeded`),
`region_capacity` (code `regionAtCapacity`). Unknown values are passed on unchanged. When the
server names none, a refused publish or subscribe reports `publish_tracks` / `subscribe_tracks`,
a refused connect has `limit == nil`, and a `limitExceeded` not tied to a call reports `"unknown"`.

## Regions and latency

```swift
let regions = try await listRegions()
let result = try await measureRtt(.region("global"))      // or .pingUrl(regions[0].pingUrl)
print(result.rttMs, result.jitterMs)
```

## Logging

`ConnectOptions.logLevel` (default `.warn`) and `logSink`. Connection tokens, resume tokens, SDP
and TURN credentials are never logged at any level: messages pass through a redactor, and
signaling frames are never printed.

## Layout

```
Sources/PurpleumeCore/        pure Swift, Foundation only: protocol, signaling, engine, policy, RTT
Sources/PurpleumeRTC/         Room, participants, tracks, views, audio, lifecycle (iOS)
Sources/PurpleumeRTC/WebRTCAdapter/   the only code that imports WebRTC
Tests/PurpleumeCoreTests/     XCTest against a scripted server and a fake PeerConnection
Examples/Sample/              minimal SwiftUI app (XcodeGen)
```

## License

Apache License 2.0 (`Apache-2.0`). Copyright 2026 Purple Computer, Inc. See [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
Copyright 2026 Purple Computer, Inc.

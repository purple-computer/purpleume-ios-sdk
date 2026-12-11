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
`https://github.com/purple-computer/purpleume-ios-sdk` and choose *Exact Version* `0.1.0-beta.6`.
Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/purple-computer/purpleume-ios-sdk", exact: "0.1.0-beta.6"),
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
| `publication.paused / quality / priority / layers / moderation / moderationPause / muted` | same names |
| `localPublication.mutedByServer / mutedByPublisher` | same names |
| `track.attach(element)` | `videoView.track = track` (or `track.attach(view)`), `TrackVideoView(track:)` |
| `PurpleumeError.code` (`"not_connected"`, ...) | `PurpleumeError.code.rawValue` is the same string |
| `getToken` | `ConnectOptions.tokenProvider` |
| `reconnect: false` | `ConnectOptions.reconnect = nil` |
| `AbortSignal` | cancel the task that awaits `Room.connect` |
| `listRegions()`, `measureRtt(...)` | free functions with the same names |
| `{ messages: true }`, `room.sendMessage(payload, {topic, to})` | `ConnectOptions.messages`, `room.sendMessage(_:topic:to:)` |
| `room.on("message", fn)` | `for await message in room.messages`: a stream of its own |

iOS-only: `localParticipant.switchCamera()`, `room.audio` (speaker / receiver / Bluetooth),
the events `audioRouteChanged` and `audioInterruption`. Web-only: `playbackBlocked`,
`trackRestarted`, `trackEnded`, `devicesChanged`.

## Camera

```swift
try await room.localParticipant.publishCamera(CameraOptions(position: .back, width: 1280, height: 720))
try await room.localParticipant.switchCamera()                         // same publication, same sid
try await room.localParticipant.setMuted(source: .camera, muted: true) // stays published, sends nothing
```

The simulator has no camera: `publishCamera()` throws `deviceNotFound` there.

### Muted by you, muted by the server

A host can mute a participant through the REST API. Your own publication keeps the two mutes
apart: `mutedByServer` is the server's, `mutedByPublisher` is yours (`setMuted`, and the camera
the SDK mutes while the app is in the background), and `muted` is true while either is.

- While the server mutes a track, `setMuted(..., muted: false)` throws `forbidden` and changes
  nothing: only the server lifts its mute. Muting it yourself is allowed.
- When the server lifts its mute, a track you muted yourself stays muted until you unmute it.
- After a reconnect without resume (a new session) the server tells the new publication again
  if it still mutes the source; the SDK never turns the server's mute into yours.
- `RoomEvent.trackMuted` also fires for your own publications when only who holds the mute
  changes.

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

### Adaptive stream

Since `0.1.0-beta.3`. Let the layout choose what is received, as in the Web and Android SDKs. Off
by default:

```swift
let room = try await Room.connect(token: token, options: ConnectOptions(adaptiveStream: AdaptiveStreamOptions()))
// or later, with your own thresholds:
let adaptive = room.autoPrioritizeVisible(AdaptiveStreamOptions(lowMaxHeight: 240, mediumMaxHeight: 480))
adaptive.stop()
```

For every remote video track shown in a `VideoView` (`TrackVideoView` included), the SDK checks
its views about ten times a second and

- puts tracks with a view on screen ahead of those scrolled away or hidden, within the same
  `setPriority` value;
- requests `.low` while no view is visible or the tallest visible one is at most `lowMaxHeight`
  physical pixels high, `.medium` up to `mediumMaxHeight`, and no cap above that.

A view counts as visible when at least `visibleRatio` (0.1) of it is left after clipping by its
parents (scroll views included) and the window, it and its parents are not hidden, and the app is
not in the background. Heights are points times the screen scale. Changes are collected for
`debounceMs` (200 ms). Your own `setQuality` stays the upper bound; tracks you render without a
`VideoView` are left alone. Calling `autoPrioritizeVisible` again replaces the previous run, and
it ends when the room disconnects. Dropping the returned object does not stop it.

## Screen share

```swift
try await room.localParticipant.publishScreen()          // system prompt, then this app's screens
try await room.localParticipant.unpublish(source: .screen)
```

`publishScreen()` uses ReplayKit's in-app capture (`RPScreenRecorder.startCapture`). It records
**this app only**, and only while the app is in the foreground. Sharing the whole device (other
apps, the home screen) needs a Broadcast Upload Extension with its own process and an app group;
that is the next step and not part of this version.

When the capture ends outside the app (the user stops it from the status bar or Control Center,
or the system ends it), the SDK unpublishes the screen share, as on Android: `trackUnpublished`.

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
Set the category to `playAndRecord` with your options and mode before `Room.connect` (at the
latest before `publishMicrophone`): the SDK then keeps them when WebRTC starts the microphone and
playout. With another category, WebRTC switches to `playAndRecord`, which it needs to record.

With several rooms at once, the session is configured by the first room that connects (with its
`AudioOptions`) and deactivated only when the last one disconnects.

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
| Token expired or rejected | Asks `tokenProvider` for a new one, waiting at most 10 s for it | none; without a provider, or when the provider fails or does not answer for a rejected token, the room ends with `unauthorized` |
| Kicked, room closed, replaced, banned | Nothing: these are final | `disconnected(reason:error:)` |

## Messages

Since `0.1.0-beta.3`.

Small text messages between the participants of a room. They use a WebSocket of their own, which is
only opened when you ask for it. Whatever happens to it, the call goes on.

```swift
let room = try await Room.connect(token: token, options: ConnectOptions(messages: true))

Task {
    for await message in room.messages where message.topic == "chat" {
        show(message.from?.identity, message.payload)   // from == nil: sent by your server
    }
}

try await room.sendMessage("hello", topic: "chat")               // everyone else
try await room.sendMessage("psst", topic: "chat", to: ["bob"])   // up to 16 identities
```

- A payload is 1 to 4096 bytes of UTF-8. Messages are not stored: they reach whoever has messages
  open at that moment.
- `room.messagesState` is `@Published`. `Room.connect` does not wait for it: send when it is `.open`.
  After `.connecting` it may be `.open` again with messages missed in between; `sendMessage` throws
  `notConnected` meanwhile.
- `room.messages` starts when you read it. It is separate from `room.events` and the delegate, and
  bounded: for a slow consumer the newest 256 messages are kept. `room.events` is bounded the same
  way (256 per consumer, and before the first one); when events are dropped a warning is logged once.

## Moderation

Video can be analysed server-side. The SDK applies what the server announces:

| Server says | SDK |
| --- | --- |
| `moderation` flagged with action `blur` | `VideoView`s of the track are blurred (`ConnectOptions.moderation.autoBlur`, default on), the local preview included |
| flagged with `block` | The server stops forwarding the track; its `VideoView`s show the placeholder (`VideoView.placeholderContent`) until the flag is cleared, the local preview included |
| flagged with `disconnect` | Enforced by the server; you get the event, then the participant leaves |
| A track cannot be analysed and the project's fail mode is `closed` | The track's `VideoView`s show a placeholder (`VideoView.placeholderContent`) until it is analysed again |
| A track is no longer moderated (`trackModerationStatus` with `off`, after a change of the project's moderation settings) | `publication.moderation` is `.off`, any blur or placeholder is removed, `trackModerationStatus` event |
| The account's moderation is paused (`moderation` with state `paused`) | `publication.moderation` is `.paused` and `publication.moderationPause` holds `reason` and `resumesAt`; `moderation` event with `state: .paused`, `reason`, `resumesAt`. No video is analysed: with fail mode `open` it keeps flowing, with `closed` the server holds it back. No blur and no placeholder |
| It resumed (`moderation` with state `resumed`) | `publication.moderation` is `.clear`, `moderationPause` is `nil`; `moderation` event with `state: .resumed` |
| Moderation moved to another region | `room.moderationStatus.processedIn` changes, `moderationStatus` event |
| Moderation was requested but is not applied to your video | `localParticipant.unmoderatedReason` is set and `videoModerated` is false: tell the user |

`autoBlur: false` turns off only the blur. The placeholder for `block` and for a track that is
not analysed under fail mode `closed` is always shown, whatever `autoBlur` says; Web and Android
follow the same rule.

### When the account's moderation is paused

On the Free plan moderation has a monthly limit. When the account reaches it, uses up its free
allowance, or while its sign-up is under review, the moderation of all its rooms is paused:
no video is analysed (with fail mode `open` it keeps flowing, with `closed` the server holds it
back). Each moderated video track gets the `moderation` event:

```swift
for await event in room.events {
    if case .moderation(_, let publication, let state, _, _, _, let reason, let resumesAt) = event {
        switch state {
        case .paused:
            // reason: "quota" (free moderation minutes used up) or "review"; resumesAt: a Date or nil
            holdBackFromPublicView(publication, reason: reason, until: resumesAt)
        case .resumed:
            releaseHold(publication) // analysed again; publication.moderation is .clear
        default:
            break
        }
    }
}
```

`category` and `action` carry nothing with `.paused` / `.resumed`. Treat a `reason` other than
`"quota"` and `"review"` as opaque. A participant who joins during a pause sees
`publication.moderation == .paused` (and `moderationPause`) on the remote tracks without an
event. `moderationStatus` does not change a paused track. A track that was flagged when the
pause began stays flagged until a verdict after the resume clears it. What to do with video that
is not analysed is your choice; the safe side is to stop showing it to people who did not choose
to see it, or to show a notice that it is not being checked.

`RoomEvent.moderation` gained `reason` and `resumesAt` (since `0.1.0-beta.4`): a
`switch` that binds every value needs two more patterns.

## Limits

`RoomEvent.limitExceeded(limit:message:)` and `PurpleumeError.limit` carry the identifier the
server names: `publish_tracks`, `subscribe_tracks` (a refused publish or subscribe),
`room_participants`, `project_participants` (a refused `Room.connect`, code `limitExceeded`),
`region_capacity` (code `regionAtCapacity`). Unknown values are passed on unchanged. When the
server names none, a refused publish or subscribe reports `publish_tracks` / `subscribe_tracks`,
a refused connect has `limit == nil`, and a `limitExceeded` not tied to a call reports `"unknown"`.

### Room limits and audio-only rooms

Since `0.1.0-beta.3`.

`room.limits` (`@Published`, read-only) is what the server stated when the room was joined, and
is updated after every resume and rejoin: `maxResolution` (`"audio"`, `"720p"`, `"1080p"`,
`"2160p"`; `"720p"` when the server does not say), `maxMessageBytes`, `maxPublishTracks`,
`maxSubscribeTracks`, `maxParticipants`, `maxCameraBitrate`, `maxScreenBitrate`.

In an audio-only room (`room.limits.isAudioOnly`, the token's `maxResolution` is `"audio"`)
`publishCamera`, `publishScreen` and publishing any other video track fail with `forbidden`
before the camera or the screen capture starts. The microphone works as usual.

## Events and errors added after 0.1.0-beta.2

Since `0.1.0-beta.3`. Two event cases gained a value; a `switch` that binds every value needs
one more pattern.

| What | Where |
| --- | --- |
| Why someone left: `"left"`, `"kicked"`, `"banned"`, `"replaced"`, `"timeout"`, `"room_closed"`, `"account_suspended"`, `"moderation"`, `"server_restart"`, `"free_allowance_exhausted"` or a later value (treat unknown values like `"left"`); `nil` when the SDK found the participant gone after a reconnect | `RoomEvent.participantLeft(participant:reason:)` |
| The id of the moderation incident (as in webhooks and the REST API), when the server gave one | `RoomEvent.moderation(..., incidentId:)` |
| Why you were removed: after a `kicked` from the server, the error of `disconnected` carries its `reason` (`"kicked"`, `"banned"`, `"moderation"`, `"room_closed"`, `"free_allowance_exhausted"`, ...) and its message, whatever the close code. Code `forbidden` for a kick and for `free_allowance_exhausted`, `accountSuspended` for `account_suspended`, `notConnected` for a closed room or a replaced session | `disconnected(reason:error:)`, `error.reason`, `error.message` |
| The error code exactly as the server sent it. A code this SDK version does not list is `code == .unknown`, with the original string here | `PurpleumeError.serverCode` |
| A join refused with a fatal `forbidden` (`plan_resolution_limit`, `room_resolution_mismatch`, `moderation_unavailable_in_region`) is final also when its close frame is lost; before, a reconnect retried it | `disconnected(reason: .forbidden, ...)` |
| `localParticipant.permissions.canSendMessages` is true only when the server offers messages for the session and the token does not forbid sending (as in the Go SDK) | `ParticipantPermissions.canSendMessages` |
| With an `rtcUrl` whose path does not end in `/rtc` (a proxy path), messages connect to `<path>/data` instead of `/data` on the host root (as in the Go SDK) | `ConnectOptions.messages` |

## Regions and latency

```swift
let regions = try await listRegions()
let result = try await measureRtt(.region("global"))      // or .pingUrl(regions[0].pingUrl)
print(result.rttMs, result.jitterMs)
```

## Logging

`ConnectOptions.logLevel` (default `.warn`) and `logSink`. Connection tokens, resume tokens, SDP,
TURN credentials and the content of messages are never logged at any level: messages pass through a redactor, and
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

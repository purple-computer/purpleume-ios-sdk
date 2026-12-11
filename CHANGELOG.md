# Changelog

The website's changelog (https://purpleume.com/docs/changelog/) lists the changes that need action.

## 0.1.0-beta.6 (2026-12-11)

- With `manageSession: false`, the category options and mode the app set on `AVAudioSession` stay
  as they are when the microphone or playout starts, as long as the category is `playAndRecord`.
  Before, WebRTC put back its own options.
- A publish or a subscribe that times out says in the error where it stood: whether an offer
  carried the track, and how long the exchange with the server has been at which step. The code
  stays `timeout`.

## 0.1.0-beta.5 (2026-12-11)

- When the signaling connection never opens, the error names the host and says that a proxy, a
  firewall or a VPN may be blocking WebSocket connections, with the address of the network test
  (https://purpleume.com/network-test/). The code stays `connection_failed`.
- Messages: a message sent while the message connection is still being opened waits until it is
  ready.

## 0.1.0-beta.4 (2026-12-08)

- Paused moderation: while the account's moderation is paused (the Free plan's monthly limit, or a
  sign-up under review), `RoomEvent.moderation` has the state `paused`, with `reason` and, for the
  monthly limit, `resumesAt`; `resumed` when video is analysed again. A track's moderation is
  `paused` meanwhile. Earlier versions ignore these states.
- A track that the project's moderation settings stop moderating gets the moderation state `off`,
  and its blur or placeholder goes.
- Your own mute and the server's are kept apart, with `mutedByServer` and `mutedByPublisher` on
  your publications. While the server mutes a track, unmuting it fails at once with `forbidden`;
  when the server lifts its mute, a track you muted yourself stays muted.
- After the server removes you, a connection that breaks no longer leads to a rejoin; the room ends
  with the reason the server gave. A room closed because the account reached its spending limit
  ends with the reason `spending_limit`.
- A region list fetched over HTTPS leads only to `wss://` nodes.
- When one location has several edge nodes, every participant of a room joins the same one of
  them, chosen from the room name. The region list gives each edge's location in `pop`.

## 0.1.0-beta.3 (2026-12-07)

- Messages: small text messages between the participants of a room, with
  `ConnectOptions(messages: true)`, `room.sendMessage(_:topic:to:)` and `room.messages`. Sending
  needs the token grant `message`.
- Adaptive stream, as in the Web and Android SDKs: `room.autoPrioritizeVisible(_:)`, or
  `ConnectOptions(adaptiveStream: AdaptiveStreamOptions())`.
- A screen larger than the room allows (its `maxResolution`) is scaled down before it is sent,
  keeping its aspect ratio, instead of not being forwarded.
- When the server removes you, the error of the disconnect carries the reason (`kicked`, `banned`,
  `moderation`, `account_suspended`, `free_allowance_exhausted`) and the server's message.
- Why another participant left, the id of a moderation incident and the limits of the session
  (`room.limits`) are available. `RoomEvent.participantLeft` and `RoomEvent.moderation` gained a
  value, so a `switch` that binds every value needs a change.
- In an audio-only room, publishing video is refused at once with `forbidden`, before the camera
  is opened.
- A join refused with a final `forbidden` (for example `plan_resolution_limit`) was retried by
  reconnecting; it now ends the connection.
- An error code that this SDK version does not know is kept as `PurpleumeError.serverCode`.
- The default reconnection keeps trying, as in the Web SDK, until the resume window
  (`resumeWindowMs`) plus 60 seconds has passed, instead of ending with `reconnect_failed` after
  10 attempts.

## 0.1.0-beta.2 (2026-12-04)

- `disconnect()` could hang and never return, for example right after publishing the microphone.

## 0.1.0-beta.1 (2026-12-04)

- A participant who gives up while connecting or reconnecting, or who calls `disconnect()`, no
  longer stays visible to the others for up to 60 seconds.

## 0.1.0-beta.0 (2026-12-03)

- First public release.
- Join a purpleUMe room from an iOS app as a Swift package: publish the camera, the microphone and
  the screen, and subscribe to everyone else.

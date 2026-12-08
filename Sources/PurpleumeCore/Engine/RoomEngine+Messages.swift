import Foundation

extension RoomEngine {
    // MARK: - Server messages

    func handleMessage(_ conn: SignalConn, _ message: ServerMessage) {
        guard conn === signal, state != .disconnected else { return }
        dispatch(message)
    }

    /// Where a track sid lives: a local slot, or a remote publication.
    private enum Found {
        case local(PubSlot)
        case remote(RemotePart, RemotePub)
    }

    private func findPublication(participantSid: String?, trackSid: String) -> Found? {
        if let slot = pubSlots.first(where: { $0.sid == trackSid }) { return .local(slot) }
        if let sid = participantSid, let hinted = bySid[sid], let pub = hinted.pubs[trackSid] {
            return .remote(hinted, pub)
        }
        if let (p, pub) = findRemote(trackSid) { return .remote(p, pub) }
        return nil
    }

    private func dispatch(_ m: ServerMessage) {
        switch m.type {
        case "candidate":
            guard let c = m.decode(CandidateMessage.self)?.candidate, let pc = pc else { return }
            // Candidates can overtake the answer they belong to.
            if !pc.hasRemoteDescription {
                pendingCandidates.append(c)
            } else {
                addCandidate(pc, c)
            }

        case "negotiate":
            let n = m.decode(NegotiateMessage.self)
            // New ICE servers are applied before the offer is created (TURN credentials refresh).
            if let pc = pc, let servers = n?.iceServers { applyIceServers(pc, servers) }
            log.debug("server asked for an offer", ["reason": n?.reason, "iceRestart": n?.iceRestart])
            requestOffer(iceRestart: n?.iceRestart == true)

        case "participantJoined":
            guard let w = m.decode(ParticipantJoinedMessage.self)?.participant else { return }
            if w.sid == local?.sid || bySid[w.sid] != nil { return }
            addParticipant(w)

        case "participantLeft":
            guard let left = m.decode(ParticipantLeftMessage.self), let p = bySid[left.participantSid] else { return }
            removeParticipant(p, negotiate: true, reason: left.reason ?? "left")

        case "trackPublished":
            guard let tp = m.decode(TrackPublishedMessage.self), let p = bySid[tp.participantSid] else { return }
            addPublication(p, tp.track, subscribe: options.autoSubscribe)

        case "trackUnpublished":
            guard let tu = m.decode(TrackUnpublishedMessage.self),
                  case .remote(let p, let pub)? = findPublication(participantSid: tu.participantSid, trackSid: tu.trackSid) else { return }
            removePublication(p, pub, negotiate: true)

        case "trackMuted":
            guard let tm = m.decode(TrackMutedMessage.self) else { return }
            guard let found = findPublication(participantSid: tm.participantSid, trackSid: tm.trackSid) else {
                // A server mute of a new publication of ours, sent right after the answer: it
                // can arrive while the answer is still being applied. Kept and applied when
                // the publication is established.
                if let local = local, tm.participantSid == local.sid {
                    earlyMute.removeValue(forKey: tm.trackSid)
                    earlyMute[tm.trackSid] = tm.muted
                    if earlyMute.count > EngineConstants.maxEarlyTrackStatus, let first = earlyMute.keys.first {
                        earlyMute.removeValue(forKey: first)
                    }
                }
                return
            }
            switch found {
            case .local(let slot):
                onOwnTrackMuted(slot, sid: tm.trackSid, muted: tm.muted)
            case .remote(let p, let pub):
                guard pub.muted != tm.muted else { return }
                pub.muted = tm.muted
                emit(.trackMuted(identity: p.identity, sid: pub.sid, muted: tm.muted))
            }

        case "moderation":
            // Sent to everyone, including the publisher: the local preview is moderated too.
            // A state this SDK does not know changes nothing (section 8).
            guard let mod = m.decode(ModerationMessage.self),
                  let state = ModerationState(rawValue: mod.state) else { return }
            guard let found = findPublication(participantSid: mod.participantSid, trackSid: mod.trackSid) else {
                // A pause of a track of our own is announced to us before the answer that tells
                // us its sid can arrive (section 4.8): kept and applied when the answer does.
                if let local = local, mod.participantSid == local.sid {
                    earlyModerationPause.removeAll { $0.trackSid == mod.trackSid }
                    if state == .paused {
                        earlyTrackStatus.removeAll { $0.trackSid == mod.trackSid }
                        earlyModerationPause.append(mod)
                        if earlyModerationPause.count > EngineConstants.maxEarlyTrackStatus { earlyModerationPause.removeFirst() }
                    }
                }
                return
            }
            applyModeration(found, mod, state)

        case "moderationStatus":
            let ms = m.decode(ModerationStatusMessage.self)
            let available = ms?.available != false
            // Every status states `processedIn` anew: a missing (or empty) member means frames
            // are analysed nowhere and replaces the last known region; it never means
            // "unchanged" (section 3.3).
            moderationStatus = ModerationStatus(
                available: available, failMode: ModerationFailMode(wire: ms?.failMode), processedIn: ms?.processedIn)
            // The status first: the owner needs the new fail mode to render the tracks below.
            emit(.moderationStatus(moderationStatus))
            // The client state rules of section 4.8, the same on every platform:
            // `available: false` makes every clear track unavailable (flagged stays flagged, off
            // stays off); `available: true` makes every unavailable track clear, whatever made
            // it unavailable. That also holds when the service was available already (a
            // fail-over: only `processedIn` moved): the server names again, right after this
            // message, each track that is still not analysed for a reason of its own.
            for slot in pubSlots {
                guard let sid = slot.sid, let next = RoomEngine.availabilityTransition(slot.moderation, available) else { continue }
                slot.moderation = next
                if available {
                    slot.unavailableByItself = false
                    slot.trackStatus = nil
                }
                emit(.publicationModeration(identity: nil, sid: sid, state: next, action: nil, pause: nil))
            }
            for p in participants.values {
                for pub in p.pubs.values {
                    guard let next = RoomEngine.availabilityTransition(pub.moderation, available) else { continue }
                    pub.moderation = next
                    if available { pub.unavailableByItself = false }
                    emit(.publicationModeration(identity: p.identity, sid: pub.sid, state: next, action: nil, pause: nil))
                }
            }

        case "trackModerationStatus":
            // Sent to everyone, including the publisher.
            guard let tms = m.decode(TrackModerationStatusMessage.self) else { return }
            // A state this SDK does not know changes nothing (section 8). `off`: the track is no
            // longer moderated (the project's settings changed).
            guard let state = TrackModerationState(rawValue: tms.moderation) else { return }
            guard let found = findPublication(participantSid: tms.participantSid, trackSid: tms.trackSid) else {
                // About a track of our own whose sid the answer has not told us yet: the message
                // can overtake that answer. It is kept and applied when the answer arrives
                // (section 4.8).
                if let local = local, tms.participantSid == local.sid {
                    earlyModerationPause.removeAll { $0.trackSid == tms.trackSid }
                    earlyTrackStatus.removeAll { $0.trackSid == tms.trackSid }
                    earlyTrackStatus.append(tms)
                    if earlyTrackStatus.count > EngineConstants.maxEarlyTrackStatus { earlyTrackStatus.removeFirst() }
                }
                return
            }
            applyTrackStatus(found, tms, state)

        case "subscriptionPaused", "subscriptionResumed":
            guard let sp = m.decode(SubscriptionPauseMessage.self), let slot = subscription(mid: sp.mid, trackSid: sp.trackSid) else { return }
            let paused = m.type == "subscriptionPaused"
            // After a resume the server repeats what is paused. For a subscription that was
            // paused before the drop that is a confirmation, not news (section 4.6).
            let wasPaused = slot.paused || slot.pauseUnconfirmed
            slot.pauseUnconfirmed = false
            slot.paused = paused
            guard wasPaused != paused else { return }
            let identity = slot.participant.identity
            if paused {
                // Unknown reasons are treated as `bandwidth` (section 3.3).
                slot.pauseReason = "bandwidth"
                emit(.trackPaused(identity: identity, sid: slot.pub.sid, reason: slot.pauseReason))
            } else {
                emit(.trackResumed(identity: identity, sid: slot.pub.sid, reason: slot.pauseReason))
            }

        case "serverRestart":
            scheduleDrainRejoin(graceMs: m.decode(ServerRestartMessage.self)?.graceMs ?? 0)

        case "error":
            guard let wire = m.decode(ErrorMessage.self) else { return }
            if let replyTo = m.replyTo {
                if let mute = pendingMutes.removeValue(forKey: replyTo) {
                    revertMute(slotId: mute.slotId, previous: mute.previous, wire)
                    return
                }
                if qualityRequests.remove(replyTo) != nil {
                    // The subscription ended while the message was on its way; nothing to do.
                    log.debug("subscriptionQuality was not applied", ["code": wire.code])
                    return
                }
            }
            if !noteServerPushback(wire) {
                log.warn("server error", ["code": wire.code, "message": wire.message, "fatal": wire.fatal])
            }

        case "kicked":
            // Advisory; the close code that follows is authoritative.
            break

        default:
            // Unknown message types are not errors (section 8).
            log.debug("ignored message \"\(m.type)\"")
        }
    }

    /// `trackMuted` for a track of our own. Only the server reports our own tracks, and only
    /// when its mute changed (REST); `muted` is the effective state (protocol section 4.5). So a
    /// message while the server's mute of this very track is in force is its lift, even with
    /// `muted: true`: the server then still holds the publisher's own mute.
    private func onOwnTrackMuted(_ slot: PubSlot, sid: String, muted: Bool) {
        let lift = !muted || (slot.serverMuted && slot.serverMutedSid == sid)
        if lift {
            slot.serverMuted = false
            slot.serverMutedSid = nil
            // The server still holds a mute of ours the user has lifted since (a `mute` lost
            // with a socket, or refused while the server muted the track): what the user
            // chose stands.
            if muted && !slot.userMuted, let signal = signal {
                let id = send(signal, MuteRequest(trackSid: sid, muted: false))
                pendingMutes[id] = (slot.id, true)
            }
        } else {
            slot.serverMuted = true
            slot.serverMutedSid = sid
        }
        applyMute(slot)
    }

    /// The answer told us the sid of `slot`: apply the server mute that arrived for it before
    /// that, if there was one. Not a lift of anything: it is the first word on this track.
    func applyEarlyMute(_ slot: PubSlot) {
        guard let sid = slot.sid, let muted = earlyMute.removeValue(forKey: sid) else { return }
        slot.serverMuted = muted
        slot.serverMutedSid = muted ? sid : nil
    }

    /// Apply a `moderation` message to the publication it is about and tell the owner.
    private func applyModeration(_ found: Found, _ mod: ModerationMessage, _ state: ModerationState) {
        let action = ModerationAction(wire: mod.action)
        let category = ModerationCategory(rawValue: mod.category ?? "")
        let trackState: TrackModerationState
        var pause: ModerationPause?
        switch state {
        case .flagged: trackState = .flagged
        case .clear, .resumed: trackState = .clear
        case .paused:
            trackState = .paused
            // Unknown reasons are passed through as they are.
            pause = ModerationPause(reason: mod.reason ?? "", resumesAt: ModerationPause.date(mod.resumesAt))
        }
        let flaggedAction: ModerationAction? = state == .flagged ? action : nil
        var identity: String?
        switch found {
        case .local(let slot):
            slot.moderation = trackState
            slot.moderationAction = flaggedAction
            slot.moderationPause = pause
            slot.unavailableByItself = false
            slot.trackStatus = nil
        case .remote(let p, let pub):
            pub.moderation = trackState
            pub.moderationAction = flaggedAction
            pub.moderationPause = pause
            pub.unavailableByItself = false
            identity = p.identity
        }
        emit(.moderation(
            identity: identity, sid: mod.trackSid, state: state, category: category, action: action,
            incidentId: mod.incidentId, reason: pause?.reason, resumesAt: pause?.resumesAt))
    }

    /// The answer told us the sid of `slot`: apply the `moderation {state: "paused"}` that
    /// arrived for it before that, if there was one.
    func applyEarlyModerationPause(_ slot: PubSlot) {
        guard let sid = slot.sid, let index = earlyModerationPause.firstIndex(where: { $0.trackSid == sid }) else { return }
        let mod = earlyModerationPause.remove(at: index)
        guard slot.kind == .video else { return }
        applyModeration(.local(slot), mod, .paused)
    }

    /// Apply a `trackModerationStatus` to the publication it is about and tell the owner.
    private func applyTrackStatus(_ found: Found, _ tms: TrackModerationStatusMessage, _ state: TrackModerationState) {
        // An unknown fail mode is treated as `open` (section 8).
        let failMode = ModerationFailMode(wire: tms.failMode)
        var identity: String?
        switch found {
        case .local(let slot):
            slot.moderation = state
            slot.unavailableByItself = state == .unavailable
            slot.trackStatus = state == .unavailable ? OwnTrackStatus(reason: tms.reason, failMode: failMode) : nil
            if state != .flagged { slot.moderationAction = nil }
            // A `trackModerationStatus` replaces a pause.
            slot.moderationPause = nil
        case .remote(let p, let pub):
            pub.moderation = state
            pub.moderationPause = nil
            pub.unavailableByItself = state == .unavailable
            if state != .flagged { pub.moderationAction = nil }
            identity = p.identity
        }
        // Unknown reasons are passed through as they are; a reason only comes with `unavailable`.
        let reason = state == .unavailable ? tms.reason : nil
        emit(.trackModerationStatus(identity: identity, sid: tms.trackSid, state: state, reason: reason, failMode: failMode))
    }

    /// The answer told us the sid of `slot`: apply the `trackModerationStatus` that arrived
    /// for it before that, if there was one.
    func applyEarlyTrackStatus(_ slot: PubSlot) {
        guard let sid = slot.sid, let index = earlyTrackStatus.firstIndex(where: { $0.trackSid == sid }) else { return }
        let tms = earlyTrackStatus.remove(at: index)
        guard slot.kind == .video, let state = TrackModerationState(rawValue: tms.moderation) else { return }
        applyTrackStatus(.local(slot), tms, state)
    }

    /// The ICE-restart offer of a resume has been answered: a subscription that was paused
    /// before the drop and that the server did not name again has resumed. No
    /// `subscriptionResumed` is sent for a pause that ended during the gap (section 4.6).
    func settlePausesAfterResume() {
        for slot in subSlots where slot.pauseUnconfirmed {
            slot.pauseUnconfirmed = false
            if !slot.paused {
                emit(.trackResumed(identity: slot.participant.identity, sid: slot.pub.sid, reason: slot.pauseReason))
            }
        }
    }

    /// Bring one of our own publications in line with its entry in `joined.participant.tracks`
    /// after a resume (section 4.6). An entry for a sid we do not know is ignored.
    func reconcileOwnTrack(_ t: WireOwnTrack) {
        guard let slot = pubSlots.first(where: { $0.sid == t.sid }) else { return }
        let sid = t.sid

        // Mute. A mute made by the server is the server's to lift; our own is ours to state,
        // and is kept apart from the server's.
        let listed = t.muted == true
        if listed && t.mutedBy == "server" {
            // As on `trackMuted {muted: true, by: "server"}`.
            slot.serverMuted = true
            slot.serverMutedSid = sid
            // The server takes the publisher's own mute while it mutes the track too; ours may
            // have been lost with the socket. (An unmute cannot be said now: it is said when
            // the server lifts its mute.)
            if slot.userMuted, let signal = signal {
                let id = send(signal, MuteRequest(trackSid: sid, muted: true))
                pendingMutes[id] = (slot.id, false)
            }
        } else {
            // An unknown `mutedBy` is treated as `publisher` (section 8). A server mute from
            // before the drop was lifted during it.
            slot.serverMuted = false
            slot.serverMutedSid = nil
            if slot.userMuted != listed, let signal = signal {
                // Our own last `mute` was lost with the socket. What the user chose stands
                // (a muted microphone is never opened by a reconnect): say it again.
                let id = send(signal, MuteRequest(trackSid: sid, muted: slot.userMuted))
                pendingMutes[id] = (slot.id, !slot.userMuted)
            }
        }
        applyMute(slot)

        // Moderation: video only, and only a state this SDK version knows.
        guard slot.kind == .video, let state = TrackModerationState(rawValue: t.moderation ?? "") else { return }
        let action: ModerationAction? = state == .flagged ? ModerationAction(wire: t.moderationAction) : nil
        // The fail mode of the track's own `trackModerationStatus`; absent when the track is
        // analysed, flagged, or unavailable only because the whole service is.
        var status: OwnTrackStatus?
        if state == .unavailable, let mode = t.moderationFailMode {
            status = OwnTrackStatus(reason: t.moderationReason, failMode: ModerationFailMode(wire: mode))
        }
        let pause = ModerationPause.of(state, t.moderationPause)
        let stateChanged = slot.moderation != state || slot.moderationAction != action || slot.moderationPause != pause
        let statusChanged = slot.trackStatus != status
        let hadStatus = slot.trackStatus != nil
        slot.moderation = state
        slot.moderationAction = action
        slot.moderationPause = pause
        slot.trackStatus = status
        slot.unavailableByItself = status != nil
        // The silent event first: it makes the owner forget the per-track fail mode it kept.
        if stateChanged || (statusChanged && status == nil) {
            emit(.publicationModeration(identity: nil, sid: sid, state: state, action: action, pause: pause))
        }
        // Then what the missed `trackModerationStatus` would have said.
        if let status = status {
            if stateChanged || statusChanged {
                emit(.trackModerationStatus(identity: nil, sid: sid, state: state, reason: status.reason, failMode: status.failMode))
            }
        } else if hadStatus && state == .clear {
            // The track is analysed again: the `trackModerationStatus {clear}` that was missed.
            emit(.trackModerationStatus(identity: nil, sid: sid, state: .clear, reason: nil, failMode: moderationStatus.failMode))
        }
    }

    /// The subscription a `subscriptionPaused` / `subscriptionResumed` is about. The mid is
    /// authoritative; the track sid guards against a mid that was rebound in the meantime.
    private func subscription(mid: String, trackSid: String?) -> SubSlot? {
        guard let pc = pc else { return nil }
        guard let slot = subSlots.first(where: { pc.mid(of: $0.transceiver) == mid }) else { return nil }
        if let trackSid = trackSid, slot.pub.sid != trackSid { return nil }
        return slot
    }

    static func availabilityTransition(_ current: TrackModerationState, _ available: Bool) -> TrackModerationState? {
        if !available && current == .clear { return .unavailable }
        if available && current == .unavailable { return .clear }
        return nil
    }

    /// Surface `rate_limited` / `limit_exceeded` as events. Returns false for other codes.
    func noteServerPushback(_ wire: ErrorMessage) -> Bool {
        if wire.code == "rate_limited" {
            let ms: Int? = (wire.retryAfter ?? 0) > 0 ? Int(((wire.retryAfter ?? 0) * 1000).rounded()) : nil
            emit(.rateLimited(retryAfterMs: ms))
            return true
        }
        if wire.code == "limit_exceeded" {
            emit(.limitExceeded(limit: wire.limit ?? "unknown", message: wire.message ?? "a limit was exceeded"))
            return true
        }
        return false
    }

    private func revertMute(slotId: Int, previous: Bool, _ wire: ErrorMessage) {
        log.warn("the server refused the mute change", ["code": wire.code, "message": wire.message])
        guard let slot = pubSlots.first(where: { $0.id == slotId }), slot.sid != nil, slot.userMuted != previous else { return }
        slot.userMuted = previous
        applyMute(slot)
    }

    // MARK: - Reconnection

    func handleSignalClose(_ conn: SignalConn, _ closed: CloseInfo) {
        guard conn === signal, state != .disconnected else { return }
        signal = nil
        log.info("signaling closed (\(closed.code))")
        var info = closed
        // After a `kicked` the session is over whatever code the close carries: it ends
        // as if the close had the code the `kicked` announces.
        if let kicked = info.kicked, !ClosePolicy.classify(info.code).isTerminal {
            info.code = ClosePolicy.closeCode(forKicked: kicked.reason)
        }
        let action = ClosePolicy.classify(info.code)
        if case .terminal(let reason) = action {
            finalize(reason, error: closeError(reason, info))
            return
        }
        // A rejected token can only be replaced through the token provider.
        if policy == nil || (action == .token && options.tokenProvider == nil) {
            let reason = ClosePolicy.reasonWithoutRetry(action, code: info.code)
            finalize(reason, error: closeError(reason, info))
            return
        }
        var retryAfterMs: Int?
        if let after = info.fatalError?.retryAfter, after > 0 { retryAfterMs = Int((after * 1000).rounded()) }
        enterReconnecting(action, retryAfterMs: retryAfterMs, immediate: false)
    }

    func closeError(_ reason: DisconnectReason, _ info: CloseInfo) -> PurpleumeError? {
        if let fatal = info.fatalError { return fatal.asError }
        // The advisory `kicked` before the close says why: keep its reason and message, whatever
        // the close code.
        if let kicked = info.kicked { return RoomEngine.kickedError(kicked, closeCode: info.code) }
        switch reason {
        case .kicked, .roomClosed, .replaced, .serverRestart, .idleTimeout:
            return nil
        case .unauthorized:
            return PurpleumeError(.unauthorized, "the connection token was rejected", retryable: false)
        case .forbidden:
            return PurpleumeError(.forbidden, info.kicked?.message ?? "the server refused this participant")
        case .rateLimited:
            return PurpleumeError(.rateLimited, "the client was rate limited")
        case .regionAtCapacity:
            return PurpleumeError(.regionAtCapacity, "the region is at capacity")
        case .protocolError:
            return PurpleumeError(.invalidRequest, "the server rejected a message from this SDK; it may be outdated", retryable: false)
        default:
            return PurpleumeError(.connectionFailed, "the connection was lost (close code \(info.code))")
        }
    }

    /// The error of `disconnected` after a `kicked` message (protocol section 5.2): `reason` is
    /// `kicked.reason`, `message` its message. The code follows the reason where it names a public
    /// one (`account_suspended`, `banned`), else the close code (`4000` / `4403`: `forbidden`); a
    /// room that was closed or a session that was replaced is `notConnected`.
    static func kickedError(_ kicked: KickedMessage, closeCode: Int) -> PurpleumeError {
        var code = PurpleumeError.publicCode(wire: kicked.reason)
        if code == .unknown {
            switch closeCode {
            case 4000, 4403: code = .forbidden
            default: code = .notConnected
            }
        }
        let text = (kicked.message?.isEmpty == false) ? kicked.message! : "removed from the room (\(kicked.reason))"
        return PurpleumeError(code, text, retryable: false, reason: kicked.reason)
    }

    func enterReconnecting(_ action: CloseAction, retryAfterMs: Int?, immediate: Bool) {
        setState(.reconnecting)
        messages?.pause()
        stopMonitor()
        restartTimer?.cancel()
        restartTimer = nil
        negotiation.reset()
        loopId += 1
        let id = loopId
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            await self?.reconnectLoop(id, action, retryAfterMs, immediate)
        }
    }

    private func isStaleLoop(_ id: Int) -> Bool {
        id != loopId || state != .reconnecting
    }

    func reconnectLoop(_ id: Int, _ first: CloseAction, _ firstRetryAfterMs: Int?, _ immediate: Bool) async {
        guard let policy = policy else { return }
        let droppedAt = scheduler.nowMs()
        var action = first
        var retryAfterMs = firstRetryAfterMs
        // A drained node holds the session state: nothing to resume, ever.
        var fresh = first == .fresh
        // A core taken directly is only a cover for when no edge can be used. When that
        // connection is lost the core may have gone silent and the room moved to the other core
        // (a resume holds only on the node that issued it), and the edges may answer again:
        // choose again and join as a new session. A room on an edge is left alone: when the room
        // moves between cores the edge follows it and keeps the connection, and after a plain
        // network drop the session is resumed on the same edge.
        let coreDirect = connection.via == .core
        var fetchedForRestart = false
        var tokenRetried = false
        var lastError: PurpleumeError?
        var attempt = 0
        // After a drain the region's endpoints are chosen again, without the draining node.
        var reselected = false
        var nextEndpoint = 0

        while true {
            attempt += 1
            if policy.exhausted(attempt: attempt, elapsedMs: scheduler.nowMs() - droppedAt, resumeWindowMs: resumeWindowMs) {
                finalize(.reconnectFailed, error: lastError ?? PurpleumeError(.connectionFailed, "the connection could not be re-established"))
                return
            }
            if action == .fresh || (coreDirect && action == .resume) { fresh = true }
            let delayMs = (attempt == 1 && immediate) ? 0 : ClosePolicy.reconnectDelay(
                action, attempt: attempt, policy: policy, retryAfterMs: retryAfterMs, random: scheduler.random())
            emit(.reconnecting(attempt: attempt, delayMs: delayMs))
            if delayMs > 0 {
                do {
                    try await scheduler.sleep(ms: delayMs, tag: .reconnectDelay)
                } catch {
                    return
                }
            }
            if isStaleLoop(id) { return }

            // A new token is needed when the server rejected this one, when it has expired,
            // and once after a server restart.
            let rejected = action == .token
            if rejected && (tokenRetried || options.tokenProvider == nil) {
                finalize(.unauthorized, error: lastError ?? PurpleumeError(.unauthorized, "the connection token was rejected", retryable: false))
                return
            }
            if let provider = options.tokenProvider,
               rejected || Token.isExpired(claims, nowMs: scheduler.nowMs()) || (fresh && !fetchedForRestart) {
                if rejected { tokenRetried = true }
                do {
                    // An application that never answers must not keep the room reconnecting
                    // for ever: after `tokenProviderTimeoutMs` it counts as a failure.
                    let newToken = try await withDeadline(
                        ms: EngineConstants.tokenProviderTimeoutMs, tag: .tokenProvider, scheduler: scheduler,
                        message: "the token provider did not answer within \(EngineConstants.tokenProviderTimeoutMs / 1000) seconds",
                        provider)
                    if isStaleLoop(id) { return }
                    let newClaims = try Token.decode(newToken)
                    // The node in use accepts any token of its region; only another region moves the room.
                    if (options.rtcUrl.map { !$0.isEmpty } ?? false) || newClaims.region != claims.region {
                        let homeURL = try Token.resolveURL(newClaims, rtcUrl: options.rtcUrl)
                        let home = ConnectionInfo(url: homeURL, via: .home)
                        endpoints = [home]
                        setEndpoint(home)
                    }
                    token = newToken
                    claims = newClaims
                    fetchedForRestart = true
                } catch {
                    if isStaleLoop(id) { return }
                    // The provider's error may quote the token; keep only our own message.
                    let e = (error as? PurpleumeError) ?? PurpleumeError(.unauthorized, "the token provider failed", retryable: false)
                    lastError = e
                    log.warn("the token provider failed", ["code": e.code.rawValue])
                    if rejected {
                        finalize(.unauthorized, error: e)
                        return
                    }
                    action = .resume
                    continue
                }
            }

            // A drained node (or a lost core) is left for another one of the region (a resume goes back to the same node).
            if fresh && !reselected {
                reselected = true
                let draining = url
                let list = await endpointsFor(exclude: draining)
                if isStaleLoop(id) { return }
                endpoints = list
                nextEndpoint = 0
                setEndpoint(list[0])
                if url != draining { log.info("moving off the draining node or lost core", ["url": url.absoluteString]) }
            }

            var resume: JoinRequest.Resume?
            if !fresh, !resumeToken.isEmpty, let local = local, scheduler.nowMs() - droppedAt < Double(resumeWindowMs) {
                resume = JoinRequest.Resume(participantSid: local.sid, resumeToken: resumeToken)
            }
            do {
                let (conn, joined) = try await openAndJoin(token: token, resume: resume)
                if isStaleLoop(id) {
                    leaveConn(conn)
                    return
                }
                adopt(conn, joined, askedResume: resume != nil, initial: false)
                return
            } catch {
                if isStaleLoop(id) { return }
                guard let failure = error as? JoinFailure else {
                    finalize(.reconnectFailed, error: PurpleumeError.wrap(error, fallback: .internal))
                    return
                }
                lastError = failure.error
                log.info("reconnect attempt \(attempt) failed", ["code": failure.error.code.rawValue])
                if reselected && RoomEngine.nodeUnavailable(failure) && nextEndpoint + 1 < endpoints.count {
                    nextEndpoint += 1
                    setEndpoint(endpoints[nextEndpoint])
                }
                let next: CloseAction = failure.closeCode.map { ClosePolicy.classify($0) } ?? .resume
                if case .terminal(let reason) = next {
                    finalize(reason, error: failure.error)
                    return
                }
                action = next
                retryAfterMs = failure.retryAfterMs
            }
        }
    }

    /// `serverRestart`: move off the draining node at a random moment in the first half of the
    /// grace period, then join afresh (new participant sid, republish, resubscribe).
    func scheduleDrainRejoin(graceMs: Double) {
        // Without reconnection the server's `4002` close ends the room.
        guard policy != nil, restartTimer == nil else { return }
        let delay = Int((scheduler.random() * (max(0, graceMs) / 2)).rounded())
        log.info("server is restarting, rejoining in \(delay) ms")
        let clock = self.scheduler
        restartTimer = Task { [weak self] in
            do {
                try await clock.sleep(ms: delay, tag: .drainDelay)
            } catch {
                return
            }
            await self?.drainRejoin()
        }
    }

    func drainRejoin() {
        restartTimer = nil
        guard state == .connected else { return }
        if let old = signal {
            signal = nil
            // End the old session cleanly so it does not linger for the resume window.
            if old.isOpen { send(old, LeaveRequest()) }
            closeConn(old)
        }
        enterReconnecting(.fresh, retryAfterMs: nil, immediate: true)
    }
}

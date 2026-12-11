import Foundation

/// Thrown inside an offer cycle whose connection was replaced underneath it.
private let staleError = PurpleumeError(.aborted, "negotiation was superseded")

extension RoomEngine {
    // MARK: - PeerConnection

    func createPeer(_ iceServers: [WireIceServer]) throws {
        let peer = try deps.makePeer(iceServers)
        pcGeneration += 1
        let generation = pcGeneration
        pc = peer
        peer.setEventHandler { [weak self] event in
            // The adapter calls from WebRTC's signaling thread; hop onto the actor.
            Task { await self?.peerEvent(generation, event) }
        }
    }

    func closePeer() {
        let old = pc
        pc = nil
        pcGeneration += 1
        iceTimer?.cancel()
        iceTimer = nil
        releasing.removeAll()
        idleSend.removeAll()
        idleRecv.removeAll()
        pendingCandidates.removeAll()
        lastSample = nil
        old?.close()
    }

    func peerEvent(_ generation: Int, _ event: PeerEvent) {
        guard generation == pcGeneration, pc != nil, state != .disconnected else { return }
        switch event {
        case .localCandidate(let candidate):
            if let signal = signal { send(signal, CandidateRequest(candidate: candidate)) }
        case .iceState(let ice):
            log.debug("ICE \(ice.rawValue)")
            iceTimer?.cancel()
            iceTimer = nil
            if ice == .failed {
                setQuality(.lost)
                requestOffer(iceRestart: true)
            } else if ice == .disconnected {
                let clock = self.scheduler
                iceTimer = Task { [weak self] in
                    do {
                        try await clock.sleep(ms: EngineConstants.iceDisconnectedGraceMs, tag: .iceGrace)
                    } catch {
                        return
                    }
                    await self?.iceGraceElapsed(generation)
                }
            }
        }
    }

    func iceGraceElapsed(_ generation: Int) {
        iceTimer = nil
        guard generation == pcGeneration, let pc = pc, pc.iceState == .disconnected else { return }
        setQuality(.lost)
        requestOffer(iceRestart: true)
    }

    func applyIceServers(_ pc: PeerConnectionAdapter, _ servers: [WireIceServer]) {
        if !pc.setIceServers(servers) { log.warn("could not apply new ICE servers") }
    }

    /// The network path changed (Wi-Fi <-> cellular, interface up). Media needs new candidates,
    /// and the socket may be dead without knowing it yet.
    public func networkChanged() {
        guard state == .connected, pc != nil else { return }
        log.info("network path changed, restarting ICE")
        messages?.probe()
        requestOffer(iceRestart: true)
        guard let signal = signal, signal.isOpen else { return }
        let sentAt = scheduler.nowMs()
        send(signal, PingRequest(ts: sentAt))
        let connId = signal.id
        let clock = self.scheduler
        Task { [weak self] in
            do {
                try await clock.sleep(ms: EngineConstants.networkProbeMs, tag: .networkProbe)
            } catch {
                return
            }
            await self?.networkProbeElapsed(connId, sentAt)
        }
    }

    func networkProbeElapsed(_ connId: Int, _ sentAt: Double) {
        guard let conn = conns[connId], !conn.done, conn === signal else { return }
        // Nothing at all arrived since the probe: the old path is gone, resume on the new one.
        if conn.lastReceivedAt < sentAt {
            log.warn("no reply on the old network path, reconnecting")
            dropConn(conn)
        }
    }

    /// A `sendonly` transceiver for the slot: an idle one that sent the same shape before, or a new one.
    func sendTransceiver(for slot: PubSlot) throws -> TransceiverID {
        guard let pc = pc else { throw notConnected() }
        let key = slot.poolKey
        if var pool = idleSend[key], let id = pool.popLast() {
            idleSend[key] = pool
            pc.setDirection(id, .sendOnly)
            pc.replaceTrack(id, track: slot.media)
            if !slot.encodings.isEmpty { pc.setMaxBitrates(id, slot.encodings.map { $0.maxBitrateBps }) }
            return id
        }
        return try pc.addSendTransceiver(track: slot.media, encodings: slot.encodings)
    }

    func recvTransceiver(_ kind: TrackKind) throws -> TransceiverID {
        guard let pc = pc else { throw notConnected() }
        if var pool = idleRecv[kind.rawValue], let id = pool.popLast() {
            idleRecv[kind.rawValue] = pool
            pc.setDirection(id, .recvOnly)
            return id
        }
        return try pc.addRecvTransceiver(kind: kind)
    }

    func deactivate(_ id: TransceiverID?, send: Bool, key: String) {
        guard let id = id, let pc = pc else { return }
        // Never stop(): a stopped section becomes port 0, which the server does not handle.
        pc.setDirection(id, .inactive)
        if send { pc.replaceTrack(id, track: nil) }
        releasing[id] = (send, key)
    }

    // MARK: - Negotiation queue

    var negotiationReady: Bool {
        state == .connected && pc != nil && signal?.isOpen == true
    }

    func setOfferStage(_ stage: String) {
        offerStage = stage
        offerStageSince = scheduler.nowMs()
    }

    /// Where the offer/answer exchange stands, for a timeout message.
    func offerStageNote(_ now: Double) -> String {
        if offerStage != "idle" { return "\(offerStage) for \(durationText(now - offerStageSince))" }
        return signal?.isOpen == true ? "no offer in progress" : "no offer in progress, signaling not connected"
    }

    /// Ask for an offer that reflects the state as of now. Fire and forget.
    func requestOffer(iceRestart: Bool = false) {
        negotiation.request(iceRestart: iceRestart)
        kickNegotiation()
    }

    /// Ask for an offer and wait until such an offer has been answered. A signaling drop in
    /// between does not fail it: the request is carried over to the next connection.
    func awaitOffer(iceRestart: Bool = false) async throws {
        guard let ticket = negotiation.requestTicket(iceRestart: iceRestart) else {
            throw stopError ?? notConnected()
        }
        kickNegotiation()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            tickets[ticket] = c
        }
    }

    /// Start the loop if there is work and nothing is running. The loop starts in a new task,
    /// so changes made in the same actor turn share one offer.
    func kickNegotiation() {
        guard !negotiationLoopScheduled, negotiation.hasWork, !negotiation.running, negotiationReady else { return }
        negotiationLoopScheduled = true
        Task { [weak self] in await self?.negotiationLoop() }
    }

    func negotiationLoop() async {
        negotiationLoopScheduled = false
        while let cycle = negotiation.begin(ready: negotiationReady) {
            var failure: PurpleumeError?
            do {
                try await performOffer(iceRestart: cycle.iceRestart)
            } catch {
                failure = PurpleumeError.wrap(error, fallback: .connectionFailed)
            }
            setOfferStage("idle")
            // reset() or stop() already dealt with the requests of this cycle.
            guard let settled = negotiation.finish(cycle) else { return }
            for ticket in settled.tickets {
                guard let c = tickets.removeValue(forKey: ticket) else { continue }
                if let failure = failure {
                    c.resume(throwing: failure)
                } else {
                    c.resume()
                }
            }
        }
    }

    private func isLive(_ generation: Int, _ connId: Int) -> Bool {
        pcGeneration == generation && signal?.id == connId && state == .connected
    }

    /// The offer's `subscriptions`, in bandwidth priority order (section 4.10): the server
    /// shares a short downlink in the order of this list. Tracks with a higher priority number
    /// come first; with the same number, tracks adaptive stream sees on screen before hidden
    /// ones, then the order they were subscribed.
    func orderedSubscriptions() -> [SubSlot] {
        let indexed = Array(subSlots.enumerated())
        let sorted = indexed.sorted { a, b in
            if a.element.pub.priority != b.element.pub.priority {
                return a.element.pub.priority > b.element.pub.priority
            }
            if a.element.pub.seen != b.element.pub.seen {
                return a.element.pub.seen
            }
            return a.offset < b.offset
        }
        return sorted.map { $0.element }
    }

    /// One offer/answer exchange carrying the complete desired state.
    func performOffer(iceRestart: Bool) async throws {
        guard let pc = pc, let signal = signal else { throw staleError }
        let generation = pcGeneration
        let connId = signal.id

        var pubs: [PubSlot] = []
        var subs: [SubSlot] = []
        var released: [TransceiverID] = []
        let sdp: String
        do {
            if pc.hasLocalOffer { try await pc.rollback() }
            if !isLive(generation, connId) { throw staleError }
            // The offer describes the transceivers as they are right now; the lists sent with
            // it must describe the same moment.
            pubs = pubSlots
            subs = orderedSubscriptions()
            released = Array(releasing.keys)
            setOfferStage("creating an offer")
            let offer = try await pc.createOffer(iceRestart: iceRestart)
            if !isLive(generation, connId) { throw staleError }
            try await pc.setLocalOffer(offer)
            sdp = offer
        } catch {
            if !isLive(generation, connId) { throw staleError }
            let reason = PurpleumeError(.connectionFailed, "the offer could not be created", cause: error)
            failNew(pubs, subs, reason)
            throw reason
        }
        if !isLive(generation, connId) { throw staleError }

        var publications: [OfferRequest.Publication] = []
        for slot in pubs {
            guard let t = slot.transceiver, let mid = pc.mid(of: t) else { continue }
            publications.append(OfferRequest.Publication(mid: mid, source: slot.source, layers: slot.layers.isEmpty ? nil : slot.layers))
        }
        var subscriptions: [OfferRequest.Subscription] = []
        for slot in subs {
            guard let mid = pc.mid(of: slot.transceiver) else { continue }
            // Declarative: an offer that omits the quality resets it to `auto`, so repeat it.
            let quality: VideoQuality? = slot.pub.kind == .video ? slot.pub.wantedQuality : nil
            slot.offeredQuality = quality
            subscriptions.append(OfferRequest.Subscription(mid: mid, trackSid: slot.pub.sid, quality: quality))
        }
        log.debug("offer", [
            "publications": publications.map { "\($0.mid):\($0.source.rawValue)" },
            "subscriptions": subscriptions.map { "\($0.mid):\($0.trackSid)" },
            "iceRestart": iceRestart,
        ])

        let sent = scheduler.nowMs()
        for slot in pubs where slot.offeredAt == nil {
            if let t = slot.transceiver, pc.mid(of: t) != nil { slot.offeredAt = sent }
        }
        setOfferStage("waiting for the answer")
        let reply: ServerMessage
        do {
            let offer = OfferRequest(sdp: sdp, publications: publications, subscriptions: subscriptions)
            reply = try await request(signal, offer, timeoutMs: ProtocolTimers.offerTimeoutMs)
        } catch {
            // No answer in time: the signaling connection is treated as dead (section 5.1).
            if let e = error as? PurpleumeError, e.code == .timeout, isLive(generation, connId) { dropConn(signal) }
            throw error
        }
        if !isLive(generation, connId) { throw staleError }

        if reply.type == "error" {
            let wire = reply.decode(ErrorMessage.self) ?? ErrorMessage.undecodable(fatal: false)
            let reason = wire.asError
            log.warn("the server refused the offer", ["code": wire.code, "message": wire.message])
            try? await pc.rollback()
            if !isLive(generation, connId) { throw staleError }
            _ = noteServerPushback(wire)
            failNew(pubs, subs, reason)
            throw reason
        }
        guard reply.type == "answer", let answer = reply.decode(AnswerMessage.self) else {
            throw PurpleumeError(.internal, "unexpected reply to offer")
        }
        setOfferStage("applying the answer")
        do {
            try await pc.setRemoteAnswer(answer.sdp)
        } catch {
            if !isLive(generation, connId) { throw staleError }
            let reason = PurpleumeError(.connectionFailed, "the answer was rejected by the PeerConnection", cause: error)
            failNew(pubs, subs, reason)
            throw reason
        }
        if !isLive(generation, connId) { throw staleError }
        let queued = pendingCandidates
        pendingCandidates = []
        for c in queued { addCandidate(pc, c) }
        // After a resume this is the answer to the ICE-restart offer: every `subscriptionPaused`
        // the server repeated has arrived before it (section 4.6).
        settlePausesAfterResume()

        var accepted: [String: String] = [:]
        for p in answer.publications ?? [] { accepted[p.mid] = p.trackSid }
        var rejected: [String: AnswerMessage.Rejected] = [:]
        for r in answer.rejected ?? [] { rejected[r.mid] = r }

        for slot in pubs {
            guard let t = slot.transceiver, let mid = pc.mid(of: t), pubSlots.contains(where: { $0 === slot }) else { continue }
            if let r = rejected[mid] {
                rejectPublication(slot, r.code, limit: r.limit)
            } else if let sid = accepted[mid] {
                if slot.sid != sid { establishPublication(slot, sid) }
            } else {
                rejectPublication(slot, "internal")
            }
        }
        for slot in subs {
            guard let mid = pc.mid(of: slot.transceiver), subSlots.contains(where: { $0 === slot }) else { continue }
            if let r = rejected[mid] {
                rejectSubscription(slot, r.code, limit: r.limit)
                continue
            }
            if !slot.established { establishSubscription(slot) }
            // The quality changed while this offer was unanswered. The mid is bound now, so the
            // server can be told without waiting for another offer.
            if slot.established, slot.pub.kind == .video, let offered = slot.offeredQuality, offered != slot.pub.wantedQuality {
                slot.offeredQuality = slot.pub.wantedQuality
                let id = send(signal, SubscriptionQualityRequest(mid: mid, quality: slot.pub.wantedQuality))
                qualityRequests.insert(id)
            }
        }
        // The server has now seen these sections inactive: their mids may be reused.
        for id in released {
            guard let meta = releasing.removeValue(forKey: id) else { continue }
            if meta.send {
                idleSend[meta.key, default: []].append(id)
            } else {
                idleRecv[meta.key, default: []].append(id)
            }
        }
    }

    /// Fail what this offer was meant to set up; what was already established is left alone.
    func failNew(_ pubs: [PubSlot], _ subs: [SubSlot], _ reason: PurpleumeError) {
        for slot in pubs where slot.sid == nil && pubSlots.contains(where: { $0 === slot }) {
            dropSlot(slot, reason)
        }
        for slot in subs where !slot.established && subSlots.contains(where: { $0 === slot }) {
            _ = endSubscription(slot.pub, reason)
        }
    }

    func rejectedError(_ code: String, _ what: String, limit: String? = nil) -> PurpleumeError {
        let reasons: [String: String] = [
            "forbidden": "the token does not allow it",
            "not_found": "the track no longer exists",
            "limit_exceeded": "a limit of this session was reached",
            "invalid_request": "the request was not valid",
        ]
        return PurpleumeError(PurpleumeError.publicCode(wire: code), "\(what) was refused: \(reasons[code] ?? code)", limit: limit)
    }

    /// `limit` is `rejected[].limit`: the server's name for the limit behind `limit_exceeded`.
    /// A server that does not send it can only have meant the one limit a publication
    /// (a subscription) is subject to.
    func rejectPublication(_ slot: PubSlot, _ code: String, limit: String? = nil) {
        let named = RoomEngine.limitName(limit, fallback: "publish_tracks")
        let reason = rejectedError(code, "publishing the \(slot.source.rawValue)", limit: code == "limit_exceeded" ? named : nil)
        log.warn(reason.message)
        if code == "limit_exceeded" { emit(.limitExceeded(limit: named, message: reason.message)) }
        dropSlot(slot, reason)
    }

    func rejectSubscription(_ slot: SubSlot, _ code: String, limit: String? = nil) {
        let named = RoomEngine.limitName(limit, fallback: "subscribe_tracks")
        let reason = rejectedError(code, "subscribing to \(slot.pub.sid)", limit: code == "limit_exceeded" ? named : nil)
        log.warn(reason.message)
        if code == "limit_exceeded" { emit(.limitExceeded(limit: named, message: reason.message)) }
        _ = endSubscription(slot.pub, reason)
    }

    /// The limit identifier to report: what the server said, unchanged (unknown values are
    /// passed through), otherwise `fallback`.
    static func limitName(_ wire: String?, fallback: String) -> String {
        if let wire = wire, !wire.isEmpty { return wire }
        return fallback
    }

    func establishPublication(_ slot: PubSlot, _ sid: String) {
        if let old = slot.sid {
            // The server gave the mid a new track id: the old publication is over.
            emit(.localTrackUnpublished(sid: old))
        }
        slot.sid = sid
        slot.timeout?.cancel()
        slot.timeout = nil
        if slot.kind == .video && moderationEnabled {
            slot.moderation = moderationStatus.available ? .clear : .unavailable
        } else {
            slot.moderation = .off
        }
        slot.moderationAction = nil
        slot.moderationPause = nil
        // A new track on the server: nothing said about the old one applies to it.
        slot.unavailableByItself = false
        slot.trackStatus = nil
        // A server mute did not come along to the new track: the server tells the new
        // publication if it still holds one, and that message may have overtaken the answer.
        // The user's own mute stands.
        slot.serverMuted = false
        slot.serverMutedSid = nil
        applyEarlyMute(slot)
        applyMute(slot, emit: false)
        // A track the user muted before a rejoin stays muted: the new server session does not know.
        if slot.userMuted, let signal = signal { send(signal, MuteRequest(trackSid: sid, muted: true)) }
        let info = PublicationInfo(
            sid: sid, kind: slot.kind, source: slot.source, muted: slot.muted,
            moderation: slot.moderation, moderationAction: nil, layers: slot.layers,
            mutedByServer: slot.serverMuted, mutedByPublisher: slot.userMuted)
        emit(.localTrackPublished(info, media: slot.media))
        // A `trackModerationStatus` for this track may have overtaken the answer (section 4.8).
        applyEarlyTrackStatus(slot)
        // So may a pause of the account's moderation.
        applyEarlyModerationPause(slot)
        slot.deferred.resolve(sid)
    }

    func establishSubscription(_ slot: SubSlot) {
        guard let pc = pc, let media = pc.receiverTrack(of: slot.transceiver) else {
            _ = endSubscription(slot.pub, PurpleumeError(.internal, "the receive transceiver has no track"))
            requestOffer()
            return
        }
        slot.established = true
        slot.timeout?.cancel()
        slot.timeout = nil
        // Media is mapped by mid only: the receiver of the transceiver bound to this track.
        emit(.trackSubscribed(identity: slot.participant.identity, sid: slot.pub.sid, media: media))
        slot.deferred.resolve(true)
    }

    func addCandidate(_ pc: PeerConnectionAdapter, _ candidate: WireCandidate) {
        let log = self.log
        Task {
            do {
                try await pc.addIceCandidate(candidate)
            } catch {
                log.debug("addIceCandidate failed")
            }
        }
    }
}

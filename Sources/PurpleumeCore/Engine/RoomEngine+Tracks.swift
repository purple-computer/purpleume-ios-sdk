import Foundation

extension RoomEngine {
    // MARK: - Publishing

    func checkPublish(_ source: TrackSource, _ kind: TrackKind) throws {
        guard state == .connected, let local = local else { throw notConnected() }
        guard local.permissions.canPublish, local.permissions.sources.contains(source) else {
            throw PurpleumeError(.forbidden, "the token does not allow publishing the \(source.rawValue)")
        }
        // The server refuses video in an audio-only room (`forbidden`); say so before capturing.
        if kind == .video, RoomLimits(limits).isAudioOnly {
            throw PurpleumeError(.forbidden, "this room is audio only (maxResolution \"audio\"): video cannot be published")
        }
        if pubSlots.contains(where: { $0.source == source && $0.kind == kind }) {
            throw PurpleumeError(.invalidRequest, "a \(source.rawValue) \(kind.rawValue) track is already published")
        }
    }

    /// Call before capturing: fails fast when the room cannot take the publication, so the
    /// camera or microphone is not started for nothing.
    public func preflightPublish(source: TrackSource, kind: TrackKind) throws {
        try checkPublish(source, kind)
    }

    /// The send encodings for a request, within the server's limits.
    func encodingPlan(for request: PublishRequest, kind: TrackKind) -> (encodings: [SendEncoding], layers: [TrackLayer]) {
        guard kind == .video else { return ([], []) }
        let limit = request.source == .camera ? (limits.maxCameraBitrate ?? 0) : (limits.maxScreenBitrate ?? 0)
        let hasSize = request.width > 0 && request.height > 0
        // A screen share larger than the room forwards is scaled down by the encoder.
        // A room without `maxResolution` (a server that predates it) is not scaled.
        let scale = request.source == .screen
            ? MediaMath.screenScaleDown(width: request.width, height: request.height, maxResolution: limits.maxResolution)
            : nil
        var fallback: Int?
        if hasSize {
            if request.source == .camera {
                fallback = MediaMath.cameraBitrate(width: request.width, height: request.height)
            } else {
                // The default follows the size that is sent.
                let sent = MediaMath.screenShareSize(width: request.width, height: request.height, maxResolution: limits.maxResolution)
                fallback = MediaMath.screenBitrate(width: sent?.width ?? request.width, height: sent?.height ?? request.height)
            }
        }
        let total = MediaMath.cap(wanted: request.maxBitrate, fallback: fallback, limit: limit)
        // Simulcast is for cameras only: the server refuses a simulcast screen share. A track
        // whose size is unknown (supplied by the application) gets three layers.
        if request.simulcast, request.source == .camera,
           let plan = MediaMath.simulcastPlan(width: hasSize ? request.width : 0, height: hasSize ? request.height : 0, totalBps: total) {
            return (plan.encodings, plan.layers)
        }
        guard total != nil || scale != nil else { return ([], []) }
        return ([SendEncoding(rid: nil, maxBitrateBps: total, scaleResolutionDownBy: scale)], [])
    }

    /// Publish a local track. Returns the server-assigned track sid and the event cursor.
    ///
    /// - Throws: `forbidden` when the token does not allow the source or the room is audio only
    ///   and the track is video, `notConnected`,
    ///   `invalidRequest` (ended track, kind/source mismatch, duplicate source),
    ///   `limitExceeded`, `timeout`.
    public func publish(_ request: PublishRequest) async throws -> (sid: String, cursor: Int) {
        let kind = request.media.kind
        do {
            if request.media.isEnded { throw PurpleumeError(.invalidRequest, "the track has ended") }
            if (request.source == .microphone) != (kind == .audio) {
                throw PurpleumeError(.invalidRequest, "a \(kind.rawValue) track cannot be published as \(request.source.rawValue)")
            }
            try checkPublish(request.source, kind)
        } catch {
            // Do not leave the camera light on for a publication that never happened.
            if request.owned { request.media.stop() }
            throw error
        }
        let plan = encodingPlan(for: request, kind: kind)
        nextSlotId += 1
        let slot = PubSlot(
            id: nextSlotId, source: request.source, kind: kind, media: request.media,
            owned: request.owned, encodings: plan.encodings, layers: plan.layers)
        do {
            slot.transceiver = try sendTransceiver(for: slot)
        } catch {
            if request.owned { request.media.stop() }
            throw PurpleumeError.wrap(error, fallback: .connectionFailed, message: "the track could not be added to the connection")
        }
        pubSlots.append(slot)
        requestOffer()

        let slotId = slot.id
        let clock = self.scheduler
        slot.timeout = Task { [weak self] in
            do {
                try await clock.sleep(ms: EngineConstants.operationTimeoutMs, tag: .operationTimeout)
            } catch {
                return
            }
            await self?.publishTimedOut(slotId)
        }
        let sid = try await wait(slot.deferred)
        return (sid, seq)
    }

    func publishTimedOut(_ slotId: Int) {
        guard let slot = pubSlots.first(where: { $0.id == slotId }), slot.sid == nil else { return }
        let now = scheduler.nowMs()
        let offered = slot.offeredAt.map { "in an offer sent \(durationText(now - $0)) ago" } ?? "not in an offer yet"
        let detail = "\(slot.source.rawValue) \(offered); \(offerStageNote(now))"
        log.warn("publish timed out: \(detail)")
        dropSlot(slot, PurpleumeError(.timeout, "publish timed out after \(EngineConstants.operationTimeoutMs) ms (\(detail))"))
        requestOffer()
    }

    /// Remove a slot without telling anyone but its own caller.
    func dropSlot(_ slot: PubSlot, _ reason: PurpleumeError) {
        guard let index = pubSlots.firstIndex(where: { $0 === slot }) else { return }
        pubSlots.remove(at: index)
        slot.timeout?.cancel()
        slot.timeout = nil
        deactivate(slot.transceiver, send: true, key: slot.poolKey)
        releaseMedia(slot)
        slot.deferred.reject(reason)
    }

    func releaseMedia(_ slot: PubSlot) {
        if slot.owned { slot.media.stop() }
    }

    func matching(_ target: PublicationTarget) -> [PubSlot] {
        switch target {
        case .sid(let sid): return pubSlots.filter { $0.sid == sid }
        case .source(let source): return pubSlots.filter { $0.source == source }
        }
    }

    /// Stop publishing one publication, or every publication with the given source. Tracks the
    /// SDK captured are stopped. No-op when nothing matches. Returns the event cursor.
    @discardableResult
    public func unpublish(_ target: PublicationTarget) async throws -> Int {
        guard state == .connected else { throw notConnected() }
        var changed = false
        for slot in matching(target) {
            guard let index = pubSlots.firstIndex(where: { $0 === slot }) else { continue }
            changed = true
            pubSlots.remove(at: index)
            slot.timeout?.cancel()
            slot.timeout = nil
            deactivate(slot.transceiver, send: true, key: slot.poolKey)
            releaseMedia(slot)
            if let sid = slot.sid {
                slot.sid = nil
                emit(.localTrackUnpublished(sid: sid))
            } else {
                slot.deferred.reject(PurpleumeError(.aborted, "unpublished before the publication completed"))
            }
        }
        let cursor = seq
        if changed && state != .disconnected { try await awaitOffer() }
        return cursor
    }

    /// Mute or unmute one publication, or every publication with the given source. A muted
    /// track stays published but sends no media. No-op when nothing matches.
    ///
    /// Muting is always allowed, also while the server mutes the track: the user's mute then
    /// outlasts the server's. Only the server lifts its own mute (protocol section 4.5): an
    /// unmute of a track the server mutes is refused with `forbidden` before anything changes,
    /// so no media leaves for the round trip to the server's refusal.
    @discardableResult
    public func setMuted(_ target: PublicationTarget, muted want: Bool) throws -> Int {
        guard state == .connected else { throw notConnected() }
        let slots = matching(target)
        if !want && slots.contains(where: { $0.serverMuted }) {
            throw PurpleumeError(.forbidden, "the server muted this track; only the server can unmute it", retryable: false)
        }
        for slot in slots where slot.userMuted != want { setUserMute(slot, want) }
        return seq
    }

    /// Change the user's mute of one of our tracks and tell the server.
    private func setUserMute(_ slot: PubSlot, _ want: Bool) {
        slot.userMuted = want
        applyMute(slot)
        guard let sid = slot.sid else { return } // Sent once the publication is established.
        if let signal = signal {
            let id = send(signal, MuteRequest(trackSid: sid, muted: want))
            pendingMutes[id] = (slot.id, !want)
            // `mute` has no success reply; forget old entries instead of waiting forever.
            if pendingMutes.count > 32, let oldest = pendingMutes.keys.min() {
                pendingMutes.removeValue(forKey: oldest)
            }
        }
    }

    /// Make one of our tracks send, and report, what the user's and the server's mutes together
    /// call for. `localTrackMuted` is emitted when `muted` or who holds the mute changed.
    func applyMute(_ slot: PubSlot, emit report: Bool = true) {
        // Stop sending as well: the capture indicator stays on, but no media leaves.
        slot.media.setEnabled(!slot.muted)
        guard let sid = slot.sid else { return }
        let now = (muted: slot.muted, byServer: slot.serverMuted, byPublisher: slot.userMuted)
        let changed = now != slot.reported
        slot.reported = now
        if changed && report {
            emit(.localTrackMuted(sid: sid, muted: now.muted, byServer: now.byServer, byPublisher: now.byPublisher))
        }
    }

    /// Lift what the SDK itself muted for the user (the camera on the way into the background).
    /// While the server mutes the track only the user's side is dropped, without telling the
    /// server: the server would refuse, and when it lifts its own mute the SDK says the unmute
    /// then. Returns whether a track was unmuted.
    @discardableResult
    public func liftOwnMute(_ target: PublicationTarget) throws -> Bool {
        guard state == .connected else { throw notConnected() }
        var unmuted = false
        for slot in matching(target) where slot.userMuted {
            if slot.serverMuted {
                slot.userMuted = false
                applyMute(slot)
            } else {
                setUserMute(slot, false)
                unmuted = true
            }
        }
        return unmuted
    }

    // MARK: - Subscribing

    func findRemote(_ trackSid: String) -> (RemotePart, RemotePub)? {
        for p in participants.values {
            if let pub = p.pubs[trackSid] { return (p, pub) }
        }
        return nil
    }

    /// Start receiving a remote track. Returns the event cursor once media can be attached;
    /// returns immediately when already subscribed.
    ///
    /// - Throws: `forbidden` when the token does not grant subscribe, `notConnected` when the
    ///   room is not connected or the publication is gone, `timeout`.
    @discardableResult
    public func subscribe(trackSid: String) async throws -> Int {
        guard state == .connected else { throw notConnected() }
        guard let (participant, pub) = findRemote(trackSid), !pub.gone else {
            throw PurpleumeError(.notConnected, "the publication is gone")
        }
        guard local?.permissions.canSubscribe == true else {
            throw PurpleumeError(.forbidden, "the token does not allow subscribing")
        }
        let slot: SubSlot
        do {
            slot = try startSubscription(participant, pub)
        } catch {
            throw PurpleumeError.wrap(error, fallback: .connectionFailed)
        }
        if !slot.established && slot.timeout == nil {
            let clock = self.scheduler
            slot.timeout = Task { [weak self] in
                do {
                    try await clock.sleep(ms: EngineConstants.operationTimeoutMs, tag: .operationTimeout)
                } catch {
                    return
                }
                await self?.subscribeTimedOut(trackSid)
            }
        }
        _ = try await wait(slot.deferred)
        return seq
    }

    func subscribeTimedOut(_ trackSid: String) {
        guard let slot = subSlots.first(where: { $0.pub.sid == trackSid }), !slot.established else { return }
        let detail = offerStageNote(scheduler.nowMs())
        log.warn("subscribe timed out: \(detail)")
        _ = endSubscription(slot.pub, PurpleumeError(.timeout, "subscribe timed out after \(EngineConstants.operationTimeoutMs) ms (\(detail))"))
        requestOffer()
    }

    /// Stop receiving a remote track. No-op when not subscribed. Returns the event cursor.
    @discardableResult
    public func unsubscribe(trackSid: String) async throws -> Int {
        guard state == .connected else { throw notConnected() }
        guard let (_, pub) = findRemote(trackSid) else { return seq }
        let ended = endSubscription(pub, PurpleumeError(.aborted, "unsubscribed before the subscription completed"))
        let cursor = seq
        if ended { try await awaitOffer() }
        return cursor
    }

    /// Cap the quality the server forwards for a video track (section 4.10). Takes effect
    /// without renegotiation when the subscription is bound and answered; otherwise the value
    /// travels in the offer that binds it. Every later offer repeats it. Remembered across
    /// unsubscribe, subscribe and reconnection. Never throws; unknown tracks are ignored.
    @discardableResult
    public func setQuality(trackSid: String, quality: VideoQuality) -> Int {
        guard let (participant, pub) = findRemote(trackSid), !pub.gone, pub.quality != quality else { return seq }
        pub.quality = quality
        emit(.subscriptionState(identity: participant.identity, sid: pub.sid, subscribed: pub.subscribed, quality: quality, priority: pub.priority))
        sendWantedQuality(pub)
        return seq
    }

    /// Tell the server the quality `pub` is wanted in now, if that changed. `subscriptionQuality`
    /// addresses a mid the server has bound: never send it before the offer that carries the
    /// subscription has been answered. Until then, and while there is no connection, the next
    /// offer carries the value.
    func sendWantedQuality(_ pub: RemotePub) {
        let quality = pub.wantedQuality
        if state == .connected, pub.kind == .video,
           let slot = subSlots.first(where: { $0.pub === pub }), slot.established, slot.offeredQuality != quality,
           let pc = pc, let mid = pc.mid(of: slot.transceiver), let signal = signal, signal.isOpen {
            let id = send(signal, SubscriptionQualityRequest(mid: mid, quality: quality))
            slot.offeredQuality = quality
            qualityRequests.insert(id)
            if qualityRequests.count > 64, let oldest = qualityRequests.min() { qualityRequests.remove(oldest) }
        }
    }

    /// Apply what adaptive stream calls for, per track sid (`nil`: it has no say any more). The
    /// application's own quality and priority stay as they are and keep their upper hand: the
    /// quality asked of the server is the lower of the two, and visibility only orders tracks
    /// of the same priority. Unknown tracks are ignored. Never throws.
    @discardableResult
    public func setAdaptive(_ states: [String: AdaptiveState?]) -> Int {
        let before = orderedSubscriptions().map { $0.pub.sid }
        for (sid, state) in states {
            guard let (_, pub) = findRemote(sid), !pub.gone, pub.adaptive != state else { continue }
            pub.adaptive = state
            sendWantedQuality(pub)
        }
        if orderedSubscriptions().map({ $0.pub.sid }) != before && state == .connected { requestOffer() }
        return seq
    }

    /// Set how important a track is when the downlink cannot carry everything: tracks with a
    /// higher number get bandwidth first, tracks with the same number in the order they were
    /// subscribed. Default 0. Screen shares always come first on the server, and audio is never
    /// held back. Remembered like the quality. Never throws; unknown tracks are ignored.
    @discardableResult
    public func setPriority(trackSid: String, priority: Int) -> Int {
        guard let (participant, pub) = findRemote(trackSid), !pub.gone, pub.priority != priority else { return seq }
        let before = orderedSubscriptions().map { $0.pub.sid }
        pub.priority = priority
        emit(.subscriptionState(identity: participant.identity, sid: pub.sid, subscribed: pub.subscribed, quality: pub.quality, priority: priority))
        // The order travels in offers only (it is the order of `subscriptions`); there is no
        // message for it. Offer again only when the order really changed.
        if orderedSubscriptions().map({ $0.pub.sid }) != before && state == .connected { requestOffer() }
        return seq
    }

    func startSubscription(_ participant: RemotePart, _ pub: RemotePub) throws -> SubSlot {
        if let existing = subSlots.first(where: { $0.pub === pub }) { return existing }
        let transceiver = try recvTransceiver(pub.kind)
        let slot = SubSlot(pub: pub, participant: participant, transceiver: transceiver)
        subSlots.append(slot)
        pub.subscribed = true
        emit(.subscriptionState(identity: participant.identity, sid: pub.sid, subscribed: true, quality: pub.quality, priority: pub.priority))
        requestOffer()
        return slot
    }

    /// Stop receiving `pub`. Returns false when it was not subscribed. The caller requests the offer.
    func endSubscription(_ pub: RemotePub, _ reason: PurpleumeError) -> Bool {
        guard let index = subSlots.firstIndex(where: { $0.pub === pub }) else { return false }
        let slot = subSlots.remove(at: index)
        slot.timeout?.cancel()
        slot.timeout = nil
        pub.subscribed = false
        deactivate(slot.transceiver, send: false, key: pub.kind.rawValue)
        let identity = slot.participant.identity
        if slot.established {
            // A pause ends with the subscription; no `subscriptionResumed` follows.
            emit(.trackUnsubscribed(identity: identity, sid: pub.sid))
        } else {
            slot.deferred.reject(reason)
        }
        emit(.subscriptionState(identity: identity, sid: pub.sid, subscribed: false, quality: pub.quality, priority: pub.priority))
        return true
    }

    // MARK: - Remote participants

    func addParticipant(_ w: WireParticipant) {
        // An identity is unique in a room: a leftover with another sid is gone.
        if let stale = participants[w.identity] { removeParticipant(stale, negotiate: true) }
        let p = RemotePart(sid: w.sid, identity: w.identity, name: w.name, metadata: w.metadata)
        participants[p.identity] = p
        bySid[p.sid] = p
        emit(.participantJoined(p.info))
        for t in w.tracks ?? [] { addPublication(p, t, subscribe: options.autoSubscribe) }
    }

    func removeParticipant(_ p: RemotePart, negotiate: Bool, reason: String? = nil) {
        dropPublications(p, negotiate: negotiate)
        if participants[p.identity] === p { participants[p.identity] = nil }
        if bySid[p.sid] === p { bySid[p.sid] = nil }
        emit(.participantLeft(identity: p.identity, reason: reason))
    }

    func dropPublications(_ p: RemotePart, negotiate: Bool) {
        for pub in Array(p.pubs.values) { removePublication(p, pub, negotiate: negotiate) }
    }

    func addPublication(_ p: RemotePart, _ t: WireTrack, subscribe: Bool, quality: VideoQuality? = nil, priority: Int? = nil) {
        // A track of a kind or source this SDK version does not know is skipped, not fatal.
        guard p.pubs[t.sid] == nil, let typed = t.typed else { return }
        let pub = RemotePub(sid: t.sid, kind: typed.kind, source: typed.source, muted: t.muted == true, layers: t.layers ?? [])
        pub.moderation = TrackModerationState(wire: t.moderation)
        pub.moderationAction = pub.moderation == .flagged ? ModerationAction(wire: t.moderationAction) : nil
        pub.moderationPause = ModerationPause.of(pub.moderation, t.moderationPause)
        if let quality = quality { pub.quality = quality }
        if let priority = priority { pub.priority = priority }
        p.pubs[pub.sid] = pub
        emit(.trackPublished(identity: p.identity, pub.info))
        if pub.quality != .auto || pub.priority != 0 {
            // Carried over a rejoin: the owner's new publication object learns them here.
            emit(.subscriptionState(identity: p.identity, sid: pub.sid, subscribed: false, quality: pub.quality, priority: pub.priority))
        }
        guard subscribe, local?.permissions.canSubscribe == true, pc != nil else { return }
        do {
            _ = try startSubscription(p, pub)
        } catch {
            log.warn("could not subscribe", ["trackSid": pub.sid])
        }
    }

    func removePublication(_ p: RemotePart, _ pub: RemotePub, negotiate: Bool) {
        pub.gone = true
        let wasSubscribed = endSubscription(pub, PurpleumeError(.notConnected, "the publication is gone"))
        p.pubs[pub.sid] = nil
        emit(.trackUnpublished(identity: p.identity, sid: pub.sid))
        // The server already stopped sending; the offer only frees the mid.
        if wasSubscribed && negotiate { requestOffer() }
    }

    // MARK: - Moderation state

    func setWireModeration(_ p: RemotePart, _ pub: RemotePub, _ t: WireTrack) {
        let state = TrackModerationState(wire: t.moderation)
        let action: ModerationAction? = state == .flagged ? ModerationAction(wire: t.moderationAction) : nil
        let pause = ModerationPause.of(state, t.moderationPause)
        guard pub.moderation != state || pub.moderationAction != action || pub.moderationPause != pause else { return }
        if state != .unavailable { pub.unavailableByItself = false }
        pub.moderation = state
        pub.moderationAction = action
        pub.moderationPause = pause
        emit(.publicationModeration(identity: p.identity, sid: pub.sid, state: state, action: action, pause: pause))
    }
}

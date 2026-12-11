import Foundation

/// The room state machine: signaling, negotiation, publications, subscriptions, reconnection.
///
/// Pure Swift, no WebRTC: the PeerConnection is reached through `PeerConnectionAdapter` and the
/// WebSocket through `SignalingTransport`. All state is isolated to this actor. The owner
/// (PurpleumeRTC's `Room`) mirrors the state from `events` and never reads it directly.
///
/// Protocol rules this type enforces (docs/protocol.md):
/// - the client is always the offerer, and every offer lists the complete desired state;
/// - one outstanding offer at a time, changes made meanwhile collapse into one follow-up offer;
/// - media is mapped by mid only; a mid that received is never reused for sending;
/// - unsubscribing makes the transceiver inactive and omits the subscription, it never stops it.
public actor RoomEngine {
    // MARK: Dependencies

    let deps: EngineDependencies
    let options: EngineOptions
    nonisolated let scheduler: Scheduler
    nonisolated let log: PurpleumeLogger
    let policy: ReconnectPolicy?

    /// Everything that happens, in order. Consume from one place.
    public nonisolated let events: AsyncStream<SequencedEvent>
    private nonisolated let eventSink: AsyncStream<SequencedEvent>.Continuation
    private(set) var seq = 0

    /// Only with `EngineOptions.messages`. Nothing that happens to it reaches the engine.
    public nonisolated let messages: MessageConnection?

    // MARK: Session

    var token: String
    var claims: TokenClaims
    var url: URL
    /// Where to try, best first; the home is last.
    var endpoints: [ConnectionInfo]
    /// The endpoint in use (or being tried).
    var connection: ConnectionInfo
    private(set) var state: RoomState = .connecting
    var started = false
    var roomName: String
    var roomSid = ""
    var region: String
    var local: LocalState?
    var moderationStatus = ModerationStatus(available: true, failMode: .open)
    var moderationEnabled = false
    var unmoderatedReason: String?
    var participants: [String: RemotePart] = [:]
    var bySid: [String: RemotePart] = [:]
    var finalError: PurpleumeError?
    var finalReason: DisconnectReason?

    // MARK: Signaling

    var signal: SignalConn?
    /// A connection that is still opening or joining, so it can be cancelled.
    var connecting: SignalConn?
    var conns: [Int: SignalConn] = [:]
    var nextConnId = 0
    var resumeToken = ""
    var resumeWindowMs = 60_000
    var limits = WireLimits()

    // MARK: PeerConnection

    var pc: PeerConnectionAdapter?
    /// Bumped whenever the PeerConnection is replaced; stale callbacks compare against it.
    var pcGeneration = 0
    var negotiation = NegotiationQueue()
    var tickets: [Int: CheckedContinuation<Void, Error>] = [:]
    var negotiationLoopScheduled = false
    var stopError: PurpleumeError?

    var pubSlots: [PubSlot] = []
    var nextSlotId = 0
    /// In subscription order; the offer lists them by priority (see `orderedSubscriptions`).
    var subSlots: [SubSlot] = []
    // Transceivers made inactive whose mid the server has not seen inactive yet. They join the
    // idle pool only after an offer told the server; reusing one earlier would keep the old
    // track sid alive on the server.
    var releasing: [TransceiverID: (send: Bool, key: String)] = [:]
    // Separate pools: a mid that received must never be reused for sending.
    var idleSend: [String: [TransceiverID]] = [:]
    var idleRecv: [String: [TransceiverID]] = [:]
    var pendingCandidates: [WireCandidate] = []
    /// The step of the offer/answer exchange in progress, and since when; see `offerStageNote`.
    var offerStage = "idle"
    var offerStageSince: Double = 0
    var pendingMutes: [Int: (slotId: Int, previous: Bool)] = [:]
    /// Ids of `subscriptionQuality` messages; a `not_found` reply to one is not worth a warning.
    var qualityRequests: Set<Int> = []
    /// `trackModerationStatus` about tracks of our own that arrived before the `answer` that
    /// tells us their sid; applied when it does (protocol section 4.8). Oldest first.
    var earlyTrackStatus: [TrackModerationStatusMessage] = []
    /// `moderation {state: "paused"}` about tracks of our own that arrived before the `answer`
    /// that tells us their sid; applied when it does. A track has an entry here or in
    /// `earlyTrackStatus`, never both: the later message replaces the earlier one. Oldest first.
    var earlyModerationPause: [ModerationMessage] = []
    /// Server mutes (`trackMuted {by: "server"}`) of tracks of our own that arrived before the
    /// `answer` that tells us their sid, by track sid; applied when it does.
    var earlyMute: [String: Bool] = [:]

    // MARK: Timers

    var loopId = 0
    var reconnectTask: Task<Void, Never>?
    var restartTimer: Task<Void, Never>?
    var iceTimer: Task<Void, Never>?
    var monitor: Task<Void, Never>?
    var lastSample: StatsSample?
    var localQuality: ConnectionQuality = .good

    /// - Throws: `invalidToken` when the token is malformed, `invalidRequest` for a bad `rtcUrl`.
    public init(token: String, options: EngineOptions, dependencies: EngineDependencies) throws {
        let claims = try Token.decode(token)
        let url = try Token.resolveURL(claims, rtcUrl: options.rtcUrl)
        var sink: AsyncStream<SequencedEvent>.Continuation!
        self.events = AsyncStream<SequencedEvent>(bufferingPolicy: .unbounded) { sink = $0 }
        self.eventSink = sink
        self.deps = dependencies
        self.options = options
        self.scheduler = dependencies.scheduler
        self.log = dependencies.logger
        self.policy = options.reconnect
        self.messages = options.messages
            ? MessageConnection(makeTransport: dependencies.makeTransport, scheduler: dependencies.scheduler, logger: dependencies.logger)
            : nil
        self.token = token
        self.claims = claims
        self.url = url
        let home = ConnectionInfo(url: url, via: .home)
        self.endpoints = [home]
        self.connection = home
        self.roomName = claims.room ?? ""
        self.region = claims.region
    }

    // MARK: - Events

    func emit(_ event: EngineEvent) {
        seq += 1
        eventSink.yield(SequencedEvent(seq: seq, event: event))
    }

    func setState(_ next: RoomState) {
        guard state != next else { return }
        state = next
        emit(.stateChanged(next))
    }

    /// Sequence number of the latest event. An owner that has applied events up to it is in sync.
    public var cursor: Int { seq }

    public var currentState: RoomState { state }

    /// The limits stated by the latest `joined` (also after a resume or rejoin).
    public var currentLimits: RoomLimits { RoomLimits(limits) }

    /// Latest signaling round trip measured from `ping`/`pong`, ms.
    public var signalingRttMs: Double? { signal?.rttMs }

    /// The node the room is connected to (or is trying): normally one of the region's edges, a
    /// core while no edge can be used, or the region's URL.
    public var connectionInfo: ConnectionInfo { connection }

    func setEndpoint(_ e: ConnectionInfo) {
        url = e.url
        connection = e
    }

    /// Before `joined`, a failure that says the node itself cannot take us (unreachable, going
    /// away, restarting, full): the next endpoint of the region is worth a try.
    static func nodeUnavailable(_ f: JoinFailure) -> Bool {
        guard let c = f.closeCode else { return true }
        return [1001, 1006, 1011, 1012, 1013, 4002, 4503].contains(c)
    }

    /// Where to connect, best first, ending with the region's URL: an explicit `rtcUrl`, the
    /// region's URL alone (`edge: .off`, or no chooser), or the region's edges (then its cores as a
    /// cover) by measurement.
    func endpointsFor(exclude: URL?) async -> [ConnectionInfo] {
        if let rtcUrl = options.rtcUrl, !rtcUrl.isEmpty {
            // Validated when the engine was created.
            return [ConnectionInfo(url: (try? Token.overrideURL(rtcUrl)) ?? url, via: .home)]
        }
        let home = ConnectionInfo(url: Token.regionURL(claims.region), via: .home)
        guard options.edge == .auto, let choose = deps.chooseEndpoints else { return [home] }
        let list = await choose(claims.region, home.url, options.apiUrl, exclude.map { [$0] } ?? [], claims.room ?? "")
        // Choosing never makes a connect fail: the home is always there.
        return list.isEmpty ? [home] : list
    }

    /// Join through the first endpoint that takes us. Before `joined`, an unreachable or
    /// unavailable node is passed over for the next one. Throws a `JoinFailure`.
    func joinFirstAvailable() async throws -> (SignalConn, JoinedMessage) {
        let list = endpoints
        var lastError: Error = PurpleumeError(.connectionFailed, "no endpoint to connect to")
        for (i, endpoint) in list.enumerated() {
            setEndpoint(endpoint)
            do {
                return try await openAndJoin(token: token, resume: nil)
            } catch {
                lastError = error
                guard let failure = error as? JoinFailure, state != .disconnected,
                      RoomEngine.nodeUnavailable(failure), i + 1 < list.count else { throw error }
                log.info("an endpoint is unavailable, trying the next one", ["url": endpoint.url.absoluteString])
            }
        }
        throw lastError
    }

    func notConnected() -> PurpleumeError {
        PurpleumeError(.notConnected, "the room is not connected")
    }

    /// Wait for a deferred value without leaving the actor.
    func wait<T: Sendable>(_ deferred: Deferred<T>) async throws -> T {
        if let result = deferred.result { return try result.get() }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            deferred.continuations.append(c)
        }
    }

    // MARK: - Connecting

    /// Join the room named in the token. Returns the event cursor once joined; the events up to
    /// it describe the local participant and everyone already in the room.
    public func connect() async throws -> Int {
        guard !started else { throw PurpleumeError(.invalidRequest, "connect() was already called") }
        started = true
        do {
            endpoints = await endpointsFor(exclude: nil)
            if state == .disconnected { throw PurpleumeError(.aborted, "connect was aborted") }
            let (conn, joined) = try await joinFirstAvailable()
            if state == .disconnected {
                leaveConn(conn)
                throw PurpleumeError(.aborted, "connect was aborted")
            }
            adopt(conn, joined, askedResume: false, initial: true)
            if state == .disconnected {
                throw finalError ?? PurpleumeError(.connectionFailed, "the connection could not be set up")
            }
            return seq
        } catch {
            let aborted = finalReason == .clientInitiated
            if state != .disconnected {
                state = .disconnected
                messages?.stop()
                emit(.stateChanged(.disconnected))
                eventSink.finish()
            }
            if aborted { throw PurpleumeError(.aborted, "connect was aborted") }
            if let failure = error as? JoinFailure { throw failure.error }
            throw PurpleumeError.wrap(error, fallback: .connectionFailed)
        }
    }

    /// Leave the room. Safe to call in any state and more than once. Never throws.
    public func disconnect() {
        guard state != .disconnected else { return }
        // `leave` releases the session at once instead of holding it for the resume window.
        if let signal = signal, signal.isOpen { send(signal, LeaveRequest()) }
        finalize(.clientInitiated, error: nil)
    }

    /// Open a socket and join. Throws a `JoinFailure`.
    func openAndJoin(token: String, resume: JoinRequest.Resume?) async throws -> (SignalConn, JoinedMessage) {
        let conn = makeConn()
        connecting = conn
        defer {
            if connecting === conn { connecting = nil }
        }
        do {
            do {
                try await openConn(conn, timeoutMs: ProtocolTimers.openTimeoutMs)
            } catch {
                throw joinFailure(error, Self.unreachableMessage(url))
            }
            log.debug(resume != nil ? "joining (resume)" : "joining", ["host": url.host])
            let reply: ServerMessage
            do {
                let join = JoinRequest(token: token, resume: resume, platform: options.platform)
                reply = try await request(conn, join, timeoutMs: ProtocolTimers.joinTimeoutMs)
            } catch {
                throw joinFailure(error, "the connection closed before the room was joined")
            }
            if reply.type == "error" {
                let wire = reply.decode(ErrorMessage.self) ?? ErrorMessage.undecodable(fatal: true)
                // The close code is authoritative; it follows the fatal error at once.
                let info = await waitClosed(conn, ms: 1000)
                let error = wire.asError
                let code: Int
                if let info = info, !info.local {
                    code = info.code
                } else {
                    code = ClosePolicy.closeCode(forWire: wire.code)
                }
                throw JoinFailure(error: error, closeCode: code, retryAfterMs: error.retryAfterMs)
            }
            guard reply.type == "joined", let joined = reply.decode(JoinedMessage.self) else {
                throw JoinFailure(
                    error: PurpleumeError(.internal, "unexpected reply to join", retryable: false),
                    closeCode: 4400, retryAfterMs: nil)
            }
            return (conn, joined)
        } catch {
            closeConn(conn)
            throw error
        }
    }

    /// The text of the error for a WebSocket that did not open. The socket gives no
    /// usable reason, so the text names the host and the usual cause: on a network
    /// that passes plain HTTPS, a proxy, a firewall or a VPN can still stop WebSocket
    /// connections.
    static func unreachableMessage(_ url: URL) -> String {
        let host = url.host ?? ""
        return "the server could not be reached"
            + (host.isEmpty ? "" : ": no WebSocket connection to \(host)")
            + ". A proxy, a firewall or a VPN may be blocking it; test the network at https://purpleume.com/network-test/"
    }

    func joinFailure(_ error: Error, _ message: String) -> JoinFailure {
        if let failure = error as? JoinFailure { return failure }
        if let closed = error as? SignalClosedError {
            let info = closed.info
            if let fatal = info.fatalError {
                let e = fatal.asError
                return JoinFailure(
                    error: e,
                    closeCode: info.local ? ClosePolicy.closeCode(forWire: fatal.code) : info.code,
                    retryAfterMs: e.retryAfterMs)
            }
            if info.local {
                return JoinFailure(error: PurpleumeError(.connectionFailed, message), closeCode: nil, retryAfterMs: nil)
            }
            return JoinFailure(
                error: PurpleumeError(PurpleumeError.code(forClose: info.code), "\(message) (close code \(info.code))"),
                closeCode: info.code, retryAfterMs: nil)
        }
        return JoinFailure(
            error: PurpleumeError.wrap(error, fallback: .connectionFailed, message: message),
            closeCode: nil, retryAfterMs: nil)
    }

    static func permissions(of joined: JoinedMessage) -> ParticipantPermissions {
        let grants = joined.participant.grants
        let sources: [TrackSource]
        if let raw = grants?.sources {
            sources = raw.compactMap { TrackSource(rawValue: $0) }
        } else {
            sources = TrackSource.allCases
        }
        return ParticipantPermissions(
            canPublish: grants?.publish != false,
            canSubscribe: grants?.subscribe != false,
            sources: sources,
            // Like the Go SDK: only when messages are offered for this session at all.
            canSendMessages: joined.data != nil && grants?.message != false)
    }

    /// Make `conn` the room's connection and apply what `joined` says.
    func adopt(_ conn: SignalConn, _ joined: JoinedMessage, askedResume: Bool, initial: Bool) {
        signal = conn
        resumeToken = joined.resumeToken ?? ""
        if let window = joined.resumeWindowMs { resumeWindowMs = window }
        if let l = joined.limits {
            if let v = l.maxPublishTracks { limits.maxPublishTracks = v }
            if let v = l.maxSubscribeTracks { limits.maxSubscribeTracks = v }
            if let v = l.maxParticipants { limits.maxParticipants = v }
            if let v = l.maxCameraBitrate { limits.maxCameraBitrate = v }
            if let v = l.maxScreenBitrate { limits.maxScreenBitrate = v }
            if let v = l.maxMessageBytes { limits.maxMessageBytes = v }
            // Stated in every `joined` that has `limits`; absent means "720p".
            limits.maxResolution = l.maxResolution
        }
        pendingMutes.removeAll()
        qualityRequests.removeAll()
        startKeepalive(conn, intervalMs: joined.pingIntervalMs ?? 10_000)

        let before = moderationStatus
        moderationEnabled = joined.moderation?.enabled == true
        moderationStatus = ModerationStatus(
            available: joined.moderation?.available != false,
            failMode: ModerationFailMode(wire: joined.moderation?.failMode),
            processedIn: joined.moderation?.processedIn)
        unmoderatedReason = moderationEnabled ? nil : joined.moderation?.unmoderatedReason

        let resumed = askedResume && joined.resumed == true && pc != nil && joined.participant.sid == local?.sid
        setState(.connected)
        if resumed {
            applyResumed(joined)
        } else {
            applyFresh(joined)
        }
        guard state == .connected else { return }
        startMonitor()
        if !initial {
            if before != moderationStatus { emit(.moderationStatus(moderationStatus)) }
            emit(.reconnected(resumed: resumed))
        }
        messages?.update(rtcURL: url, participantSid: joined.participant.sid, offer: joined.data)
        // Messages that arrived between `joined` and this point (for example the
        // `subscriptionPaused` the server repeats after a resume) are handled now, in order.
        conn.adopted = true
        let backlog = conn.backlog
        conn.backlog = []
        for message in backlog { handleMessage(conn, message) }
    }

    func sessionInfo(_ joined: JoinedMessage, resumed: Bool) -> SessionInfo {
        SessionInfo(
            participantSid: joined.participant.sid,
            identity: joined.participant.identity,
            name: joined.participant.name,
            metadata: joined.participant.metadata,
            permissions: RoomEngine.permissions(of: joined),
            roomName: roomName,
            roomSid: roomSid,
            region: region,
            moderation: moderationStatus,
            videoModerationEnabled: moderationEnabled,
            unmoderatedReason: unmoderatedReason,
            resumed: resumed,
            connection: connection,
            limits: RoomLimits(limits))
    }

    private func pubKey(_ identity: String, _ source: TrackSource, _ kind: TrackKind) -> String {
        identity + "\n" + source.rawValue + "\n" + kind.rawValue
    }

    /// A new session: on first connect, or when a reconnect could not resume. Everything tied to
    /// the old PeerConnection is discarded; what the application had published and subscribed to
    /// is set up again.
    func applyFresh(_ joined: JoinedMessage) {
        let lp = joined.participant
        local = LocalState(
            sid: lp.sid, identity: lp.identity, name: lp.name, metadata: lp.metadata,
            permissions: RoomEngine.permissions(of: joined))
        roomName = joined.room.name
        roomSid = joined.room.sid
        if let r = joined.region { region = r }
        emit(.session(sessionInfo(joined, resumed: false)))

        // Remember what was subscribed, by who and what: sids do not survive.
        var wanted: [String: (subscribed: Bool, quality: VideoQuality, priority: Int)] = [:]
        for p in participants.values {
            for pub in p.pubs.values {
                wanted[pubKey(p.identity, pub.source, pub.kind)] = (pub.subscribed, pub.quality, pub.priority)
            }
        }
        for p in Array(participants.values) { dropPublications(p, negotiate: false) }
        // Track sids do not survive; neither does anything said about them.
        earlyTrackStatus.removeAll()
        earlyModerationPause.removeAll()
        earlyMute.removeAll()
        for slot in pubSlots {
            if let sid = slot.sid {
                slot.sid = nil
                emit(.localTrackUnpublished(sid: sid))
            }
            if slot.deferred.settled { slot.deferred = Deferred<String>() }
            // The new session's track is a new one: a mute by the server did not come along
            // (the server tells the new publication if it still holds one). The user's own
            // mute stands and is sent with the publication.
            slot.serverMuted = false
            slot.serverMutedSid = nil
            slot.media.setEnabled(!slot.userMuted)
        }
        let incoming = Set(joined.participants.map { $0.identity })
        for p in Array(participants.values) where !incoming.contains(p.identity) {
            removeParticipant(p, negotiate: false)
        }
        bySid.removeAll()

        closePeer()
        do {
            try createPeer(joined.iceServers ?? [])
        } catch {
            let e = PurpleumeError.wrap(error, fallback: .connectionFailed, message: "the PeerConnection could not be created")
            log.error("could not create the PeerConnection", ["error": e])
            finalize(.unknown, error: e)
            return
        }
        negotiation.reset()
        for slot in pubSlots {
            do {
                slot.transceiver = try sendTransceiver(for: slot)
            } catch {
                slot.transceiver = nil
                log.error("could not republish a track", ["source": slot.source.rawValue])
            }
        }

        for w in joined.participants {
            if let existing = participants[w.identity] {
                existing.sid = w.sid
                existing.name = w.name
                existing.metadata = w.metadata
                bySid[w.sid] = existing
                emit(.participantUpdated(existing.info))
                for t in w.tracks ?? [] {
                    guard let typed = t.typed else { continue }
                    let memo = wanted[pubKey(w.identity, typed.source, typed.kind)]
                    addPublication(
                        existing, t, subscribe: memo?.subscribed ?? options.autoSubscribe,
                        quality: memo?.quality, priority: memo?.priority)
                }
            } else {
                addParticipant(w)
            }
        }
        if !pubSlots.isEmpty { negotiation.request() }
        kickNegotiation()
    }

    /// The session was resumed. Events sent during the gap were not replayed, so the room is
    /// reconciled against `joined.participants`, then ICE is restarted with an offer that
    /// repeats the complete state.
    func applyResumed(_ joined: JoinedMessage) {
        let lp = joined.participant
        local?.name = lp.name
        local?.metadata = lp.metadata
        local?.permissions = RoomEngine.permissions(of: joined)
        emit(.session(sessionInfo(joined, resumed: true)))

        // Our own tracks are not in `joined.participants`. What happened to them during the gap
        // (a server mute, a moderation flag, a track that stopped being analysed) is stated in
        // `joined.participant.tracks`; a server that predates the member leaves them as they were.
        for t in lp.tracks ?? [] { reconcileOwnTrack(t) }

        let incoming = Set(joined.participants.map { $0.sid })
        for p in Array(participants.values) where !incoming.contains(p.sid) {
            removeParticipant(p, negotiate: true)
        }
        for w in joined.participants {
            guard let p = bySid[w.sid] else {
                addParticipant(w)
                continue
            }
            if p.name != w.name || p.metadata != w.metadata {
                p.name = w.name
                p.metadata = w.metadata
                emit(.participantUpdated(p.info))
            }
            var tracks: [String: WireTrack] = [:]
            for t in w.tracks ?? [] where t.typed != nil { tracks[t.sid] = t }
            for pub in Array(p.pubs.values) where tracks[pub.sid] == nil {
                removePublication(p, pub, negotiate: true)
            }
            for t in tracks.values {
                guard let pub = p.pubs[t.sid] else {
                    addPublication(p, t, subscribe: options.autoSubscribe)
                    continue
                }
                let muted = t.muted == true
                if pub.muted != muted {
                    pub.muted = muted
                    emit(.trackMuted(identity: p.identity, sid: pub.sid, muted: muted))
                }
                setWireModeration(p, pub, t)
            }
        }

        // Pauses and resumes during the gap were not replayed. Nothing is paused unless the
        // server says so again, which it does right after `joined` and always before the answer
        // to the ICE-restart offer. For a subscription that was paused before the drop that is
        // a confirmation, not news; the ones it leaves out are reported as resumed once that
        // offer has been answered (`settlePausesAfterResume`, section 4.6). A subscription
        // still unconfirmed from an earlier resume whose offer was never answered stays so.
        for slot in subSlots where slot.paused {
            slot.paused = false
            slot.pauseUnconfirmed = true
        }

        if let pc = pc, let servers = joined.iceServers { applyIceServers(pc, servers) }
        // The offer that was in flight when the socket dropped is abandoned; performOffer rolls
        // it back before creating the ICE-restart offer.
        negotiation.reset()
        negotiation.request(iceRestart: true)
        kickNegotiation()
    }

    // MARK: - End of the room

    func finalize(_ reason: DisconnectReason, error: PurpleumeError?) {
        guard state != .disconnected else { return }
        state = .disconnected
        finalReason = reason
        finalError = error
        messages?.stop()
        loopId += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        stopMonitor()
        restartTimer?.cancel()
        restartTimer = nil

        let pendingError = reason == .clientInitiated
            ? PurpleumeError(.aborted, "the room was disconnected")
            : PurpleumeError(.notConnected, "the room is disconnected")
        stopError = pendingError
        for ticket in negotiation.stop().tickets {
            if let c = tickets.removeValue(forKey: ticket) { c.resume(throwing: pendingError) }
        }
        if let signal = signal {
            self.signal = nil
            closeConn(signal)
        }
        // A join in flight: the session it opens or resumes is not wanted any more.
        if let connecting = connecting { leaveConn(connecting) }

        let pubs = pubSlots
        pubSlots = []
        for slot in pubs {
            slot.timeout?.cancel()
            releaseMedia(slot)
            if slot.sid == nil { slot.deferred.reject(pendingError) }
        }
        let subs = subSlots
        subSlots = []
        for slot in subs {
            slot.timeout?.cancel()
            if !slot.established { slot.deferred.reject(pendingError) }
        }
        for p in participants.values {
            for pub in p.pubs.values {
                pub.subscribed = false
                pub.gone = true
            }
        }
        closePeer()
        log.info("disconnected (\(reason.rawValue))")
        emit(.stateChanged(.disconnected))
        emit(.disconnected(reason: reason, error: error))
        eventSink.finish()
    }

    // MARK: - Messages

    /// Send a small text message to the room, or to the identities in `to`.
    public nonisolated func sendMessage(_ payload: String, topic: String? = nil, to: [String]? = nil) async throws -> SentMessage {
        guard let messages = messages else {
            throw PurpleumeError(.notConnected, "connect with ConnectOptions(messages: true) to use messages", retryable: false)
        }
        return try await messages.send(payload, topic: topic, to: to)
    }

    // MARK: - Stats and quality

    /// Take a normalized summary of the connection.
    /// - Throws: `notConnected` unless the state is `connected`.
    public func stats() async throws -> RoomStats {
        guard state == .connected, let pc = pc else { throw notConnected() }
        return try await sampleStats(pc, generation: pcGeneration)
    }

    func sampleStats(_ pc: PeerConnectionAdapter, generation: Int) async throws -> RoomStats {
        let entries: [StatEntry]
        do {
            entries = try await pc.stats()
        } catch {
            throw PurpleumeError(.internal, "statistics are not available", cause: error)
        }
        let (stats, sample) = StatsMath.normalize(entries, previous: lastSample, nowMs: scheduler.nowMs())
        // Keep a baseline at least a second old so rates are not computed over a blink.
        if pcGeneration == generation {
            if let last = lastSample {
                if sample.timestamp - last.timestamp >= 1000 { lastSample = sample }
            } else {
                lastSample = sample
            }
        }
        return stats
    }

    func startMonitor() {
        stopMonitor()
        let clock = self.scheduler
        monitor = Task { [weak self] in
            while true {
                do {
                    try await clock.sleep(ms: EngineConstants.qualityIntervalMs, tag: .qualityMonitor)
                } catch {
                    return
                }
                guard let engine = self else { return }
                await engine.monitorTick()
            }
        }
    }

    func stopMonitor() {
        monitor?.cancel()
        monitor = nil
    }

    func monitorTick() async {
        guard state == .connected, let pc = pc else { return }
        let generation = pcGeneration
        let ice = pc.iceState
        if ice == .failed || ice == .disconnected {
            setQuality(.lost)
            return
        }
        guard let s = try? await sampleStats(pc, generation: generation) else { return }
        if pcGeneration == generation, s.rttMs != nil || s.packetLoss != nil {
            setQuality(StatsMath.quality(of: s))
        }
    }

    func setQuality(_ quality: ConnectionQuality) {
        guard local != nil, localQuality != quality, state != .disconnected else { return }
        localQuality = quality
        emit(.connectionQuality(quality))
    }
}

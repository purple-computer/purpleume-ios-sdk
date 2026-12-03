import Foundation

// One WebSocket to a media node: frames JSON, numbers requests, matches `replyTo`, and keeps
// the connection alive with `ping`.
//
// The token is only ever sent inside `join`; the URL carries nothing secret. Frames are never
// logged: they can contain the token, the resume token, SDP and TURN credentials.
extension RoomEngine {
    func makeConn() -> SignalConn {
        nextConnId += 1
        let conn = SignalConn(id: nextConnId, transport: deps.makeTransport())
        conns[conn.id] = conn
        return conn
    }

    /// Open the socket. Throws `SignalClosedError` or a `timeout` error.
    func openConn(_ conn: SignalConn, timeoutMs: Int) async throws {
        let connId = conn.id
        let clock = self.scheduler
        let stream = conn.transport.start(url: url)
        conn.pump = Task { [weak self] in
            for await event in stream {
                guard let engine = self else { return }
                await engine.transportEvent(connId, event)
            }
        }
        // The body runs before this function suspends, so the waiter is in place before the
        // pump can deliver `opened`.
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.openWaiter = c
            conn.openTimer = Task { [weak self] in
                do {
                    try await clock.sleep(ms: timeoutMs, tag: .openTimeout)
                } catch {
                    return
                }
                await self?.openTimedOut(connId, timeoutMs)
            }
        }
    }

    func openTimedOut(_ connId: Int, _ timeoutMs: Int) {
        guard let conn = conns[connId], !conn.done, let waiter = conn.openWaiter else { return }
        conn.openWaiter = nil
        conn.openTimer = nil
        closeConn(conn)
        waiter.resume(throwing: PurpleumeError(.timeout, "the server did not accept the connection within \(timeoutMs) ms"))
    }

    func transportEvent(_ connId: Int, _ event: TransportEvent) {
        guard let conn = conns[connId], !conn.done else { return }
        switch event {
        case .opened:
            conn.opened = true
            conn.lastReceivedAt = scheduler.nowMs()
            conn.openTimer?.cancel()
            conn.openTimer = nil
            if let waiter = conn.openWaiter {
                conn.openWaiter = nil
                waiter.resume()
            }
        case .text(let text):
            handleFrame(conn, text)
        case .closed(let code, let reason):
            finishConn(conn, CloseInfo(code: code == 0 ? 1006 : code, reason: reason), notify: true)
        }
    }

    /// Send a message. Returns the id it was given (ids increase per connection).
    @discardableResult
    func send<M: ClientMessage>(_ conn: SignalConn, _ message: M) -> Int {
        let id = conn.nextId
        conn.nextId += 1
        guard conn.isOpen else { return id }
        var numbered = message
        numbered.id = id
        if let text = WireEncoding.encode(numbered) {
            conn.transport.send(text: text)
        } else {
            log.debug("could not encode \(message.type)")
        }
        return id
    }

    /// Send a message and wait for the server message that carries its id in `replyTo`
    /// (`joined`, `answer`, or an `error`). Throws `SignalClosedError` when the connection ends
    /// first, or a `timeout` error.
    func request<M: ClientMessage>(_ conn: SignalConn, _ message: M, timeoutMs: Int) async throws -> ServerMessage {
        guard conn.isOpen else {
            throw SignalClosedError(info: conn.closeInfo ?? CloseInfo(code: 1006, reason: "not open", local: true))
        }
        let connId = conn.id
        let clock = self.scheduler
        let type = message.type
        let id = send(conn, message)
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<ServerMessage, Error>) in
            let timer = Task { [weak self] in
                do {
                    try await clock.sleep(ms: timeoutMs, tag: .requestTimeout)
                } catch {
                    return
                }
                await self?.requestTimedOut(connId, id, type, timeoutMs)
            }
            conn.pending[id] = SignalConn.Pending(continuation: c, timer: timer)
        }
    }

    func requestTimedOut(_ connId: Int, _ id: Int, _ type: String, _ timeoutMs: Int) {
        guard let conn = conns[connId], let pending = conn.pending.removeValue(forKey: id) else { return }
        pending.continuation.resume(throwing: PurpleumeError(.timeout, "no reply to \(type) within \(timeoutMs) ms"))
    }

    /// Send `ping` every `intervalMs` and give up on the socket when nothing at all arrived for
    /// twice that long (protocol section 5.1).
    func startKeepalive(_ conn: SignalConn, intervalMs: Int) {
        conn.keepalive?.cancel()
        conn.keepalive = nil
        guard intervalMs > 0 else { return }
        conn.lastReceivedAt = scheduler.nowMs()
        let connId = conn.id
        let clock = self.scheduler
        conn.keepalive = Task { [weak self] in
            while true {
                do {
                    try await clock.sleep(ms: intervalMs, tag: .keepalive)
                } catch {
                    return
                }
                guard let engine = self else { return }
                let alive = await engine.keepaliveTick(connId, intervalMs)
                if !alive { return }
            }
        }
    }

    func keepaliveTick(_ connId: Int, _ intervalMs: Int) -> Bool {
        guard let conn = conns[connId], !conn.done else { return false }
        if scheduler.nowMs() - conn.lastReceivedAt >= Double(2 * intervalMs) {
            log.warn("signaling connection is silent, reconnecting")
            dropConn(conn)
            return false
        }
        send(conn, PingRequest(ts: scheduler.nowMs()))
        return true
    }

    /// Resolve with the close details once the connection has ended, or `nil` after `ms`.
    func waitClosed(_ conn: SignalConn, ms: Int) async -> CloseInfo? {
        if let info = conn.closeInfo { return info }
        let connId = conn.id
        let clock = self.scheduler
        let waiterId = conn.nextWaiterId
        conn.nextWaiterId += 1
        return await withCheckedContinuation { (c: CheckedContinuation<CloseInfo?, Never>) in
            let timer = Task { [weak self] in
                do {
                    try await clock.sleep(ms: ms, tag: .closeWait)
                } catch {
                    return
                }
                await self?.closeWaitTimedOut(connId, waiterId)
            }
            conn.closeWaiters[waiterId] = SignalConn.CloseWaiter(continuation: c, timer: timer)
        }
    }

    func closeWaitTimedOut(_ connId: Int, _ waiterId: Int) {
        guard let conn = conns[connId], let waiter = conn.closeWaiters.removeValue(forKey: waiterId) else { return }
        waiter.continuation.resume(returning: nil)
    }

    /// Close on purpose. `handleSignalClose` is not called; pending requests fail.
    func closeConn(_ conn: SignalConn, code: Int = 1000) {
        finishConn(conn, CloseInfo(code: 1006, reason: "closed by client", local: true), notify: false)
        conn.transport.close(code: code)
    }

    /// Close and give the session up. `leave` goes out even while `joined` is still on its way:
    /// the server handles messages in order, and without it would hold the session for the
    /// resume window, visible to the others.
    func leaveConn(_ conn: SignalConn) {
        // `join` must be the first message; before it there is no session to leave.
        if conn.isOpen && conn.nextId > 1 { send(conn, LeaveRequest()) }
        closeConn(conn)
    }

    /// Treat the connection as dead (it may still look open) and report it as a close.
    func dropConn(_ conn: SignalConn) {
        let wasDone = conn.done
        finishConn(conn, CloseInfo(code: 1006, reason: "no response", local: true), notify: true)
        if !wasDone { conn.transport.close(code: 1000) }
    }

    func handleFrame(_ conn: SignalConn, _ text: String) {
        guard !conn.done else { return }
        guard let message = ServerMessage.parse(text) else {
            log.debug("ignored a frame that is not a JSON message")
            return
        }
        conn.lastReceivedAt = scheduler.nowMs()

        if message.type == "pong" {
            if let ts = message.decode(PongMessage.self)?.ts {
                conn.rttMs = max(0, scheduler.nowMs() - ts)
            }
            return
        }
        if message.type == "error", let e = message.decode(ErrorMessage.self), e.fatal == true {
            conn.fatalError = e
        }
        if message.type == "kicked", let k = message.decode(KickedMessage.self) {
            conn.kicked = k
        }
        if let replyTo = message.replyTo, let pending = conn.pending.removeValue(forKey: replyTo) {
            pending.timer.cancel()
            pending.continuation.resume(returning: message)
            return
        }
        if conn.adopted {
            handleMessage(conn, message)
        } else {
            conn.backlog.append(message)
        }
    }

    func finishConn(_ conn: SignalConn, _ base: CloseInfo, notify: Bool) {
        guard !conn.done else { return }
        conn.done = true
        conn.keepalive?.cancel()
        conn.keepalive = nil
        var info = base
        info.fatalError = conn.fatalError
        info.kicked = conn.kicked
        conn.closeInfo = info
        conns[conn.id] = nil
        conn.pump?.cancel()
        conn.pump = nil

        let closed = SignalClosedError(info: info)
        conn.openTimer?.cancel()
        conn.openTimer = nil
        if let waiter = conn.openWaiter {
            conn.openWaiter = nil
            waiter.resume(throwing: closed)
        }
        let pending = conn.pending
        conn.pending = [:]
        for (_, p) in pending {
            p.timer.cancel()
            p.continuation.resume(throwing: closed)
        }
        let waiters = conn.closeWaiters
        conn.closeWaiters = [:]
        for (_, w) in waiters {
            w.timer.cancel()
            w.continuation.resume(returning: info)
        }
        if notify { handleSignalClose(conn, info) }
    }
}

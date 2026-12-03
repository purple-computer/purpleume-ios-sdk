import Foundation

/// Serialises offers. The protocol allows one outstanding offer, and every offer carries the
/// complete desired state, so any number of changes made while an offer is in flight collapse
/// into exactly one follow-up offer.
///
/// This is a plain state machine with no asynchrony of its own: the owner calls `begin()` to
/// learn whether a cycle may start, performs the offer/answer exchange, and reports the outcome
/// with `finish`. Waiters are identified by integer tickets so the owner can map them to
/// continuations.
public struct NegotiationQueue: Sendable {
    /// One offer/answer exchange.
    public struct Cycle: Equatable, Sendable {
        /// Identifies the connection generation the cycle belongs to.
        public let epoch: Int
        /// Whether the offer must restart ICE.
        public let iceRestart: Bool
    }

    /// Tickets to settle after `finish`, `stop`.
    public struct Settled: Equatable, Sendable {
        public var tickets: [Int] = []
    }

    private var dirty = false
    private var iceRestart = false
    public private(set) var running = false
    public private(set) var stopped = false
    private var waiters: [Int] = []
    // Requests the running cycle is serving, and whether it restarts ICE.
    private var current: [Int] = []
    private var currentIceRestart = false
    // Bumped whenever the connection under a running cycle goes away; that cycle's outcome is
    // then ignored.
    private var epoch = 0
    private var nextTicket = 1

    public init() {}

    /// True when an offer has been asked for and not yet started.
    public var hasWork: Bool { dirty && !stopped }

    /// Ask for an offer that reflects the state as of now. Fire and forget.
    public mutating func request(iceRestart: Bool = false) {
        guard !stopped else { return }
        dirty = true
        if iceRestart { self.iceRestart = true }
    }

    /// Ask for an offer and get a ticket that is settled when such an offer has been answered.
    /// A connection drop in between does not settle it: the request is carried over to the
    /// next connection. Returns `nil` when the queue was stopped.
    public mutating func requestTicket(iceRestart: Bool = false) -> Int? {
        guard !stopped else { return nil }
        request(iceRestart: iceRestart)
        let ticket = nextTicket
        nextTicket += 1
        waiters.append(ticket)
        return ticket
    }

    /// Start a cycle if there is work, nothing is running and `ready` is true.
    public mutating func begin(ready: Bool) -> Cycle? {
        guard !running, dirty, !stopped, ready else { return nil }
        running = true
        dirty = false
        let restart = iceRestart
        iceRestart = false
        current = waiters
        currentIceRestart = restart
        waiters = []
        return Cycle(epoch: epoch, iceRestart: restart)
    }

    /// Report the end of a cycle. Returns the tickets it served, or `nil` when the cycle was
    /// abandoned by `reset()` or `stop()` in the meantime (its tickets were already dealt with).
    public mutating func finish(_ cycle: Cycle) -> Settled? {
        guard cycle.epoch == epoch, running else { return nil }
        running = false
        let batch = current
        current = []
        currentIceRestart = false
        return Settled(tickets: batch)
    }

    /// The connection under the current cycle is gone. Abandon the cycle and keep what was
    /// asked for; call `begin` again once reconnected.
    public mutating func reset() {
        epoch += 1
        running = false
        waiters = current + waiters
        current = []
        if currentIceRestart { iceRestart = true }
        currentIceRestart = false
        if !waiters.isEmpty { dirty = true }
    }

    /// The room ended: every ticket, now and later, is to be rejected.
    public mutating func stop() -> Settled {
        stopped = true
        epoch += 1
        running = false
        let all = current + waiters
        current = []
        waiters = []
        return Settled(tickets: all)
    }
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a signaling transport reports, in order.
public enum TransportEvent: Sendable, Equatable {
    /// The WebSocket handshake completed.
    case opened
    /// One text frame.
    case text(String)
    /// The connection ended. `code` is the WebSocket close code, `1006` when there was none.
    /// Always the last event.
    case closed(code: Int, reason: String)
}

/// One WebSocket connection. An instance is used for exactly one connection.
///
/// The signaling layer sits on this protocol so that tests can script a server.
public protocol SignalingTransport: AnyObject, Sendable {
    /// Start connecting to `url` and return the stream of events. Called once.
    /// The URL never carries the token (protocol section 1).
    func start(url: URL) -> AsyncStream<TransportEvent>
    /// Send one text frame. Errors surface as a `closed` event.
    func send(text: String)
    /// Close the connection with a WebSocket close code. Safe to call more than once.
    func close(code: Int)
}

/// `SignalingTransport` over `URLSessionWebSocketTask`.
public final class URLSessionWebSocketTransport: NSObject, SignalingTransport, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var continuation: AsyncStream<TransportEvent>.Continuation?
    private var finished = false
    /// Frames handed to the task that it has not written yet.
    private var unsent = 0
    /// Set by `close`: the code to close the socket with once everything has been written.
    private var closingCode: URLSessionWebSocketTask.CloseCode?

    /// How long `close` waits for frames that cannot be written, and then for the close itself.
    private static let closeGrace: TimeInterval = 2

    public override init() {
        super.init()
    }

    public func start(url: URL) -> AsyncStream<TransportEvent> {
        let (stream, continuation) = makeStream()
        let config = URLSessionConfiguration.ephemeral
        #if canImport(Darwin)
        // Fail fast instead of waiting for a network; reconnection is the engine's job.
        // (Get-only in swift-corelibs-foundation, which the Linux check of this target uses.)
        config.waitsForConnectivity = false
        #endif
        // The delegate queue is serial, so events are yielded in order.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        let task = session.webSocketTask(with: url)
        // The limit of what the server sends (what the client sends is limited by limits.maxMessageBytes).
        task.maximumMessageSize = 1 << 20
        lock.lock()
        self.session = session
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
        receiveNext(task)
        return stream
    }

    private func makeStream() -> (AsyncStream<TransportEvent>, AsyncStream<TransportEvent>.Continuation) {
        var captured: AsyncStream<TransportEvent>.Continuation!
        let stream = AsyncStream<TransportEvent>(bufferingPolicy: .unbounded) { captured = $0 }
        return (stream, captured)
    }

    public func send(text: String) {
        lock.lock()
        let task = closingCode == nil ? self.task : nil
        if task != nil { unsent += 1 }
        lock.unlock()
        task?.send(.string(text)) { [weak self] error in
            guard let self = self else { return }
            self.lock.lock()
            self.unsent -= 1
            let drained = self.unsent == 0 && self.closingCode != nil
            self.lock.unlock()
            if error != nil { self.finish(code: 1006, reason: "send failed") }
            if drained { self.closeSocket() }
        }
    }

    public func close(code: Int) {
        lock.lock()
        if finished || closingCode != nil {
            lock.unlock()
            return
        }
        closingCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        finished = true
        let drained = unsent == 0
        let c = continuation
        continuation = nil
        lock.unlock()
        // For the caller the connection ends here. The socket is closed once what was sent before
        // (a `leave`) has been written: cancelling the task discards frames it still holds.
        c?.yield(.closed(code: 1006, reason: "closed by client"))
        c?.finish()
        if drained {
            closeSocket()
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.closeGrace) { self.closeSocket() }
        }
    }

    /// Send the close frame and let go of the session. Only the first call has an effect.
    private func closeSocket() {
        lock.lock()
        let session = self.session
        let task = self.task
        let code = closingCode ?? .normalClosure
        self.session = nil
        lock.unlock()
        guard let session = session else { return }
        task?.cancel(with: code, reason: nil)
        // Invalidating breaks the session -> delegate retain cycle; not at once, so that the close
        // frame goes out.
        session.finishTasksAndInvalidate()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.closeGrace) { session.invalidateAndCancel() }
    }

    private func receiveNext(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.yield(.text(text))
                case .data:
                    // Binary frames are not part of the protocol; ignore.
                    break
                @unknown default:
                    break
                }
                self.receiveNext(task)
            case .failure:
                // The close delegate callback usually arrives first and carries the code.
                // Give it a moment before reporting an abnormal closure.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.finish(code: self?.closeCodeOfTask() ?? 1006, reason: "connection lost")
                }
            }
        }
    }

    private func closeCodeOfTask() -> Int {
        lock.lock()
        let task = self.task
        lock.unlock()
        guard let task = task else { return 1006 }
        let raw = task.closeCode.rawValue
        // `.invalid` (0) means no close frame was received.
        return raw == 0 ? 1006 : raw
    }

    private func yield(_ event: TransportEvent) {
        lock.lock()
        let c = finished ? nil : continuation
        lock.unlock()
        c?.yield(event)
    }

    private func finish(code: Int, reason: String) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let c = continuation
        let session = self.session
        continuation = nil
        self.session = nil
        lock.unlock()
        c?.yield(.closed(code: code, reason: reason))
        c?.finish()
        // Breaks the session -> delegate retain cycle.
        session?.invalidateAndCancel()
    }

    // MARK: URLSessionWebSocketDelegate

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol negotiated: String?) {
        yield(.opened)
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let raw = closeCode.rawValue
        finish(code: raw == 0 ? 1006 : raw, reason: text)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // A failed handshake (DNS, TLS, HTTP 4xx/5xx on upgrade) ends here without a close frame.
        finish(code: closeCodeOfTask(), reason: error == nil ? "completed" : "connection failed")
    }
}

#if canImport(Network)
import Foundation
import Network
import XCTest
@testable import PurpleumeCore

/// `URLSessionWebSocketTransport` against a real WebSocket server on this machine.
final class TransportTests: XCTestCase {
    /// `leave` is sent right before the close (`disconnect()`, an aborted connect). If it does not
    /// reach the server, the session is held for the resume window and the others see a ghost.
    func testDeliversWhatWasSentBeforeClose() async throws {
        let server = try WebSocketServer()
        defer { server.stop() }
        let url = try await server.start()
        for round in 0..<30 {
            let transport = URLSessionWebSocketTransport()
            var events = transport.start(url: url).makeAsyncIterator()
            let opened = await events.next()
            XCTAssertEqual(opened, .opened, "round \(round)")
            transport.send(text: "join \(round)")
            transport.send(text: "leave \(round)")
            transport.close(code: 1000)
            // The stream ends at once, whatever the socket still has to do.
            let closed = await events.next()
            XCTAssertEqual(closed, .closed(code: 1006, reason: "closed by client"), "round \(round)")
            let end = await events.next()
            XCTAssertNil(end, "round \(round)")
            await waitUntil("round \(round) at the server", timeout: 5) {
                server.received.suffix(2) == ["join \(round)", "leave \(round)"]
            }
        }
        await waitUntil("every socket to be closed", timeout: 5) { server.openConnections == 0 }
    }

    /// The URLSession keeps its delegate alive until it is invalidated.
    func testIsReleasedAfterClose() async throws {
        let server = try WebSocketServer()
        defer { server.stop() }
        let url = try await server.start()
        weak var released: URLSessionWebSocketTransport?
        do {
            let transport = URLSessionWebSocketTransport()
            released = transport
            var events = transport.start(url: url).makeAsyncIterator()
            _ = await events.next()
            transport.send(text: "leave")
            transport.close(code: 1000)
            transport.close(code: 1000)
        }
        await waitUntil("the transport to be released", timeout: 10) { released == nil }
    }
}

/// Records the text frames it receives.
private final class WebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.websocket.server")
    private let lock = NSLock()
    private var frames: [String] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        listener = try NWListener(using: parameters, on: .any)
    }

    var received: [String] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    var openConnections: Int {
        lock.lock()
        defer { lock.unlock() }
        return connections.count
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { c in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    c.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    c.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "ws://127.0.0.1:\(port)/rtc?v=1")!
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.start(queue: queue)
        receive(connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self = self else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            // The last frame can come together with the error of the connection going away (under load,
            // the frame and the reset are read at once): keep it before looking at the error.
            if metadata?.opcode == .text, let data = data, let text = String(data: data, encoding: .utf8) {
                self.lock.lock()
                self.frames.append(text)
                self.lock.unlock()
            }
            if error != nil || metadata == nil || metadata?.opcode == .close {
                connection.cancel()
                self.lock.lock()
                self.connections[ObjectIdentifier(connection)] = nil
                self.lock.unlock()
                return
            }
            self.receive(connection)
        }
    }
}
#endif

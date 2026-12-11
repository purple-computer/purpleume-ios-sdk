#if os(iOS)
import Combine
import Foundation
import Network
import PurpleumeCore
import UIKit

/// Call audio routing. Obtained from `Room.audio`.
///
/// The SDK configures `AVAudioSession` for `playAndRecord` when the room connects (unless
/// `ConnectOptions.audio.manageSession` is false) and follows route changes: plugging in a
/// headset or connecting a Bluetooth device moves the audio there without any call.
///
/// With several rooms connected at once, the first one configures the session (with its own
/// `AudioOptions`) and the session is deactivated only when the last one disconnects.
@MainActor
public final class AudioSessionController: ObservableObject {
    /// Where call audio is playing right now.
    @Published public private(set) var route: AudioRoute = .receiver

    let adapter = AudioSessionAdapter()
    private let options: AudioOptions
    private var active = false

    init(options: AudioOptions) {
        self.options = options
        route = adapter.currentRoute
    }

    /// Outputs the user can switch to right now. `.bluetooth` is listed only while a Bluetooth
    /// headset is connected.
    public var availableOutputs: [AudioOutput] {
        adapter.availableOutputs
    }

    /// Move call audio to another output.
    ///
    /// - Throws: `PurpleumeError` `deviceNotFound` when no Bluetooth headset is connected,
    ///   `deviceInUse` when the system refuses the change.
    public func setOutput(_ output: AudioOutput) throws {
        try adapter.setOutput(output)
        route = adapter.currentRoute
    }

    /// Configure and activate the session, and start following route changes and interruptions.
    func activate(onEvent: @escaping @MainActor (RoomEvent) -> Void) {
        adapter.setHandlers(
            route: { [weak self] route in
                Task { @MainActor in
                    self?.route = route
                    onEvent(.audioRouteChanged(route))
                }
            },
            interruption: { began in
                Task { @MainActor in onEvent(.audioInterruption(began: began)) }
            })
        guard options.manageSession else {
            adapter.followApplicationSession()
            return
        }
        guard !active else { return }
        // One audio session for the process, shared by every room: the first room
        // configures and activates it, the others use it as it is.
        guard AudioSessionUsers.shared.acquire() else {
            active = true
            return
        }
        do {
            try adapter.configure(
                videoChat: options.mode == .videoChat,
                defaultToSpeaker: options.defaultToSpeaker,
                allowBluetooth: options.allowBluetooth)
            active = true
            route = adapter.currentRoute
        } catch {
            // The call can still work on the session the app (or a previous call) left in place.
            _ = AudioSessionUsers.shared.release()
        }
    }

    /// Before the microphone starts: with `manageSession: false`, take the application's session
    /// as it is now (it may have changed since the room connected).
    func prepareMicrophone() {
        if !options.manageSession { adapter.followApplicationSession() }
    }

    func deactivate() {
        adapter.stopObserving()
        guard options.manageSession, active else { return }
        active = false
        // Only the last room deactivates it, so that leaving one room does not silence another.
        if AudioSessionUsers.shared.release() { adapter.deactivate() }
    }
}

/// Watches the network path and reports when media needs new candidates: Wi-Fi to cellular and
/// back, a new interface, or connectivity returning.
final class NetworkMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.purpleume.rtc.network")
    private var last: String?
    private var onChange: (@Sendable () -> Void)?

    func start(onChange: @escaping @Sendable () -> Void) {
        queue.async { self.onChange = onChange }
        monitor.pathUpdateHandler = { [weak self] path in
            // Delivered on `queue`, which also guards `last`.
            self?.handle(path)
        }
        monitor.start(queue: queue)
    }

    private func handle(_ path: NWPath) {
        var parts: [String] = [path.status == .satisfied ? "up" : "down"]
        if path.usesInterfaceType(.wifi) { parts.append("wifi") }
        if path.usesInterfaceType(.cellular) { parts.append("cellular") }
        if path.usesInterfaceType(.wiredEthernet) { parts.append("wired") }
        let signature = parts.joined(separator: "+")
        let previous = last
        last = signature
        // The first update only establishes the baseline. A path that went down needs no ICE
        // restart yet: one is requested when a usable path is back.
        guard let previous = previous, previous != signature, path.status == .satisfied else { return }
        onChange?()
    }

    func stop() {
        monitor.cancel()
        queue.async { self.onChange = nil }
    }
}

enum Device {
    /// Diagnostics for `join.client.platform`, e.g. `"ios/17.4"`.
    @MainActor
    static var platform: String {
        "ios/" + UIDevice.current.systemVersion
    }

    /// Size of the main screen in pixels.
    @MainActor
    static var screenPixelSize: (width: Int, height: Int) {
        let bounds = UIScreen.main.nativeBounds
        let landscape = UIScreen.main.bounds.width > UIScreen.main.bounds.height
        let w = Int(bounds.width)
        let h = Int(bounds.height)
        // nativeBounds is always portrait-up.
        return landscape ? (max(w, h), min(w, h)) : (min(w, h), max(w, h))
    }

    /// True when Info.plist declares the `audio` background mode.
    static var hasAudioBackgroundMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("audio")
    }
}
#endif

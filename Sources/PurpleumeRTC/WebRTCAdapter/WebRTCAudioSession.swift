#if os(iOS)
import AVFoundation
import Foundation
import PurpleumeCore
import WebRTC

/// Where call audio is playing.
public enum AudioRoute: Equatable, Sendable {
    /// The built-in loudspeaker.
    case speaker
    /// The earpiece.
    case receiver
    /// Wired headphones or a wired headset.
    case headphones
    /// A Bluetooth headset or speaker (HFP, A2DP or LE).
    case bluetooth
    /// Anything else (CarPlay, AirPlay, USB, ...), with the system's port type.
    case other(String)
}

/// Where the application wants call audio to play.
public enum AudioOutput: Sendable {
    /// Let the system choose: a connected headset first, else the mode's default.
    case automatic
    /// Force the built-in loudspeaker.
    case speaker
    /// The earpiece (or a connected headset, which the system always prefers over the earpiece).
    case receiver
    /// A connected Bluetooth headset. Fails with `deviceNotFound` when none is connected.
    case bluetooth
}

/// Configures `AVAudioSession` through WebRTC's `RTCAudioSession`, which serialises access with
/// its own audio device module.
final class AudioSessionAdapter: NSObject, RTCAudioSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var onRouteChange: (@Sendable (AudioRoute) -> Void)?
    private var onInterruption: (@Sendable (Bool) -> Void)?
    private var observing = false
    /// What `configure` was asked for; `nil` while the application manages the session itself.
    private var base: (videoChat: Bool, defaultToSpeaker: Bool, allowBluetooth: Bool)?

    /// `route` is called with the new route; `interruption` with true when one begins and false when it ends.
    func setHandlers(route: @escaping @Sendable (AudioRoute) -> Void, interruption: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        onRouteChange = route
        onInterruption = interruption
        let start = !observing
        observing = true
        lock.unlock()
        // [RTCAudioSession.h] + sharedInstance ; - addDelegate:
        if start { RTCAudioSession.sharedInstance().add(self) }
    }

    func stopObserving() {
        lock.lock()
        let stop = observing
        observing = false
        onRouteChange = nil
        onInterruption = nil
        lock.unlock()
        // [RTCAudioSession.h] - removeDelegate:
        if stop { RTCAudioSession.sharedInstance().remove(self) }
    }

    /// `playAndRecord` with the given mode, activated.
    func configure(videoChat: Bool, defaultToSpeaker: Bool, allowBluetooth: Bool) throws {
        lock.lock()
        base = (videoChat, defaultToSpeaker, allowBluetooth)
        lock.unlock()
        let config = AudioSessionAdapter.configuration(videoChat: videoChat, defaultToSpeaker: defaultToSpeaker, allowBluetooth: allowBluetooth)

        let session = RTCAudioSession.sharedInstance()
        // [RTCAudioSession.h] - lockForConfiguration / - unlockForConfiguration
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do {
            // [RTCAudioSession.h] (Configuration) - (BOOL)setConfiguration:active:error:
            try session.setConfiguration(config, active: true)
        } catch {
            throw PurpleumeError(.deviceInUse, "the audio session could not be activated", cause: error)
        }
    }

    /// `playAndRecord` with the given mode and default route, installed as the configuration the
    /// audio device module applies whenever it (re)starts audio.
    private static func configuration(videoChat: Bool, defaultToSpeaker: Bool, allowBluetooth: Bool) -> RTCAudioSessionConfiguration {
        var options: AVAudioSession.CategoryOptions = []
        if allowBluetooth {
            options.insert(.allowBluetooth)
            options.insert(.allowBluetoothA2DP)
        }
        if defaultToSpeaker { options.insert(.defaultToSpeaker) }

        // [RTCAudioSessionConfiguration.h] + webRTCConfiguration ; category / categoryOptions / mode
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.categoryOptions = options
        config.mode = (videoChat ? AVAudioSession.Mode.videoChat : AVAudioSession.Mode.voiceChat).rawValue
        // [RTCAudioSessionConfiguration.h] + setWebRTCConfiguration:
        RTCAudioSessionConfiguration.setWebRTC(config)
        return config
    }

    /// For `manageSession: false`. WebRTC's audio unit applies `RTCAudioSessionConfiguration.webRTC()`
    /// whenever it starts recording or playout, which would put back WebRTC's own options and mode
    /// over the application's. Make that configuration the application's current one, so starting
    /// audio changes nothing. Only for `playAndRecord`, the one category the audio unit records in:
    /// with any other category WebRTC still switches to `playAndRecord`, as it must to record.
    func followApplicationSession() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        // [RTCAudioSession.h] session ; the AVAudioSession the application configured.
        let current = session.session
        guard current.category == .playAndRecord else { return }
        // [RTCAudioSessionConfiguration.h] + webRTCConfiguration / + setWebRTCConfiguration:
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = current.category.rawValue
        config.categoryOptions = current.categoryOptions
        config.mode = current.mode.rawValue
        RTCAudioSessionConfiguration.setWebRTC(config)
    }

    func deactivate() {
        lock.lock()
        base = nil
        lock.unlock()
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        // [RTCAudioSession.h] - (BOOL)setActive:error:
        try? session.setActive(false)
    }

    func setOutput(_ output: AudioOutput) throws {
        lock.lock()
        let base = self.base
        lock.unlock()
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do {
            // The earpiece is not something an override can select: clearing the override returns
            // to the default route of the category, and that is the loudspeaker with
            // `defaultToSpeaker` and in mode `videoChat`. So when the SDK manages the session,
            // the earpiece is asked for with a configuration whose default route it is
            // (`voiceChat`, no `defaultToSpeaker`), and the other outputs restore the configured one.
            if let base = base {
                let receiver: Bool
                if case .receiver = output { receiver = true } else { receiver = false }
                let config = AudioSessionAdapter.configuration(
                    videoChat: receiver ? false : base.videoChat,
                    defaultToSpeaker: receiver ? false : base.defaultToSpeaker,
                    allowBluetooth: base.allowBluetooth)
                // [RTCAudioSession.h] (Configuration) - (BOOL)setConfiguration:error:
                try session.setConfiguration(config)
            }
            switch output {
            case .speaker:
                // [RTCAudioSession.h] - (BOOL)overrideOutputAudioPort:error:
                try session.overrideOutputAudioPort(.speaker)
            case .receiver, .automatic:
                try session.overrideOutputAudioPort(.none)
                // [RTCAudioSession.h] - (BOOL)setPreferredInput:error: ; `session` is the AVAudioSession.
                // Clearing the preferred input hands the choice back to the system.
                try session.session.setPreferredInput(nil)
            case .bluetooth:
                let inputs = session.session.availableInputs ?? []
                let bluetooth: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothLE, .bluetoothA2DP]
                guard let port = inputs.first(where: { bluetooth.contains($0.portType) }) else {
                    throw PurpleumeError(.deviceNotFound, "no Bluetooth headset is connected")
                }
                try session.overrideOutputAudioPort(.none)
                try session.setPreferredInput(port)
            }
        } catch let e as PurpleumeError {
            throw e
        } catch {
            throw PurpleumeError(.deviceInUse, "the audio route could not be changed", cause: error)
        }
    }

    var currentRoute: AudioRoute {
        // [RTCAudioSession.h] @property(readonly) AVAudioSession *session
        AudioSessionAdapter.route(of: RTCAudioSession.sharedInstance().session.currentRoute)
    }

    /// Outputs the user could switch to right now.
    var availableOutputs: [AudioOutput] {
        var outputs: [AudioOutput] = [.speaker, .receiver]
        let inputs = RTCAudioSession.sharedInstance().session.availableInputs ?? []
        let bluetooth: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothLE, .bluetoothA2DP]
        if inputs.contains(where: { bluetooth.contains($0.portType) }) { outputs.append(.bluetooth) }
        return outputs
    }

    static func route(of description: AVAudioSessionRouteDescription) -> AudioRoute {
        guard let output = description.outputs.first else { return .other("none") }
        switch output.portType {
        case .builtInSpeaker: return .speaker
        case .builtInReceiver: return .receiver
        case .headphones, .headsetMic: return .headphones
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: return .bluetooth
        default: return .other(output.portType.rawValue)
        }
    }

    private func handlers() -> ((@Sendable (AudioRoute) -> Void)?, (@Sendable (Bool) -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        return (onRouteChange, onInterruption)
    }

    // MARK: RTCAudioSessionDelegate [RTCAudioSession.h] (all methods are optional)

    /// -audioSessionDidBeginInterruption:
    func audioSessionDidBeginInterruption(_ session: RTCAudioSession) {
        handlers().1?(true)
    }

    /// -audioSessionDidEndInterruption:shouldResumeSession:
    func audioSessionDidEndInterruption(_ session: RTCAudioSession, shouldResumeSession: Bool) {
        // RTCAudioSession reactivates the session itself when it should resume.
        handlers().1?(false)
    }

    /// -audioSessionDidChangeRoute:reason:previousRoute:
    func audioSessionDidChangeRoute(
        _ session: RTCAudioSession,
        reason: AVAudioSession.RouteChangeReason,
        previousRoute: AVAudioSessionRouteDescription
    ) {
        handlers().0?(currentRoute)
    }

    /// -audioSessionMediaServerReset:
    func audioSessionMediaServerReset(_ session: RTCAudioSession) {
        handlers().0?(currentRoute)
    }
}
#endif

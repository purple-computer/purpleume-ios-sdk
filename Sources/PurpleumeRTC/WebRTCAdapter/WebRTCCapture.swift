#if os(iOS)
import AVFoundation
import CoreMedia
import Foundation
import PurpleumeCore
import ReplayKit
import WebRTC

/// Asks for camera / microphone permission.
enum CaptureAuthorization {
    /// True when access is (now) granted. Prompts when the user has not decided yet.
    static func request(_ mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        default:
            return false
        }
    }
}

/// The camera, feeding an `RTCVideoSource`.
final class CameraCapture: @unchecked Sendable {
    let media: WebRTCLocalMedia
    private let source: RTCVideoSource
    private let capturer: RTCCameraVideoCapturer
    private let lock = NSLock()
    private var _position: AVCaptureDevice.Position = .front
    private var width = 1280
    private var height = 720
    private var fps = 30
    private var running = false

    init() {
        let factory = WebRTCRuntime.factory
        // [RTCPeerConnectionFactory.h] - (RTCVideoSource *)videoSource
        let source = factory.videoSource()
        // [RTCCameraVideoCapturer.h] -initWithDelegate: ; RTCVideoSource is an RTCVideoCapturerDelegate [RTCVideoSource.h]
        let capturer = RTCCameraVideoCapturer(delegate: source)
        // [RTCPeerConnectionFactory.h] -videoTrackWithSource:trackId:
        let track = factory.videoTrack(with: source, trackId: "camera-" + UUID().uuidString)
        self.source = source
        self.capturer = capturer
        // Stopping the publication stops the camera (and turns the indicator off).
        self.media = WebRTCLocalMedia(track: track, onStop: { [capturer] in
            // [RTCCameraVideoCapturer.h] - (void)stopCapture
            capturer.stopCapture()
        })
    }

    var isFront: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _position == .front
    }

    private static func device(_ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        // [RTCCameraVideoCapturer.h] + (NSArray<AVCaptureDevice *> *)captureDevices
        let devices = RTCCameraVideoCapturer.captureDevices()
        return devices.first(where: { $0.position == position }) ?? devices.first
    }

    /// The supported format closest to the requested size, and a frame rate it supports.
    private static func format(for device: AVCaptureDevice, width: Int, height: Int, fps: Int, multiCam: Bool) -> (AVCaptureDevice.Format, Int, Int, Int)? {
        // [RTCCameraVideoCapturer.h] + supportedFormatsForDevice:
        var formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        // On devices that support it, this WebRTC release captures with an
        // AVCaptureMultiCamSession. Such a session only runs formats with isMultiCamSupported;
        // any other format starts without an error and then fails with
        // AVErrorUnsupportedDeviceActiveFormat (-11873): no frames, no camera indicator.
        if multiCam {
            let usable = formats.filter { $0.isMultiCamSupported }
            if !usable.isEmpty { formats = usable }
        }
        var best: (AVCaptureDevice.Format, Int, Int)?
        var bestScore = Int.max
        for format in formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            let score = abs(w - width) + abs(h - height)
            if score < bestScore {
                bestScore = score
                best = (format, w, h)
            }
        }
        guard let chosen = best else { return nil }
        var maxFps = 30.0
        for range in chosen.0.videoSupportedFrameRateRanges { maxFps = max(maxFps, range.maxFrameRate) }
        return (chosen.0, chosen.1, chosen.2, min(fps, Int(maxFps)))
    }

    /// Start capturing. Returns the capture size (landscape, as the sensor delivers it).
    func start(front: Bool, width: Int, height: Int, fps: Int) async throws -> (width: Int, height: Int) {
        let position: AVCaptureDevice.Position = front ? .front : .back
        guard let device = CameraCapture.device(position) else {
            throw PurpleumeError(.deviceNotFound, "this device has no camera (the simulator has none)")
        }
        guard let chosen = CameraCapture.format(
            for: device, width: width, height: height, fps: fps,
            // [RTCCameraVideoCapturer.h] @property(readonly) AVCaptureSession *captureSession
            multiCam: self.capturer.captureSession is AVCaptureMultiCamSession) else {
            throw PurpleumeError(.deviceNotFound, "no camera format matches the request")
        }
        let capturer = self.capturer
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // [RTCCameraVideoCapturer.h] -startCaptureWithDevice:format:fps:completionHandler:
            capturer.startCapture(with: device, format: chosen.0, fps: chosen.3) { error in
                if let error = error {
                    c.resume(throwing: PurpleumeError(.deviceInUse, "the camera could not be started (it may be in use)", cause: error))
                } else {
                    c.resume()
                }
            }
        }
        lock.lock()
        _position = device.position
        self.width = width
        self.height = height
        self.fps = fps
        running = true
        lock.unlock()
        return (chosen.1, chosen.2)
    }

    /// Stop the camera without ending the track (background, or before switching).
    func pause() async {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        guard wasRunning else { return }
        let capturer = self.capturer
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            // [RTCCameraVideoCapturer.h] -stopCaptureWithCompletionHandler:
            capturer.stopCapture { c.resume() }
        }
    }

    /// Start again with the settings of the last `start`.
    func resume() async throws {
        lock.lock()
        let front = _position == .front
        let (w, h, f) = (width, height, fps)
        let alreadyRunning = running
        lock.unlock()
        guard !alreadyRunning else { return }
        _ = try await start(front: front, width: w, height: h, fps: f)
    }

    /// Switch between the front and the back camera. The track, and so the publication, stays.
    func switchPosition() async throws {
        lock.lock()
        let front = _position == .front
        let (w, h, f) = (width, height, fps)
        lock.unlock()
        await pause()
        _ = try await start(front: !front, width: w, height: h, fps: f)
    }
}

/// The microphone as an `RTCAudioTrack`. Capture itself is done by WebRTC's audio device module.
enum MicrophoneCapture {
    static func make(echoCancellation: Bool, noiseSuppression: Bool, autoGainControl: Bool) -> WebRTCLocalMedia {
        func flag(_ on: Bool) -> String { on ? kRTCMediaConstraintsValueTrue : kRTCMediaConstraintsValueFalse }
        // Legacy constraint names understood by the native audio options parser.
        // [RTCMediaConstraints.h] kRTCMediaConstraintsValueTrue / kRTCMediaConstraintsValueFalse
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: [
                "googEchoCancellation": flag(echoCancellation),
                "googNoiseSuppression": flag(noiseSuppression),
                "googAutoGainControl": flag(autoGainControl),
            ])
        let factory = WebRTCRuntime.factory
        // [RTCPeerConnectionFactory.h] -audioSourceWithConstraints: ; -audioTrackWithSource:trackId:
        let source = factory.audioSource(with: constraints)
        let track = factory.audioTrack(with: source, trackId: "microphone-" + UUID().uuidString)
        // Nothing to stop: when no audio track is sent, the audio unit stops recording.
        return WebRTCLocalMedia(track: track, onStop: { [track] in track.isEnabled = false })
    }
}

/// In-app screen capture with ReplayKit, feeding an `RTCVideoSource`.
///
/// `RPScreenRecorder.startCapture` records this app's own screens only, and only while the app
/// is in the foreground. Sharing the whole device needs a Broadcast Upload Extension, which is
/// not part of this version.
final class ScreenCapture: @unchecked Sendable {
    let media: WebRTCLocalMedia
    private let source: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private let lock = NSLock()
    private var minIntervalNs: Int64 = 0
    private var lastTimestampNs: Int64 = 0
    private var started = false
    private var stopping = false
    private var ended = false
    private var sawRecording = false
    private var watch: NSKeyValueObservation?
    private var _onEnded: (@Sendable () -> Void)?

    /// Called once when the capture stops without the SDK stopping it (O3 MB18).
    var onEnded: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onEnded }
        set { lock.lock(); _onEnded = newValue; lock.unlock() }
    }

    /// True once the capture stopped without the SDK stopping it.
    var hasEnded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }

    init() {
        let factory = WebRTCRuntime.factory
        // [RTCPeerConnectionFactory.h] -videoSourceForScreenCast: (favours resolution over frame rate)
        let source = factory.videoSource(forScreenCast: true)
        // [RTCVideoCapturer.h] -initWithDelegate:
        self.capturer = RTCVideoCapturer(delegate: source)
        self.source = source
        let track = factory.videoTrack(with: source, trackId: "screen-" + UUID().uuidString)
        var stop: (() -> Void)?
        self.media = WebRTCLocalMedia(track: track, onStop: { stop?() })
        stop = { [weak self] in
            self?.markStopping()
            // RPScreenRecorder: -stopCaptureWithHandler:
            RPScreenRecorder.shared().stopCapture(handler: { _ in })
        }
    }

    deinit {
        watch?.invalidate()
    }

    private func markStopping() {
        lock.lock()
        stopping = true
        let w = watch
        watch = nil
        lock.unlock()
        w?.invalidate()
    }

    private func markStarted() {
        lock.lock()
        started = true
        lock.unlock()
    }

    private func keep(_ w: NSKeyValueObservation) {
        lock.lock()
        let drop = stopping
        if !drop { watch = w }
        lock.unlock()
        if drop { w.invalidate() }
    }

    private func recordingChanged(_ recording: Bool) {
        lock.lock()
        let wasRecording = sawRecording
        if recording { sawRecording = true }
        lock.unlock()
        if wasRecording && !recording { stoppedOutside() }
    }

    /// The capture stopped (an error in the sample handler, `isRecording` turning false) while
    /// the SDK did not ask for it.
    private func stoppedOutside() {
        lock.lock()
        guard started, !stopping, !ended else {
            lock.unlock()
            return
        }
        ended = true
        let handler = _onEnded
        let w = watch
        watch = nil
        lock.unlock()
        w?.invalidate()
        handler?()
    }

    /// Start capturing. Shows the system permission prompt. Returns the frame size sent.
    func start(fps: Int, screenWidth: Int, screenHeight: Int) async throws -> (width: Int, height: Int) {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            throw PurpleumeError(.unsupported, "screen capture is not available on this device right now")
        }
        // Scale down so that the long side is at most 1920: full Retina frames are needlessly large.
        var outWidth = screenWidth
        var outHeight = screenHeight
        let longSide = max(screenWidth, screenHeight)
        if longSide > 1920 {
            outWidth = screenWidth * 1920 / longSide
            outHeight = screenHeight * 1920 / longSide
        }
        // Encoders want even dimensions.
        outWidth -= outWidth % 2
        outHeight -= outHeight % 2
        // [RTCVideoSource.h] -adaptOutputFormatToWidth:height:fps: (int, int, int)
        source.adaptOutputFormat(toWidth: Int32(outWidth), height: Int32(outHeight), fps: Int32(max(1, fps)))
        lock.lock()
        minIntervalNs = Int64(1_000_000_000 / max(1, fps)) * 9 / 10
        lastTimestampNs = 0
        lock.unlock()
        recorder.isMicrophoneEnabled = false

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // RPScreenRecorder: -startCaptureWithHandler:completionHandler:
            recorder.startCapture(handler: { [weak self] sampleBuffer, bufferType, error in
                if error != nil {
                    self?.stoppedOutside()
                    return
                }
                guard bufferType == .video else { return }
                self?.deliver(sampleBuffer)
            }, completionHandler: { error in
                if let error = error {
                    let ns = error as NSError
                    let declined = ns.domain == RPRecordingErrorDomain && ns.code == RPRecordingErrorCode.userDeclined.rawValue
                    c.resume(throwing: PurpleumeError(
                        declined ? .devicePermissionDenied : .deviceInUse,
                        declined ? "screen capture was declined" : "screen capture could not be started",
                        cause: error))
                } else {
                    c.resume()
                }
            })
        }
        markStarted()
        // RPScreenRecorder.isRecording turns false when the user ends the capture from the status
        // bar or Control Center, or the system ends it. Only a change from true to false counts,
        // so that a release where in-app capture does not set the flag never takes a share down.
        let w = recorder.observe(\.isRecording, options: [.initial, .new]) { [weak self] recorder, _ in
            self?.recordingChanged(recorder.isRecording)
        }
        keep(w)
        return (outWidth, outHeight)
    }

    private func deliver(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer), let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let timestampNs = Int64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1_000_000_000)
        lock.lock()
        let tooSoon = lastTimestampNs != 0 && timestampNs - lastTimestampNs < minIntervalNs
        if !tooSoon { lastTimestampNs = timestampNs }
        lock.unlock()
        // ReplayKit delivers up to 60 fps; drop what is above the requested rate.
        if tooSoon { return }
        // [RTCCVPixelBuffer.h] -initWithPixelBuffer:
        let buffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        // [RTCVideoFrame.h] -initWithBuffer:rotation:timeStampNs: ; RTCVideoRotation_0
        let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: timestampNs)
        // [RTCVideoCapturer.h] RTCVideoCapturerDelegate -capturer:didCaptureVideoFrame:
        source.capturer(capturer, didCapture: frame)
    }
}

/// Wraps a track the application created with `PurpleumeWebRTC.peerConnectionFactory`.
enum ExternalTrack {
    static func wrap(_ track: RTCMediaStreamTrack) -> WebRTCLocalMedia {
        WebRTCLocalMedia(track: track, onStop: nil)
    }
}
#endif

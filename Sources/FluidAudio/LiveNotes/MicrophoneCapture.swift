#if os(macOS)
import AVFoundation
import Foundation

/// Handles real-time microphone audio capture for live transcription.
/// macOS-only implementation using AVAudioEngine.
public actor MicrophoneCapture {
    private let logger = AppLogger(category: "MicrophoneCapture")

    /// Configuration for audio capture
    public struct Config: Sendable {
        /// Target sample rate for output (audio will be resampled if needed)
        public let targetSampleRate: Double

        /// Buffer size in samples
        public let bufferSize: Int

        /// Number of channels (1 = mono, 2 = stereo)
        public let channels: Int

        public static let `default` = Config(
            targetSampleRate: 16000,
            bufferSize: 4096,
            channels: 1
        )

        public init(
            targetSampleRate: Double = 16000,
            bufferSize: Int = 4096,
            channels: Int = 1
        ) {
            self.targetSampleRate = targetSampleRate
            self.bufferSize = bufferSize
            self.channels = channels
        }
    }

    /// Capture state
    public enum State: Sendable {
        case idle
        case starting
        case running
        case stopping
        case stopped
        case error(String)
    }

    private let config: Config
    private var state: State = .idle
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var bufferContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation?

    public init(config: Config = .default) {
        self.config = config
    }

    /// Get current state
    public func getState() -> State {
        return state
    }

    /// Get available audio input devices
    public static func getAvailableInputDevices() -> [AVCaptureDevice] {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .builtInMicrophone, .externalUnknown],
            mediaType: .audio,
            position: .unspecified
        )
        return discoverySession.devices
    }

    /// Get an async stream of audio buffers from the microphone
    public func audioBuffers() -> AsyncStream<AVAudioPCMBuffer> {
        AsyncStream { continuation in
            self.bufferContinuation = continuation

            continuation.onTermination = { @Sendable _ in
                Task { [weak self] in
                    await self?.handleStreamTermination()
                }
            }
        }
    }

    private func handleStreamTermination() {
        bufferContinuation = nil
    }

    /// Start capturing audio from the microphone
    public func start() async throws {
        guard state == .idle || state == .stopped else {
            logger.warning("Cannot start capture - already in state: \(String(describing: state))")
            return
        }

        state = .starting
        logger.info("Starting microphone capture...")

        // Request permission
        let granted = await requestMicrophonePermission()
        guard granted else {
            state = .error("Microphone permission denied")
            throw MicrophoneCaptureError.permissionDenied
        }

        do {
            // Create and configure audio engine
            let engine = AVAudioEngine()
            self.audioEngine = engine

            let inputNode = engine.inputNode
            self.inputNode = inputNode

            let inputFormat = inputNode.outputFormat(forBus: 0)
            logger.info(
                "Input format: \(inputFormat.sampleRate)Hz, \(inputFormat.channelCount) channels")

            // Install tap on input node
            let bufferSize = AVAudioFrameCount(config.bufferSize)

            inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) {
                [weak self] buffer, _ in
                Task { [weak self] in
                    await self?.handleAudioBuffer(buffer)
                }
            }

            // Start the engine
            try engine.start()

            state = .running
            logger.info("Microphone capture started successfully")
        } catch {
            state = .error(error.localizedDescription)
            logger.error("Failed to start audio engine: \(error)")
            throw MicrophoneCaptureError.engineStartFailed(error)
        }
    }

    private func handleAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        bufferContinuation?.yield(buffer)
    }

    /// Stop capturing audio
    public func stop() {
        guard state == .running else { return }

        state = .stopping
        logger.info("Stopping microphone capture...")

        inputNode?.removeTap(onBus: 0)
        audioEngine?.stop()

        bufferContinuation?.finish()

        audioEngine = nil
        inputNode = nil

        state = .stopped
        logger.info("Microphone capture stopped")
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Errors that can occur during microphone capture
    public enum MicrophoneCaptureError: Error, LocalizedError {
        case permissionDenied
        case engineStartFailed(Error)
        case noInputDevice

        public var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return
                    "Microphone access denied. Please grant permission in System Preferences > Security & Privacy > Microphone"
            case .engineStartFailed(let error):
                return "Failed to start audio engine: \(error.localizedDescription)"
            case .noInputDevice:
                return "No audio input device available"
            }
        }
    }
}
#endif

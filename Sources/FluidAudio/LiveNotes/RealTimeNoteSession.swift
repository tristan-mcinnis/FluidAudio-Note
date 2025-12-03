import AVFoundation
import Foundation

/// Real-time note-taking session that combines streaming ASR, speaker diarization, and LLM-powered note generation.
/// Provides a complete local solution for transcription with speaker labels and automatic note generation.
public actor RealTimeNoteSession {
    private let logger = AppLogger(category: "RealTimeNoteSession")

    /// Configuration for the real-time session
    public struct Config: Sendable {
        /// Configuration for streaming ASR
        public let asrConfig: StreamingAsrConfig

        /// Configuration for diarization
        public let diarizerConfig: DiarizerConfig

        /// Configuration for LM Studio client
        public let lmStudioConfig: LMStudioClient.Config

        /// Prompt configuration for note generation
        public let notePrompt: NotePromptConfig

        /// Configuration for session persistence
        public let persistenceConfig: SessionPersistence.Config

        /// Minimum transcript length (in characters) before generating notes
        public let minTranscriptLengthForNotes: Int

        /// Maximum time interval (seconds) between note generations
        public let noteGenerationIntervalSeconds: TimeInterval

        /// Whether to enable LLM note generation (false = transcript only)
        public let enableNoteGeneration: Bool

        /// Whether to show real-time volatile transcription
        public let showVolatileTranscript: Bool

        public static let `default` = Config(
            asrConfig: .streaming,
            diarizerConfig: .default,
            lmStudioConfig: .default,
            notePrompt: .incremental,
            persistenceConfig: .default,
            minTranscriptLengthForNotes: 200,
            noteGenerationIntervalSeconds: 60.0,
            enableNoteGeneration: true,
            showVolatileTranscript: true
        )

        public init(
            asrConfig: StreamingAsrConfig = .streaming,
            diarizerConfig: DiarizerConfig = .default,
            lmStudioConfig: LMStudioClient.Config = .default,
            notePrompt: NotePromptConfig = .incremental,
            persistenceConfig: SessionPersistence.Config = .default,
            minTranscriptLengthForNotes: Int = 200,
            noteGenerationIntervalSeconds: TimeInterval = 60.0,
            enableNoteGeneration: Bool = true,
            showVolatileTranscript: Bool = true
        ) {
            self.asrConfig = asrConfig
            self.diarizerConfig = diarizerConfig
            self.lmStudioConfig = lmStudioConfig
            self.notePrompt = notePrompt
            self.persistenceConfig = persistenceConfig
            self.minTranscriptLengthForNotes = minTranscriptLengthForNotes
            self.noteGenerationIntervalSeconds = noteGenerationIntervalSeconds
            self.enableNoteGeneration = enableNoteGeneration
            self.showVolatileTranscript = showVolatileTranscript
        }
    }

    /// Session state
    public enum State: Sendable {
        case idle
        case initializing
        case running
        case paused
        case stopped
        case error(String)
    }

    /// Update types emitted by the session
    public enum SessionUpdate: Sendable {
        /// New transcript segment with speaker attribution
        case transcript(speaker: String, text: String, startTime: TimeInterval, endTime: TimeInterval)
        /// Volatile (unconfirmed) transcript update
        case volatileTranscript(text: String)
        /// New note generated
        case note(content: String, forTimeRange: ClosedRange<TimeInterval>)
        /// Session state changed
        case stateChanged(State)
        /// Error occurred
        case error(String)
        /// Auto-save completed
        case saved(paths: (transcript: String, notes: String, session: String))
    }

    private let config: Config
    private var state: State = .idle

    // Core components
    private var streamingAsr: StreamingAsrManager?
    private var diarizerManager: DiarizerManager?
    private var lmStudioClient: LMStudioClient?
    private var persistence: SessionPersistence?

    // Processing state
    private var audioBuffer: [Float] = []
    private var lastDiarizationTime: TimeInterval = 0
    private var lastNoteGenerationTime: Date = Date.distantPast
    private var processedTranscriptLength: Int = 0
    private var currentTranscriptForNotes: String = ""

    // Update stream
    private var updateContinuation: AsyncStream<SessionUpdate>.Continuation?

    // Background tasks
    private var asrTask: Task<Void, Never>?
    private var noteGenerationTask: Task<Void, Never>?

    public init(config: Config = .default) {
        self.config = config
    }

    /// Get the current session state
    public func getState() -> State {
        return state
    }

    /// Get an async stream of session updates
    public var updates: AsyncStream<SessionUpdate> {
        AsyncStream { continuation in
            self.updateContinuation = continuation

            continuation.onTermination = { @Sendable _ in
                Task { [weak self] in
                    await self?.clearUpdateContinuation()
                }
            }
        }
    }

    private func clearUpdateContinuation() {
        updateContinuation = nil
    }

    /// Initialize the session with all required models
    public func initialize() async throws {
        state = .initializing
        emitUpdate(.stateChanged(.initializing))

        logger.info("Initializing real-time note session...")

        // Initialize ASR
        logger.info("Loading ASR models...")
        let asrModels = try await AsrModels.downloadAndLoad()
        streamingAsr = StreamingAsrManager(config: config.asrConfig)
        try await streamingAsr?.start(models: asrModels, source: .microphone)

        // Initialize Diarizer
        logger.info("Loading diarization models...")
        let diarizerModels = try await DiarizerModels.downloadAndLoad()
        diarizerManager = DiarizerManager(config: config.diarizerConfig)
        diarizerManager?.initialize(models: diarizerModels)

        // Initialize LM Studio client (if note generation enabled)
        if config.enableNoteGeneration {
            logger.info("Connecting to LM Studio...")
            lmStudioClient = LMStudioClient(config: config.lmStudioConfig)

            let isAvailable = await lmStudioClient?.isAvailable() ?? false
            if !isAvailable {
                logger.warning(
                    "LM Studio not available at \(config.lmStudioConfig.baseURL). Notes will be disabled.")
                lmStudioClient = nil
            }
        }

        // Initialize persistence
        persistence = SessionPersistence(
            config: config.persistenceConfig,
            promptConfigName: config.notePrompt.name
        )
        await persistence?.startAutoSave()

        state = .running
        emitUpdate(.stateChanged(.running))

        logger.info("Real-time note session initialized successfully")
    }

    /// Stream audio data for processing
    /// - Parameter buffer: Audio buffer (any format - will be converted to 16kHz mono)
    public func streamAudio(_ buffer: AVAudioPCMBuffer) async {
        guard state == .running else { return }

        // Forward to streaming ASR
        await streamingAsr?.streamAudio(buffer)

        // Also accumulate for diarization
        do {
            let samples = try AudioConverter().resampleBuffer(buffer)
            audioBuffer.append(contentsOf: samples)

            // Process diarization periodically (every ~5 seconds of audio)
            let sampleRate = 16000.0
            let currentAudioTime = Double(audioBuffer.count) / sampleRate

            if currentAudioTime - lastDiarizationTime >= 5.0 {
                await processDiarization()
            }
        } catch {
            logger.error("Audio conversion error: \(error)")
        }
    }

    /// Stream raw audio samples (16kHz mono Float32)
    /// - Parameter samples: Audio samples at 16kHz
    public func streamSamples(_ samples: [Float]) async {
        guard state == .running else { return }

        // Create buffer for ASR
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) {
            buffer.frameLength = AVAudioFrameCount(samples.count)
            if let channelData = buffer.floatChannelData?[0] {
                for (i, sample) in samples.enumerated() {
                    channelData[i] = sample
                }
            }
            await streamingAsr?.streamAudio(buffer)
        }

        // Accumulate for diarization
        audioBuffer.append(contentsOf: samples)

        let sampleRate = 16000.0
        let currentAudioTime = Double(audioBuffer.count) / sampleRate

        if currentAudioTime - lastDiarizationTime >= 5.0 {
            await processDiarization()
        }
    }

    /// Start listening for ASR updates
    public func startProcessing() async {
        guard let streamingAsr = streamingAsr else { return }

        // Listen for ASR updates
        asrTask = Task {
            for await update in await streamingAsr.transcriptionUpdates {
                await self.handleAsrUpdate(update)
            }
        }

        // Start periodic note generation if enabled
        if config.enableNoteGeneration && lmStudioClient != nil {
            noteGenerationTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(config.noteGenerationIntervalSeconds * 1_000_000_000))

                    if await self.shouldGenerateNotes() {
                        await self.generateNotes()
                    }
                }
            }
        }
    }

    private func handleAsrUpdate(_ update: StreamingTranscriptionUpdate) async {
        if update.isConfirmed {
            // Get speaker for this segment from recent diarization
            let speaker = getCurrentSpeaker()
            let startTime = update.tokenTimings.first?.startTime ?? 0
            let endTime = update.tokenTimings.last?.endTime ?? startTime

            // Create transcript segment
            let segment = SessionPersistence.TranscriptSegment(
                speakerId: speaker,
                text: update.text,
                startTime: startTime,
                endTime: endTime,
                confidence: update.confidence
            )

            await persistence?.addTranscriptSegment(segment)
            currentTranscriptForNotes += " " + update.text

            emitUpdate(
                .transcript(
                    speaker: speaker,
                    text: update.text,
                    startTime: startTime,
                    endTime: endTime
                ))
        } else if config.showVolatileTranscript {
            emitUpdate(.volatileTranscript(text: update.text))
        }
    }

    private func getCurrentSpeaker() -> String {
        // Get the most recent active speaker from diarization
        guard let diarizerManager = diarizerManager else {
            return "Speaker"
        }

        let speakers = diarizerManager.speakerManager.getAllSpeakers()
        if speakers.isEmpty {
            return "Speaker"
        }

        // Return the most recently active speaker
        // In a more sophisticated implementation, we'd correlate timing
        return speakers.keys.first ?? "Speaker"
    }

    private func processDiarization() async {
        guard let diarizerManager = diarizerManager else { return }

        let sampleRate = 16000
        let startSample = Int(lastDiarizationTime * Double(sampleRate))
        let endSample = audioBuffer.count

        guard endSample > startSample else { return }

        let chunkSamples = Array(audioBuffer[startSample..<endSample])

        do {
            let result = try diarizerManager.performCompleteDiarization(
                chunkSamples,
                sampleRate: sampleRate,
                atTime: lastDiarizationTime
            )

            // Update speaker info from diarization segments
            for segment in result.segments {
                logger.debug(
                    "Diarization: \(segment.speakerId) [\(String(format: "%.2f", segment.startTimeSeconds))-\(String(format: "%.2f", segment.endTimeSeconds))]"
                )
            }

            lastDiarizationTime = Double(endSample) / Double(sampleRate)
        } catch {
            logger.error("Diarization error: \(error)")
        }
    }

    private func shouldGenerateNotes() -> Bool {
        let timeSinceLastNote = Date().timeIntervalSince(lastNoteGenerationTime)
        let hasEnoughContent = currentTranscriptForNotes.count >= config.minTranscriptLengthForNotes

        return hasEnoughContent && timeSinceLastNote >= config.noteGenerationIntervalSeconds
    }

    private func generateNotes() async {
        guard let lmStudioClient = lmStudioClient else { return }
        guard !currentTranscriptForNotes.isEmpty else { return }

        let transcriptToProcess = currentTranscriptForNotes
        let startTime = processedTranscriptLength > 0
            ? Double(processedTranscriptLength) / 10.0  // Approximate
            : 0.0
        let endTime = Double(audioBuffer.count) / 16000.0

        do {
            logger.info("Generating notes for \(transcriptToProcess.count) characters of transcript...")

            let notes = try await lmStudioClient.generateNotes(
                transcript: transcriptToProcess,
                prompt: config.notePrompt
            )

            let noteEntry = SessionPersistence.NoteEntry(
                timestamp: Date(),
                content: notes,
                transcriptStartTime: startTime,
                transcriptEndTime: endTime
            )

            await persistence?.addNote(noteEntry)

            lastNoteGenerationTime = Date()
            processedTranscriptLength += transcriptToProcess.count
            currentTranscriptForNotes = ""

            emitUpdate(.note(content: notes, forTimeRange: startTime...endTime))

            logger.info("Notes generated successfully")
        } catch {
            logger.error("Note generation failed: \(error)")
            emitUpdate(.error("Note generation failed: \(error.localizedDescription)"))
        }
    }

    /// Pause the session (keeps models loaded)
    public func pause() async {
        state = .paused
        emitUpdate(.stateChanged(.paused))
        logger.info("Session paused")
    }

    /// Resume a paused session
    public func resume() async {
        guard state == .paused else { return }
        state = .running
        emitUpdate(.stateChanged(.running))
        logger.info("Session resumed")
    }

    /// Stop the session and save final results
    public func stop() async throws -> SessionPersistence.SessionData? {
        logger.info("Stopping session...")

        state = .stopped
        emitUpdate(.stateChanged(.stopped))

        // Cancel background tasks
        asrTask?.cancel()
        noteGenerationTask?.cancel()

        // Finalize ASR
        if let streamingAsr = streamingAsr {
            let finalTranscript = try await streamingAsr.finish()
            if !finalTranscript.isEmpty {
                let segment = SessionPersistence.TranscriptSegment(
                    speakerId: getCurrentSpeaker(),
                    text: finalTranscript,
                    startTime: lastDiarizationTime,
                    endTime: Double(audioBuffer.count) / 16000.0,
                    confidence: 0.8
                )
                await persistence?.addTranscriptSegment(segment)
            }
        }

        // Generate final notes if there's remaining transcript
        if config.enableNoteGeneration && !currentTranscriptForNotes.isEmpty {
            await generateNotes()
        }

        // Final save
        await persistence?.stopAutoSave()
        try await persistence?.save()

        let sessionData = await persistence?.getSessionData()
        let paths = await persistence?.getOutputPaths()

        if let paths = paths {
            emitUpdate(.saved(paths: paths))
            logger.info("Session saved to: \(paths.session)")
        }

        // Cleanup
        updateContinuation?.finish()

        return sessionData
    }

    /// Force save now
    public func saveNow() async throws {
        try await persistence?.save()
        if let paths = await persistence?.getOutputPaths() {
            emitUpdate(.saved(paths: paths))
        }
    }

    /// Get current transcript
    public func getTranscript() async -> String {
        return await persistence?.getFormattedTranscript() ?? ""
    }

    /// Get current notes
    public func getNotes() async -> String {
        return await persistence?.getFormattedNotes() ?? ""
    }

    private func emitUpdate(_ update: SessionUpdate) {
        updateContinuation?.yield(update)
    }
}

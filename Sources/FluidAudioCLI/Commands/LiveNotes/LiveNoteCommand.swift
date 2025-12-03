#if os(macOS)
import AVFoundation
import FluidAudio
import Foundation

/// Command for real-time transcription with speaker diarization and LLM-powered notes.
/// Uses LM Studio for local LLM inference.
enum LiveNoteCommand {
    private static let logger = AppLogger(category: "LiveNote")

    // Terminal control codes for formatting
    static let clearLine = "\u{001B}[2K"
    static let bold = "\u{001B}[1m"
    static let reset = "\u{001B}[0m"
    static let green = "\u{001B}[32m"
    static let yellow = "\u{001B}[33m"
    static let blue = "\u{001B}[34m"
    static let cyan = "\u{001B}[36m"

    static func run(arguments: [String]) async {
        // Parse arguments
        var outputDir = "."
        var lmStudioUrl = "http://localhost:1234"
        var promptName = "incremental"
        var promptFile: String?
        var showVolatile = true
        var enableNotes = true
        var autoSaveInterval: TimeInterval = 30.0
        var inputFile: String?

        var i = 0
        while i < arguments.count {
            switch arguments[i] {
            case "--help", "-h":
                printUsage()
                exit(0)
            case "--output", "-o":
                if i + 1 < arguments.count {
                    outputDir = arguments[i + 1]
                    i += 1
                }
            case "--lm-studio-url":
                if i + 1 < arguments.count {
                    lmStudioUrl = arguments[i + 1]
                    i += 1
                }
            case "--prompt":
                if i + 1 < arguments.count {
                    promptName = arguments[i + 1]
                    i += 1
                }
            case "--prompt-file":
                if i + 1 < arguments.count {
                    promptFile = arguments[i + 1]
                    i += 1
                }
            case "--no-volatile":
                showVolatile = false
            case "--no-notes":
                enableNotes = false
            case "--auto-save":
                if i + 1 < arguments.count {
                    autoSaveInterval = Double(arguments[i + 1]) ?? 30.0
                    i += 1
                }
            case "--list-prompts":
                printPromptPresets()
                exit(0)
            case "--input", "-i":
                if i + 1 < arguments.count {
                    inputFile = arguments[i + 1]
                    i += 1
                }
            default:
                if !arguments[i].hasPrefix("-") && inputFile == nil {
                    inputFile = arguments[i]
                } else {
                    logger.warning("Unknown option: \(arguments[i])")
                }
            }
            i += 1
        }

        // Load prompt configuration
        let notePrompt: NotePromptConfig
        if let promptFile = promptFile {
            do {
                notePrompt = try NotePromptConfig.load(from: promptFile)
                logger.info("Loaded custom prompt from: \(promptFile)")
            } catch {
                logger.error("Failed to load prompt file: \(error)")
                exit(1)
            }
        } else if let preset = NotePromptConfig.preset(named: promptName) {
            notePrompt = preset
        } else {
            logger.error(
                "Unknown prompt preset: \(promptName). Use --list-prompts to see available presets.")
            exit(1)
        }

        // Configure session
        let lmStudioConfig = LMStudioClient.Config(baseURL: lmStudioUrl)
        let persistenceConfig = SessionPersistence.Config(
            outputDirectory: outputDir,
            autoSaveIntervalSeconds: autoSaveInterval,
            format: .json
        )

        let sessionConfig = RealTimeNoteSession.Config(
            lmStudioConfig: lmStudioConfig,
            notePrompt: notePrompt,
            persistenceConfig: persistenceConfig,
            enableNoteGeneration: enableNotes,
            showVolatileTranscript: showVolatile
        )

        // Print header
        printHeader(sessionConfig: sessionConfig)

        // Create and run session
        let session = RealTimeNoteSession(config: sessionConfig)

        do {
            // Initialize session
            logger.info("Initializing session (loading models)...")
            try await session.initialize()
            logger.info("Session initialized successfully")

            // Check LM Studio connection
            if enableNotes {
                let lmClient = LMStudioClient(config: lmStudioConfig)
                let available = await lmClient.isAvailable()
                if available {
                    logger.info("LM Studio connected at \(lmStudioUrl)")
                } else {
                    logger.warning(
                        "LM Studio not available. Notes will be disabled. Make sure LM Studio is running with a model loaded."
                    )
                }
            }

            // Start processing
            await session.startProcessing()

            // Display setup
            let display = TwoColumnDisplay()

            // Listen for updates in background
            let updateTask = Task {
                for await update in await session.updates {
                    await display.handleUpdate(update)
                }
            }

            // Start audio input
            if let inputFile = inputFile {
                // Process from file (simulating real-time)
                try await processAudioFile(inputFile, session: session, display: display)
            } else {
                // Use microphone
                try await processMicrophone(session: session, display: display)
            }

            // Wait for user to stop
            print("\n\(yellow)Session complete. Saving...\(reset)")

            // Stop and save
            let _ = try await session.stop()

            updateTask.cancel()

            // Print final summary
            let transcript = await session.getTranscript()
            let notes = await session.getNotes()

            print("\n\(bold)=== Final Summary ===\(reset)")
            print("\n\(cyan)Transcript (\(transcript.count) characters):\(reset)")
            print(transcript.isEmpty ? "(empty)" : String(transcript.prefix(500)) + (transcript.count > 500 ? "..." : ""))

            print("\n\(cyan)Notes:\(reset)")
            print(notes.isEmpty ? "(no notes generated)" : notes)

        } catch {
            logger.error("Session failed: \(error)")
            exit(1)
        }
    }

    private static func processAudioFile(
        _ path: String, session: RealTimeNoteSession, display: TwoColumnDisplay
    ) async throws {
        logger.info("Processing audio file: \(path)")

        let samples = try AudioConverter().resampleAudioFile(path: path)
        let sampleRate = 16000
        let chunkDuration = 1.0  // 1 second chunks for real-time simulation
        let samplesPerChunk = Int(chunkDuration * Double(sampleRate))

        let totalDuration = Double(samples.count) / Double(sampleRate)
        logger.info("Audio duration: \(String(format: "%.2f", totalDuration))s")

        var position = 0
        while position < samples.count {
            let endPosition = min(position + samplesPerChunk, samples.count)
            let chunkSamples = Array(samples[position..<endPosition])

            await session.streamSamples(chunkSamples)

            position = endPosition

            // Progress indicator
            let progress = Double(position) / Double(samples.count) * 100
            print(
                "\r\(clearLine)Processing: \(String(format: "%.1f", progress))% (\(String(format: "%.1f", Double(position) / Double(sampleRate)))s / \(String(format: "%.1f", totalDuration))s)",
                terminator: ""
            )
            fflush(stdout)

            // Small delay to simulate real-time
            try await Task.sleep(nanoseconds: UInt64(chunkDuration * 0.1 * 1_000_000_000))
        }

        print()  // New line after progress
    }

    private static func processMicrophone(session: RealTimeNoteSession, display: TwoColumnDisplay)
        async throws
    {
        logger.info("Starting microphone capture...")
        print("\(green)Listening from microphone. Press Ctrl+C to stop.\(reset)\n")

        let mic = MicrophoneCapture()
        try await mic.start()

        // Setup signal handler for graceful shutdown
        let signalSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        signal(SIGINT, SIG_IGN)

        var shouldStop = false
        signalSource.setEventHandler {
            shouldStop = true
            signalSource.cancel()
        }
        signalSource.resume()

        // Process audio buffers
        for await buffer in await mic.audioBuffers() {
            if shouldStop { break }
            await session.streamAudio(buffer)
        }

        await mic.stop()
    }

    private static func printHeader(sessionConfig: RealTimeNoteSession.Config) {
        print(
            """
            \(bold)╔══════════════════════════════════════════════════════════════════╗
            ║                  FluidAudio Live Notes                           ║
            ║        Real-time Transcription with Speaker Diarization          ║
            ╚══════════════════════════════════════════════════════════════════╝\(reset)

            \(cyan)Configuration:\(reset)
              • Prompt: \(sessionConfig.notePrompt.name)
              • Notes: \(sessionConfig.enableNoteGeneration ? "Enabled" : "Disabled")
              • Output: \(sessionConfig.persistenceConfig.outputDirectory)
              • Auto-save: Every \(Int(sessionConfig.persistenceConfig.autoSaveIntervalSeconds))s

            """)
    }

    private static func printUsage() {
        print(
            """
            \(bold)Live Notes - Real-time Transcription with Speaker Diarization & Notes\(reset)

            Usage: fluidaudio live-note [options] [audio_file]

            \(cyan)Options:\(reset)
              --help, -h              Show this help message
              --output, -o <dir>      Output directory for saved files (default: current)
              --lm-studio-url <url>   LM Studio server URL (default: http://localhost:1234)
              --prompt <name>         Use a preset prompt (see --list-prompts)
              --prompt-file <path>    Load custom prompt from JSON file
              --no-volatile           Don't show volatile (unconfirmed) transcription
              --no-notes              Disable LLM note generation (transcript only)
              --auto-save <seconds>   Auto-save interval in seconds (default: 30)
              --list-prompts          List available prompt presets
              --input, -i <file>      Process audio file instead of microphone

            \(cyan)Examples:\(reset)
              # Live transcription from microphone with meeting notes
              fluidaudio live-note --prompt "meeting notes"

              # Process a recording with Q&A extraction
              fluidaudio live-note --input recording.wav --prompt "q&a extraction"

              # Transcript only (no LLM notes)
              fluidaudio live-note --no-notes

              # Custom prompt from file
              fluidaudio live-note --prompt-file my_prompt.json

              # Different LM Studio server
              fluidaudio live-note --lm-studio-url http://192.168.1.100:1234

            \(cyan)Output Files:\(reset)
              session_<timestamp>_<id>_transcript.json  - Transcript segments
              session_<timestamp>_<id>_notes.json       - Generated notes
              session_<timestamp>_<id>_full.json        - Complete session data

            \(cyan)LM Studio Setup:\(reset)
              1. Download LM Studio from https://lmstudio.ai
              2. Load a model (e.g., Llama 3.2, Mistral, Qwen)
              3. Start the local server (usually localhost:1234)
              4. Run this command

            \(cyan)Custom Prompts:\(reset)
              Create a JSON file with this structure:
              {
                "name": "My Prompt",
                "description": "Description of the prompt",
                "systemPrompt": "You are a helpful assistant...",
                "userPromptTemplate": "Process this: {{TRANSCRIPT}}"
              }

              Use {{TRANSCRIPT}} as placeholder for the transcript text.
            """)
    }

    private static func printPromptPresets() {
        print("\(bold)Available Prompt Presets:\(reset)\n")

        for preset in NotePromptConfig.allPresets {
            print("  \(cyan)\(preset.name)\(reset)")
            print("    \(preset.description)\n")
        }

        print("Use with: fluidaudio live-note --prompt \"<name>\"")
    }
}

/// Simple two-column display for transcript and notes
actor TwoColumnDisplay {
    private var transcriptLines: [String] = []
    private var noteLines: [String] = []
    private var volatileText: String = ""
    private let maxLines = 20

    func handleUpdate(_ update: RealTimeNoteSession.SessionUpdate) {
        switch update {
        case .transcript(let speaker, let text, _, _):
            let line = "[\(speaker)] \(text)"
            transcriptLines.append(line)
            if transcriptLines.count > maxLines {
                transcriptLines.removeFirst()
            }
            print("\n\(LiveNoteCommand.green)[\(speaker)]\(LiveNoteCommand.reset) \(text)")

        case .volatileTranscript(let text):
            // Show volatile text on same line (will be overwritten)
            print("\r\(LiveNoteCommand.clearLine)\(LiveNoteCommand.yellow)(typing...)\(LiveNoteCommand.reset) \(text)", terminator: "")
            fflush(stdout)
            volatileText = text

        case .note(let content, let timeRange):
            let timeStr = formatTimeRange(timeRange)
            print("\n\(LiveNoteCommand.cyan)--- Notes [\(timeStr)] ---\(LiveNoteCommand.reset)")
            print(content)
            print("\(LiveNoteCommand.cyan)---\(LiveNoteCommand.reset)\n")
            noteLines.append(content)

        case .stateChanged(let state):
            print("\n\(LiveNoteCommand.blue)[State: \(state)]\(LiveNoteCommand.reset)")

        case .error(let message):
            print("\n\(LiveNoteCommand.yellow)[Error: \(message)]\(LiveNoteCommand.reset)")

        case .saved(let paths):
            print("\n\(LiveNoteCommand.green)[Saved to: \(paths.session)]\(LiveNoteCommand.reset)")
        }
    }

    private func formatTimeRange(_ range: ClosedRange<TimeInterval>) -> String {
        let start = formatTime(range.lowerBound)
        let end = formatTime(range.upperBound)
        return "\(start) - \(end)"
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
#endif

import Foundation

/// Handles automatic persistence of live note sessions.
/// Saves both transcript and notes intermittently to reduce memory and provide crash recovery.
public actor SessionPersistence {
    private let logger = AppLogger(category: "SessionPersistence")

    /// Configuration for persistence behavior
    public struct Config: Sendable {
        /// Directory where session files are saved
        public let outputDirectory: String

        /// Auto-save interval in seconds
        public let autoSaveIntervalSeconds: TimeInterval

        /// Whether to save transcript incrementally (append) or overwrite
        public let incrementalTranscript: Bool

        /// Whether to save notes incrementally (append) or overwrite
        public let incrementalNotes: Bool

        /// File format for saving
        public let format: OutputFormat

        public enum OutputFormat: String, Sendable {
            case json
            case markdown
            case plainText = "txt"
        }

        public static let `default` = Config(
            outputDirectory: ".",
            autoSaveIntervalSeconds: 30.0,
            incrementalTranscript: true,
            incrementalNotes: true,
            format: .json
        )

        public init(
            outputDirectory: String = ".",
            autoSaveIntervalSeconds: TimeInterval = 30.0,
            incrementalTranscript: Bool = true,
            incrementalNotes: Bool = true,
            format: OutputFormat = .json
        ) {
            self.outputDirectory = outputDirectory
            self.autoSaveIntervalSeconds = autoSaveIntervalSeconds
            self.incrementalTranscript = incrementalTranscript
            self.incrementalNotes = incrementalNotes
            self.format = format
        }
    }

    /// A single speaker segment in the transcript
    public struct TranscriptSegment: Sendable, Codable {
        public let speakerId: String
        public let text: String
        public let startTime: TimeInterval
        public let endTime: TimeInterval
        public let confidence: Float

        public init(
            speakerId: String,
            text: String,
            startTime: TimeInterval,
            endTime: TimeInterval,
            confidence: Float
        ) {
            self.speakerId = speakerId
            self.text = text
            self.startTime = startTime
            self.endTime = endTime
            self.confidence = confidence
        }
    }

    /// A single note entry
    public struct NoteEntry: Sendable, Codable {
        public let timestamp: Date
        public let content: String
        public let transcriptStartTime: TimeInterval
        public let transcriptEndTime: TimeInterval

        public init(
            timestamp: Date,
            content: String,
            transcriptStartTime: TimeInterval,
            transcriptEndTime: TimeInterval
        ) {
            self.timestamp = timestamp
            self.content = content
            self.transcriptStartTime = transcriptStartTime
            self.transcriptEndTime = transcriptEndTime
        }
    }

    /// Complete session data for saving
    public struct SessionData: Sendable, Codable {
        public var sessionId: String
        public var startTime: Date
        public var lastUpdateTime: Date
        public var transcriptSegments: [TranscriptSegment]
        public var notes: [NoteEntry]
        public var promptConfigName: String

        public init(
            sessionId: String,
            startTime: Date,
            lastUpdateTime: Date,
            transcriptSegments: [TranscriptSegment],
            notes: [NoteEntry],
            promptConfigName: String
        ) {
            self.sessionId = sessionId
            self.startTime = startTime
            self.lastUpdateTime = lastUpdateTime
            self.transcriptSegments = transcriptSegments
            self.notes = notes
            self.promptConfigName = promptConfigName
        }
    }

    private let config: Config
    private var sessionData: SessionData
    private var lastSaveTime: Date
    private var autoSaveTask: Task<Void, Never>?
    private var isDirty: Bool = false

    // File paths
    private let transcriptPath: String
    private let notesPath: String
    private let sessionPath: String

    public init(config: Config = .default, sessionId: String? = nil, promptConfigName: String = "default") {
        self.config = config

        let id = sessionId ?? Self.generateSessionId()
        let timestamp = Self.formatTimestamp(Date())

        self.sessionData = SessionData(
            sessionId: id,
            startTime: Date(),
            lastUpdateTime: Date(),
            transcriptSegments: [],
            notes: [],
            promptConfigName: promptConfigName
        )

        let baseName = "session_\(timestamp)_\(id)"
        let ext = config.format.rawValue

        self.transcriptPath = "\(config.outputDirectory)/\(baseName)_transcript.\(ext)"
        self.notesPath = "\(config.outputDirectory)/\(baseName)_notes.\(ext)"
        self.sessionPath = "\(config.outputDirectory)/\(baseName)_full.json"

        self.lastSaveTime = Date()
    }

    /// Start auto-save timer
    public func startAutoSave() {
        guard autoSaveTask == nil else { return }

        autoSaveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(30 * 1_000_000_000))

                guard let self = self else { break }

                if await self.shouldAutoSave() {
                    do {
                        try await self.save()
                    } catch {
                        await self.logError("Auto-save failed: \(error)")
                    }
                }
            }
        }

        logger.info("Auto-save started with \(config.autoSaveIntervalSeconds)s interval")
    }

    /// Stop auto-save timer
    public func stopAutoSave() {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        logger.info("Auto-save stopped")
    }

    private func shouldAutoSave() -> Bool {
        return isDirty && Date().timeIntervalSince(lastSaveTime) >= config.autoSaveIntervalSeconds
    }

    private func logError(_ message: String) {
        logger.error("\(message)")
    }

    /// Add a transcript segment
    public func addTranscriptSegment(_ segment: TranscriptSegment) {
        sessionData.transcriptSegments.append(segment)
        sessionData.lastUpdateTime = Date()
        isDirty = true
    }

    /// Add multiple transcript segments
    public func addTranscriptSegments(_ segments: [TranscriptSegment]) {
        sessionData.transcriptSegments.append(contentsOf: segments)
        sessionData.lastUpdateTime = Date()
        isDirty = true
    }

    /// Add a note entry
    public func addNote(_ note: NoteEntry) {
        sessionData.notes.append(note)
        sessionData.lastUpdateTime = Date()
        isDirty = true
    }

    /// Get current session data
    public func getSessionData() -> SessionData {
        return sessionData
    }

    /// Get current transcript as formatted text
    public func getFormattedTranscript() -> String {
        var result = ""
        var currentSpeaker = ""

        for segment in sessionData.transcriptSegments {
            if segment.speakerId != currentSpeaker {
                if !result.isEmpty {
                    result += "\n\n"
                }
                result += "[\(segment.speakerId)] "
                currentSpeaker = segment.speakerId
            }
            result += segment.text + " "
        }

        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Get all notes as formatted text
    public func getFormattedNotes() -> String {
        return sessionData.notes.map { note in
            let timeRange =
                "[\(Self.formatTime(note.transcriptStartTime)) - \(Self.formatTime(note.transcriptEndTime))]"
            return "\(timeRange)\n\(note.content)"
        }.joined(separator: "\n\n---\n\n")
    }

    /// Force save now
    public func save() throws {
        let fileManager = FileManager.default

        // Ensure output directory exists
        if !fileManager.fileExists(atPath: config.outputDirectory) {
            try fileManager.createDirectory(
                atPath: config.outputDirectory,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }

        // Save based on format
        switch config.format {
        case .json:
            try saveAsJSON()
        case .markdown:
            try saveAsMarkdown()
        case .plainText:
            try saveAsPlainText()
        }

        // Always save full session as JSON for recovery
        try saveFullSession()

        lastSaveTime = Date()
        isDirty = false

        logger.info("Session saved to \(config.outputDirectory)")
    }

    private func saveAsJSON() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        // Save transcript
        let transcriptData = try encoder.encode(sessionData.transcriptSegments)
        try transcriptData.write(to: URL(fileURLWithPath: transcriptPath))

        // Save notes
        let notesData = try encoder.encode(sessionData.notes)
        try notesData.write(to: URL(fileURLWithPath: notesPath))
    }

    private func saveAsMarkdown() throws {
        // Save transcript as markdown
        var transcriptMD = "# Transcript\n\n"
        transcriptMD += "**Session ID:** \(sessionData.sessionId)\n"
        transcriptMD += "**Started:** \(Self.formatTimestamp(sessionData.startTime))\n\n"

        var currentSpeaker = ""
        for segment in sessionData.transcriptSegments {
            if segment.speakerId != currentSpeaker {
                transcriptMD += "\n### \(segment.speakerId)\n"
                currentSpeaker = segment.speakerId
            }
            let timeStr = Self.formatTime(segment.startTime)
            transcriptMD += "*[\(timeStr)]* \(segment.text)\n"
        }

        try transcriptMD.write(
            to: URL(fileURLWithPath: transcriptPath.replacingOccurrences(of: ".md", with: "_transcript.md")),
            atomically: true,
            encoding: .utf8
        )

        // Save notes as markdown
        var notesMD = "# Notes\n\n"
        notesMD += "**Session ID:** \(sessionData.sessionId)\n"
        notesMD += "**Prompt:** \(sessionData.promptConfigName)\n\n"

        for note in sessionData.notes {
            let timeRange =
                "\(Self.formatTime(note.transcriptStartTime)) - \(Self.formatTime(note.transcriptEndTime))"
            notesMD += "## [\(timeRange)]\n\n"
            notesMD += note.content + "\n\n---\n\n"
        }

        try notesMD.write(
            to: URL(fileURLWithPath: notesPath.replacingOccurrences(of: ".md", with: "_notes.md")),
            atomically: true,
            encoding: .utf8
        )
    }

    private func saveAsPlainText() throws {
        // Save transcript
        try getFormattedTranscript().write(
            to: URL(fileURLWithPath: transcriptPath),
            atomically: true,
            encoding: .utf8
        )

        // Save notes
        try getFormattedNotes().write(
            to: URL(fileURLWithPath: notesPath),
            atomically: true,
            encoding: .utf8
        )
    }

    private func saveFullSession() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let data = try encoder.encode(sessionData)
        try data.write(to: URL(fileURLWithPath: sessionPath))
    }

    /// Load a previous session for recovery
    public static func loadSession(from path: String) throws -> SessionData {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionData.self, from: data)
    }

    // MARK: - Helpers

    private static func generateSessionId() -> String {
        let characters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        return String((0..<6).map { _ in characters.randomElement()! })
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }

    private static func formatTime(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }

    /// Get the paths where files are being saved
    public func getOutputPaths() -> (transcript: String, notes: String, session: String) {
        return (transcriptPath, notesPath, sessionPath)
    }
}

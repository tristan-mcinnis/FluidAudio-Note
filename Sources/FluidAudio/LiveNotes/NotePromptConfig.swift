import Foundation

/// Configuration for note generation prompts.
/// This allows users to easily customize how the LLM generates notes from transcripts.
public struct NotePromptConfig: Sendable, Codable {
    /// The system prompt that sets the LLM's behavior and role
    public let systemPrompt: String

    /// The user prompt template. Use {{TRANSCRIPT}} as a placeholder for the transcript text.
    public let userPromptTemplate: String

    /// Name of this prompt configuration (for display/selection)
    public let name: String

    /// Description of what this prompt does
    public let description: String

    /// Default note-taking prompt optimized for meetings
    public static let meetingNotes = NotePromptConfig(
        systemPrompt: """
            You are an expert meeting note-taker. Your job is to create clear, actionable notes from meeting transcripts.
            Focus on:
            - Key decisions made
            - Action items with owners (if mentioned)
            - Important topics discussed
            - Questions raised

            Be concise but comprehensive. Use bullet points for clarity.
            """,
        userPromptTemplate: """
            Generate structured meeting notes from this transcript:

            {{TRANSCRIPT}}

            Format your response as:
            ## Key Points
            - [bullet points]

            ## Action Items
            - [if any mentioned]

            ## Decisions
            - [if any made]
            """,
        name: "Meeting Notes",
        description: "Structured meeting notes with action items and decisions"
    )

    /// Summary-focused prompt for general content
    public static let summary = NotePromptConfig(
        systemPrompt: """
            You are a skilled summarizer. Create concise summaries that capture the essence of conversations.
            Focus on the main points and key takeaways.
            """,
        userPromptTemplate: """
            Summarize the key points from this transcript:

            {{TRANSCRIPT}}
            """,
        name: "Summary",
        description: "Concise summary of main points"
    )

    /// Q&A extraction for interviews or support calls
    public static let qaExtraction = NotePromptConfig(
        systemPrompt: """
            You are an expert at identifying questions and answers in conversations.
            Extract clear Q&A pairs from the transcript.
            """,
        userPromptTemplate: """
            Extract the questions and answers from this transcript:

            {{TRANSCRIPT}}

            Format as:
            Q: [question]
            A: [answer]
            """,
        name: "Q&A Extraction",
        description: "Extract questions and answers from interviews or support calls"
    )

    /// Incremental notes - for real-time updates
    public static let incremental = NotePromptConfig(
        systemPrompt: """
            You are taking real-time notes. Be brief and capture only the most important new information.
            Avoid repeating information from previous notes.
            """,
        userPromptTemplate: """
            Add brief notes for this new segment of conversation:

            {{TRANSCRIPT}}

            Keep notes concise (2-3 bullet points max).
            """,
        name: "Incremental",
        description: "Brief real-time notes for new segments"
    )

    /// Lecture/presentation notes
    public static let lecture = NotePromptConfig(
        systemPrompt: """
            You are a student taking notes during a lecture or presentation.
            Capture:
            - Main concepts and definitions
            - Examples given
            - Important points emphasized by the speaker
            - Any references or resources mentioned
            """,
        userPromptTemplate: """
            Take lecture notes from this transcript:

            {{TRANSCRIPT}}

            Format as:
            ## Main Concepts
            - [concepts]

            ## Examples
            - [examples]

            ## Key Takeaways
            - [takeaways]
            """,
        name: "Lecture Notes",
        description: "Academic-style notes for lectures and presentations"
    )

    /// All built-in presets
    public static let allPresets: [NotePromptConfig] = [
        .meetingNotes,
        .summary,
        .qaExtraction,
        .incremental,
        .lecture,
    ]

    public init(
        systemPrompt: String,
        userPromptTemplate: String,
        name: String,
        description: String
    ) {
        self.systemPrompt = systemPrompt
        self.userPromptTemplate = userPromptTemplate
        self.name = name
        self.description = description
    }

    /// Load a custom prompt configuration from a JSON file
    /// - Parameter path: Path to the JSON file
    /// - Returns: The loaded configuration
    public static func load(from path: String) throws -> NotePromptConfig {
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(NotePromptConfig.self, from: data)
    }

    /// Save this configuration to a JSON file
    /// - Parameter path: Path where to save the file
    public func save(to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let url = URL(fileURLWithPath: path)
        try data.write(to: url)
    }

    /// Get a preset by name (case-insensitive)
    /// - Parameter name: Name of the preset to find
    /// - Returns: The matching preset, or nil if not found
    public static func preset(named name: String) -> NotePromptConfig? {
        return allPresets.first { $0.name.lowercased() == name.lowercased() }
    }
}

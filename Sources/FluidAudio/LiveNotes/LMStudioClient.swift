import Foundation

/// Client for interacting with LM Studio's OpenAI-compatible REST API.
/// LM Studio provides a local LLM server with an API endpoint at localhost:1234
public actor LMStudioClient {
    private let logger = AppLogger(category: "LMStudio")

    /// Configuration for the LM Studio client
    public struct Config: Sendable {
        /// Base URL for the LM Studio server (default: http://localhost:1234)
        public let baseURL: String

        /// API path for chat completions (default: /v1/chat/completions)
        public let chatCompletionsPath: String

        /// Request timeout in seconds (default: 60)
        public let timeoutSeconds: TimeInterval

        /// Maximum tokens to generate (default: 1024)
        public let maxTokens: Int

        /// Temperature for generation (default: 0.7)
        public let temperature: Double

        /// Model name (if empty, uses whatever model is loaded in LM Studio)
        public let modelName: String

        public static let `default` = Config(
            baseURL: "http://localhost:1234",
            chatCompletionsPath: "/v1/chat/completions",
            timeoutSeconds: 60,
            maxTokens: 1024,
            temperature: 0.7,
            modelName: ""
        )

        public init(
            baseURL: String = "http://localhost:1234",
            chatCompletionsPath: String = "/v1/chat/completions",
            timeoutSeconds: TimeInterval = 60,
            maxTokens: Int = 1024,
            temperature: Double = 0.7,
            modelName: String = ""
        ) {
            self.baseURL = baseURL
            self.chatCompletionsPath = chatCompletionsPath
            self.timeoutSeconds = timeoutSeconds
            self.maxTokens = maxTokens
            self.temperature = temperature
            self.modelName = modelName
        }
    }

    /// Message role in the chat
    public enum MessageRole: String, Sendable, Codable {
        case system
        case user
        case assistant
    }

    /// A chat message
    public struct Message: Sendable, Codable {
        public let role: MessageRole
        public let content: String

        public init(role: MessageRole, content: String) {
            self.role = role
            self.content = content
        }
    }

    /// Response from the LM Studio API
    public struct ChatResponse: Sendable {
        public let content: String
        public let finishReason: String?
        public let promptTokens: Int?
        public let completionTokens: Int?
    }

    /// Errors that can occur during LM Studio operations
    public enum LMStudioError: Error, LocalizedError {
        case serverNotReachable(String)
        case invalidResponse
        case requestFailed(String)
        case decodingFailed(String)
        case timeout

        public var errorDescription: String? {
            switch self {
            case .serverNotReachable(let url):
                return "LM Studio server not reachable at \(url). Make sure LM Studio is running with a model loaded."
            case .invalidResponse:
                return "Invalid response from LM Studio server"
            case .requestFailed(let message):
                return "Request failed: \(message)"
            case .decodingFailed(let message):
                return "Failed to decode response: \(message)"
            case .timeout:
                return "Request timed out"
            }
        }
    }

    private let config: Config
    private let session: URLSession

    public init(config: Config = .default) {
        self.config = config

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = config.timeoutSeconds
        sessionConfig.timeoutIntervalForResource = config.timeoutSeconds * 2
        self.session = URLSession(configuration: sessionConfig)
    }

    /// Check if the LM Studio server is available
    public func isAvailable() async -> Bool {
        guard let url = URL(string: config.baseURL + "/v1/models") else {
            return false
        }

        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 5.0
            let (_, response) = try await session.data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                return httpResponse.statusCode == 200
            }
            return false
        } catch {
            logger.debug("LM Studio server not available: \(error.localizedDescription)")
            return false
        }
    }

    /// Send a chat completion request to LM Studio
    /// - Parameters:
    ///   - messages: Array of messages to send
    ///   - systemPrompt: Optional system prompt to prepend
    /// - Returns: The generated response
    public func chat(messages: [Message], systemPrompt: String? = nil) async throws -> ChatResponse {
        guard let url = URL(string: config.baseURL + config.chatCompletionsPath) else {
            throw LMStudioError.serverNotReachable(config.baseURL)
        }

        var allMessages: [[String: String]] = []

        // Add system prompt if provided
        if let systemPrompt = systemPrompt, !systemPrompt.isEmpty {
            allMessages.append([
                "role": "system",
                "content": systemPrompt
            ])
        }

        // Add user messages
        for message in messages {
            allMessages.append([
                "role": message.role.rawValue,
                "content": message.content
            ])
        }

        var requestBody: [String: Any] = [
            "messages": allMessages,
            "max_tokens": config.maxTokens,
            "temperature": config.temperature,
            "stream": false
        ]

        // Add model name if specified
        if !config.modelName.isEmpty {
            requestBody["model"] = config.modelName
        }

        let jsonData = try JSONSerialization.data(withJSONObject: requestBody)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonData

        logger.debug("Sending chat request to LM Studio")

        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw LMStudioError.invalidResponse
            }

            if httpResponse.statusCode != 200 {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                throw LMStudioError.requestFailed("Status \(httpResponse.statusCode): \(errorMessage)")
            }

            return try parseResponse(data)
        } catch let error as LMStudioError {
            throw error
        } catch {
            if (error as NSError).code == NSURLErrorTimedOut {
                throw LMStudioError.timeout
            }
            throw LMStudioError.requestFailed(error.localizedDescription)
        }
    }

    /// Generate notes from transcript text
    /// - Parameters:
    ///   - transcript: The transcript text to generate notes from
    ///   - prompt: The prompt configuration to use
    /// - Returns: Generated notes
    public func generateNotes(transcript: String, prompt: NotePromptConfig) async throws -> String {
        let userMessage = prompt.userPromptTemplate.replacingOccurrences(
            of: "{{TRANSCRIPT}}", with: transcript)

        let messages = [Message(role: .user, content: userMessage)]
        let response = try await chat(messages: messages, systemPrompt: prompt.systemPrompt)
        return response.content
    }

    /// Parse the OpenAI-compatible response from LM Studio
    private func parseResponse(_ data: Data) throws -> ChatResponse {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LMStudioError.decodingFailed("Invalid JSON")
        }

        guard let choices = json["choices"] as? [[String: Any]],
            let firstChoice = choices.first,
            let message = firstChoice["message"] as? [String: Any],
            let content = message["content"] as? String
        else {
            throw LMStudioError.decodingFailed("Missing expected fields in response")
        }

        let finishReason = firstChoice["finish_reason"] as? String

        // Parse usage stats if available
        var promptTokens: Int?
        var completionTokens: Int?
        if let usage = json["usage"] as? [String: Any] {
            promptTokens = usage["prompt_tokens"] as? Int
            completionTokens = usage["completion_tokens"] as? Int
        }

        return ChatResponse(
            content: content,
            finishReason: finishReason,
            promptTokens: promptTokens,
            completionTokens: completionTokens
        )
    }
}

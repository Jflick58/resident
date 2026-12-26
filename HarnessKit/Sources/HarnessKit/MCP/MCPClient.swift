import Foundation

// A client for Model Context Protocol servers over Streamable HTTP: one POST
// per JSON-RPC message, answered either as JSON or as a short event stream.

public enum MCPError: LocalizedError, Sendable, Equatable {
    /// The server answered 401. `challenge` is its WWW-Authenticate header.
    case unauthorized(challenge: String?)
    /// Signing in (again) is the only way forward.
    case needsSignIn(challenge: String?)
    /// The server answered a request with a JSON-RPC error.
    case server(String)
    /// The server could not be reached or answered something that is not MCP.
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized, .needsSignIn: return "This connector needs you to sign in."
        case .server(let message), .transport(let message): return message
        }
    }
}

/// A tool as the server describes it.
public struct MCPToolInfo: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var title: String?
    public var description: String
    public var inputSchema: JSONValue

    public var id: String { name }

    public init(name: String, title: String? = nil, description: String, inputSchema: JSONValue) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// Splits a `text/event-stream` body into the data of each event.
public struct SSEParser: Sendable {
    private var data: [String] = []

    public init() {}

    /// Feeds one line, without its line ending. Returns an event's data when the line completes one.
    public mutating func feed(_ line: String) -> String? {
        if line.isEmpty {
            defer { data = [] }
            return data.isEmpty ? nil : data.joined(separator: "\n")
        }
        if line.hasPrefix("data:") {
            var value = line.dropFirst(5)
            if value.first == " " { value = value.dropFirst() }
            data.append(String(value))
        }
        // Comments and the event, id and retry fields carry nothing this client needs.
        return nil
    }

    /// The event still open when the stream ends, if any.
    public mutating func finish() -> String? { feed("") }
}

/// What one attempt at a tool call came to.
public enum MCPCallStep: Sendable {
    case done(ToolResult)
    /// The server wants answers before it goes on: its requests by name, and a
    /// note of its own to hand back untouched with them.
    case needsInput(requests: [String: JSONValue], state: String?)
}

public actor MCPClient {
    /// The protocol this client speaks when the server does: no session, and every request says who is asking.
    public static let protocolVersion = "2026-07-28"
    /// The protocol for servers that still open with a handshake.
    public static let handshakeVersion = "2025-06-18"

    public let url: URL
    private let session: URLSession
    private let answersForms: Bool
    private var sessionID: String?
    private var negotiatedVersion: String?
    private var nextID = 1

    /// Which of the two ways of talking the server uses, once it has been asked.
    private enum Era { case sessionless, handshake }
    private var era: Era?

    /// What the server calls itself, known after the first request.
    public private(set) var serverName: String?
    /// The server's own notes on how to use its tools, when it gives any.
    public private(set) var instructions: String?

    /// `answersForms` says the app can put a server's question in front of the user,
    /// which a server must know before it asks one.
    public init(url: URL, session: URLSession = .shared, answersForms: Bool = false) {
        self.url = url
        self.session = session
        self.answersForms = answersForms
    }

    private static var clientInfo: JSONValue {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return ["name": "Resident", "version": .string(version ?? "1.0")]
    }

    /// Lists every tool, following the server's paging.
    public func listTools(token: String?) async throws -> [MCPToolInfo] {
        var tools: [MCPToolInfo] = []
        var cursor: String?
        repeat {
            let params: JSONValue = cursor.map { ["cursor": .string($0)] } ?? [:]
            let result = try await request("tools/list", params: params, token: token)
            for tool in result["tools"]?.arrayValue ?? [] {
                guard let name = tool["name"]?.stringValue else { continue }
                let schema = tool["inputSchema"] ?? ["type": "object", "properties": [:]]
                // A tool that marks its parameters for headers wrongly cannot be called as the protocol requires.
                if era == .sessionless, MCPHeaders.parameters(in: schema) == nil { continue }
                tools.append(
                    MCPToolInfo(
                        name: name, title: tool["title"]?.stringValue ?? tool["annotations"]?["title"]?.stringValue,
                        description: tool["description"]?.stringValue ?? "", inputSchema: schema))
            }
            cursor = result["nextCursor"]?.stringValue
        } while cursor != nil && tools.count < 500
        return tools
    }

    /// Calls a tool once. `schema` is the tool's own description of its parameters.
    /// `answers` and `state` are for the second attempt, after the server asked for something.
    public func callTool(
        _ name: String, arguments: JSONValue, schema: JSONValue? = nil, answers: [String: JSONValue]? = nil, state: String? = nil,
        token: String?
    ) async throws -> MCPCallStep {
        var params: [String: JSONValue] = ["name": .string(name), "arguments": arguments]
        if let answers { params["inputResponses"] = .object(answers) }
        if let state { params["requestState"] = .string(state) }
        let result = try await request("tools/call", params: .object(params), token: token, name: name) {
            MCPHeaders.headers(for: schema.flatMap(MCPHeaders.parameters(in:)) ?? [], arguments: arguments)
        }
        if result["resultType"]?.stringValue == "input_required" {
            return .needsInput(requests: result["inputRequests"]?.objectValue ?? [:], state: result["requestState"]?.stringValue)
        }
        var parts: [String] = []
        for item in result["content"]?.arrayValue ?? [] {
            switch item["type"]?.stringValue {
            case "text": if let text = item["text"]?.stringValue { parts.append(text) }
            case "resource":
                if let text = item["resource"]?["text"]?.stringValue { parts.append(text) }
            case "resource_link":
                if let uri = item["uri"]?.stringValue { parts.append(uri) }
            case let other?: parts.append("[\(other) content left out]")
            case nil: break
            }
        }
        if parts.isEmpty, let structured = result["structuredContent"], structured != .null {
            parts.append(structured.jsonString)
        }
        let text = parts.joined(separator: "\n")
        return .done(ToolResult(text.isEmpty ? "(no output)" : text, isError: result["isError"]?.boolValue ?? false))
    }

    /// Sends a request the way this server takes them. A server with sessions has
    /// one started first, and a session it has forgotten is started again once.
    private func request(
        _ method: String, params: JSONValue, token: String?, name: String? = nil,
        parameterHeaders: () -> [(name: String, value: String)] = { [] }
    ) async throws -> JSONValue {
        do {
            if era == nil { try await findEra(token: token) }
            if era == .sessionless {
                return try await send(method, params: params, token: token, sessionless: true, name: name, headers: parameterHeaders())
            }
            for attempt in 0..<2 {
                if negotiatedVersion == nil { try await initialize(token: token) }
                do {
                    return try await send(method, params: params, token: token)
                } catch SessionExpired.expired where attempt == 0 {
                    sessionID = nil
                    negotiatedVersion = nil
                }
            }
            throw MCPError.transport("The server keeps ending the session.")
        } catch let failure as Failure {
            throw failure.asError
        }
    }

    /// Asks the server which protocol it speaks. Every server on the newer one must
    /// answer this, so anything but that answer means the older one.
    private func findEra(token: String?) async throws {
        do {
            let result = try await send("server/discover", params: [:], token: token, sessionless: true, timeout: 20)
            if result["supportedVersions"]?.arrayValue?.contains(.string(Self.protocolVersion)) == true {
                let info = result["_meta"]?["io.modelcontextprotocol/serverInfo"]
                serverName = info?["title"]?.stringValue ?? info?["name"]?.stringValue
                instructions = result["instructions"]?.stringValue
                era = .sessionless
                return
            }
        } catch let error as MCPError {
            // Refused for want of a sign-in says nothing about the protocol: ask again once signed in.
            if case .unauthorized = error { throw error }
        } catch Failure.refused(let status, let detail, let answered) where status >= 500 || answered {
            // A server in trouble, or one that knew the request and turned the caller away, has
            // said nothing about being older: the refusal is the answer, and the next request asks again.
            throw Failure.refused(status: status, detail: detail, answered: answered)
        } catch Failure.refused {
            // Not a request this server knows: an older one.
        }
        era = .handshake
    }

    private func initialize(token: String?) async throws {
        let result = try await send(
            "initialize",
            params: [
                "protocolVersion": .string(Self.handshakeVersion),
                "capabilities": [:],
                "clientInfo": Self.clientInfo,
            ], token: token)
        negotiatedVersion = result["protocolVersion"]?.stringValue ?? Self.handshakeVersion
        serverName = result["serverInfo"]?["title"]?.stringValue ?? result["serverInfo"]?["name"]?.stringValue
        instructions = result["instructions"]?.stringValue
        _ = try await send("notifications/initialized", params: nil, token: token, isNotification: true)
    }

    private enum SessionExpired: Error { case expired }

    /// A request that got no usable answer, before it is put in words for whoever asked.
    private enum Failure: Error {
        case unreachable(String)
        /// `answered` is a refusal that still carried the answer: the server knew the request.
        case refused(status: Int, detail: String, answered: Bool)

        var asError: MCPError {
            switch self {
            case .unreachable(let reason): return .transport("Could not reach the server: \(reason)")
            case .refused(let status, let detail, _):
                return .transport("The server answered \(status). \(detail)".trimmingCharacters(in: .whitespaces))
            }
        }
    }

    private func send(
        _ method: String, params: JSONValue?, token: String?, isNotification: Bool = false, sessionless: Bool = false,
        name: String? = nil, headers: [(name: String, value: String)] = [], timeout: TimeInterval = 60
    ) async throws -> JSONValue {
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if sessionless {
            // No handshake came first, so each request carries what one would have settled.
            var fields = params?.objectValue ?? [:]
            fields["_meta"] = [
                "io.modelcontextprotocol/protocolVersion": .string(Self.protocolVersion),
                "io.modelcontextprotocol/clientInfo": Self.clientInfo,
                "io.modelcontextprotocol/clientCapabilities": answersForms ? ["elicitation": ["form": [:]]] : [:],
            ]
            message["params"] = .object(fields)
        } else if let params {
            message["params"] = params
        }
        let id = nextID
        if !isNotification {
            message["id"] = .int(id)
            nextID += 1
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.httpBody = Data(JSONValue.object(message).jsonString.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if sessionless {
            request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue(method, forHTTPHeaderField: "Mcp-Method")
            if let name { request.setValue(MCPHeaders.encoded(name), forHTTPHeaderField: "Mcp-Name") }
            for header in headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
            // A server that writes to the user, as one asking for approval does, can then use their language.
            let languages = Locale.preferredLanguages.prefix(3)
            if !languages.isEmpty { request.setValue(languages.joined(separator: ", "), forHTTPHeaderField: "Accept-Language") }
        } else {
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            if let negotiatedVersion { request.setValue(negotiatedVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        }

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw Failure.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCPError.transport("The server did not answer over HTTP.")
        }
        if http.statusCode == 401 {
            throw MCPError.unauthorized(challenge: http.value(forHTTPHeaderField: "WWW-Authenticate"))
        }
        if http.statusCode == 404, sessionID != nil, !sessionless { throw SessionExpired.expired }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: try await Self.collect(bytes, limit: 2000), as: UTF8.self)
            // Google refuses with a status and a header and still sends the answer as the
            // body, so the body says why only when it is an error or not an answer at all.
            // Its guide gives one cause for a refusal that carries an answer: the service is
            // off in the project the client ID was made in.
            let parsed = JSONValue(jsonString: body)
            let answered = parsed?["result"] != nil || body.contains("\"result\"")
            let detail =
                parsed?["error"]?["message"]?.stringValue
                ?? http.value(forHTTPHeaderField: "WWW-Authenticate")
                ?? (answered && url.host?.hasSuffix(".googleapis.com") == true
                    ? "This service is not switched on in the Google Cloud project the client ID belongs to. Enable \(url.host ?? "it") there, then try again."
                    : answered
                        ? "It gave no reason. The account or the app may not be allowed to use this service."
                        : body.prefix(200).description)
            throw Failure.refused(status: http.statusCode, detail: detail, answered: answered)
        }
        if !sessionless, let newSession = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = newSession }
        if isNotification { return .null }

        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if contentType.contains("text/event-stream") {
            // Read events until the answer to this request arrives; anything else
            // on the stream (progress, log messages, server requests) is skipped.
            var parser = SSEParser()
            var line: [UInt8] = []
            func match(_ event: String?) throws -> JSONValue? {
                guard let event, let message = JSONValue(jsonString: event) else { return nil }
                return try Self.answer(in: message, id: id)
            }
            do {
                for try await byte in bytes {
                    guard byte == 0x0A else {
                        line.append(byte)
                        continue
                    }
                    if line.last == 0x0D { line.removeLast() }
                    let event = parser.feed(String(decoding: line, as: UTF8.self))
                    line = []
                    if let result = try match(event) { return result }
                }
            } catch let error as MCPError {
                throw error
            } catch {
                throw MCPError.transport("The connection dropped: \(error.localizedDescription)")
            }
            if !line.isEmpty { _ = parser.feed(String(decoding: line, as: UTF8.self)) }
            if let result = try match(parser.finish()) { return result }
            throw MCPError.transport("The server closed the connection without answering.")
        }

        let body = try await Self.collect(bytes, limit: 8_000_000)
        guard let message = JSONValue(jsonString: String(decoding: body, as: UTF8.self)) else {
            throw MCPError.transport("The server's answer was not JSON. Check that the address is an MCP endpoint.")
        }
        for candidate in message.arrayValue ?? [message] {
            if let result = try Self.answer(in: candidate, id: id) { return result }
        }
        throw MCPError.transport("The server's answer did not match the request.")
    }

    /// The result of the response with this id; nil when the message is something else.
    private static func answer(in message: JSONValue, id: Int) throws -> JSONValue? {
        guard message["id"]?.intValue == id, message["method"] == nil else { return nil }
        if let error = message["error"] {
            throw MCPError.server(error["message"]?.stringValue ?? "The server reported an error.")
        }
        return message["result"] ?? .null
    }

    private static func collect(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { break }
            }
        } catch {
            throw MCPError.transport("The connection dropped: \(error.localizedDescription)")
        }
        return data
    }
}

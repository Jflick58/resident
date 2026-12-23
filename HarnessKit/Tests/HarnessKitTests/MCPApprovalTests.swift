import Foundation
import Testing

@testable import HarnessKit

// MARK: A stand-in for a server on the sessionless protocol, which asks before it acts

/// Answers as a server on the 2026-07-28 protocol does: no handshake, a discovery
/// request, and a tool that wants the user's word before it runs.
private final class ApprovalServer: @unchecked Sendable {
    struct Seen {
        var method: String
        var headers: [String: String]
        var body: JSONValue
    }

    /// Google's way of saying its service is off in the caller's project: once signed in,
    /// every request is refused, with the answer it would have given as the body.
    var refusesTheSignedIn = false

    private let lock = NSLock()
    private var requests: [Seen] = []
    var seen: [Seen] { lock.withLock { requests } }
    func seen(_ method: String) -> [Seen] { seen.filter { $0.method == method } }

    private func json(_ value: JSONValue, status: Int = 200) -> (Int, [String: String], Data) {
        (status, ["Content-Type": "application/json"], Data(value.jsonString.utf8))
    }

    func handle(_ request: URLRequest, body: Data) -> (Int, [String: String], Data) {
        guard let message = JSONValue(jsonString: String(decoding: body, as: UTF8.self)) else { return (400, [:], Data()) }
        let method = message["method"]?.stringValue ?? ""
        let id = message["id"] ?? .null
        lock.withLock { requests.append(Seen(method: method, headers: request.allHTTPHeaderFields ?? [:], body: message)) }
        func result(_ value: JSONValue) -> (Int, [String: String], Data) {
            let signedIn = request.value(forHTTPHeaderField: "Authorization") != nil
            return json(["jsonrpc": "2.0", "id": id, "result": value], status: refusesTheSignedIn && signedIn ? 403 : 200)
        }
        func refuse(_ code: Int, _ text: String) -> (Int, [String: String], Data) {
            json(["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(text)]], status: 400)
        }

        // What every request on this protocol must say about itself, in the body and again in the headers.
        let meta = message["params"]?["_meta"]
        guard meta?["io.modelcontextprotocol/protocolVersion"]?.stringValue == "2026-07-28",
            request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2026-07-28",
            request.value(forHTTPHeaderField: "Mcp-Method") == method
        else { return refuse(-32020, "Header missing") }

        switch method {
        case "server/discover":
            return result([
                "resultType": "complete", "supportedVersions": ["2025-06-18", "2026-07-28"], "capabilities": ["tools": [:]],
                "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "calendarstub", "version": "1"]],
                "instructions": "Use list_events for a day.", "ttlMs": 0, "cacheScope": "public",
            ])
        case "tools/list":
            return result([
                "resultType": "complete", "ttlMs": 0, "cacheScope": "public",
                "tools": [
                    ["name": "list_events", "description": "Lists events", "inputSchema": ["type": "object"]],
                    [
                        "name": "create_event", "description": "Creates an event",
                        "inputSchema": [
                            "type": "object",
                            "properties": ["calendarId": ["type": "string", "x-mcp-header": "Calendar"], "summary": ["type": "string"]],
                        ],
                    ],
                    // Marked where the protocol does not allow it, so it cannot be offered.
                    [
                        "name": "broken", "description": "Marks a list",
                        "inputSchema": ["type": "object", "properties": ["ids": ["type": "array", "x-mcp-header": "Ids"]]],
                    ],
                ],
            ])
        case "tools/call":
            let name = message["params"]?["name"]?.stringValue ?? ""
            guard request.value(forHTTPHeaderField: "Mcp-Name") == name else { return refuse(-32020, "Header missing") }
            if name == "list_events" { return result(["resultType": "complete", "content": [["type": "text", "text": "Lunch at 12"]]]) }
            let choice = message["params"]?["inputResponses"]?["approval_choice"]
            if choice == nil {
                guard meta?["io.modelcontextprotocol/clientCapabilities"]?["elicitation"] != nil else {
                    return refuse(-32021, "This action requires user confirmation, which this client does not support.")
                }
                return result([
                    "resultType": "input_required", "requestState": "state-1",
                    "inputRequests": [
                        "approval_choice": [
                            "method": "elicitation/create",
                            "params": [
                                "mode": "form", "message": "**Architecture Review**  \nTue, Oct 20 · 10:00",
                                "requestedSchema": [
                                    "type": "object", "required": ["approval_choice"],
                                    "properties": [
                                        "approval_choice": [
                                            "type": "string", "title": "Allow Resident to use create_event for these recipients?",
                                            "enum": ["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS", "DENY_ONCE"],
                                            "enumNames": ["Allow once", "Always allow this tool", "Don't allow"],
                                        ]
                                    ],
                                ],
                            ],
                        ]
                    ],
                ])
            }
            guard message["params"]?["requestState"]?.stringValue == "state-1" else { return refuse(-32602, "Unbound state") }
            if choice?["action"]?.stringValue == "accept", choice?["content"]?["approval_choice"]?.stringValue != "DENY_ONCE" {
                return result(["resultType": "complete", "content": [["type": "text", "text": "Event created"]]])
            }
            return result([
                "resultType": "complete", "isError": true,
                "content": [["type": "text", "text": "Action canceled. The user declined the confirmation request."]],
            ])
        default:
            return json(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]], status: 404)
        }
    }
}

private final class ApprovalProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var server = ApprovalServer()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let (status, headers, data) = Self.server.handle(request, body: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session(_ server: ApprovalServer) -> URLSession {
        Self.server = server
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApprovalProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private let calendarURL = URL(string: "https://calendar.test/mcp/v1")!

/// Keeps the questions a test was asked, and answers each the same way.
private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MCPQuestion] = []
    var questions: [MCPQuestion] { lock.withLock { stored } }

    func answering(_ answer: @escaping @Sendable (MCPQuestion) -> MCPAnswer) -> MCPAsk {
        { question in
            self.lock.withLock { self.stored.append(question) }
            return answer(question)
        }
    }
}

// MARK: Tests

@Suite(.serialized) struct MCPApprovalTests {
    private let event: JSONValue = ["calendarId": "primary", "summary": "Architecture Review"]

    @Test func aSessionlessServerGetsNoHandshake() async throws {
        let server = ApprovalServer()
        let connection = MCPConnection(url: calendarURL, credentials: nil, session: ApprovalProtocol.session(server))

        let tools = try await connection.listTools()
        #expect(tools.map(\.name) == ["list_events", "create_event"])
        #expect(await connection.serverName == "calendarstub")
        #expect(await connection.instructions == "Use list_events for a day.")
        #expect(try await connection.callTool("list_events", arguments: [:]).text == "Lunch at 12")

        // Asked once which protocol it speaks, and never for a session.
        #expect(server.seen("server/discover").count == 1)
        #expect(server.seen("initialize").isEmpty)
        #expect(server.seen.allSatisfy { $0.headers["Mcp-Session-Id"] == nil })
        let call = try #require(server.seen("tools/call").first)
        #expect(call.body["params"]?["_meta"]?["io.modelcontextprotocol/clientInfo"]?["name"]?.stringValue == "Resident")
    }

    @Test func aCallThatNeedsApprovalAsksAndGoesAgain() async throws {
        let server = ApprovalServer()
        let asked = Asked()
        let connection = MCPConnection(
            url: calendarURL, credentials: nil, session: ApprovalProtocol.session(server), name: "Google Calendar",
            ask: asked.answering { _ in .accept(["approval_choice": "ALLOW_ONCE"]) })

        let result = try await connection.callTool(
            "create_event", arguments: event,
            schema: ["type": "object", "properties": ["calendarId": ["type": "string", "x-mcp-header": "Calendar"]]])
        #expect(result.text == "Event created")
        #expect(!result.isError)

        // The user saw the server's own words and its own choices, in its order.
        let question = try #require(asked.questions.first)
        #expect(asked.questions.count == 1)
        #expect(question.server == "Google Calendar")
        #expect(question.host == "calendar.test")
        #expect(question.tool == "create_event")
        #expect(question.message.hasPrefix("**Architecture Review**"))
        let choice = try #require(question.soleChoice)
        #expect(choice.field.title == "Allow Resident to use create_event for these recipients?")
        #expect(choice.options.map(\.label) == ["Allow once", "Always allow this tool", "Don't allow"])
        #expect(choice.options.map(\.value) == ["ALLOW_ONCE", "ALLOW_TOOL_ALWAYS", "DENY_ONCE"])

        // The second attempt is the first again, with the answer and the server's note beside it.
        let calls = server.seen("tools/call")
        #expect(calls.count == 2)
        #expect(calls[0].body["params"]?["_meta"]?["io.modelcontextprotocol/clientCapabilities"] == ["elicitation": ["form": [:]]])
        #expect(calls[0].body["params"]?["requestState"] == nil)
        #expect(calls[1].body["params"]?["arguments"] == event)
        #expect(calls[1].body["params"]?["requestState"] == "state-1")
        #expect(
            calls[1].body["params"]?["inputResponses"]
                == ["approval_choice": ["action": "accept", "content": ["approval_choice": "ALLOW_ONCE"]]])
        #expect(calls[1].body["id"] != calls[0].body["id"])
        #expect(calls.allSatisfy { $0.headers["Mcp-Name"] == "create_event" && $0.headers["Mcp-Param-Calendar"] == "primary" })
    }

    @Test func aRefusalStopsTheCallAndTheModelIsToldNotToTryAgain() async throws {
        let server = ApprovalServer()
        let connection = MCPConnection(
            url: calendarURL, credentials: nil, session: ApprovalProtocol.session(server), ask: Asked().answering { _ in .cancel })

        let result = try await connection.callTool("create_event", arguments: event)
        #expect(result.isError)
        #expect(result.text.hasPrefix("Action canceled."))
        #expect(result.text.contains("Do not try it again"))
        #expect(server.seen("tools/call").last?.body["params"]?["inputResponses"] == ["approval_choice": ["action": "cancel"]])
    }

    @Test func withNoWayToAskTheServerIsNotToldThereIsOne() async throws {
        let server = ApprovalServer()
        let connection = MCPConnection(url: calendarURL, credentials: nil, session: ApprovalProtocol.session(server))

        await #expect(throws: MCPError.transport("The server answered 400. This action requires user confirmation, which this client does not support.")) {
            try await connection.callTool("create_event", arguments: event)
        }
        #expect(server.seen("tools/call").first?.body["params"]?["_meta"]?["io.modelcontextprotocol/clientCapabilities"] == [:])
    }

    @Test func aGoogleServiceThatIsOffSaysWhereToSwitchItOn() async throws {
        let server = ApprovalServer()
        server.refusesTheSignedIn = true
        let google = MCPClient(url: URL(string: "https://calendarmcp.googleapis.com/mcp/v1")!, session: ApprovalProtocol.session(server))
        let refusal = await #expect(throws: MCPError.self) { _ = try await google.listTools(token: "signed-in") }
        #expect(refusal?.localizedDescription.contains("403") == true)
        #expect(refusal?.localizedDescription.contains("Enable calendarmcp.googleapis.com") == true)

        // Signed out, the same server lists its tools, as Google's do.
        #expect(try await google.listTools(token: nil).count == 2)

        // Anyone else's refusal is not given Google's reason.
        let other = MCPClient(url: calendarURL, session: ApprovalProtocol.session(server))
        let plain = await #expect(throws: MCPError.self) { _ = try await other.listTools(token: "signed-in") }
        #expect(plain?.localizedDescription.contains("It gave no reason") == true)
    }

    @Test func readsEveryKindOfFormTheProtocolAllows() throws {
        let request: JSONValue = [
            "method": "elicitation/create",
            "params": [
                "message": "Tell us about the trip",
                "requestedSchema": [
                    "type": "object", "required": ["seats", "name"],
                    "properties": [
                        "name": ["type": "string", "title": "Your name", "description": "As on the ticket"],
                        "seats": ["type": "integer", "minimum": 1, "maximum": 4, "default": 2],
                        "window": ["type": "boolean", "default": true],
                        "class": ["type": "string", "oneOf": [["const": "Y", "title": "Economy"], ["const": "J", "title": "Business"]]],
                        "meals": [
                            "type": "array", "minItems": 1, "maxItems": 2,
                            "items": ["anyOf": [["const": "v", "title": "Vegetarian"], ["const": "k", "title": "Kosher"]]],
                        ],
                        "notes": ["type": "object"],
                    ],
                ],
            ],
        ]
        let question = try #require(MCPQuestion(request: request, server: "Trips", host: "trips.test", tool: "book"))
        // What must be answered comes first; a part that is no flat field is left out when it is optional.
        #expect(question.fields.map(\.key) == ["seats", "name", "class", "meals", "window"])
        #expect(question.soleChoice == nil)
        #expect(question.fields[0].kind == .number(whole: true, range: 1...4))
        #expect(question.fields[1].title == "Your name")
        #expect(question.fields[2].kind == .choice([.init(value: "Y", label: "Economy"), .init(value: "J", label: "Business")]))
        #expect(question.fields[3].kind == .choices([.init(value: "v", label: "Vegetarian"), .init(value: "k", label: "Kosher")], atLeast: 1, atMost: 2))
        #expect(question.initialValues == ["seats": 2, "window": true])

        #expect(question.problem(with: ["seats": 2]) == "Your name is needed.")
        #expect(question.problem(with: ["seats": 9, "name": "Ada"]) == "seats must be between 1 and 4.")
        #expect(question.problem(with: ["seats": 2, "name": "Ada", "meals": ["v", "k", "x"]]) == "Pick at most 2 for meals.")
        #expect(question.problem(with: ["seats": 2, "name": "Ada"]) == nil)
        #expect(question.content(from: ["seats": .string("3"), "name": "Ada", "class": ""]) == ["seats": 3, "name": "Ada"])

        // A form that needs something this app cannot show is not shown at all.
        let nested: JSONValue = [
            "method": "elicitation/create",
            "params": ["requestedSchema": ["type": "object", "required": ["where"], "properties": ["where": ["type": "object"]]]],
        ]
        #expect(MCPQuestion(request: nested, server: "Trips", host: "trips.test", tool: "book") == nil)
        // Nor is a request to open a page, or to write with the model.
        #expect(MCPQuestion(request: ["method": "elicitation/create", "params": ["mode": "url", "url": "https://x.test"]], server: "", host: "", tool: "") == nil)
        #expect(MCPQuestion(request: ["method": "sampling/createMessage", "params": [:]], server: "", host: "", tool: "") == nil)
    }

    @Test func writesHeaderValuesAsTheProtocolSays() {
        #expect(MCPHeaders.encoded("us-west1") == "us-west1")
        #expect(MCPHeaders.encoded("Hello, 世界") == "=?base64?SGVsbG8sIOS4lueVjA==?=")
        #expect(MCPHeaders.encoded(" padded ") == "=?base64?IHBhZGRlZCA=?=")
        #expect(MCPHeaders.encoded("line1\nline2") == "=?base64?bGluZTEKbGluZTI=?=")
        #expect(MCPHeaders.encoded("=?base64?literal?=") == "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=")
    }

    @Test func repeatsMarkedParametersInHeaders() throws {
        let schema: JSONValue = [
            "type": "object",
            "properties": [
                "region": ["type": "string", "x-mcp-header": "Region"],
                "limit": ["type": "integer", "x-mcp-header": "Limit"],
                "dryRun": ["type": "boolean", "x-mcp-header": "Dry-Run"],
                "target": ["type": "object", "properties": ["tenant": ["type": "string", "x-mcp-header": "Tenant"]]],
                "query": ["type": "string"],
            ],
        ]
        let parameters = try #require(MCPHeaders.parameters(in: schema))
        let headers = MCPHeaders.headers(
            for: parameters, arguments: ["region": "us-west1", "limit": 42, "dryRun": false, "target": ["tenant": "café"], "query": "x"])
        #expect(
            Dictionary(uniqueKeysWithValues: headers.map { ($0.name, $0.value) }) == [
                "Mcp-Param-Region": "us-west1", "Mcp-Param-Limit": "42", "Mcp-Param-Dry-Run": "false",
                "Mcp-Param-Tenant": "=?base64?Y2Fmw6k=?=",
            ])
        // A parameter the call leaves out, or gives as nothing, has no header.
        #expect(MCPHeaders.headers(for: parameters, arguments: ["region": nil, "query": "x"]).isEmpty)

        // Marks the protocol does not allow: on a list, inside a list's items, a fraction, a name twice, an empty name.
        let bad: [JSONValue] = [
            ["properties": ["ids": ["type": "array", "x-mcp-header": "Ids"]]],
            ["properties": ["rows": ["type": "array", "items": ["type": "object", "properties": ["id": ["type": "string", "x-mcp-header": "Id"]]]]]],
            ["properties": ["ratio": ["type": "number", "x-mcp-header": "Ratio"]]],
            ["properties": ["a": ["type": "string", "x-mcp-header": "Same"], "b": ["type": "string", "x-mcp-header": "same"]]],
            ["properties": ["a": ["type": "string", "x-mcp-header": ""]]],
        ]
        for schema in bad { #expect(MCPHeaders.parameters(in: schema) == nil) }
        // A parameter that happens to be called by the mark's name is only a parameter.
        #expect(MCPHeaders.parameters(in: ["properties": ["x-mcp-header": ["type": "string"]]]) == [])
    }
}

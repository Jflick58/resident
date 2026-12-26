import Foundation
import Testing

@testable import HarnessKit

struct EchoTool: Tool {
    var spec: ToolSpec {
        ToolSpec(name: "echo", description: "Echo", parameters: ["type": "object"])
    }
    func call(_ arguments: JSONValue) async -> ToolResult {
        ToolResult("echo: " + (arguments["text"]?.stringValue ?? ""))
    }
}

struct BigTool: Tool {
    var spec: ToolSpec { ToolSpec(name: "big", description: "Big", parameters: ["type": "object"]) }
    func call(_ arguments: JSONValue) async -> ToolResult {
        ToolResult(String(repeating: "x", count: 50_000))
    }
}

func collect(_ stream: AsyncThrowingStream<AgentEvent, Error>) async throws -> [AgentEvent] {
    var events: [AgentEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

extension Array where Element == AgentEvent {
    var assistantMessages: [Message] {
        compactMap { if case .assistantMessage(let message) = $0 { return message } else { return nil } }
    }
    var toolMessages: [Message] {
        compactMap { if case .toolFinished(let message) = $0 { return message } else { return nil } }
    }
    var stop: StopReason? {
        compactMap { if case .finished(let reason) = $0 { return reason } else { return nil } }.last
    }
}

@Suite struct AgentLoopTests {
    @Test func answersWithoutTools() async throws {
        let provider = ScriptedProvider(turns: [.init(reasoning: "hmm", text: "Hello there.")])
        let events = try await collect(Agent(provider: provider).run(messages: [.user("hi")]))
        #expect(events.assistantMessages.count == 1)
        #expect(events.assistantMessages[0].text == "Hello there.")
        #expect(events.assistantMessages[0].reasoning == "hmm")
        #expect(events.stop == .stop)
    }

    @Test func runsToolThenAnswers() async throws {
        let provider = ScriptedProvider(turns: [
            .init(toolCalls: [ToolCall(name: "echo", arguments: ["text": "ping"])]),
            .init(text: "Done."),
        ])
        let events = try await collect(
            Agent(provider: provider, tools: [EchoTool()]).run(messages: [.user("go")]))
        #expect(events.toolMessages.map(\.text) == ["echo: ping"])
        #expect(events.assistantMessages.last?.text == "Done.")
        #expect(events.stop == .stop)
    }

    @Test func toolResultIsSentBackToModel() async throws {
        let provider = ScriptedProvider { request in
            if let last = request.messages.last, last.role == .tool {
                return .init(text: "Tool said: \(last.text)")
            }
            return .init(toolCalls: [ToolCall(id: "c1", name: "echo", arguments: ["text": "a"])])
        }
        let events = try await collect(
            Agent(provider: provider, tools: [EchoTool()]).run(messages: [.user("go")]))
        #expect(events.assistantMessages.last?.text == "Tool said: echo: a")
        #expect(events.toolMessages.first?.toolCallID == "c1")
    }

    @Test func unknownToolBecomesErrorResult() async throws {
        let provider = ScriptedProvider(turns: [
            .init(toolCalls: [ToolCall(name: "nope", arguments: [:])]),
            .init(text: "Sorry."),
        ])
        let events = try await collect(
            Agent(provider: provider, tools: [EchoTool()]).run(messages: [.user("go")]))
        let result = try #require(events.toolMessages.first)
        #expect(result.isError)
        #expect(result.text.contains("echo"))
    }

    @Test func stopsAtStepLimitWithoutTools() async throws {
        // A model that always asks for a tool when it has any.
        let provider = ScriptedProvider { request in
            request.tools.isEmpty
                ? .init(text: "Final answer.")
                : .init(toolCalls: [ToolCall(name: "echo", arguments: ["text": .string(UUID().uuidString)])])
        }
        let events = try await collect(
            Agent(provider: provider, tools: [EchoTool()], maxSteps: 3).run(messages: [.user("go")]))
        #expect(events.toolMessages.count == 2)
        #expect(events.assistantMessages.last?.text == "Final answer.")
        // The turn says it was the limit that ended it, so the app can offer to carry on.
        #expect(events.stop == .steps)
        // One that ends by itself on its last step with nothing pending is simply over.
        let done = ScriptedProvider(turns: [.init(toolCalls: [ToolCall(name: "echo", arguments: ["text": "a"])]), .init(text: "Done.")])
        #expect(try await collect(Agent(provider: done, tools: [EchoTool()], maxSteps: 3).run(messages: [.user("go")])).stop == .stop)
    }

    @Test func theModelIsToldHowManyCallsItHasLeftWhileItCanStillAct() async throws {
        // A model that calls a tool for as long as it is let.
        let provider = ScriptedProvider { request in
            request.messages.last?.text.contains("no tool calls left") ?? false
                ? .init(text: "Here is what I found, and what is still to do.")
                : .init(toolCalls: [ToolCall(name: "echo", arguments: ["text": .string(UUID().uuidString)])])
        }
        // Thirteen steps: twelve that may call a tool, then the answer.
        let events = try await collect(Agent(provider: provider, tools: [EchoTool()], maxSteps: 13).run(messages: [.user("go")]))
        let results = events.toolMessages.map(\.text)
        #expect(results.count == 12)
        let noted = results.indices.filter { results[$0].contains("tool calls left") }
        // Told when a third are left and again at three, at the end of the result it has just read, and not otherwise.
        #expect(noted == [7, 8])
        #expect(results[7].hasSuffix("\n[You have 4 tool calls left in this turn.]"))
        #expect(results[8].hasSuffix("\n[You have 3 tool calls left in this turn. If they are not enough to finish, answer and say what is still to do.]"))
        #expect(events.assistantMessages.last?.text == "Here is what I found, and what is still to do.")

        // Carried on, the turn starts its count again, so what it was told goes. Earlier turns are left as they are.
        let call = ToolCall(name: "echo", arguments: [:])
        let earlier = Message.tool("old\n" + Agent.callsLeftNote(3, of: 7)!, call: call)
        let kept = Agent.withoutCallsLeftNotes(
            [earlier, .user("go")] + events.toolMessages + [.assistant("Here is what I found, and what is still to do.")])
        #expect(kept[0].text == earlier.text)
        #expect(!kept.dropFirst().contains { $0.text.contains("tool calls left") })
        #expect(kept[9].text == String(results[7].prefix { $0 != "\n" }) && kept.count == 15)

        // A short turn is told once, at three.
        #expect(Agent.callsLeftNote(3, of: 7) != nil)
        #expect(([1, 2] + Array(4...7)).allSatisfy { Agent.callsLeftNote($0, of: 7) == nil })
        #expect(Agent.callsLeftNote(8, of: 25) != nil && Agent.callsLeftNote(9, of: 25) == nil && Agent.callsLeftNote(2, of: 25) == nil)
        // Out of calls, it is told the turn is over and not the job.
        #expect(Agent.outOfCalls.contains("what is still to do") && Agent.outOfCalls.contains("The user can tell you to go on."))
    }

    @Test func wrapsUpWhenOutOfTimeWithToolsStillDeclared() async throws {
        // A model that keeps calling tools until told it has none left, and then answers.
        let provider = ScriptedProvider { request in
            let told = request.messages.last?.text.contains("no tool calls left") ?? false
            // The tools are still declared on the last step, so the start of the prompt is unchanged.
            return told
                ? .init(text: request.tools.isEmpty ? "Answered without tools." : "Answered in time.")
                : .init(toolCalls: [ToolCall(name: "echo", arguments: ["text": .string(UUID().uuidString)])])
        }
        var agent = Agent(provider: provider, tools: [EchoTool()], maxSteps: 8)
        agent.deadline = Date().addingTimeInterval(-1)
        let events = try await collect(agent.run(messages: [.user("go")]))
        // The first step always runs; the next one is the last.
        #expect(events.toolMessages.count == 1)
        #expect(events.assistantMessages.last?.text == "Answered in time.")
    }

    @Test func repeatedIdenticalCallIsRefused() async throws {
        let provider = ScriptedProvider { request in
            request.tools.isEmpty
                ? .init(text: "ok")
                : .init(toolCalls: [ToolCall(name: "echo", arguments: ["text": "same"])])
        }
        let events = try await collect(
            Agent(provider: provider, tools: [EchoTool()], maxSteps: 5).run(messages: [.user("go")]))
        let results = events.toolMessages
        #expect(results.count == 4)
        #expect(!results[1].isError)
        #expect(results[2].isError)
    }

    @Test func recoversWhenModelOnlyThinks() async throws {
        struct OverthinkingProvider: ModelProvider {
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
                AsyncThrowingStream { continuation in
                    if request.options.thinking == .off {
                        continuation.yield(.text("It is 4."))
                        continuation.yield(.finished(.stop, nil))
                    } else {
                        continuation.yield(.reasoning("Hmm, let me think about this at length"))
                        continuation.yield(.finished(.length, nil))
                    }
                    continuation.finish()
                }
            }
        }
        let events = try await collect(
            Agent(provider: OverthinkingProvider(), options: .init(thinking: .medium)).run(messages: [.user("2+2?")]))
        #expect(events.assistantMessages.count == 1)
        #expect(events.assistantMessages[0].text == "It is 4.")
        #expect(events.assistantMessages[0].reasoning.contains("at length"))
        #expect(events.stop == .stop)
    }

    @Test func longToolResultIsClipped() async throws {
        let provider = ScriptedProvider(turns: [
            .init(toolCalls: [ToolCall(name: "big", arguments: [:])]),
            .init(text: "ok"),
        ])
        let events = try await collect(
            Agent(provider: provider, tools: [BigTool()], maxToolResultCharacters: 1000)
                .run(messages: [.user("go")]))
        let text = try #require(events.toolMessages.first?.text)
        #expect(text.count < 1100)
        #expect(text.contains("Part 1 of"))
    }

    @Test func longTextIsReadAPartAtATime() async throws {
        struct FileTool: Tool {
            var spec: ToolSpec { ToolSpec(name: "file", description: "File", parameters: ["type": "object"]) }
            func call(_ arguments: JSONValue) async -> ToolResult {
                ToolResult((1...60).map { "line \($0) of the file" }.joined(separator: "\n"))
            }
        }
        // The model asks for the same file four times, once with another argument.
        let provider = ScriptedProvider { request in
            let asked = request.messages.filter { $0.role == .tool }.count
            return asked < 4
                ? .init(toolCalls: [ToolCall(name: "file", arguments: asked == 1 ? ["ref": "main"] : [:])])
                : .init(text: "ok")
        }
        let events = try await collect(
            Agent(provider: provider, tools: [FileTool()], maxToolResultCharacters: 700).run(messages: [.user("go")]))
        let results = events.toolMessages.map(\.text)
        #expect(results.count == 4)
        #expect(results[0].hasPrefix("line 1 of the file"))
        #expect(results[0].contains("Part 1 of 3"))
        #expect(results[0].contains("make this same call again"))
        // Each part starts where the last one ended, on a whole line.
        #expect(results[1].contains("Part 2 of 3"))
        #expect(results[2].contains("Part 3 of 3"))
        #expect(results[2].contains("line 60 of the file"))
        let body = results.prefix(3).map { $0.components(separatedBy: "\n[Part")[0] }.joined()
        #expect(body == (1...60).map { "line \($0) of the file" }.joined(separator: "\n"))
        #expect(results[3].contains("read all 3 parts"))
        #expect(!events.toolMessages.contains { $0.isError })
    }

    @Test func emptyAnswerAfterSecondTryIsExplained() async throws {
        struct OnlyThinks: ModelProvider {
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield(.reasoning("Still thinking"))
                    continuation.yield(.finished(.length, nil))
                    continuation.finish()
                }
            }
        }
        let events = try await collect(Agent(provider: OnlyThinks()).run(messages: [.user("go")]))
        #expect(events.assistantMessages.last?.text.contains("could not finish") == true)
    }
}

@Suite struct VisualWireTests {
    /// Markup long enough to matter, with a run that cannot appear in a placeholder.
    static let markup = "<svg><rect x=\"1\"/></svg>" + String(repeating: "x", count: 20_000)

    /// The call named `name` the wire copy of `messages` carries.
    private func wireCall(_ messages: [Message], _ name: String) -> ToolCall? {
        messages.compactMap { message in message.toolCalls.first { $0.name == name } }.first
    }

    @Test func theProviderSeesAPlaceholderNotTheMarkup() async throws {
        var requests: [GenerationRequest] = []
        let provider = ScriptedProvider { request in
            requests.append(request)
            return request.messages.contains { $0.role == .tool }
                ? .init(text: "Done.")
                : .init(toolCalls: [
                    ToolCall(
                        id: "v1", name: "show_visual",
                        arguments: [
                            "content": .string(Self.markup), "kind": .string("svg"), "title": .string("Chart"),
                        ]),
                    ToolCall(id: "e1", name: "echo", arguments: ["text": "ping"]),
                ])
        }
        let events = try await collect(
            Agent(provider: provider, tools: [EchoTool()]).run(messages: [.user("draw")]))
        #expect(events.stop == .stop)
        // The second request carries the assistant message from the first turn.
        let wire = try #require(requests.dropFirst().first)
        let visual = try #require(wireCall(wire.messages, "show_visual"))
        let content = try #require(visual.arguments["content"]?.stringValue)
        #expect(content.hasPrefix("[svg markup of \(Self.markup.count) characters, shown to the user]"))
        // The markup itself is gone from the wire, in every argument encoding.
        #expect(!wire.messages.flatMap { $0.toolCalls }.map(\.arguments).map(\.jsonString).joined().contains(String(repeating: "x", count: 100)))
        // What identifies the call stays: kind, title and the call's own name and id.
        #expect(visual.arguments["kind"]?.stringValue == "svg")
        #expect(visual.arguments["title"]?.stringValue == "Chart")
        #expect(visual.name == "show_visual" && visual.id == "v1")
        // Other tools' calls are untouched.
        let echo = try #require(wireCall(wire.messages, "echo"))
        #expect(echo.arguments["text"]?.stringValue == "ping")
        // The emitted message, and so what the app saves and renders, keeps the raw markup.
        let saved = try #require(events.assistantMessages.first { $0.toolCalls.contains { $0.name == "show_visual" } })
        #expect(wireCall([saved], "show_visual")?.arguments["content"]?.stringValue == Self.markup)
    }

    @Test func markupFromPastTurnsIsReplacedToo() async throws {
        final class Seen: @unchecked Sendable { var messages: [Message] = [] }
        let seen = Seen()
        let provider = ScriptedProvider { request in
            seen.messages = request.messages
            return .init(text: "ok")
        }
        let call = ToolCall(
            name: "show_visual",
            arguments: ["content": .string(Self.markup), "kind": .string("html"), "title": .string("Page")])
        let history: [Message] = [
            .system("s"), .user("draw"), .assistant("here", toolCalls: [call]), .tool("shown", call: call),
            .user("thanks"),
        ]
        _ = try await collect(Agent(provider: provider).run(messages: history))
        let visual = try #require(wireCall(seen.messages, "show_visual"))
        #expect(visual.arguments["content"]?.stringValue == "[html markup of \(Self.markup.count) characters, shown to the user]")
    }

    @Test func placeholderKeepsABigVisualInsideTheBudget() {
        let markup = String(repeating: "x", count: 60_000)
        let transcript: [Message] = [
            .system("s"), .user("draw"),
            .assistant("", toolCalls: [ToolCall(name: "show_visual", arguments: ["content": .string(markup), "title": "T"])]),
        ]
        func tokens(_ list: [Message]) -> Int { list.reduce(0) { $0 + ContextBudget.estimateTokens($1) } }
        // One visual alone outweighs the budget, so the raw transcript would push
        // whole turns out. The wire copy it is fitted with does not.
        #expect(tokens(transcript) > 12_000)
        let wire = Agent.wireTranscript(transcript)
        #expect(tokens(wire) < 1_000)
        #expect(ContextBudget.fit(wire, budgetTokens: 12_000) == wire)
        // The transformation is a copy: the transcript the app saved is untouched.
        #expect(transcript[2].toolCalls.first?.arguments["content"]?.stringValue == markup)
    }

    @Test func wireCopyLeavesOtherCallsAlone() {
        let messages: [Message] = [
            .system("s"), .user("go"),
            .assistant(
                "two calls",
                toolCalls: [
                    ToolCall(name: "echo", arguments: ["text": "ping"]),
                    ToolCall(name: "show_visual", arguments: ["content": .int(7)]),
                    ToolCall(name: "unreadable_tool_call", arguments: ["reason": "bad format"]),
                ]),
        ]
        let wire = Agent.wireTranscript(messages)
        #expect(wire[2].toolCalls == messages[2].toolCalls)
    }
}

@Suite struct ContextBudgetTests {
    @Test func leavesShortTranscriptAlone() {
        let messages: [Message] = [.system("s"), .user("hi"), .assistant("hello")]
        #expect(ContextBudget.fit(messages, budgetTokens: 1000) == messages)
    }

    @Test func shortensOldToolResultsFirst() {
        let call = ToolCall(id: "1", name: "t", arguments: [:])
        let messages: [Message] = [
            .system("s"), .user("first"), .assistant("", toolCalls: [call]),
            .tool(String(repeating: "a", count: 8000), call: call), .assistant("answer"),
            .user("second"),
        ]
        let fitted = ContextBudget.fit(messages, budgetTokens: 500)
        #expect(fitted.count == messages.count)
        #expect(fitted[3].text.count < 300)
        #expect(fitted.last?.text == "second")
    }

    @Test func dropsOldestTurnsButKeepsSystemAndLatestUser() {
        var messages: [Message] = [.system("system prompt")]
        for index in 0..<20 {
            messages.append(.user("question \(index) " + String(repeating: "q", count: 400)))
            messages.append(.assistant("answer \(index) " + String(repeating: "a", count: 400)))
        }
        messages.append(.user("latest"))
        let fitted = ContextBudget.fit(messages, budgetTokens: 800)
        #expect(fitted.first?.role == .system)
        #expect(fitted.last?.text == "latest")
        #expect(fitted.count < messages.count)
        #expect(fitted.reduce(0) { $0 + ContextBudget.estimateTokens($1) } <= 800)
        // The first kept non-system message starts a turn.
        #expect(fitted[1].role == .user)
    }
}

@Suite struct PromptBuilderTests {
    @Test func includesDateAndMemory() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 1_794_614_400)  // 2026-11-14
        let prompt = PromptBuilder.systemPrompt(
            preset: .assistant, memory: "- Lives in Lisbon", date: date, calendar: calendar)
        #expect(prompt.contains("14 November 2026"))
        #expect(prompt.contains("Lives in Lisbon"))
    }

    @Test func omitsMemorySectionWhenEmpty() {
        let prompt = PromptBuilder.systemPrompt(preset: .chat, memory: "  \n")
        #expect(!prompt.contains("What you know about the user"))
    }

    @Test func builtInPromptsAreSmall() {
        for preset in HarnessPreset.builtIns {
            let prompt = PromptBuilder.systemPrompt(preset: preset, memory: "")
            #expect(ContextBudget.estimateTokens(prompt) < 300, "\(preset.name)")
        }
    }

    @Test func promptSaysNothingAboutParticularTools() {
        var preset = HarnessPreset.assistant
        preset.tools = [.webSearch, .fetchPage, .runJavaScript, .saveMemory]
        let prompt = PromptBuilder.systemPrompt(preset: preset, memory: "")
        for tool in BuiltInTool.allCases { #expect(!prompt.contains(tool.rawValue)) }
    }

    @Test func promptSaysKeepingMemoryIsTheAgentsJob() {
        var preset = HarnessPreset.assistant
        let empty = PromptBuilder.systemPrompt(preset: preset, memory: "")
        #expect(empty.contains("Keeping it up is your job") && empty.contains("Nothing yet."))
        #expect(PromptBuilder.systemPrompt(preset: preset, memory: "- Vegetarian").hasSuffix("What you know about the user:\n- Vegetarian"))
        // Memory switched off in the agent: nothing about keeping it, and nothing that is saved.
        preset.tools = [.webSearch]
        let off = PromptBuilder.systemPrompt(preset: preset, memory: "- Vegetarian")
        #expect(!off.contains("your job") && !off.contains("Vegetarian") && !off.contains("know about the user"))
    }
}

@Suite struct OutputCleanerTests {
    @Test func leavesCleanTextAlone() {
        #expect(OutputCleaner.clean(text: " Hello. ", reasoning: "r") == .init(reasoning: "r", text: "Hello."))
    }

    @Test func treatsTextBeforeBareCloseTagAsThinking() {
        let cleaned = OutputCleaner.clean(text: "Okay, the user asked.\n</think>\n\nIt is 4.")
        #expect(cleaned == .init(reasoning: "Okay, the user asked.", text: "It is 4."))
    }

    @Test func dropsRepeatedFinalAnswerBlock() {
        let cleaned = OutputCleaner.clean(text: "The result is **7**.\n\n<final_answer>\n7\n</final_answer>")
        #expect(cleaned.text == "The result is **7**.")
    }

    @Test func unwrapsFinalAnswerThatIsTheOnlyAnswer() {
        #expect(OutputCleaner.clean(text: "<final_answer>\n42\n</final_answer>").text == "42")
        // Still streaming: the closing tag has not arrived yet.
        #expect(OutputCleaner.clean(text: "<final_answer>\n4").text == "4")
    }

    @Test func agentAppliesCleaning() async throws {
        let provider = ScriptedProvider(turns: [.init(text: "thinking aloud </think> Done.")])
        let events = try await collect(Agent(provider: provider).run(messages: [.user("hi")]))
        #expect(events.assistantMessages.first?.text == "Done.")
        #expect(events.assistantMessages.first?.reasoning == "thinking aloud")
    }
}

@Suite struct TurnInProgressBudgetTests {
    private func tokens(_ list: [Message]) -> Int { list.reduce(0) { $0 + ContextBudget.estimateTokens($1) } }

    /// One turn of `steps` calls, each answered with `characters` of plain text.
    private func chain(steps: Int, characters: Int) -> [Message] {
        var messages: [Message] = [.system("s"), .user("find it")]
        for step in 0..<steps {
            let call = ToolCall(id: "\(step)", name: "read", arguments: ["page": .string("\(step)")])
            messages.append(.assistant("", toolCalls: [call]))
            messages.append(.tool("step \(step) " + String(repeating: "a", count: characters), call: call))
        }
        return messages
    }

    @Test func aLongChainGivesUpItsEarlierResultsAndKeepsTheLatest() {
        let messages = chain(steps: 6, characters: 6000)
        let fitted = ContextBudget.fit(messages, budgetTokens: 4000)
        #expect(fitted.count == messages.count)
        #expect(tokens(fitted) <= 4000)
        // The result the model has not answered yet is whole.
        #expect(fitted.last?.text == messages.last?.text)
        for index in stride(from: 3, to: fitted.count - 1, by: 2) {
            #expect(fitted[index].text.count < 700)
            #expect(fitted[index].text.hasPrefix("step \((index - 3) / 2) "))
            #expect(fitted[index].text.contains("shortened"))
        }
        // The calls themselves are untouched: the model can see what it already did.
        #expect(fitted.map(\.toolCalls) == messages.map(\.toolCalls))
    }

    @Test func aChainThatFitsIsLeftAlone() {
        let messages = chain(steps: 3, characters: 2000)
        #expect(ContextBudget.fit(messages, budgetTokens: 4000) == messages)
    }

    @Test func earlierTurnsGoBeforeTheTurnInProgressIsTouched() {
        let old = ToolCall(id: "old", name: "read", arguments: [:])
        var messages: [Message] = [
            .system("s"), .user("before"), .assistant("", toolCalls: [old]),
            .tool(String(repeating: "b", count: 6000), call: old), .assistant("done"),
        ]
        messages += chain(steps: 2, characters: 6000).dropFirst()
        let fitted = ContextBudget.fit(messages, budgetTokens: 3400)
        #expect(tokens(fitted) <= 3400)
        // Both results of the turn in progress are whole; the room came from the turn before it.
        #expect(fitted.filter { $0.role == .tool && $0.text.count > 6000 }.count == 2)
    }

    @Test func theSameChainIsShortenedTheSameWayAtTheNextStep() {
        // What was shortened at one step reads the same at the next, so a model on the device
        // does not read the start of the turn again.
        let five = ContextBudget.fit(chain(steps: 5, characters: 6000), budgetTokens: 4000)
        let six = ContextBudget.fit(chain(steps: 6, characters: 6000), budgetTokens: 4000)
        #expect(six.prefix(9).map(\.text) == five.prefix(9).map(\.text))
        #expect(five[3].text.count < 700)
    }

    @Test func aListKeepsWhatIdentifiesItsItems() {
        let items = (0..<12).map { "{\"id\":\"doc-\($0)\",\"body\":\"\(String(repeating: "x", count: 500))\"}" }.joined(separator: ",")
        let call = ToolCall(id: "0", name: "search", arguments: [:])
        var messages: [Message] = [.system("s"), .user("find it"), .assistant("", toolCalls: [call]), .tool("[\(items)]", call: call)]
        messages += chain(steps: 2, characters: 6000).dropFirst(2)
        let fitted = ContextBudget.fit(messages, budgetTokens: 2500)
        #expect(fitted[3].text.count < 700)
        #expect(fitted[3].text.contains("doc-0"))
    }

    @Test func everyStepOfALongChainFitsTheRoomLeftByTheTools() async throws {
        struct PageTool: Tool {
            var spec: ToolSpec {
                ToolSpec(name: "page", description: String(repeating: "Reads a page. ", count: 100), parameters: ["type": "object"])
            }
            func call(_ arguments: JSONValue) async -> ToolResult {
                let number = arguments["number"]?.stringValue ?? "?"
                return ToolResult("page \(number) " + String(repeating: "p", count: 5000))
            }
        }
        var requests: [GenerationRequest] = []
        let provider = ScriptedProvider { request in
            requests.append(request)
            let read = request.messages.filter { $0.role == .tool }.count
            return read < 6
                ? .init(toolCalls: [ToolCall(id: "c\(read)", name: "page", arguments: ["number": .string("\(read)")])])
                : .init(text: "Read six pages.")
        }
        let agent = Agent(provider: provider, tools: [PageTool()], contextBudgetTokens: 5000)
        let events = try await collect(agent.run(messages: [.system("s"), .user("read them all")]))
        #expect(events.stop == .stop)
        #expect(requests.count == 7)
        let toolTokens = ContextBudget.estimateTokens([PageTool().spec])
        #expect(toolTokens > 300)
        for request in requests {
            #expect(tokens(request.messages) <= 5000 - toolTokens)
        }
        // At the last step all six calls are still there, the sixth page whole and the first one short.
        let last = try #require(requests.last).messages.filter { $0.role == .tool }
        #expect(last.count == 6)
        #expect(last[5].text.count > 5000)
        #expect(last[0].text.count < 700 && last[0].text.hasPrefix("page 0 "))
        // The chat keeps every result whole: only what the model is sent is shortened.
        let kept = events.compactMap { event -> Message? in if case .toolFinished(let message) = event { return message } else { return nil } }
        #expect(kept.count == 6 && kept.allSatisfy { $0.text.count > 5000 })
    }

    @Test func resultsThatCameBackTogetherShareTheRoom() {
        // Six files asked for in one step, and a short answer among them.
        let calls = (0..<7).map { ToolCall(id: "\($0)", name: "read", arguments: ["page": .string("\($0)")]) }
        var messages: [Message] = [.system("s"), .user("read them all"), .assistant("", toolCalls: calls)]
        for (number, call) in calls.enumerated() {
            messages.append(.tool(number == 3 ? "page 3 is empty" : "page \(number) " + String(repeating: "a", count: 5000), call: call))
        }
        let fitted = ContextBudget.fit(messages, budgetTokens: 3000)
        #expect(tokens(fitted) <= 3000 + 60)
        let results = fitted.filter { $0.role == .tool }
        #expect(results.count == 7)
        // The short one is whole, and the long ones are cut to the same length and say why.
        #expect(results[3].text == "page 3 is empty")
        let long = results.enumerated().filter { $0.offset != 3 }.map(\.element.text)
        #expect(Set(long.map(\.count)).count == 1)
        #expect(long.allSatisfy { $0.count > 1200 && $0.count < 2200 && $0.contains("Ask for fewer at a time") })
        #expect(long[0].hasPrefix("page 0 ") && long[5].hasPrefix("page 6 "))
    }

    @Test func oneResultTooBigForTheRoomIsCutAndSaysSo() {
        let call = ToolCall(id: "0", name: "read", arguments: [:])
        let messages: [Message] = [
            .system("s"), .user("read it"), .assistant("", toolCalls: [call]), .tool(String(repeating: "a", count: 6000), call: call),
        ]
        let fitted = ContextBudget.fit(messages, budgetTokens: 800)
        #expect(tokens(fitted) <= 800 + 50)
        #expect(fitted[3].text.contains("does not fit"))
    }

    @Test func aShortenedResultCanBeReadAgain() async throws {
        struct PageTool: Tool {
            var spec: ToolSpec { ToolSpec(name: "page", description: "Reads a page.", parameters: ["type": "object"]) }
            func call(_ arguments: JSONValue) async -> ToolResult {
                let number = arguments["number"]?.stringValue ?? "?"
                return ToolResult("page \(number) " + String(repeating: "p", count: 5000))
            }
        }
        // Three pages one after another, then the first one again.
        let order = ["0", "1", "2", "0"]
        let provider = ScriptedProvider { request in
            let read = request.messages.filter { $0.role == .tool }.count
            return read < order.count
                ? .init(toolCalls: [ToolCall(id: "c\(read)", name: "page", arguments: ["number": .string(order[read])])])
                : .init(text: "Done.")
        }
        let agent = Agent(provider: provider, tools: [PageTool()], contextBudgetTokens: 3200)
        let events = try await collect(agent.run(messages: [.system("s"), .user("read them")]))
        let results = events.compactMap { event -> Message? in if case .toolFinished(let message) = event { return message } else { return nil } }
        #expect(results.count == 4)
        // Page 0 had been shortened by then, so asking again shows it, and does not point back at the stub.
        #expect(results[3].text.hasPrefix("page 0 ") && results[3].text.count > 5000)
    }

    @Test func aResultStillWholeIsNotGivenTwice() async throws {
        struct PageTool: Tool {
            var spec: ToolSpec { ToolSpec(name: "page", description: "Reads a page.", parameters: ["type": "object"]) }
            func call(_ arguments: JSONValue) async -> ToolResult { ToolResult("page " + String(repeating: "p", count: 1000)) }
        }
        let provider = ScriptedProvider { request in
            let read = request.messages.filter { $0.role == .tool }.count
            return read < 2
                ? .init(toolCalls: [ToolCall(id: "c\(read)", name: "page", arguments: ["again": .string("\(read)")])])
                : .init(text: "Done.")
        }
        let events = try await collect(Agent(provider: provider, tools: [PageTool()]).run(messages: [.system("s"), .user("read")]))
        let results = events.compactMap { event -> Message? in if case .toolFinished(let message) = event { return message } else { return nil } }
        #expect(results.count == 2 && results[1].text.hasPrefix("This is the same result"))
    }

    @Test func toolsOnOfferTakeRoomFromTheChat() {
        let spec = ToolSpec(name: "read", description: String(repeating: "d", count: 400), parameters: ["type": "object"])
        #expect(ContextBudget.estimateTokens([spec, spec]) > 200)
        #expect(ContextBudget.estimateTokens([ToolSpec]()) == 0)
    }
}

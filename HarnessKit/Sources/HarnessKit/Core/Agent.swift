import Foundation

public enum AgentEvent: Sendable {
    case textDelta(String)
    case reasoningDelta(String)
    /// A finished assistant message. It may carry tool calls, in which case the loop continues.
    case assistantMessage(Message)
    case toolStarted(ToolCall, summary: String)
    /// A finished tool message answering one call.
    case toolFinished(Message)
    /// The connector tools declared to the model changed. Carries all of their
    /// names, to be handed back as `loadedToolNames` on the next turn.
    case toolsLoaded([String])
    case finished(StopReason)
}

/// The agent loop: generate, run any requested tools, feed the results back,
/// repeat until the model answers or the step limit is reached.
///
/// It is deliberately small. Small models have little context to spare, so the
/// loop's job is to keep each step cheap: bounded tool output, a bounded number
/// of steps, and a transcript that fits the context budget.
public struct Agent: Sendable {
    public var provider: any ModelProvider
    public var tools: [any Tool]
    public var options: GenerationOptions
    /// Model round trips allowed in one turn. The last one runs without tools so
    /// the model has to answer.
    public var maxSteps: Int
    /// Steps added to `maxSteps` for a turn that works with a connector's tools.
    public static let connectorSteps = 6
    /// Largest tool result passed back to the model, in characters.
    public var maxToolResultCharacters: Int
    /// Approximate context size to stay within, in tokens.
    public var contextBudgetTokens: Int
    /// Names of the tools declared to the model up front. Nil declares all of
    /// them. Tools left out can still be called: the model learns about them
    /// later in the conversation (see `ToolDisclosure`), which keeps a large
    /// tool set out of the prompt.
    public var declaredToolNames: Set<String>?
    /// Connectors whose tools are held back until the model opens them.
    public var groups: [ToolGroup] = []
    /// Connector tools already declared earlier in the conversation.
    public var loadedToolNames: [String] = []
    /// When the turn should be wrapping up. A step that starts after this is the
    /// last: the model is told to answer with what it has, without thinking it
    /// over. For work that something else is waiting on, such as a Shortcuts action.
    public var deadline: Date?

    public init(
        provider: any ModelProvider, tools: [any Tool] = [], options: GenerationOptions = .init(),
        maxSteps: Int = 8, maxToolResultCharacters: Int = 6000, contextBudgetTokens: Int = 12000
    ) {
        self.provider = provider
        self.tools = tools
        self.options = options
        self.maxSteps = maxSteps
        self.maxToolResultCharacters = maxToolResultCharacters
        self.contextBudgetTokens = contextBudgetTokens
    }

    /// Runs one user turn. `messages` is the full transcript, system prompt first.
    public func run(messages: [Message]) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let reason = try await loop(messages: messages, emit: { continuation.yield($0) })
                    continuation.yield(.finished(reason))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.yield(.finished(.cancelled))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The system prompt with nothing in it about tools. Passed on to the provider, which
    /// may use it for a request it answers without any. See ``GenerationRequest/plainInstructions``.
    public var plainInstructions: String?

    /// Tool results from turns that are over are made this small, in characters.
    /// The answer that used them is in the chat; what is kept is enough to refer
    /// back to (the items and what identifies them). A small model reads its whole
    /// context again at the start of each turn, so this is also what keeps a long
    /// chat quick to pick up.
    public var pastToolResultCharacters = 600

    private func loop(messages: [Message], emit: (AgentEvent) -> Void) async throws -> StopReason {
        var transcript = messages
        if let lastUser = transcript.lastIndex(where: { $0.role == .user }) {
            for index in transcript.indices where index < lastUser && transcript[index].role == .tool {
                transcript[index].text = ResultFit.fit(transcript[index].text, limit: pastToolResultCharacters)
            }
        }
        var shelf = ToolShelf(groups: groups, loaded: loadedToolNames, contextTokens: contextBudgetTokens)
        let toolsByName = Dictionary((tools + shelf.allTools).map { ($0.spec.name, $0) }, uniquingKeysWith: { a, _ in a })
        let ownSpecs = tools.map(\.spec) + (shelf.isEmpty ? [] : [shelf.spec])
        let alwaysDeclared = ownSpecs.filter { declaredToolNames?.contains($0.name) ?? true }
        let request = messages.last { $0.role == .user }?.text ?? ""
        // Tools the chat has called are the last to make way for new ones.
        for message in messages where message.role == .assistant { for call in message.toolCalls { shelf.touch(call.name) } }
        let refreshed = shelf.refresh(for: request)
        if shelf.preload(for: request) || refreshed { emit(.toolsLoaded(shelf.loaded)) }
        // Read once, so the start of the prompt stays the same for the whole turn.
        let usageNotes = shelf.usageNotes
        var seenCalls: [String: Int] = [:]
        var seenResults: Set<String> = []
        // By the id of a call: what it is counted under above, so a result that is later shortened can be asked for again.
        var madeBy: [String: (key: String, fingerprint: String)] = [:]
        // Long plain text is read a part at a time: how many parts of each result the model has had,
        // and the calls that show the next part when made again, which are not refused as repeats.
        var partsRead: [String: Int] = [:]
        var callsWithMore: Set<String> = []
        var stepOptions = options
        var recoveredFromOverthinking = false
        var carriedReasoning = ""
        // Set when the last step has to be asked again with no tools declared.
        var answerWithoutTools = false

        var step = 0
        // Work in a connected service takes more steps than a search and an answer: opening
        // a pull request is five calls before anything goes wrong. A turn that has connector
        // tools declared gets more room.
        var stepLimit: Int { maxSteps + shelf.extraSteps }
        while step < max(1, stepLimit) || answerWithoutTools {
            step += 1
            try Task.checkCancellation()
            let outOfTime = step > 1 && deadline.map { Date() >= $0 } ?? false
            let isLastStep = step >= stepLimit || outOfTime || answerWithoutTools
            // The tools on offer are read by the model with every step, so they take room the chat cannot have.
            let declaredNow = answerWithoutTools ? [] : alwaysDeclared + shelf.loadedSpecs
            let room = max(ContextBudget.leastRoom, contextBudgetTokens - ContextBudget.estimateTokens(declaredNow))
            let whole = Self.wireTranscript(transcript)
            var stepMessages = ContextBudget.fit(whole, budgetTokens: room)
            // A result the model no longer has whole is one it may ask for again. Without this the
            // repeat is answered "the same result as an earlier call, use that one", and the earlier
            // one is the stub it was trying to get past.
            let sent = Dictionary(stepMessages.compactMap { message in message.toolCallID.map { ($0, message.text) } }) { first, _ in first }
            for message in whole where message.role == .tool {
                guard let id = message.toolCallID, let made = madeBy[id], sent[id] != message.text else { continue }
                seenResults.remove(made.fingerprint)
                seenCalls[made.key] = 0
            }
            if let usageNotes, stepMessages.first?.role == .system { stepMessages[0].text += "\n\n" + usageNotes }
            // Stopped by the count of steps while it was still at work, and not by the clock.
            let cutShort = isLastStep && !outOfTime && stepMessages.last?.role == .tool
            if isLastStep, stepMessages.last?.role == .tool {
                // Out of steps: say so, or a model that still wants a tool writes a call and no answer.
                // And say that the turn is what ended, not the job: told only to answer, a model that had
                // cloned a repository and found the file told its user to make the change themselves.
                stepMessages.append(.user(Self.outOfCalls))
            }
            if outOfTime { stepOptions.thinking = .off }
            // The tools stay declared on the last step. Taking them away changes the
            // start of the prompt, so a model on the device reads the whole chat again:
            // nearly two minutes for 7,750 tokens with the app off screen. They go
            // only if the model, told it has no calls left, makes one anyway.
            var generation = GenerationRequest(
                messages: stepMessages,
                tools: declaredNow,
                callableTools: answerWithoutTools ? [] : ownSpecs + shelf.loadedSpecs,
                options: stepOptions)
            generation.plainInstructions = plainInstructions

            var text = ""
            var reasoning = ""
            var calls: [ToolCall] = []
            var stop = StopReason.stop
            var stats: GenerationStats?
            let started = Date()
            var reasoningEnded: Date?

            for try await event in provider.generate(generation) {
                try Task.checkCancellation()
                switch event {
                case .text(let delta):
                    if reasoningEnded == nil, !reasoning.isEmpty { reasoningEnded = Date() }
                    text += delta
                    emit(.textDelta(delta))
                case .reasoning(let delta):
                    reasoning += delta
                    emit(.reasoningDelta(delta))
                case .toolCall(let call):
                    if reasoningEnded == nil, !reasoning.isEmpty { reasoningEnded = Date() }
                    calls.append(call)
                case .finished(let reason, let finalStats):
                    stop = reason
                    stats = finalStats
                }
            }

            var cleaned = OutputCleaner.clean(text: text, reasoning: reasoning)
            if isLastStep, !calls.isEmpty {
                // A call here will not be run. If that is all the model wrote, ask once more with the tools gone.
                calls = []
                if cleaned.text.isEmpty, !answerWithoutTools {
                    answerWithoutTools = true
                    continue
                }
                if cleaned.text.isEmpty { cleaned.text = "I ran out of steps before I could finish this. Tell me to go on and I will pick it up from here." }
            }

            // A small model can spend its whole reply thinking and never answer.
            // Run the step once more with thinking off and more room, rather than
            // hand the user an empty turn.
            if calls.isEmpty, cleaned.text.isEmpty, stop == .length, !recoveredFromOverthinking {
                recoveredFromOverthinking = true
                carriedReasoning = cleaned.reasoning
                stepOptions.thinking = .off
                stepOptions.maxOutputTokens = options.maxOutputTokens * 2
                step -= 1
                continue
            }
            if calls.isEmpty, cleaned.text.isEmpty, stop == .length {
                // Still nothing after the second try. An empty turn tells the user nothing.
                cleaned.text = "I could not finish this: I used up my reply working it out. Ask for one part of it at a time, or say exactly what to change."
            }
            if !carriedReasoning.isEmpty {
                cleaned.reasoning = cleaned.reasoning.isEmpty ? carriedReasoning : carriedReasoning + "\n\n" + cleaned.reasoning
                carriedReasoning = ""
            }
            var assistant = Message.assistant(cleaned.text, toolCalls: calls)
            assistant.reasoning = cleaned.reasoning
            if !assistant.reasoning.isEmpty {
                assistant.reasoningSeconds = (reasoningEnded ?? Date()).timeIntervalSince(started)
            }
            assistant.stats = stats
            transcript.append(assistant)
            emit(.assistantMessage(assistant))

            if calls.isEmpty { return cutShort ? .steps : stop == .toolCalls ? .stop : stop }

            for (position, call) in calls.enumerated() {
                try Task.checkCancellation()
                let tool = toolsByName[call.name]
                let opensConnector = call.name == ToolGroup.openerName && !shelf.isEmpty
                let summary = opensConnector
                    ? "Opened \(shelf.group(named: call.arguments["connector"]?.stringValue ?? "")?.title ?? "a connector")"
                    : tool?.summary(for: call.arguments) ?? call.name
                emit(.toolStarted(call, summary: summary))

                let key = call.name + call.arguments.jsonString
                seenCalls[key, default: 0] += 1

                let result: ToolResult
                if call.name == ToolCall.unreadableName {
                    result = .error(
                        "Your tool call could not be read (\(call.arguments["reason"]?.stringValue ?? "bad format")). Write it again in exactly the required format, or answer without a tool.")
                } else if opensConnector {
                    let before = shelf.loaded
                    result = shelf.open(call.arguments, request: request)
                    if shelf.loaded != before { emit(.toolsLoaded(shelf.loaded)) }
                } else if let tool {
                    if seenCalls[key, default: 0] > 2, !callsWithMore.contains(key) {
                        result = .error(
                            "You already made this exact call twice. Use the earlier result or answer now.")
                    } else {
                        // A connector tool called by name before it was opened is run
                        // anyway and declared from here on, along with the rest of its
                        // connector that fits the request. The model wrote that call
                        // without seeing the parameters, so a failure shows them.
                        let calledUnseen = shelf.use(call.name, request: request)
                        if calledUnseen { emit(.toolsLoaded(shelf.loaded)) }
                        var outcome = await tool.call(call.arguments)
                        if calledUnseen, outcome.isError {
                            outcome.text += "\nThis tool's parameters: " + Self.clip(tool.spec.parameters.jsonString, to: 2000)
                        }
                        result = outcome
                    }
                } else if let say = shelf.redirect(for: call.name) {
                    emit(.toolsLoaded(shelf.loaded))
                    result = .error("There is no tool named \(call.name). \(say)")
                } else if let near = shelf.nearest(to: call.name) {
                    emit(.toolsLoaded(shelf.loaded))
                    result = .error(
                        "There is no tool named \(call.name). The closest \(near.title) tools, which you can call now: \(near.tools.joined(separator: ", ")).")
                } else {
                    let names = (alwaysDeclared + shelf.loadedSpecs).map(\.name).joined(separator: ", ")
                    result = .error(
                        "There is no tool named \(call.name). Available tools: \(names.isEmpty ? "none" : names).")
                }

                var text = ResultFit.fit(result.text, limit: maxToolResultCharacters)
                // The same answer to a different question means the change made no
                // difference. Saying so takes a line; repeating it takes the whole
                // result again and invites another try.
                let fingerprint = call.name + "\u{0}" + text
                if !result.isError, result.text.count > maxToolResultCharacters, !ResultFit.isStructured(result.text) {
                    // A long file or page. Cutting it off leaves the model unable to see the rest, and asking
                    // again got it the same first part. So the same call, made again, shows the next part.
                    let parts = ResultFit.parts(result.text, limit: maxToolResultCharacters - 200)
                    let whole = call.name + "\u{0}" + result.text
                    let index = partsRead[whole, default: 0]
                    if index < parts.count {
                        partsRead[whole] = index + 1
                        let last = index + 1 == parts.count
                        text = parts[index] + (last
                            ? "\n[Part \(index + 1) of \(parts.count). That is the end of this result.]"
                            : "\n[Part \(index + 1) of \(parts.count) of a long result. To read part \(index + 2), make this same call again.]")
                        callsWithMore.insert(key)
                    } else {
                        text = "You have read all \(parts.count) parts of this result. Calling again shows nothing new. Use what you read."
                    }
                } else if !result.isError, text.count > 400, seenResults.contains(fingerprint) {
                    text = "This is the same result as an earlier \(call.name) call in this turn, so changing the arguments that way made no difference. "
                        + "Use the earlier result, or change a different argument."
                } else {
                    seenResults.insert(fingerprint)
                    madeBy[call.id] = (key, fingerprint)
                }
                // A skill's instructions bring in the connector tools they name. Nothing else a tool
                // returns does: a file or a page that happens to hold a tool's name is something to read,
                // not a request for the tool. Reading this app's own code, a model was given seven GitHub
                // tools by one source file, and they pushed out the two it needed to make its change.
                if !result.isError, call.name == BuiltInTool.skills.rawValue {
                    if shelf.loadNamed(in: text, request: request) { emit(.toolsLoaded(shelf.loaded)) }
                    // Said last, where the model is reading when it chooses its next call: with a skill's
                    // steps in hand it still went to open the connector the tools belong to.
                    let ready = shelf.ready(in: text)
                    if !ready.isEmpty { text += "\n[These are ready to call by name now, with no connector to open: \(ready.joined(separator: ", ")).]" }
                }
                // The model cannot see the limit it is working to. Told nothing until its calls were gone,
                // one that had found the file to change was cut off still reading, and said then that it
                // would have changed it. So it is told while there is room to act: when a third of its
                // calls are left, and when three are (told at two, it meant to act and spent one of them
                // on a last search). Told as a fact and no more: what to do about it depends on the job,
                // and for a question that takes looking up, looking on is the right use of what is left.
                if position == calls.count - 1, let note = Self.callsLeftNote(stepLimit - step - 1, of: stepLimit - 1) {
                    text += "\n" + note
                }
                let message = Message.tool(text, call: call, isError: result.isError)
                transcript.append(message)
                emit(.toolFinished(message))
            }
        }
        return .stop
    }

    /// Said in place of a tool result's follow-up when the turn has no calls left.
    static let outOfCalls =
        "You have no tool calls left in this turn. Answer now with what you already have: say what you did and, if the job is not finished, what is still to do. The user can tell you to go on."

    /// What to tell the model about the calls it has left, at the two points where it is told.
    /// `left` is how many more steps may call a tool, of `all` the turn had.
    static func callsLeftNote(_ left: Int, of all: Int) -> String? {
        if left == all / 3, left > 3 { return "[You have \(left) tool calls left in this turn.]" }
        if left == 3, all > 3 {
            return "[You have 3 tool calls left in this turn. If they are not enough to finish, answer and say what is still to do.]"
        }
        return nil
    }

    /// The transcript without what the last turn's tool results were told about calls running out.
    /// For carrying on a turn that stopped at its limit: the count starts again, and a result that
    /// still said three calls were left would end the turn a second time.
    public static func withoutCallsLeftNotes(_ messages: [Message]) -> [Message] {
        var messages = messages
        let turn = messages.lastIndex { $0.role == .user } ?? 0
        for index in messages.indices where index > turn && messages[index].role == .tool {
            var lines = messages[index].text.components(separatedBy: "\n")
            guard lines.count > 1, let last = lines.last, last.hasPrefix("[You have "), last.contains(" tool calls left in this turn.") else { continue }
            lines.removeLast()
            messages[index].text = lines.joined(separator: "\n")
        }
        return messages
    }

    static func clip(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n[Result cut off at \(limit) characters.]"
    }

    /// The copy of the transcript the provider reads. A `show_visual` call's
    /// `content` is markup for the user's screen, tens of thousands of characters
    /// the model wrote itself and has no use for again. Sending it back on every
    /// request of the turn makes a small model reread a wall of markup instead of
    /// the conversation, and one visual can outweigh the whole context budget.
    /// So the wire copy carries a short note in its place, keeping the kind, title
    /// and id so the model knows which visual it made. The message that is emitted
    /// and saved keeps the raw markup: the app renders the visual from it.
    static func wireTranscript(_ messages: [Message]) -> [Message] {
        var result: [Message] = []
        result.reserveCapacity(messages.count)
        for message in messages {
            guard message.role == .assistant, message.toolCalls.contains(where: { $0.name == BuiltInTool.visual.rawValue })
            else { result.append(message); continue }
            var copy = message
            copy.toolCalls = message.toolCalls.map { call in
                guard call.name == BuiltInTool.visual.rawValue, var arguments = call.arguments.objectValue,
                    case .string(let content)? = arguments["content"], !content.isEmpty
                else { return call }
                let kind = arguments["kind"]?.stringValue?.lowercased() == "html" ? "html" : "svg"
                arguments["content"] = .string("[\(kind) markup of \(content.count) characters, shown to the user]")
                var wired = call
                wired.arguments = .object(arguments)
                return wired
            }
            result.append(copy)
        }
        return result
    }
}

/// Keeps a transcript inside an approximate token budget.
public enum ContextBudget {
    /// Rough token estimate. Good enough for budgeting without a tokenizer.
    public static func estimateTokens(_ text: String) -> Int {
        max(1, text.utf8.count / 4)
    }

    public static func estimateTokens(_ message: Message) -> Int {
        var total = estimateTokens(message.text) + 4
        for call in message.toolCalls {
            total += estimateTokens(call.name) + estimateTokens(call.arguments.jsonString) + 8
        }
        total += message.images.count * 256
        return total
    }

    /// What the definitions of the tools on offer cost: the model reads them with every step.
    public static func estimateTokens(_ tools: [ToolSpec]) -> Int {
        tools.reduce(0) { $0 + estimateTokens($1.name) + estimateTokens($1.description) + estimateTokens($1.parameters.jsonString) + 8 }
    }

    /// The least room a chat is given, however many tools are on offer.
    public static let leastRoom = 1024

    /// Sizes, in characters, that the results of the turn in progress are made when it no longer fits, tried in turn.
    static let earlierResultCharacters = [600, 200]

    /// Returns a transcript that fits the budget. Old tool results are shortened
    /// first because they are the bulkiest and least useful once answered; whole
    /// old turns are dropped only if that is not enough. Last, the turn in
    /// progress gives up room: the results of its earlier steps are shortened,
    /// and those of its latest step are kept whole unless they alone are too
    /// much, when they share the room there is. The system prompt and the
    /// latest user turn always survive.
    public static func fit(_ messages: [Message], budgetTokens: Int) -> [Message] {
        func total(_ list: [Message]) -> Int { list.reduce(0) { $0 + estimateTokens($1) } }
        guard total(messages) > budgetTokens else { return messages }

        var result = messages
        let lastUserIndex = result.lastIndex { $0.role == .user } ?? 0

        for index in result.indices where index < lastUserIndex && result[index].role == .tool {
            if result[index].text.count > 200 {
                result[index].text = String(result[index].text.prefix(200)) + " [older result shortened]"
            }
            if total(result) <= budgetTokens { return result }
        }

        // Drop the oldest turns that come before the latest user message.
        var firstKept = result.firstIndex { $0.role != .system } ?? 0
        while total(result) > budgetTokens, firstKept < lastUserIndex {
            // Remove one whole turn: a user message and everything up to the next user message.
            var end = firstKept + 1
            while end < lastUserIndex, result[end].role != .user { end += 1 }
            result.removeSubrange(firstKept..<end)
            let removed = end - firstKept
            firstKept = result.firstIndex { $0.role != .system } ?? 0
            if removed == 0 { break }
            let newLastUser = result.lastIndex { $0.role == .user } ?? 0
            if firstKept >= newLastUser { break }
        }
        if total(result) <= budgetTokens { return result }

        // Only the turn in progress is left, and a long chain of calls has filled it. The results
        // of the step just taken are what the model is about to read, so they stay whole. Those
        // before it have been read and acted on: they are shortened, all of them at once, so the
        // start of the prompt changes once and not again at every step that follows.
        let turnStart = result.lastIndex { $0.role == .user } ?? 0
        let latestStep = result.lastIndex { $0.role == .assistant } ?? result.endIndex
        for limit in earlierResultCharacters {
            for index in result.indices
            where index > turnStart && index < latestStep && result[index].role == .tool && result[index].text.count > limit + 80 {
                let text = result[index].text
                result[index].text =
                    ResultFit.isStructured(text)
                    ? ResultFit.fit(text, limit: limit)
                    : String(text.prefix(limit)) + "\n[Earlier result shortened to make room for later steps.]"
            }
            if total(result) <= budgetTokens { return result }
        }

        // The step just taken brought back more than there is room for by itself: a model asked to
        // read six files asks for all six at once. They share what room is left, a short result
        // keeping all of its own and the long ones dividing the rest, and each one cut says why,
        // so the model reads fewer at a time and not the same six again.
        let latest = result.indices.filter { $0 > latestStep && $0 > turnStart && result[$0].role == .tool }
        guard !latest.isEmpty else { return result }
        var room = max(0, budgetTokens - total(result) + latest.reduce(0) { $0 + estimateTokens(result[$1].text) }) * 4
        var waiting = latest.count
        var limit = Int.max
        for index in latest.sorted(by: { result[$0].text.count < result[$1].text.count }) {
            let share = max(leastResultCharacters, room / waiting)
            if result[index].text.count <= share {
                room -= result[index].text.count
            } else {
                limit = min(limit, share)
                room -= share
            }
            waiting -= 1
        }
        let note =
            latest.count > 1
            ? "\n[Cut short: these \(latest.count) results came back together and do not all fit. Ask for fewer at a time to see each in full.]"
            : "\n[Cut short: this result does not fit in the room that is left.]"
        for index in latest where result[index].text.count > limit {
            let text = result[index].text
            let kept = max(leastResultCharacters, limit - note.count)
            result[index].text = (ResultFit.isStructured(text) ? ResultFit.fit(text, limit: kept) : String(text.prefix(kept))) + note
        }
        return result
    }

    /// The least a result is cut to, in characters, however little room there is.
    static let leastResultCharacters = 200
}

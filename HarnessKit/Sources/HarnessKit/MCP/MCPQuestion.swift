import Foundation

// What a server may ask the user in the middle of a tool call, and what the
// user may answer. The protocol calls this form elicitation: the server sends a
// message and a flat form, and the call is made again with the answer.

/// A question from a server, for the user and nobody else to answer.
public struct MCPQuestion: Sendable, Equatable, Identifiable {
    public var id = UUID()
    /// The connector that asks, as the user named it.
    public var server: String
    /// The host the answer goes to.
    public var host: String
    /// The tool whose call is waiting on the answer.
    public var tool: String
    /// What the server says about the call, written as Markdown.
    public var message: String
    public var fields: [Field]

    public struct Option: Sendable, Equatable, Identifiable {
        public var value: String
        public var label: String
        public var id: String { value }
    }

    public enum Kind: Sendable, Equatable {
        case text(format: String?)
        case number(whole: Bool, range: ClosedRange<Double>?)
        case toggle
        /// One of a fixed set.
        case choice([Option])
        /// Any number of a fixed set, within the limits the server gave.
        case choices([Option], atLeast: Int, atMost: Int?)
    }

    public struct Field: Sendable, Equatable, Identifiable {
        public var key: String
        public var title: String
        public var detail: String?
        public var kind: Kind
        public var isRequired: Bool
        public var initial: JSONValue?
        public var id: String { key }
    }

    /// The only field, when it is a choice from a fixed set: the form is then a
    /// row of buttons, and one tap answers it.
    public var soleChoice: (field: Field, options: [Option])? {
        guard fields.count == 1, case .choice(let options) = fields[0].kind, !options.isEmpty else { return nil }
        return (fields[0], options)
    }

    /// Reads the request a server sent. Nil when it is not a form this app can show:
    /// another kind of request, or a form with a required part outside what the protocol allows.
    public init?(request: JSONValue, server: String, host: String, tool: String) {
        guard request["method"]?.stringValue == "elicitation/create", let params = request["params"],
            (params["mode"]?.stringValue ?? "form") == "form", let schema = params["requestedSchema"],
            let properties = schema["properties"]?.objectValue
        else { return nil }
        let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var fields: [Field] = []
        // The order of a JSON object is not kept, so what must be answered comes first and the rest by name.
        let keys = required.filter { properties[$0] != nil } + properties.keys.filter { !required.contains($0) }.sorted()
        for key in keys {
            guard let property = properties[key] else { continue }
            guard let kind = Self.kind(of: property) else {
                if required.contains(key) { return nil }
                continue
            }
            fields.append(
                Field(
                    key: key, title: property["title"]?.stringValue ?? key, detail: property["description"]?.stringValue, kind: kind,
                    isRequired: required.contains(key), initial: property["default"]))
        }
        guard !fields.isEmpty else { return nil }
        self.server = server
        self.host = host
        self.tool = tool
        message = params["message"]?.stringValue ?? ""
        self.fields = fields
    }

    private static func kind(of property: JSONValue) -> Kind? {
        if let options = options(in: property) { return .choice(options) }
        switch property["type"]?.stringValue {
        case "string": return .text(format: property["format"]?.stringValue)
        case "number", "integer":
            var range: ClosedRange<Double>?
            if let low = property["minimum"]?.doubleValue, let high = property["maximum"]?.doubleValue, low <= high { range = low...high }
            return .number(whole: property["type"]?.stringValue == "integer", range: range)
        case "boolean": return .toggle
        case "array":
            guard let items = property["items"], let options = options(in: items) else { return nil }
            return .choices(options, atLeast: property["minItems"]?.intValue ?? 0, atMost: property["maxItems"]?.intValue)
        default: return nil
        }
    }

    /// A fixed set of answers, however the server wrote it: values with labels
    /// beside them, or one entry for each with its own label.
    private static func options(in schema: JSONValue) -> [Option]? {
        if let values = schema["enum"]?.arrayValue?.compactMap(\.stringValue), !values.isEmpty {
            let names = schema["enumNames"]?.arrayValue?.map { $0.stringValue ?? "" } ?? []
            return values.enumerated().map { index, value in
                Option(value: value, label: index < names.count && !names[index].isEmpty ? names[index] : value)
            }
        }
        guard let entries = schema["oneOf"]?.arrayValue ?? schema["anyOf"]?.arrayValue else { return nil }
        let options = entries.compactMap { entry -> Option? in
            guard let value = entry["const"]?.stringValue else { return nil }
            return Option(value: value, label: entry["title"]?.stringValue ?? value)
        }
        return options.isEmpty ? nil : options
    }

    /// The answers a form starts with: what the server suggested.
    public var initialValues: [String: JSONValue] {
        var values: [String: JSONValue] = [:]
        for field in fields {
            if let initial = field.initial, initial != .null { values[field.key] = initial }
        }
        return values
    }

    /// What is still wrong with these answers, in words for the user. Nil when they can be sent.
    public func problem(with values: [String: JSONValue]) -> String? {
        for field in fields {
            let value = values[field.key]
            let isEmpty = value == nil || value == .null || value == .string("") || value == .array([])
            if isEmpty {
                if field.isRequired { return "\(field.title) is needed." }
                continue
            }
            switch field.kind {
            case .number(let whole, let range):
                guard let number = value?.doubleValue else { return "\(field.title) must be a number." }
                if whole, number.rounded() != number { return "\(field.title) must be a whole number." }
                if let range, !range.contains(number) {
                    return "\(field.title) must be between \(Self.plain(range.lowerBound)) and \(Self.plain(range.upperBound))."
                }
            case .choices(_, let atLeast, let atMost):
                let count = value?.arrayValue?.count ?? 0
                if count < atLeast { return "Pick at least \(atLeast) for \(field.title)." }
                if let atMost, count > atMost { return "Pick at most \(atMost) for \(field.title)." }
            case .text, .toggle, .choice: break
            }
        }
        return nil
    }

    private static func plain(_ number: Double) -> String {
        number.rounded() == number ? String(Int(number)) : String(number)
    }

    /// The answers as the server wants them: nothing empty, and numbers as numbers.
    public func content(from values: [String: JSONValue]) -> [String: JSONValue] {
        var content: [String: JSONValue] = [:]
        for field in fields {
            guard let value = values[field.key], value != .null, value != .string("") else { continue }
            if case .number(let whole, _) = field.kind, let number = value.doubleValue {
                content[field.key] = whole ? .int(Int(number)) : .double(number)
            } else {
                content[field.key] = value
            }
        }
        return content
    }
}

/// What the user did with a question.
public enum MCPAnswer: Sendable, Equatable {
    /// They filled it in. The values are keyed as the form's fields are.
    case accept([String: JSONValue])
    /// They said no.
    case decline
    /// They put it away without answering.
    case cancel

    /// The answer as it goes back to the server.
    public var response: JSONValue {
        switch self {
        case .accept(let content): return ["action": "accept", "content": .object(content)]
        case .decline: return ["action": "decline"]
        case .cancel: return ["action": "cancel"]
        }
    }
}

/// Shows a question to the user and waits for what they do with it. Nil when
/// there is nobody to show it to, which is not an answer and is not sent as one.
public typealias MCPAsk = @Sendable (MCPQuestion) async -> MCPAnswer?

/// What a request says in its headers besides its body, so that whatever stands
/// between the app and the server can route a call without reading it.
enum MCPHeaders {
    /// A value as it goes in a header: as it is when plain, wrapped in Base64 when not.
    static func encoded(_ value: String) -> String {
        let isPlain =
            value.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) || $0.value == 0x09 }
            && value == value.trimmingCharacters(in: .whitespaces)
            && !(value.hasPrefix("=?base64?") && value.hasSuffix("?="))
        return isPlain ? value : "=?base64?\(Data(value.utf8).base64EncodedString())?="
    }

    /// A parameter a tool wants repeated in a header.
    struct Parameter: Equatable {
        var path: [String]
        var name: String
    }

    private static let tokenCharacters = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    /// The parameters this tool wants repeated in headers. Nil when its schema marks
    /// one in a way the protocol does not allow, which makes the whole tool unusable.
    static func parameters(in schema: JSONValue) -> [Parameter]? {
        var found: [Parameter] = []
        var isValid = true
        func walk(_ schema: JSONValue, path: [String]) {
            for (key, property) in schema["properties"]?.objectValue ?? [:] {
                if let marked = property["x-mcp-header"] {
                    let type = property["type"]?.stringValue ?? ""
                    if let name = marked.stringValue, case .string = marked, !name.isEmpty, name.allSatisfy(tokenCharacters.contains),
                        ["string", "integer", "boolean"].contains(type)
                    {
                        found.append(Parameter(path: path + [key], name: name))
                    } else {
                        isValid = false
                    }
                }
                walk(property, path: path + [key])
            }
        }
        walk(schema, path: [])
        let names = found.map { $0.name.lowercased() }
        guard isValid, Set(names).count == names.count, marks(in: schema, isPropertyMap: false) == found.count else { return nil }
        return found
    }

    /// How many times the mark appears anywhere in a schema, wherever it is.
    private static func marks(in value: JSONValue, isPropertyMap: Bool) -> Int {
        switch value {
        case .object(let object):
            return object.reduce(0) { count, entry in
                if entry.key == "x-mcp-header", !isPropertyMap { return count + 1 }
                return count + marks(in: entry.value, isPropertyMap: entry.key == "properties" && !isPropertyMap)
            }
        case .array(let items): return items.reduce(0) { $0 + marks(in: $1, isPropertyMap: false) }
        default: return 0
        }
    }

    /// The headers for one call: a value for each marked parameter the call gives.
    static func headers(for parameters: [Parameter], arguments: JSONValue) -> [(name: String, value: String)] {
        parameters.compactMap { parameter in
            var value: JSONValue? = arguments
            for key in parameter.path { value = value?[key] }
            let text: String?
            switch value {
            case .string(let string): text = encoded(string)
            case .int(let number): text = String(number)
            case .double(let number) where number.rounded() == number && abs(number) < 9_007_199_254_740_992: text = String(Int(number))
            case .bool(let flag): text = flag ? "true" : "false"
            default: text = nil
            }
            return text.map { ("Mcp-Param-\(parameter.name)", $0) }
        }
    }
}

import HarnessKit
import SwiftUI

/// A service's question about a call it is about to make: what it will do, in its
/// own words, and the answers it offers. Nothing here is the model's to answer.
struct ApprovalView: View {
    @Environment(AppModel.self) private var app
    let question: MCPQuestion
    @State private var values: [String: JSONValue] = [:]

    private var toolName: String {
        question.tool.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
    }

    var body: some View {
        NavigationStack {
            Form {
                if !question.message.isEmpty {
                    Section(toolName.capitalized) {
                        MarkdownView(text: question.message)
                    }
                }
                if let choice = question.soleChoice {
                    // One question with fixed answers: a tap on one is the whole answer.
                    Section {
                        Text(choice.field.title)
                            .font(.headline)
                        ForEach(choice.options) { option in
                            Button(option.label) {
                                app.connectors.answerApproval(.accept([choice.field.key: .string(option.value)]))
                            }
                        }
                    } footer: {
                        Text(source)
                    }
                } else {
                    Section {
                        ForEach(question.fields) { field in
                            row(for: field)
                        }
                    } footer: {
                        Text([question.problem(with: values), source].compactMap { $0 }.joined(separator: "\n"))
                    }
                }
            }
            .navigationTitle(question.server)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { app.connectors.answerApproval(.cancel) }
                }
                if question.soleChoice == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") { app.connectors.answerApproval(.accept(question.content(from: values))) }
                            .disabled(question.problem(with: values) != nil)
                    }
                }
            }
        }
        .onAppear { values = question.initialValues }
        // Swiping it away is a choice too: the service is waiting on an answer.
        .interactiveDismissDisabled()
    }

    /// Who is asking, so an answer is never given to a name the user did not expect.
    private var source: String {
        question.host.isEmpty ? "Your answer goes to \(question.server)." : "Asked by \(question.host). Your answer goes there."
    }

    private func text(_ key: String) -> Binding<String> {
        Binding(get: { values[key]?.stringValue ?? "" }, set: { values[key] = .string($0) })
    }

    @ViewBuilder
    private func row(for field: MCPQuestion.Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch field.kind {
            case .text(let format):
                TextField(field.title, text: text(field.key), axis: .vertical)
                    .keyboardType(format == "email" ? .emailAddress : format == "uri" ? .URL : .default)
                    .textInputAutocapitalization(format == nil ? .sentences : .never)
                    .autocorrectionDisabled(format != nil)
            case .number(let whole, _):
                // A number on its own says nothing, so its name stays beside it.
                LabeledContent(field.title) {
                    TextField("", text: text(field.key))
                        .keyboardType(whole ? .numbersAndPunctuation : .decimalPad)
                        .multilineTextAlignment(.trailing)
                }
            case .toggle:
                Toggle(field.title, isOn: Binding(get: { values[field.key]?.boolValue ?? false }, set: { values[field.key] = .bool($0) }))
            case .choice(let options):
                Picker(field.title, selection: text(field.key)) {
                    if !field.isRequired || values[field.key] == nil { Text("None").tag("") }
                    ForEach(options) { Text($0.label).tag($0.value) }
                }
            case .choices(let options, _, _):
                Text(field.title)
                ForEach(options) { option in
                    let picked = values[field.key]?.arrayValue ?? []
                    let isOn = picked.contains(.string(option.value))
                    Button {
                        values[field.key] = .array(isOn ? picked.filter { $0 != .string(option.value) } : picked + [.string(option.value)])
                    } label: {
                        Label(option.label, systemImage: isOn ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let detail = field.detail, !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

import HarnessKit
import SwiftUI

@main
struct HarnessApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var app = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                // A long agent run should not be cut off by the screen locking itself.
                .onChange(of: app.isGenerating, initial: true) {
                    UIApplication.shared.isIdleTimerDisabled = app.isGenerating
                }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { app.didEnterBackground() }
            if scenePhase == .active { app.didBecomeActive() }
        }
    }
}

/// The app is one screen: the current chat. Everything else is a sheet over it.
struct RootView: View {
    @Environment(AppModel.self) private var app
    @State private var currentID: UUID?
    @State private var sheet: Sheet?

    enum Sheet: String, Identifiable {
        case chats, models, settings, presets
        #if DEBUG
            case hub, presetEditor, connectors, addConnector, connectorDetail, skills, memory
        #endif
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let currentID, let chat = app.chatModel(for: currentID) {
                    ChatView(chat: chat, showModels: { sheet = .models }, showPresets: { sheet = .presets })
                        .id(currentID)
                } else {
                    Color.clear
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Chats", systemImage: "sidebar.left") { sheet = .chats }
                }
                ToolbarItem(placement: .principal) {
                    ModelMenu(showModels: { sheet = .models })
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { sheet = .settings }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Chat", systemImage: "square.and.pencil") {
                        currentID = app.newConversation()
                    }
                }
            }
        }
        .onChange(of: app.openConversation, initial: true) {
            if let id = app.openConversation {
                currentID = id
                sheet = nil
                app.openConversation = nil
            }
        }
        .onAppear {
            if currentID == nil { currentID = app.newConversation() }
            #if DEBUG
                applyLaunchArguments()
            #endif
        }
        .sheet(item: Binding(get: { app.skillProposal }, set: { if $0 == nil { app.answerProposal(nil) } })) { proposal in
            SkillProposalView(skill: proposal.skill)
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .chats:
                ChatListView(currentID: $currentID, showSettings: { self.sheet = .settings })
            case .models:
                ModelsView()
            case .settings:
                SettingsView()
            #if DEBUG
                case .hub:
                    NavigationStack {
                        AddFromHubView(initialLink: UserDefaults.standard.string(forKey: "hubLink") ?? "")
                    }
                case .presetEditor:
                    NavigationStack { PresetEditor(preset: app.presets[0]) }
                case .connectors:
                    NavigationStack { ConnectorsView() }
                case .addConnector:
                    NavigationStack { AddConnectorView() }
                case .skills:
                    NavigationStack { SkillsView() }
                case .memory:
                    NavigationStack { MemoryView() }
                case .connectorDetail:
                    NavigationStack {
                        if let server = app.connectors.servers.last { ConnectorDetailView(id: server.id) }
                    }
            #endif
            case .presets:
                NavigationStack {
                    PresetListView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { self.sheet = nil }
                            }
                        }
                }
            }
        }
    }
}

#if DEBUG
    extension RootView {
        /// Launch arguments for driving the app from the command line while developing:
        /// `-openSheet models|chats|settings|presets|hub|presetEditor|connectors|addConnector|connectorDetail`, `-hubLink <link>`, `-addServer "Name|url|model"`, `-openLatestChat YES` (with `-openAtEnd YES`, at its last message), `-continueTurn YES`, `-addConnector <url>`, `-installRepo owner/name`, `-demoPrompt "text"`, `-measure YES` (battery, memory and heat every 15 seconds, to measure-log.txt) and `-demoHour <0-23>` (the hour an empty chat greets you for).
        fileprivate func applyLaunchArguments() {
            let defaults = UserDefaults.standard
            if let name = defaults.string(forKey: "openSheet") { sheet = Sheet(rawValue: name) }
            // -addServer "Name|http://host:port/v1|model[|apiKey]"
            if let server = defaults.string(forKey: "addServer") {
                let parts = server.components(separatedBy: "|")
                if (3...4).contains(parts.count) {
                    let existing = app.library.endpoints.first { $0.name == parts[0] }
                    var endpoint = existing ?? RemoteEndpoint(name: parts[0], baseURL: parts[1], model: parts[2])
                    endpoint.baseURL = parts[1]
                    endpoint.model = parts[2]
                    if parts.count == 4 { endpoint.apiKey = parts[3] }
                    app.save(endpoint)
                    app.select(.remote(endpoint.id))
                }
            }
            // -addConnector <url>: add an MCP server, as typing its address would.
            if let address = defaults.string(forKey: "addConnector") {
                Task {
                    do { try await app.addConnector(address: address) } catch { print("addConnector failed: \(error.localizedDescription)") }
                }
            }
            // -installRepo owner/name: start a model download, as tapping Get would.
            if let repo = defaults.string(forKey: "installRepo"), !app.isInstalled(repo) {
                Task {
                    guard let info = try? await HubMetadataClient().info(repo: repo) else { return }
                    let report = ModelFit.evaluate(info, device: app.device)
                    if report.canInstall {
                        app.install(info, name: AddFromHubView.displayName(for: repo), report: report)
                    }
                }
            }
            // -openLatestChat YES
            if defaults.bool(forKey: "openLatestChat"), let latest = app.conversations.first(where: { !$0.isEmpty }) {
                currentID = latest.id
            }
            // -continueTurn YES: carry on with the open chat's unfinished turn.
            if defaults.bool(forKey: "continueTurn"), let currentID, let chat = app.chatModel(for: currentID) {
                chat.continueTurn()
            }
            // -demoModel <part of its name>: answer with that installed model.
            if let wanted = defaults.string(forKey: "demoModel")?.lowercased(),
                let model = app.library.installed.first(where: { $0.name.lowercased().contains(wanted) || $0.repo.lowercased().contains(wanted) })
            {
                app.select(.local(model.repo))
            }
            // -measure YES: every 15 seconds the battery's level, the memory the app is charged with and
            // how warm the phone is go to measure-log.txt beside the memory log, with whether a reply
            // was being written. Numbers only. For saying what a long job costs a phone: the screen is
            // kept on, as it is for someone watching the work.
            if defaults.bool(forKey: "measure") {
                let chat = currentID.flatMap { app.chatModel(for: $0) }
                RunMeter.start { chat?.isRunning ?? false }
            }
            // -weightsKept held|shared|copied: how a mapped model's weights are kept, to measure one way
            // against another. There is no setting for it: without the argument they are held.
            if let prompt = defaults.string(forKey: "demoPrompt"), let currentID,
                let chat = app.chatModel(for: currentID), chat.conversation.isEmpty
            {
                // -demoFollowUps "second|third": sent one at a time, each when the reply before it has ended.
                // -demoPause <seconds>: how long to leave between a reply and the next message, as a person typing does.
                // -demoPressure <megabytes>: memory taken and filled during that pause, as the keyboard and
                // whatever else wakes up while a person types take it. What the model does when the
                // phone wants its memory back is what these are for.
                let followUps = defaults.string(forKey: "demoFollowUps")?.components(separatedBy: "|") ?? []
                let pause = defaults.double(forKey: "demoPause")
                let pressure = defaults.integer(forKey: "demoPressure")
                defer {
                    if !followUps.isEmpty {
                        Task {
                            for text in followUps {
                                // The first message may still be on its way in, when a file is read for it.
                                while chat.conversation.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
                                await chat.waitForTurn()
                                if pause > 0 {
                                    // Nobody is touching the screen, and the device must not lock in the middle of this.
                                    UIApplication.shared.isIdleTimerDisabled = true
                                    let taken = await Task.detached { MemoryPressure(megabytes: pressure) }.value
                                    try? await Task.sleep(for: .seconds(pause))
                                    taken.release()
                                }
                                chat.send(text)
                            }
                        }
                    }
                }
                // -demoThinking off|low|medium|high: how hard to think in that chat.
                if let level = defaults.string(forKey: "demoThinking").flatMap(ThinkingLevel.init(rawValue:)) { chat.setThinking(level) }
                // -attachFile <path>: send the prompt with a file attached, as picking it would.
                if let path = defaults.string(forKey: "attachFile") {
                    Task {
                        switch try? await DocumentReader.read(URL(fileURLWithPath: path)) {
                        case .document(let document): chat.send(prompt, documents: [document])
                        case .image(let data):
                            var photo = ComposerView.attachment(from: data)
                            photo?.recognizedText = await DocumentReader.recognizeText(in: data)
                            chat.send(prompt, images: photo.map { [$0] } ?? [])
                        case nil: chat.send(prompt + " (the file could not be read)")
                        }
                    }
                } else {
                    chat.send(prompt)
                }
            }
        }
    }
#endif

#if DEBUG
    /// What a job costs the phone while it runs, for `-measure YES`.
    @MainActor
    enum RunMeter {
        static func start(working: @escaping @MainActor () -> Bool) {
            UIDevice.current.isBatteryMonitoringEnabled = true
            UIApplication.shared.isIdleTimerDisabled = true
            let file = URL.applicationSupportDirectory
                .appendingPathComponent("Harness", isDirectory: true).appendingPathComponent("measure-log.txt")
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.dateFormat = "MM-dd HH:mm:ss"
            Task { @MainActor in
                // The job is over when it has worked and then sat idle for a minute. The screen goes
                // back to locking itself then: nobody may be there to do it.
                var worked = false
                var idleSince: Date?
                while !Task.isCancelled {
                    let busy = working()
                    if busy { worked = true; idleSince = nil } else if worked, idleSince == nil { idleSince = Date() }
                    let over = idleSince.map { Date().timeIntervalSince($0) >= 60 } ?? false
                    let device = UIDevice.current
                    let power =
                        switch device.batteryState {
                        case .unplugged: "on battery"
                        case .charging: "charging"
                        case .full: "full"
                        default: "unknown"
                        }
                    let heat =
                        switch ProcessInfo.processInfo.thermalState {
                        case .nominal: "nominal"
                        case .fair: "fair"
                        case .serious: "serious"
                        case .critical: "critical"
                        @unknown default: "unknown"
                        }
                    let line =
                        "\(stamp.string(from: Date())) battery \(Int((device.batteryLevel * 100).rounded()))% \(power), "
                        + "app memory \(footprint()) MB, heat \(heat), \(busy ? "working" : over ? "over" : "idle"), "
                        + "low power \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")\n"
                    if let handle = try? FileHandle(forWritingTo: file) {
                        _ = try? handle.seekToEnd()
                        try? handle.write(contentsOf: Data(line.utf8))
                        try? handle.close()
                    } else {
                        try? Data(line.utf8).write(to: file)
                    }
                    if over {
                        UIApplication.shared.isIdleTimerDisabled = false
                        return
                    }
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        }

        /// The memory iOS counts against the app, in megabytes.
        private static func footprint() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return result == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0
        }
    }
#endif

#if DEBUG
    /// Memory taken and written to, for the launch argument that stands in for the rest of the phone
    /// wanting memory. Filled with noise, so it cannot be squeezed small.
    final class MemoryPressure: @unchecked Sendable {
        private var blocks: [UnsafeMutableRawPointer] = []
        private static let block = 16 << 20

        init(megabytes: Int) {
            for _ in 0 ..< max(0, megabytes) / 16 {
                guard let memory = malloc(Self.block) else { break }
                arc4random_buf(memory, Self.block)
                blocks.append(memory)
            }
        }

        func release() {
            blocks.forEach { free($0) }
            blocks = []
        }
    }
#endif

/// The title of the chat screen: which model is answering, and a way to switch.
struct ModelMenu: View {
    @Environment(AppModel.self) private var app
    var showModels: () -> Void

    var body: some View {
        Menu {
            Picker("Model", selection: Binding(get: { app.library.selected }, set: { if let ref = $0 { app.select(ref) } })) {
                ForEach(app.library.installed) { model in
                    Label(model.name, systemImage: "iphone").tag(ModelRef?.some(.local(model.repo)))
                }
                ForEach(app.library.endpoints) { endpoint in
                    Label(endpoint.name, systemImage: "network").tag(ModelRef?.some(.remote(endpoint.id)))
                }
                if app.appleModelIssue == nil {
                    Label("Apple Intelligence", systemImage: "apple.intelligence").tag(ModelRef?.some(.apple))
                }
                if app.isSimulator {
                    Label("Demo Model", systemImage: "theatermasks").tag(ModelRef?.some(.demo))
                }
            }
            Divider()
            Button("Manage Models…", systemImage: "square.and.arrow.down", action: showModels)
        } label: {
            HStack(spacing: 4) {
                Text(app.name(of: app.library.selected))
                    .font(.headline)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
        }
    }
}

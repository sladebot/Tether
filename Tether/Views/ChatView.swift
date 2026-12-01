import SwiftUI

struct ChatView: View {
    let onSpaces: () -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(TetherAppearance.preferenceKey) private var appearance = TetherAppearance.system
    @FocusState private var composerFocused: Bool
    @State private var input = ""
    @State private var showingConnections = false
    @State private var addingServer = false
    @State private var pendingRouteSwitch: AgentConnection.ConversationRoute?
    @State private var routeToConfigure: AgentConnection.ConversationRoute?
    @State private var showingModels = false
    @State private var showingSteer = false
    @State private var instructions = ""
    @State private var sendingInstructions = false
    @State private var referencedApp: MiniApp?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 18) {
                        if model.selectedConnection != nil { connectionStatus }
                        if model.messages.isEmpty { welcome }
                        ForEach(model.messages) { message in
                            if message.role == .assistant {
                                let activities = model.activities(for: message.turnID)
                                if !activities.isEmpty { AgentProgressCard(activities: activities) }
                            }
                            MessageRow(message: message, pending: isPending(message)).id(message.id)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
                .defaultScrollAnchor(.top)
                .scrollDismissesKeyboard(.interactively)
                .background(Studio.canvas)
                .onChange(of: model.messages) { _, messages in
                    if let last = messages.last { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if let approval = model.pendingApproval {
                        ScrollView { ApprovalCard(approval: approval) }
                            .frame(maxHeight: 180).background(Studio.paper)
                    }
                    conversationRouteToggle
                    composer
                }.fixedSize(horizontal: false, vertical: true)
            }
            .safeAreaInset(edge: .top, spacing: 0) { chatHeader }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingConnections) { NavigationStack { ConnectionListView() } }
            .sheet(isPresented: $addingServer) { NavigationStack { ConnectionEditorView() } }
            .sheet(item: $routeToConfigure) { route in
                NavigationStack {
                    ConnectionEditorView(initialConversationRoute: route, onSaved: {
                        if model.selectedConnection?.conversationRoute == route {
                            model.newConversation()
                        }
                        routeToConfigure = nil
                    })
                }
            }
            .alert("Start a new chat?", isPresented: Binding(
                get: { pendingRouteSwitch != nil },
                set: { if !$0 { pendingRouteSwitch = nil } }
            ), presenting: pendingRouteSwitch) { route in
                Button("Start \(route.title) chat") {
                    openRoute(route)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Your conversation stays on its current provider. Any unsent message will be cleared.")
            }
            .sheet(isPresented: $showingModels) { ModelPickerView() }
            .sheet(isPresented: $showingSteer) {
                NavigationStack {
                    Form {
                        TextField("Additional instructions", text: $instructions, axis: .vertical).lineLimit(4...8)
                        Button("Send instructions") {
                            sendingInstructions = true
                            Task {
                                if await model.steer(instructions) { instructions = ""; showingSteer = false }
                                sendingInstructions = false
                            }
                        }.disabled(sendingInstructions || instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.navigationTitle("Guide this task")
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showingSteer = false } } }
                }.presentationDetents([.medium, .large])
            }
        }
        .onChange(of: model.selectedConversationID) { old, _ in
            if old != nil { input = ""; referencedApp = nil }
        }
    }

    private var chatHeader: some View {
        HStack(spacing: 10) {
            Button { showingConnections = true } label: {
                Image(systemName: "point.3.connected.trianglepath.dotted").frame(width: 44, height: 44)
                    .background(Studio.paper, in: Circle())
            }.accessibilityLabel("Connections")
            VStack(alignment: .leading, spacing: 1) {
                Text("Tether").font(.headline)
                if let route = model.selectedConversation?.route {
                    Label(route.title, systemImage: route.icon).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(model.selectedConnection?.name ?? "Personal agent").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                Picker("Appearance", selection: $appearance) {
                    ForEach(TetherAppearance.allCases, id: \.self) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
            } label: {
                Image(systemName: "circle.lefthalf.filled").frame(width: 44, height: 44)
            }.accessibilityLabel("Appearance").accessibilityValue(appearance.rawValue)
            Button {
                composerFocused = false
                input = ""
                referencedApp = nil
                model.newConversation()
            } label: {
                Text("New chat").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(Studio.paper, in: Capsule())
            }.disabled(model.selectedConnection == nil ||
                       (model.selectedConnection?.conversationRoute != nil && model.selectedConversation?.route == nil))
        }.foregroundStyle(Studio.ink).padding(.horizontal, 18).padding(.vertical, 4).background(Studio.canvas)
    }

    private var conversationRouteToggle: some View {
        let activeRoute = model.selectedConversation?.route
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(AgentConnection.ConversationRoute.allCases) { route in
                    let selected = activeRoute == route
                    let available = model.connections.contains { $0.conversationRoute == route }
                    Button {
                        chooseRoute(route)
                    } label: {
                        VStack(spacing: 2) {
                            Label(route.title, systemImage: route.icon)
                                .font(.subheadline.weight(.semibold))
                            if !available {
                                Text("Set up").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(selected ? Studio.paper : Studio.ink)
                        .background(selected ? Studio.ink : Color.clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint(selected ? "" : available ? "Starts a new chat on this route" : "Opens provider setup")
                }
            }
            .padding(3)
            .background(Studio.paper, in: Capsule())
            if activeRoute == nil, model.selectedConnection?.conversationRoute == nil,
               let connection = model.selectedConnection {
                Text("Using \(connection.name) · Existing connection")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if activeRoute != nil {
                Text("Switching routes starts a new chat")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 4)
        .background(Studio.canvas)
    }

    private func chooseRoute(_ route: AgentConnection.ConversationRoute) {
        guard model.selectedConversation?.route != route else { return }
        composerFocused = false
        if !model.messages.isEmpty || !input.isEmpty || referencedApp != nil {
            pendingRouteSwitch = route
        } else {
            openRoute(route)
        }
    }

    private func openRoute(_ route: AgentConnection.ConversationRoute) {
        if let connection = model.connections.first(where: { $0.conversationRoute == route }) {
            startChat(on: connection)
        } else {
            routeToConfigure = route
        }
    }

    private func startChat(on connection: AgentConnection) {
        input = ""
        referencedApp = nil
        model.startConversation(on: connection)
    }

    private func isPending(_ message: ChatMessage) -> Bool {
        model.selectedConversation?.pendingRun?.assistantMessageID == message.id
    }

    @ViewBuilder private var connectionStatus: some View {
        if let pending = model.selectedConversation?.pendingRun, pending.state == .queued {
            Label(pending.queueReason ?? "Queued on the Studio", systemImage: "clock")
                .statusPill(color: Studio.ink)
        } else if model.selectedConversation?.pendingRun?.state == .waitingForNetwork || !model.isNetworkAvailable {
            Label("Offline — this run will resume automatically", systemImage: "arrow.clockwise.icloud")
                .statusPill(color: Studio.ink)
        } else {
            switch model.connectionState {
            case .idle, .testing:
                Label("Connecting…", systemImage: "circle.dotted").statusPill(color: .secondary)
            case .connected:
                EmptyView()
            case let .failed(message):
                Button { Task { await model.checkSelectedConnection() } } label: {
                    VStack(spacing: 6) {
                        Label("Connection unavailable · Retry", systemImage: "exclamationmark.triangle.fill")
                        Text(message).font(.caption).multilineTextAlignment(.center)
                    }.statusPill(color: Studio.ink)
                }.accessibilityHint(message)
            }
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            AgentLoop().frame(width: 56, height: 56)
            Text(model.selectedConnection == nil ? "Meet your agent." : "What’s on your mind?")
                .font(.system(.largeTitle, design: .rounded, weight: .bold)).foregroundStyle(Studio.ink)
            if model.selectedConnection == nil {
                Text("Bring your own model. Connect Tether to Hermes on your computer to start a conversation or build a personal tool.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Connect to Hermes") { addingServer = true }.buttonStyle(TetherPrimaryButtonStyle())
            } else if model.selectedConnection?.conversationRoute != nil && model.selectedConversation?.route == nil {
                Text("Choose Private or Cloud to start a chat.").foregroundStyle(.secondary)
            } else {
                suggestion("Plan my day", icon: "sun.horizon") {
                    input = "Help me plan my day. Ask me about my priorities first."; composerFocused = true
                }
                suggestion("Think through an idea", icon: "lightbulb") {
                    input = "Help me think through an idea. Here’s what I have so far: "; composerFocused = true
                }
                suggestion("Build a personal tool", icon: "square.grid.2x2", action: onSpaces)
            }
        }.padding(10).frame(maxWidth: 560, alignment: .leading)
    }

    private func suggestion(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon).frame(width: 28).foregroundStyle(Studio.accent)
                Text(title).font(.body.weight(.medium))
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption)
            }.foregroundStyle(Studio.ink).padding(.horizontal, 16).frame(minHeight: 48)
                .background(Studio.paper, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var composer: some View {
        if let connection = model.selectedConnection,
           connection.conversationRoute == nil || model.selectedConversation?.route == connection.conversationRoute {
            VStack(alignment: .leading, spacing: 4) {
                if let app = referencedApp {
                    HStack {
                        Label(app.title, systemImage: "app.dashed").font(.subheadline)
                        Button("Remove", systemImage: "xmark.circle") { referencedApp = nil }.labelStyle(.iconOnly)
                    }.padding(.horizontal, 8)
                }
                if input.split(separator: " ", omittingEmptySubsequences: false).last?.hasPrefix("@") == true {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(model.miniApps.filter { app in
                                let query = String(input.split(separator: " ", omittingEmptySubsequences: false).last?.dropFirst() ?? "".dropFirst())
                                return query.isEmpty || app.title.localizedCaseInsensitiveContains(query)
                            }) { app in
                                Button("@\(app.title)") {
                                    referencedApp = app
                                    if let range = input.range(of: "@", options: .backwards) { input.replaceSubrange(range.lowerBound..., with: "@\(app.title) ") }
                                }.buttonStyle(.bordered)
                            }
                        }
                    }
                }
                HStack(alignment: .bottom, spacing: 6) {
                    TextField("Ask Tether…", text: $input, axis: .vertical)
                        .focused($composerFocused).accessibilityIdentifier("chat.input")
                        .lineLimit(1...6).textFieldStyle(.plain).padding(.horizontal, 8)
                        .frame(minHeight: 44).onSubmit(submit)
                    if model.isResponding {
                        Button(action: model.stop) {
                            Image(systemName: "stop.fill").frame(width: 44, height: 44)
                                .background(Studio.accent, in: Circle()).foregroundStyle(Studio.paper)
                        }.accessibilityLabel(model.selectedConversation?.pendingRun?.stopRequested != true ? "Stop response" : "Stopping response")
                            .disabled(model.selectedConversation?.pendingRun?.stopRequested == true)
                    } else {
                        Button(action: submit) {
                            Image(systemName: "arrow.up").font(.headline).frame(width: 44, height: 44)
                                .background(canSend ? Studio.accent : Studio.wash, in: Circle())
                                .foregroundStyle(canSend ? Studio.paper : Studio.accent)
                        }.accessibilityLabel("Send message").accessibilityIdentifier("chat.send").disabled(!canSend)
                    }
                }.buttonStyle(.plain)
                HStack(spacing: 12) {
                    if model.selectedConnection?.transport == .apiServer && model.selectedConnection?.conversationRoute == nil {
                        Button { showingModels = true } label: {
                            Label(model.selectedModelChoice?.model ?? model.defaultModelName ?? "Hermes default", systemImage: "cpu")
                                .lineLimit(1).frame(minHeight: 44)
                        }.accessibilityLabel("Choose model")
                    }
                    Spacer()
                    if model.selectedConversation?.pendingRun?.runID != nil && model.selectedConversation?.pendingRun?.state != .queued {
                        Button("Guide task", systemImage: "text.bubble") { showingSteer = true }
                    }
                    if !model.miniApps.isEmpty {
                        Menu {
                            ForEach(model.miniApps) { app in
                                Button(app.title) { referencedApp = app; composerFocused = true }
                            }
                        } label: { Image(systemName: "paperclip").frame(width: 44, height: 44) }
                        .accessibilityLabel("Reference a space")
                    }
                }.font(.caption.weight(.medium)).padding(.leading, 8)
            }.padding(10).background(Studio.paper, in: RoundedRectangle(cornerRadius: 24))
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(Studio.accent.opacity(0.16)) }
                .padding(.horizontal, 14).padding(.vertical, 6).background(Studio.canvas)
        }
    }

    private var canSend: Bool {
        model.selectedConnection != nil && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !value.isEmpty, !model.isResponding else { return }
        input = ""
        model.send(value, referencing: referencedApp)
        referencedApp = nil
    }
}

private struct MessageRow: View {
    @State private var copied = false
    let message: ChatMessage
    let pending: Bool
    var body: some View {
        HStack(alignment: .top) {
            if message.role == .user { Spacer(minLength: 46) }
            if message.role == .assistant {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        AgentLoop().frame(width: 26, height: 26)
                        Text("Tether").font(.subheadline.bold()).foregroundStyle(Studio.ink)
                    }
                    if message.content.isEmpty && pending {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Working…") }.foregroundStyle(.secondary)
                    } else {
                        ChatMessageContent(content: message.content, markdown: true)
                        if !pending {
                            Button { UIPasteboard.general.string = message.content; copied = true } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(copied ? "Copied" : "Copy response")
                        }
                    }
                }
                Spacer(minLength: 24)
            } else {
                ChatMessageContent(content: message.content, markdown: false).padding(.horizontal, 15).padding(.vertical, 10)
                    .background(Studio.wash, in: RoundedRectangle(cornerRadius: 18))
            }
        }.frame(maxWidth: .infinity)
    }
}

enum ChatWidgetPart: Equatable {
    case text(String)
    case widget(String)

    static func parse(_ content: String) -> [Self] {
        // Match Markdown code first so examples of widget syntax stay readable.
        let tokens = #/(?m)^[ \t]{0,3}```[^\r\n]*\r?\n[\s\S]*?(?:^[ \t]{0,3}```[ \t]*(?=\r?$)|\z)|`+[^\r\n`]*`+|::widget\s*\{((?:[^{}"'\\]|"(?:\\[^\r\n]|[^"\\\r\n])*"|'(?:\\[^\r\n]|[^'\\\r\n])*')*)\}/#
        let attribute = #/\s*([a-zA-Z][\w-]*)\s*=\s*(?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)')/#
        var parts: [Self] = []
        var start = content.startIndex
        for token in content.matches(of: tokens) {
            guard let attributes = token.output.1 else { continue }
            var rest = attributes[...]
            var values: [String: String] = [:]
            while let entry = rest.prefixMatch(of: attribute) {
                let key = String(entry.output.1)
                guard values[key] == nil else { break }
                let quoted = entry.output.2 ?? entry.output.3 ?? ""
                values[key] = String(quoted).replacing(#/\\(["'\\])/#) { $0.output.1 }
                rest = rest[entry.range.upperBound...]
            }
            guard rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let id = values["id"], !id.trimmingCharacters(in: .whitespaces).isEmpty,
                  let alt = values["alt"], !alt.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if start < token.range.lowerBound {
                parts.append(.text(String(content[start..<token.range.lowerBound])))
            }
            parts.append(.widget(alt))
            start = token.range.upperBound
        }
        if start < content.endIndex {
            parts.append(.text(String(content[start...])))
        }
        return parts
    }
}

struct ChatMessageContent: View {
    let content: String
    let markdown: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ChatWidgetPart.parse(content).enumerated()), id: \.offset) { _, part in
                switch part {
                case .text(let value):
                    Group {
                        if markdown { Text(.init(value)) }
                        else { Text(value) }
                    }.textSelection(.enabled).lineSpacing(5)
                case .widget(let summary):
                    widget(summary)
                }
            }
        }
    }

    private func widget(_ summary: String) -> some View {
        let fields = summary.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        let memory = fields.first?.hasPrefix("Memory: ") == true
        return VStack(alignment: .leading, spacing: 8) {
            Label(memory ? "Memory" : "Widget", systemImage: memory ? "memorychip" : "rectangle.on.rectangle")
                .font(.subheadline.bold())
                .accessibilityAddTraits(.isHeader)
            if memory, let first = fields.first {
                Text(first.dropFirst("Memory: ".count)).font(.title3.bold())
                ForEach(Array(fields.dropFirst().enumerated()), id: \.offset) { _, detail in
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text(summary).font(.subheadline)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Studio.paper, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(Studio.ink.opacity(0.18)) }
        .accessibilityElement(children: .combine)
    }
}

private struct AgentProgressCard: View {
    let activities: [AgentActivity]
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(activities) { activity in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(for: activity.state)).foregroundStyle(Studio.ink).frame(width: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(activity.title).font(.subheadline.weight(.medium))
                            if let detail = activity.detail, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(4) }
                        }
                    }
                }
            }.padding(.top, 12)
        } label: {
            HStack {
                Image(systemName: "list.bullet.indent")
                Text(activities.contains(where: { $0.state == .failed }) ? "Review task activity" : "Task activity")
                Spacer(); Text("\(activities.count)").font(.caption).foregroundStyle(.secondary)
            }.font(.subheadline.weight(.medium))
        }.foregroundStyle(.secondary).padding(.vertical, 6)
    }
    private func symbol(for state: AgentActivity.State) -> String {
        switch state { case .running: "circle.dotted"; case .completed: "checkmark.circle.fill"; case .failed: "xmark.circle.fill" }
    }

}

private struct ApprovalCard: View {
    @EnvironmentObject private var model: AppModel
    let approval: RunApproval

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Permission required", systemImage: "hand.raised.fill").font(.headline).foregroundStyle(Studio.ink)
            Text(approval.command).font(.subheadline).textSelection(.enabled)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 125))]) {
                ForEach(approval.choices, id: \.self) { choice in
                    if choice == "deny" {
                        Button(label(for: choice)) { model.resolveApproval(choice) }.buttonStyle(.bordered)
                    } else {
                        Button(label(for: choice)) { model.resolveApproval(choice) }.buttonStyle(TetherPrimaryButtonStyle())
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Studio.wash, in: RoundedRectangle(cornerRadius: 16))
    }

    private func label(for choice: String) -> String {
        switch choice {
        case "once": "Allow once"
        case "session": "This chat"
        case "always": "Always"
        case "deny": "Deny"
        default: choice.capitalized
        }
    }
}

struct TaskHistory: View {
    @EnvironmentObject private var model: AppModel
    let open: () -> Void
    @State private var search = ""

    private var tasks: [Conversation] {
        model.allConversations.filter { !$0.messages.isEmpty && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(tasks) { task in
                    Button {
                        model.selectConversation(task)
                        open()
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: task.pendingRun == nil ? "bubble.left.and.text.bubble.right" : "hourglass")
                                .foregroundStyle(Studio.accent).frame(width: 40, height: 46)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(task.title).font(.headline).foregroundStyle(Studio.ink).lineLimit(2)
                                if let status = task.activityStatus {
                                    Text([task.route?.title, status].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let reason = task.pendingRun?.queueReason {
                                        Text(reason).font(.caption).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text(task.updatedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }.listRowBackground(Studio.paper)
                }.onDelete { offsets in
                    let removed = offsets.map { tasks[$0] }
                    for task in removed { model.deleteConversation(task) }
                }
            }
            .scrollContentBackground(.hidden).background(Studio.canvas)
            .overlay {
                if tasks.isEmpty {
                    if search.isEmpty {
                        ContentUnavailableView {
                            Label("Your activity", systemImage: "clock.arrow.circlepath")
                        } description: { Text("Return to conversations and follow work in progress here.") }
                          actions: { Button("Open agent", action: open).buttonStyle(TetherPrimaryButtonStyle()) }
                    } else { ContentUnavailableView.search(text: search) }
                }
            }
            .searchable(text: $search, prompt: "Find a conversation")
            .navigationTitle("Activity")
            .task {
                while !Task.isCancelled {
                    await model.refreshInactiveActivity()
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        }
    }
}

private struct ModelPickerView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    private var filtered: [ModelChoice] {
        guard !search.isEmpty else { return model.modelChoices }
        return model.modelChoices.filter { $0.model.localizedCaseInsensitiveContains(search) || $0.providerName.localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        NavigationStack {
            List {
                Button { model.selectModel(nil); dismiss() } label: {
                    modelRow(title: "Hermes default", subtitle: model.defaultModelName ?? "Use the server’s configured model", selected: model.selectedModelChoice == nil)
                }
                ForEach(Dictionary(grouping: filtered, by: \.provider).keys.sorted(), id: \.self) { provider in
                    let choices = filtered.filter { $0.provider == provider }
                    Section(choices.first?.providerName ?? provider) {
                        ForEach(choices) { choice in
                            Button { model.selectModel(choice); dismiss() } label: {
                                modelRow(title: choice.model, subtitle: choice.provider, selected: model.selectedModelChoice == choice)
                            }
                        }
                    }
                }
            }
            .overlay { if model.isLoadingModels { ProgressView("Loading models…") } }
            .searchable(text: $search, prompt: "Search models")
            .task { await model.refreshModelChoices() }
            .scrollContentBackground(.hidden).background(Studio.canvas)
            .navigationTitle("Model for this chat")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Refresh") { Task { await model.refreshModelChoices() } } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
    private func modelRow(title: String, subtitle: String, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading) { Text(title).foregroundStyle(.primary); Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            Spacer(); if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
        }
    }
}

private extension View {
    func statusPill(color: Color) -> some View {
        self.font(.caption).foregroundStyle(color).padding(.horizontal, 10).padding(.vertical, 5).background(color.opacity(0.1), in: Capsule())
    }
}

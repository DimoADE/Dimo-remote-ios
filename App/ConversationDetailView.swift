import CompanionCore
import SwiftUI

struct ConversationDetailView: View {
    @State private var model: ConversationModel
    @State private var draft = ""
    @State private var menu: ComposerMenu?
    @State private var panel: DetailPanel?
    @State private var created: ConversationListItem?
    @State private var diffChange: FileChangeItem?
    @State private var showHandoff = false
    @State private var showSideChat = false
    @State private var showRemoteScreenMini = false
    @State private var showRemoteScreenFull = false
    @State private var remoteScreenController: RemoteScreenController
    @State private var sideChat: SideChatController
    @Environment(ServerStore.self) private var servers
    @AppStorage("vibex.customRelayModels") private var customRelayModelsJSON: String = "[]"

    // Scroll safe-zone & floating bottom indicator state
    @State private var distanceFromBottom: CGFloat = 0
    @State private var userDetachedFromBottom = false
    @State private var isUserDraggingScroll = false
    @State private var unreadMessageUpdates = 0
    @State private var hasPerformedInitialScroll = false
    @State private var workspaceDiffCount = 0

    private let bottomSafeZoneThreshold: CGFloat = 56

    private var totalChangeCount: Int {
        let turnChanges = Set(model.items.flatMap(\.changes).map(\.path)).count
        return max(workspaceDiffCount, turnChanges)
    }

    private var isInBottomSafeZone: Bool {
        !userDetachedFromBottom && !isUserDraggingScroll && distanceFromBottom <= bottomSafeZoneThreshold
    }

    @Environment(\.dismiss) private var dismiss
    var onBack: (() -> Void)?
    var onMessageSent: ((String) -> Void)?
    var onTurnFinishedWhileViewing: (() -> Void)?

    init(
        client: HostClient,
        conversation: ConversationListItem,
        initialPrompt: PendingInitialPrompt? = nil,
        onBack: (() -> Void)? = nil,
        onMessageSent: ((String) -> Void)? = nil,
        onTurnFinishedWhileViewing: (() -> Void)? = nil
    ) {
        _sideChat = State(initialValue: SideChatController(client: client, conversationID: conversation.id))
        _remoteScreenController = State(initialValue: RemoteScreenController(client: client))
        _model = State(
            initialValue: ConversationModel(
                client: client,
                conversation: conversation,
                initialPrompt: initialPrompt
            )
        )
        self.onBack = onBack
        self.onMessageSent = onMessageSent
        self.onTurnFinishedWhileViewing = onTurnFinishedWhileViewing
    }

    var body: some View {
        VStack(spacing: 0) {
            levelTwoHeaderBar

            if showRemoteScreenMini && !showRemoteScreenFull {
                RemoteScreenMiniPreviewCard(
                    controller: remoteScreenController,
                    onExpand: {
                        showRemoteScreenFull = true
                    },
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showRemoteScreenMini = false
                        }
                        remoteScreenController.stop()
                    }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            messages
                .overlay {
                    if menu != nil {
                        Color.clear.contentShape(Rectangle()).onTapGesture { menu = nil }
                    }
                }
            if !model.items.currentPlan.isEmpty {
                TaskDock(tasks: model.items.currentPlan, running: model.isThinkingOrRunning)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            if let question = model.session.pendingQuestions.first {
                ApprovalCard(request: question, busy: model.busy) { content in
                    Task { await model.respond(to: question, content: content) }
                }
                .id(question.id)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            if let prompt = model.session.pendingPermissions.first {
                PermissionBanner(prompt: prompt, busy: model.busy) { option, persist in
                    Task { await model.respond(to: prompt, option: option, persist: persist) }
                }
            }
            if let message = model.actionError {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            }
            if let banner = model.visibleRateLimit {
                RateLimitRecoveryBanner(
                    banner: banner,
                    engine: AgentBrand.displayName(model.conversation.agent_id, hostName: model.currentAgent?.displayName),
                    writable: connectionWritable,
                    autoResume: { Task { await model.setRateLimitAutoResume(true) } },
                    cancelWait: { Task { await model.cancelRateLimitWait() } }
                )
            }
            if model.isThinkingOrRunning {
                SteeringHint(supported: model.steeringSupported)
            }
            promptBar.padding(.top, 6)
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .sheet(item: $panel) { panel in
            switch panel {
            case .files:
                FileBrowserView(client: model.client, workspaceID: model.conversation.workspace_id)
            case .changes:
                DiffListView(client: model.client, workspaceID: model.conversation.workspace_id)
            }
        }
        .sheet(isPresented: $showHandoff) {
            EngineHandoffSheet(
                client: model.client,
                conversationID: model.conversation.id,
                agents: model.agents,
                currentAgentID: model.conversation.agent_id ?? "",
                writable: connectionWritable && !model.isThinkingOrRunning,
                onDone: { Task { await model.reload() } }
            )
        }
        .sheet(isPresented: $showSideChat) {
            SideChatSheet(controller: sideChat, items: model.items)
        }
        .fullScreenCover(isPresented: $showRemoteScreenFull) {
            RemoteScreenView(controller: remoteScreenController)
        }
        .sheet(item: $diffChange) { change in
            if let hunks = change.hunks {
                NavigationStack {
                    DiffFileView(
                        client: model.client,
                        workspaceID: model.conversation.workspace_id,
                        diff: FileDiff(path: change.path, hunks: hunks)
                    )
                }
            } else {
                FileDiffSheet(client: model.client, workspaceID: model.conversation.workspace_id, path: change.path)
            }
        }
        .onDisappear {
            dismissKeyboard()
            if !showRemoteScreenFull {
                remoteScreenController.stop()
            }
            model.stopActivity()
        }
        .navigationDestination(item: $created) { ConversationDetailView(client: model.client, conversation: $0) }
        .background { Color(.systemGroupedBackground).ignoresSafeArea() }
        .task {
            if let failedDraft = await model.dispatchInitialPromptIfNeeded() {
                draft = failedDraft
            }
        }
        .task {
            while !Task.isCancelled {
                await model.reload()
                if model.isActivelyStreaming {
                    try? await Task.sleep(for: .milliseconds(140))
                } else {
                    for _ in 0..<6 {
                        if Task.isCancelled || model.isActivelyStreaming { break }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
        }
        .task {
            if let diffs = try? await model.client.workspaceDiff(workspaceID: model.conversation.workspace_id) {
                workspaceDiffCount = diffs.count
            }
        }
        .onChange(of: model.isThinkingOrRunning) { wasRunning, running in
            if !running {
                let shouldMarkViewed = wasRunning
                    && model.session.pendingPermissions.isEmpty
                    && model.session.pendingQuestions.isEmpty
                Task {
                    if shouldMarkViewed {
                        try? await model.client.markSessionViewed(sessionID: model.conversation.id)
                        onTurnFinishedWhileViewing?()
                    }
                    if let diffs = try? await model.client.workspaceDiff(workspaceID: model.conversation.workspace_id) {
                        workspaceDiffCount = diffs.count
                    }
                }
            }
        }
    }

    private var connectionWritable: Bool { servers.isOnline && servers.isSessionConnected }

    private var levelTwoHeaderBar: some View {
        HStack(spacing: 12) {
            FloatingCircleBackButton {
                if let onBack {
                    onBack()
                } else {
                    dismiss()
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if model.isThinkingOrRunning {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                    }
                    Text(model.conversation.title ?? "未命名会话")
                        .font(.system(size: 16.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                HStack(spacing: 4.5) {
                    AgentIconView(agent: model.conversation.agent_id, size: 11.5)
                    Text(model.currentModelLabel ?? AgentBrand.displayName(model.conversation.agent_id))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showRemoteScreenMini.toggle()
                }
                if !showRemoteScreenMini {
                    remoteScreenController.stop()
                }
            } label: {
                Image(systemName: "display")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(showRemoteScreenMini ? Color.accentColor : Color.primary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("远程屏幕")

            Menu {
                Button(showRemoteScreenMini ? "关闭远程小窗" : "远程屏幕", systemImage: "display") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showRemoteScreenMini.toggle()
                    }
                    if !showRemoteScreenMini {
                        remoteScreenController.stop()
                    }
                }
                Button("切换引擎…", systemImage: "arrow.left.arrow.right") { showHandoff = true }
                    .disabled(!connectionWritable || model.isThinkingOrRunning)
                Button("旁路对话", systemImage: "bubble.left.and.bubble.right") { showSideChat = true }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }

            WorkspaceDualToolsCapsule(
                changeCount: totalChangeCount,
                onOpenChanges: { panel = .changes },
                onOpenFiles: { panel = .files }
            )
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: Prompt bar

    private var promptBar: some View {
        PromptBar(
            draft: $draft,
            menu: $menu,
            isRunning: model.isThinkingOrRunning,
            busy: model.busy,
            hasAlert: !model.session.pendingPermissions.isEmpty,
            modelName: model.currentModelLabel,
            agentID: model.conversation.agent_id,
            agentName: AgentBrand.displayName(model.conversation.agent_id, hostName: model.currentAgent?.displayName),
            modelChoices: modelChoices,
            otherModelGroups: [],
            otherAgentNote: nil,
            accessChoices: model.accessModes.map {
                PromptChoice(
                    id: $0.id,
                    title: $0.label,
                    detail: $0.description,
                    icon: "shield",
                    selected: $0.id == model.currentAccessModeID
                )
            },
            extraChoices: model.extraOptions.map {
                PromptChoice(id: "option:" + $0.key, title: $0.label, tag: $0.currentLabel, icon: "slider.horizontal.3")
            },
            effort: effort,
            openFiles: { panel = .files },
            onRefreshCatalog: { Task { await model.refreshCatalog() } },
            commandClient: model.client,
            workspaceID: model.conversation.workspace_id,
            conversationID: model.conversation.id,
            catalogAgents: model.agents,
            send: {},
            sendText: { sentText in
                userDetachedFromBottom = false
                isUserDraggingScroll = false
                distanceFromBottom = 0
                unreadMessageUpdates = 0
                onMessageSent?(sentText)
                Task {
                    let ok = await model.submit(sentText)
                    if !ok {
                        draft = sentText
                    }
                }
            },
            stop: { Task { await model.cancelTurn() } },
            pickModel: { id in
                guard let (option, choice) = findModelChoice(id) else { return }
                menu = nil
                Task { await model.set(option, to: choice) }
            },
            onAddCustomModel: { rawModel in
                let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                var list = customRelayModels
                if !list.contains(trimmed) {
                    list.insert(trimmed, at: 0)
                    if let data = try? JSONEncoder().encode(list),
                       let str = String(data: data, encoding: .utf8) {
                        customRelayModelsJSON = str
                    }
                }
                menu = nil
                Task { await model.setCustomModel(trimmed) }
            },
            pickAccess: { id in
                guard let mode = model.accessModes.first(where: { $0.id == id }) else { return }
                menu = nil
                Task { await model.setMode(mode) }
            },
            pickExtra: { id in
                guard let option = model.extraOptions.first(where: { "option:" + $0.key == id }),
                      let next = nextChoice(of: option)
                else { return }
                Task { await model.set(option, to: next) }
            },
            setEffort: { index in
                guard let option = model.effortOption, option.choices.indices.contains(index),
                      index != effort?.index
                else { return }
                Task { await model.set(option, to: option.choices[index]) }
            }
        )
    }

    private var customRelayModels: [String] {
        guard let data = customRelayModelsJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return decoded.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var modelChoices: [PromptChoice] {
        var choices: [PromptChoice] = model.modelOptions.flatMap { option in
            option.choices.map {
                PromptChoice(
                    id: option.key + "|" + $0.id,
                    title: $0.label,
                    tag: $0.description,
                    agentID: model.conversation.agent_id,
                    selected: $0.value == model.value(of: option)
                )
            }
        }
        let optionKey = model.modelOptions.first?.key ?? "model"
        let currentVal: String? = {
            guard let opt = model.modelOptions.first, case .string(let s) = model.value(of: opt) else { return nil }
            return s
        }()
        for custom in customRelayModels {
            let choiceID = "\(optionKey)|\(custom)"
            if !choices.contains(where: { $0.id == choiceID || $0.title == custom }) {
                choices.insert(
                    PromptChoice(
                        id: choiceID,
                        title: custom,
                        tag: "自定义 / 中转",
                        agentID: model.conversation.agent_id,
                        selected: currentVal == custom
                    ),
                    at: 0
                )
            }
        }
        return choices
    }

    private func findModelChoice(_ id: String) -> (ConfigOption, ConfigChoice)? {
        for option in model.modelOptions {
            if let choice = option.choices.first(where: { option.key + "|" + $0.id == id }) {
                return (option, choice)
            }
        }
        if let option = model.modelOptions.first {
            let prefix = option.key + "|"
            if id.hasPrefix(prefix) {
                let raw = String(id.dropFirst(prefix.count))
                return (option, CatalogAgent.makeCustomChoice(raw))
            }
        }
        return nil
    }

    private var effort: PromptEffort? {
        guard let option = model.effortOption, option.choices.count > 1 else { return nil }
        let value = model.value(of: option)
        let index = option.choices.firstIndex { $0.value == value } ?? 0
        return PromptEffort(levels: option.choices.map(\.label), index: index)
    }

    private func nextChoice(of option: ConfigOption) -> ConfigChoice? {
        guard !option.choices.isEmpty else { return nil }
        let value = model.value(of: option)
        let current = option.choices.firstIndex { $0.value == value } ?? -1
        return option.choices[(current + 1) % option.choices.count]
    }

    // MARK: Messages

    @ViewBuilder
    private var messages: some View {
        if model.hasLoaded {
            if model.items.isEmpty {
                ContentUnavailableView("还没有消息", systemImage: "text.bubble")
            } else {
                GeometryReader { scrollGeo in
                    let containerWidth = max(0, scrollGeo.size.width)
                    let viewportHeight = max(0, scrollGeo.size.height)
                    let contentWidth = max(0, containerWidth - 28)
                    ScrollViewReader { proxy in
                        ZStack(alignment: .bottom) {
                            ScrollView(.vertical, showsIndicators: true) {
                                VStack(alignment: .leading, spacing: 16) {
                                    ForEach(model.items) { item in
                                        MessageRow(
                                            item: item,
                                            agentID: model.conversation.agent_id,
                                            modelName: model.currentModelLabel,
                                            isLast: item.id == model.items.last?.id,
                                            running: model.isThinkingOrRunning,
                                            openDiff: { diffChange = $0 }
                                        )
                                        .frame(width: contentWidth, alignment: .leading)
                                        .id(item.id)
                                    }
                                    if model.isThinkingOrRunning && model.items.last?.role != .assistant {
                                        LoadingState(label: "正在思考").id("loading")
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id("conversation-bottom")
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .frame(width: containerWidth, alignment: .leading)
                                .background(
                                    GeometryReader { contentGeo in
                                        let frame = contentGeo.frame(in: .named("conversationScroll"))
                                        let rawDist = max(0, frame.maxY - viewportHeight)
                                        Color.clear
                                            .onAppear {
                                                handleScrollMetrics(
                                                    distance: rawDist,
                                                    contentHeight: frame.height,
                                                    viewportHeight: viewportHeight
                                                )
                                            }
                                            .onChange(of: Int(rawDist.rounded())) { _, _ in
                                                handleScrollMetrics(
                                                    distance: rawDist,
                                                    contentHeight: frame.height,
                                                    viewportHeight: viewportHeight
                                                )
                                            }
                                    }
                                )
                            }
                            .coordinateSpace(name: "conversationScroll")
                            .scrollDismissesKeyboard(.interactively)
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 5)
                                    .onChanged { value in
                                        isUserDraggingScroll = true
                                        // Finger pulling down (positive translation.height) = scrolling upward away from bottom
                                        if value.translation.height > 10 {
                                            if !userDetachedFromBottom {
                                                userDetachedFromBottom = true
                                            }
                                        } else if value.translation.height < -18 && distanceFromBottom <= bottomSafeZoneThreshold {
                                            userDetachedFromBottom = false
                                            unreadMessageUpdates = 0
                                        }
                                    }
                                    .onEnded { value in
                                        isUserDraggingScroll = false
                                        if value.translation.height > 14 {
                                            userDetachedFromBottom = true
                                        } else if value.translation.height < -24 && distanceFromBottom <= bottomSafeZoneThreshold {
                                            userDetachedFromBottom = false
                                            unreadMessageUpdates = 0
                                        }
                                    }
                            )
                            .onAppear {
                                scrollToBottomImmediately(proxy: proxy)
                            }
                            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                                Task {
                                    await model.reload()
                                    if isInBottomSafeZone {
                                        proxy.scrollTo("conversation-bottom", anchor: .bottom)
                                    }
                                }
                            }
                            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("vibex.didReturnToConversationsTab"))) { _ in
                                Task {
                                    await model.reload()
                                    if isInBottomSafeZone {
                                        proxy.scrollTo("conversation-bottom", anchor: .bottom)
                                    }
                                }
                            }
                            .onChange(of: model.items.count) { oldCount, newCount in
                                guard newCount > oldCount else { return }
                                if !hasPerformedInitialScroll {
                                    scrollToBottomImmediately(proxy: proxy)
                                } else if isInBottomSafeZone {
                                    withAnimation(.smooth(duration: 0.2)) {
                                        proxy.scrollTo("conversation-bottom", anchor: .bottom)
                                    }
                                } else {
                                    unreadMessageUpdates += max(1, newCount - oldCount)
                                }
                            }
                            .onChange(of: model.items.last?.text.count) { _, _ in
                                guard model.isActivelyStreaming else { return }
                                if isInBottomSafeZone {
                                    proxy.scrollTo("conversation-bottom", anchor: .bottom)
                                } else if unreadMessageUpdates == 0 {
                                    unreadMessageUpdates = 1
                                }
                            }
                            .onChange(of: model.items.last?.segments.count) { oldSegs, newSegs in
                                guard model.isActivelyStreaming else { return }
                                if isInBottomSafeZone {
                                    withAnimation(.smooth(duration: 0.16)) {
                                        proxy.scrollTo("conversation-bottom", anchor: .bottom)
                                    }
                                } else if (newSegs ?? 0) > (oldSegs ?? 0) {
                                    unreadMessageUpdates += 1
                                }
                            }

                            if shouldShowScrollToBottomButton {
                                scrollToBottomButton(proxy: proxy)
                                    .padding(.bottom, 12)
                                    .transition(.scale(scale: 0.88, anchor: .bottom).combined(with: .opacity))
                                    .zIndex(10)
                            }
                        }
                        .animation(.spring(response: 0.24, dampingFraction: 0.84), value: shouldShowScrollToBottomButton)
                        .animation(.spring(response: 0.24, dampingFraction: 0.84), value: unreadMessageUpdates)
                    }
                }
            }
        } else if let message = model.loadError {
            LoadFailureView(message: message) { Task { await model.reload() } }
        } else {
            ConversationTimelineSkeletonView()
        }
    }

    private func handleScrollMetrics(
        distance: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat
    ) {
        guard viewportHeight > 0 else { return }
        distanceFromBottom = distance
        if contentHeight <= viewportHeight + 20 {
            if userDetachedFromBottom && !isUserDraggingScroll {
                userDetachedFromBottom = false
                unreadMessageUpdates = 0
            }
            return
        }
        if distance <= 36 && !isUserDraggingScroll {
            if userDetachedFromBottom {
                userDetachedFromBottom = false
            }
            if unreadMessageUpdates != 0 {
                unreadMessageUpdates = 0
            }
        } else if distance > bottomSafeZoneThreshold {
            if !userDetachedFromBottom {
                userDetachedFromBottom = true
            }
        }
    }

    private var shouldShowScrollToBottomButton: Bool {
        userDetachedFromBottom || distanceFromBottom > bottomSafeZoneThreshold || unreadMessageUpdates > 0
    }

    private func scrollToBottomImmediately(proxy: ScrollViewProxy) {
        userDetachedFromBottom = false
        unreadMessageUpdates = 0
        proxy.scrollTo("conversation-bottom", anchor: .bottom)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            if !userDetachedFromBottom {
                proxy.scrollTo("conversation-bottom", anchor: .bottom)
            }
            try? await Task.sleep(for: .milliseconds(120))
            if !userDetachedFromBottom {
                proxy.scrollTo("conversation-bottom", anchor: .bottom)
                hasPerformedInitialScroll = true
            }
        }
    }

    @ViewBuilder
    private func scrollToBottomButton(proxy: ScrollViewProxy) -> some View {
        let showExtendedLabel = unreadMessageUpdates > 0 || model.session.isTurnRunning
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            userDetachedFromBottom = false
            isUserDraggingScroll = false
            distanceFromBottom = 0
            unreadMessageUpdates = 0
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                proxy.scrollTo("conversation-bottom", anchor: .bottom)
            }
        } label: {
            HStack(spacing: 6) {
                if model.session.isTurnRunning || unreadMessageUpdates > 0 {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6.5, height: 6.5)
                }

                if showExtendedLabel {
                    if unreadMessageUpdates > 0 {
                        Text("\(unreadMessageUpdates) 条新动态")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                    } else if model.session.isTurnRunning {
                        Text("跟随最新回答")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, showExtendedLabel ? 13 : 0)
            .frame(minWidth: 34, minHeight: 34)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("滚动到最底部")
    }
}

extension String: @retroactive Identifiable {
    public var id: String { self }
}

enum DetailPanel: String, Identifiable {
    case files, changes
    var id: String { rawValue }
}

private struct MessageRow: View {
    let item: TimelineItem
    let agentID: String?
    let modelName: String?
    let isLast: Bool
    let running: Bool
    let openDiff: (FileChangeItem) -> Void

    @State private var processExpanded = false

    private var lastTextSegmentID: String? {
        item.segments.last { segment in
            if case .text = segment { return true }
            return false
        }?.id
    }

    private var hasProcessSteps: Bool {
        if !item.thinking.isEmpty || !item.tools.isEmpty || !item.changes.isEmpty {
            return true
        }
        return item.segments.contains { seg in
            switch seg {
            case .thinking, .tools: return true
            case .text: return false
            }
        }
    }

    private var textSegments: [(id: String, text: String)] {
        if item.segments.isEmpty {
            guard !item.text.isEmpty else { return [] }
            return [(id: "\(item.id)-text", text: item.text)]
        }
        return item.segments.compactMap { seg in
            if case let .text(id, text) = seg, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (id: id, text: text)
            }
            return nil
        }
    }

    private var workedForLabel: String {
        let streaming = running && isLast
        if streaming && textSegments.isEmpty && item.text.isEmpty {
            return "Working…"
        }
        let ms = item.durationMs ?? 60_000
        let totalMinutes = max(1, Int((Double(ms) / 60_000.0).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return "Worked for \(hours)h \(minutes)m"
    }

    var body: some View {
        switch item.role {
        case .divider:
            HandoffDividerRow(label: item.text)
        case .user:
            let extracted = AttachmentImageStore.shared.extractUserAttachments(from: item.text)
            HStack {
                Spacer(minLength: 56)
                VStack(alignment: .trailing, spacing: 6) {
                    if !extracted.items.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(extracted.items) { imgItem in
                                MarkdownImageFrameView(
                                    src: imgItem.urlString ?? imgItem.id,
                                    alt: imgItem.title,
                                    fixedImage: imgItem.image
                                )
                            }
                        }
                    }
                    if !extracted.cleanText.isEmpty {
                        Text(extracted.cleanText)
                            .font(.system(size: 14.5))
                            .lineSpacing(3)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(
                                        Color(
                                            UIColor { traits in
                                                traits.userInterfaceStyle == .dark
                                                    ? UIColor(white: 0.15, alpha: 1.0)
                                                    : UIColor(white: 0.945, alpha: 1.0)
                                            }
                                        )
                                    )
                            )
                    }
                }
            }
        case .assistant:
            let streaming = running && isLast
            let showExpandedProcess = processExpanded || (streaming && textSegments.isEmpty && item.text.isEmpty)
            VStack(alignment: .leading, spacing: 10) {
                if hasProcessSteps {
                    Button {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                            processExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .rotationEffect(.degrees(showExpandedProcess ? 90 : 0))
                            Text(workedForLabel)
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                            if streaming {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 5.5, height: 5.5)
                            }
                        }
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showExpandedProcess {
                        VStack(alignment: .leading, spacing: 6) {
                            if item.segments.isEmpty {
                                if !item.thinking.isEmpty {
                                    ThinkingView(item: item, working: streaming && item.text.isEmpty)
                                }
                                if !item.tools.isEmpty || !item.changes.isEmpty {
                                    ToolChipsView(item: item, working: streaming, openDiff: openDiff)
                                }
                            } else {
                                ForEach(item.segments) { segment in
                                    switch segment {
                                    case let .thinking(_, text):
                                        ThinkingView(
                                            text: text,
                                            durationMs: item.durationMs,
                                            working: streaming && segment.id == item.segments.last?.id
                                        )
                                    case let .tools(_, tools):
                                        ToolChipsView(
                                            tools: tools,
                                            changes: [],
                                            working: streaming && segment.id == item.segments.last?.id,
                                            openDiff: openDiff
                                        )
                                    case .text:
                                        EmptyView()
                                    }
                                }
                                if !item.changes.isEmpty {
                                    ToolChipsView(
                                        tools: [],
                                        changes: item.changes,
                                        working: false,
                                        openDiff: openDiff
                                    )
                                }
                            }
                        }
                        .padding(.leading, 4)
                    }
                }

                ForEach(Array(textSegments.enumerated()), id: \.element.id) { idx, seg in
                    let isLastText = idx == textSegments.count - 1
                    StreamingMessageText(
                        text: seg.text,
                        streaming: streaming && isLastText,
                        showCopyButton: isLastText,
                        copyPayload: item.text
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// SwiftUI port of VibeX desktop's `PermissionRequestCard.tsx`:
/// displays the permission category badge, resolved heading & subtitle, structured tool-call preview
/// (expandable diffs, shell command, file paths), and progressive scope actions (`拒绝` + `[ 允许 | ▾ ]`).
private struct PermissionBanner: View {
    let prompt: PermissionPrompt
    let busy: Bool
    let respond: (PermissionOption?, Bool) -> Void

    @State private var expandedDiffIDs: Set<String> = []
    @AppStorage("vibex.security.confirmHighRiskApproval") private var confirmHighRiskApproval = true
    @State private var pendingHighRiskConfirm: (option: PermissionOption, persist: Bool)?

    var body: some View {
        let primaryAllow = prompt.resolveAllowOption(for: .once)
        let rejectOption = prompt.rejectOption

        VStack(alignment: .leading, spacing: 10) {
            // 1. Category type row (`permissionTypeFor`)
            HStack(spacing: 6) {
                Image(systemName: prompt.category.systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(prompt.category.label)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.secondary)

            // 2. Heading (`detail.heading ?? t('permissionRequestCard.title')`)
            Text(prompt.displayHeading)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)

            // 3. Preview block (`permission-request-preview`)
            if prompt.displaySubtitle != nil
                || !prompt.diffs.isEmpty
                || !prompt.textBlocks.isEmpty
                || prompt.command != nil
                || !prompt.locations.isEmpty
            {
                VStack(alignment: .leading, spacing: 6) {
                    if let subtitle = prompt.displaySubtitle {
                        Text(subtitle)
                            .font(.system(size: 13.5))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(prompt.diffs) { diff in
                        diffPreviewRow(diff)
                    }

                    ForEach(Array(prompt.textBlocks.enumerated()), id: \.offset) { _, blockText in
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(blockText)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(.tertiarySystemGroupedBackground))
                        )
                    }

                    if let command = prompt.command, !command.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(command)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color(.tertiarySystemGroupedBackground))
                        )
                    }

                    if !prompt.locations.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(prompt.locations, id: \.self) { path in
                                Text(path)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }

            // 4. Progressive Action Footer (`拒绝` + split `[ 允许 | ▾ ]`)
            HStack(spacing: 8) {
                Spacer(minLength: 0)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    respond(rejectOption, false)
                } label: {
                    Text("拒绝")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 13)
                        .frame(height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(.tertiarySystemGroupedBackground))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7)
                        )
                }
                .buttonStyle(.plain)
                .disabled(busy)

                if let primaryAllow {
                    HStack(spacing: 0) {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            if confirmHighRiskApproval {
                                pendingHighRiskConfirm = (primaryAllow, false)
                            } else {
                                respond(primaryAllow, false)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                if busy {
                                    ProgressView().controlSize(.mini).tint(Color(.systemBackground))
                                }
                                Text("允许")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(Color(.systemBackground))
                            .padding(.leading, 13)
                            .padding(.trailing, 10)
                            .frame(height: 30)
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)

                        Rectangle()
                            .fill(Color(.systemBackground).opacity(0.22))
                            .frame(width: 0.8, height: 18)

                        Menu {
                            ForEach(PermissionAllowScope.allCases, id: \.rawValue) { scope in
                                if let opt = prompt.resolveAllowOption(for: scope) {
                                    Button {
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                        if confirmHighRiskApproval {
                                            pendingHighRiskConfirm = (opt, scope != .once)
                                        } else {
                                            respond(opt, scope != .once)
                                        }
                                    } label: {
                                        Text(scope.label)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(Color(.systemBackground))
                                .frame(width: 28, height: 30)
                                .contentShape(Rectangle())
                        }
                        .disabled(busy)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary)
                    )
                } else {
                    ForEach(prompt.options) { option in
                        Button {
                            respond(option, false)
                        } label: {
                            Text(option.label)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color(.systemBackground))
                                .padding(.horizontal, 12)
                                .frame(height: 30)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.primary)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.05), radius: 8, y: 2)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .confirmationDialog(
            "确认允许执行此操作？",
            isPresented: Binding(
                get: { pendingHighRiskConfirm != nil },
                set: { if !$0 { pendingHighRiskConfirm = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pending = pendingHighRiskConfirm {
                Button("确认\(pending.option.label)", role: .destructive) {
                    pendingHighRiskConfirm = nil
                    respond(pending.option, pending.persist)
                }
            }
            Button("取消", role: .cancel) {
                pendingHighRiskConfirm = nil
            }
        } message: {
            Text(prompt.command ?? prompt.displayHeading)
        }
    }

    private func diffPreviewRow(_ diff: PermissionDiffPreview) -> some View {
        let isOpen = expandedDiffIDs.contains(diff.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                    if isOpen {
                        expandedDiffIDs.remove(diff.id)
                    } else {
                        expandedDiffIDs.insert(diff.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                    Text(diff.path)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(diff.isNewFile ? "新文件" : "已修改")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    if !diff.isNewFile {
                        diffPane(label: "修改前", text: diff.oldText, isAddition: false)
                    }
                    diffPane(label: diff.isNewFile ? "文件内容" : "修改后", text: diff.newText, isAddition: true)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(.tertiarySystemGroupedBackground))
        )
    }

    private func diffPane(label: String, text: String, isAddition: Bool) -> some View {
        let tint: Color = isAddition ? .green : .red
        return VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .frame(maxHeight: 140, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(tint.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(tint.opacity(0.28), lineWidth: 0.6)
            )
        }
    }
}

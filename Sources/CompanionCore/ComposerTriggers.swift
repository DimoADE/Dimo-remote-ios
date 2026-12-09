import Foundation

/// Active composer trigger character matching desktop ADR-0065 (`/` slash commands, `@` references, `$` skills, `&` agent delegation).
public enum ComposerTriggerKind: Character, CaseIterable, Equatable, Sendable {
    case slash = "/"
    case at = "@"
    case dollar = "$"
    case agent = "&"
}

/// Tabs inside the `@` reference panel on mobile.
public enum ComposerAtTab: String, CaseIterable, Identifiable, Equatable, Sendable {
    case files
    case projects
    case conversations

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .files: return "文件"
        case .projects: return "项目"
        case .conversations: return "会话"
        }
    }
}

public struct ComposerTriggerQuery: Equatable, Sendable {
    public let kind: ComposerTriggerKind
    public let query: String
    public let tokenStart: String.Index

    public init(kind: ComposerTriggerKind, query: String, tokenStart: String.Index) {
        self.kind = kind
        self.query = query
        self.tokenStart = tokenStart
    }
}

public struct ComposerSlashCommand: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let value: String
    public let description: String
    public let sourceKind: String

    public init(
        id: String,
        name: String,
        value: String,
        description: String = "",
        sourceKind: String = "agent"
    ) {
        self.id = id
        self.name = name
        self.value = value
        self.description = description
        self.sourceKind = sourceKind
    }

    public var badge: String? {
        switch sourceKind.lowercased() {
        case "skill": return "Skill"
        case "plugin": return "Plugin"
        case "agent", "native", "acp": return "Agent"
        default: return nil
        }
    }
}

public struct ComposerSuggestionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let badge: String?
    public let iconName: String
    public let insertText: String

    public init(
        id: String,
        title: String,
        subtitle: String = "",
        badge: String? = nil,
        iconName: String = "command",
        insertText: String
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.iconName = iconName
        self.insertText = insertText
    }
}

public enum ComposerTriggerParser {
    /// Finds an active `/query`, `@query`, or `&query` token at the end of `text`.
    /// Scans back to the start of the current whitespace-delimited token so paths like `@src/App`
    /// resolve as `@` with query `"src/App"` rather than stopping at the inner `/`.
    public static func activeQuery(in text: String) -> ComposerTriggerQuery? {
        guard !text.isEmpty, text.last?.isWhitespace == false else { return nil }
        var tokenStart = text.endIndex
        while tokenStart > text.startIndex {
            let prev = text.index(before: tokenStart)
            if text[prev].isWhitespace {
                break
            }
            tokenStart = prev
        }
        guard let kind = ComposerTriggerKind(rawValue: text[tokenStart]) else {
            return nil
        }
        let queryStart = text.index(after: tokenStart)
        let query = String(text[queryStart..<text.endIndex])
        return ComposerTriggerQuery(kind: kind, query: query, tokenStart: tokenStart)
    }

    /// Replaces the active trigger token with the chosen suggestion's `insertText` plus a trailing space.
    public static func apply(
        _ suggestion: ComposerSuggestionItem,
        to text: String,
        query: ComposerTriggerQuery
    ) -> String {
        let prefix = String(text[..<query.tokenStart])
        return prefix + suggestion.insertText + " "
    }

    /// Formats a workspace file reference matching ADR-0065: `[@:name](relative/path)`.
    public static func formatFileReference(name: String, path: String) -> String {
        let cleanName = name.isEmpty ? (path as NSString).lastPathComponent : name
        return "[@:\(escapePart(cleanName, closer: "]"))](\(escapePart(path, closer: ")")))"
    }

    /// Formats a project reference matching ADR-0065: `[name](dimo://project/<uuid>)`.
    public static func formatProjectReference(id: String, name: String) -> String {
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = display.isEmpty ? id : display
        return "[\(escapePart(label, closer: "]"))](dimo://project/\(id))"
    }

    /// Formats a conversation reference matching ADR-0065: `[title](dimo://conversation/<uuid>)`.
    public static func formatConversationReference(id: String, title: String) -> String {
        let display = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = display.isEmpty ? "会话" : display
        return "[\(escapePart(label, closer: "]"))](dimo://conversation/\(id))"
    }

    /// Formats an `&Agent` delegation mention matching ADR-0031 / ADR-0065: `[&Name](dimo://agent/<id>)`.
    public static func formatAgentMention(id: String, name: String) -> String {
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = display.isEmpty ? id : display
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return "[&\(escapePart(label, closer: "]"))](dimo://agent/\(encoded))"
    }

    public static func filterSlashCommands(
        _ commands: [ComposerSlashCommand],
        query: String,
        limit: Int = 40
    ) -> [ComposerSuggestionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [ComposerSlashCommand]
        if needle.isEmpty {
            filtered = commands
        } else {
            filtered = commands.filter {
                $0.name.lowercased().contains(needle)
                    || $0.description.lowercased().contains(needle)
                    || $0.value.lowercased().contains(needle)
            }
        }
        return filtered.prefix(limit).map { cmd in
            ComposerSuggestionItem(
                id: "slash:\(cmd.id)",
                title: "/\(cmd.name)",
                subtitle: cmd.description,
                badge: cmd.badge,
                iconName: cmd.sourceKind.lowercased() == "skill" ? "sparkles" : "terminal",
                insertText: cmd.value
            )
        }
    }

    public static func filterFiles(
        _ entries: [WorkspaceEntry],
        query: String,
        limit: Int = 40
    ) -> [ComposerSuggestionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = entries.filter { entry in
            guard !needle.isEmpty else { return true }
            return entry.name.lowercased().contains(needle)
                || entry.path.lowercased().contains(needle)
        }
        return filtered.prefix(limit).map { entry in
            ComposerSuggestionItem(
                id: "file:\(entry.path)",
                title: entry.name,
                subtitle: entry.path,
                badge: entry.directory ? "目录" : nil,
                iconName: entry.directory ? "folder" : "doc.text",
                insertText: formatFileReference(name: entry.name, path: entry.path)
            )
        }
    }

    public static func filterProjects(
        _ projects: [ProjectSummary],
        query: String,
        limit: Int = 30
    ) -> [ComposerSuggestionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = projects.filter { proj in
            guard !needle.isEmpty else { return true }
            return proj.name.lowercased().contains(needle)
        }
        return filtered.prefix(limit).map { proj in
            ComposerSuggestionItem(
                id: "project:\(proj.id)",
                title: proj.name,
                subtitle: "项目",
                badge: nil,
                iconName: "folder.badge.gearshape",
                insertText: formatProjectReference(id: proj.id, name: proj.name)
            )
        }
    }

    public static func filterConversations(
        _ conversations: [ConversationListItem],
        query: String,
        excludingID: String? = nil,
        limit: Int = 30
    ) -> [ComposerSuggestionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = conversations.filter { conv in
            if let excludingID, conv.id == excludingID { return false }
            guard !needle.isEmpty else { return true }
            let title = (conv.title ?? "").lowercased()
            return title.contains(needle)
                || (conv.agent_id?.lowercased().contains(needle) ?? false)
        }
        return filtered.prefix(limit).map { conv in
            let title = (conv.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "未命名会话"
            return ComposerSuggestionItem(
                id: "conv:\(conv.id)",
                title: title,
                subtitle: conv.agent_id ?? "",
                badge: nil,
                iconName: "bubble.left.and.bubble.right",
                insertText: formatConversationReference(id: conv.id, title: title)
            )
        }
    }

    public static let builtInDollarCommands: [(name: String, description: String)] = [
        ("plan", "Start the planning workflow"),
        ("tdd", "Run a test-first workflow"),
        ("code-review", "Request a code review workflow"),
        ("security-review", "Request a security review workflow"),
        ("analyze", "Run root-cause analysis"),
        ("fix-build", "Fix build or type errors"),
        ("autopilot", "Run autonomous implementation workflow"),
        ("deep-interview", "Run the requirements interview workflow"),
        ("ralplan", "Run consensus planning"),
        ("ralph", "Run the completion loop workflow"),
        ("ultrawork", "Run high-throughput parallel workflow"),
        ("ultraqa", "Run persistent verification workflow"),
        ("team", "Run coordinated team workflow"),
        ("swarm", "Alias for coordinated team workflow"),
        ("ecomode", "Run cost-aware workflow mode"),
        ("cancel", "Cancel an active workflow mode"),
        ("trace", "Show orchestration trace state"),
        ("note", "Save a durable session note"),
        ("help", "Show oh-my-codex help"),
        ("doctor", "Diagnose oh-my-codex installation issues"),
        ("hud", "Show or configure the OMX HUD"),
        ("imagegen", "Generate or edit raster images with Codex image tooling"),
        ("shadcn", "Work with shadcn/ui components"),
        ("browser-use", "Use the in-app browser workflow"),
        ("openai-docs", "Look up official OpenAI docs"),
        ("skill", "Manage local Codex skills"),
        ("skill-installer", "Install Codex skills"),
        ("skill-creator", "Create or improve a Codex skill"),
        ("plugin-creator", "Create a local Codex plugin"),
        ("ask-claude", "Ask Claude through the local CLI"),
        ("ask-gemini", "Ask Gemini through the local CLI"),
        ("ai-slop-cleaner", "Run cleanup and refactor workflow"),
        ("web-clone", "Start the web clone workflow"),
        ("visual-verdict", "Run structured visual QA"),
        ("configure-notifications", "Configure notifications"),
    ]

    public static func filterDollarCommands(
        installedSkills: [ComposerSlashCommand],
        query: String,
        limit: Int = 40
    ) -> [ComposerSuggestionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen = Set<String>()
        var combined: [(name: String, description: String, isSkill: Bool)] = []

        for cmd in installedSkills where cmd.sourceKind.lowercased() == "skill" {
            let clean = cmd.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            combined.append((clean, cmd.description, true))
        }
        for builtIn in builtInDollarCommands {
            guard seen.insert(builtIn.name.lowercased()).inserted else { continue }
            combined.append((builtIn.name, builtIn.description, false))
        }

        let filtered = combined.filter { entry in
            guard !needle.isEmpty else { return true }
            return entry.name.lowercased().contains(needle)
                || entry.description.lowercased().contains(needle)
        }
        return filtered.prefix(limit).map { entry in
            ComposerSuggestionItem(
                id: "dollar:\(entry.name)",
                title: "$\(entry.name)",
                subtitle: entry.description,
                badge: entry.isSkill ? "Skill" : "内置",
                iconName: "sparkles",
                insertText: "$\(entry.name)"
            )
        }
    }

    public static func filterAgents(
        _ agents: [CatalogAgent],
        query: String,
        limit: Int = 30
    ) -> [ComposerSuggestionItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = agents.filter { agent in
            guard agent.usable else { return false }
            guard !needle.isEmpty else { return true }
            return agent.displayName.lowercased().contains(needle)
                || agent.id.lowercased().contains(needle)
        }
        return filtered.prefix(limit).map { agent in
            ComposerSuggestionItem(
                id: "agent:\(agent.id)",
                title: "&\(agent.displayName)",
                subtitle: agent.id,
                badge: "委派",
                iconName: "person.2",
                insertText: formatAgentMention(id: agent.id, name: agent.displayName)
            )
        }
    }

    private static func escapePart(_ value: String, closer: Character) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            if ch == "\\" || ch == closer {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }
}

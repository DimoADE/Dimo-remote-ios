import Foundation
import Testing
@testable import CompanionCore

@Test func composerTriggerDetectsSlashAtAndAgentTokens() {
    let slash = ComposerTriggerParser.activeQuery(in: "/comp")
    #expect(slash?.kind == .slash)
    #expect(slash?.query == "comp")

    let atAfterSpace = ComposerTriggerParser.activeQuery(in: "检查 @src/App")
    #expect(atAfterSpace?.kind == .at)
    #expect(atAfterSpace?.query == "src/App")

    let agent = ComposerTriggerParser.activeQuery(in: "让 &cod")
    #expect(agent?.kind == .agent)
    #expect(agent?.query == "cod")

    let dollar = ComposerTriggerParser.activeQuery(in: "执行 $td")
    #expect(dollar?.kind == .dollar)
    #expect(dollar?.query == "td")

    let dollarMatches = ComposerTriggerParser.filterDollarCommands(
        installedSkills: [
            ComposerSlashCommand(id: "skill:custom:my-skill", name: "my-skill", value: "/my-skill", description: "Custom", sourceKind: "skill")
        ],
        query: "my"
    )
    #expect(dollarMatches.first?.title == "$my-skill")
    #expect(dollarMatches.first?.insertText == "$my-skill")
    #expect(ComposerTriggerParser.filterDollarCommands(installedSkills: [], query: "tdd").first?.insertText == "$tdd")

    // Mid-word symbols (like emails or URLs) must NOT trigger.
    #expect(ComposerTriggerParser.activeQuery(in: "user@example.com") == nil)
    #expect(ComposerTriggerParser.activeQuery(in: "https://dimo-ai.com") == nil)
    #expect(ComposerTriggerParser.activeQuery(in: "/compact ") == nil)
}

@Test func composerTriggerAppliesSuggestionsInDesktopFormat() throws {
    let query = try #require(ComposerTriggerParser.activeQuery(in: "看看 @main"))
    let fileItem = ComposerSuggestionItem(
        id: "file:src/main.rs",
        title: "main.rs",
        insertText: ComposerTriggerParser.formatFileReference(name: "main.rs", path: "src/main.rs")
    )
    #expect(ComposerTriggerParser.apply(fileItem, to: "看看 @main", query: query) == "看看 [@:main.rs](src/main.rs) ")

    #expect(
        ComposerTriggerParser.formatProjectReference(id: "proj-1", name: "Dimo")
            == "[Dimo](dimo://project/proj-1)"
    )
    #expect(
        ComposerTriggerParser.formatConversationReference(id: "conv-1", title: "修复配对")
            == "[修复配对](dimo://conversation/conv-1)"
    )
    #expect(
        ComposerTriggerParser.formatAgentMention(id: "codex", name: "Codex")
            == "[&Codex](dimo://agent/codex)"
    )
}

@Test func toolInputHandlesNullAndBoolFieldsWithoutCrashing() throws {
    let raw = #"{"command":"cargo test","cwd":null,"background":true,"tags":["unit"]}"#
    let input = ToolInput(raw)
    #expect(input.target == "cargo test")
    #expect(input.detail.contains("background: true"))
    #expect(!input.detail.contains(where: { $0.hasPrefix("cwd:") }))
}

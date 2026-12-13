import CoreGraphics
import SwiftUI
import Testing
@testable import DirectiveKit

@MainActor
@Suite("DirectiveKnowledge & Compact Mark")
struct DirectiveKnowledgeTests {
    @Test func interrogativeDetectionHandlesQuestionsWithoutFalsePositives() {
        #expect(DirectiveKnowledgeCatalog.isQuestionUtterance("What does social support mean"))
        #expect(DirectiveKnowledgeCatalog.isQuestionUtterance("What is Stage + Close-Up?"))
        #expect(DirectiveKnowledgeCatalog.isQuestionUtterance("How does Neutralize Color work"))
        #expect(DirectiveKnowledgeCatalog.isQuestionUtterance("Explain smoothing"))
        #expect(!DirectiveKnowledgeCatalog.isQuestionUtterance("Open framing, then open look"))
        #expect(!DirectiveKnowledgeCatalog.isQuestionUtterance("Export the clip"))
    }

    @Test func questionMatchesFeatureAndResolvesASRVariantWithoutMutatingState() async {
        let engine = DirectiveEngine(aliasPersistenceKey: nil)
        engine.commandJourneyEnabled = true

        var exportedCount = 0
        var neutralizeToggledCount = 0
        engine.registry.register(.init(id: "app.export", title: "Export", synonyms: ["export fcpxml"])) { _ in
            exportedCount += 1
            return DirectiveActionOutcome(spokenSummary: "Exported")
        }
        engine.registry.register(.init(id: "app.neutralize", title: "Neutralize Color", parameter: .toggle)) { _ in
            neutralizeToggledCount += 1
            return DirectiveActionOutcome(spokenSummary: "Toggled")
        }

        engine.knowledge.register(DirectiveTopicDescriptor(
            id: "audio.social_ready",
            title: "Social-Ready",
            category: "Sound",
            aliases: ["social support", "social audio", "social loudness", "sound rescue"],
            explanation: "Balances loudness to -14 LUFS without pumping dance percussion and fixes one-ear or out-of-phase mic feeds.",
            relatedActionID: "app.neutralize"
        ))

        let results = await engine.process(utterance: "What does social support mean")
        #expect(results.count == 1)
        #expect(results[0].status == .executed)
        #expect(results[0].command.actionID == DirectiveKnowledgeCatalog.explainActionID)
        #expect(engine.lastKnowledgeAnswer?.title == "Social-Ready")
        #expect(results[0].spokenSummary.contains("-14 LUFS"))

        // Asking about mutating commands must NEVER execute them.
        let safeResults = await engine.process(utterance: "What does export fcpxml mean?")
        #expect(safeResults.count == 1)
        #expect(safeResults[0].command.actionID == DirectiveKnowledgeCatalog.explainActionID)
        let safeToggle = await engine.process(utterance: "What does neutralize color do")
        #expect(safeToggle.count == 1)
        #expect(safeToggle[0].command.actionID == DirectiveKnowledgeCatalog.explainActionID)
        #expect(exportedCount == 0)
        #expect(neutralizeToggledCount == 0)
    }

    @Test func compactMarkScalesProportionallyWithoutBreakingRestingBounds() {
        let spring = DirectiveMarkHeight.tall.spring
        let basePaths = spring.parts(sizes: DirectiveMarkSpring.atRest)
        let baseBounds = basePaths.reduce(into: Path()) { $0.addPath($1) }.boundingRect

        let scale = 0.82
        let scaled = basePaths.reduce(into: Path()) { $0.addPath($1) }
            .applying(CGAffineTransform(translationX: 12, y: 12)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -12, y: -12))
            .boundingRect

        #expect(abs(scaled.width - baseBounds.width * scale) < 0.01)
        #expect(abs(scaled.height - baseBounds.height * scale) < 0.01)
    }
}

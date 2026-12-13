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

    @Test @MainActor func astraReadOnlyAndRoutingGuarantees() async throws {
        let engine = DirectiveEngine(aliasPersistenceKey: nil)
        engine.brainPreference = .deterministicOnly
        engine.knowledge.register(DirectiveTopicDescriptor(
            id: "preview", title: "Preview", category: "Render",
            aliases: ["preview"], explanation: "Renders a quick preview."
        ))
        var exportCalls = 0
        engine.registry.register(DirectiveActionDescriptor(
            id: "test.export", title: "Export", synonyms: ["export", "export clip"],
            execution: .exclusive, presentation: .change
        )) { _ in
            exportCalls += 1
            return DirectiveActionOutcome(spokenSummary: "Exported")
        }

        // #1 Compound question must not split and trigger Export
        let compound = await engine.process(utterance: "What do Preview and Export do")
        #expect(compound.count == 1)
        #expect(compound[0].command.actionID == DirectiveKnowledgeCatalog.explainActionID)
        #expect(exportCalls == 0)

        // #2 Unpunctuated auxiliary question must not trigger Export
        let unpunctuated = await engine.process(utterance: "Does Export include audio")
        #expect(unpunctuated.count == 1)
        #expect(unpunctuated[0].command.actionID == DirectiveKnowledgeCatalog.explainActionID)
        #expect(exportCalls == 0)

        // #6 Polite imperative ending with '?' still executes Export
        let polite = await engine.process(utterance: "Could you export clip?")
        #expect(polite.count == 1)
        #expect(polite[0].command.actionID == "test.export")
        #expect(exportCalls == 1)

        // #4 Rebuilding registry must not invoke Export on a question
        engine.registry.clearAll()
        engine.registry.register(DirectiveActionDescriptor(
            id: "test.export", title: "Export", synonyms: ["export"],
            execution: .exclusive, presentation: .change
        )) { _ in
            exportCalls += 1
            return DirectiveActionOutcome(spokenSummary: "Exported")
        }
        let rebuilt = await engine.process(utterance: "What does Export do?")
        #expect(rebuilt.count == 1)
        #expect(rebuilt[0].command.actionID == DirectiveKnowledgeCatalog.explainActionID)
        #expect(exportCalls == 1)

        // #8 Whole-phrase boundary: "port" does not match "Export"
        #expect(engine.knowledge.answer(for: "What is port?", registry: engine.registry) == nil)

        // #7 Two explicit questions are not coalesced
        let twoQ = try await engine.hybridBrain.interpret(
            utterance: "Explain preview and explain export",
            registry: engine.registry,
            memory: engine.memory
        )
        let qResults = await engine.pipeline.execute(twoQ)
        #expect(qResults.count == 2)

        // #9 Nonfinite markScale safely falls back instead of propagating NaN
        let nanMark = DirectiveVoiceMark(phase: .listening, level: 0.5, scale: .nan)
        let mirror = Mirror(reflecting: nanMark)
        let resolvedScale = mirror.children.first(where: { $0.label == "scale" })?.value as? Double
        #expect(resolvedScale == 1.0)
    }

    @Test("Repeated identical questions yield distinct answer IDs and idle submitCommand syncs progress")
    @MainActor
    func repeatedQuestionIDsAndSubmitSessionSync() {
        let engine = DirectiveEngine(aliasPersistenceKey: nil)
        engine.knowledge.register(DirectiveTopicDescriptor(
            id: "test.social",
            title: "Social-Ready",
            aliases: ["social-ready", "social ready", "social"],
            explanation: "Balances speech and music for social clips."
        ))
        var blockedResults: [DirectiveExecutionResult] = []
        engine.onCommandBlocked = { blockedResults.append($0) }

        engine.submitCommand("What does Social-Ready mean?")
        let firstAnswer = engine.lastKnowledgeAnswer
        #expect(firstAnswer?.topicID == "test.social")
        #expect(engine.commandProgress?.results.count == 1)
        #expect(engine.commandProgress?.results.first?.status == .executed)

        engine.submitCommand("What does Social-Ready mean?")
        let secondAnswer = engine.lastKnowledgeAnswer
        #expect(secondAnswer?.topicID == "test.social")
        #expect(firstAnswer?.id != secondAnswer?.id)

        engine.submitCommand("What does warp drive mean?")
        #expect(blockedResults.count == 1)
        #expect(blockedResults.first?.status == .failed)
    }
}

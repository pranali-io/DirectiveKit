import Testing
@testable import DirectiveKit
#if canImport(Speech) && canImport(AVFoundation)
import Speech

@MainActor
@Test func speechHintsAreBoundedOrderedAndExcludedFromBriefDictation() {
    let input = DirectiveSpeechInput()
    input.commandContextualStrings = ["  ISO  ", "iso", "", " ", String(repeating: "x", count: 65), "Focus peaking"]
    input.commandContextualStrings += (1...120).map { "Preset \($0)" }
    let request = input.makeRecognitionRequest(commandCapture: true)
    #expect(request.contextualStrings.count == 100)
    #expect(request.contextualStrings.prefix(3) == ["ISO", "Focus peaking", "Preset 1"])
    #expect(request.contextualStrings.last == "Preset 98")
    #expect(input.makeRecognitionRequest(commandCapture: false).contextualStrings == request.contextualStrings)
    input.listeningMode = .briefDictation
    #expect(input.makeRecognitionRequest(commandCapture: false).contextualStrings.isEmpty)
}
#endif

@Test func speechUsesAShortPauseForOneClauseAndLongerForAChain() {
    var endpoint = DirectiveSpeechEndpoint()
    endpoint.heardTranscript("Open Atlas", at: .zero)
    #expect(endpoint.decision(at: .milliseconds(1_799)) == .wait)
    #expect(endpoint.decision(at: .milliseconds(1_800)) == .finalize)

    endpoint.heardTranscript("Open Atlas then set the value to twenty", at: .seconds(2))
    endpoint.heardAudio(level: 0.7, at: .seconds(3))
    #expect(endpoint.decision(at: .milliseconds(5_399)) == .wait)
    #expect(endpoint.decision(at: .milliseconds(5_400)) == .finalize)
}

@Test func incompleteAndEmptyTakesNeverAutoSubmit() {
    var endpoint = DirectiveSpeechEndpoint()
    #expect(endpoint.decision(at: .seconds(6)) == .review)
    endpoint.heardTranscript("Open Atlas then", at: .seconds(1))
    #expect(endpoint.decision(at: .milliseconds(4_599)) == .wait)
    #expect(endpoint.decision(at: .milliseconds(4_600)) == .review)
    #expect(endpoint.decision(at: .seconds(50)) == .review)
}

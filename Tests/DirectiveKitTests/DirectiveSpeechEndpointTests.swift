import Testing
@testable import DirectiveKit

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

@Test func wakePhraseMustBeginTheTakeAndIsRemovedFromTheCommand() {
    #expect(DirectiveSpeechEndpoint.commandAfterWakePhrase("Hey, Directive, open Atlas") == "open Atlas")
    #expect(DirectiveSpeechEndpoint.commandAfterWakePhrase("Hey Directive.") == "")
    #expect(DirectiveSpeechEndpoint.commandAfterWakePhrase("I said hey Directive, open Atlas") == nil)
    #expect(DirectiveSpeechEndpoint.commandAfterWakePhrase("Hey directives, open Atlas") == nil)
}

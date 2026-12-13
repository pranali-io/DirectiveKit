import SwiftUI
import Testing
@testable import DirectiveKit

struct DirectiveVoiceMarkTests {
    @Test(arguments: zip(DirectiveMarkHeight.allCases, [14.69, 16.17, 17.63]))
    func atRestEveryHeightIsCentredAndTheSameWidth(height: DirectiveMarkHeight, expected: Double) {
        let parts = height.spring.parts(sizes: DirectiveMarkSpring.atRest).map(\.boundingRect)
        let whole = parts.dropFirst().reduce(parts[0]) { $0.union($1) }
        #expect(parts.count == 7)
        #expect(abs(whole.width - 22) < 0.1)
        #expect(abs(whole.height - expected) < 0.05)
        #expect(parts.allSatisfy { abs($0.midY - 12) < 0.05 })
    }

    @Test(arguments: DirectiveMarkHeight.allCases)
    func ringsOpenAndCloseWithoutLeavingTheSlotOrMovingTheTip(height: DirectiveMarkHeight) {
        let rest = height.spring.parts(sizes: DirectiveMarkSpring.atRest).map(\.boundingRect)
        for size in [0.37, 1.15] {
            for ring in 0..<6 {
                var sizes = DirectiveMarkSpring.atRest
                sizes[ring] = size
                let parts = height.spring.parts(sizes: sizes).map(\.boundingRect)
                #expect(parts[0] == rest[0])
                #expect((parts[ring + 1].height < rest[ring + 1].height) == (size < 1))
                #expect(parts[ring + 1].height <= 21)
                #expect(abs(parts[ring + 1].midY - 12) < 0.05)
            }
        }
    }

    @MainActor @Test func aVoiceReachesTheFirstRingBeforeTheLast() {
        let trail = DirectiveVoiceTrail()
        trail.start(at: 0)
        trail.hear(0, at: 0.94)
        trail.hear(0.5, at: 1)
        let early = trail.sizes(at: 1.07)
        #expect(early[0] > 1)
        #expect(early[5] < 0.5)
        #expect(trail.sizes(at: 1.4)[5] > 1)
    }

    @MainActor @Test func aLongTakeKeepsFollowingTheVoice() {
        let trail = DirectiveVoiceTrail()
        trail.start(at: 0)
        for step in 1...200 { trail.hear(step > 190 ? 0.5 : 0, at: Double(step) * 0.06) }
        #expect(trail.sizes(at: 11).allSatisfy { $0 < 0.5 })
        #expect(trail.sizes(at: 12.4).allSatisfy { $0 > 1 })
    }

    @MainActor @Test func listeningStartsAndEndsAtTheRestingMark() {
        let trail = DirectiveVoiceTrail()
        trail.start(at: 10)
        #expect(trail.sizes(at: 10) == DirectiveMarkSpring.atRest)
        #expect(trail.sizes(at: 11).allSatisfy { (0.36...0.48).contains($0) })
        trail.stop(at: 11)
        #expect(trail.sizes(at: 11 + DirectiveVoiceTrail.settle) == DirectiveMarkSpring.atRest)
    }
}

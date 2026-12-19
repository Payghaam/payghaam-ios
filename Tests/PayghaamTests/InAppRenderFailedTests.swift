import XCTest
@testable import Payghaam

// A web view that never became ready used to spend the message's session cap
// and a lifetime impression, so on a slow device the user lost the message
// without ever seeing it.
final class InAppRenderFailedTests: XCTestCase {
    private let clock = 1_000_000.0

    private func msg(_ id: String, _ trigger: InAppTrigger = InAppTrigger(type: "app_open", seconds: nil, name: nil, conditions: [], pattern: nil)) -> InAppEngineMessage {
        InAppEngineMessage(id: id, kind: "HTML", triggers: [trigger], screens: [], priority: 0,
                           frequency: InAppFrequency(maxImpressions: 3, maxPerSession: 1, minIntervalSeconds: nil), endsAt: nil)
    }

    func testAFailedRenderGivesTheImpressionBack() {
        let engine = InAppEngine(now: { self.clock })
        engine.sync([msg("a")])
        engine.startSession()
        XCTAssertEqual(engine.displayed, "a")
        engine.renderFailed()
        XCTAssertNil(engine.displayed)
        XCTAssertNil(engine.historyFor("a"))
        engine.startSession()
        XCTAssertEqual(engine.displayed, "a")
        XCTAssertEqual(engine.historyFor("a")?.impressions, 1)
    }

    func testEarlierHistoryIsRestoredNotCleared() {
        let engine = InAppEngine(now: { self.clock })
        engine.restoreHistory(["a": InAppHistoryEntry(impressions: 2, lastShownAt: 5)])
        engine.sync([msg("a")])
        engine.startSession()
        engine.renderFailed()
        XCTAssertEqual(engine.historyFor("a")?.impressions, 2)
        XCTAssertEqual(engine.historyFor("a")?.lastShownAt, 5)
    }

    func testTheNextQueuedMessageShowsButTheFailedOneDoesNotRetryAtOnce() {
        let engine = InAppEngine(now: { self.clock })
        engine.sync([msg("a"), msg("b", InAppTrigger(type: "event", seconds: nil, name: "go", conditions: [], pattern: nil))])
        engine.startSession()
        engine.logEvent("go")
        XCTAssertEqual(engine.displayed, "a")
        engine.renderFailed()
        XCTAssertEqual(engine.displayed, "b")
    }

    func testAfterADismissalThereIsNothingToUndo() {
        let engine = InAppEngine(now: { self.clock })
        engine.sync([msg("a")])
        engine.startSession()
        engine.dismiss()
        engine.renderFailed()
        XCTAssertEqual(engine.historyFor("a")?.impressions, 1)
    }
}

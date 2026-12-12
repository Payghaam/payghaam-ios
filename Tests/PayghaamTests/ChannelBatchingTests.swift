import XCTest
@testable import Payghaam

/// Batching, unchanged-value skipping and queue supersession for channel
/// registrations. No network: the batcher gets a fake transport, the registry a
/// fake clock and a throwaway defaults suite.
@MainActor
final class IdentifyBatcherTests: XCTestCase {
    private let alice = IdentifyBatch.Identity(externalId: "alice", anonymousId: "anon-1", language: nil)
    private let anon = IdentifyBatch.Identity(externalId: nil, anonymousId: "anon-2", language: nil)

    private final class Recorder {
        var batches: [IdentifyBatch] = []
        var outcome: Result<SendOutcome, Error> = .success(.sent)
    }

    private func makeBatcher(_ recorder: Recorder, windowNanos: UInt64 = 50_000_000) -> IdentifyBatcher {
        IdentifyBatcher(windowNanos: windowNanos) { batch in
            recorder.batches.append(batch)
            return try recorder.outcome.get()
        }
    }

    private func types(_ batch: IdentifyBatch) -> [String] {
        batch.subscriptions.compactMap { $0["type"] as? String }
    }

    func testEmailSmsAndPushInOneWindowAreOneRequest() async throws {
        let recorder = Recorder()
        let batcher = makeBatcher(recorder)

        async let email = batcher.add(identity: alice, channel: ["type": "EMAIL", "token": "a@x.com"])
        async let sms = batcher.add(identity: alice, channel: ["type": "SMS", "token": "+15550001111"])
        async let push = batcher.add(identity: alice, channel: ["type": "IOS_PUSH", "token": "tok"])
        let outcomes = try await [email, sms, push]

        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertEqual(types(recorder.batches[0]), ["EMAIL", "IOS_PUSH", "SMS"])
        XCTAssertEqual(outcomes, [.sent, .sent, .sent])
    }

    func testLatestValueForATypeWins() async throws {
        let recorder = Recorder()
        let batcher = makeBatcher(recorder)

        // Staged in a definite order: `async let` children reach the main actor
        // in no guaranteed order, which made "latest" a coin flip.
        await batcher.stage(identity: alice, channel: ["type": "EMAIL", "token": "old@x.com"])
        try await batcher.add(identity: alice, channel: ["type": "EMAIL", "token": "new@x.com"])

        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertEqual(recorder.batches[0].subscriptions.count, 1)
        XCTAssertEqual(recorder.batches[0].subscriptions[0]["token"] as? String, "new@x.com")
    }

    func testSessionPingAndChannelShareARequestAndSessionStartSurvives() async throws {
        let recorder = Recorder()
        let batcher = makeBatcher(recorder)

        async let ping = batcher.add(identity: alice, deviceContext: ["sessionStart": true, "os": "iOS"])
        // A later non-session identify must not erase the counted session.
        async let other = batcher.add(identity: alice, deviceContext: ["language": "en"])
        async let push = batcher.add(identity: alice, channel: ["type": "IOS_PUSH", "token": "tok"])
        _ = try await [ping, other, push]

        XCTAssertEqual(recorder.batches.count, 1)
        let context = recorder.batches[0].deviceContext
        XCTAssertEqual(context["sessionStart"] as? Bool, true)
        XCTAssertEqual(context["os"] as? String, "iOS")
        XCTAssertEqual(context["language"] as? String, "en")
        XCTAssertEqual(types(recorder.batches[0]), ["IOS_PUSH"])
    }

    func testDifferentUserFlushesThePendingBatchFirst() async throws {
        let recorder = Recorder()
        let batcher = makeBatcher(recorder)

        await batcher.stage(identity: alice, channel: ["type": "EMAIL", "token": "alice@x.com"])
        try await batcher.add(identity: anon, channel: ["type": "EMAIL", "token": "anon@x.com"])

        XCTAssertEqual(recorder.batches.count, 2)
        XCTAssertEqual(recorder.batches[0].identity, alice)
        XCTAssertEqual(recorder.batches[0].subscriptions[0]["token"] as? String, "alice@x.com")
        XCTAssertEqual(recorder.batches[1].identity, anon)
        XCTAssertEqual(recorder.batches[1].subscriptions[0]["token"] as? String, "anon@x.com")
    }

    func testFailureReachesEveryCallerInTheBatch() async {
        let recorder = Recorder()
        recorder.outcome = .failure(PayghaamApiError(statusCode: 400, body: "bad"))
        let batcher = makeBatcher(recorder)

        async let email: SendOutcome = batcher.add(identity: alice, channel: ["type": "EMAIL", "token": "bad"])
        async let sms: SendOutcome = batcher.add(identity: alice, channel: ["type": "SMS", "token": "bad"])
        var failures = 0
        do { _ = try await email } catch { failures += 1 }
        do { _ = try await sms } catch { failures += 1 }

        XCTAssertEqual(failures, 2)
        XCTAssertEqual(recorder.batches.count, 1)
    }

    func testFlushSendsImmediatelyAndNothingPendingIsANoop() async throws {
        let recorder = Recorder()
        // A window long enough that only an explicit flush can send in time.
        let batcher = makeBatcher(recorder, windowNanos: 60_000_000_000)

        let empty = try await batcher.flush()
        XCTAssertNil(empty)

        await batcher.stage(identity: alice, deviceContext: ["sessionStart": true])
        let outcome = try await batcher.flush()
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertFalse(batcher.hasPending)
    }

    /// Regression: the window timer used to cancel itself on flush, and URLSession
    /// cancels requests made from a cancelled task — every batch failed with -999
    /// and went to the offline queue.
    func testWindowFlushDoesNotRunTheRequestInACancelledTask() async throws {
        var cancelledDuringSend: Bool?
        let batcher = IdentifyBatcher(windowNanos: 10_000_000) { _ in
            cancelledDuringSend = Task.isCancelled
            return .sent
        }
        try await batcher.add(identity: alice, channel: ["type": "EMAIL", "token": "a@x.com"])
        XCTAssertEqual(cancelledDuringSend, false)
    }

    func testWorkAfterAWindowStartsANewRequest() async throws {
        let recorder = Recorder()
        let batcher = makeBatcher(recorder)

        try await batcher.add(identity: alice, channel: ["type": "EMAIL", "token": "a@x.com"])
        try await batcher.add(identity: alice, channel: ["type": "SMS", "token": "+1555"])

        XCTAssertEqual(recorder.batches.count, 2)
    }
}

final class ChannelRegistryTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        suite = "payghaam.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeRegistry() -> ChannelRegistry {
        ChannelRegistry(defaults: defaults, refreshInterval: 24 * 3600, now: { [unowned self] in self.clock })
    }

    func testSameValueWithinADayIsSkipped() {
        let registry = makeRegistry()
        XCTAssertFalse(registry.isFresh(identity: "alice", type: "EMAIL", token: "a@x.com"))

        registry.markSent(identity: "alice", subscriptions: [["type": "EMAIL", "token": "a@x.com"]])
        XCTAssertTrue(registry.isFresh(identity: "alice", type: "EMAIL", token: "a@x.com"))
    }

    func testChangedEmailIsSentWithinTheDay() {
        let registry = makeRegistry()
        registry.markSent(identity: "alice", subscriptions: [["type": "EMAIL", "token": "a@x.com"]])

        XCTAssertFalse(registry.isFresh(identity: "alice", type: "EMAIL", token: "b@x.com"))
    }

    func testSwitchingBackToAnEarlierEmailIsSent() {
        let registry = makeRegistry()
        registry.markSent(identity: "alice", subscriptions: [["type": "EMAIL", "token": "a@x.com"]])
        registry.markSent(identity: "alice", subscriptions: [["type": "EMAIL", "token": "b@x.com"]])

        XCTAssertFalse(registry.isFresh(identity: "alice", type: "EMAIL", token: "a@x.com"))
    }

    func testUnchangedValueIsResentAfterADay() {
        let registry = makeRegistry()
        registry.markSent(identity: "alice", subscriptions: [["type": "EMAIL", "token": "a@x.com"]])

        clock = clock.addingTimeInterval(24 * 3600)
        XCTAssertFalse(registry.isFresh(identity: "alice", type: "EMAIL", token: "a@x.com"))
    }

    func testRemovingAChannelLetsTheSameValueBeAddedBack() {
        let registry = makeRegistry()
        registry.markSent(identity: "alice", subscriptions: [["type": "EMAIL", "token": "a@x.com"]])

        registry.forget(identity: "alice", type: "EMAIL")
        XCTAssertFalse(registry.isFresh(identity: "alice", type: "EMAIL", token: "a@x.com"))
    }

    func testAnotherUserIsNeverSkipped() {
        let registry = makeRegistry()
        registry.markSent(identity: "alice", subscriptions: [["type": "IOS_PUSH", "token": "tok"]])

        XCTAssertFalse(registry.isFresh(identity: "bob", type: "IOS_PUSH", token: "tok"))
    }

    func testTypesAreTrackedIndependently() {
        let registry = makeRegistry()
        registry.markSent(identity: "alice", subscriptions: [
            ["type": "EMAIL", "token": "a@x.com"],
            ["type": "SMS", "token": "+1555"],
        ])
        registry.forget(identity: "alice", type: "EMAIL")

        XCTAssertTrue(registry.isFresh(identity: "alice", type: "SMS", token: "+1555"))
    }

    func testSurvivesARelaunch() {
        makeRegistry().markSent(identity: "alice", subscriptions: [["type": "SMS", "token": "+1555"]])
        XCTAssertTrue(makeRegistry().isFresh(identity: "alice", type: "SMS", token: "+1555"))
    }
}

final class OfflineQueueSupersedeTests: XCTestCase {
    private func op(_ path: String, _ body: [String: Any], method: String = "POST") -> QueuedOp {
        QueuedOp(
            method: method,
            path: path,
            body: try! JSONSerialization.data(withJSONObject: body),
            queuedAt: Date()
        )
    }

    private func body(_ op: QueuedOp) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: op.body)) as! [String: Any]
    }

    /// The incident: every failed launch parked another copy of the same
    /// registration, and reconnecting replayed all of them at once.
    func testRepeatedRegistrationsCollapseToOne() {
        let registration: [String: Any] = ["externalId": "alice", "type": "IOS_PUSH", "token": "tok"]
        var ops: [QueuedOp] = []
        for _ in 0..<14 {
            ops = OfflineQueue.supersede(ops, method: "POST", path: "/subscriptions", body: registration)
            ops.append(op("/subscriptions", registration))
        }
        XCTAssertEqual(ops.count, 1)
    }

    func testLegacyPathOpsFromOldSdkVersionsAreSuperseded() {
        let legacy = op("/users/alice%40x.com/subscriptions", ["type": "IOS_PUSH", "token": "old"])
        let result = OfflineQueue.supersede(
            [legacy, legacy],
            method: "POST",
            path: "/users",
            body: ["externalId": "alice@x.com", "subscriptions": [["type": "IOS_PUSH", "token": "new"]]]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testQueuedSessionPingKeepsReplayingWithoutItsSupersededChannel() {
        let ping = op("/users", [
            "externalId": "alice",
            "sessionStart": true,
            "subscriptions": [["type": "IOS_PUSH", "token": "tok"], ["type": "EMAIL", "token": "a@x.com"]],
        ])
        let result = OfflineQueue.supersede(
            [ping],
            method: "POST",
            path: "/users",
            body: ["externalId": "alice", "subscriptions": [["type": "IOS_PUSH", "token": "tok"]]]
        )

        XCTAssertEqual(result.count, 1)
        let kept = body(result[0])
        XCTAssertEqual(kept["sessionStart"] as? Bool, true)
        let remaining = (kept["subscriptions"] as? [[String: Any]])?.compactMap { $0["type"] as? String }
        XCTAssertEqual(remaining, ["EMAIL"])
    }

    func testChannelOnlyIdentifyIsDroppedOnceEmpty() {
        let channelOnly = op("/users", [
            "externalId": "alice",
            "anonymousId": "anon-1",
            "language": "en",
            "subscriptions": [["type": "EMAIL", "token": "old@x.com"]],
        ])
        let result = OfflineQueue.supersede(
            [channelOnly],
            method: "POST",
            path: "/users",
            body: ["externalId": "alice", "subscriptions": [["type": "EMAIL", "token": "new@x.com"]]]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testAnotherUsersChannelsAreUntouched() {
        let bob = op("/subscriptions", ["externalId": "bob", "type": "EMAIL", "token": "b@x.com"])
        let result = OfflineQueue.supersede(
            [bob],
            method: "POST",
            path: "/subscriptions",
            body: ["externalId": "alice", "type": "EMAIL", "token": "a@x.com"]
        )
        XCTAssertEqual(result.count, 1)
    }

    func testOtherChannelTypesAreUntouched() {
        let sms = op("/subscriptions", ["externalId": "alice", "type": "SMS", "token": "+1555"])
        let result = OfflineQueue.supersede(
            [sms],
            method: "POST",
            path: "/subscriptions",
            body: ["externalId": "alice", "type": "EMAIL", "token": "a@x.com"]
        )
        XCTAssertEqual(result.count, 1)
    }

    func testAnonymousRegistrationIsSupersededByTheLoginThatLinksIt() {
        let anonymous = op("/subscriptions", ["anonymousId": "anon-1", "type": "IOS_PUSH", "token": "tok"])
        let result = OfflineQueue.supersede(
            [anonymous],
            method: "POST",
            path: "/users",
            body: [
                "externalId": "alice",
                "anonymousId": "anon-1",
                "subscriptions": [["type": "IOS_PUSH", "token": "tok"]],
            ]
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testNonChannelOpsAreNeverTouched() {
        let events = op("/events", ["externalId": "alice", "name": "purchase"])
        let tags = op("/tags", ["externalId": "alice", "tags": ["tier": "gold"]], method: "PUT")
        let removal = op("/subscriptions/remove", ["externalId": "alice", "type": "EMAIL", "token": "a@x.com"])
        let result = OfflineQueue.supersede(
            [events, tags, removal],
            method: "POST",
            path: "/subscriptions",
            body: ["externalId": "alice", "type": "EMAIL", "token": "a@x.com"]
        )
        XCTAssertEqual(result.count, 3)
    }
}

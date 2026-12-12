import XCTest
@testable import Payghaam

/// Tag flushing at the HTTP boundary: what is sent, and what is left in the
/// offline queue afterwards.
@MainActor
final class TagFlushWireTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: "payghaam.queue.v1")
        Payghaam.shared.persistBridgeConfig(
            apiKey: "ek_client_test",
            baseUrl: "https://payghaam.test",
            externalId: "tags-\(UUID().uuidString)",
            anonymousId: "anon-\(UUID().uuidString)"
        )
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "payghaam.queue.v1")
        URLProtocol.unregisterClass(StubURLProtocol.self)
        try await super.tearDown()
    }

    private var queued: [QueuedOp] {
        guard let data = UserDefaults.standard.data(forKey: "payghaam.queue.v1") else { return [] }
        return (try? JSONDecoder().decode([QueuedOp].self, from: data)) ?? []
    }

    private var tagRequests: [StubURLProtocol.Captured] {
        StubURLProtocol.captured.filter { $0.path.hasSuffix("/tags") }
    }

    /// Regression: a rejected flush was re-queued under "sdk/tags", which the
    /// next drain sent to /api/sdksdk/tags — a guaranteed 404 that existed only
    /// to be dropped. A payload the server rejects outright is never queued.
    func testRejectedTagsAreNotQueued() async throws {
        StubURLProtocol.statusCode = 400
        try await Payghaam.shared.addTags(["tier": "gold"])
        await Payghaam.shared.flushTags()

        XCTAssertEqual(tagRequests.map(\.path), ["/api/sdk/tags"])
        XCTAssertTrue(queued.isEmpty, "queued: \(queued.map(\.path))")
    }

    func testRetryableFailureIsQueuedOnceUnderTheRealPath() async throws {
        StubURLProtocol.statusCode = 503
        try await Payghaam.shared.addTags(["tier": "gold"])
        await Payghaam.shared.flushTags()

        XCTAssertEqual(queued.map(\.path), ["/tags"])
        XCTAssertEqual(queued.map(\.method), ["PUT"])

        // The replay reaches the real route once the server is back.
        StubURLProtocol.reset()
        await Payghaam.shared.bridgeFlushQueue()
        XCTAssertEqual(tagRequests.map(\.path), ["/api/sdk/tags"])
        XCTAssertTrue(queued.isEmpty)
    }

    func testSuccessfulFlushSendsOnceAndQueuesNothing() async throws {
        try await Payghaam.shared.addTags(["tier": "gold", "seats": 5])
        await Payghaam.shared.flushTags()

        XCTAssertEqual(tagRequests.count, 1)
        let tags = tagRequests.first?.body["tags"] as? [String: Any]
        XCTAssertEqual(tags?["tier"] as? String, "gold")
        XCTAssertEqual(tags?["seats"] as? Int, 5)
        XCTAssertTrue(queued.isEmpty)
    }
}

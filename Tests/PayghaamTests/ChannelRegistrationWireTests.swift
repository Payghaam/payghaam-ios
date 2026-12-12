import XCTest
@testable import Payghaam

/// Captures every request the SDK makes and answers 200, so the public entry
/// points can be exercised end to end without a server.
final class StubURLProtocol: URLProtocol {
    struct Captured {
        let path: String
        let body: [String: Any]
    }

    private static let lock = NSLock()
    private static var _captured: [Captured] = []
    static var statusCode = 200

    static var captured: [Captured] {
        lock.lock(); defer { lock.unlock() }
        return _captured
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        _captured = []
        statusCode = 200
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "payghaam.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            var buffer = Data()
            let chunk = 4096
            var bytes = [UInt8](repeating: 0, count: chunk)
            while stream.hasBytesAvailable {
                let read = stream.read(&bytes, maxLength: chunk)
                if read <= 0 { break }
                buffer.append(bytes, count: read)
            }
            stream.close()
            data = buffer
        }
        let body = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        Self.lock.lock()
        Self._captured.append(Captured(path: request.url?.path ?? "", body: body))
        let status = Self.statusCode
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"accepted\":true}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The SDK's public channel APIs, checked at the HTTP boundary: how many
/// requests leave the device and what they carry.
@MainActor
final class ChannelRegistrationWireTests: XCTestCase {
    private var user = ""

    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.reset()
        // A fresh user per test, so the persisted registry from one test cannot
        // make another skip its registrations.
        user = "wire-\(UUID().uuidString)"
        Payghaam.shared.persistBridgeConfig(
            apiKey: "ek_client_test",
            baseUrl: "https://payghaam.test",
            externalId: user,
            anonymousId: "anon-\(UUID().uuidString)"
        )
        UserDefaults.standard.removeObject(forKey: "payghaam_push_token")
        Payghaam.shared.pushPermissionForTesting = "granted"
        // Ops left in the shared queue by other tests replay after every
        // successful send and would be counted here.
        UserDefaults.standard.removeObject(forKey: "payghaam.queue.v1")
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(StubURLProtocol.self)
        try await super.tearDown()
    }

    private var channelRequests: [StubURLProtocol.Captured] {
        StubURLProtocol.captured.filter { $0.path.hasSuffix("/users") || $0.path.contains("/subscriptions") }
    }

    private func subscriptionTypes(_ request: StubURLProtocol.Captured) -> [String] {
        ((request.body["subscriptions"] as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String }.sorted()
    }

    func testEmailSmsAndPushTogetherAreOneIdentifyRequest() async throws {
        async let email: Void = Payghaam.shared.addEmail("a@x.com")
        async let sms: Void = Payghaam.shared.addSms("+15550001111")
        async let push: Void = Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: "tok-\(user)")
        _ = try await (email, sms, push)

        let requests = channelRequests
        XCTAssertEqual(requests.count, 1, "paths: \(requests.map(\.path))")
        XCTAssertEqual(requests.first?.path, "/api/sdk/users")
        XCTAssertEqual(requests.first.map(subscriptionTypes), ["EMAIL", "IOS_PUSH", "SMS"])
        XCTAssertEqual(requests.first?.body["externalId"] as? String, user)
    }

    func testRepeatingTheSameEmailSendsNothing() async throws {
        try await Payghaam.shared.addEmail("a@x.com")
        try await Payghaam.shared.addEmail("a@x.com")
        try await Payghaam.shared.addEmail("a@x.com")

        XCTAssertEqual(channelRequests.count, 1)
    }

    func testChangedEmailIsSentImmediately() async throws {
        try await Payghaam.shared.addEmail("a@x.com")
        try await Payghaam.shared.addEmail("b@x.com")

        let requests = channelRequests
        XCTAssertEqual(requests.count, 2)
        let second = (requests.last?.body["subscriptions"] as? [[String: Any]])?.first
        XCTAssertEqual(second?["token"] as? String, "b@x.com")
    }

    func testRemoveThenAddSameEmailReachesTheServer() async throws {
        try await Payghaam.shared.addEmail("a@x.com")
        try await Payghaam.shared.removeEmail("a@x.com")
        try await Payghaam.shared.addEmail("a@x.com")

        let paths = channelRequests.map(\.path)
        XCTAssertEqual(paths, ["/api/sdk/users", "/api/sdk/subscriptions/remove", "/api/sdk/users"])
    }

    func testSessionPingCarriesTheKnownPushToken() async throws {
        try await Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: "tok-\(user)")
        StubURLProtocol.reset()

        // A repeat registration is skipped, but the session ping still refreshes
        // the token so delivery keeps preferring this device.
        try await Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: "tok-\(user)")
        try await Payghaam.shared.bridgeIdentify(deviceContext: ["sessionStart": true])

        let requests = channelRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.body["sessionStart"] as? Bool, true)
        XCTAssertEqual(requests.first.map(subscriptionTypes), ["IOS_PUSH"])
    }

    // MARK: - The device's push token follows whoever is signed in on it

    /// Identify requests whose subscriptions include this push token.
    private func requestsCarrying(token: String) -> [StubURLProtocol.Captured] {
        channelRequests.filter { request in
            ((request.body["subscriptions"] as? [[String: Any]]) ?? []).contains {
                $0["type"] as? String == "IOS_PUSH" && $0["token"] as? String == token
            }
        }
    }

    /// Logout sends from a detached task; wait for what it sends.
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testLoginAsAnotherUserCarriesThePushTokenToThem() async throws {
        let token = "tok-\(user)"
        try await Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: token)
        StubURLProtocol.reset()
        let other = "other-\(UUID().uuidString)"

        // Switching accounts without logout: the server keeps the previous user
        // intact and moves the token only if this request carries it. Otherwise
        // the previous user's notifications keep reaching this phone.
        try await Payghaam.shared.login(externalId: other)

        let carrying = requestsCarrying(token: token)
        XCTAssertEqual(carrying.count, 1)
        XCTAssertEqual(carrying.first?.body["externalId"] as? String, other)
        XCTAssertEqual(carrying.first?.body["anonymousId"] as? String, Payghaam.shared.getAnonymousId())
    }

    func testLogoutHandsThePushTokenToANewGuestImmediately() async throws {
        let token = "tok-\(user)"
        try await Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: token)
        StubURLProtocol.reset()

        Payghaam.shared.logout()
        let guest = Payghaam.shared.getAnonymousId()
        await waitUntil { !requestsCarrying(token: token).isEmpty }

        // Without this the token stayed on the signed-out user until the next
        // session ping, and their notifications kept arriving here.
        let carrying = requestsCarrying(token: token)
        XCTAssertEqual(carrying.count, 1)
        XCTAssertNil(carrying.first?.body["externalId"])
        XCTAssertEqual(carrying.first?.body["anonymousId"] as? String, guest)
    }

    func testBridgeLogoutAdoptsTheWrappersGuestId() async throws {
        let token = "tok-\(user)"
        try await Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: token)
        StubURLProtocol.reset()
        let wrapperGuest = "wrapper-\(UUID().uuidString)"

        Payghaam.shared.clearBridgeIdentity(anonymousId: wrapperGuest)
        await waitUntil { !requestsCarrying(token: token).isEmpty }

        // Flutter and React Native rotate their own id and send events under
        // it; if native minted a second one, the token went to a guest the
        // next login never names, so it never merged into the user.
        XCTAssertEqual(Payghaam.shared.getAnonymousId(), wrapperGuest)
        let carrying = requestsCarrying(token: token)
        XCTAssertEqual(carrying.count, 1)
        XCTAssertNil(carrying.first?.body["externalId"])
        XCTAssertEqual(carrying.first?.body["anonymousId"] as? String, wrapperGuest)
    }

    func testLoggingStraightBackInLeavesTheTokenWithTheNewUser() async throws {
        let token = "tok-\(user)"
        try await Payghaam.shared.bridgeAddSubscription(type: .iosPush, token: token)
        StubURLProtocol.reset()
        let next = "next-\(UUID().uuidString)"

        Payghaam.shared.logout()
        try await Payghaam.shared.login(externalId: next)
        // Give the logout hand-over every chance to run and, if it were going
        // to, send the token back to the guest after the login.
        try await Task.sleep(nanoseconds: 500_000_000)

        let carrying = requestsCarrying(token: token)
        XCTAssertEqual(carrying.last?.body["externalId"] as? String, next, "bodies: \(carrying.map(\.body))")
    }

    func testRejectedRegistrationThrowsToTheCaller() async {
        StubURLProtocol.statusCode = 400
        do {
            try await Payghaam.shared.addEmail("not-an-email")
            XCTFail("a 400 must reach the caller, as it did before batching")
        } catch let error as PayghaamApiError {
            XCTAssertEqual(error.statusCode, 400)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}

import XCTest
@testable import Payghaam

/// A language chosen with `setLanguage` must survive the profile syncs that
/// wrappers (Flutter, React Native) send with a device-context snapshot. Those
/// carried the phone's locale and, applied after the explicit field, put the
/// server back to it about a second after the user picked another language.
@MainActor
final class LanguageOverrideWireTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: "payghaam.queue.v1")
        Payghaam.shared.persistBridgeConfig(
            apiKey: "ek_client_test",
            baseUrl: "https://payghaam.test",
            externalId: "lang-\(UUID().uuidString)",
            anonymousId: "anon-\(UUID().uuidString)"
        )
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "payghaam_language")
        URLProtocol.unregisterClass(StubURLProtocol.self)
        try await super.tearDown()
    }

    private var identifyBodies: [[String: Any]] {
        StubURLProtocol.captured.filter { $0.path.hasSuffix("/users") }.map(\.body)
    }

    func testSnapshotReportsTheChosenLanguage() async throws {
        try await Payghaam.shared.setLanguage("zz")
        XCTAssertEqual(Payghaam.deviceContextSnapshot()["language"] as? String, "zz")
    }

    func testWrapperProfileSyncKeepsTheChosenLanguage() async throws {
        try await Payghaam.shared.setLanguage("zz")
        // What a wrapper sent before the fix: a snapshot built from the
        // device locale, not from the override.
        var stale = DeviceContext.collect()
        stale["language"] = "en"
        try await Payghaam.shared.bridgeIdentify(deviceContext: stale)

        // The batched identify that carried the snapshot, not setLanguage's own.
        let last = try XCTUnwrap(identifyBodies.last { $0["osVersion"] != nil && $0["os"] != nil })
        XCTAssertEqual(last["language"] as? String, "zz")
    }

    func testDeviceLanguageIsSentWhenNothingWasChosen() async throws {
        UserDefaults.standard.removeObject(forKey: "payghaam_language")
        let snapshot = Payghaam.deviceContextSnapshot()
        XCTAssertEqual(snapshot["language"] as? String, Locale.current.languageCode ?? "")
    }
}

import XCTest
@testable import Payghaam

/// Runs conformance/in-app/cases.json (copied unchanged from the server repo)
/// against this SDK's engine. The reference engine, Android and web run the
/// same file; a case failing here is a rule this platform implements
/// differently, never a case to edit locally.
final class InAppConformanceTests: XCTestCase {
    private struct Loaded {
        let epochMs: Double
        let defaults: [String: Any]
        let cases: [[String: Any]]
    }

    private func load() throws -> Loaded {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "in-app-cases", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(root["version"] as? Int, 1)
        let epoch = try XCTUnwrap(ISO8601DateFormatter().date(from: root["epoch"] as? String ?? ""))
        return Loaded(
            epochMs: epoch.timeIntervalSince1970 * 1000,
            defaults: root["messageDefaults"] as? [String: Any] ?? [:],
            cases: root["cases"] as? [[String: Any]] ?? []
        )
    }

    func testEveryConformanceCase() throws {
        let file = try load()
        // Guards against a resource path that silently reads nothing.
        XCTAssertGreaterThan(file.cases.count, 30)
        let toMs = { (seconds: Double) in file.epochMs + seconds * 1000 }

        func message(_ raw: [String: Any]) -> InAppEngineMessage {
            let merged = file.defaults.merging(raw) { _, new in new }
            let endsAt = (merged["endsAt"] as? NSNumber).map { toMs($0.doubleValue) }
            return InAppEngineMessage.parse(merged, endsAtMs: endsAt)!
        }

        var failures: [String] = []
        for c in file.cases {
            let name = c["name"] as? String ?? "?"
            var now = file.epochMs
            let engine = InAppEngine(now: { now })
            if let history = c["history"] as? [String: [String: Any]] {
                engine.restoreHistory(history.mapValues { h in
                    InAppHistoryEntry(
                        impressions: (h["impressions"] as? NSNumber)?.intValue ?? 0,
                        lastShownAt: (h["lastShownAt"] as? NSNumber).map { toMs($0.doubleValue) }
                    )
                })
            }
            engine.sync((c["messages"] as? [[String: Any]] ?? []).map(message))

            for (i, step) in (c["steps"] as? [[String: Any]] ?? []).enumerated() {
                let at = (step["at"] as? NSNumber)?.doubleValue ?? 0
                now = toMs(at)
                let action = step["action"] as? String ?? ""
                switch action {
                case "session_start": engine.startSession()
                case "event":
                    let props = (step["properties"] as? [String: Any] ?? [:]).mapValues { InAppJSON(any: $0) }
                    engine.logEvent(step["name"] as? String ?? "", properties: props)
                case "screen": engine.setScreen(step["name"] as? String)
                case "page": engine.setPage(step["path"] as? String ?? "")
                case "tick": engine.tick()
                case "dismiss": engine.dismiss()
                case "pause": engine.pause()
                case "resume": engine.resume()
                case "push_permission": engine.setPushPermission(step["granted"] as? Bool ?? false)
                case "sync": engine.sync((step["messages"] as? [[String: Any]] ?? []).map(message))
                default:
                    failures.append("\(name): unknown action \(action) in step \(i)")
                    continue
                }
                guard let expect = step["expect"] as? [String: Any] else { continue }
                let where_ = "\(name) — step \(i) (\(action) at \(at)s)"
                let wanted = expect["displayed"] as? String
                if engine.displayed != wanted {
                    failures.append("\(where_): displayed \(engine.displayed ?? "nil"), expected \(wanted ?? "nil")")
                }
                if let queue = expect["queue"] as? [String], engine.queued() != queue {
                    failures.append("\(where_): queue \(engine.queued()), expected \(queue)")
                }
            }
        }
        XCTAssert(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }
}

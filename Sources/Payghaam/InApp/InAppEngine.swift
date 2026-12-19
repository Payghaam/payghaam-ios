import Foundation

// Port of packages/shared/src/in-app-engine.ts in the server repo. The rules
// are in conformance/in-app/README.md there and pinned by cases.json, which
// this package's tests run unchanged. Keep this a line-by-line port: the web
// and Android engines follow the same file, and a "simplification" here is a
// behaviour only one platform has. Rule numbers refer to that README.

/// A JSON value with JavaScript's strict-equality semantics, so property
/// conditions compare the way the reference engine does: `5` and `"5"` are
/// different, `5` and `5.0` are the same number.
public indirect enum InAppJSON: Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([InAppJSON])
    case object([String: InAppJSON])

    /// From a `JSONSerialization` value. NSNumber is checked for a boolean
    /// first: a Bool bridged through Objective-C is also an NSNumber, and
    /// reading `true` as `1` would make `eq true` match `eq 1`.
    public init(any value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let b as Bool: self = .bool(b)
        case let i as Int: self = .number(Double(i))
        case let d as Double: self = .number(d)
        case let a as [Any]: self = .array(a.map { InAppJSON(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { InAppJSON(any: $0) })
        default: self = .null
        }
    }
}

public struct InAppCondition: Equatable {
    public var property: String
    public var op: String
    public var value: InAppJSON?
}

public struct InAppTrigger: Equatable {
    public var type: String
    public var seconds: Double?
    public var name: String?
    public var conditions: [InAppCondition]
    public var pattern: String?
}

public struct InAppFrequency: Equatable {
    public var maxImpressions: Int?
    public var maxPerSession: Int?
    public var minIntervalSeconds: Double?
}

/// Rule 5's "only when" conditions; nil is no condition.
public struct InAppConditions: Equatable {
    public var minSessionSeconds: Double?
    public var minSecondsSinceLastInApp: Double?

    public init(minSessionSeconds: Double? = nil, minSecondsSinceLastInApp: Double? = nil) {
        self.minSessionSeconds = minSessionSeconds
        self.minSecondsSinceLastInApp = minSecondsSinceLastInApp
    }
}

/// What the engine needs to decide; content travels separately.
public struct InAppEngineMessage: Equatable {
    public var id: String
    public var kind: String
    public var triggers: [InAppTrigger]
    public var screens: [String]
    public var priority: Int
    public var frequency: InAppFrequency
    /// Milliseconds since the Unix epoch, or nil.
    public var endsAt: Double?
    public var conditions = InAppConditions()
    /// The design asks for push permission; rule 5 skips it once push is allowed.
    public var asksPushPermission = false
}

public struct InAppHistoryEntry: Equatable, Codable {
    public var impressions: Int
    /// Milliseconds since the Unix epoch.
    public var lastShownAt: Double?
}

extension InAppEngineMessage {
    /// Reads the sync wire shape. `endsAtMs` is passed in because the server
    /// sends an ISO string and the conformance cases send seconds from an epoch.
    static func parse(_ raw: [String: Any], endsAtMs: Double?) -> InAppEngineMessage? {
        guard let id = raw["id"] as? String, let kind = raw["kind"] as? String else { return nil }
        let triggers = (raw["triggers"] as? [[String: Any]] ?? []).map { t -> InAppTrigger in
            let conditions = (t["where"] as? [[String: Any]] ?? []).map { c in
                InAppCondition(
                    property: c["property"] as? String ?? "",
                    op: c["operator"] as? String ?? "",
                    value: c.keys.contains("value") ? InAppJSON(any: c["value"]) : nil
                )
            }
            return InAppTrigger(
                type: t["type"] as? String ?? "",
                seconds: (t["seconds"] as? NSNumber)?.doubleValue,
                name: t["name"] as? String,
                conditions: conditions,
                pattern: t["pattern"] as? String
            )
        }
        let f = raw["frequency"] as? [String: Any] ?? [:]
        let c = raw["conditions"] as? [String: Any] ?? [:]
        return InAppEngineMessage(
            id: id,
            kind: kind,
            triggers: triggers,
            screens: raw["screens"] as? [String] ?? [],
            priority: (raw["priority"] as? NSNumber)?.intValue ?? 0,
            frequency: InAppFrequency(
                maxImpressions: (f["maxImpressions"] as? NSNumber)?.intValue,
                maxPerSession: (f["maxPerSession"] as? NSNumber)?.intValue,
                minIntervalSeconds: (f["minIntervalSeconds"] as? NSNumber)?.doubleValue
            ),
            endsAt: endsAtMs,
            conditions: InAppConditions(
                minSessionSeconds: (c["minSessionSeconds"] as? NSNumber)?.doubleValue,
                minSecondsSinceLastInApp: (c["minSecondsSinceLastInApp"] as? NSNumber)?.doubleValue
            ),
            asksPushPermission: raw["asksPushPermission"] as? Bool ?? false
        )
    }
}

enum InAppRules {
    static let knownKinds: Set<String> = ["HTML", "SELF_HANDLED"]
    static let knownTriggers: Set<String> = ["app_open", "session_duration", "event", "page_url"]
    static let knownOperators: Set<String> = ["eq", "neq", "gt", "gte", "lt", "lte", "contains", "exists"]

    /// Rule 1: a message the engine cannot fully understand is never shown.
    static func isUsable(_ message: InAppEngineMessage) -> Bool {
        guard knownKinds.contains(message.kind) else { return false }
        return message.triggers.allSatisfy { t in
            knownTriggers.contains(t.type) && t.conditions.allSatisfy { knownOperators.contains($0.op) }
        }
    }

    /// Rule 4: one property condition against an event's properties.
    static func conditionHolds(_ condition: InAppCondition, _ properties: [String: InAppJSON]) -> Bool {
        var actual: InAppJSON = .object(properties)
        for key in condition.property.split(separator: ".", omittingEmptySubsequences: false) {
            guard case .object(let dict) = actual else { return false }
            guard let next = dict[String(key)] else { return false }
            actual = next
        }
        if actual == .null { return false }
        let expected = condition.value
        switch condition.op {
        case "exists":
            return true
        case "eq":
            return actual == expected
        case "neq":
            return actual != expected
        case "gt", "gte", "lt", "lte":
            guard case .number(let a) = actual, case .number(let e)? = expected else { return false }
            switch condition.op {
            case "gt": return a > e
            case "gte": return a >= e
            case "lt": return a < e
            default: return a <= e
            }
        case "contains":
            guard case .string(let a) = actual, case .string(let e)? = expected else { return false }
            return a.contains(e)
        default:
            return false
        }
    }

    /// Rule 3: a page path against a `page_url` pattern. `*` is the only wildcard.
    static func pageMatches(_ pattern: String, _ path: String) -> Bool {
        let bare = String(path.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "?" || $0 == "#" }).first ?? "")
        // Matched by hand rather than through a regular expression built from the
        // pattern, so no character an author typed can mean anything but itself.
        let parts = pattern.components(separatedBy: "*")
        if parts.count == 1 { return bare == pattern }
        let first = parts[0]
        let last = parts[parts.count - 1]
        guard bare.hasPrefix(first), bare.count >= first.count + last.count, bare.hasSuffix(last) else { return false }
        var pos = bare.index(bare.startIndex, offsetBy: first.count)
        let end = bare.index(bare.endIndex, offsetBy: -last.count)
        for middle in parts[1..<(parts.count - 1)] {
            // `**` leaves an empty piece. JavaScript's indexOf("") finds it at
            // the current position; Swift's range(of: "") finds nothing.
            if middle.isEmpty {
                if pos > end { return false }
                continue
            }
            guard pos <= end, let found = bare.range(of: middle, range: pos..<bare.endIndex), found.upperBound <= end else {
                return false
            }
            pos = found.upperBound
        }
        return true
    }
}

private enum Fired {
    case appOpen
    case sessionDuration(elapsedSeconds: Double)
    case event(name: String, properties: [String: InAppJSON])
    case pageUrl(path: String)

    var type: String {
        switch self {
        case .appOpen: return "app_open"
        case .sessionDuration: return "session_duration"
        case .event: return "event"
        case .pageUrl: return "page_url"
        }
    }
}

public final class InAppEngine {
    private(set) var messages: [InAppEngineMessage] = []
    private var history: [String: InAppHistoryEntry] = [:]
    private var sessionCounts: [String: Int] = [:]
    private var sessionStartedAt: Double?
    private var durationFired: Set<String> = []
    private var queue: [String] = []
    private var screen: String?
    private var paused = false
    private var pushGranted = false
    public private(set) var displayed: String?
    /// What `show` changed, so `renderFailed` can put it back.
    private var undoShow: (id: String, entry: InAppHistoryEntry?, count: Int?)?
    private let now: () -> Double

    /// `now` returns milliseconds since the Unix epoch.
    public init(now: @escaping () -> Double) {
        self.now = now
    }

    /// Restore stored history, as the SDK does at launch.
    public func restoreHistory(_ entries: [String: InAppHistoryEntry]) {
        for (id, entry) in entries { history[id] = entry }
    }

    /// Everything shown so far, for the SDK to persist. Not in the reference
    /// engine, which keeps history in memory for the tests.
    public func exportHistory() -> [String: InAppHistoryEntry] { history }

    /// Rule 10.
    public func sync(_ messages: [InAppEngineMessage]) {
        self.messages = messages.filter(InAppRules.isUsable)
        let ids = Set(self.messages.map(\.id))
        queue = queue.filter { ids.contains($0) }
    }

    /// Rule 2.
    public func startSession() {
        sessionCounts = [:]
        queue = []
        sessionStartedAt = now()
        durationFired = []
        fire(.appOpen)
    }

    public func logEvent(_ name: String, properties: [String: InAppJSON] = [:]) {
        fire(.event(name: name, properties: properties))
    }

    public func setScreen(_ name: String?) {
        screen = name
    }

    /// Whether the app may show push notifications; the SDK reports changes.
    public func setPushPermission(_ granted: Bool) {
        pushGranted = granted
    }

    public func setPage(_ path: String) {
        fire(.pageUrl(path: path))
    }

    /// Check `session_duration` triggers; the SDK calls this from a timer.
    public func tick() {
        guard let started = sessionStartedAt else { return }
        fire(.sessionDuration(elapsedSeconds: (now() - started) / 1000))
    }

    public func dismiss() {
        displayed = nil
        undoShow = nil
        if !paused { drain() }
    }

    /// The message on screen never reached the user: its page failed to load
    /// or did not become ready in time. Not in the reference engine, which
    /// counts an impression when it decides to show (rule 7) and knows nothing
    /// of rendering. Without this, a slow web view spent the message's session
    /// cap and a lifetime impression on something nobody saw.
    ///
    /// The failed message is left out of this drain, so a page that always
    /// fails is retried at its next trigger rather than in a tight loop.
    public func renderFailed() {
        guard let undo = undoShow, displayed == undo.id else { return }
        history[undo.id] = undo.entry
        sessionCounts[undo.id] = undo.count
        displayed = nil
        undoShow = nil
        queue.removeAll { $0 == undo.id }
        if !paused { drain() }
    }

    public func pause() {
        paused = true
    }

    public func resume() {
        paused = false
        if displayed == nil { drain() }
    }

    public func queued() -> [String] { queue }

    public func historyFor(_ id: String) -> InAppHistoryEntry? { history[id] }

    private func fire(_ fired: Fired) {
        let matched = messages.filter { triggeredBy($0, fired) }
        // Rule 3: a duration fires once per session for every message it matched,
        // winner or not. Marking only the winner would let the losers fire on the
        // next tick and queue behind it, chaining messages one trigger produced.
        if case .sessionDuration = fired { for m in matched { durationFired.insert(m.id) } }
        // Rule 6: the first eligible match in synced order wins; the rest are dropped.
        guard let winner = matched.first(where: eligible) else { return }
        // Rule 7.
        if displayed == nil && !paused {
            show(winner)
        } else if displayed != winner.id && !queue.contains(winner.id) {
            queue.append(winner.id)
        }
    }

    private func triggeredBy(_ message: InAppEngineMessage, _ fired: Fired) -> Bool {
        message.triggers.contains { t in
            guard t.type == fired.type else { return false }
            switch fired {
            case .appOpen:
                return true
            case .sessionDuration(let elapsed):
                guard let seconds = t.seconds else { return false }
                return elapsed >= seconds && !durationFired.contains(message.id)
            case .event(let name, let properties):
                return t.name == name && t.conditions.allSatisfy { InAppRules.conditionHolds($0, properties) }
            case .pageUrl(let path):
                guard let pattern = t.pattern else { return false }
                return InAppRules.pageMatches(pattern, path)
            }
        }
    }

    /// Rule 5.
    private func eligible(_ message: InAppEngineMessage) -> Bool {
        let now = now()
        if let endsAt = message.endsAt, now >= endsAt { return false }
        if !message.screens.isEmpty {
            guard let screen, message.screens.contains(screen) else { return false }
        }
        let h = history[message.id]
        let f = message.frequency
        if let max = f.maxImpressions, (h?.impressions ?? 0) >= max { return false }
        if let max = f.maxPerSession, (sessionCounts[message.id] ?? 0) >= max { return false }
        if let gap = f.minIntervalSeconds, let last = h?.lastShownAt, now - last < gap * 1000 { return false }
        if let min = message.conditions.minSessionSeconds {
            guard let started = sessionStartedAt, now - started >= min * 1000 else { return false }
        }
        if let gap = message.conditions.minSecondsSinceLastInApp {
            // A message still on screen counts as shown now; otherwise a
            // long-open one uses up the gap and the next opens back to back.
            if displayed != nil { return false }
            // From history, so the gap holds across an app restart.
            if let last = lastAnyShownAt(), now - last < gap * 1000 { return false }
        }
        if message.asksPushPermission && pushGranted { return false }
        return true
    }

    private func lastAnyShownAt() -> Double? {
        history.values.compactMap(\.lastShownAt).max()
    }

    private func show(_ message: InAppEngineMessage) {
        undoShow = (message.id, history[message.id], sessionCounts[message.id])
        displayed = message.id
        let h = history[message.id] ?? InAppHistoryEntry(impressions: 0, lastShownAt: nil)
        history[message.id] = InAppHistoryEntry(impressions: h.impressions + 1, lastShownAt: now())
        sessionCounts[message.id] = (sessionCounts[message.id] ?? 0) + 1
    }

    /// Rule 8.
    private func drain() {
        let stillEligible = messages.filter { queue.contains($0.id) && eligible($0) }
        queue = stillEligible.dropFirst().map(\.id)
        if let next = stillEligible.first { show(next) }
    }
}

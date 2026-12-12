import Foundation

// Persistent offline queue for fire-and-forget SDK calls (events, tags,
// receipts, subscriptions). Calls made while offline are parked in
// UserDefaults and drained FIFO on the next app-active / successful send.
struct QueuedOp: Codable {
    let method: String
    let path: String
    let body: Data // JSON-serialized
    let queuedAt: Date
}

enum OfflineQueue {
    private static let storageKey = "payghaam.queue.v1"
    private static let maxQueue = 200
    private static let maxAge: TimeInterval = 7 * 24 * 3600
    private static let lock = NSLock()
    private static var flushing = false

    private static func loadOps() -> [QueuedOp] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let ops = try? JSONDecoder().decode([QueuedOp].self, from: data)
        else { return [] }
        let cutoff = Date().addingTimeInterval(-maxAge)
        return ops.filter { $0.queuedAt > cutoff }
    }

    private static func saveOps(_ ops: [QueuedOp]) {
        if let data = try? JSONEncoder().encode(ops) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    // HTTP 4xx (except 408/429) means the payload will never be accepted;
    // everything else (network, timeout, 5xx) is worth retrying.
    static func isRetryable(_ error: Error) -> Bool {
        if let api = error as? PayghaamApiError {
            return api.statusCode == 408 || api.statusCode == 429 || api.statusCode >= 500
        }
        return true
    }

    /// Runs `body` while holding `lock`, and — critically — is itself a plain
    /// (non-async) function. `NSLock.lock()`/`unlock()` are `@available(*,
    /// noasync)` in current SDKs: calling them directly from inside an `async
    /// func`'s own body (as `flush` below is) warns today and hard-errors under
    /// Swift 6 language mode. Routing every lock/unlock through this synchronous
    /// helper means the actual NSLock calls are lexically inside a sync function,
    /// which satisfies the check regardless of what async context calls in. Never
    /// pass a `body` that itself suspends — these sections must stay synchronous.
    private static func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static func enqueue(method: String, path: String, body: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        withLock {
            var ops = supersede(loadOps(), method: method, path: path, body: body)
            ops.append(QueuedOp(method: method, path: path, body: data, queuedAt: Date()))
            if ops.count > maxQueue { ops.removeFirst(ops.count - maxQueue) }
            saveOps(ops)
        }
    }

    // MARK: - Channel supersession
    //
    // Every launch that failed to reach the server used to park another copy of
    // the same subscription, and the drain replays them back to back: one device
    // sent 14 identical registrations within a second of reconnecting. A newer
    // registration of a channel makes every older queued one for the same user
    // redundant, so it replaces them instead of joining them.

    /// The user an op is for and the channel types it registers, or nil when it
    /// registers no channel. Recognises the identify body's `subscriptions`, the
    /// standalone `/subscriptions` route, and the legacy
    /// `/users/{externalId}/subscriptions` route — queues persisted by SDK
    /// versions before 0.1.5 still hold those, and they replay after an upgrade.
    struct ChannelOp: Equatable {
        var externalId: String?
        var anonymousId: String?
        var types: Set<String>

        func sameUser(as other: ChannelOp) -> Bool {
            if let a = externalId, let b = other.externalId { return a == b }
            if let a = anonymousId, let b = other.anonymousId { return a == b }
            return false
        }
    }

    static func channelOp(method: String, path: String, body: [String: Any]) -> ChannelOp? {
        guard method == "POST" else { return nil }
        let externalId = (body["externalId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let anonymousId = (body["anonymousId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let route = path.hasPrefix("/") ? path : "/" + path
        if route == "/users" {
            let subs = body["subscriptions"] as? [[String: Any]] ?? []
            let types = Set(subs.compactMap { $0["type"] as? String })
            return types.isEmpty ? nil : ChannelOp(externalId: externalId, anonymousId: anonymousId, types: types)
        }
        guard let type = body["type"] as? String else { return nil }
        if route == "/subscriptions" {
            return ChannelOp(externalId: externalId, anonymousId: anonymousId, types: [type])
        }
        let parts = route.split(separator: "/")
        if parts.count == 3, parts[0] == "users", parts[2] == "subscriptions" {
            let id = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            return ChannelOp(externalId: id, anonymousId: nil, types: [type])
        }
        return nil
    }

    /// Fields an identify body can carry besides the user and its channels. An
    /// op whose channels were all superseded is dropped only when it carries none
    /// of these — a session ping or alias link still has to replay.
    private static let identityOnlyKeys: Set<String> = ["externalId", "anonymousId", "userId", "language", "subscriptions"]

    /// `ops` with every channel the new op registers removed from older ops for
    /// the same user. Pure, so it can be tested without UserDefaults.
    static func supersede(_ ops: [QueuedOp], method: String, path: String, body: [String: Any]) -> [QueuedOp] {
        guard let incoming = channelOp(method: method, path: path, body: body) else { return ops }
        return ops.compactMap { op in
            guard var old = (try? JSONSerialization.jsonObject(with: op.body)) as? [String: Any],
                  let existing = channelOp(method: op.method, path: op.path, body: old),
                  existing.sameUser(as: incoming)
            else { return op }

            let route = op.path.hasPrefix("/") ? op.path : "/" + op.path
            guard route == "/users" else {
                // Standalone or legacy route: one channel per op.
                return existing.types.isSubset(of: incoming.types) ? nil : op
            }
            let subs = (old["subscriptions"] as? [[String: Any]] ?? []).filter {
                guard let type = $0["type"] as? String else { return true }
                return !incoming.types.contains(type)
            }
            if subs.isEmpty {
                old.removeValue(forKey: "subscriptions")
                let carriesMore = old.keys.contains { !identityOnlyKeys.contains($0) }
                if !carriesMore { return nil }
            } else {
                old["subscriptions"] = subs
            }
            guard let data = try? JSONSerialization.data(withJSONObject: old) else { return op }
            return QueuedOp(method: op.method, path: op.path, body: data, queuedAt: op.queuedAt)
        }
    }

    /// Drain FIFO. Stops at the first retryable failure (still offline); drops
    /// ops the server permanently rejects. Safe to call repeatedly.
    static func flush(config: PayghaamConfig) async {
        let alreadyFlushing = withLock { () -> Bool in
            if flushing { return true }
            flushing = true
            return false
        }
        if alreadyFlushing { return }
        defer { withLock { flushing = false } }

        while true {
            let op: QueuedOp? = withLock { loadOps().first }
            guard let op else { return }

            do {
                let body = (try? JSONSerialization.jsonObject(with: op.body)) as? [String: Any] ?? [:]
                try await ApiClient.rawRequest(config: config, method: op.method, path: op.path, body: body)
            } catch {
                if isRetryable(error) { return } // still offline — retry later
                // fall through: permanently rejected, drop it
            }

            withLock {
                var ops = loadOps()
                if !ops.isEmpty { ops.removeFirst() }
                saveOps(ops)
            }
        }
    }
}

import Foundation

/// Remembers which channel values this install last delivered to the server, so
/// an unchanged email, phone or token is not re-registered on every call.
///
/// Why: apps call `addEmail` / `registerPushToken` on every launch, and each
/// call was its own request — and, while offline, its own queued op. One device
/// replayed 14 identical subscription POSTs within a second of reconnecting.
///
/// Only the latest value per type is kept, so a changed value is never skipped:
/// A → B sends B, and A → B → A sends A again. Entries expire after
/// `refreshInterval`, so a channel deleted server-side (dashboard, retention)
/// comes back within a day rather than never.
///
/// Only the current identity's entries are stored. Switching users re-sends
/// each channel once, which is what links it to the new user.
final class ChannelRegistry {
    struct Entry: Codable, Equatable {
        let token: String
        let sentAt: Date
    }

    private struct Store: Codable {
        var identity: String
        var entries: [String: Entry]
    }

    private let defaults: UserDefaults
    private let storageKey: String
    private let refreshInterval: TimeInterval
    private let now: () -> Date

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "payghaam.channels.sent.v1",
        refreshInterval: TimeInterval = 24 * 3600,
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.refreshInterval = refreshInterval
        self.now = now
    }

    /// True when exactly this value was delivered for this identity and type
    /// within `refreshInterval` — the only case a registration is skipped.
    func isFresh(identity: String, type: String, token: String) -> Bool {
        guard let store = load(), store.identity == identity, let entry = store.entries[type] else {
            return false
        }
        return entry.token == token && now().timeIntervalSince(entry.sentAt) < refreshInterval
    }

    func markSent(identity: String, subscriptions: [[String: Any]]) {
        var store = load().flatMap { $0.identity == identity ? $0 : nil }
            ?? Store(identity: identity, entries: [:])
        let at = now()
        for sub in subscriptions {
            guard let type = sub["type"] as? String, let token = sub["token"] as? String else { continue }
            store.entries[type] = Entry(token: token, sentAt: at)
        }
        save(store)
    }

    /// After a channel is removed, adding it back must reach the server even if
    /// it is the same value that was registered a minute ago.
    func forget(identity: String, type: String) {
        guard var store = load(), store.identity == identity else { return }
        store.entries.removeValue(forKey: type)
        save(store)
    }

    private func load() -> Store? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(Store.self, from: data)
    }

    private func save(_ store: Store) {
        if let data = try? JSONEncoder().encode(store) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

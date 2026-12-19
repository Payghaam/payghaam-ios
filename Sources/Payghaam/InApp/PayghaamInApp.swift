import UIKit

/// A self-handled message: the app draws it, the SDK only decides when.
public struct InAppSelfHandledMessage {
    public let id: String
    /// The JSON payload the author entered, in the user's language.
    public let payload: [String: Any]
    public let language: String
}

/// A button tapped in an in-app message, for the app's own handling.
public struct InAppClick {
    public let messageId: String
    /// The id the author gave the button in the studio, if any.
    public let buttonId: String?
    /// What the button does, in order ("open_url", "add_tag", ...). Empty for
    /// a button that only closes.
    public let actions: [String]
}

/// In-app messages: `Payghaam.shared.inApp`.
///
/// Messages come from the server at session start and show on the triggers
/// their author chose (app open, time in session, an event the app logs). The
/// rules for which one shows and when are the shared engine's
/// (`InAppEngine`); this class connects it to the app's lifecycle, the
/// network, storage and the screen.
@MainActor
public final class PayghaamInApp {
    /// Called when a self-handled message should show. Draw it, then call
    /// `selfHandledDismissed(_:)` when it closes, and
    /// `selfHandledClicked(_:buttonId:)` for taps. Without a handler,
    /// self-handled messages are skipped, since nothing could close them.
    public var onSelfHandled: ((InAppSelfHandledMessage) -> Void)?

    /// Called for a link or open-URL button in a message. Return true if you
    /// routed it yourself; otherwise the SDK opens it with `UIApplication`.
    public var onOpenURL: ((URL) -> Bool)?

    /// Called for every button tap, before its actions run, so the app can
    /// act on a button by its id (send it to analytics, start a flow). The
    /// actions run either way.
    public var onClick: ((InAppClick) -> Void)?

    struct Host {
        var sync: @MainActor () async throws -> [String: Any]
        var track: (_ name: String, _ properties: [String: Any]) -> Void
        var addTag: (_ key: String, _ value: String) -> Void
        var removeTag: (_ key: String) -> Void
        /// An app event, logged like `trackEvent`: it can start journeys.
        var trackEvent: (_ name: String, _ properties: [String: Any]) -> Void
        /// Ask, or send someone who already said no to Settings.
        var requestPush: () async -> Void
        /// Whether push is allowed now (provisional counts).
        var pushGranted: () async -> Bool
        var identityKey: () -> String
    }

    /// Background time after which a return counts as a new session, matching
    /// the server's session gap. Shorter trips keep the session and its counts.
    static let sessionGap: TimeInterval = 30

    private let engine: InAppEngine
    private let host: Host
    private let store: InAppStore
    private let presenter = InAppPresenter()
    private var content: [String: (kind: String, language: String, body: [String: Any])] = [:]
    private var presentedId: String?
    private var visibleImpression: String?
    private var timer: Timer?
    private var backgroundedAt: Date?
    private var sessionTask: Task<Void, Never>?
    private let now: () -> Double

    init(host: Host, store: InAppStore = InAppStore(), now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.host = host
        self.store = store
        self.now = now
        self.engine = InAppEngine(now: now)
        engine.restoreHistory(store.loadHistory())
        if let cached = store.loadMessages(identity: host.identityKey()) { apply(cached) }

        presenter.onVisible = { [weak self] in self?.reportImpression() }
        presenter.onAction = { [weak self] in self?.handle($0) }
        presenter.onLink = { [weak self] url in self?.handleLink(url) }
        presenter.onFailed = { [weak self] in self?.failRender() }
        presenter.onGone = { [weak self] in self?.closeDisplayed(reportDismissal: false) }
    }

    // MARK: - Public

    /// Hold messages back, e.g. during checkout. Winners queue until `resume()`.
    public func pause() {
        engine.pause()
    }

    public func resume() {
        engine.resume()
        render()
    }

    /// The screen the user is on. Messages limited to screens only show there.
    public func setScreen(_ name: String?) {
        engine.setScreen(name)
    }

    /// Fetch the message list now, e.g. after a silent push.
    public func refresh() async {
        await syncList()
        render()
    }

    public func selfHandledDismissed(_ id: String) {
        guard presentedId == id else { return }
        host.track("inapp_dismissed", ["messageId": id])
        closeDisplayed(reportDismissal: false)
    }

    public func selfHandledClicked(_ id: String, buttonId: String? = nil) {
        var props: [String: Any] = ["messageId": id]
        if let buttonId { props["buttonId"] = buttonId }
        host.track("inapp_clicked", props)
    }

    // MARK: - SDK hooks

    func appLaunched() {
        startSession()
    }

    func appWillEnterForeground() {
        if let away = backgroundedAt, Date().timeIntervalSince(away) < Self.sessionGap {
            backgroundedAt = nil
            startTimer()
            Task { await refreshPushPermission() }
            return
        }
        backgroundedAt = nil
        startSession()
    }

    /// Push may have been turned on or off in Settings while the app was away.
    private func refreshPushPermission() async {
        engine.setPushPermission(await host.pushGranted())
    }

    func appDidEnterBackground() {
        backgroundedAt = Date()
        stopTimer()
    }

    /// A wrapper (Flutter, React Native) owns session timing and calls this.
    func startSession() {
        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            guard let self else { return }
            // Sync first so app_open fires against today's list, but never wait
            // long: offline, the cached list is better than no message at all.
            await self.syncList(timeout: 3)
            await self.refreshPushPermission()
            guard !Task.isCancelled else { return }
            self.engine.startSession()
            self.startTimer()
            self.render()
        }
    }

    func logEvent(_ name: String, properties: [String: Any]?) {
        // The SDK's own in-app events never trigger messages: a message shown
        // on another's impression would chain off a single trigger.
        guard !name.hasPrefix("inapp_") else { return }
        engine.logEvent(name, properties: (properties ?? [:]).mapValues { InAppJSON(any: $0) })
        render()
    }

    func identityChanged() {
        Task { [weak self] in
            await self?.syncList()
            self?.render()
        }
    }

    // MARK: - Sync

    private func syncList(timeout: TimeInterval? = nil) async {
        let identity = host.identityKey()
        let sync = host.sync
        do {
            let json: [String: Any]
            if let timeout {
                json = try await withThrowingTaskGroup(of: [String: Any].self) { group in
                    group.addTask { try await sync() }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    return try await group.next()!
                }
            } else {
                json = try await sync()
            }
            guard identity == host.identityKey() else { return }
            store.saveMessages(json, identity: identity)
            apply(json)
        } catch {
            NSLog("[Payghaam] in-app sync failed, using cached messages: \(error.localizedDescription)")
        }
    }

    private func apply(_ json: [String: Any]) {
        let raw = json["messages"] as? [[String: Any]] ?? []
        var parsed: [InAppEngineMessage] = []
        var bodies: [String: (kind: String, language: String, body: [String: Any])] = [:]
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        for m in raw {
            let endsAt = (m["endsAt"] as? String).flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) }
            guard let message = InAppEngineMessage.parse(m, endsAtMs: endsAt.map { $0.timeIntervalSince1970 * 1000 }) else { continue }
            if !InAppRules.isUsable(message) {
                NSLog("[Payghaam] in-app: skipping \(message.id): kind or trigger this SDK version does not support")
            }
            parsed.append(message)
            bodies[message.id] = (message.kind, m["language"] as? String ?? "", m["content"] as? [String: Any] ?? [:])
        }
        // Keep the content of a message on screen even if the new list drops it:
        // rule 10 says it stays until dismissed.
        if let shown = presentedId, bodies[shown] == nil, let current = content[shown] { bodies[shown] = current }
        content = bodies
        engine.sync(parsed)
    }

    // MARK: - Display

    private func render() {
        store.saveHistory(engine.exportHistory())
        let wanted = engine.displayed
        guard wanted != presentedId else { return }
        presentedId = wanted
        visibleImpression = nil
        guard let id = wanted, let message = content[id] else {
            presenter.hide()
            if wanted != nil { closeDisplayed(reportDismissal: false) }
            return
        }
        switch message.kind {
        case "HTML":
            let html = message.body["html"] as? String ?? ""
            presenter.present(html: html, language: message.language)
        case "SELF_HANDLED":
            presenter.hide()
            guard let handler = onSelfHandled else {
                NSLog("[Payghaam] in-app: no onSelfHandled handler; skipping self-handled message \(id)")
                closeDisplayed(reportDismissal: false)
                return
            }
            reportImpression()
            handler(InAppSelfHandledMessage(id: id, payload: message.body["payload"] as? [String: Any] ?? [:], language: message.language))
        default:
            closeDisplayed(reportDismissal: false)
        }
    }

    private func reportImpression() {
        guard let id = presentedId, visibleImpression != id else { return }
        visibleImpression = id
        host.track("inapp_impression", ["messageId": id])
    }

    private func closeDisplayed(reportDismissal: Bool, reason: String? = nil) {
        if reportDismissal, let id = presentedId {
            var props: [String: Any] = ["messageId": id]
            if let reason { props["reason"] = reason }
            host.track("inapp_dismissed", props)
        }
        presenter.hide()
        presentedId = nil
        engine.dismiss()
        render()
    }

    /// Nobody saw it, so it records no dismissal and gives back its impression.
    private func failRender() {
        presenter.hide()
        presentedId = nil
        visibleImpression = nil
        engine.renderFailed()
        render()
    }

    private func handle(_ action: InAppAction) {
        guard let id = presentedId else { return }
        switch action {
        case .ready:
            return
        case .backdrop:
            closeDisplayed(reportDismissal: true)
        case .timeout:
            closeDisplayed(reportDismissal: true, reason: "timeout")
        case .click(let buttonId, let steps):
            let names = steps.map(\.name)
            var props: [String: Any] = ["messageId": id, "action": names.first ?? "close", "actions": names]
            if let buttonId { props["buttonId"] = buttonId }
            host.track("inapp_clicked", props)
            onClick?(InAppClick(messageId: id, buttonId: buttonId, actions: names))
            // The message closes first, then the actions run in order: a link
            // or the permission prompt should not open over the message.
            closeDisplayed(reportDismissal: true)
            for step in steps { run(step, messageId: id, buttonId: buttonId) }
        }
    }

    private func run(_ step: InAppStep, messageId: String, buttonId: String?) {
        switch step {
        case .openUrl(let url): open(url)
        case .addTag(let key, let value): host.addTag(key, value)
        case .removeTag(let key): host.removeTag(key)
        case .trackEvent(let name):
            var props: [String: Any] = ["messageId": messageId]
            if let buttonId { props["buttonId"] = buttonId }
            host.trackEvent(name, props)
        case .requestPush:
            Task {
                await host.requestPush()
                await refreshPushPermission()
            }
        }
    }

    private func handleLink(_ url: URL) {
        guard let id = presentedId else { return }
        host.track("inapp_clicked", ["messageId": id, "action": "open_url"])
        closeDisplayed(reportDismissal: true)
        open(url)
    }

    private func open(_ url: URL) {
        if onOpenURL?(url) == true { return }
        UIApplication.shared.open(url)
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.engine.tick()
                self?.render()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// History and the last list, in UserDefaults. History must survive restarts
/// (rule: lifetime and interval caps); the list is the offline fallback.
struct InAppStore {
    private let defaults: UserDefaults
    private static let historyKey = "payghaam.inapp.history.v1"
    private static let messagesKey = "payghaam.inapp.messages.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadHistory() -> [String: InAppHistoryEntry] {
        guard let data = defaults.data(forKey: Self.historyKey) else { return [:] }
        return (try? JSONDecoder().decode([String: InAppHistoryEntry].self, from: data)) ?? [:]
    }

    func saveHistory(_ history: [String: InAppHistoryEntry]) {
        guard let data = try? JSONEncoder().encode(history) else { return }
        defaults.set(data, forKey: Self.historyKey)
    }

    /// The cached list belongs to one user; another user's never shows.
    func loadMessages(identity: String) -> [String: Any]? {
        guard let stored = defaults.dictionary(forKey: Self.messagesKey),
              stored["identity"] as? String == identity,
              let data = stored["json"] as? Data
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func saveMessages(_ json: [String: Any], identity: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        defaults.set(["identity": identity, "json": data], forKey: Self.messagesKey)
    }
}

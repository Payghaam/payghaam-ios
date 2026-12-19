import Foundation
import UIKit
import UserNotifications

/// Payghaam iOS SDK — direct APNs (no Firebase on iOS).
///
/// ```swift
/// Payghaam.shared.initialize(PayghaamConfig(
///     appId: "...", apiKey: "ek_client_...", baseUrl: "https://api.host"
/// ))
/// await Payghaam.shared.login(externalId: "user-123")
/// await Payghaam.shared.requestPushPermission()
/// ```
@MainActor
public final class Payghaam: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = Payghaam()

    private var config: PayghaamConfig?
    private var externalId: String?
    private var consentGiven = true
    /// Update tokens that arrived before `login()`. Keyed by activity handle so
    /// a push-to-start that races identify still lands after the user is known.
    private var pendingLiveActivityUpdateTokens: [String: (token: String, attributesType: String?)] = [:]
    private var currentToken: String?
    private let sessions = SessionTracker()
    private var foregroundObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var pendingTags: [String: Any?] = [:]
    private var tagDebounceTask: Task<Void, Never>?
    private let tagLock = NSLock()
    private let channelRegistry = ChannelRegistry()
    private lazy var identifyBatcher = IdentifyBatcher { [weak self] batch in
        guard let self else { return .skipped }
        return try await self.sendIdentify(batch)
    }

    /// Invoked when the user taps a notification, with the full APNs payload —
    /// your custom `data` keys plus Payghaam's own `ek_*` keys.
    ///
    /// Set this to route taps yourself:
    /// ```swift
    /// Payghaam.shared.onNotificationOpened = { payload in
    ///     if let target = payload["targetId"] as? String { router.open(target) }
    /// }
    /// ```
    /// If you leave it nil, the SDK opens `ek_url` (the campaign's deep link)
    /// itself. Registering a handler suppresses that — routing becomes yours,
    /// including the deep link, available as `payload["ek_url"]`.
    ///
    /// A tap that lands before this is set (a cold launch from a notification)
    /// is buffered and replayed on assignment, so it is never dropped.
    public var onNotificationOpened: (([String: Any]) -> Void)? {
        didSet {
            guard let handler = onNotificationOpened, let buffered = pendingOpened else { return }
            pendingOpened = nil
            handler(buffered)
        }
    }

    private var pendingOpened: [String: Any]?
    /// Whatever delegate was installed before us, so we don't silently break it.
    private weak var previousNotificationDelegate: UNUserNotificationCenterDelegate?

    public var isInitialized: Bool { config != nil }

    /// In-app messages. See `PayghaamInApp`.
    public private(set) lazy var inApp = PayghaamInApp(host: PayghaamInApp.Host(
        sync: { [weak self] in
            guard let self, self.canSend, let config = self.config else { throw URLError(.userAuthenticationRequired) }
            return try await ApiClient.syncInApp(config: config, externalId: self.externalId, anonymousId: self.anonymousId)
        },
        track: { [weak self] name, properties in
            guard let self, self.canSend, let config = self.config else { return }
            let externalId = self.externalId
            let anonymousId = self.anonymousId
            Task { try? await ApiClient.track(config: config, name: name, externalId: externalId, anonymousId: anonymousId, properties: properties) }
        },
        addTag: { [weak self] key, value in
            Task { try? await self?.addTag(key, value: value) }
        },
        removeTag: { [weak self] key in
            Task { try? await self?.removeTag(key) }
        },
        trackEvent: { [weak self] name, properties in
            Task { try? await self?.trackEvent(name, properties: properties) }
        },
        requestPush: { [weak self] in
            await self?.requestPushFromMessage()
        },
        pushGranted: {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            return status == .authorized || status == .provisional || status == .ephemeral
        },
        identityKey: { [weak self] in
            guard let self else { return "" }
            return self.externalId.map { "ext:\($0)" } ?? "anon:\(self.anonymousId)"
        }
    ))

    private var canSend: Bool {
        guard isInitialized else { return false }
        return !(config?.requireConsent == true && !consentGiven)
    }

    private var anonymousId: String = ""
    private var languageOverride: String?

    private override init() {
        super.init()
        externalId = UserDefaults.standard.string(forKey: "payghaam_external_id")
        currentToken = UserDefaults.standard.string(forKey: Self.pushTokenKey)
        languageOverride = UserDefaults.standard.string(forKey: Self.languageKey)
        if let stored = UserDefaults.standard.string(forKey: "payghaam_anonymous_id"), !stored.isEmpty {
            anonymousId = stored
        } else {
            let newId = UUID().uuidString.lowercased()
            anonymousId = newId
            UserDefaults.standard.set(newId, forKey: "payghaam_anonymous_id")
        }
    }

    /// Call once at app launch (e.g. AppDelegate / @main App init).
    public func initialize(_ config: PayghaamConfig) {
        setupCore(config)
        // Take over the delegate, but keep a reference to the incumbent and forward
        // to it — apps commonly set their own in AppDelegate, and silently dropping
        // it would break their existing notification handling.
        let existing = UNUserNotificationCenter.current().delegate
        if existing !== self { previousNotificationDelegate = existing }
        UNUserNotificationCenter.current().delegate = self
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.onForeground() }
            MainActor.assumeIsolated { self?.inApp.appWillEnterForeground() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.flushTags() }
            MainActor.assumeIsolated { self?.inApp.appDidEnterBackground() }
        }
        Task { await onForeground() }
        inApp.appLaunched()
    }

    /// The state [initialize] sets up, minus delegate/foreground-observer
    /// installation. Used directly by [persistBridgeConfig]: wrapper SDKs
    /// (Flutter, React Native) install their own `UNUserNotificationCenterDelegate`
    /// and own their own foreground/session timing on the Dart/JS side, so running
    /// this class's copy too would double-dispatch taps. See
    /// sdk-native-wrapper-design.md.
    private func setupCore(_ config: PayghaamConfig) {
        self.config = config
        consentGiven = !config.requireConsent
    }

    /// Tests only (internal, reached through `@testable import`). In a test
    /// bundle with no host app, `UNUserNotificationCenter.current()` throws, so
    /// `login()` could not be exercised at all.
    var pushPermissionForTesting: String?

    private func pushPermissionLabel() async -> String? {
        if let pushPermissionForTesting { return pushPermissionForTesting }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return "granted"
        case .denied: return "denied"
        default: return "unknown"
        }
    }

    private func pingDeviceContext(sessionStart: Bool = false) async {
        guard canSend, config != nil else { return }
        do {
            let countSession = sessionStart && sessions.noteForeground()
            let permission = await pushPermissionLabel()
            try await identifyBatcher.add(
                identity: currentIdentity,
                deviceContext: DeviceContext.collect(
                    sessionStart: countSession,
                    pushPermission: permission,
                    languageOverride: languageOverride
                )
            )
        } catch {
            // Best-effort device profile sync — but log so a bad API key /
            // identity-hash reject is visible when debugging "no subscriber".
            NSLog("[Payghaam] identify failed: \(error.localizedDescription)")
        }
    }

    /// Per-activity update tokens use their own route, so they cannot ride the
    /// login identify. The push token, Live Activity start token and session ping
    /// that used to be sent from here now go out inside `login()`'s one request.
    private func runPostLoginTasks() async {
        guard canSend else { return }
        let pendingUpdates = pendingLiveActivityUpdateTokens
        pendingLiveActivityUpdateTokens.removeAll()
        for (activityId, pending) in pendingUpdates {
            await registerLiveActivityUpdateToken(
                activityId: activityId,
                token: pending.token,
                attributesType: pending.attributesType
            )
        }
    }

    public func onForeground() async {
        try? await pingDeviceContext(sessionStart: true)
        // Drain anything queued while the device was offline.
        if let config { await OfflineQueue.flush(config: config) }
        refreshLiveActivitiesOnPushWake()
    }

    // MARK: - Live Activity push wake

    /// Re-attaches to running Live Activities after a remote notification may have
    /// started or updated one. Idempotent — safe on every push and foreground.
    ///
    /// The SDK calls this from its notification delegate and from `onForeground()`.
    /// Also forward AppDelegate background wakes:
    /// ```swift
    /// func application(_ application: UIApplication,
    ///                    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    ///                    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    ///     Payghaam.shared.handleRemoteNotification(userInfo, fetchCompletionHandler: completionHandler)
    /// }
    /// ```
    public func refreshLiveActivitiesOnPushWake() {
        if #available(iOS 16.1, *) {
            PayghaamLiveActivities.refreshAllDelayedRetry(reason: "push_wake")
        }
    }

    /// Background / silent push entry point. Refreshes Live Activity tokens, then
    /// reports `.newData` so iOS knows the wake was handled.
    public func handleRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        refreshLiveActivitiesOnPushWake()
        completionHandler(.newData)
    }

    /// Foreground or tapless delivery when no completion handler is required.
    public func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) {
        refreshLiveActivitiesOnPushWake()
    }

    public func login(externalId: String, identityHash: String? = nil) async throws {
        self.externalId = externalId
        ApiClient.identityHash = identityHash
        UserDefaults.standard.set(externalId, forKey: "payghaam_external_id")
        guard canSend, config != nil else { return }
        // One request for everything login used to send separately: the
        // anonymous→known link, the session ping, and the device push token
        // (attached in sendIdentify). Sent now rather than after the batching
        // window, because callers expect the link to be underway when this returns.
        do {
            let countSession = sessions.noteForeground()
            let permission = await pushPermissionLabel()
            await identifyBatcher.stage(
                identity: currentIdentity,
                deviceContext: DeviceContext.collect(
                    sessionStart: countSession,
                    pushPermission: permission,
                    languageOverride: languageOverride
                )
            )
            try await identifyBatcher.flush()
        } catch {
            NSLog("[Payghaam] login identify link failed: \(error.localizedDescription)")
        }
        Task { await runPostLoginTasks() }
        inApp.identityChanged()
    }

    public func logout() {
        externalId = nil
        ApiClient.identityHash = nil
        UserDefaults.standard.removeObject(forKey: "payghaam_external_id")
        let newId = UUID().uuidString.lowercased()
        anonymousId = newId
        UserDefaults.standard.set(newId, forKey: "payghaam_anonymous_id")
        let guest = currentIdentity
        // Batches carry the identity they were staged for, so whatever is pending
        // still goes to the user who is logging out.
        Task {
            await flushTags()
            _ = try? await identifyBatcher.flush()
            await handPushTokenToGuest(guest)
        }
        inApp.identityChanged()
    }

    /// The screen the user is on, for in-app messages limited to screens.
    public func trackScreen(_ name: String?) {
        inApp.setScreen(name)
    }

    public func getAnonymousId() -> String {
        return anonymousId
    }

    public func getExternalId() -> String? {
        return externalId
    }

    public func getPushToken() -> String? {
        return currentToken
    }

    public func setLanguage(_ language: String?) async throws {
        self.languageOverride = language
        if let language {
            UserDefaults.standard.set(language, forKey: Self.languageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.languageKey)
        }
        guard canSend, let config else { return }
        try await ApiClient.identify(
            config: config,
            externalId: externalId,
            anonymousId: anonymousId,
            language: language,
            deviceContext: DeviceContext.collect(languageOverride: language)
        )
    }

    public func addAlias(label: String, value: String) async throws {
        try await addAliases([label: value])
    }

    public func addAliases(_ aliases: [String: String]) async throws {
        guard canSend, let config else { return }
        try await ApiClient.addAliases(
            config: config,
            externalId: externalId,
            anonymousId: anonymousId,
            aliases: aliases
        )
    }

    public func removeAlias(_ label: String) async throws {
        try await removeAliases([label])
    }

    public func removeAliases(_ labels: [String]) async throws {
        guard canSend, let config else { return }
        for label in labels {
            try await ApiClient.removeAlias(
                config: config,
                label: label,
                externalId: externalId,
                anonymousId: anonymousId
            )
        }
    }

    public func addEmail(_ email: String) async throws {
        try await registerChannel(.email, token: email)
    }

    public func addSms(_ phone: String) async throws {
        try await registerChannel(.sms, token: phone)
    }

    public func removeEmail(_ email: String) async throws {
        try await removeChannel(.email, token: email)
    }

    public func removeSms(_ phone: String) async throws {
        try await removeChannel(.sms, token: phone)
    }

    public func trackEvent(_ name: String, properties: [String: Any]? = nil) async throws {
        guard canSend, let config else { return }
        // Before the network: a message triggered by this event should not wait
        // for the request, or fail to show because the device is offline.
        inApp.logEvent(name, properties: properties)
        try await ApiClient.track(
            config: config,
            name: name,
            externalId: externalId,
            anonymousId: anonymousId,
            properties: properties
        )
    }

    public func addTag(_ key: String, value: Any) async throws {
        try await addTags([key: value])
    }

    public func removeTag(_ key: String) async throws {
        try await removeTags([key])
    }

    public func removeTags(_ keys: [String]) async throws {
        var tags: [String: Any?] = [:]
        for key in keys {
            tags[key] = NSNull()
        }
        try await addTags(tags)
    }

    public func optOut() async throws {
        guard canSend, let config, let token = currentToken else { return }
        try await ApiClient.optOut(config: config, type: .iosPush, token: token)
    }

    public func optIn() async throws {
        guard canSend, let config, let token = currentToken else { return }
        try await ApiClient.optIn(config: config, type: .iosPush, token: token)
    }

    public func addTags(_ tags: [String: Any?]) async throws {
        guard canSend, let config else { return }
        tagLock.lock()
        for (k, v) in tags {
            pendingTags[k] = v
        }
        tagDebounceTask?.cancel()
        tagDebounceTask = Task { [weak self, config, externalId, anonymousId] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.executeFlushTags(config: config, externalId: externalId, anonymousId: anonymousId)
        }
        tagLock.unlock()
    }

    /// Flushes any pending debounced tags immediately.
    public func flushTags() async {
        guard let config else { return }
        await executeFlushTags(config: config, externalId: externalId, anonymousId: anonymousId)
    }

    private func executeFlushTags(config: PayghaamConfig, externalId: String?, anonymousId: String) async {
        tagLock.lock()
        tagDebounceTask?.cancel()
        tagDebounceTask = nil
        let tags = pendingTags
        pendingTags.removeAll()
        tagLock.unlock()

        guard !tags.isEmpty else { return }
        do {
            try await ApiClient.updateTags(
                config: config,
                externalId: externalId,
                anonymousId: anonymousId,
                tags: tags
            )
        } catch {
            // Only a permanent rejection reaches here: sendOrQueue already parks
            // retryable failures in the offline queue under the right path. This
            // used to re-queue the payload as "sdk/tags", which the drain sent to
            // /api/sdksdk/tags — a guaranteed 404 that existed only to be dropped.
            // A payload the server refuses will not be accepted on replay either.
            NSLog("[Payghaam] tag update rejected: \(error.localizedDescription)")
        }
    }

    /// An in-app button asking for push. iOS shows its own prompt only once;
    /// after a "no", asking again does nothing, so the button opens the app's
    /// notification settings instead of being a dead tap.
    func requestPushFromMessage() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .notDetermined:
            _ = await requestPushPermission()
        case .denied:
            let raw: String
            if #available(iOS 16.0, *) {
                raw = UIApplication.openNotificationSettingsURLString
            } else {
                raw = UIApplication.openSettingsURLString
            }
            if let url = URL(string: raw) { await UIApplication.shared.open(url) }
        default:
            break
        }
    }

    public func requestPushPermission() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .badge, .sound])
            if granted {
                await UIApplication.shared.registerForRemoteNotifications()
            }
            return granted
        } catch {
            return false
        }
    }

    /// Call from AppDelegate `didRegisterForRemoteNotificationsWithDeviceToken`.
    public func setDeviceToken(_ deviceToken: Data) async throws {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        try await registerPushToken(token)
    }

    public func registerPushToken(_ token: String) async throws {
        rememberPushToken(token)
        try await registerChannel(.iosPush, token: token)
    }

    // MARK: - Live Activities

    /// Push-to-start token (iOS 17.2+). Device-level, so it is registered as an
    /// ordinary subscription. Called by `PayghaamLiveActivities.observe`.
    ///
    /// Device-level subscription that can be registered even before login.
    public func registerLiveActivityStartToken(_ token: String) async {
        guard canSend, config != nil else { return }
        do {
            try await registerChannel(.iosLiveActivityStart, token: token)
            NSLog("[Payghaam] IOS_LIVE_ACTIVITY_START registered (\(token.prefix(12))…)")
            postNotificationOnMain(
                name: .payghaamLiveActivityStartToken,
                userInfo: ["ok": true, "tokenPrefix": String(token.prefix(12))]
            )
        } catch {
            NSLog("[Payghaam] IOS_LIVE_ACTIVITY_START register FAILED: \(error.localizedDescription)")
            postNotificationOnMain(
                name: .payghaamLiveActivityStartToken,
                userInfo: ["ok": false, "error": error.localizedDescription]
            )
        }
    }

    /// Per-activity update token. Re-posted whenever the system rotates it, so
    /// this is expected to be called many times for one activity.
    ///
    /// Returns `true` when the server accepted the token (or the offline queue
    /// accepted a retryable failure). `false` when skipped or permanently rejected.
    @discardableResult
    public func registerLiveActivityUpdateToken(
        activityId: String,
        token: String,
        attributesType: String?
    ) async -> Bool {
        guard canSend, let config else {
            NSLog(
                "[Payghaam] Live Activity update token skipped (SDK not initialized) "
                    + "activityId=\(activityId) — POST not attempted"
            )
            notifyUpdateToken(activityId: activityId, ok: false, token: token, error: "not initialized")
            return false
        }
        do {
            try await ApiClient.registerLiveActivityToken(
                config: config,
                externalId: externalId,
                anonymousId: anonymousId,
                activityId: activityId,
                token: token,
                attributesType: attributesType
            )
            NSLog("[Payghaam] Live Activity update token registered activityId=\(activityId) (\(token.prefix(12))…)")
            notifyUpdateToken(activityId: activityId, ok: true, token: token, error: nil)
            return true
        } catch {
            NSLog("[Payghaam] Live Activity update token register FAILED activityId=\(activityId): \(error.localizedDescription)")
            notifyUpdateToken(activityId: activityId, ok: false, token: token, error: error.localizedDescription)
            return false
        }
    }

    private func notifyUpdateToken(activityId: String, ok: Bool, token: String, error: String?) {
        var info: [String: Any] = [
            "activityId": activityId,
            "ok": ok,
            "tokenPrefix": String(token.prefix(12)),
        ]
        if let error { info["error"] = error }
        postNotificationOnMain(name: .payghaamLiveActivityUpdateToken, userInfo: info)
    }

    /// SwiftUI / host apps must receive SDK events on the main queue.
    private func postNotificationOnMain(name: Notification.Name, userInfo: [String: Any]) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil, userInfo: userInfo)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: name, object: nil, userInfo: userInfo)
            }
        }
    }

    /// Persist config for the Notification Service Extension (App Group).
    public func shareConfig(appGroup: String, apiBase: String, apiKey: String, externalId: String) {
        guard let defaults = UserDefaults(suiteName: appGroup) else { return }
        defaults.set(apiBase, forKey: "ek_api_base")
        defaults.set(apiKey, forKey: "ek_api_key")
        defaults.set(externalId, forKey: "ek_external_id")
    }

    /// The same device/locale snapshot the SDK sends on `identify` calls,
    /// exposed for wrapper SDKs so they don't need to reimplement it.
    ///
    /// Reports the language set with `setLanguage` rather than the phone's:
    /// wrappers send this snapshot on every profile sync, so the device locale
    /// here silently undid the user's choice on the server.
    public static func deviceContextSnapshot(pushPermission: String? = nil) -> [String: Any] {
        DeviceContext.collect(
            pushPermission: pushPermission,
            languageOverride: UserDefaults.standard.string(forKey: languageKey)
        )
    }

    public func reportPushReceipt(messageId: String, event: String, properties: [String: Any]? = nil) async {
        guard canSend, let config else { return }
        try? await ApiClient.reportReceipt(
            config: config,
            messageId: messageId,
            event: event,
            externalId: externalId,
            properties: properties
        )
    }

    // MARK: - Cross-platform wrapper support: raw API pass-through
    //
    // Phase 2 of the wrapper refactor (see sdk-native-wrapper-design.md §4.5):
    // sdks/flutter and sdks/react-native used to ship their own HTTP clients and
    // offline queues in Dart/JS. `trackEvent`/`addTags`/`reportPushReceipt` above
    // are already safe to call directly from a wrapper (no `initialize()`-only side
    // effects), so those are reused as-is; `identify` and a generic
    // `addSubscription` have no existing public equivalent, so those two are new
    // here. Requires `persistBridgeConfig` to have run first.

    /// Mirrors sdks/android's `Payghaam.persistBridgeConfig`. Sets up just enough
    /// state (`config`, `externalId`, identity hash) for the bridge pass-through
    /// methods to work, without installing a delegate/foreground observer — the
    /// wrapper already has its own. Safe to call repeatedly, e.g. once at wrapper
    /// `initialize()` (`externalId` nil) and again at `login()` (`externalId` set).
    /// Deliberately separate from `shareConfig(appGroup:...)` above — that method's
    /// job (NSE App-Group `UserDefaults`) is unrelated.
    public func persistBridgeConfig(
        apiKey: String,
        baseUrl: String,
        externalId: String? = nil,
        identityHash: String? = nil,
        anonymousId: String? = nil,
        language: String? = nil
    ) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        // Rebind whenever key/baseUrl actually changed, not just on first call —
        // the process can outlive a single init (e.g. Flutter hot restart).
        let needsCore =
            !isInitialized ||
            config?.apiKey != trimmedKey ||
            config?.baseUrl != trimmedBase
        if needsCore {
            setupCore(PayghaamConfig(appId: "", apiKey: trimmedKey, baseUrl: trimmedBase))
        }
        if let externalId {
            self.externalId = externalId
            UserDefaults.standard.set(externalId, forKey: "payghaam_external_id")
        }
        if let identityHash {
            ApiClient.identityHash = identityHash
        }
        if let anonymousId, !anonymousId.isEmpty {
            self.anonymousId = anonymousId
            UserDefaults.standard.set(anonymousId, forKey: "payghaam_anonymous_id")
        }
        if let language {
            self.languageOverride = language
            UserDefaults.standard.set(language, forKey: Self.languageKey)
        }
    }

    /// Clears the identity `persistBridgeConfig` set — call from a wrapper's
    /// `logout()`. `persistBridgeConfig` only ever *sets* `externalId` (so a
    /// repeated call can't accidentally wipe it); this is the explicit clear path.
    ///
    /// Pass the anonymous id the wrapper itself rotated to. Wrappers keep their
    /// own copy, and when each side minted its own at logout the two disagreed:
    /// whatever the guest did through native (push token, events) landed on one
    /// id, the wrapper's next login sent the other, and the server never merged
    /// the guest into the account. Without an id, one is minted here, as before.
    public func clearBridgeIdentity(anonymousId wrapperAnonymousId: String? = nil) {
        externalId = nil
        ApiClient.identityHash = nil
        UserDefaults.standard.removeObject(forKey: "payghaam_external_id")
        let newId = wrapperAnonymousId.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
        anonymousId = newId
        UserDefaults.standard.set(newId, forKey: "payghaam_anonymous_id")
        let guest = currentIdentity
        Task {
            _ = try? await identifyBatcher.flush()
            await handPushTokenToGuest(guest)
        }
    }

    /// Raw identify call — the wrapper's own device-context snapshot goes in `deviceContext`.
    ///
    /// Batched with channel registrations, so a wrapper's session ping and its
    /// push/email/SMS registrations at launch leave as one request.
    public func bridgeIdentify(deviceContext: [String: Any]? = nil) async throws {
        guard canSend, config != nil else { return }
        try await identifyBatcher.add(identity: currentIdentity, deviceContext: deviceContext ?? [:])
    }

    /// Generic channel subscription (push token, email, SMS) for the current user.
    /// Wrappers route every registration through here, so they get batching,
    /// unchanged-value skipping and queue supersession without their own copy.
    public func bridgeAddSubscription(type: SubscriptionType, token: String) async throws {
        if type == .iosPush { rememberPushToken(token) }
        try await registerChannel(type, token: token)
    }

    public func bridgeRemoveSubscription(type: SubscriptionType, token: String) async throws {
        try await removeChannel(type, token: token)
    }

    /// Wrappers own session timing (see `persistBridgeConfig`), so they start
    /// the in-app session themselves, after their own session-start logic.
    public func bridgeStartInAppSession() {
        inApp.startSession()
    }

    public func bridgeSetLanguage(_ language: String?) async throws {
        try await setLanguage(language)
    }

    public func bridgeAddAliases(_ aliases: [String: String]) async throws {
        try await addAliases(aliases)
    }

    public func bridgeRemoveAlias(_ label: String) async throws {
        try await removeAlias(label)
    }

    public func bridgeOptOut() async throws {
        try await optOut()
    }

    public func bridgeOptIn() async throws {
        try await optIn()
    }

    /// Drains anything the offline queue accumulated. Safe to call repeatedly.
    public func bridgeFlushQueue() async {
        guard let config else { return }
        await OfflineQueue.flush(config: config)
    }

    // MARK: - Batched identify and channel registration

    private static let pushTokenKey = "payghaam_push_token"
    static let languageKey = "payghaam_language"

    private var currentIdentity: IdentifyBatch.Identity {
        IdentifyBatch.Identity(externalId: externalId, anonymousId: anonymousId, language: languageOverride)
    }

    /// Move this device's push token off the user who just logged out, now.
    ///
    /// The server delivers to whichever profile holds the token. Logout used to
    /// change only the local identity, so the token stayed on the old user until
    /// the next session ping, and their notifications kept arriving on a phone
    /// they had signed out of, possibly in someone else's hands. An identify for
    /// the new guest carries the token (see `sendIdentify`), and the server moves
    /// it to that guest.
    ///
    /// Skipped when someone logged in again before this ran: their login request
    /// already carries the token to them, and sending this afterwards would pull
    /// it back to the guest. The same check repeats in `sendIdentify`, which
    /// attaches the token only to a batch for the current identity, in case a
    /// login arrives while this is waiting to send.
    private func handPushTokenToGuest(_ guest: IdentifyBatch.Identity) async {
        guard canSend, config != nil, currentToken != nil, currentIdentity == guest else { return }
        await identifyBatcher.stage(identity: guest, deviceContext: [:])
        _ = try? await identifyBatcher.flush()
    }

    /// Persisted so the session ping at cold launch — which runs before APNs
    /// hands the token over again — can still carry it.
    private func rememberPushToken(_ token: String) {
        currentToken = token
        UserDefaults.standard.set(token, forKey: Self.pushTokenKey)
    }

    /// Queue a channel for the next identify, unless exactly this value already
    /// reached the server for this user recently (see `ChannelRegistry`).
    @discardableResult
    private func registerChannel(_ type: SubscriptionType, token: String) async throws -> SendOutcome {
        guard canSend, config != nil else { return .skipped }
        let identity = currentIdentity
        if channelRegistry.isFresh(identity: identity.key, type: type.rawValue, token: token) {
            return .skipped
        }
        return try await identifyBatcher.add(
            identity: identity,
            channel: ["type": type.rawValue, "token": token]
        )
    }

    private func removeChannel(_ type: SubscriptionType, token: String) async throws {
        guard canSend, let config else { return }
        // A pending add must reach the server before the remove does; otherwise
        // add-then-remove within the batching window lands as remove-then-add and
        // the channel the user just removed comes back.
        _ = try? await identifyBatcher.flush()
        channelRegistry.forget(identity: currentIdentity.key, type: type.rawValue)
        try await ApiClient.removeSubscription(
            config: config,
            externalId: externalId,
            anonymousId: anonymousId,
            type: type,
            token: token
        )
    }

    private func sendIdentify(_ batch: IdentifyBatch) async throws -> SendOutcome {
        guard canSend, let config else { return .skipped }
        var channels = batch.channels
        // The device push token rides on every identify for the current user.
        // Delivery picks the endpoint with the newest `lastActiveAt`, and only a
        // registration bumps it; skipping unchanged tokens without this would let
        // a device registered once yesterday outrank the one in daily use. Only
        // for the current user: a batch flushed at logout belongs to someone who
        // no longer owns this device.
        let push = SubscriptionType.iosPush.rawValue
        if channels[push] == nil, batch.identity == currentIdentity, let token = currentToken {
            channels[push] = ["type": push, "token": token]
        }
        let subscriptions = channels.keys.sorted().compactMap { channels[$0] }
        let outcome = try await ApiClient.identify(
            config: config,
            externalId: batch.identity.externalId,
            anonymousId: batch.identity.anonymousId,
            language: batch.identity.language,
            deviceContext: batch.deviceContext.isEmpty ? nil : batch.deviceContext,
            subscriptions: subscriptions
        )
        // Only once the server has them: a queued request may yet be dropped.
        if outcome == .sent {
            channelRegistry.markSent(identity: batch.identity.key, subscriptions: subscriptions)
        }
        return outcome
    }

    // MARK: - UNUserNotificationCenterDelegate

    // Completion-handler form, NOT `async` — same swift-frontend IRGen crash
    // class as userNotificationCenter(_:didReceive:) below, just for this
    // method's signature/types instead. See the comment there for the full
    // explanation.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        Task {
            let data = notification.request.content.userInfo
            if let id = data["ek_message_id"] as? String {
                await reportPushReceipt(messageId: id, event: "delivered", properties: data as? [String: Any])
            }
            refreshLiveActivitiesOnPushWake()
            // An app that had its own delegate may want different presentation
            // options; defer to it when it has an opinion. `responds(to:)` first,
            // rather than relying on the optional-chained call to no-op safely —
            // if we handed `completionHandler` straight to a `prev?.method(...)`
            // that turns out to be unimplemented, nothing would ever call it.
            let selector = #selector(
                UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)
            )
            if let prev = previousNotificationDelegate, prev.responds(to: selector) {
                prev.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
            } else {
                completionHandler([.banner, .sound, .badge])
            }
        }
    }

    // Completion-handler form, NOT `async` — Swift 6.2.3's IRGen crashes
    // synthesizing the @objc bridging thunk for this specific delegate method
    // (userNotificationCenter(_:didReceive:)) whenever an async form of its
    // signature is used, on EITHER side: as this method's own declaration, or in
    // a call to `previousNotificationDelegate`'s async overload. (Crash signature:
    // reabstraction thunk mangled name mentioning UNNotificationResponse — a real
    // swift-frontend bug, not anything about this method's logic. willPresent
    // above uses a different signature/types and isn't affected.) Both sides
    // below stick to the completion-handler form to avoid the thunk entirely.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task {
            let data = response.notification.request.content.userInfo
            if let id = data["ek_message_id"] as? String {
                await reportPushReceipt(messageId: id, event: "opened", properties: data as? [String: Any])
            }
            refreshLiveActivitiesOnPushWake()

            let payload = (data as? [String: Any]) ?? [:]
            if let handler = onNotificationOpened {
                handler(payload)
            } else if let url = deepLinkURL(from: payload) {
                // No handler registered — open the campaign's deep link ourselves so
                // links work with zero integration code.
                _ = await UIApplication.shared.open(url)
            } else {
                // Nothing to act on yet. A cold launch runs this before the app has had
                // a chance to set onNotificationOpened, so hold the payload and replay
                // it if a handler shows up.
                pendingOpened = payload
            }

            // Let the app's own delegate see the tap too. Fire-and-forget: we don't
            // need to wait for it before calling our own completion handler.
            previousNotificationDelegate?.userNotificationCenter?(
                center, didReceive: response, withCompletionHandler: {}
            )

            completionHandler()
        }
    }

    /// `ek_url` as a URL, if the payload carries a usable one.
    private func deepLinkURL(from payload: [String: Any]) -> URL? {
        guard let raw = payload["ek_url"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return url
    }
}

import Foundation

public struct PayghaamConfig: Sendable {
    public let appId: String
    public let apiKey: String
    public let baseUrl: String
    public let requireConsent: Bool
    public let timeout: TimeInterval

    public init(
        appId: String,
        apiKey: String,
        baseUrl: String,
        requireConsent: Bool = false,
        timeout: TimeInterval = 15
    ) {
        self.appId = appId
        self.apiKey = apiKey
        self.baseUrl = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.requireConsent = requireConsent
        self.timeout = timeout
    }

    var apiRoot: String { "\(baseUrl)/api/sdk" }
}

public enum SubscriptionType: String, Sendable {
    case androidPush = "ANDROID_PUSH"
    case iosPush = "IOS_PUSH"
    case webPush = "WEB_PUSH"
    case email = "EMAIL"
    case sms = "SMS"
    /// Live Activity push-to-start token (iOS 17.2+). One per app install and
    /// shared across every ActivityAttributes type, so it behaves like an
    /// ordinary device endpoint — unlike the per-activity update tokens, which
    /// are registered through `registerLiveActivityToken` instead.
    case iosLiveActivityStart = "IOS_LIVE_ACTIVITY_START"
}

public struct PayghaamApiError: Error, LocalizedError {
    public let statusCode: Int
    public let body: String
    public var errorDescription: String? { "PayghaamApiError(\(statusCode)): \(body)" }
}

enum ApiClient {
    static var identityHash: String?

    @discardableResult
    static func identify(
        config: PayghaamConfig,
        externalId: String? = nil,
        anonymousId: String? = nil,
        language: String? = nil,
        aliases: [[String: String]]? = nil,
        deviceContext: [String: Any]? = nil,
        subscriptions: [[String: Any]]? = nil
    ) async throws -> SendOutcome {
        // Device context goes in first so the explicit fields win. It carries
        // the phone's own language, and when it was applied last it replaced
        // the language the user chose: a wrapper's profile sync landing a
        // second after setLanguage put the server back to the device locale.
        var body: [String: Any] = deviceContext ?? [:]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        if let language { body["language"] = language }
        if let aliases { body["aliases"] = aliases }
        // Every channel for this user rides the identify body: the server upserts
        // each one in the same transaction it uses for /sdk/subscriptions.
        if let subscriptions, !subscriptions.isEmpty { body["subscriptions"] = subscriptions }
        return try await post(config: config, path: "/users", body: body)
    }

    static func addSubscription(
        config: PayghaamConfig,
        externalId: String? = nil,
        anonymousId: String? = nil,
        type: SubscriptionType,
        token: String
    ) async throws {
        var body: [String: Any] = [
            "type": type.rawValue,
            "token": token,
        ]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        try await post(config: config, path: "/subscriptions", body: body)
    }

    static func removeSubscription(
        config: PayghaamConfig,
        externalId: String? = nil,
        anonymousId: String? = nil,
        type: SubscriptionType,
        token: String
    ) async throws {
        var body: [String: Any] = [
            "type": type.rawValue,
            "token": token,
        ]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        try await post(config: config, path: "/subscriptions/remove", body: body)
    }

    /// Report a per-activity Live Activity update token.
    ///
    /// Distinct from `addSubscription`: this token addresses one running
    /// activity rather than the device, and it rotates over that activity's
    /// life, so it is re-posted rather than registered once.
    static func registerLiveActivityToken(
        config: PayghaamConfig,
        externalId: String? = nil,
        anonymousId: String? = nil,
        activityId: String,
        token: String,
        attributesType: String?
    ) async throws {
        var body: [String: Any] = [
            "activityId": activityId,
            "token": token,
        ]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        if let attributesType { body["attributesType"] = attributesType }
        try await post(config: config, path: "/live-activities/tokens", body: body)
    }

    static func updateTags(
        config: PayghaamConfig,
        externalId: String? = nil,
        anonymousId: String? = nil,
        tags: [String: Any?]
    ) async throws {
        var body: [String: Any] = ["tags": tags]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        try await put(config: config, path: "/tags", body: body)
    }

    static func addAliases(
        config: PayghaamConfig,
        externalId: String? = nil,
        anonymousId: String? = nil,
        aliases: [String: String]
    ) async throws {
        let list = aliases.map { ["label": $0.key, "value": $0.value] }
        var body: [String: Any] = ["aliases": list]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        try await post(config: config, path: "/users", body: body)
    }

    static func removeAlias(
        config: PayghaamConfig,
        label: String,
        externalId: String? = nil,
        anonymousId: String? = nil
    ) async throws {
        var body: [String: Any] = ["label": label]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        try await post(config: config, path: "/aliases/remove", body: body)
    }

    static func optOut(
        config: PayghaamConfig,
        type: SubscriptionType,
        token: String
    ) async throws {
        let body: [String: Any] = [
            "type": type.rawValue,
            "token": token
        ]
        try await post(config: config, path: "/opt-out", body: body)
    }

    static func optIn(
        config: PayghaamConfig,
        type: SubscriptionType,
        token: String
    ) async throws {
        let body: [String: Any] = [
            "type": type.rawValue,
            "token": token
        ]
        try await post(config: config, path: "/opt-in", body: body)
    }

    static func track(
        config: PayghaamConfig,
        name: String,
        externalId: String? = nil,
        anonymousId: String? = nil,
        properties: [String: Any]? = nil
    ) async throws {
        var body: [String: Any] = ["name": name]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        if let properties { body["properties"] = properties }
        try await post(config: config, path: "/events", body: body)
    }

    static func reportReceipt(
        config: PayghaamConfig,
        messageId: String,
        event: String,
        externalId: String?,
        properties: [String: Any]?
    ) async throws {
        var body: [String: Any] = ["messageId": messageId, "event": event]
        if let externalId { body["externalId"] = externalId }
        if let properties { body["properties"] = properties }
        try await post(config: config, path: "/receipts", body: body)
    }

    // Fire-and-forget path: send now, or park in the offline queue on a
    // retryable failure so offline activity isn't lost.
    @discardableResult
    private static func post(config: PayghaamConfig, path: String, body: [String: Any]) async throws -> SendOutcome {
        try await sendOrQueue(config: config, method: "POST", path: path, body: body)
    }

    @discardableResult
    private static func put(config: PayghaamConfig, path: String, body: [String: Any]) async throws -> SendOutcome {
        try await sendOrQueue(config: config, method: "PUT", path: path, body: body)
    }

    /// Reports `.queued` rather than pretending a parked request was sent, so a
    /// channel is only remembered as registered once the server has it.
    private static func sendOrQueue(
        config: PayghaamConfig,
        method: String,
        path: String,
        body: [String: Any]
    ) async throws -> SendOutcome {
        do {
            try await request(config: config, method: method, path: path, body: body)
            await OfflineQueue.flush(config: config)
            return .sent
        } catch {
            guard OfflineQueue.isRetryable(error) else { throw error }
            OfflineQueue.enqueue(method: method, path: path, body: body)
            return .queued
        }
    }

    /// Direct request without queueing — used by OfflineQueue's drain.
    static func rawRequest(
        config: PayghaamConfig,
        method: String,
        path: String,
        body: [String: Any]
    ) async throws {
        try await request(config: config, method: method, path: path, body: body)
    }

    /// The in-app message list for one user. Never queued: an offline sync has
    /// nothing to replay later, and the SDK falls back to the cached list.
    static func syncInApp(
        config: PayghaamConfig,
        externalId: String?,
        anonymousId: String?
    ) async throws -> [String: Any] {
        var body: [String: Any] = [:]
        if let externalId { body["externalId"] = externalId }
        if let anonymousId { body["anonymousId"] = anonymousId }
        let data = try await requestData(config: config, method: "POST", path: "/in-app-messages/sync", body: body)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return json
    }

    private static func request(
        config: PayghaamConfig,
        method: String,
        path: String,
        body: [String: Any]
    ) async throws {
        _ = try await requestData(config: config, method: method, path: path, body: body)
    }

    private static func requestData(
        config: PayghaamConfig,
        method: String,
        path: String,
        body: [String: Any]
    ) async throws -> Data {
        guard let url = URL(string: config.apiRoot + path) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: config.timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue(config.apiKey, forHTTPHeaderField: "X-Api-Key")
        if let hash = identityHash {
            req.setValue(hash, forHTTPHeaderField: "X-Payghaam-Identity-Hash")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, res) = try await URLSession.shared.data(for: req)
        guard let http = res as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw PayghaamApiError(statusCode: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }
}

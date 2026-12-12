import Foundation

/// Result of handing a request to the transport.
enum SendOutcome: Equatable, Sendable {
    /// The server accepted it.
    case sent
    /// A retryable failure parked it in the offline queue; it will replay later.
    case queued
    /// Nothing was sent: the SDK is not initialised, consent is missing, or the
    /// value was already registered recently.
    case skipped
}

/// One identify request's worth of work for a single identity: device context
/// from session pings and login, plus channel registrations.
struct IdentifyBatch {
    struct Identity: Equatable {
        var externalId: String?
        var anonymousId: String
        var language: String?

        /// The id the server resolves this identity to — what channel
        /// registrations are remembered under.
        var key: String { externalId ?? "anon:\(anonymousId)" }
    }

    let identity: Identity
    var deviceContext: [String: Any] = [:]
    /// Keyed by subscription type: one email, one phone, one push token per
    /// device. The latest value for a type wins, so a burst of registrations
    /// collapses to what the app last asked for.
    var channels: [String: [String: Any]] = [:]

    var subscriptions: [[String: Any]] { channels.keys.sorted().compactMap { channels[$0] } }

    mutating func merge(deviceContext context: [String: Any]) {
        for (key, value) in context {
            if key == "sessionStart" {
                // A session start must survive the merge: overwriting it with a
                // later non-session ping would silently drop a counted session.
                let already = (deviceContext[key] as? Bool) == true
                deviceContext[key] = already || ((value as? Bool) == true)
            } else {
                deviceContext[key] = value
            }
        }
    }
}

/// Coalesces identify calls and channel registrations made close together into
/// one `POST /sdk/users` carrying a `subscriptions` array.
///
/// Why: registering email, SMS and push used to be one request each, and a
/// launch fired a session ping, a login identify and a push registration on top.
/// The identify endpoint already accepts every channel in one body, so anything
/// arriving inside `window` rides the same request.
///
/// The window is fixed from the first arrival, not reset by each new one, so a
/// steady trickle of calls cannot postpone the send indefinitely.
@MainActor
final class IdentifyBatcher {
    typealias Send = @MainActor (IdentifyBatch) async throws -> SendOutcome

    private let windowNanos: UInt64
    private let send: Send
    private var batch: IdentifyBatch?
    private var waiters: [CheckedContinuation<SendOutcome, Error>] = []
    private var timer: Task<Void, Never>?

    init(windowNanos: UInt64 = 250_000_000, send: @escaping Send) {
        self.windowNanos = windowNanos
        self.send = send
    }

    var hasPending: Bool { batch != nil }

    /// Stage work and wait for the request that carries it. Errors from that
    /// request propagate to every caller whose work was in it, so `addEmail`
    /// still throws on a 4xx exactly as it did when it was its own request.
    @discardableResult
    func add(
        identity: IdentifyBatch.Identity,
        deviceContext: [String: Any]? = nil,
        channel: [String: Any]? = nil
    ) async throws -> SendOutcome {
        await flushIfIdentityChanged(identity)
        // Stage and register the waiter in one synchronous step: with a suspension
        // between them, the window could fire and send the work without resuming
        // this caller, leaving it waiting forever.
        return try await withCheckedThrowingContinuation { continuation in
            stageNow(identity: identity, deviceContext: deviceContext, channel: channel)
            waiters.append(continuation)
        }
    }

    /// Stage work without waiting for it. Pair with `flush()` to send now.
    func stage(
        identity: IdentifyBatch.Identity,
        deviceContext: [String: Any]? = nil,
        channel: [String: Any]? = nil
    ) async {
        await flushIfIdentityChanged(identity)
        stageNow(identity: identity, deviceContext: deviceContext, channel: channel)
    }

    /// Never let one user's channels ride another user's request: a pending
    /// batch for a different identity (logout, login) goes out first.
    private func flushIfIdentityChanged(_ identity: IdentifyBatch.Identity) async {
        if let pending = batch, pending.identity != identity {
            _ = try? await flush()
        }
    }

    private func stageNow(
        identity: IdentifyBatch.Identity,
        deviceContext: [String: Any]?,
        channel: [String: Any]?
    ) {
        var next = batch ?? IdentifyBatch(identity: identity)
        if let deviceContext { next.merge(deviceContext: deviceContext) }
        if let channel, let type = channel["type"] as? String { next.channels[type] = channel }
        batch = next
        if timer == nil {
            let nanos = windowNanos
            timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled, let self else { return }
                // Detach, don't cancel: `flush()` cancels `timer`, and this task
                // *is* the timer. Cancelling it here cancels the URLSession request
                // the flush is about to make (NSURLErrorCancelled, -999), which is
                // retryable — so every batch would land in the offline queue.
                self.timer = nil
                _ = try? await self.flush()
            }
        }
    }

    /// Send whatever is pending now. Returns nil when nothing was pending.
    @discardableResult
    func flush() async throws -> SendOutcome? {
        timer?.cancel()
        timer = nil
        guard let current = batch else { return nil }
        // Detach before awaiting, so work staged during the request starts a
        // fresh batch instead of being lost when this one completes.
        batch = nil
        let pendingWaiters = waiters
        waiters = []
        do {
            let outcome = try await send(current)
            pendingWaiters.forEach { $0.resume(returning: outcome) }
            return outcome
        } catch {
            pendingWaiters.forEach { $0.resume(throwing: error) }
            throw error
        }
    }
}

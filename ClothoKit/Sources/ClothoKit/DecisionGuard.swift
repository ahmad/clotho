import Foundation

/// Accidental-tap/key guard and optimistic in-flight state for answering an agent's permission
/// requests (`agent.decide`). Shared by macOS (`AskBar`, `⌘P`, Overview) and iOS so a request that
/// just arrived or a pane that just became active can never be accidentally approved by a stray key
/// or tap in the first `0.5s`.
public struct DecisionGuard: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Ready to accept a decision (subject to `armedAt`).
        case idle
        /// A decision for `requestID` was sent and we are waiting on the daemon reply or next state.
        case sending(requestID: String, decision: PermissionDecision)
        /// The daemon rejected the request as `stale` (already answered elsewhere or retired).
        case stale(requestID: String)
        /// The send failed (e.g. disconnected); shows error until retry delay elapses.
        case failed(requestID: String, message: String, retryAt: Date)
    }

    /// How long a newly shown request or newly focused pane ignores decisions (default `0.5s`).
    public static let defaultSettleDelay: TimeInterval = 0.5
    /// How long a failed decision disables buttons before re-enabling retry.
    public static let defaultRetryDelay: TimeInterval = 3.0

    public private(set) var requestID: String?
    public private(set) var armedAt: Date = .distantPast
    public private(set) var phase: Phase = .idle

    public init() {}

    /// Call whenever the shown request changes (including to `nil`) or its containing surface becomes
    /// focused/key. Arms the settle window when the request ID changes or focus arrives on a live request.
    public mutating func show(requestID: String?, now: Date = Date(), settleDelay: TimeInterval = defaultSettleDelay) {
        if self.requestID == requestID {
            return
        }
        self.requestID = requestID
        self.phase = .idle
        if requestID != nil {
            self.armedAt = now.addingTimeInterval(max(0, settleDelay))
        } else {
            self.armedAt = .distantPast
        }
    }

    /// Re-arms the settle window when the view/window becomes key/focused while already showing a request,
    /// so a stray Cmd+Return / tap aimed at switching focus never accidentally approves a waiting request.
    public mutating func becameActive(now: Date = Date(), settleDelay: TimeInterval = defaultSettleDelay) {
        guard requestID != nil else { return }
        let until = now.addingTimeInterval(max(0, settleDelay))
        if until > armedAt { armedAt = until }
    }

    /// Whether the settle window is still active at `now`.
    public func isSettling(at now: Date = Date()) -> Bool {
        requestID != nil && now < armedAt
    }

    /// Remaining settle time in seconds (0 when armed).
    public func remainingSettle(at now: Date = Date()) -> TimeInterval {
        guard requestID != nil else { return 0 }
        return max(0, armedAt.timeIntervalSince(now))
    }

    /// Whether a decision can be sent right now for `requestID` (or the current request when nil).
    public func canDecide(requestID target: String? = nil, at now: Date = Date()) -> Bool {
        guard let current = requestID else { return false }
        if let target, target != current { return false }
        guard now >= armedAt else { return false }
        switch phase {
        case .idle:
            return true
        case .sending, .stale:
            return false
        case .failed(_, _, let retryAt):
            return now >= retryAt
        }
    }

    /// True if an attempt to decide for `requestID` succeeds in transitioning to `.sending`.
    /// Returns `false` if still settling, already in flight, stale, or for a different request.
    @discardableResult
    public mutating func beginDecision(requestID target: String, decision: PermissionDecision, now: Date = Date()) -> Bool {
        guard canDecide(requestID: target, at: now) else { return false }
        phase = .sending(requestID: target, decision: decision)
        return true
    }

    /// Records completion of an in-flight `agent.decide` call. Ignored if a newer request is now shown.
    public mutating func finishDecision(requestID target: String, error: Error?, now: Date = Date(),
                                        retryDelay: TimeInterval = defaultRetryDelay) {
        guard requestID == target else { return }
        guard let error else {
            // Keep `.sending` until the daemon's updated pane/agent event removes this request (or a new request appears).
            return
        }
        if (error as? BackendError)?.isStale == true {
            phase = .stale(requestID: target)
        } else {
            phase = .failed(requestID: target, message: error.localizedDescription,
                            retryAt: now.addingTimeInterval(max(0, retryDelay)))
        }
    }

    /// Clears a transient failure once `retryAt` has passed so controls return to `.idle`.
    public mutating func clearExpiredFailure(at now: Date = Date()) {
        if case .failed(_, _, let retryAt) = phase, now >= retryAt {
            phase = .idle
        }
    }

    /// Resets the guard completely.
    public mutating func reset() {
        requestID = nil
        armedAt = .distantPast
        phase = .idle
    }
}

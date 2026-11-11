// Pure policy for one DJI-initiated WeType dictation session.
//
// Lifecycle: waiting (for WeType's recording assertion) -> recording -> arming
// (Karabiner deadline IPC in flight) -> ready (one-shot send window) -> done.
// WeType holds the recording power assertion until it has delivered the final
// text, so its release is the "dictation closed" signal.
// The shell (main.swift) samples the system, feeds events in, and executes the
// returned effects in order. Nothing here touches the OS.

enum Timing {
    /// How long a fresh watcher waits for WeType to take its recording assertion.
    static let assertionAppearTimeoutMs: Int64 = 3_000
    /// Length of the send window that starts once the deadline is armed.
    static let sendWindowMs: Int64 = 4_000
    /// After a normal insertion WeType's voice panel collapses and orders out
    /// within ~0.3 s (its 0.3 s hide animation); a clipboard toast or an error
    /// tip keeps the same panel on screen for seconds. A panel still visible
    /// this long after the release means nothing was inserted.
    static let panelSettleMs: Int64 = 500
}

struct Sample: Equatable {
    var nowMs: Int64
    /// nil when the assertion query itself failed.
    var assertionHeld: Bool?
    var weTypeAlive: Bool
    var frontmostPid: Int32?
    /// Whether WeType's voice panel is on screen; nil when unknown or not sampled.
    var voicePanelVisible: Bool? = nil
}

enum Event: Equatable {
    case tick(Sample)
    case armResult(ok: Bool)
    /// The user pressed Esc, Enter or the DJI send: stop this session.
    case dismissRequested
    case appActivated(pid: Int32, nowMs: Int64)
}

enum EndReason: String, Equatable {
    case noAssertion
    case queryFailed
    case weTypeGone
    case focusChanged
    case armFailed
    case expired
    case dismissed
    case cancelled
    case newDictation
    case nothingInserted
}

enum Effect: Equatable {
    /// Set the Karabiner deadline to `expiryMs` and report back with `.armResult`.
    case armDeadline(expiryMs: Int64)
    /// Let another watcher start; this session no longer tracks an assertion.
    case releaseLock
    case showReady(expiryMs: Int64)
    /// Zero the Karabiner deadline (only emitted before this session's expiry).
    case clearDeadline
    /// Hide any HUD and exit.
    case finish(EndReason)
}

enum Phase: Equatable {
    case waiting(untilMs: Int64)
    case recording
    case arming(expiryMs: Int64, panelCheckFromMs: Int64)
    case ready(expiryMs: Int64, panelCheckFromMs: Int64)
    case done(EndReason)
}

struct Session {
    /// Frontmost app when recording began; readiness is bound to it. Captured at
    /// the assertion, not at watcher start, so a switch before speaking still counts.
    private(set) var originPid: Int32?
    private(set) var phase: Phase

    init(nowMs: Int64) {
        self.phase = .waiting(untilMs: nowMs + Timing.assertionAppearTimeoutMs)
    }

    mutating func handle(_ event: Event) -> [Effect] {
        switch (phase, event) {
        case let (.waiting(untilMs), .tick(s)):
            guard let held = s.assertionHeld else { return end(.queryFailed) }
            guard s.weTypeAlive else { return end(.weTypeGone) }
            if held {
                originPid = s.frontmostPid
                phase = .recording
                return []
            }
            return s.nowMs >= untilMs ? end(.noAssertion) : []

        case let (.recording, .tick(s)):
            guard let held = s.assertionHeld else { return end(.queryFailed) }
            guard s.weTypeAlive else { return end(.weTypeGone) }
            if held { return [] }
            guard let origin = originPid, s.frontmostPid == origin else { return end(.focusChanged) }
            let expiry = s.nowMs + Timing.sendWindowMs
            phase = .arming(expiryMs: expiry, panelCheckFromMs: s.nowMs + Timing.panelSettleMs)
            return [.armDeadline(expiryMs: expiry)]

        case let (.arming(expiryMs, checkFrom), .armResult(ok)):
            guard ok else { return end(.armFailed) }
            phase = .ready(expiryMs: expiryMs, panelCheckFromMs: checkFrom)
            return [.releaseLock, .showReady(expiryMs: expiryMs)]

        case let (.ready(expiryMs, checkFrom), .tick(s)):
            if s.nowMs >= expiryMs { return end(.expired) }
            guard let held = s.assertionHeld else { return revoke(.queryFailed, nowMs: s.nowMs, expiryMs: expiryMs) }
            guard s.weTypeAlive else { return revoke(.weTypeGone, nowMs: s.nowMs, expiryMs: expiryMs) }
            if held { return revoke(.newDictation, nowMs: s.nowMs, expiryMs: expiryMs) }
            if s.nowMs >= checkFrom, s.voicePanelVisible == true {
                return revoke(.nothingInserted, nowMs: s.nowMs, expiryMs: expiryMs)
            }
            return []

        case let (.ready(expiryMs, _), .appActivated(pid, nowMs)):
            return pid == originPid ? [] : revoke(.focusChanged, nowMs: nowMs, expiryMs: expiryMs)

        case (.ready, .dismissRequested):
            // Karabiner already zeroed the deadline in the same manipulator.
            return end(.dismissed)

        case (.waiting, .dismissRequested), (.recording, .dismissRequested):
            // Esc while dictating: WeType discards the capture and releases its
            // assertion, which must not read as a finished dictation.
            return end(.cancelled)

        default:
            // Focus during recording is checked at release; nothing reopens a
            // finished session.
            return []
        }
    }

    private mutating func end(_ reason: EndReason) -> [Effect] {
        phase = .done(reason)
        return [.finish(reason)]
    }

    /// Withdraw readiness. After expiry Karabiner has already let the deadline
    /// lapse and a newer session may own the variable, so leave it alone.
    private mutating func revoke(_ reason: EndReason, nowMs: Int64, expiryMs: Int64) -> [Effect] {
        guard nowMs < expiryMs else { return end(.expired) }
        return [.clearDeadline] + end(reason)
    }
}

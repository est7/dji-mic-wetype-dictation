// Policy tests for Session. Build and run with `build.sh test`.

import Foundation

var failures = 0

func expect<T: Equatable>(_ actual: T, _ expected: T, _ what: String, line: Int = #line) {
    guard actual != expected else { return }
    failures += 1
    print("FAIL line \(line): \(what)\n  expected: \(expected)\n  actual:   \(actual)")
}

let origin: Int32 = 100
let t0: Int64 = 1_800_000_000_000

func sample(_ now: Int64, held: Bool?, alive: Bool = true, front: Int32? = origin) -> Event {
    .tick(Sample(nowMs: now, assertionHeld: held, weTypeAlive: alive, frontmostPid: front))
}

/// Session that has seen the assertion appear and is recording.
func recording() -> Session {
    var s = Session(nowMs: t0)
    _ = s.handle(sample(t0 + 50, held: true))
    return s
}

/// Session in the send window, armed at t0 + 1000.
func ready() -> Session {
    var s = recording()
    _ = s.handle(sample(t0 + 1_000, held: false))
    _ = s.handle(.armResult(ok: true))
    return s
}
let readyExpiry = t0 + 1_000 + Timing.sendWindowMs

// MARK: waiting

do {
    var s = Session(nowMs: t0)
    expect(s.handle(sample(t0 + 10, held: false)), [], "no assertion yet keeps waiting")
    expect(s.handle(sample(t0 + Timing.assertionAppearTimeoutMs, held: false)), [.finish(.noAssertion)],
           "assertion never appearing ends the watch without arming")
}
do {
    var s = Session(nowMs: t0)
    expect(s.handle(sample(t0 + 10, held: nil)), [.finish(.queryFailed)], "query error while waiting fails closed")
}

// MARK: recording -> arming (no premature Enter)

do {
    var s = recording()
    for i in 1...200 {
        expect(s.handle(sample(t0 + Int64(i) * 25, held: true)), [], "held assertion never arms (tick \(i))")
    }
    expect(s.handle(sample(t0 + 60_000, held: true)), [], "arbitrarily long recording never arms")
    expect(s.handle(.appActivated(pid: 7, nowMs: t0 + 60_001)), [], "focus is judged at release, not mid-recording")
    expect(s.phase, .recording, "still recording")
}
do {
    var s = recording()
    expect(s.handle(.cancelRequested), [.finish(.cancelled)], "Esc while recording cancels the session")
    expect(s.handle(sample(t0 + 2_000, held: false)), [], "the release WeType makes after Esc never arms")
}
do {
    var s = Session(nowMs: t0)
    expect(s.handle(.cancelRequested), [.finish(.cancelled)], "Esc before recording starts cancels too")
}
do {
    var s = recording()
    expect(s.handle(.dismissRequested), [], "a late send-window dismiss does not kill the next dictation's watcher")
    expect(s.phase, .recording, "still recording after a stray dismiss")
}
do {
    var s = recording()
    expect(s.handle(sample(t0 + 2_000, held: false)), [.armDeadline(expiryMs: t0 + 2_000 + Timing.sendWindowMs)],
           "release in the original app arms an absolute deadline")
}
do {
    var s = recording()
    expect(s.handle(sample(t0 + 2_000, held: false, front: 7)), [.finish(.focusChanged)], "release in another app never arms")
}
do {
    var s = Session(nowMs: t0)
    _ = s.handle(sample(t0 + 10, held: false, front: origin))  // watcher starts in the original app
    _ = s.handle(sample(t0 + 50, held: true, front: 7))        // user switched before recording began
    expect(s.handle(sample(t0 + 2_000, held: false, front: 7)), [.armDeadline(expiryMs: t0 + 2_000 + Timing.sendWindowMs)],
           "readiness binds to the app where recording began, even after a switch while waiting")
    expect(s.handle(.armResult(ok: true)), [.releaseLock, .showReady(expiryMs: t0 + 2_000 + Timing.sendWindowMs)], "armed")
    expect(s.handle(.appActivated(pid: origin, nowMs: t0 + 2_100)), [.clearDeadline, .finish(.focusChanged)],
           "the watcher-start app is not the origin")
}
do {
    var s = Session(nowMs: t0)
    _ = s.handle(sample(t0 + 50, held: true, front: nil))
    expect(s.handle(sample(t0 + 2_000, held: false, front: nil)), [.finish(.focusChanged)], "unknown origin app never arms")
}
do {
    var s = recording()
    expect(s.handle(sample(t0 + 2_000, held: false, alive: false)), [.finish(.weTypeGone)], "WeType exit never arms")
}
do {
    var s = recording()
    expect(s.handle(sample(t0 + 2_000, held: nil)), [.finish(.queryFailed)], "query error at release fails closed")
}

// MARK: arming -> ready

do {
    var s = recording()
    _ = s.handle(sample(t0 + 1_000, held: false))
    expect(s.handle(.armResult(ok: false)), [.finish(.armFailed)], "unacknowledged deadline shows no ready HUD")
}
do {
    var s = recording()
    _ = s.handle(sample(t0 + 1_000, held: false))
    expect(s.handle(.armResult(ok: true)), [.releaseLock, .showReady(expiryMs: readyExpiry)],
           "lock is released exactly once, before the ready HUD")
    expect(s.handle(sample(t0 + 1_025, held: false)), [], "quiet ready tick does nothing")
}

// MARK: ready

do {
    var s = ready()
    expect(s.handle(sample(readyExpiry, held: false)), [.finish(.expired)], "timeout dismisses without touching the deadline")
    expect(s.handle(sample(readyExpiry + 25, held: true)), [], "finished session ignores a later dictation")
}
do {
    var s = ready()
    expect(s.handle(.dismissRequested), [.finish(.dismissed)], "Karabiner-consumed send or Enter/Esc only hides the HUD")
}
do {
    var s = ready()
    expect(s.handle(.appActivated(pid: 7, nowMs: t0 + 2_000)), [.clearDeadline, .finish(.focusChanged)],
           "app switch revokes readiness")
}
do {
    var s = ready()
    expect(s.handle(.appActivated(pid: origin, nowMs: t0 + 2_000)), [], "re-activating the origin app keeps readiness")
}
do {
    var s = ready()
    expect(s.handle(.appActivated(pid: 7, nowMs: readyExpiry + 1)), [.finish(.expired)],
           "late revoke must not clear a deadline a newer session may own")
}
do {
    var s = ready()
    expect(s.handle(sample(t0 + 2_000, held: true)), [.clearDeadline, .finish(.newDictation)],
           "new WeType dictation revokes readiness")
}
do {
    var s = ready()
    expect(s.handle(sample(t0 + 2_000, held: false, alive: false)), [.clearDeadline, .finish(.weTypeGone)],
           "WeType exit/restart revokes readiness")
}
do {
    var s = ready()
    expect(s.handle(sample(t0 + 2_000, held: nil)), [.clearDeadline, .finish(.queryFailed)],
           "query error during ready fails closed")
}

// MARK: settling: arm only once WeType's panel has closed

func release(_ now: Int64, panel visible: Bool?, held: Bool = false) -> Event {
    .tick(Sample(nowMs: now, assertionHeld: held, weTypeAlive: true, frontmostPid: origin, voicePanelVisible: visible))
}
let releaseAt = t0 + 1_000
do {
    var s = recording()
    expect(s.handle(release(releaseAt, panel: true)), [], "panel still closing at release: not armed yet")
    expect(s.handle(release(releaseAt + 150, panel: false)), [.armDeadline(expiryMs: releaseAt + 150 + Timing.sendWindowMs)],
           "arms as soon as the panel has closed (normal insertion)")
}
do {
    var s = recording()
    expect(s.handle(release(releaseAt, panel: true)), [], "panel up at release")
    expect(s.handle(release(releaseAt + Timing.panelSettleMs - 1, panel: true)), [], "still within settle time")
    expect(s.handle(release(releaseAt + Timing.panelSettleMs, panel: true)), [.finish(.nothingInserted)],
           "clipboard toast or error tip: never armed, no chime, no HUD")
}
do {
    var s = recording()
    _ = s.handle(release(releaseAt, panel: true))
    expect(s.handle(release(releaseAt + 100, panel: true, held: true)), [], "a new dictation during settling is followed")
    expect(s.phase, .recording, "back to recording")
}
do {
    var s = recording()
    _ = s.handle(release(releaseAt, panel: true))
    expect(s.handle(.cancelRequested), [.finish(.cancelled)], "Esc while the panel closes cancels")
}

if failures > 0 {
    print("\(failures) failure(s)")
    exit(1)
}
print("all session policy tests passed")

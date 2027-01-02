// SPDX-License-Identifier: BSD-2-Clause-Patent
import CoreGraphics
import Foundation

// Called only for devices advertising a keyboard HID collection.
func isExternalKeyboard(transport: String, product: String, vendor: Int, device: Int) -> Bool {
    // The touch injector itself advertises a USB keyboard.
    if (vendor == 0x1af4 && device == 0x4b42) || product == "Elden Virtual Keyboard" { return false }
    if vendor == 0x22d9 && device == 0x3869 { return true } // detachable cover
    let bus = transport.lowercased()
    return bus.hasPrefix("bluetooth") || bus == "usb" || bus == "ble"
}

// Auto-opened windows follow focus. A manually opened keyboard stays pinned,
// and a dismissed one stays down until focus moves to a different control.
struct FocusPolicy<Element: Equatable> {
    enum Action { case show, hide, none }
    private var current: Element?
    private var dismissed: Element?
    private(set) var automatic = false
    private var missed = 0
    private var timeouts = 0

    // A fallback shown before permission is granted must never become pinned.
    // Manual mode (!auto) and explicit --show still open even with an external keyboard.
    mutating func launch(auto: Bool, trusted: Bool, arguments: [String], external: Bool = false) -> Action {
        if arguments.contains("--background") { return .none }
        if !auto || arguments.contains("--show") { return .show }
        if trusted || external { return .none }
        automatic = true
        return .show
    }

    mutating func manualHide() {
        dismissed = current
        automatic = false
    }
    func isDismissed(_ element: Element) -> Bool {
        dismissed == element
    }
    mutating func clearDismissedForRetap() {
        dismissed = nil
    }
    mutating func suspendAutomatic() -> Action {
        let close = automatic
        automatic = false
        missed = 0
        timeouts = 0
        return close ? .hide : .none
    }
    mutating func reset() -> Action {
        let close = automatic
        self = Self()
        return close ? .hide : .none
    }
    // A slow app is not evidence that the user left a dismissed editor.
    mutating func unavailable() -> Action {
        timeouts += 1
        guard timeouts >= 4, automatic else { return .none }
        automatic = false
        return .hide
    }
    mutating func update(_ field: Element?, visible: Bool) -> Action {
        timeouts = 0
        guard let field else {
            // Debounce closing a visible panel, not re-entering a dismissed field.
            dismissed = nil
            current = nil
            missed += 1
            return missed >= 2 ? reset() : .none
        }
        missed = 0
        if current != field { dismissed = nil }
        current = field
        guard !visible, dismissed != field else { return .none }
        automatic = true
        return .show
    }
}

// Only a short press followed by release can dismiss a retained chat editor.
struct EditorTap {
    private var down: CGPoint?
    mutating func start(_ point: CGPoint) { down = point }
    mutating func cancel() { down = nil }
    mutating func moved(_ point: CGPoint) {
        if let down, hypot(point.x-down.x, point.y-down.y) > 12 { cancel() }
    }
    mutating func finish(_ point: CGPoint) -> Bool {
        moved(point)
        defer { cancel() }
        return down != nil
    }
}

/// Lenient touch tap detector used only when the keyboard is hidden and the user
/// taps a manually dismissed input box to reopen it. Tolerates natural touchscreen
/// finger roll (up to 28pt) and handles mouse-up even if mouse-down was not delivered,
/// while rejecting explicit cancellations and scroll/drag gestures beyond `maxDrift`.
struct ReopenTap {
    private var down: CGPoint?
    private var dragged = false
    private var cancelled = false
    let maxDrift: CGFloat

    init(maxDrift: CGFloat = 28) {
        self.maxDrift = maxDrift
    }

    mutating func start(_ point: CGPoint) {
        down = point
        dragged = false
        cancelled = false
    }

    mutating func cancel() {
        down = nil
        dragged = false
        cancelled = true
    }

    mutating func moved(_ point: CGPoint) {
        if let down, hypot(point.x - down.x, point.y - down.y) > maxDrift {
            dragged = true
        }
    }

    mutating func finish(_ point: CGPoint, requireStart: Bool = false) -> Bool {
        moved(point)
        let accepted = !dragged && !cancelled && (!requireStart || down != nil)
        down = nil
        dragged = false
        cancelled = false
        return accepted
    }
}

/// Returns true when an ancestor AX container is a compact input box wrapper
/// (e.g. a padded chat composer `AXGroup`/`AXScrollArea` around a single-line editable leaf)
/// rather than a full page or window.
func isCompactEditorContainer(role: String?, frame: CGRect?, maxHeight: CGFloat = 320) -> Bool {
    guard let role, ["AXGroup", "AXScrollArea", "AXTextArea", "AXTextField"].contains(role),
          let frame, frame.width > 0, frame.height > 0, frame.height <= maxHeight else {
        return false
    }
    return true
}

/// Bounds compact-ancestor retap matches to the composer padding near the actual editor frame
/// so tapping blank space elsewhere inside a short form never reopens a dismissed keyboard.
func isPointNearEditorForCompactContainer(_ point: CGPoint, editorFrame: CGRect?,
                                          containerFrame: CGRect?, margin: CGFloat = 24) -> Bool {
    guard let editorFrame, !editorFrame.isEmpty, let containerFrame, containerFrame.contains(point) else {
        return false
    }
    return editorFrame.insetBy(dx: -margin, dy: -margin).contains(point)
}

/// Resolves global AppKit and CoreGraphics screen coordinates for an NSEvent, preferring
/// direct-touch / event-carried coordinates over `NSEvent.mouseLocation` (which stays stale
/// under macOS direct touch).
func resolveGlobalEventPoints(cgLocation: CGPoint?, eventLocation: CGPoint,
                              mouseLocation: CGPoint, primaryMaxY: CGFloat) -> (appKit: CGPoint, cg: CGPoint) {
    if let cg = cgLocation, cg != .zero {
        return (CGPoint(x: cg.x, y: primaryMaxY - cg.y), cg)
    }
    if eventLocation != .zero {
        return (eventLocation, CGPoint(x: eventLocation.x, y: primaryMaxY - eventLocation.y))
    }
    return (mouseLocation, CGPoint(x: mouseLocation.x, y: primaryMaxY - mouseLocation.y))
}

/// Evaluates whether a screen click point belongs to the focused editor.
/// Uses the element's AX frame (expanded by `margin`) when available, and otherwise falls back
/// to an explicit AX hit-test callback. Never treats an unresolvable frame as a hit.
func matchesRetapPoint(_ pt: CGPoint, frame: CGRect?, margin: CGFloat = 10, fallbackHit: () -> Bool) -> Bool {
    if let rect = frame {
        return rect.insetBy(dx: -margin, dy: -margin).contains(pt)
    }
    return fallbackHit()
}

/// Tracks pending clicks on a manually dismissed editor using monotonic sequence numbers
/// and completion-time expiry validation so stale async AX probes never consume a newer click
/// or reopen the keyboard after expiry.
struct RetapTracker<Element: Equatable> {
    struct Candidate: Equatable, Sendable {
        let seq: UInt64
        let point: CGPoint
        let expiresAt: TimeInterval
    }

    private(set) var nextSeq: UInt64 = 0
    private(set) var pending: Candidate?

    @discardableResult
    mutating func recordClick(at point: CGPoint, now: TimeInterval, ttl: TimeInterval = 0.35) -> Candidate {
        nextSeq &+= 1
        let candidate = Candidate(seq: nextSeq, point: point, expiresAt: now + ttl)
        pending = candidate
        return candidate
    }

    mutating func clear() {
        pending = nil
    }

    /// Returns the active unexpired candidate to feed into an async AX probe, clearing if expired.
    mutating func activeCandidate(now: TimeInterval) -> Candidate? {
        guard let candidate = pending else { return nil }
        if now > candidate.expiresAt {
            pending = nil
            return nil
        }
        return candidate
    }

    // A missing frame and a failed hit test do not prove an outside tap.
    mutating func consumeOutside(_ candidate: Candidate, now: TimeInterval) -> Bool {
        guard activeCandidate(now: now)?.seq == candidate.seq else { return false }
        clear()
        return true
    }

    /// Validates an async probe result on the main actor before clearing dismissed state.
    /// Re-verifies sequence match, expiry, hit confirmation, and dismissed element identity.
    /// Never clears a newer pending click when an older probe completes late.
    mutating func consumeIfValid(candidate: Candidate, hitEditor: Bool, sampled: Element,
                                 policy: FocusPolicy<Element>, now: TimeInterval) -> Bool {
        guard let current = pending, current.seq == candidate.seq else { return false }
        if now > current.expiresAt {
            pending = nil
            return false
        }
        guard hitEditor else { return false }
        // Once an automatic editor was hit, a later frame change cannot turn it into an outside tap.
        let reopen = policy.isDismissed(sampled)
        if policy.automatic || reopen { pending = nil }
        return reopen
    }
}

// Track lock-screen auto-open separately from manual lock-pill opens so
// connecting an external keyboard while locked hides only the automatic panel.
struct LockPanelPolicy {
    private(set) var openedForLock = false
    private(set) var autoOpened = false

    mutating func lock(external: Bool, visible: Bool) -> Bool {
        guard !external && !visible else { return false }
        openedForLock = true
        autoOpened = true
        return true
    }

    mutating func manualTap() {
        openedForLock = true
        autoOpened = false
    }

    mutating func hide() {
        autoOpened = false
    }

    mutating func externalConnected(locked: Bool) -> Bool {
        guard locked && autoOpened else { return false }
        autoOpened = false
        return true
    }

    mutating func unlock() -> Bool {
        let close = openedForLock
        openedForLock = false
        autoOpened = false
        return close
    }
}

/// Tracks virtual and system Caps Lock transitions cleanly (adapted from iDroid #5458):
/// drops repeated downs while Caps Lock is held, synchronizes external/system Caps Lock LED state,
/// and avoids double-inserting Shift when OS Caps Lock is already active.
struct CapsLockTracker: Equatable {
    private(set) var virtualOn = false
    private(set) var systemOn = false
    private(set) var keyHeld = false

    var effectiveOn: Bool { virtualOn || systemOn }

    /// Handle a Caps Lock key press. Drops repeats while held; returns true if state changed.
    @discardableResult
    mutating func pressDown(isRepeat: Bool = false) -> Bool {
        guard !isRepeat && !keyHeld else { return false }
        keyHeld = true
        virtualOn.toggle()
        return true
    }

    mutating func release() {
        keyHeld = false
    }

    mutating func resetVirtual() {
        virtualOn = false
        keyHeld = false
    }

    /// Synchronize observed OS alphaShift state (e.g. from a physical keyboard).
    /// Returns true if effective display state changed.
    @discardableResult
    mutating func syncSystemCapsLock(_ active: Bool) -> Bool {
        let before = effectiveOn
        if systemOn && !active {
            // Physical keyboard turned OS Caps Lock off: clear virtual latch too so LED turns off cleanly.
            virtualOn = false
        }
        systemOn = active
        return effectiveOn != before
    }

    /// Whether the virtual keyboard should add `.maskShift` to an alphabetic key tap.
    /// Never double-shift when OS Caps Lock is already active or when a shortcut modifier is held.
    func shouldInsertShiftForLetter(explicitShift: Bool, hasShortcutModifier: Bool) -> Bool {
        virtualOn && !systemOn && !explicitShift && !hasShortcutModifier
    }
}

/// Splits committed Unicode text into safe CGEvent UTF-16 chunks (<= 16 code units, strictly
/// under macOS's 20-UniChar CGEventKeyboardSetUnicodeString buffer cap), normalizing CRLF
/// so Return is never emitted twice and never splitting UTF-16 surrogate pairs (iDroid #2850/#5291).
enum UnicodeTextChunker {
    static let defaultMaxUTF16Units = 16

    static func chunks(of text: String, maxUnits: Int = defaultMaxUTF16Units) -> [[UInt16]] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let units = Array(normalized.utf16)
        guard !units.isEmpty else { return [] }
        let limit = max(2, maxUnits) // need at least 2 units to keep a surrogate pair intact
        var out: [[UInt16]] = []
        var i = 0
        while i < units.count {
            var end = min(i + limit, units.count)
            if end < units.count {
                let last = units[end - 1]
                // High surrogate (0xD800...0xDBFF) must stay paired with its trailing low surrogate.
                if last >= 0xD800 && last <= 0xDBFF {
                    end -= 1
                }
            }
            if end == i {
                // Edge case: degenerate limit; take 2 units if available.
                end = min(i + 2, units.count)
            }
            out.append(Array(units[i..<end]))
            i = end
        }
        return out
    }
}

/// Event-driven focus cadence policy: replaces unconditional 150 ms polling with
/// AXObserver/NSWorkspace/IOHIDManager callbacks plus an adaptive low-frequency
/// safety sweep (or 0 Hz pause when sleeping, locked, disabled, or external-suppressed).
struct FocusSchedulePolicy: Equatable {
    static let eventDebounce: Double = 0.025
    static let returnCheckDelay: Double = 0.060
    static let untrustedBackoff: Double = 1.5
    static let observerActiveVisible: Double = 0.45
    static let observerActiveHidden: Double = 1.2
    static let observerWebPending: Double = 0.30
    static let fallbackNoObserver: Double = 0.25

    static func sweepInterval(
        sleeping: Bool,
        screenLocked: Bool,
        autoEnabled: Bool,
        panelVisible: Bool,
        axTrusted: Bool,
        externalConnected: Bool,
        observerAttached: Bool,
        webPending: Bool
    ) -> Double? {
        if sleeping || screenLocked { return nil }
        if !autoEnabled && !panelVisible { return nil }
        if externalConnected && !panelVisible { return nil }
        if !axTrusted { return untrustedBackoff }
        if !observerAttached { return fallbackNoObserver }
        if webPending { return observerWebPending }
        return panelVisible ? observerActiveVisible : observerActiveHidden
    }
}

/// Kernel-atomic per-user exclusive file lock (`flock`) for single-instance launches.
/// Serializes overlapping launches in the kernel so exactly one instance survives,
/// automatically releases on crash/exit, supports `--replace-pid` restarts, and
/// leaves `--preview-t9` processes completely isolated.
final class SingleInstanceLock: @unchecked Sendable {
    enum AcquireResult {
        case acquired(SingleInstanceLock)
        case alreadyHeld(ownerToken: String?)
        case unavailable
    }

    private let guardLock = NSLock()
    private var fd: Int32
    let ownerToken: String
    let showRequestPath: String

    private init(fd: Int32, path: String, ownerToken: String) {
        self.fd = fd
        self.ownerToken = ownerToken
        self.showRequestPath = Self.showRequestPath(for: path)
    }

    deinit { release() }

    func release() {
        guardLock.lock()
        let cur = fd
        fd = -1
        guardLock.unlock()
        if cur >= 0 {
            if Self.readTokenFile(path: showRequestPath) == ownerToken {
                _ = unlink(showRequestPath)
            }
            _ = ftruncate(cur, 0)
            _ = flock(cur, LOCK_UN)
            close(cur)
        }
    }

    static func defaultPath(uid: uid_t = getuid()) -> String {
        let base = NSTemporaryDirectory()
        let sep = base.hasSuffix("/") ? "" : "/"
        return "\(base)\(sep)org.elden.EldenKeyboard.\(uid).lock"
    }

    static func showRequestPath(for lockPath: String = defaultPath()) -> String {
        "\(lockPath).show"
    }

    private static func readToken(fd: Int32) -> String? {
        var buf = [UInt8](repeating: 0, count: 128)
        let n = pread(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        guard let raw = String(bytes: buf[0..<Int(n)], encoding: .utf8),
              let nl = raw.firstIndex(of: "\n") else { return nil }
        let token = String(raw[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private static func liveOwnerToken(fd: Int32) -> String? {
        // A crash releases flock without clearing the previous owner's token.
        guard let token = readToken(fd: fd), let separator = token.firstIndex(of: ":"),
              let pid = pid_t(token[..<separator]), pid > 0,
              kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return token
    }

    private static func readTokenFile(path: String) -> String? {
        let rfd = open(path, O_RDONLY | O_CLOEXEC)
        guard rfd >= 0 else { return nil }
        defer { close(rfd) }
        return readToken(fd: rfd)
    }

    /// Persists a pending show request scoped to `ownerToken` so an overlapping launch that
    /// loses the lock before the winning instance finishes registering its observer is never
    /// dropped, while stale markers from exited owners are rejected by later instances.
    static func recordShowRequest(lockPath: String = defaultPath(), ownerToken: String) {
        guard !ownerToken.isEmpty else { return }
        let marker = showRequestPath(for: lockPath)
        let tmp = "\(marker).\(getpid()).\(UUID().uuidString)"
        let mfd = open(tmp, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard mfd >= 0 else { return }
        var payload = "\(ownerToken)\n"
        let written = payload.withUTF8 { buf in
            pwrite(mfd, buf.baseAddress, buf.count, 0)
        }
        close(mfd)
        if written == payload.utf8.count {
            if rename(tmp, marker) != 0 {
                _ = unlink(tmp)
            }
        } else {
            _ = unlink(tmp)
        }
    }

    /// Atomically consumes a pending show request only if it targets this lock owner.
    /// Any stale marker belonging to an earlier exited owner is cleaned up and ignored.
    func consumeShowRequest() -> Bool {
        guard let markerToken = Self.readTokenFile(path: showRequestPath) else {
            return false
        }
        _ = unlink(showRequestPath)
        return markerToken == ownerToken
    }

    static func acquire(
        path: String = defaultPath(),
        waitTimeout: TimeInterval = 0,
        pollIntervalUs: useconds_t = 20_000
    ) -> AcquireResult {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return .unavailable }
        let deadline = waitTimeout > 0 ? (Date().timeIntervalSinceReferenceDate + waitTimeout) : 0
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                let token = "\(getpid()):\(UUID().uuidString)"
                _ = ftruncate(fd, 0)
                var payload = "\(token)\n"
                _ = payload.withUTF8 { buf in
                    pwrite(fd, buf.baseAddress, buf.count, 0)
                }
                return .acquired(SingleInstanceLock(fd: fd, path: path, ownerToken: token))
            }
            let err = errno
            if err == EINTR { continue }
            guard err == EWOULDBLOCK || err == EAGAIN else {
                close(fd)
                return .unavailable
            }
            if waitTimeout <= 0 || Date().timeIntervalSinceReferenceDate >= deadline {
                var ownerToken = liveOwnerToken(fd: fd)
                for _ in 0..<50 {
                    if ownerToken != nil { break }
                    usleep(1_000)
                    ownerToken = liveOwnerToken(fd: fd)
                }
                close(fd)
                return .alreadyHeld(ownerToken: ownerToken)
            }
            usleep(pollIntervalUs)
        }
    }
}

/// Single-instance launch guard compatible with intentional in-app restarts (`--replace-pid`)
/// and isolated `--preview-t9` preview processes.
struct SingleInstancePolicy: Equatable {
    enum LaunchAction: Equatable {
        case run
        case forwardAndExit(show: Bool)
    }

    static let replacePidFlag = "--replace-pid"
    static let previewFlag = "--preview-t9"
    static let replaceWaitTimeout: TimeInterval = 5.0

    static func replacedPid(in arguments: [String]) -> Int32? {
        guard let idx = arguments.firstIndex(of: replacePidFlag),
              arguments.indices.contains(idx + 1),
              let pid = Int32(arguments[idx + 1]), pid > 0 else { return nil }
        return pid
    }

    static func isPreviewLaunch(arguments: [String]) -> Bool {
        arguments.contains(previewFlag)
    }

    static func wantsShow(arguments: [String]) -> Bool {
        arguments.contains("--show") || !arguments.contains("--background")
    }

    /// Serialized single-instance gate backed by `SingleInstanceLock`:
    /// - `--preview-t9` never contends for the normal instance lock.
    /// - `--replace-pid <pid>` waits up to `replaceTimeout` for the departing instance
    ///   to release its exclusive lock before taking over.
    /// - Concurrent normal launches serialize atomically in the kernel so exactly one
    ///   process wins and every losing process forwards and exits.
    static func acquireOrForward(
        arguments: [String],
        lockPath: String = SingleInstanceLock.defaultPath(),
        replaceTimeout: TimeInterval = replaceWaitTimeout
    ) -> (action: LaunchAction, lock: SingleInstanceLock?) {
        if isPreviewLaunch(arguments: arguments) {
            return (.run, nil)
        }
        let wait = replacedPid(in: arguments) != nil ? replaceTimeout : 0
        switch SingleInstanceLock.acquire(path: lockPath, waitTimeout: wait) {
        case .acquired(let lock):
            return (.run, lock)
        case .alreadyHeld(let ownerToken):
            let show = wantsShow(arguments: arguments)
            if show, let ownerToken {
                SingleInstanceLock.recordShowRequest(lockPath: lockPath, ownerToken: ownerToken)
            }
            return (.forwardAndExit(show: show), nil)
        case .unavailable:
            return (.run, nil)
        }
    }
}

/// Rate-limits repeated blocking AXObserver attachment attempts for a PID whose
/// accessibility server rejected or failed registration, keeping the main actor responsive.
struct ObserverRetryGate: Equatable {
    static let defaultBackoff: Double = 5.0
    private(set) var failedPid: Int32 = 0
    private(set) var retryAfter: Double = 0

    func shouldAttempt(pid: Int32, now: Double) -> Bool {
        !(failedPid == pid && now < retryAfter)
    }

    mutating func recordFailure(pid: Int32, now: Double, backoff: Double = defaultBackoff) {
        failedPid = pid
        retryAfter = now + backoff
    }

    mutating func recordSuccess() {
        reset()
    }

    mutating func reset() {
        failedPid = 0
        retryAfter = 0
    }
}

/// Validates that an asynchronous AX focus probe completion still belongs to the
/// exact frontmost application and epoch that initiated the sample.
struct FocusSampleGuard: Equatable {
    static func accepts(
        ticket: Int,
        currentEpoch: Int,
        sampledPid: Int32,
        targetPid: Int32?,
        frontmostPid: Int32?,
        sleeping: Bool,
        screenLocked: Bool
    ) -> Bool {
        guard ticket == currentEpoch, !sleeping, !screenLocked else { return false }
        guard let targetPid, let frontmostPid else { return false }
        return sampledPid == targetPid && sampledPid == frontmostPid
    }
}

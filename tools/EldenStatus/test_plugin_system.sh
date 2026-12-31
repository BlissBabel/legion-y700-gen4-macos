#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Host unit tests for Stage 3 EldenPluginContract & PluginSupervisor (discovery, trust store,
# namespace protection, input security gate, circuit breaker, and live Unix socket JSON-RPC broker).
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/test_main.swift" <<'SWIFT'
import AppKit
import Darwin
import Foundation

func assertEq<T: Equatable>(_ a: T, _ b: T, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
    if a != b {
        fputs("FAIL \(file):\(line): \(a) != \(b) \(msg)\n", stderr)
        exit(1)
    }
}

func assertTrue(_ cond: Bool, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
    if !cond {
        fputs("FAIL \(file):\(line): \(msg)\n", stderr)
        exit(1)
    }
}

func makePlugin(root: URL, folder: String, id: String, caps: [String], entry: String = "run.sh", script: String = "#!/bin/sh\nsleep 10\n") -> URL {
    let dir = root.appendingPathComponent(folder, isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let manifest: [String: Any] = [
        "id": id,
        "name": "Test \(folder)",
        "version": "1.0.0",
        "author": "Tester",
        "entrypoint": entry,
        "capabilities": caps,
        "ui_placement": "home",
    ]
    let mData = try! JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted)
    try! mData.write(to: dir.appendingPathComponent("manifest.json"))
    let entryURL = dir.appendingPathComponent(entry)
    try! script.write(to: entryURL, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: entryURL.path)
    return dir
}

func connectUnixSocket(_ path: String) -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    assertTrue(fd >= 0, "socket() failed")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
            _ = strncpy(dst, path, maxLen)
            dst[maxLen] = 0
        }
    }
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    assertEq(rc, 0, "connect() failed errno=\(errno)")
    return fd
}

func rpcCall(_ fd: Int32, _ payload: [String: Any]) -> [String: Any] {
    var data = try! JSONSerialization.data(withJSONObject: payload)
    data.append(0x0A)
    data.withUnsafeBytes { raw in
        _ = Darwin.write(fd, raw.baseAddress!, data.count)
    }
    var buf = Data()
    var byte: UInt8 = 0
    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
        let n = Darwin.read(fd, &byte, 1)
        if n == 1 {
            if byte == 0x0A { break }
            buf.append(byte)
        } else {
            usleep(5_000)
        }
    }
    return (try? JSONSerialization.jsonObject(with: buf) as? [String: Any]) ?? [:]
}

@main
struct PluginSystemTestRunner {
    static func main() async {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("elden-plugin-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let builtinDir = base.appendingPathComponent("builtin", isDirectory: true)
        let adminDir = base.appendingPathComponent("admin", isDirectory: true)
        let userDir = base.appendingPathComponent("user", isDirectory: true)
        try! FileManager.default.createDirectory(at: builtinDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: adminDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        // 1. Namespace protection & no silent override
        _ = makePlugin(root: builtinDir, folder: "builtin_demo", id: "org.elden.builtin.demo", caps: ["telemetry.read"])
        _ = makePlugin(root: userDir, folder: "spoof_builtin", id: "org.elden.builtin.spoof", caps: ["input.insert_text"])
        _ = makePlugin(root: userDir, folder: "shadow_builtin", id: "org.elden.builtin.demo", caps: ["input.insert_text"])
        _ = makePlugin(root: userDir, folder: "escape_path", id: "com.evil.escape", caps: ["telemetry.read"], entry: "../outside.sh")
        _ = makePlugin(root: userDir, folder: "community_ok", id: "com.community.meter", caps: ["telemetry.read", "ui.statusbar", "ui.card"])

        let discovered = EldenPluginDiscovery.discoverAll(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir)
        let ids = discovered.map(\.id)
        assertEq(ids, ["org.elden.builtin.demo", "com.community.meter"], "namespace & traversal guards")

        // 2. Trust store defaults: builtin=approved+enabled, community=pending, capability upgrade reverts to pending
        var store = EldenPluginTrustStore()
        let builtin = discovered[0]
        let community = discovered[1]
        assertEq(store.effectiveTrust(for: builtin).trust, .approved)
        assertTrue(store.effectiveTrust(for: builtin).enabled)
        assertEq(store.effectiveTrust(for: community).trust, .pending)
        assertTrue(!store.effectiveTrust(for: community).enabled)

        store.approveAndEnable(community)
        assertEq(store.effectiveTrust(for: community).trust, .approved)
        assertTrue(store.effectiveTrust(for: community).enabled)

        // Mutate community manifest to add input.insert_text -> MUST revert to pending
        _ = makePlugin(root: userDir, folder: "community_ok", id: "com.community.meter", caps: ["telemetry.read", "input.insert_text"])
        let rediscovered = EldenPluginDiscovery.discoverAll(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir)
        let escalated = rediscovered.first(where: { $0.id == "com.community.meter" })!
        assertEq(store.effectiveTrust(for: escalated).trust, .pending, "capability escalation must revoke trust")

        // 3. Input security gate: lockscreen + secure password field hard block + control char strip
        if case .failure(let e) = EldenPluginInputGate.sanitizeAndValidate(
            text: "hello", sessionOnConsole: true, screenLocked: true, secureEventInputEnabled: false
        ) {
            assertEq(e.code, "input_blocked_lockscreen")
        } else { assertTrue(false, "expected lockscreen block") }

        if case .failure(let e) = EldenPluginInputGate.sanitizeAndValidate(
            text: "secret", sessionOnConsole: true, screenLocked: false, secureEventInputEnabled: true
        ) {
            assertEq(e.code, "input_blocked_secure_input")
        } else { assertTrue(false, "expected secure input block") }

        if case .failure(let e) = EldenPluginInputGate.sanitizeAndValidate(
            text: "q", sessionOnConsole: true, screenLocked: false, secureEventInputEnabled: false, modifierKeysHeld: true
        ) {
            assertEq(e.code, "modifier_keys_held")
        } else { assertTrue(false, "expected modifier_keys_held block") }

        if case .success(let cleaned) = EldenPluginInputGate.sanitizeAndValidate(
            text: "你好\u{0003}\u{001B}世界\n", sessionOnConsole: true, screenLocked: false, secureEventInputEnabled: false
        ) {
            assertEq(cleaned, "你好世界\n")
        } else { assertTrue(false, "expected sanitized text") }

        // 4. Circuit breaker: 3 crashes within 60s trips faulted
        var cb = PluginCircuitBreaker(maxCrashes: 3, windowSeconds: 60.0)
        assertTrue(!cb.recordCrash(at: 100))
        assertTrue(!cb.recordCrash(at: 120))
        assertTrue(!cb.faulted)
        assertTrue(cb.recordCrash(at: 150))
        assertTrue(cb.faulted)
        cb.reset()
        assertTrue(!cb.faulted)

        // 4b. Popover Layout config: bounds clamping, auto density breakpoint, custom section order
        let customLayout = EldenPopoverLayout(
            density: "auto",
            panelWidth: 999,
            navColumns: 1,
            homeSections: ["plugins", "overview", "invalid_key", "overview"],
            hiddenControls: ["torch"],
            cardCornerRadius: 2,
            cardOpacity: 0.99
        )
        assertEq(customLayout.resolvedWidth, 520, "width clamped to 520")
        assertEq(customLayout.resolvedNavColumns, 1)
        assertEq(customLayout.resolvedHomeSections, ["plugins", "overview"])
        assertEq(customLayout.resolvedCornerRadius, 6, "radius clamped to 6")
        assertTrue(customLayout.isCompact(screenVisibleHeight: 740), "auto density compact on short screen")
        assertTrue(!customLayout.isCompact(screenVisibleHeight: 1000), "auto density comfortable on tall screen")
        let layoutFile = base.appendingPathComponent("layout.json")
        try! customLayout.save(to: layoutFile)
        assertEq(EldenPopoverLayout.load(from: layoutFile), customLayout)

        // 5. End-to-end live Unix Domain Socket broker test with an approved plugin script
        let e2eUserDir = base.appendingPathComponent("e2e_user", isDirectory: true)
        let tokenFile = base.appendingPathComponent("captured_env.txt")
        let sockURL = URL(fileURLWithPath: "/tmp/elden-pt-\(getpid()).sock")
        defer { unlink(sockURL.path) }
        let trustURL = base.appendingPathComponent("trust.json")
        let runtimeURL = base.appendingPathComponent("runtime.json")
        let script = """
        #!/bin/sh
        printf '%s|%s|%s\\n' "$ELDEN_PLUGIN_ID" "$ELDEN_PLUGIN_TOKEN" "$ELDEN_BROKER_SOCK" > '\(tokenFile.path)'
        sleep 15
        """
        _ = makePlugin(root: e2eUserDir, folder: "live_ok", id: "com.test.live", caps: ["telemetry.read", "ui.statusbar", "ui.card"], script: script)
        let e2eFound = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: e2eUserDir)
        assertEq(e2eFound.count, 1)
        var e2eStore = EldenPluginTrustStore()
        e2eStore.approveAndEnable(e2eFound[0])
        try! e2eStore.save(to: trustURL)

        await Task { @MainActor in
            let sup = PluginSupervisor.shared
            sup.builtinDirOverride = adminDir
            sup.adminDirOverride = adminDir
            sup.userDirOverride = e2eUserDir
            sup.trustStateFileOverride = trustURL
            sup.runtimeSnapshotFileOverride = runtimeURL
            sup.socketURLOverride = sockURL
            sup.telemetryProvider = { ["battery_percent": 88, "refresh_hz": 120] }
            var uiUpdateCalls = 0
            sup.onUIUpdated = { uiUpdateCalls += 1 }
            sup.start()

            // Wait for plugin script to dump its launch token
            for _ in 0..<40 {
                if FileManager.default.fileExists(atPath: tokenFile.path) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let envLine = (try? String(contentsOf: tokenFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = envLine.split(separator: "|").map(String.init)
            assertEq(parts.count, 3, "plugin env exported: \(envLine)")
            assertEq(parts[0], "com.test.live")

            // Verify socket permissions are strictly 0600
            var st = stat()
            assertEq(stat(sockURL.path, &st), 0)
            assertEq(st.st_mode & 0o777, 0o600, "socket must be 0600")

            // Run socket RPC off MainActor so supervisor MainActor handlers can execute
            await Task.detached {
                // Bad token must be rejected
                let badFD = connectUnixSocket(sockURL.path)
                let badResp = rpcCall(badFD, ["id": "1", "method": "hello", "params": ["plugin_id": "com.test.live", "token": "wrong"]])
                assertEq(badResp["ok"] as? Bool, false, "bad token rejected")
                Darwin.close(badFD)

                // Valid token handshake + telemetry + statusbar + card + denied capability
                let fd = connectUnixSocket(sockURL.path)
                let hello = rpcCall(fd, ["id": "2", "method": "hello", "params": ["plugin_id": parts[0], "token": parts[1]]])
                assertEq(hello["ok"] as? Bool, true, "valid hello")

                let tel = rpcCall(fd, ["id": "3", "method": "telemetry.get"])
                assertEq(tel["ok"] as? Bool, true)
                let telRes = tel["result"] as? [String: Any]
                assertEq(telRes?["battery_percent"] as? Int, 88)

                let sb = rpcCall(fd, ["id": "4", "method": "ui.statusbar.set", "params": ["text": "Mem 42%"]])
                assertEq(sb["ok"] as? Bool, true)

                let cardParams: [String: Any] = [
                    "title": "测试卡片",
                    "placement": "home",
                    "items": [
                        ["kind": "metric", "title": "负载", "value": "1.20"],
                        ["kind": "toggle", "id": "mode", "title": "自动开关", "bool_value": true]
                    ]
                ]
                let card = rpcCall(fd, ["id": "5", "method": "ui.card.set", "params": cardParams])
                assertEq(card["ok"] as? Bool, true)

                // Spam identical ui.card.set 20 times -> must be deduplicated & coalesced (zero CPU loop)
                for i in 0..<20 {
                    let dup = rpcCall(fd, ["id": "dup-\(i)", "method": "ui.card.set", "params": cardParams])
                    assertEq(dup["ok"] as? Bool, true)
                }

                let denied = rpcCall(fd, ["id": "6", "method": "input.insert_text", "params": ["text": "hack"]])
                assertEq(denied["ok"] as? Bool, false)
                assertEq(denied["error"] as? String, "capability_denied:input.insert_text")
                // Oversized card title & >12 items must be clamped cleanly at broker boundary
                let hugeTitle = String(repeating: "A", count: 200)
                let manyItems = (0..<25).map { ["kind": "note", "title": "item-\($0)"] }
                let hugeResp = rpcCall(fd, ["id": "7", "method": "ui.card.set", "params": [
                    "title": hugeTitle, "placement": "home", "items": manyItems
                ]])
                assertEq(hugeResp["ok"] as? Bool, true)

                // Restore normal card for final assertion
                _ = rpcCall(fd, ["id": "8", "method": "ui.card.set", "params": cardParams])

                // Denied new capabilities (ui.panel, hardware.haptic, system.control) must be rejected when undeclared
                let pDenied = rpcCall(fd, ["id": "9", "method": "ui.panel.set", "params": ["title": "面板"]])
                assertEq(pDenied["ok"] as? Bool, false)
                assertEq(pDenied["error"] as? String, "capability_denied:ui.panel")
                let hDenied = rpcCall(fd, ["id": "10", "method": "hardware.haptic.trigger", "params": ["wave": "light"]])
                assertEq(hDenied["ok"] as? Bool, false)
                assertEq(hDenied["error"] as? String, "capability_denied:hardware.haptic")
                let cDenied = rpcCall(fd, ["id": "11", "method": "system.control.invoke", "params": ["action": "torch.set", "value": 1]])
                assertEq(cDenied["ok"] as? Bool, false)
                assertEq(cDenied["error"] as? String, "capability_denied:system.control")

                // Abruptly close socket and trigger broadcastTelemetry -> host MUST survive without SIGPIPE!
                Darwin.close(fd)
            }.value

            // Wait for 150ms coalesced UI update and verify deduplication + SIGPIPE survival
            try? await Task.sleep(for: .milliseconds(250))
            sup.broadcastTelemetry(["battery_percent": 87])
            assertTrue(uiUpdateCalls <= 4, "coalesced UI updates expected <=4, got \(uiUpdateCalls)")
            assertEq(sup.statusBarSegments.first?.segment.sanitizedText, "Mem 42%")
            assertEq(sup.cards(for: .home).first?.spec.title, "测试卡片")
            assertTrue((sup.cards(for: .home).first?.spec.items.count ?? 0) <= 12)
            sup.stopAll()

            // 6. Pure gate tests for hardware.haptic & system.control (allowlist + lockscreen block)
            switch EldenPluginHapticGate.validate(wave: "medium", motor: "left", gain: 64) {
            case .success(let r):
                assertEq(r.wave, "medium"); assertEq(r.motor, "left"); assertEq(r.gain, 64)
            case .failure(let e):
                assertTrue(false, "unexpected haptic failure: \(e.code)")
            }
            if case .failure(let e) = EldenPluginHapticGate.validate(wave: "nuclear", motor: "both", gain: 10) {
                assertEq(e.code, "invalid_haptic_wave")
            } else { assertTrue(false, "must reject invalid wave") }
            if case .failure(let e) = EldenPluginHapticGate.validate(wave: "light", motor: "both", gain: 200) {
                assertEq(e.code, "invalid_haptic_gain")
            } else { assertTrue(false, "must reject out-of-range gain") }

            if case .failure(let e) = EldenPluginSystemControlGate.validate(action: "torch.set", value: 1, sessionOnConsole: true, screenLocked: true) {
                assertEq(e.code, "control_blocked_lockscreen")
            } else { assertTrue(false, "must block system.control when locked") }
            if case .failure(let e) = EldenPluginSystemControlGate.validate(action: "rm_rf_root", value: true, sessionOnConsole: true, screenLocked: false) {
                assertEq(e.code, "unsupported_control_action")
            } else { assertTrue(false, "must reject non-allowlisted action") }
            if case .success(let req) = EldenPluginSystemControlGate.validate(action: "refresh.set", value: "120", sessionOnConsole: true, screenLocked: false) {
                assertEq(req, .refreshSet(mode: "120"))
            } else { assertTrue(false, "must accept valid refresh.set") }

            // 7. Live broker test for ui.panel + hardware.haptic + system.control when declared & approved
            let fullDir = base.appendingPathComponent("full_caps_user", isDirectory: true)
            let fullEnvOut = base.appendingPathComponent("full_env.txt")
            try! FileManager.default.createDirectory(at: fullDir, withIntermediateDirectories: true)
            let fullScript = "#!/bin/sh\nprintf '%s|%s|%s\\n' \"$ELDEN_PLUGIN_ID\" \"$ELDEN_PLUGIN_TOKEN\" \"$ELDEN_BROKER_SOCK\" > \"\(fullEnvOut.path)\"\nsleep 15\n"
            _ = makePlugin(root: fullDir, folder: "full_plugin", id: "com.test.full", caps: ["ui.panel", "hardware.haptic", "system.control"], script: fullScript)
            let fullDisc = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: fullDir)
            var fullStore = EldenPluginTrustStore()
            fullStore.approveAndEnable(fullDisc[0])
            let fullTrustURL = base.appendingPathComponent("full_trust.json")
            try! fullStore.save(to: fullTrustURL)

            let sup2 = PluginSupervisor()
            sup2.builtinDirOverride = adminDir
            sup2.adminDirOverride = adminDir
            sup2.userDirOverride = fullDir
            sup2.trustStateFileOverride = fullTrustURL
            sup2.runtimeSnapshotFileOverride = base.appendingPathComponent("full_runtime.json")
            let sock2 = URL(fileURLWithPath: "/tmp/elden-plugin-full-\(getpid()).sock")
            defer { try? FileManager.default.removeItem(at: sock2) }
            sup2.socketURLOverride = sock2
            var gotHaptic: EldenPluginHapticRequest?
            var gotControl: EldenPluginSystemControlRequest?
            sup2.hapticHandler = { req in gotHaptic = req; return true }
            sup2.systemControlHandler = { req in gotControl = req; return .success(()) }
            sup2.start()

            let dl2 = Date().addingTimeInterval(3.0)
            while !FileManager.default.fileExists(atPath: fullEnvOut.path) && Date() < dl2 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let p2 = (try! String(contentsOf: fullEnvOut, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
            assertEq(p2.count, 3)

            await Task.detached {
                let fd = connectUnixSocket(sock2.path)
                defer { Darwin.close(fd) }
                let h = rpcCall(fd, ["id": "1", "method": "hello", "params": ["plugin_id": p2[0], "token": p2[1]]])
                assertEq(h["ok"] as? Bool, true)
                let ps = rpcCall(fd, ["id": "2", "method": "ui.panel.set", "params": [
                    "title": "独立控制面板", "subtitle": "自定义窗口入口", "symbol": "macwindow", "mode": "window"
                ]])
                assertEq(ps["ok"] as? Bool, true)
                let hp = rpcCall(fd, ["id": "3", "method": "hardware.haptic.trigger", "params": ["wave": "heavy", "motor": "both", "gain": 80]])
                assertEq(hp["ok"] as? Bool, true)
                // Immediate duplicate haptic call must be rate-limited
                let hpRL = rpcCall(fd, ["id": "4", "method": "hardware.haptic.trigger", "params": ["wave": "light"]])
                assertEq(hpRL["ok"] as? Bool, false)
                assertEq(hpRL["error"] as? String, "rate_limited")
                let sc = rpcCall(fd, ["id": "5", "method": "system.control.invoke", "params": ["action": "torch.set", "value": 2]])
                assertEq(sc["ok"] as? Bool, true)
            }.value

            assertEq(sup2.panels.first?.spec.title, "独立控制面板")
            assertEq(gotHaptic, EldenPluginHapticRequest(wave: "heavy", motor: "both", gain: 80))
            assertEq(gotControl, .torchSet(level: 2))
            sup2.stopAll()
        }.value
        print("PASS: Stage 3 plugin discovery, trust store, input/haptic/control gates, circuit breaker, ui.panel, and Unix socket broker")
    }
}
SWIFT

swiftc -parse-as-library -target arm64-apple-macos15.0 \
  -framework AppKit -framework Carbon -framework Security \
  "$DIR/../EldenPluginContract.swift" "$DIR/PluginSupervisor.swift" "$TMP/test_main.swift" \
  -o "$TMP/test_plugin_system"
"$TMP/test_plugin_system"

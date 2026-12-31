// SPDX-License-Identifier: BSD-2-Clause-Patent
// Shared manifest, capability, trust-state, and declarative UI protocol for Elden out-of-process plugins.
// Compiled into both EldenStatus.app (PluginSupervisor / Host Broker) and EldenToolbox.app (Plugin Manager UI).
import CryptoKit
import Foundation

enum EldenPluginPaths {
    static var userAppSupportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Elden", isDirectory: true)
    }

    static var userPluginsDir: URL {
        userAppSupportDir.appendingPathComponent("Plugins", isDirectory: true)
    }

    static let adminPluginsDir = URL(fileURLWithPath: "/Library/Application Support/Elden/Plugins", isDirectory: true)

    static var builtinPluginsDir: URL {
        // Prefer unified EldenCenter.app, then current bundle, then legacy EldenStatus.app.
        let centerBuiltin = URL(fileURLWithPath: "/Applications/EldenCenter.app/Contents/Resources/BuiltinPlugins", isDirectory: true)
        if FileManager.default.fileExists(atPath: centerBuiltin.path) {
            return centerBuiltin
        }
        let bundleBuiltin = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/BuiltinPlugins", isDirectory: true)
        if FileManager.default.fileExists(atPath: bundleBuiltin.path) {
            return bundleBuiltin
        }
        let statusBuiltin = URL(fileURLWithPath: "/Applications/EldenStatus.app/Contents/Resources/BuiltinPlugins", isDirectory: true)
        if FileManager.default.fileExists(atPath: statusBuiltin.path) {
            return statusBuiltin
        }
        return centerBuiltin
    }

    static var trustStateFile: URL {
        userAppSupportDir.appendingPathComponent("plugin_state.json")
    }

    static var runtimeSnapshotFile: URL {
        userAppSupportDir.appendingPathComponent("plugin_runtime.json")
    }

    static var brokerSocketFile: URL {
        let preferred = userAppSupportDir.appendingPathComponent("broker.sock")
        if preferred.path.utf8.count <= 96 {
            return preferred
        }
        return URL(fileURLWithPath: "/tmp/elden-broker-\(getuid()).sock")
    }

    static var layoutConfigFile: URL {
        userAppSupportDir.appendingPathComponent("layout.json")
    }

    static let reloadNotificationName = NSNotification.Name("org.elden.PluginSupervisor.reload")
    static let reloadLayoutNotificationName = NSNotification.Name("org.elden.EldenStatus.reloadLayout")
    static let openPanelNotificationName = NSNotification.Name("org.elden.PluginSupervisor.openPanel")
    static let builtinNamespacePrefix = "org.elden.builtin."
}

// MARK: - User & Community Customizable Popover Layout (`layout.json`)

enum EldenPopoverDensity: String, Codable, CaseIterable, Sendable {
    case auto
    case compact
    case comfortable

    var displayName: String {
        switch self {
        case .auto: return "自动"
        case .compact: return "紧凑"
        case .comfortable: return "舒展"
        }
    }
}

struct EldenPopoverLayout: Codable, Equatable, Sendable {
    static let defaultHomeSections = ["overview", "shortcuts", "controls", "plugins", "nav"]
    static let validHomeSections: Set<String> = ["overview", "shortcuts", "controls", "plugins", "nav"]

    var density: String?             // "auto" | "compact" | "comfortable"
    var panelWidth: Double?          // 360...520 (default 392)
    var navColumns: Int?             // 1 | 2 (default 2)
    var homeSections: [String]?      // ordered subset of ["overview","shortcuts","controls","plugins","nav"]
    var hiddenControls: [String]?    // optional: ["pointer","refresh","charge","torch"]
    var cardCornerRadius: Double?    // 6...20 (default 13)
    var cardOpacity: Double?         // 0.25...0.85

    enum CodingKeys: String, CodingKey {
        case density
        case panelWidth = "panel_width"
        case navColumns = "nav_columns"
        case homeSections = "home_sections"
        case hiddenControls = "hidden_controls"
        case cardCornerRadius = "card_corner_radius"
        case cardOpacity = "card_opacity"
    }

    static var `default`: EldenPopoverLayout {
        EldenPopoverLayout(
            density: EldenPopoverDensity.auto.rawValue,
            panelWidth: 392,
            navColumns: 2,
            homeSections: defaultHomeSections,
            hiddenControls: [],
            cardCornerRadius: 13,
            cardOpacity: nil
        )
    }

    var parsedDensity: EldenPopoverDensity {
        EldenPopoverDensity(rawValue: density ?? "auto") ?? .auto
    }

    func isCompact(screenVisibleHeight: CGFloat?) -> Bool {
        switch parsedDensity {
        case .compact: return true
        case .comfortable: return false
        case .auto:
            guard let h = screenVisibleHeight else { return true }
            return h < 860
        }
    }

    var resolvedWidth: CGFloat {
        let raw = panelWidth ?? 392
        return CGFloat(min(520, max(360, raw)))
    }

    var resolvedNavColumns: Int {
        (navColumns ?? 2) == 1 ? 1 : 2
    }

    var resolvedHomeSections: [String] {
        guard let raw = homeSections, !raw.isEmpty else { return Self.defaultHomeSections }
        var seen = Set<String>()
        let filtered = raw.filter { Self.validHomeSections.contains($0) && seen.insert($0).inserted }
        return filtered.isEmpty ? Self.defaultHomeSections : filtered
    }

    var resolvedHiddenControls: Set<String> {
        Set(hiddenControls ?? [])
    }

    var resolvedCornerRadius: CGFloat {
        let raw = cardCornerRadius ?? 13
        return CGFloat(min(20, max(6, raw)))
    }

    func resolvedCardAlpha(isDark: Bool) -> CGFloat {
        if let custom = cardOpacity {
            return CGFloat(min(0.85, max(0.25, custom)))
        }
        return isDark ? 0.42 : 0.62
    }

    static func load(from url: URL = EldenPluginPaths.layoutConfigFile) -> EldenPopoverLayout {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(EldenPopoverLayout.self, from: data) else {
            return .default
        }
        return decoded
    }

    func save(to url: URL = EldenPluginPaths.layoutConfigFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try data.write(to: url, options: .atomic)
    }

    @discardableResult
    static func ensureTemplateFile(at url: URL = EldenPluginPaths.layoutConfigFile) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? Self.default.save(to: url)
        }
        return url
    }
}

enum EldenPluginCapability: String, Codable, CaseIterable, Hashable, Sendable {
    case telemetryRead = "telemetry.read"
    case uiStatusbar = "ui.statusbar"
    case uiCard = "ui.card"
    case uiOverlay = "ui.overlay"
    case uiPanel = "ui.panel"
    case inputInsertText = "input.insert_text"
    case hardwareHaptic = "hardware.haptic"
    case systemControl = "system.control"

    var displayName: String {
        switch self {
        case .telemetryRead: return "读取遥测"
        case .uiStatusbar: return "状态栏项"
        case .uiCard: return "控制中心卡片"
        case .uiOverlay: return "视觉浮层"
        case .uiPanel: return "独立面板"
        case .inputInsertText: return "文本输入"
        case .hardwareHaptic: return "震动反馈"
        case .systemControl: return "系统控制"
        }
    }

    var isHighRisk: Bool {
        self == .inputInsertText || self == .systemControl
    }

    var summary: String {
        switch self {
        case .telemetryRead: return "只读获取电量、功耗、温度、刷新率等宿主遥测"
        case .uiStatusbar: return "在顶部菜单栏显示自定义短文本或图标"
        case .uiCard: return "向控制中心注册声明式指标、开关或按钮卡片"
        case .uiOverlay: return "显示无焦点 HUD 提示或过渡视觉浮层"
        case .uiPanel: return "在控制中心与 EldenCenter 侧栏注册专属二级页或独立窗口入口"
        case .inputInsertText: return "向非密码输入框插入纯文本（锁屏与密码框强制拦截）"
        case .hardwareHaptic: return "触发双线性马达轻/中/重触觉反馈（受频控保护）"
        case .systemControl: return "按白名单联动手电筒、刷新率、性能档位、键盘/触控板与旋转锁（锁屏拦截）"
        }
    }
}

enum EldenPluginSource: String, Codable, Sendable {
    case builtin
    case admin
    case user

    var displayName: String {
        switch self {
        case .builtin: return "官方内置"
        case .admin: return "管理员插件"
        case .user: return "用户插件"
        }
    }
}

enum EldenPluginTrustStatus: String, Codable, Sendable {
    case pending
    case approved
    case disabled
}

enum EldenPluginRuntimeState: String, Codable, Sendable {
    case pendingApproval = "pending"
    case disabled = "disabled"
    case stopped = "stopped"
    case running = "running"
    case faulted = "faulted"

    var displayName: String {
        switch self {
        case .pendingApproval: return "待信任"
        case .disabled: return "已停用"
        case .stopped: return "未运行"
        case .running: return "运行中"
        case .faulted: return "已熔断"
        }
    }
}

enum EldenPluginPlacement: String, Codable, Sendable {
    case home
    case pluginsPage = "plugins_page"
}

struct EldenPluginManifest: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let version: String
    let author: String?
    let description: String?
    let entrypoint: String
    let args: [String]?
    let capabilities: [String]
    let minHostVersion: String?
    let uiPlacement: String?

    enum CodingKeys: String, CodingKey {
        case id, name, version, author, description, entrypoint, args, capabilities
        case minHostVersion = "min_host_version"
        case uiPlacement = "ui_placement"
    }

    var parsedCapabilities: [EldenPluginCapability] {
        var seen = Set<EldenPluginCapability>()
        var out: [EldenPluginCapability] = []
        for raw in capabilities {
            if let cap = EldenPluginCapability(rawValue: raw), seen.insert(cap).inserted {
                out.append(cap)
            }
        }
        return out
    }

    var unknownCapabilities: [String] {
        capabilities.filter { EldenPluginCapability(rawValue: $0) == nil }
    }

    var placement: EldenPluginPlacement {
        EldenPluginPlacement(rawValue: uiPlacement ?? "home") ?? .home
    }
}

struct EldenDiscoveredPlugin: Identifiable, Sendable {
    let manifest: EldenPluginManifest
    let source: EldenPluginSource
    let directoryURL: URL
    let entrypointURL: URL
    let manifestDigest: String

    var id: String { manifest.id }
}

struct EldenPluginTrustRecord: Codable, Equatable, Sendable {
    var status: EldenPluginTrustStatus
    var enabled: Bool
    var approvedCapabilities: [String]
    var approvedDigest: String
    var updatedAt: TimeInterval
    var resetNonce: TimeInterval?
}

struct EldenPluginTrustStore: Codable, Equatable, Sendable {
    var version: Int = 1
    var records: [String: EldenPluginTrustRecord] = [:]

    static func load(from url: URL = EldenPluginPaths.trustStateFile) -> EldenPluginTrustStore {
        guard let data = try? Data(contentsOf: url),
              let store = try? JSONDecoder().decode(EldenPluginTrustStore.self, from: data) else {
            return EldenPluginTrustStore()
        }
        return store
    }

    func save(to url: URL = EldenPluginPaths.trustStateFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try data.write(to: url, options: .atomic)
    }

    /// Evaluates whether a discovered plugin is currently trusted and allowed to run.
    /// Built-in plugins default to approved+enabled unless explicitly disabled.
    /// Community plugins ALWAYS default to `pending` and automatically revert to `pending`
    /// if their manifest digest changes (e.g. capability escalation or entrypoint swap).
    func effectiveTrust(for plugin: EldenDiscoveredPlugin) -> (trust: EldenPluginTrustStatus, enabled: Bool, reason: String?) {
        if plugin.source == .builtin {
            if let rec = records[plugin.id] {
                return (.approved, rec.enabled, nil)
            }
            return (.approved, true, nil)
        }
        guard let rec = records[plugin.id] else {
            return (.pending, false, "新发现的社区插件，需人工确认能力后启用")
        }
        guard rec.status == .approved else {
            return (rec.status, false, rec.status == .pending ? "等待用户信任审批" : nil)
        }
        if rec.approvedDigest != plugin.manifestDigest {
            return (.pending, false, "插件清单或入口文件已变更，需重新确认信任")
        }
        let approvedSet = Set(rec.approvedCapabilities)
        let requestedSet = Set(plugin.manifest.capabilities)
        if !requestedSet.isSubset(of: approvedSet) {
            return (.pending, false, "插件声明了新的能力，需重新确认信任")
        }
        return (.approved, rec.enabled, nil)
    }

    mutating func approveAndEnable(_ plugin: EldenDiscoveredPlugin, now: TimeInterval = Date().timeIntervalSince1970) {
        records[plugin.id] = EldenPluginTrustRecord(
            status: .approved,
            enabled: true,
            approvedCapabilities: plugin.manifest.capabilities.sorted(),
            approvedDigest: plugin.manifestDigest,
            updatedAt: now,
            resetNonce: now
        )
    }

    mutating func resetFaultAndEnable(_ plugin: EldenDiscoveredPlugin, now: TimeInterval = Date().timeIntervalSince1970) {
        if var existing = records[plugin.id] {
            existing.enabled = true
            existing.updatedAt = now
            existing.resetNonce = now
            records[plugin.id] = existing
        } else if plugin.source == .builtin {
            records[plugin.id] = EldenPluginTrustRecord(
                status: .approved,
                enabled: true,
                approvedCapabilities: plugin.manifest.capabilities.sorted(),
                approvedDigest: plugin.manifestDigest,
                updatedAt: now,
                resetNonce: now
            )
        }
    }

    mutating func setEnabled(_ plugin: EldenDiscoveredPlugin, enabled: Bool, now: TimeInterval = Date().timeIntervalSince1970) {
        if var existing = records[plugin.id] {
            existing.enabled = enabled
            if plugin.source == .builtin {
                existing.status = .approved
            }
            existing.updatedAt = now
            records[plugin.id] = existing
        } else if plugin.source == .builtin {
            records[plugin.id] = EldenPluginTrustRecord(
                status: .approved,
                enabled: enabled,
                approvedCapabilities: plugin.manifest.capabilities.sorted(),
                approvedDigest: plugin.manifestDigest,
                updatedAt: now
            )
        }
    }
}

struct EldenPluginRuntimeEntry: Codable, Equatable, Sendable {
    let id: String
    let state: EldenPluginRuntimeState
    let pid: Int32?
    let faultReason: String?
    let statusBarText: String?
    let cardTitle: String?
    let panelTitle: String?
    let panelSubtitle: String?
    let panelSymbol: String?
    let panelMode: String?
    let lastHeartbeatAt: TimeInterval?

    init(
        id: String,
        state: EldenPluginRuntimeState,
        pid: Int32?,
        faultReason: String?,
        statusBarText: String?,
        cardTitle: String?,
        panelTitle: String? = nil,
        panelSubtitle: String? = nil,
        panelSymbol: String? = nil,
        panelMode: String? = nil,
        lastHeartbeatAt: TimeInterval?
    ) {
        self.id = id
        self.state = state
        self.pid = pid
        self.faultReason = faultReason
        self.statusBarText = statusBarText
        self.cardTitle = cardTitle
        self.panelTitle = panelTitle
        self.panelSubtitle = panelSubtitle
        self.panelSymbol = panelSymbol
        self.panelMode = panelMode
        self.lastHeartbeatAt = lastHeartbeatAt
    }
}

struct EldenPluginRuntimeSnapshot: Codable, Equatable, Sendable {
    let updatedAt: TimeInterval
    let socketPath: String
    let plugins: [String: EldenPluginRuntimeEntry]

    static func load(from url: URL = EldenPluginPaths.runtimeSnapshotFile) -> EldenPluginRuntimeSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(EldenPluginRuntimeSnapshot.self, from: data)
    }
}

// MARK: - Declarative UI Schema (ui.statusbar / ui.card / ui.overlay)

struct EldenPluginStatusBarSegment: Codable, Equatable, Sendable {
    let text: String
    let symbol: String?

    var sanitizedText: String {
        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= 24 { return cleaned }
        return String(cleaned.prefix(24))
    }
}

struct EldenPluginUIItem: Codable, Equatable, Sendable {
    /// Supported widget kinds: "metric", "toggle", "segmented", "button", "note"
    let kind: String
    let id: String?
    let title: String?
    let subtitle: String?
    let symbol: String?
    let value: String?
    let boolValue: Bool?
    let intValue: Int?
    let options: [String]?
    let buttonTitle: String?
    let tone: String? // "default", "secondary", "green", "orange", "red", "blue"

    enum CodingKeys: String, CodingKey {
        case kind, id, title, subtitle, symbol, value, options, tone
        case boolValue = "bool_value"
        case intValue = "int_value"
        case buttonTitle = "button_title"
    }
}

struct EldenPluginCardSpec: Codable, Equatable, Sendable {
    let title: String
    let symbol: String?
    let placement: String? // "home" | "plugins_page"
    let items: [EldenPluginUIItem]

    var resolvedPlacement: EldenPluginPlacement {
        EldenPluginPlacement(rawValue: placement ?? "home") ?? .home
    }
}

struct EldenPluginOverlaySpec: Codable, Equatable, Sendable {
    let title: String
    let subtitle: String?
    let symbol: String?
    let durationMs: Int?

    enum CodingKeys: String, CodingKey {
        case title, subtitle, symbol
        case durationMs = "duration_ms"
    }
}

enum EldenPluginPanelMode: String, Codable, Sendable {
    case window
    case subpage
}

struct EldenPluginPanelSpec: Codable, Equatable, Sendable {
    let title: String
    let subtitle: String?
    let symbol: String?
    let mode: String? // "window" | "subpage"
    let buttonTitle: String?
    let items: [EldenPluginUIItem]?

    enum CodingKeys: String, CodingKey {
        case title, subtitle, symbol, mode, items
        case buttonTitle = "button_title"
    }

    var resolvedMode: EldenPluginPanelMode {
        EldenPluginPanelMode(rawValue: mode ?? "window") ?? .window
    }
}

// MARK: - Discovery & Security Validation

enum EldenPluginDiscovery {
    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func computeDigest(manifestData: Data, entrypointURL: URL) -> String {
        var hasher = SHA256()
        hasher.update(data: manifestData)
        // Stream entrypoint in 64 KiB chunks so large compiled plugins never spike memory.
        if let fh = try? FileHandle(forReadingFrom: entrypointURL) {
            defer { try? fh.close() }
            while let chunk = try? fh.read(upToCount: 65_536), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Validates that a plugin's entrypoint stays strictly inside its own directory (blocks `../` traversal).
    static func resolveSafeEntrypoint(in pluginDir: URL, entrypoint: String) -> URL? {
        let trimmed = entrypoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let base = pluginDir.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = base.appendingPathComponent(trimmed).standardizedFileURL.resolvingSymlinksInPath()
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(basePath) else { return nil }
        return candidate
    }

    /// Discovers plugins in strict precedence order: Builtin -> Admin -> User.
    /// Security invariants:
    /// - Community directories (admin/user) can NEVER claim `org.elden.builtin.*` IDs.
    /// - Community directories can NEVER silently shadow an already-discovered plugin ID.
    static func discoverAll(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir
    ) -> [EldenDiscoveredPlugin] {
        var seenIds = Set<String>()
        var result: [EldenDiscoveredPlugin] = []
        let roots: [(URL, EldenPluginSource)] = [
            (builtinDir, .builtin),
            (adminDir, .admin),
            (userDir, .user),
        ]
        let fm = FileManager.default
        for (root, source) in roots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let manifestURL = dir.appendingPathComponent("manifest.json")
                guard let data = try? Data(contentsOf: manifestURL),
                      let manifest = try? JSONDecoder().decode(EldenPluginManifest.self, from: data) else {
                    continue
                }
                let id = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, id.count <= 128 else { continue }
                // Namespace protection: block community plugins from spoofing built-in IDs.
                if source != .builtin && id.hasPrefix(EldenPluginPaths.builtinNamespacePrefix) {
                    continue
                }
                // No silent override of higher-precedence or duplicate plugin IDs.
                guard seenIds.insert(id).inserted else { continue }
                guard let entryURL = resolveSafeEntrypoint(in: dir, entrypoint: manifest.entrypoint),
                      fm.fileExists(atPath: entryURL.path) else {
                    continue
                }
                let digest = computeDigest(manifestData: data, entrypointURL: entryURL)
                result.append(EldenDiscoveredPlugin(
                    manifest: manifest,
                    source: source,
                    directoryURL: dir,
                    entrypointURL: entryURL,
                    manifestDigest: digest
                ))
            }
        }
        return result
    }

    /// Removes `com.apple.quarantine` and ensures executable bit (`+x`) on explicit user trust approval.
    static func prepareApprovedPluginFiles(_ plugin: EldenDiscoveredPlugin) {
        let dirPath = plugin.directoryURL.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        p.arguments = ["-dr", "com.apple.quarantine", dirPath]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()

        let attrs = (try? FileManager.default.attributesOfItem(atPath: plugin.entrypointURL.path)) ?? [:]
        let curPerm = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
        if (curPerm & 0o111) == 0 {
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: curPerm | 0o755)],
                                                   ofItemAtPath: plugin.entrypointURL.path)
        }
    }
}

/// Pure, testable security gate for `input.insert_text`.
enum EldenPluginInputGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let maxTextLength = 256

    static func sanitizeAndValidate(
        text: String,
        sessionOnConsole: Bool,
        screenLocked: Bool,
        secureEventInputEnabled: Bool,
        modifierKeysHeld: Bool = false
    ) -> Result<String, GateError> {
        guard sessionOnConsole && !screenLocked else {
            return .failure(GateError(code: "input_blocked_lockscreen"))
        }
        guard !secureEventInputEnabled else {
            return .failure(GateError(code: "input_blocked_secure_input"))
        }
        guard !modifierKeysHeld else {
            return .failure(GateError(code: "modifier_keys_held"))
        }
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(text.unicodeScalars.count, maxTextLength))
        for sc in text.unicodeScalars {
            // Strip ASCII control characters except tab and newline; reject C0/DEL control injection.
            if sc.value < 0x20 && sc.value != 0x09 && sc.value != 0x0A { continue }
            if sc.value == 0x7F { continue }
            scalars.append(sc)
            if scalars.count >= maxTextLength { break }
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        guard !cleaned.isEmpty else {
            return .failure(GateError(code: "empty_text"))
        }
        return .success(cleaned)
    }
}

/// Pure, testable validation gate for `hardware.haptic`.
struct EldenPluginHapticRequest: Equatable, Sendable {
    let wave: String   // "light" | "medium" | "heavy"
    let motor: String  // "left" | "right" | "both"
    let gain: Int      // 0 = preset default, or 1...96
}

enum EldenPluginHapticGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let allowedWaves: Set<String> = ["light", "medium", "heavy"]
    static let allowedMotors: Set<String> = ["left", "right", "both"]

    static func validate(wave: String?, motor: String?, gain: Int?) -> Result<EldenPluginHapticRequest, GateError> {
        let w = (wave ?? "light").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedWaves.contains(w) else {
            return .failure(GateError(code: "invalid_haptic_wave"))
        }
        let m = (motor ?? "both").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedMotors.contains(m) else {
            return .failure(GateError(code: "invalid_haptic_motor"))
        }
        let g = gain ?? 0
        guard g >= 0 && g <= 96 else {
            return .failure(GateError(code: "invalid_haptic_gain"))
        }
        return .success(EldenPluginHapticRequest(wave: w, motor: m, gain: g))
    }
}

/// Pure, testable strict-allowlist security gate for `system.control`.
enum EldenPluginSystemControlRequest: Equatable, Sendable {
    case torchSet(level: Int)             // 0...3 (off / 80mA / 220mA / 450mA)
    case refreshSet(mode: String)         // "auto" | "60" | "90" | "120" | "144" | "165"
    case performanceSet(profile: String)  // "eco" | "balanced" | "performance" | "savage"
    case keyboardToggle
    case keyboardShow
    case keyboardHide
    case trackpadToggle
    case rotationLock(locked: Bool)
}

enum EldenPluginSystemControlGate {
    struct GateError: Error, Equatable {
        let code: String
    }

    static let allowedRefreshModes: Set<String> = ["auto", "60", "90", "120", "144", "165"]
    static let allowedProfiles: Set<String> = ["eco", "balanced", "performance", "savage"]

    static func validate(
        action: String,
        value: Any?,
        sessionOnConsole: Bool,
        screenLocked: Bool
    ) -> Result<EldenPluginSystemControlRequest, GateError> {
        guard sessionOnConsole && !screenLocked else {
            return .failure(GateError(code: "control_blocked_lockscreen"))
        }
        switch action.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "torch.set":
            guard let level = value as? Int, (0...3).contains(level) else {
                return .failure(GateError(code: "invalid_torch_level"))
            }
            return .success(.torchSet(level: level))
        case "refresh.set":
            guard let mode = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedRefreshModes.contains(mode) else {
                return .failure(GateError(code: "invalid_refresh_mode"))
            }
            return .success(.refreshSet(mode: mode))
        case "performance.set":
            guard let profile = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedProfiles.contains(profile) else {
                return .failure(GateError(code: "invalid_performance_profile"))
            }
            return .success(.performanceSet(profile: profile))
        case "keyboard.toggle":
            return .success(.keyboardToggle)
        case "keyboard.show":
            return .success(.keyboardShow)
        case "keyboard.hide":
            return .success(.keyboardHide)
        case "trackpad.toggle":
            return .success(.trackpadToggle)
        case "rotation.lock":
            guard let locked = value as? Bool else {
                return .failure(GateError(code: "invalid_rotation_lock"))
            }
            return .success(.rotationLock(locked: locked))
        default:
            return .failure(GateError(code: "unsupported_control_action"))
        }
    }
}

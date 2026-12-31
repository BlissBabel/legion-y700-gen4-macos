// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenToolbox.app — Standalone management hub & permission center for Lenovo Legion Y700 Gen 4 (TB322FC / elden) macOS.
import AppKit
import SwiftUI

private final class CenterUIAppDelegate: NSObject, NSApplicationDelegate {
    static let hostedByCenter = CommandLine.arguments.contains("--hosted-by-center")
    private var mainWindow: NSWindow?

    private func applyBundleIconIfPresent() {
        let icns = EldenAppBundle.url.appendingPathComponent("Contents/Resources/AppIcon.icns").path
        if let img = NSImage(contentsOfFile: icns) {
            NSApp.applicationIconImage = img
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        applyBundleIconIfPresent()
        NSApp.setActivationPolicy(.regular)
    }

    private func installMainMenu(appTitle: String) {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: appTitle)
        appMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 \(appTitle)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyBundleIconIfPresent()
        NSApp.setActivationPolicy(.regular)
        if Self.hostedByCenter {
            installMainMenu(appTitle: "EldenCenter")
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "EldenCenter"
            win.minSize = NSSize(width: 780, height: 520)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: ToolboxRootView())
            win.center()
            win.makeKeyAndOrderFront(nil)
            mainWindow = win
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // When hosted as EldenCenter.app/Contents/Helpers/elden-center-ui, exit cleanly on close (0 MB idle RAM).
        Self.hostedByCenter
    }
}

@main
struct EldenToolboxApp: App {
    @NSApplicationDelegateAdaptor(CenterUIAppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--probe-status") {
            let snap = ToolboxScanner.scan()
            let missing = snap.actionRequiredPermissions.map(\.id).joined(separator: ",")
            print("TOOLS=\(snap.installedCount)/\(snap.tools.count) MISSING_PERMS=\(snap.actionRequiredPermissions.count) [\(missing)] IDENTITY=\(snap.system.deviceIdentity.rawValue)")
            exit(0)
        }
        if CenterUIAppDelegate.hostedByCenter {
            // Bare Mach-O helpers check in with foreground=0, where SwiftUI Window scenes do not auto-open.
            // Run AppKit directly with an explicit NSWindow + NSHostingView so the window always opens in front.
            let app = NSApplication.shared
            let del = CenterUIAppDelegate()
            app.delegate = del
            app.setActivationPolicy(.regular)
            withExtendedLifetime(del) { app.run() }
            exit(0)
        }
    }

    var body: some Scene {
        Window("Elden 工具箱", id: "toolbox") {
            ToolboxRootView()
        }
        .defaultSize(width: 900, height: 610)
    }
}

@MainActor
final class ToolboxViewModel: ObservableObject {
    @Published var snapshot: ToolboxSnapshot?
    @Published var scanning = false
    @Published var bannerMessage = ""
    @Published var bannerIsError = false
    @Published var identityRepairedPendingReboot = false
    @Published var repairingIdentity = false
    @Published var confirmRepairIdentity = false
    @Published var confirmRestoreLock = false
    @Published var confirmEnsureIdentity = false
    @Published var selectedSection: ToolboxSection? = .overview
    @Published var permissionFilter: PermissionFilter = .ungrantedOnly
    @Published var package = ComponentPackage.bundled()
    @Published var componentMessage = ""
    @Published var checkingComponents = false
    @Published var checkingSystem = false
    @Published var changing: ToolCode?
    @Published var aligning = false
    @Published var installingToSystem = false
    @Published var checkedSystem: SystemRelease?
    @Published var plugins: [PluginDisplayItem] = []
    @Published var cleaningLegacy = false
    @Published var manualTccGuideContext: ManualTccGuideContext? = nil

    struct ManualTccGuideContext: Identifiable, Sendable {
        let id = UUID()
        let keepHostName: String
        let bundleNames: [String]
        let reason: String
    }

    private var activateObserver: NSObjectProtocol?

    init() {
        if let idx = CommandLine.arguments.firstIndex(of: "--section"),
           idx + 1 < CommandLine.arguments.count {
            applySectionName(CommandLine.arguments[idx + 1])
        }
        activateObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("org.elden.EldenCenter.activateUI"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let sec = note.object as? String
            Task { @MainActor in
                if let sec, !sec.isEmpty { self?.applySectionName(sec) }
                NSApp.activate(ignoringOtherApps: true)
                for w in NSApp.windows { w.makeKeyAndOrderFront(nil) }
            }
        }
    }

    private func applySectionName(_ raw: String) {
        switch raw.lowercased() {
        case "overview": selectedSection = .overview
        case "permissions": selectedSection = .permissions
        case "plugins": selectedSection = .plugins
        case "tools": selectedSection = .tools
        case "diagnostics": selectedSection = .diagnostics
        default: break
        }
    }

    var pendingOrFaultedPluginCount: Int {
        plugins.filter { $0.trust == .pending || $0.runtimeState == .faulted }.count
    }

    struct PluginDisplayItem: Identifiable, Sendable {
        let plugin: EldenDiscoveredPlugin
        let trust: EldenPluginTrustStatus
        let enabled: Bool
        let trustReason: String?
        let runtimeState: EldenPluginRuntimeState
        let faultReason: String?
        let pid: Int32?
        let statusBarText: String?
        let cardTitle: String?
        let panelTitle: String?
        let panelSubtitle: String?
        let panelSymbol: String?
        let panelMode: String?

        var id: String { plugin.id }
    }

    var activePluginPanels: [PluginDisplayItem] {
        plugins.filter { $0.runtimeState == .running && ($0.panelTitle?.isEmpty == false) }
    }

    func openPluginPanel(_ pluginId: String) {
        DistributedNotificationCenter.default().postNotificationName(
            EldenPluginPaths.openPanelNotificationName,
            object: pluginId,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    var plan: AlignmentPlan? {
        guard let catalog = package?.catalog, let snapshot else { return nil }
        return AlignmentPlan(snapshot.tools, target: catalog)
    }

    var busy: Bool {
        scanning || changing != nil || aligning || installingToSystem || checkingComponents || checkingSystem || repairingIdentity || cleaningLegacy
    }

    func installCenterToSystem() {
        guard !busy else { return }
        guard let script = snapshot?.system.toolkitScriptPath else {
            showBanner("未找到内置安装脚本，请从最新 Releases 下载完整的 EldenCenter 压缩包。", isError: true)
            return
        }
        let runningExternal = EldenAppBundle.isHostedByCenter
            && EldenAppBundle.url.standardizedFileURL.path != "/Applications/EldenCenter.app"
        let alert = NSAlert()
        alert.messageText = "一键安装并合并至系统（EldenCenter）？"
        alert.informativeText = "将把 EldenCenter 安装到 /Applications（root:wheel 属主与本机证书封签），自动合并清理旧版分体应用，并同步刷新率守护、机内更新（OTA）与触控锁屏组件，保留原有锁屏与偏好设置。"
        alert.addButton(withTitle: "立即安装")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        installingToSystem = true
        checkedSystem = nil
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        let cmd = "/bin/bash '\(quoted)' --yes --install center-all"
        Task {
            let (ok, message) = await Task.detached {
                ToolboxScanner.runAdminScript(shellCommand: cmd)
            }.value
            installingToSystem = false
            if !ok {
                showBanner("安装未完成：\(message)", isError: true)
                refresh()
                return
            }
            if runningExternal && FileManager.default.fileExists(atPath: "/Applications/EldenCenter.app") {
                showBanner("已安装到 /Applications/EldenCenter.app，正在切换至正式版窗口…")
                try? await Task.sleep(for: .milliseconds(350))
                NSApp.terminate(nil)
                return
            }
            showBanner("已完成系统安装、权限封签与组件合并，现在可正常使用「解锁设置」与「系统更新」。")
            refresh()
        }
    }

    func openUnlockSettings() {
        if snapshot?.system.centerInstallIssue != nil {
            selectedSection = .overview
            showBanner("请先点击首页「一键安装并合并至系统（EldenCenter）」，完成系统目录安装与权限封签后再打开解锁设置。", isError: true)
            return
        }
        ToolboxScanner.openTarget(.unlockApp)
    }

    func openTool(_ code: ToolCode) {
        if code == .unlock {
            openUnlockSettings()
            return
        }
        ToolboxScanner.openTool(code)
    }

    func openSystemUpdateFromOverview() {
        if snapshot?.system.centerInstallIssue != nil {
            showBanner("请先点击上方「一键安装并合并至系统（EldenCenter）」，完成后即可直接检查系统更新。", isError: true)
            return
        }
        if plan?.changes.contains(where: { $0.code == .ota }) == true {
            selectedSection = .tools
            showBanner("机内更新组件（OTA）待对齐，请先点击「一键对齐…」再检查系统更新。")
            return
        }
        checkSystem()
    }

    func checkSystem() {
        guard !busy else { return }
        checkingSystem = true
        SystemUpdate.check(expectedUpdater: package?.catalog.revisions[ToolCode.ota.id]) { release in
            self.checkedSystem = release
            self.checkingSystem = false
        }
    }

    func align() {
        guard !busy, let source = package, let plan, !plan.changes.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "对齐 \(plan.changes.count) 个组件？"
        alert.informativeText = plan.summary + "。保留现有自启和锁屏设置。完成后会检查系统版本，安装系统更新需要单独确认。"
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        aligning = true
        checkedSystem = nil
        let runningExternal = EldenAppBundle.isHostedByCenter
            && EldenAppBundle.url.standardizedFileURL.path != "/Applications/EldenCenter.app"
        Task {
            do {
                try await source.apply(plan.changes, aligning: true)
                if runningExternal && FileManager.default.fileExists(atPath: "/Applications/EldenCenter.app") {
                    aligning = false
                    showBanner("已完成组件对齐并安装至 /Applications/EldenCenter.app，正在切换至正式版窗口…")
                    try? await Task.sleep(for: .milliseconds(350))
                    NSApp.terminate(nil)
                    return
                }
                let updated = await Task.detached { ToolboxScanner.scan() }.value
                snapshot = updated
                let remaining = AlignmentPlan(updated.tools, target: source.catalog)
                guard remaining.changes.isEmpty else {
                    throw UpdateError("仍需处理 " + remaining.summary)
                }
                aligning = false
                showBanner("组件已更新。请重新打开正在运行的应用。")
                checkSystem()
            } catch is CancellationError {
                aligning = false
                showBanner("已取消下载，未执行对齐。")
            } catch {
                aligning = false
                showBanner("对齐未完成，刷新后可继续。\(error.localizedDescription)", isError: true)
                refresh()
            }
        }
    }

    func checkComponents() {
        guard !busy else { return }
        checkedSystem = nil
        checkingComponents = true
        let initialSelection = UpdateSource.selected
        Task {
            defer { checkingComponents = false }
            let local = ComponentPackage.bundled()
            var selection = initialSelection
            while true {
                do {
                    let remote = try await ComponentPackage.latest(selection: selection)
                    if let local, local.catalog.isNewer(than: remote.catalog) {
                        package = local
                        componentMessage = "内置版本较新，使用 \(local.catalog.tag)"
                    } else {
                        package = remote
                        let via = remote.activeMirrorLabel ?? remote.source.title
                        componentMessage = "\(via) · \(remote.catalog.tag)"
                    }
                } catch {
                    package = local
                    let reason = error is CancellationError ? "已取消换源。" : error.localizedDescription
                    componentMessage = reason + (local.map { " 使用内置版本 \($0.catalog.tag)" } ?? " 请下载完整工具箱。")
                }
                // EldenStatus can change the shared preference while the picker is disabled.
                let current = UpdateSource.selected
                guard current != selection else { break }
                selection = current
            }
        }
    }

    func change(_ tool: ToolRecord, uninstall: Bool = false) {
        guard !busy else { return }
        checkedSystem = nil
        let source = package
        let script = snapshot?.system.toolkitScriptPath
        changing = tool.code
        Task {
            defer { changing = nil; refresh() }
            do {
                if let source {
                    try await source.apply([tool], uninstall: uninstall)
                } else if let script {
                    let cmd = ComponentPackage.command(script: script, codes: [tool.code], installed: tool.installed, uninstall: uninstall)
                    let (ok, message) = await Task.detached { ToolboxScanner.runAdminScript(shellCommand: cmd) }.value
                    if !ok { throw UpdateError(message) }
                } else {
                    throw UpdateError("找不到组件安装脚本。")
                }
                let action = uninstall ? "已卸载" : (tool.installed ? "已更新" : "已安装")
                let restart = !uninstall && tool.running && tool.code.appPath != nil
                showBanner("\(action)\(tool.code.displayName)。" + (restart ? "重新打开应用后生效。" : ""))
            } catch is CancellationError {
                showBanner("已取消组件下载。")
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    enum PermissionFilter: String, CaseIterable, Identifiable {
        case ungrantedOnly = "未授权与待调整"
        case all = "全部权限"
        var id: String { rawValue }
    }

    func refresh(autoFocusPermissionsIfFirstLoad: Bool = false) {
        guard !scanning, !aligning, !checkingSystem, changing == nil else { return }
        scanning = true
        let isFirst = (snapshot == nil)
        Task {
            let (snap, pluginItems) = await Task.detached(priority: .userInitiated) {
                (ToolboxScanner.scan(), Self.loadPlugins())
            }.value
            self.snapshot = snap
            self.plugins = pluginItems
            self.scanning = false
            if isFirst { checkComponents() }
            if autoFocusPermissionsIfFirstLoad && isFirst && !snap.actionRequiredPermissions.isEmpty {
                self.permissionFilter = .ungrantedOnly
            }
        }
    }

    nonisolated static func loadPlugins() -> [PluginDisplayItem] {
        let discovered = EldenPluginDiscovery.discoverAll()
        let store = EldenPluginTrustStore.load()
        let runtime = EldenPluginRuntimeSnapshot.load()
        return discovered.map { p in
            let eval = store.effectiveTrust(for: p)
            let rt = runtime?.plugins[p.id]
            let state: EldenPluginRuntimeState
            if eval.trust != .approved {
                state = .pendingApproval
            } else if !eval.enabled {
                state = .disabled
            } else {
                state = rt?.state ?? .stopped
            }
            return PluginDisplayItem(
                plugin: p,
                trust: eval.trust,
                enabled: eval.enabled,
                trustReason: eval.reason,
                runtimeState: state,
                faultReason: rt?.faultReason,
                pid: rt?.pid,
                statusBarText: rt?.statusBarText,
                cardTitle: rt?.cardTitle,
                panelTitle: rt?.panelTitle,
                panelSubtitle: rt?.panelSubtitle,
                panelSymbol: rt?.panelSymbol,
                panelMode: rt?.panelMode
            )
        }
    }

    func refreshPluginsOnly() {
        Task {
            let items = await Task.detached(priority: .userInitiated) { Self.loadPlugins() }.value
            self.plugins = items
        }
    }

    func approveAndEnablePlugin(_ item: PluginDisplayItem) {
        let plugin = item.plugin
        Task {
            let errMsg: String? = await Task.detached {
                EldenPluginDiscovery.prepareApprovedPluginFiles(plugin)
                var store = EldenPluginTrustStore.load()
                store.approveAndEnable(plugin)
                do {
                    try store.save()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let errMsg {
                showBanner("保存插件信任状态失败：\(errMsg)", isError: true)
            } else {
                DistributedNotificationCenter.default().postNotificationName(
                    EldenPluginPaths.reloadNotificationName, object: nil, userInfo: nil, deliverImmediately: true)
                showBanner("已信任并启用插件「\(plugin.manifest.name)」（已自动移除隔离属性）。")
            }
            try? await Task.sleep(for: .milliseconds(250))
            refreshPluginsOnly()
        }
    }

    func setPluginEnabled(_ item: PluginDisplayItem, enabled: Bool) {
        let plugin = item.plugin
        Task {
            let errMsg: String? = await Task.detached {
                var store = EldenPluginTrustStore.load()
                store.setEnabled(plugin, enabled: enabled)
                do {
                    try store.save()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let errMsg {
                showBanner("更新插件开关失败：\(errMsg)", isError: true)
            } else {
                DistributedNotificationCenter.default().postNotificationName(
                    EldenPluginPaths.reloadNotificationName, object: nil, userInfo: nil, deliverImmediately: true)
                showBanner(enabled ? "已启用插件「\(plugin.manifest.name)」。" : "已停用插件「\(plugin.manifest.name)」。")
            }
            try? await Task.sleep(for: .milliseconds(250))
            refreshPluginsOnly()
        }
    }

    func resetFaultAndRestartPlugin(_ item: PluginDisplayItem) {
        let plugin = item.plugin
        Task {
            let errMsg: String? = await Task.detached {
                var store = EldenPluginTrustStore.load()
                store.resetFaultAndEnable(plugin)
                do {
                    try store.save()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let errMsg {
                showBanner("重置插件熔断失败：\(errMsg)", isError: true)
            } else {
                DistributedNotificationCenter.default().postNotificationName(
                    EldenPluginPaths.reloadNotificationName, object: nil, userInfo: nil, deliverImmediately: true)
                showBanner("已重置熔断并重启插件「\(plugin.manifest.name)」。")
            }
            try? await Task.sleep(for: .milliseconds(300))
            refreshPluginsOnly()
        }
    }

    func openPluginsDirectory() {
        let dir = EldenPluginPaths.userPluginsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func showBanner(_ message: String, isError: Bool = false) {
        bannerMessage = message
        bannerIsError = isError
    }

    func toggleAutostart(tool: ToolCode, enable: Bool) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.setUserAutostart(tool: tool, enable: enable)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func setRotation(_ deg: Int) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.setDisplayRotation(deg)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func setRotationLocked(_ locked: Bool) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.setRotationLocked(locked)
            }.value
            showBanner(msg, isError: !ok)
            refresh()
        }
    }

    func resetTcc(service: String, bundleId: String) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.resetTccPermission(service: service, bundleId: bundleId)
            }.value
            showBanner(msg, isError: !ok)
            if !ok && (msg.contains("-10814") || msg.contains("No such bundle") || msg.contains("Could not find")) {
                let shortName = bundleId.split(separator: ".").last.map(String.init) ?? bundleId
                let keepName = snapshot?.legacyResidue.primaryHostName ?? "EldenCenter"
                manualTccGuideContext = ManualTccGuideContext(
                    keepHostName: keepName,
                    bundleNames: [shortName],
                    reason: "旧应用文件已不在磁盘上，macOS 系统限制程序自动移除该条目，请按下方 3 步手动点「-」清理。"
                )
            }
            refresh()
        }
    }

    func cleanupLegacyApps() {
        guard !cleaningLegacy else { return }
        cleaningLegacy = true
        Task {
            defer { cleaningLegacy = false }
            let result = await Task.detached {
                ToolboxScanner.cleanupLegacyStandaloneApps()
            }.value
            showBanner(result.message, isError: !result.ok)
            if !result.manualTccRemovals.isEmpty {
                let keepName = snapshot?.legacyResidue.primaryHostName ?? "EldenCenter"
                manualTccGuideContext = ManualTccGuideContext(
                    keepHostName: keepName,
                    bundleNames: result.manualTccRemovals,
                    reason: "旧组件文件已卸载完成，但以下旧权限记录因历史包缺失无法由系统自动抹除，请按下方 3 步在系统设置中点「-」彻底清理。"
                )
            }
            refresh()
        }
    }

    func openManualTccCleanupGuide() {
        let isCenter = snapshot?.legacyResidue.unifiedCenterInstalled == true
        let keepName = isCenter ? "EldenCenter" : "EldenStatus"
        let oldNames = isCenter
            ? ["EldenStatus", "EldenToolbox", "EldenKeyboard", "EldenPad", "EldenUnlock"]
            : ["EldenKeyboard", "EldenPad"]
        manualTccGuideContext = ManualTccGuideContext(
            keepHostName: keepName,
            bundleNames: oldNames,
            reason: "新版已将全部模块整合进唯一主应用 \(keepName)，系统设置里只需保留 \(keepName) 一条授权，其余旧项均可手动移除。"
        )
    }

    func runAdminCommand(_ command: String, successFallback: String) {
        Task {
            let (ok, msg) = await Task.detached {
                ToolboxScanner.runAdminScript(shellCommand: command)
            }.value
            showBanner(ok ? (msg.isEmpty ? successFallback : msg) : msg, isError: !ok)
            refresh()
        }
    }

    func repairDeviceIdentity(otaPath: String) {
        guard !repairingIdentity else { return }
        repairingIdentity = true
        Task {
            defer { repairingIdentity = false }
            let (ok, msg) = await Task.detached {
                ToolboxScanner.ensureDeviceIdentity(otaPath: otaPath)
            }.value
            if ok {
                if msg.contains("already present") {
                    showBanner("EFI/DARWIN/IDENTITY.BIN 已存在且有效，已原样保留（未轮换 ECID）。")
                } else {
                    identityRepairedPendingReboot = true
                    showBanner("已生成并安全写入本机独立 IDENTITY.BIN，重启平板后 Apple ID 登录与序列号即生效。")
                }
            } else {
                showBanner(msg, isError: true)
            }
            refresh()
        }
    }
}

private struct ToolboxRootView: View {
    @StateObject private var vm = ToolboxViewModel()

    var body: some View {
        NavigationSplitView {
            List(selection: $vm.selectedSection) {
                Section {
                    ForEach(ToolboxSection.allCases) { sec in
                        HStack(spacing: 8) {
                            Label(sec.title, systemImage: sec.symbol)
                            Spacer()
                            if sec == .tools, let plan = vm.plan, !plan.changes.isEmpty {
                                Text("\(plan.changes.count)").font(.caption.bold()).foregroundStyle(.orange)
                            }
                            if sec == .permissions, let count = vm.snapshot?.actionRequiredPermissions.count, count > 0 {
                                Text("\(count)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange, in: Capsule())
                            }
                            if sec == .plugins, vm.pendingOrFaultedPluginCount > 0 {
                                Text("\(vm.pendingOrFaultedPluginCount)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.purple, in: Capsule())
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(sec)
                    }
                }
                if !vm.activePluginPanels.isEmpty {
                    Section("插件面板") {
                        ForEach(vm.activePluginPanels) { item in
                            Button {
                                vm.openPluginPanel(item.id)
                            } label: {
                                HStack(spacing: 8) {
                                    Label(item.panelTitle ?? item.plugin.manifest.name, systemImage: item.panelSymbol ?? "macwindow")
                                    Spacer()
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 205, ideal: 225, max: 255)
        } detail: {
            VStack(spacing: 0) {
                if !vm.bannerMessage.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: vm.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(vm.bannerIsError ? .red : .green)
                        Text(vm.bannerMessage)
                            .font(.callout)
                            .lineLimit(2)
                        Spacer()
                        Button("关闭") { vm.bannerMessage = "" }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background((vm.bannerIsError ? Color.red : Color.green).opacity(0.10))
                    Divider()
                }

                if let snap = vm.snapshot {
                    switch vm.selectedSection ?? .overview {
                    case .overview:
                        OverviewPage(snap: snap, vm: vm)
                    case .permissions:
                        PermissionsPage(snap: snap, vm: vm)
                    case .plugins:
                        PluginsPage(vm: vm)
                    case .tools:
                        ToolsPage(snap: snap, vm: vm)
                    case .hardware:
                        DeviceConnect(snap: snap)
                    case .diagnostics:
                        DiagnosticsPage(snap: snap, vm: vm)
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在检测工具状态与系统权限…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar {
                ToolbarItemGroup {
                    if vm.scanning {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        vm.refresh()
                    } label: {
                        Label("刷新状态", systemImage: "arrow.clockwise")
                    }
                    .help("重新扫描所有组件与系统隐私权限")
                }
            }
        }
        .frame(minWidth: 780, minHeight: 520)
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            vm.refresh(autoFocusPermissionsIfFirstLoad: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            vm.refresh()
        }
        .task(id: vm.selectedSection) {
            // While viewing Permissions with missing items (e.g. side-by-side with System Settings),
            // gently re-poll every 2.5s so flipping the switch turns green automatically without extra clicks.
            guard vm.selectedSection == .permissions else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.5))
                if let snap = vm.snapshot, !snap.actionRequiredPermissions.isEmpty, !vm.busy {
                    vm.refresh()
                }
            }
        }
    }
}

// MARK: - 1. Overview Page

private struct OverviewPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel

    private var needsSystemInstallHero: Bool {
        if snap.system.centerInstallIssue != nil { return true }
        if snap.legacyResidue.hasLegacyResidue { return true }
        if EldenAppBundle.isHostedByCenter, let plan = vm.plan, !plan.changes.isEmpty { return true }
        return false
    }

    private var systemInstallHeroTitle: String {
        switch snap.system.centerInstallIssue {
        case .runningOutsideApplications:
            return "当前正在临时目录运行，尚未安装到系统"
        case .manuallyDraggedNotRootOwned:
            return "检测到手动拖入的 EldenCenter，需要一键完成系统安装与封签"
        case nil:
            if snap.legacyResidue.hasLegacyResidue {
                return "检测到旧版分体组件，建议一键合并安装至 EldenCenter"
            }
            let count = vm.plan?.changes.count ?? 0
            return "发现 \(count) 个配套组件待对齐"
        }
    }

    private var systemInstallHeroDetail: String {
        switch snap.system.centerInstallIssue {
        case .runningOutsideApplications(let path):
            return "当前运行路径：\(path)。请点击右侧按钮一键安装并合并到 /Applications/EldenCenter.app（自动清理旧版分体应用、配置后台服务与解锁权限，完成后自动切换避免菜单栏双开）。"
        case .manuallyDraggedNotRootOwned:
            return "直接从访达拖入 /Applications 会导致属主为普通用户，触发「解锁设置」报 unauthorized 且缺少本机证书封签与后台组件同步；点击右侧按钮一键修复并合并旧版组件。"
        case nil:
            if snap.legacyResidue.hasLegacyResidue {
                return "已检测到待清理的旧版组件（\(snap.legacyResidue.residueItems.joined(separator: "、"))），一键安装合并后系统设置只需保留 EldenCenter 一项授权。"
            }
            return "同步更新刷新率守护、机内更新（OTA）与配套组件后，即可直接使用原生图形「系统更新」。"
        }
    }

    private var unifiedCenterMode: Bool {
        EldenAppBundle.isHostedByCenter || snap.legacyResidue.unifiedCenterInstalled
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if needsSystemInstallHero {
                    HStack(alignment: .center, spacing: 14) {
                        Image(systemName: snap.system.centerInstallIssue != nil ? "square.and.arrow.down.on.square.fill" : "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(systemInstallHeroTitle)
                                .font(.headline)
                            Text(systemInstallHeroDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if snap.system.centerInstallIssue != nil || snap.legacyResidue.hasLegacyResidue {
                            Button(vm.installingToSystem ? "正在安装合并…" : "一键安装并合并至系统（EldenCenter）") {
                                vm.installCenterToSystem()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.busy)
                        } else if let plan = vm.plan, !plan.changes.isEmpty {
                            HStack(spacing: 8) {
                                Button("查看详情") { vm.selectedSection = .tools }
                                    .buttonStyle(.bordered)
                                Button(vm.aligning ? "正在对齐…" : "一键对齐（\(plan.changes.count) 项）") {
                                    vm.align()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(vm.busy)
                            }
                        }
                    }
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                    )
                }

                if snap.system.deviceIdentity == .missing || vm.identityRepairedPendingReboot {
                    HStack(alignment: .center, spacing: 14) {
                        Image(systemName: vm.identityRepairedPendingReboot ? "checkmark.circle.fill" : "person.crop.circle.badge.exclamationmark")
                            .font(.system(size: 32))
                            .foregroundStyle(vm.identityRepairedPendingReboot ? Color.green : Color.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(vm.identityRepairedPendingReboot
                                 ? "Apple ID 设备身份已补齐，请重启生效"
                                 : "检测到设备身份文件（IDENTITY.BIN）缺失")
                                .font(.headline)
                            Text(vm.identityRepairedPendingReboot
                                 ? "已为本机安全写入独立 DRID v2 身份并留存备份；重启后序列号与 Apple ID 登录即恢复正常。"
                                 : "这会导致序列号显示不可用，且登录 Apple ID 时报「验证失败 发生未知错误」。点击右侧按钮可在本机随机生成独立身份并写入 ESP（不动系统盘数据）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if vm.identityRepairedPendingReboot {
                            Button("查看排障页") { vm.selectedSection = .diagnostics }
                                .buttonStyle(.bordered)
                        } else if let otaPath = snap.system.ensureIdentityOtaPath {
                            Button(vm.repairingIdentity ? "正在写入…" : "一键补齐身份…") {
                                vm.confirmRepairIdentity = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .disabled(vm.repairingIdentity)
                            .confirmationDialog("确认补齐本机独立设备身份（IDENTITY.BIN）？", isPresented: $vm.confirmRepairIdentity) {
                                Button("生成并写入 ESP") { vm.repairDeviceIdentity(otaPath: otaPath) }
                                Button("取消", role: .cancel) {}
                            } message: {
                                Text("将在本机现场随机生成 64 字节独立硬件身份（ECID / 序列号 / MLB / Wi-Fi MAC）并安全写入 macos_esp。若已存在有效身份则会原样保留绝不覆盖，全程不触碰系统盘数据。")
                            }
                        } else {
                            Button("先更新工具箱组件") { vm.selectedSection = .tools }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                        }
                    }
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke((vm.identityRepairedPendingReboot ? Color.green : Color.orange).opacity(0.45), lineWidth: 1)
                    )
                }

                HStack(alignment: .center, spacing: 16) {
                    Image(systemName: snap.actionRequiredPermissions.isEmpty ? "checkmark.seal.fill" : "exclamationmark.shield.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(snap.actionRequiredPermissions.isEmpty ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snap.actionRequiredPermissions.isEmpty ? "关键权限已就绪" : "发现 \(snap.actionRequiredPermissions.count) 项未授权或未启用项")
                            .font(.title2.bold())
                        Text(snap.actionRequiredPermissions.isEmpty
                             ? "已安装组件所需的权限已开启。"
                             : "部分功能（如悬浮键盘自动弹出、触控板指针控制或触控锁屏）尚未完成授权，点击右侧按钮可逐项快速调整。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !snap.actionRequiredPermissions.isEmpty {
                        Button("立即调整权限") {
                            vm.permissionFilter = .ungrantedOnly
                            vm.selectedSection = .permissions
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke((snap.actionRequiredPermissions.isEmpty ? Color.green : Color.orange).opacity(0.35), lineWidth: 1)
                )

                // Metric cards
                if !needsSystemInstallHero, let plan = vm.plan, !plan.changes.isEmpty {
                    Button("\(plan.changes.count) 个组件待对齐，查看详情") { vm.selectedSection = .tools }
                }
                HStack(spacing: 12) {
                    StatCard(title: "已安装组件", value: "\(snap.installedCount) / \(snap.tools.count)", symbol: "shippingbox.fill", tint: .blue)
                    StatCard(title: "运行中服务", value: "\(snap.runningCount)", symbol: "bolt.circle.fill", tint: .teal)
                    StatCard(
                        title: "待调整权限",
                        value: "\(snap.actionRequiredPermissions.count)",
                        symbol: "hand.raised.fill",
                        tint: snap.actionRequiredPermissions.isEmpty ? .green : .orange
                    )
                    StatCard(
                        title: "触控锁屏",
                        value: snap.unlockStatus?.authdbEnabled == true ? "已接管" : "原生锁屏",
                        symbol: "lock.ipad",
                        tint: snap.unlockStatus?.authdbEnabled == true ? .green : .orange
                    )
                }

                // System Update direct entry card (fulfills Release Notes "打开 EldenCenter → 系统更新")
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(Color.blue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("系统更新").font(.headline)
                        Text(snap.system.centerInstallIssue != nil
                             ? "完成上方「一键安装并合并至系统」后，即可在此直接打开原生图形界面升级底层系统与驱动。"
                             : (vm.plan?.changes.contains(where: { $0.code == .ota }) == true
                                ? "机内更新组件（OTA）待对齐，先对齐组件后即可在原生窗口检查并升级系统。"
                                : "在原生图形窗口自动测速下载并升级底层系统与驱动，失败自动回滚不丢数据。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(vm.checkingSystem ? "正在检查系统…" : "检查系统更新…") {
                        vm.openSystemUpdateFromOverview()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.busy)
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.blue.opacity(0.28), lineWidth: 1)
                )

                // Quick launchers
                VStack(alignment: .leading, spacing: 10) {
                    Text("常用快捷入口").font(.headline)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        QuickActionButton(title: "解锁设置", subtitle: "PIN / 手势 / 人脸 / 锁屏开关", symbol: "lock.ipad", tint: .teal) {
                            vm.openUnlockSettings()
                        }
                        QuickActionButton(title: "未授权调整", subtitle: "逐项检查并直达系统设置", symbol: "checkmark.shield", tint: .orange) {
                            vm.permissionFilter = .ungrantedOnly
                            vm.selectedSection = .permissions
                        }
                        QuickActionButton(title: "系统与App保护覆盖", subtitle: "状态栏、键盘与触控板授权入口", symbol: "accessibility", tint: .blue) {
                            ToolboxScanner.openTarget(.accessibility)
                        }
                        QuickActionButton(title: "登录项与扩展", subtitle: "管理后台守护进程许可", symbol: "switch.2", tint: .indigo) {
                            ToolboxScanner.openTarget(.loginItems)
                        }
                        QuickActionButton(title: "唤起悬浮键盘", subtitle: "显示/隐藏托管悬浮键盘", symbol: "keyboard", tint: .purple) {
                            ToolboxScanner.openKeyboard()
                        }
                        QuickActionButton(
                            title: unifiedCenterMode ? "菜单栏控制中心" : "启动状态中心",
                            subtitle: unifiedCenterMode ? "展开顶部 EldenCenter 控制面板" : "打开菜单栏 EldenStatus",
                            symbol: "menubar.rectangle",
                            tint: .cyan
                        ) {
                            ToolboxScanner.openStatusCenter()
                        }
                    }
                }
            }
            .padding(20)
        }
    }
}

private struct StatCard: View {
    let title: String
    let value: String
    let symbol: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: symbol).foregroundStyle(tint)
                Spacer()
            }
            Text(value).font(.title3.bold())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct QuickActionButton: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 2. Permissions & Unauthorized Adjustment Page

private struct PermissionsPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel

    private var displayedItems: [PermissionItem] {
        switch vm.permissionFilter {
        case .ungrantedOnly:
            return snap.unauthorizedOrOptionalPermissions
        case .all:
            return snap.allPermissionsSorted
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("权限与授权").font(.title3.bold())
                Spacer()
                Picker("筛选", selection: $vm.permissionFilter) {
                    Text("未授权 (\(snap.unauthorizedOrOptionalPermissions.count))")
                        .tag(ToolboxViewModel.PermissionFilter.ungrantedOnly)
                    Text("全部 (\(snap.permissions.count))")
                        .tag(ToolboxViewModel.PermissionFilter.all)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if snap.legacyResidue.hasLegacyResidue {
                        LegacyResidueBanner(residue: snap.legacyResidue, vm: vm)
                    }

                    if displayedItems.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.green)
                            Text("全部权限已就绪").font(.headline)
                            Button("查看全部") { vm.permissionFilter = .all }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 44)
                    } else {
                        ForEach(PermissionCategory.allCases, id: \.self) { category in
                            let group = displayedItems.filter { $0.category == category }
                            if !group.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(category.rawValue)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 4)

                                    VStack(spacing: 0) {
                                        ForEach(Array(group.enumerated()), id: \.element.id) { idx, item in
                                            PermissionRow(item: item, vm: vm)
                                            if idx < group.count - 1 {
                                                Divider().padding(.leading, 54)
                                            }
                                        }
                                    }
                                    .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                                    )
                                }
                            }
                        }
                    }

                    // Compact footer: quick privacy shortcuts + 1-line refresh note
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("系统设置直达").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            ForEach([
                                ("系统与App保护覆盖", SettingsTarget.accessibility),
                                ("输入监控", SettingsTarget.inputMonitoring),
                                ("自动化", SettingsTarget.automation),
                                ("相机", SettingsTarget.camera),
                                ("登录项", SettingsTarget.loginItems),
                            ], id: \.0) { label, target in
                                Button(label) { ToolboxScanner.openTarget(target) }
                                    .controlSize(.small)
                            }
                        }
                        HStack(spacing: 8) {
                            Text("授权完成后切回本窗口自动刷新；仅需保留 \(snap.legacyResidue.primaryHostName) 唯一授权。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清理旧权限残留指引…") {
                                vm.openManualTccCleanupGuide()
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .padding(20)
            }
        }
        .sheet(item: $vm.manualTccGuideContext) { ctx in
            LegacyTccManualGuideSheet(context: ctx) {
                vm.manualTccGuideContext = nil
                vm.refresh()
            }
        }
    }
}

private struct LegacyResidueBanner: View {
    let residue: LegacyResidueInfo
    @ObservedObject var vm: ToolboxViewModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text("检测到旧版独立组件残留（可能导致键盘不自动弹出或重复授权）")
                    .font(.subheadline.weight(.semibold))
                Text("发现：\(residue.residueItems.joined(separator: "、"))。新版已整合进唯一主应用 \(residue.primaryHostName)，建议一键清理（会自动保留你的键盘布局、休眠与插件配置）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 10)

            Button {
                vm.cleanupLegacyApps()
            } label: {
                if vm.cleaningLegacy {
                    ProgressView().controlSize(.small)
                } else {
                    Text("一键清理旧组件与权限")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(vm.cleaningLegacy)
        }
        .padding(14)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }
}

private struct LegacyTccManualGuideSheet: View {
    let context: ToolboxViewModel.ManualTccGuideContext
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "hand.raised.slash.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("手动移除系统设置里的旧权限残留")
                        .font(.headline)
                    Text(context.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                guideStep(
                    number: "1",
                    title: "打开「系统与App保护覆盖」设置页",
                    detail: "点击下方蓝色主按钮直达系统设置对应列表（如系统弹窗要求解锁，请先输入密码）。"
                )
                Divider()
                guideStep(
                    number: "2",
                    title: "仅保留 \(context.keepHostName)，选中旧条目",
                    detail: "确保列表中只保留并开启 \(context.keepHostName)；如果看到旧版 \(context.bundleNames.joined(separator: "、")) 或灰白失效图标，单击选中该行。"
                )
                Divider()
                guideStep(
                    number: "3",
                    title: "点击列表左下角「-」号彻底删除",
                    detail: "移除后旧僵尸项会立刻消失（不会影响键盘、触控板与锁屏设置，它们已统一由 \(context.keepHostName) 托管）。"
                )
            }
            .padding(14)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(spacing: 10) {
                Button("① 打开「系统与App保护覆盖」") {
                    ToolboxScanner.openTarget(.accessibility)
                }
                .buttonStyle(.borderedProminent)

                Button("顺手检查「输入监控」") {
                    ToolboxScanner.openTarget(.inputMonitoring)
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("我已清理完毕") {
                    onDone()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(22)
        .frame(width: 540)
    }

    private func guideStep(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PermissionRow: View {
    let item: PermissionItem
    @ObservedObject var vm: ToolboxViewModel

    private var statusColor: Color {
        switch item.status {
        case .granted: return .green
        case .missing: return .red
        case .needsSetup, .unknown: return .orange
        case .optional: return .blue
        case .notInstalled: return .secondary
        }
    }

    private var rowSymbol: String {
        switch item.status {
        case .granted: return "checkmark.shield.fill"
        case .missing: return "exclamationmark.shield.fill"
        case .needsSetup, .unknown: return "gearshape.fill"
        case .optional: return "circle.dashed"
        case .notInstalled: return "minus.circle"
        }
    }

    private var hasExtraMenu: Bool {
        let canReset = item.tccResetService != nil && item.tccResetBundleId != nil &&
            item.status != .granted && item.status != .notInstalled
        let canReveal = item.revealPath != nil && FileManager.default.fileExists(atPath: item.revealPath!)
        return canReset || canReveal
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: rowSymbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(statusColor.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(item.toolName) · \(item.title)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(item.status.badgeText)
                        .font(.caption2.bold())
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(statusColor.opacity(0.14), in: Capsule())
                }
                Text(item.impact)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                if hasExtraMenu {
                    Menu {
                        if let svc = item.tccResetService, let bid = item.tccResetBundleId,
                           item.status != .granted && item.status != .notInstalled {
                            Button("重置旧授权记录") {
                                vm.resetTcc(service: svc, bundleId: bid)
                            }
                        }
                        if let reveal = item.revealPath, FileManager.default.fileExists(atPath: reveal) {
                            Button("在访达中显示") {
                                ToolboxScanner.revealInFinder(reveal)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                if item.status != .notInstalled {
                    if item.status.needsAttention {
                        Button(item.target.actionLabel) {
                            ToolboxScanner.openPermission(item) { vm.refresh() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(statusColor)
                        .controlSize(.small)
                        .frame(minWidth: 66)
                    } else {
                        Button(item.status == .granted ? "查看" : item.target.actionLabel) {
                            ToolboxScanner.openPermission(item) { vm.refresh() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minWidth: 66)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - 3. Tools & Autostart Page

private struct ToolsPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel
    @AppStorage(UpdateSource.key, store: UpdateSource.preferences) private var source = UpdateSource.configured
    @AppStorage(UpdateSource.prereleaseKey, store: UpdateSource.preferences) private var includePrerelease = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("组件与自启").font(.title3.bold())
                    Spacer()
                    Button(vm.checkingSystem ? "正在检查系统…" : "检查系统更新…") {
                        vm.checkSystem()
                    }
                    .disabled(vm.busy || vm.plan?.changes.contains(where: { $0.code == .ota }) == true)
                    .help(vm.plan?.changes.contains(where: { $0.code == .ota }) == true
                          ? "请先点击下方「一键对齐…」更新机内更新组件（OTA）后再检查系统更新"
                          : "在原生图形窗口检查并更新底层系统")
                    Button(vm.checkingComponents ? "正在检查组件…" : "检查组件更新") {
                        vm.checkComponents()
                    }
                    .disabled(vm.busy)
                }
                HStack {
                    Picker("更新下载源", selection: $source) {
                        ForEach(UpdateSource.allCases, id: \.self) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .frame(maxWidth: 240)
                    .disabled(vm.busy)
                    .onChange(of: source) { vm.checkComponents() }
                    Text(source == .configured ? "组件与系统均自动在官网公益站、多路加速源与直连间择优轮转。" : "组件与系统均优先使用「\(source.title)」，失败时自动回退备用线路。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Toggle("接收测试版（Pre-release）更新", isOn: $includePrerelease)
                    .toggleStyle(.checkbox)
                    .disabled(vm.busy)
                    .onChange(of: includePrerelease) {
                        if !SystemUpdate.isWindowOpen { vm.checkComponents() }
                    }
                if !vm.componentMessage.isEmpty {
                    Text(vm.componentMessage).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let plan = vm.plan {
                    if !plan.changes.isEmpty {
                        HStack(spacing: 16) {
                            Text(plan.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(vm.aligning ? "正在对齐…" : "一键对齐…") { vm.align() }
                                .buttonStyle(.borderedProminent)
                                .disabled(vm.busy)
                        }
                    } else if !plan.newer.isEmpty {
                        Text(plan.summary).foregroundStyle(.secondary)
                    } else if let system = vm.checkedSystem {
                        if system.pendingRestart {
                            Text("系统已写入，请重启后再次检查。")
                        } else if system.updateAvailable {
                            Text("组件已对齐，系统更新将在安装并重启后生效。")
                        } else {
                            Label("当前运行的系统与已安装组件均已对齐", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    } else {
                        Text("组件已对齐，点击「检查系统更新」核对当前运行的系统。").foregroundStyle(.secondary)
                    }
                }

                ForEach(snap.tools) { rec in
                    ToolRowCard(record: rec, vm: vm)
                }
            }
            .padding(20)
        }
    }
}

private struct ToolRowCard: View {
    let record: ToolRecord
    @ObservedObject var vm: ToolboxViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: record.code.symbol)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background((record.installed ? Color.accentColor : Color.gray).gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(record.code.displayName).font(.headline)
                        Text(record.code.tierBadge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                        Text(record.installed ? (record.running ? "运行中" : "已安装") : "未安装")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(record.installed ? (record.running ? Color.green : Color.blue) : Color.secondary, in: Capsule())
                    }
                    Text(record.detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                let status = vm.package?.catalog.status(for: record)
                if let status {
                    Text(status.label(online: vm.package?.zipDigest != nil))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(status == .update || status == .repair ? Color.orange : Color.secondary)
                        .help(record.catalog.map { "\($0.tag) · \(($0.revisions[record.id] ?? "").prefix(10))" } ?? "")
                }
                Spacer()
                if record.installed, record.code.appPath != nil, record.code != .toolbox {
                    Button("打开") { vm.openTool(record.code) }
                        .controlSize(.small)
                }
                if record.installed && record.code.supportsUserAutostart && !record.autostartManagedByHost {
                    Toggle("登录自启", isOn: Binding(
                        get: { record.autostartEnabled },
                        set: { vm.toggleAutostart(tool: record.code, enable: $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                if vm.changing == record.code {
                    ProgressView().controlSize(.small)
                    Text("处理中…").font(.caption)
                } else if vm.package != nil || vm.snapshot?.system.toolkitScriptPath != nil {
                    if let action = status?.action ?? (status == nil && !record.installed ? "安装…" : nil) {
                        Button(action) {
                            vm.change(record)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if record.installed, record.code != .toolbox {
                        Button("卸载…") {
                            vm.change(record, uninstall: true)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .disabled(vm.busy)

            Text(record.code.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !record.extras.isEmpty {
                HStack(spacing: 8) {
                    ForEach(record.extras, id: \.self) { tag in
                        Text(tag)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - 4. Diagnostics & Recovery Page

private struct DiagnosticsPage: View {
    let snap: ToolboxSnapshot
    @ObservedObject var vm: ToolboxViewModel

    private var identityStatusLabel: String {
        if vm.identityRepairedPendingReboot { return "已补齐（重启后生效）" }
        switch snap.system.deviceIdentity {
        case .present: return "已就绪"
        case .missing: return "缺失（将导致 Apple ID 登录失败）"
        case .notApplicable: return "非 TB322FC 实机"
        }
    }

    var body: some View {
        Form {
            Section("设备与运行环境") {
                LabeledContent("系统版本", value: snap.system.macOSVersion)
                LabeledContent("SIP 状态", value: snap.system.sipSummary)
                LabeledContent("电源键锁屏延迟握手", value: snap.system.powerkeyDeferMs > 0 ? "已就绪 (\(snap.system.powerkeyDeferMs) ms)" : "未开启")
                LabeledContent("机内 OTA 磁盘租约", value: snap.system.espLeaseReady ? "EldenEspDisk 可用" : "未检测到")
                LabeledContent("Apple ID 设备身份", value: identityStatusLabel)
            }

            Section("屏幕方向与自动旋转") {
                HStack {
                    Text("内屏初始方向")
                    Spacer()
                    ForEach([("横屏 90°", 90), ("反向横屏 270°", 270), ("竖屏 0°", 0)], id: \.1) { title, deg in
                        Button(title) { vm.setRotation(deg) }
                            .buttonStyle(.bordered)
                    }
                }
                if let locked = snap.system.rotationLocked {
                    Toggle("锁定自动旋转", isOn: Binding(
                        get: { locked },
                        set: { vm.setRotationLocked($0) }
                    ))
                }
            }

            Section("救援与诊断工具") {
                if snap.system.espLeaseReady {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple ID 设备身份检测与补齐（IDENTITY.BIN）").font(.headline)
                            Text(snap.system.deviceIdentity == .missing && !vm.identityRepairedPendingReboot
                                 ? "缺失该文件会导致序列号不可用及 Apple ID 报「验证失败 发生未知错误」；一键生成本机独立身份并安全写入 ESP。"
                                 : "核验 EFI/DARWIN/IDENTITY.BIN 并同步备份；已有有效身份时严格原样保留，绝不轮换 ECID。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if snap.system.ensureIdentityOtaPath != nil {
                            if snap.system.deviceIdentity == .missing && !vm.identityRepairedPendingReboot {
                                Button(vm.repairingIdentity ? "正在写入…" : "一键补齐…") {
                                    vm.confirmEnsureIdentity = true
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .disabled(vm.repairingIdentity)
                            } else {
                                Button(vm.repairingIdentity ? "核验中…" : "核验并备份…") {
                                    vm.confirmEnsureIdentity = true
                                }
                                .disabled(vm.repairingIdentity)
                            }
                        } else {
                            Button("先更新 OTA 组件") { vm.selectedSection = .tools }
                        }
                    }
                    .confirmationDialog("执行 elden-ota ensure-identity？", isPresented: $vm.confirmEnsureIdentity) {
                        if let otaPath = snap.system.ensureIdentityOtaPath {
                            Button("确认执行") { vm.repairDeviceIdentity(otaPath: otaPath) }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("通过 EldenEspDisk 读写租约安全检查 EFI/DARWIN/IDENTITY.BIN：若缺失则本机随机生成 64 字节独立身份并写入；若已存在有效身份则原样保留不轮换。")
                    }
                }
                if let restore = snap.system.restoreAuthDbPath {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("一键恢复系统原生登录窗口").font(.headline)
                            Text("遇到锁屏异常时，从原厂备份即时恢复 system.login.console。").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复原生锁屏…", role: .destructive) { vm.confirmRestoreLock = true }
                    }
                    .confirmationDialog("确认恢复系统原生登录窗口？", isPresented: $vm.confirmRestoreLock) {
                        Button("恢复原生锁屏", role: .destructive) {
                            vm.runAdminCommand("bash '\(restore)'", successFallback: "已恢复系统原生登录窗口。")
                        }
                        Button("取消", role: .cancel) {}
                    }
                }
                if let bb = snap.system.blackboxScriptPath {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("采集黑匣子诊断日志").font(.headline)
                            Text("自动脱敏收集内核复位记录、dmesg 与硬件遥测，便于反馈问题。").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("采集日志…") {
                            vm.runAdminCommand("bash '\(bb)'", successFallback: "黑匣子日志已采集完成。")
                        }
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("打开系统设置 → 隐私与安全性").font(.headline)
                        Text("快速核对系统与App保护覆盖、输入监控、自动化与登录项设置。").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("系统与App保护覆盖") { ToolboxScanner.openTarget(.accessibility) }
                    Button("登录项与扩展") { ToolboxScanner.openTarget(.loginItems) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 6. Plugins Management Page (Stage 3 Out-of-Process Sandbox)

private struct PluginsPage: View {
    @ObservedObject var vm: ToolboxViewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("插件管理").font(.title3.bold())
                Spacer()
                Button {
                    let url = EldenPopoverLayout.ensureTemplateFile()
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("自定义弹窗布局", systemImage: "rectangle.3.group")
                }
                .controlSize(.small)
                Button {
                    vm.openPluginsDirectory()
                } label: {
                    Label("打开插件目录", systemImage: "folder")
                }
                .controlSize(.small)
                Button {
                    DistributedNotificationCenter.default().postNotificationName(
                        EldenPluginPaths.reloadNotificationName, object: nil, userInfo: nil, deliverImmediately: true)
                    vm.refreshPluginsOnly()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Architecture & safety overview
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.title2)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 4) {
                            let hostName = (vm.snapshot?.legacyResidue.unifiedCenterInstalled == true || EldenAppBundle.isHostedByCenter) ? "EldenCenter" : "EldenStatus"
                            Text("单权限微内核 + 进程外沙箱插件").font(.headline)
                            Text("社区插件在独立子进程中运行，自身无需任何系统权限；只能按 manifest.json 声明的能力通过本地 Broker Socket 与 \(hostName) 通信。新放入的社区插件默认处于「待信任」状态，不会静默覆盖官方组件。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if vm.plugins.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "puzzlepiece.extension")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                            Text("尚未安装社区插件").font(.headline)
                            Text("将包含 manifest.json 的插件文件夹放入 ~/Library/Application Support/Elden/Plugins/ 后，点击右上角「重新扫描」即可在此审批启用。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 440)
                            Button("打开插件目录") { vm.openPluginsDirectory() }
                                .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(vm.plugins) { item in
                                PluginItemCard(item: item, vm: vm)
                            }
                        }
                    }

                    Text("支持声明能力：telemetry.read（遥测只读）、ui.statusbar（状态栏文本）、ui.card（控制中心卡片）、ui.overlay（无焦点浮层）、ui.panel（专属二级页/独立窗口入口）、input.insert_text（安全文本插入）、hardware.haptic（双马达震动反馈）、system.control（白名单硬件联动）。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
        }
    }
}

private struct PluginItemCard: View {
    let item: ToolboxViewModel.PluginDisplayItem
    @ObservedObject var vm: ToolboxViewModel

    private var statusColor: Color {
        switch item.runtimeState {
        case .running: return .green
        case .pendingApproval: return .orange
        case .faulted: return .red
        case .disabled, .stopped: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.plugin.manifest.name).font(.headline)
                        Text("v\(item.plugin.manifest.version)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(item.plugin.source.displayName)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                        Text(item.runtimeState.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(statusColor.opacity(0.14), in: Capsule())
                    }
                    Text("\(item.plugin.id)" + (item.plugin.manifest.author.map { " · \($0)" } ?? ""))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if item.trust == .pending {
                    Button("信任并启用") {
                        vm.approveAndEnablePlugin(item)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    if item.runtimeState == .running, let panelTitle = item.panelTitle, !panelTitle.isEmpty {
                        Button("打开面板") {
                            vm.openPluginPanel(item.id)
                        }
                        .controlSize(.small)
                    }
                    if item.runtimeState == .faulted {
                        Button("重置并重启") {
                            vm.resetFaultAndRestartPlugin(item)
                        }
                        .controlSize(.small)
                    }
                    Toggle("", isOn: Binding(
                        get: { item.enabled },
                        set: { vm.setPluginEnabled(item, enabled: $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
            }

            if let desc = item.plugin.manifest.description, !desc.isEmpty {
                Text(desc).font(.callout).foregroundStyle(.secondary)
            }

            // Capability pills
            HStack(spacing: 6) {
                ForEach(item.plugin.manifest.parsedCapabilities, id: \.self) { cap in
                    HStack(spacing: 4) {
                        if cap.isHighRisk {
                            Image(systemName: "exclamationmark.triangle.fill").font(.caption2)
                        }
                        Text(cap.displayName).font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(cap.isHighRisk ? .orange : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((cap.isHighRisk ? Color.orange : Color.accentColor).opacity(0.12), in: Capsule())
                    .help(cap.summary)
                }
                Spacer()
                if let bar = item.statusBarText, !bar.isEmpty {
                    Text("状态栏：\(bar)").font(.caption2).foregroundStyle(.secondary)
                }
            }

            if let reason = item.faultReason ?? item.trustReason, !reason.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: item.runtimeState == .faulted ? "exclamationmark.octagon.fill" : "info.circle.fill")
                        .foregroundStyle(item.runtimeState == .faulted ? .red : .orange)
                    Text(reason).font(.caption).foregroundStyle(item.runtimeState == .faulted ? .red : .orange)
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke((item.runtimeState == .faulted ? Color.red : (item.trust == .pending ? Color.orange : Color.primary)).opacity(0.15), lineWidth: 1)
        )
    }
}

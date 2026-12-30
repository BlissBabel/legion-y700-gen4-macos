// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import Security
import SwiftUI
import UniformTypeIdentifiers

struct InstallIntent: Decodable {
    let schema, model, system, bl, firmware, host, release: String
    let keepData: Bool
    let size, mode, android, linux: Int

    static func read(_ data: Data) throws -> Self {
        let failure = UpdateError("无法读取这份方案，请从 Elden 官网重新导出。")
        let fields: Set<String> = [
            "schema", "model", "system", "bl", "firmware", "host", "release", "keepData", "size", "mode", "android",
            "linux",
        ]
        guard data.count <= 16384,
            let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any], Set(raw.keys) == fields,
            let p = try? JSONDecoder().decode(Self.self, from: data),
            p.schema == "elden.install-plan/v1", p.model == "TB322FC",
            ["android", "macos", "multi", "unknown"].contains(p.system),
            ["locked", "unlocked", "unknown"].contains(p.bl),
            ["windows", "mac", "linux", "unknown"].contains(p.host),
            p.firmware.wholeMatch(of: #/[A-Za-z0-9._-]{0,48}/#) != nil,
            p.release.wholeMatch(of: #/unknown|v\d+\.\d+\.\d+-elden/#) != nil,
            let usable = [256: 210, 512: 448, 1024: 926][p.size], (1...3).contains(p.mode),
            (0...926).contains(p.android), (0...926).contains(p.linux),
            p.mode == 1 ? p.android == 0 : p.android >= 16,
            p.mode == 3 ? p.linux >= 32 : p.linux == 0,
            p.android + p.linux + 64 <= usable
        else { throw failure }
        return p
    }
}

enum TabletInspection {
    static func drivers(_ text: String) -> [String: String] {
        var result = [String: String]()
        for m in text.matches(of: #/org\.erhai\.driver\.([A-Za-z0-9]{1,40})\s+\(([0-9]+(?:\.[0-9]+){0,5})\)/#) {
            if result.count < 48 && m.2.count <= 32 { result[String(m.1)] = String(m.2) }
        }
        return result
    }

    static func compare(_ p: InstallIntent, release: String?, plist: Data) -> String {
        guard release == p.release, release != nil else { return "系统发行版本不同或未知，不能套用这份方案。" }
        guard let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
            let disks = info["AllDisksAndPartitions"] as? [[String: Any]]
        else { return "无法读取真实分区，请返回电脑向导核对备份。" }
        let candidates = disks.filter { disk in
            guard let parts = disk["Partitions"] as? [[String: Any]] else { return false }
            let names = parts.compactMap { ($0["VolumeName"] as? String)?.lowercased() }
            return names.contains("userdata") && names.contains("macos")
        }
        guard candidates.count == 1, let disk = candidates.first, let bytes = disk["Size"] as? Int,
            let parts = disk["Partitions"] as? [[String: Any]]
        else { return "未识别唯一的平板系统盘。请在电脑向导核对主备分区表。" }
        guard abs(Double(bytes) / 1e9 - Double(p.size)) < Double(p.size) * 0.15 else { return "实机容量与方案不同，请重新规划。" }
        var sizes = [String: Int]()
        for part in parts {
            guard let label = (part["VolumeName"] as? String)?.lowercased(), let size = part["Size"] as? Int else {
                continue
            }
            if sizes[label] != nil { return "分区名称重复，请手动核对。" }
            sizes[label] = size
        }
        let gib = 1 << 30
        guard let mac = sizes["macos"], mac >= 64 * gib, let android = sizes["userdata"],
            p.mode == 1 ? android <= gib : android == p.android * gib,
            (sizes["linux_rootfs"] ?? 0) == p.linux * gib, sizes["shared_data"] == nil
        else {
            return "当前布局与目标不同。请先核实备份，再到电脑向导重新确认。"
        }
        return "系统版本、容量及目标分区已核对。原厂备份和固件仍须在电脑向导中核实。"
    }
}

private struct LinkSecret: Codable {
    let token: String
    var region = ""
    var sharing = false
    var bound = false
    var pendingStop = false
    static func make() throws -> Self {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw UpdateError("无法创建设备凭证。")
        }
        let token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return Self(token: token)
    }
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "live.0v0.elden.toolbox",
            kSecAttrAccount as String: "device-v1",
        ]
    }
    static func load() -> Self? {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
    static func remove() { SecItemDelete(query as CFDictionary) }
    func save() throws {
        var q = Self.query
        q[kSecValueData as String] = try JSONEncoder().encode(self)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        Self.remove()
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw UpdateError("无法保存授权，请检查钥匙串。") }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum EldenHardware {
    static func format(_ bytes: [UInt8]) throws -> String {
        guard bytes.count == 32, Set(bytes).count > 1 else { throw UpdateError("无效的硬件摘要。") }
        return "sm8750-v1-" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private enum Connection {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.timeoutIntervalForRequest = 15
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()
    struct Response: Decodable {
        var code, handle, challenge, label, error: String?
        var ok, pending, bound, transfer: Bool?
    }
    static func send(_ route: String, _ body: [String: Any], token: String? = nil) async throws -> Response {
        var req = URLRequest(url: URL(string: "https://elden.0v0.live/api/v1/toolbox/" + route)!)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, data.count < 8192,
            let reply = try? JSONDecoder().decode(Response.self, from: data)
        else { throw UpdateError("官网暂不可用。") }
        if http.statusCode == 401, token != nil { LinkSecret.remove() }
        guard http.statusCode == 200 else { throw UpdateError(reply.error ?? "连接失败，请稍后再试。") }
        return reply
    }
    static func manifest() -> (tag: String, kernel: String?)? {
        let file = URL(fileURLWithPath: "/opt/erhai/share/elden/prebuilt-manifest.json")
        guard let data = try? Data(contentsOf: file),
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            info["board"] as? String == "elden", (info["model"] as? String)?.split(separator: " ").last == "TB322FC",
            let tag = info["release_tag"] as? String, tag.wholeMatch(of: #/v\d+\.\d+\.\d+-elden/#) != nil
        else { return nil }
        let archives = info["archives"] as? [String: [String: Any]]
        let digest = archives?["kernel"]?["sha256"] as? String
        return (tag, digest?.wholeMatch(of: #/[a-f0-9]{64}/#) != nil ? digest : nil)
    }
    static func hardware() throws -> String {
        var hash = [UInt8](repeating: 0, count: 32)
        var count = hash.count
        guard sysctlbyname("machdep.elden_hardware_v1", &hash, &count, nil, 0) == 0,
            count == 32, Set(hash).count > 1
        else {
            throw UpdateError("当前内核未提供硬件摘要，无法关联设备。请先更新系统。")
        }
        return try EldenHardware.format(hash)
    }
    @MainActor static func report(_ snap: ToolboxSnapshot, _ link: LinkSecret) async throws -> [String: Any] {
        guard let installed = manifest(), snap.system.espLeaseReady,
            !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty
        else {
            throw UpdateError("未核实 Elden 系统、ESP 服务或桌面状态，本次不同步。")
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var revisions: [String: String] = [:]
        revisions["kernel"] = installed.kernel
        for t in snap.tools where t.installed {
            if let rev = t.catalog?.revisions[t.code.rawValue] { revisions[t.code.rawValue] = rev }
        }
        let url = URL(fileURLWithPath: "/opt/erhai/share/elden/install.json")
        let receipt = (try? Data(contentsOf: url)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        var fields: [String: Any] = ["installation": NSNull(), "mode": NSNull(), "capacity": NSNull()]
        if let id = receipt?["session"] as? String, UUID(uuidString: id) != nil,
            let mode = receipt?["mode"] as? String,
            ["install", "update", "reinstall-macos", "deep-clean-install"].contains(mode)
        {
            fields["installation"] = id.lowercased()
            fields["mode"] = mode
        }
        if let bytes = receipt?["capacity"] as? Int {
            fields["capacity"] =
                [256, 512, 1024].first { abs(Double(bytes) / 1e9 - Double($0)) < Double($0) * 0.15 } as Any?
                ?? NSNull()
        }
        let (status, loaded) = await Task.detached {
            ToolboxScanner.runCapture("/usr/sbin/kextstat", ["-l"])
        }.value
        if status == 0 { fields["drivers"] = TabletInspection.drivers(loaded) }
        fields.merge([
            "hardware": try hardware(), "model": "TB322FC", "version": installed.tag, "desktop": true,
            "macos": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "components": revisions, "region": link.sharing ? link.region : "", "stats": link.sharing,
            "event": UUID().uuidString.lowercased(),
            "observed": Int64(Date().timeIntervalSince1970 * 1000),
        ]) { _, new in new }
        return fields
    }
}

struct DeviceConnect: View {
    let snap: ToolboxSnapshot
    @State private var link: LinkSecret?
    @State private var code = ""
    @State private var cancelled = false
    @State private var status = ""
    @State private var region = ""
    @State private var busy = false
    @State private var inspection = ""
    @State private var intent: InstallIntent?
    private let areas = [
        ("east-asia", "东亚"), ("south-asia", "南亚"), ("se-asia", "东南亚"), ("west-asia", "西亚与中亚"),
        ("north-asia", "北亚"), ("europe", "欧洲"), ("africa", "非洲"), ("north-america", "北美洲"),
        ("south-america", "南美洲"), ("oceania", "大洋洲"),
    ]
    var body: some View {
        Form {
            Section("设备数据") {
                Text("Y700 四代 · " + (Connection.manifest()?.tag ?? "尚未核实系统版本"))
                Text("自愿分享站点专用硬件摘要、容量、系统和驱动包版本、组件修订及安装或升级事件。可与已同意上传的本次安装诊断关联。原始硬件 ID 不离开设备。")
                    .foregroundStyle(.secondary)
                if link?.sharing == true {
                    Text("已参与统计 · " + (areas.first { $0.0 == region }?.1 ?? "未提供大区"))
                    Button("停止分享") { run { try await share(false) } }.disabled(busy)
                } else {
                    Picker("大区（选填）", selection: $region) {
                        Text("不提供").tag("")
                        ForEach(areas, id: \.0) { Text($0.1).tag($0.0) }
                    }.disabled(busy)
                    if link?.pendingStop == true {
                        Button("重试移除统计记录") { run { try await share(false) } }.disabled(busy)
                    }
                    Button("同意参与统计（无需登录）") { run { try await share(true) } }.disabled(busy)
                }
            }
            Section("我的设备") {
                Text("绑定后另向个人账户同步设备与版本信息。打开此页时同步，授权有效期 90 天。")
                if var current = link, current.bound {
                    Button("解除账户绑定") {
                        run {
                            _ = try await Connection.send("disconnect", [:], token: current.token)
                            current.bound = false
                            try save(current)
                            status = "已解绑，统计偏好未更改。"
                        }
                    }.disabled(busy)
                }
                Button(link?.bound == true ? "切换账户" : "连接 Elden 账户") { run { try await pair() } }.disabled(busy)
                if let link, link.bound || link.sharing {
                    Button("立即同步") { run { try await sync(link) } }.disabled(busy)
                }
                if !code.isEmpty {
                    Text(code).font(.title.monospaced()).textSelection(.enabled)
                    Link("在官网输入配对码", destination: URL(string: "https://elden.0v0.live/account/hardware")!)
                    Button("取消配对") {
                        cancelled = true
                        code = ""
                    }
                }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            }
            Section("安装方案") {
                Button("导入官网方案…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do {
                        let file = try FileHandle(forReadingFrom: url)
                        defer { try? file.close() }
                        intent = try InstallIntent.read(try file.read(upToCount: 16385) ?? Data())
                        status = ""
                    } catch {
                        intent = nil
                        status = error.localizedDescription
                    }
                }
                if let p = intent {
                    Text("\(p.model) · \(p.size) GB · \(p.mode) 个系统 · \(p.release)")
                    Text("Android \(p.android) GiB · Linux \(p.linux) GiB · 剩余计划用于 macOS")
                    Text(p.keepData ? "要求保留个人数据，须另行核实备份与分区。" : "操作前请检查本机备份。")
                    Text(inspection)
                        .task(id: "\(p.release)-\(p.size)-\(p.mode)-\(p.android)-\(p.linux)") {
                            inspection = "正在只读核对系统盘…"
                            let (status, text) = await Task.detached {
                                ToolboxScanner.runCapture("/usr/sbin/diskutil", ["list", "-plist", "physical"])
                            }.value
                            guard !Task.isCancelled else { return }
                            inspection = TabletInspection.compare(
                                p, release: Connection.manifest()?.tag, plist: status == 0 ? Data(text.utf8) : Data())
                        }
                    Text("仅对照计划，不执行分区或刷写。").foregroundStyle(.secondary)
                }
            }
        }.formStyle(.grouped).navigationTitle("我的设备")
            .task {
                link = LinkSecret.load()
                region = link?.region ?? ""
                if let link, !busy, link.bound || link.sharing { run { try await sync(link) } }
            }
    }
    @MainActor private func run(_ task: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task {
            defer {
                busy = false
                code = ""
            }
            do { try await task() } catch {
                link = LinkSecret.load()
                status = error.localizedDescription
            }
        }
    }
    @MainActor private func save(_ value: LinkSecret) throws {
        try value.save()
        link = value
        region = value.region
    }
    @MainActor private func credential() async throws -> LinkSecret {
        let value = try link ?? LinkSecret.make()
        let facts = try await Connection.report(snap, value)
        try value.save()
        link = value
        _ = try await Connection.send("enroll", ["hardware": facts["hardware"]!], token: value.token)
        return value
    }
    @MainActor private func share(_ enabled: Bool) async throws {
        if enabled {
            var value = try await credential()
            _ = try await Connection.send("start", [:], token: value.token)
            value.sharing = true
            value.pendingStop = false
            value.region = region
            try save(value)
            try await sync(value)
        } else if var value = link {
            value.sharing = false
            value.pendingStop = true
            value.region = ""
            try save(value)
            _ = try await Connection.send("stop", [:], token: value.token)
            value.pendingStop = false
            try save(value)
            status = "已停止分享。"
        }
    }
    @MainActor private func sync(_ value: LinkSecret) async throws {
        let result = try await Connection.send("sync", Connection.report(snap, value), token: value.token)
        guard result.ok == true else { throw UpdateError("同步未完成。") }
        var saved = value
        saved.bound = result.bound == true
        if saved.bound != value.bound { try save(saved) }
        status = value.bound && !saved.bound ? "账户授权已过期或已撤销。" : "已同步。"
    }
    @MainActor private func pair() async throws {
        cancelled = false
        var value = try await credential()
        let request = try await Connection.send("pair", [:], token: value.token)
        guard let pin = request.code, let handle = request.handle else { throw UpdateError("无法获取配对码。") }
        code = pin
        status = "请在 5 分钟内确认授权。"
        for _ in 0..<60 {
            try await Task.sleep(for: .seconds(5))
            if cancelled {
                status = "已取消。"
                return
            }
            let reply = try await Connection.send("exchange", ["handle": handle], token: value.token)
            if cancelled {
                status = "已取消。"
                return
            }
            if reply.pending == true { continue }
            guard let challenge = reply.challenge, let label = reply.label else { break }
            let transfer = reply.transfer == true
            let alert = NSAlert()
            alert.messageText = transfer ? "确认将平板转移到新账户？" : "确认关联此账户？"
            alert.informativeText = "账户：\(label)\n" + (transfer ? "原账户将停止接收数据。新账户不继承原记录，统计需重新选择。" : "请核对账户后确认。")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "确认")
            guard alert.runModal() == .alertSecondButtonReturn else {
                status = "已取消。"
                return
            }
            if transfer {
                value.sharing = false
                value.region = ""
                try save(value)
            }
            _ = try await Connection.send("confirm", ["handle": handle, "challenge": challenge], token: value.token)
            value.bound = true
            try save(value)
            code = ""
            try await sync(value)
            return
        }
        throw UpdateError("配对已过期，请重试。")
    }
}

// SPDX-License-Identifier: BSD-2-Clause-Patent
import CryptoKit
import Foundation

struct ComponentCatalog: Decodable, Equatable, Sendable {
    let tag: String
    let built: Int
    let revisions: [String: String]
    var executables: [String: String]?
    var helpers: [String: [String: String]]?

    static func decode(_ data: Data) throws -> Self {
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        guard catalog.tag.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]*/#) != nil,
              catalog.built > 0,
              ToolCode.allCases.allSatisfy({ code in
                  catalog.revisions[code.rawValue]?.wholeMatch(of: #/[a-f0-9]{64}/#) != nil
              }) else {
            throw UpdateError("组件清单不完整，请重新下载工具箱。")
        }
        return catalog
    }

    static func inspect(_ tool: inout ToolRecord, root: URL = URL(fileURLWithPath: "/")) {
        let code = tool.code
        let path = code == .toolbox
            ? "Applications/EldenToolbox.app/\(ComponentPackage.resources)/components.json"
            : "Library/Application Support/org.elden.Toolbox/Receipts/\(code.rawValue).json"
        guard let catalog = try? decode(Data(contentsOf: root.appendingPathComponent(path))) else { return }
        tool.catalog = catalog
        if !tool.installed {
            tool.installed = true
            tool.needsRepair = true
            tool.detail = "保留了安装记录，缺少主程序"
        }
        if code == .toolbox && !ComponentPackage.isIntact(root.appendingPathComponent(tool.primaryPath)) {
            tool.needsRepair = true
        }
        // A desktop sync or manual app replacement can leave an older receipt behind.
        if let digest = catalog.executables?[tool.id] {
            var file = root.appendingPathComponent(tool.primaryPath)
            if code.appPath != nil {
                let name = file.deletingPathExtension().lastPathComponent
                file.appendPathComponent("Contents/MacOS/\(name)")
            }
            if (try? ComponentPackage.verify(file, digest: digest)) == nil {
                tool.needsRepair = true
            }
        }
        for (path, digest) in catalog.helpers?[tool.id] ?? [:] {
            if (try? ComponentPackage.verify(root.appendingPathComponent(path), digest: digest)) == nil {
                tool.needsRepair = true
                break
            }
        }
    }

    func isNewer(than other: Self) -> Bool {
        // A rebuild of an older release can have a later packaging timestamp.
        if let lhs = tag.prefixMatch(of: #/^v[0-9]+\.[0-9]+\.[0-9]+/#),
           let rhs = other.tag.prefixMatch(of: #/^v[0-9]+\.[0-9]+\.[0-9]+/#),
           lhs.output != rhs.output {
            return String(lhs.output).compare(String(rhs.output), options: .numeric) == .orderedDescending
        }
        return built > other.built
    }

    func status(for tool: ToolRecord) -> ComponentStatus {
        guard tool.installed else { return .missing }
        guard let old = tool.catalog else { return tool.needsRepair ? .repair : .unknown }
        if old.isNewer(than: self) && old.revisions[tool.id] != revisions[tool.id] { return .newer }
        if tool.needsRepair { return .repair }
        return old.revisions[tool.id] == revisions[tool.id] ? .current : .update
    }
}

struct AlignmentPlan {
    let changes: [ToolRecord]
    let newer: [ToolRecord]

    init(_ tools: [ToolRecord], target: ComponentCatalog) {
        let selected = tools.filter { tool in
            switch target.status(for: tool) {
            case .missing: return tool.code == .toolbox || tool.code == .ota
            case .repair, .update, .unknown: return true
            case .current, .newer: return false
            }
        }
        // Replace the running app only after its installer has finished all other work.
        changes = selected.filter { $0.code != .toolbox } + selected.filter { $0.code == .toolbox }
        newer = tools.filter { target.status(for: $0) == .newer }
    }

    var summary: String {
        var parts = [String]()
        for (verb, tools) in [("安装", changes.filter { !$0.installed }),
                              ("修复", changes.filter { $0.installed && $0.needsRepair }),
                              ("更新", changes.filter { $0.installed && !$0.needsRepair })] where !tools.isEmpty {
            parts.append(verb + " " + tools.map(\.code.displayName).joined(separator: "、"))
        }
        if !newer.isEmpty {
            parts.append("保留较新版本 " + newer.map(\.code.displayName).joined(separator: "、"))
        }
        return parts.joined(separator: "。")
    }
}

enum ComponentStatus {
    case missing, current, newer, update, repair, unknown

    var action: String? {
        switch self {
        case .missing: return "安装…"
        case .update: return "更新…"
        case .repair: return "修复…"
        case .unknown: return "更新…"
        case .current, .newer: return nil
        }
    }

    func label(online: Bool) -> String {
        switch self {
        case .missing: return "可安装"
        case .current: return online ? "已是最新" : "与内置版本一致"
        case .newer: return "本机版本较新"
        case .update: return "有可用更新"
        case .repair: return "组件不完整"
        case .unknown: return "缺少版本记录"
        }
    }
}

struct ComponentPackage: Sendable {
    static let resources = "Contents/Resources/Toolkit/tools"
    private static let releases = URL(string: "https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases")!
    let catalog: ComponentCatalog
    let zipDigest: String?

    static func bundled(in app: URL = Bundle.main.bundleURL) -> Self? {
        let tools = app.appendingPathComponent(resources)
        guard FileManager.default.fileExists(atPath: tools.appendingPathComponent("install_elden_toolkit.sh").path),
              let data = try? Data(contentsOf: tools.appendingPathComponent("components.json")),
              let catalog = try? ComponentCatalog.decode(data)
        else { return nil }
        return Self(catalog: catalog, zipDigest: nil)
    }

    private static func zipName(_ tag: String) -> String {
        "EldenToolbox-\(tag)-macos-arm64.zip"
    }

    static func parseRelease(_ data: Data) throws -> Self {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let prefix = "# elden-components-v1 "
        let rows = lines.filter { $0.hasPrefix(prefix) }
        guard rows.count == 1, let row = rows.first else {
            throw UpdateError("线上发布包缺少组件版本记录。")
        }
        let catalog = try ComponentCatalog.decode(Data(row.dropFirst(prefix.count).utf8))
        let suffix = "  " + zipName(catalog.tag)
        let matches = lines.filter { $0.hasSuffix(suffix) }
        guard matches.count == 1, let digest = matches.first?.dropLast(suffix.count),
              digest.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else {
            throw UpdateError("线上发布包缺少匹配的工具箱校验值。")
        }
        return Self(catalog: catalog, zipDigest: String(digest))
    }

    private static let mirrors = ["https://gh-proxy.org/", "https://wget.la/", "https://hk.gh-proxy.org/"]

    private static func fetch<T>(_ url: URL, load: (URL) async throws -> T) async throws -> T {
        let sources = [url] + mirrors.compactMap { URL(string: $0 + url.absoluteString) }
        var lastError: Error = UpdateError("没有可用的下载源。")
        for source in sources {
            try Task.checkCancellation()
            do {
                return try await load(source)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private static func readMetadata(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError("无法获取组件更新清单。")
        }
        return data
    }

    static func latest(read: (URL) async throws -> Data = readMetadata) async throws -> Self {
        let direct = releases.appendingPathComponent("latest/download/SHA256SUMS.txt")
        do {
            return try parseRelease(try await read(direct))
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
        }
        // The installer runs with admin rights. Anchor mirrored metadata in GitHub's release digest.
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let digest: String? }
            let tag_name: String
            let assets: [Asset]
        }
        let api = URL(string: "https://api.github.com/repos/chenyuhao0628/legion-y700-gen4-macos/releases/latest")!
        let info = try JSONDecoder().decode(Release.self, from: try await read(api))
        guard let digest = info.assets.first(where: { $0.name == "SHA256SUMS.txt" })?.digest else {
            throw UpdateError("官方发布记录缺少组件清单摘要。")
        }
        let pinned = releases.appendingPathComponent("download/\(info.tag_name)/SHA256SUMS.txt")
        return try await fetch(pinned) { source in
            let data = try await read(source)
            guard "sha256:" + sha256(data) == digest else { throw UpdateError("组件清单与官方摘要不一致。") }
            let package = try parseRelease(data)
            guard package.catalog.tag == info.tag_name else { throw UpdateError("组件清单版本不匹配。") }
            return package
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verify(_ file: URL, digest: String) throws {
        guard try sha256(Data(contentsOf: file, options: .mappedIfSafe)) == digest else {
            throw UpdateError("工具箱校验失败，请重新检查组件更新。")
        }
    }

    private func download(to directory: URL, digest: String) async throws -> URL {
        let name = Self.zipName(catalog.tag)
        let url = Self.releases.appendingPathComponent("download/\(catalog.tag)/\(name)")
        let zip = try await Self.fetch(url) { source in
            let (file, response) = try await URLSession.shared.download(for: URLRequest(url: source, timeoutInterval: 30))
            do {
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw UpdateError("工具箱下载失败，请稍后重试。")
                }
                try Self.verify(file, digest: digest)
                return file
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
        defer { try? FileManager.default.removeItem(at: zip) }
        return try unpack(zip, into: directory)
    }

    func unpack(_ zip: URL, into directory: URL) throws -> URL {
        let app = directory.appendingPathComponent("EldenToolbox.app")
        let result = ToolboxScanner.runCapture("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path], timeoutSec: 60)
        guard result.0 == 0, Self.bundled(in: app)?.catalog == catalog else {
            throw UpdateError("解压失败或组件版本与清单不一致。")
        }
        return app
    }

    static func isIntact(_ app: URL) -> Bool {
        ToolboxScanner.runCapture("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], timeoutSec: 30).0 == 0
    }

    static func command(script: String, codes: [ToolCode], installed: Bool, uninstall: Bool) -> String {
        let action = uninstall ? "uninstall" : (installed ? "update" : "install")
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        return "/bin/bash '\(quoted)' --yes --\(action) \(codes.map(\.rawValue).joined(separator: ","))"
    }

    func apply(_ tools: [ToolRecord], uninstall: Bool = false, aligning: Bool = false) async throws {
        guard let first = tools.first else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        var app = Bundle.main.bundleURL
        let embedded = Self.bundled(in: app)?.catalog
        let outdated = !uninstall && tools.contains { embedded?.revisions[$0.id] != catalog.revisions[$0.id] }
        if outdated || embedded == nil || !Self.isIntact(app) {
            guard let zipDigest else { throw UpdateError("内置工具箱校验失败，请重新下载。") }
            app = try await download(to: temp, digest: zipDigest)
            guard Self.isIntact(app) else { throw UpdateError("下载的工具箱签名校验失败。") }
        }
        let script = app.appendingPathComponent(Self.resources + "/install_elden_toolkit.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw UpdateError("找不到工具箱内置安装脚本。")
        }
        let command = Self.command(script: script.path, codes: tools.map(\.code),
                                   installed: aligning || first.installed, uninstall: uninstall)
        let (ok, message) = ToolboxScanner.runAdminScript(shellCommand: command)
        if !ok { throw UpdateError(message) }
    }
}

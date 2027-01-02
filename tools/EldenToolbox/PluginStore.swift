// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

struct PluginStore {
    typealias Fetch = @Sendable (URL) async throws -> Data

    enum SourceKind: String, Codable, Equatable, Sendable {
        case official
        case custom
        case community

        var displayName: String {
            switch self {
            case .official: return "官方精选"
            case .custom: return "自定义源"
            case .community: return "社区发现"
            }
        }
    }

    struct Listing: Codable, Sendable, Identifiable {
        let feedName: String
        let sourceKind: SourceKind
        let item: EldenStoreCatalogItem
        var id: String { item.id.lowercased() }

        enum InstallState { case available, installed, update }

        func installState(for plugin: EldenDiscoveredPlugin?) -> InstallState {
            guard let plugin, plugin.id.lowercased() == id else { return .available }
            if plugin.source == .user,
               plugin.manifest.version.compare(item.version, options: .numeric) == .orderedAscending {
                return .update
            }
            return .installed
        }

        init(feedName: String, sourceKind: SourceKind = .community, item: EldenStoreCatalogItem) {
            self.feedName = feedName
            self.sourceKind = sourceKind
            self.item = item
        }

        enum CodingKeys: String, CodingKey {
            case feedName, sourceKind, item
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            feedName = try c.decode(String.self, forKey: .feedName)
            sourceKind = try c.decodeIfPresent(SourceKind.self, forKey: .sourceKind) ?? .community
            item = try c.decode(EldenStoreCatalogItem.self, forKey: .item)
        }
    }

    struct Snapshot: Codable, Sendable {
        var fetchedAt = Date()
        var listings: [Listing] = []
        var discoveredFeeds: [EldenDiscoveredFeed] = []
        var failures: [String] = []

        init(
            fetchedAt: Date = Date(),
            listings: [Listing] = [],
            discoveredFeeds: [EldenDiscoveredFeed] = [],
            failures: [String] = []
        ) {
            self.fetchedAt = fetchedAt
            self.listings = listings
            self.discoveredFeeds = discoveredFeeds
            self.failures = failures
        }

        enum CodingKeys: String, CodingKey {
            case fetchedAt, listings, discoveredFeeds, failures
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt) ?? Date()
            listings = try c.decodeIfPresent([Listing].self, forKey: .listings) ?? []
            discoveredFeeds = try c.decodeIfPresent([EldenDiscoveredFeed].self, forKey: .discoveredFeeds) ?? []
            failures = try c.decodeIfPresent([String].self, forKey: .failures) ?? []
        }
    }

    private struct SearchPage: Decodable {
        struct Repository: Decodable {
            let full_name: String
            let stargazers_count: Int?
            let pushed_at: String?
            let updated_at: String?
            let default_branch: String?
            let description: String?
        }
        let items: [Repository]
        let total_count: Int
        let incomplete_results: Bool
    }

    enum FetchError: Error { case invalid, rateLimited }
    private static let officialRepoLower = "chenyuhao0628/legion-y700-gen4-macos"
    let cacheDir: URL
    let fetch: Fetch

    init(cacheDir: URL = EldenPluginPaths.userAppSupportDir.appendingPathComponent("StoreCache"),
         fetch: Fetch? = nil) {
        self.cacheDir = cacheDir
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpAdditionalHeaders = ["User-Agent": "EldenCenter-PluginStore"]
        let session = URLSession(configuration: config)
        self.fetch = fetch ?? { url in
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw FetchError.invalid }
            if [403, 429].contains(http.statusCode) { throw FetchError.rateLimited }
            guard http.statusCode == 200 else { throw FetchError.invalid }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 2_097_152 else { throw FetchError.invalid }
                data.append(byte)
            }
            return data
        }
    }

    static func valid(_ item: EldenStoreCatalogItem) -> Bool {
        guard let hash = item.sha256, hash.count == 64, hash.allSatisfy(\.isHexDigit),
              let url = URL(string: item.downloadURL), url.scheme == "https", url.host != nil,
              !item.id.lowercased().hasPrefix(EldenPluginPaths.builtinNamespacePrefix),
              !item.id.lowercased().hasPrefix("com.elden.example.") else { return false }
        let manifest = EldenPluginManifest(apiVersion: 2, id: item.id, name: item.name, version: item.version,
            kind: item.kind, slot: item.slot, payload: "payload.json",
            entrypoint: item.parsedKind.executesCode ? "plugin" : nil,
            capabilities: item.capabilities ?? [], minHostVersion: item.minHostVersion)
        return (try? manifest.validateSchema().get()) != nil && manifest.compatibilityIssue == nil
    }

    static func validDiscoveredFeed(_ feed: EldenDiscoveredFeed) -> Bool {
        guard !feed.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !feed.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = URL(string: feed.url), url.scheme?.lowercased() == "https", url.host != nil,
              feed.url.caseInsensitiveCompare(EldenPluginFeedStore.officialFeedURL) != .orderedSame,
              feed.url.caseInsensitiveCompare(EldenPluginFeedStore.communityIndexURL) != .orderedSame else {
            return false
        }
        return true
    }

    static func matches(_ item: EldenStoreCatalogItem, repository: String) -> Bool {
        guard valid(item),
              repository.range(of: #"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil,
              item.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              (item.mirrorURLs ?? []).isEmpty else {
            return false
        }
        let repoPrefix = "io.github." + repository.lowercased().replacingOccurrences(of: "/", with: ".")
        if item.id == repoPrefix {
            return item.downloadURL == "https://github.com/\(repository)/releases/download/v\(item.version)/plugin.eldenpack"
        }
        if item.id.hasPrefix(repoPrefix + ".") {
            let slug = String(item.id.dropFirst(repoPrefix.count + 1))
            guard slug.range(of: #"^[a-z0-9][a-z0-9._-]*$"#, options: .regularExpression) != nil,
                  !slug.contains("..") else {
                return false
            }
            let escapedRepo = NSRegularExpression.escapedPattern(for: repository)
            let pattern = #"^https://github\.com/"# + escapedRepo + #"/releases/download/v[0-9]+\.[0-9]+\.[0-9]+/[a-zA-Z0-9][a-zA-Z0-9._-]*\.eldenpack$"#
            return item.downloadURL.range(of: pattern, options: .regularExpression) != nil
                && !item.downloadURL.contains("..")
        }
        return false
    }

    static func decodeRepoPayload(
        _ data: Data,
        repository: String,
        stars: Int? = nil,
        updatedAt: String? = nil
    ) -> [EldenStoreCatalogItem] {
        let decoder = JSONDecoder()
        let rawItems: [EldenStoreCatalogItem]
        if let collection = try? decoder.decode(EldenStoreCatalog.self, from: data),
           collection.schemaVersion == 2 {
            rawItems = collection.items
        } else if let single = try? decoder.decode(EldenStoreCatalogItem.self, from: data) {
            rawItems = [single]
        } else {
            return []
        }
        var seen = Set<String>()
        var out: [EldenStoreCatalogItem] = []
        for raw in rawItems where matches(raw, repository: repository) {
            if seen.insert(raw.id.lowercased()).inserted {
                out.append(raw.enriched(stars: stars, updatedAt: updatedAt, sourceRepo: repository))
            }
        }
        return out
    }

    private func fetchFirstMirrored(_ rawURL: String) async -> Data? {
        for url in EldenPluginFeedURLResolver.candidateURLs(for: rawURL, preferMirrors: true) {
            if Task.isCancelled { return nil }
            if let data = try? await fetch(url) {
                return data
            }
        }
        return nil
    }

    private func loadCommunityIndex() async throws -> Snapshot {
        var failure: Error = FetchError.invalid
        for url in EldenPluginFeedURLResolver.communityIndexURLs() {
            try Task.checkCancellation()
            do {
                let data = try await fetch(url)
                let doc = try JSONDecoder().decode(EldenStoreCatalog.self, from: data)
                guard doc.schemaVersion == 2 else { throw FetchError.invalid }
                var listings: [Listing] = []
                for item in doc.items {
                    if let repo = item.sourceRepo, !repo.isEmpty {
                        guard Self.matches(item, repository: repo) else { continue }
                        listings.append(Listing(feedName: repo, sourceKind: .community, item: item))
                    } else if Self.valid(item) {
                        listings.append(Listing(feedName: doc.feedName, sourceKind: .community, item: item))
                    }
                }
                let feeds = (doc.discoveredFeeds ?? []).filter(Self.validDiscoveredFeed)
                return Snapshot(listings: listings, discoveredFeeds: feeds)
            } catch {
                failure = error
            }
        }
        throw failure
    }

    private func github(previous: Snapshot?) async throws -> Snapshot {
        var repoMap: [String: SearchPage.Repository] = [:]
        var incomplete = false
        for page in 1...10 {
            try Task.checkCancellation()
            let url = URL(string: "https://api.github.com/search/repositories?q=topic%3Aelden-plugin+is%3Apublic+archived%3Afalse+fork%3Atrue&sort=updated&per_page=100&page=\(page)")!
            let results = try JSONDecoder().decode(SearchPage.self, from: await fetch(url))
            for repo in results.items {
                if repo.full_name.range(of: #"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil {
                    repoMap[repo.full_name] = repo
                }
            }
            incomplete = incomplete || results.incomplete_results || results.total_count > 1000
            if page * 100 >= results.total_count || results.items.isEmpty { break }
        }
        let repositories = repoMap.keys.sorted()
        var result = Snapshot()
        let old = previous?.listings ?? []
        if incomplete {
            let foundSet = Set(repositories)
            result.listings = old.filter { !foundSet.contains($0.feedName) }
            result.failures.append("GitHub 搜索结果不完整")
        }
        for start in stride(from: 0, to: repositories.count, by: 6) {
            try Task.checkCancellation()
            await withTaskGroup(of: (String, [EldenStoreCatalogItem]).self) { group in
                for name in repositories[start..<min(start + 6, repositories.count)] {
                    let meta = repoMap[name]
                    group.addTask {
                        let rawURL = "https://github.com/\(name)/releases/latest/download/elden-plugin.json"
                        guard let data = await fetchFirstMirrored(rawURL) else { return (name, []) }
                        let items = Self.decodeRepoPayload(
                            data,
                            repository: name,
                            stars: meta?.stargazers_count,
                            updatedAt: meta?.pushed_at ?? meta?.updated_at
                        )
                        return (name, items)
                    }
                }
                for await (name, items) in group {
                    if !items.isEmpty {
                        for item in items {
                            result.listings.append(Listing(feedName: name, sourceKind: .community, item: item))
                        }
                    } else {
                        let priorForRepo = old.filter { $0.feedName == name }
                        if !priorForRepo.isEmpty {
                            result.listings.append(contentsOf: priorForRepo)
                            result.failures.append(name)
                        }
                    }
                }
            }
        }
        result.listings.sort { $0.id < $1.id }
        // Best-effort third-party feed discovery (topic:elden-plugin-feed)
        if let feedSearch = try? await discoverGitHubFeeds() {
            result.discoveredFeeds = feedSearch
        } else {
            result.discoveredFeeds = previous?.discoveredFeeds ?? []
        }
        return result
    }

    private func discoverGitHubFeeds() async throws -> [EldenDiscoveredFeed] {
        let url = URL(string: "https://api.github.com/search/repositories?q=topic%3Aelden-plugin-feed+is%3Apublic+archived%3Afalse+fork%3Atrue&sort=updated&per_page=100&page=1")!
        let page = try JSONDecoder().decode(SearchPage.self, from: await fetch(url))
        let repos = page.items.filter {
            $0.full_name.range(of: #"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil
                && $0.full_name.lowercased() != Self.officialRepoLower
        }
        var feeds: [EldenDiscoveredFeed] = []
        for start in stride(from: 0, to: repos.count, by: 6) {
            try Task.checkCancellation()
            await withTaskGroup(of: EldenDiscoveredFeed?.self) { group in
                for repo in repos[start..<min(start + 6, repos.count)] {
                    group.addTask {
                        let branch = repo.default_branch ?? "main"
                        let candidates = [
                            "https://raw.githubusercontent.com/\(repo.full_name)/\(branch)/plugins-v2.json",
                            "https://raw.githubusercontent.com/\(repo.full_name)/\(branch)/registry/plugins-v2.json",
                            "https://github.com/\(repo.full_name)/releases/latest/download/elden-plugin-feed.json",
                        ]
                        for rawURL in candidates {
                            guard let data = await fetchFirstMirrored(rawURL),
                                  let cat = try? JSONDecoder().decode(EldenStoreCatalog.self, from: data),
                                  cat.schemaVersion == 2 else { continue }
                            let validCount = cat.items.filter(Self.valid).count
                            guard validCount > 0 else { continue }
                            let feed = EldenDiscoveredFeed(
                                id: "feed.github." + repo.full_name.lowercased().replacingOccurrences(of: "/", with: "."),
                                name: cat.feedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? repo.full_name : cat.feedName,
                                description: repo.description,
                                url: rawURL,
                                repoURL: "https://github.com/\(repo.full_name)",
                                author: repo.full_name.split(separator: "/").first.map(String.init),
                                stars: repo.stargazers_count,
                                updatedAt: repo.pushed_at ?? repo.updated_at ?? cat.updatedAt,
                                itemCount: validCount
                            )
                            if Self.validDiscoveredFeed(feed) { return feed }
                        }
                        return nil
                    }
                }
                for await feed in group {
                    if let feed { feeds.append(feed) }
                }
            }
        }
        return feeds.sorted { ($0.stars ?? 0) > ($1.stars ?? 0) || (($0.stars ?? 0) == ($1.stars ?? 0) && $0.id < $1.id) }
    }

    private func catalog(_ data: Data, feed: EldenPluginFeedSource) throws -> [Listing] {
        let catalog = try JSONDecoder().decode(EldenStoreCatalog.self, from: data)
        guard catalog.schemaVersion == 2 else { throw FetchError.invalid }
        let items = catalog.items.filter(Self.valid)
        if !catalog.items.isEmpty && items.isEmpty { throw FetchError.invalid }
        let kind: SourceKind = feed.isOfficial ? .official : .custom
        return items.map { Listing(feedName: feed.name, sourceKind: kind, item: $0) }
    }

    private func loadFeed(_ feed: EldenPluginFeedSource) async throws -> Snapshot {
        var failure: Error = FetchError.invalid
        for url in EldenPluginFeedURLResolver.feedURLs(feed) {
            try Task.checkCancellation()
            do {
                return Snapshot(listings: try catalog(await fetch(url), feed: feed))
            } catch {
                failure = error
            }
        }
        throw failure
    }

    private func refresh(_ feed: EldenPluginFeedSource?, force: Bool) async -> Snapshot {
        let key = EldenPluginDiscovery.sha256Hex(of: Data((feed?.url ?? "github-v2").utf8))
        let file = cacheDir.appendingPathComponent(key + ".json")
        let prior = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        if !force, let prior, Date().timeIntervalSince(prior.fetchedAt) < 1800 { return prior }
        do {
            let result: Snapshot
            if let feed {
                result = try await loadFeed(feed)
            } else {
                // Primary: 1-request mirrored community index (plugin-index branch, zero charity server traffic).
                // Fallback: direct GitHub topic search with mirrored asset fetches.
                if let indexed = try? await loadCommunityIndex() {
                    result = indexed
                } else {
                    result = try await github(previous: prior)
                }
            }
            try Task.checkCancellation()
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(result).write(to: file, options: .atomic)
            return result
        } catch {
            let name = feed?.name ?? "GitHub"
            let message = (error as? FetchError) == .rateLimited ? name + " 请求限流" : name
            return Snapshot(
                listings: prior?.listings ?? [],
                discoveredFeeds: prior?.discoveredFeeds ?? [],
                failures: [message]
            )
        }
    }

    func load(_ store: EldenPluginFeedStore, force: Bool) async -> Snapshot {
        let feeds = store.feeds.filter(\.enabled).sorted { $0.isOfficial && !$1.isOfficial }
        let sources: [EldenPluginFeedSource?] = feeds.map(Optional.some) + (store.githubEnabled ? [nil] : [])
        var results = Array(repeating: Snapshot(), count: sources.count)
        await withTaskGroup(of: (Int, Snapshot).self) { group in
            for (index, feed) in sources.enumerated() {
                group.addTask { (index, await refresh(feed, force: force)) }
            }
            for await (index, result) in group { results[index] = result }
        }
        var seen = Set<String>()
        let listings = results.flatMap(\.listings).filter {
            !$0.id.hasPrefix("com.elden.example.") && seen.insert($0.id).inserted
        }
        var seenFeeds = Set<String>()
        let discoveredFeeds = results.flatMap(\.discoveredFeeds).filter {
            Self.validDiscoveredFeed($0) && seenFeeds.insert($0.url.lowercased()).inserted
        }
        return Snapshot(listings: listings, discoveredFeeds: discoveredFeeds, failures: results.flatMap(\.failures))
    }

    static func filterAndSort(
        _ listings: [Listing],
        query: String = "",
        source: PluginStoreSourceFilter = .all,
        safety: PluginStoreSafetyFilter = .all,
        sort: PluginStoreSortOrder = .recommended,
        installedVersions: [String: (version: String, isUser: Bool)] = [:],
        categoryPredicate: (Listing) -> Bool = { _ in true }
    ) -> [Listing] {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        let filtered = listings.filter { listing in
            guard categoryPredicate(listing) else { return false }
            switch source {
            case .all: break
            case .official: if listing.sourceKind != .official { return false }
            case .community: if listing.sourceKind != .community { return false }
            case .custom: if listing.sourceKind != .custom { return false }
            }
            let item = listing.item
            let installed = installedVersions[listing.id]
            switch safety {
            case .all: break
            case .declarativeOnly:
                if item.parsedKind.executesCode { return false }
            case .executableOnly:
                if !item.parsedKind.executesCode { return false }
            case .updatable:
                guard let inst = installed, inst.isUser,
                      inst.version.compare(item.version, options: .numeric) == .orderedAscending else { return false }
            case .notInstalled:
                if installed != nil { return false }
            }
            if !tokens.isEmpty {
                let haystack = [
                    item.id,
                    item.name,
                    item.description ?? "",
                    item.author ?? "",
                    listing.feedName,
                    item.sourceRepo ?? "",
                    item.parsedSlot?.displayName ?? "",
                    item.parsedSlot?.rawValue ?? "",
                    item.parsedKind.displayName,
                ]
                let matchedAll = tokens.allSatisfy { token in
                    haystack.contains { $0.localizedCaseInsensitiveContains(token) }
                }
                if !matchedAll { return false }
            }
            return true
        }

        func sourceRank(_ kind: SourceKind) -> Int {
            switch kind {
            case .official: return 0
            case .custom: return 1
            case .community: return 2
            }
        }

        return filtered.sorted { lhs, rhs in
            switch sort {
            case .recommended:
                let r1 = sourceRank(lhs.sourceKind), r2 = sourceRank(rhs.sourceKind)
                if r1 != r2 { return r1 < r2 }
                let s1 = lhs.item.stars ?? -1, s2 = rhs.item.stars ?? -1
                if s1 != s2 { return s1 > s2 }
                let u1 = lhs.item.updatedAt ?? "", u2 = rhs.item.updatedAt ?? ""
                if u1 != u2 { return u1 > u2 }
                return lhs.item.name.localizedCaseInsensitiveCompare(rhs.item.name) == .orderedAscending
            case .stars:
                let s1 = lhs.item.stars ?? -1, s2 = rhs.item.stars ?? -1
                if s1 != s2 { return s1 > s2 }
                let r1 = sourceRank(lhs.sourceKind), r2 = sourceRank(rhs.sourceKind)
                if r1 != r2 { return r1 < r2 }
                return lhs.item.name.localizedCaseInsensitiveCompare(rhs.item.name) == .orderedAscending
            case .updated:
                let u1 = lhs.item.updatedAt ?? "", u2 = rhs.item.updatedAt ?? ""
                if u1 != u2 { return u1 > u2 }
                let s1 = lhs.item.stars ?? -1, s2 = rhs.item.stars ?? -1
                if s1 != s2 { return s1 > s2 }
                return lhs.item.name.localizedCaseInsensitiveCompare(rhs.item.name) == .orderedAscending
            case .name:
                let cmp = lhs.item.name.localizedCaseInsensitiveCompare(rhs.item.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id < rhs.id
            }
        }
    }
}

enum PluginStoreSourceFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "all"
    case official = "official"
    case community = "community"
    case custom = "custom"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .all: return "全部来源"
        case .official: return "官方精选"
        case .community: return "社区发现"
        case .custom: return "自定义源"
        }
    }
}

enum PluginStoreSafetyFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "all"
    case declarativeOnly = "declarative"
    case executableOnly = "executable"
    case updatable = "updatable"
    case notInstalled = "not_installed"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .all: return "全部形态"
        case .declarativeOnly: return "零代码免授权"
        case .executableOnly: return "可执行插件"
        case .updatable: return "有可用更新"
        case .notInstalled: return "尚未安装"
        }
    }
}

enum PluginStoreSortOrder: String, CaseIterable, Identifiable, Sendable {
    case recommended = "recommended"
    case stars = "stars"
    case updated = "updated"
    case name = "name"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .recommended: return "综合推荐"
        case .stars: return "最多 Star"
        case .updated: return "最近更新"
        case .name: return "按名称"
        }
    }
}

//  AIUsageService.swift
//  Aurora — AI用量：协调本地日志扫描、CLI/官方配额查询与多账号合并
//
//  数据分两层：
//  1. 本地日志（Claude Code / Codex / opencode / WorkBuddy / Cursor）
//     → 去重后的 token 统计与 API 刊例价估算，完全离线。
//  2. 官方配额（5 小时 / 每周百分比 + 重置时间）
//     → 优先通过本机 CLI（codex app-server）或本机已登录的 Claude 凭据查询；
//       如安装了 CodexBar CLI，也会读取它汇总的全部账号官方配额。
//  配额结果带缓存（Application Support/Aurora/AI/quota-cache.json，0600），
//  重启后先显示上次结果，再按需刷新。

import AppKit
import Combine
import Foundation

struct AIQuotaCacheEntry: Codable, Equatable {
    var key: String
    var providerID: String
    var label: String?
    var email: String?
    var organization: String?
    var planLabel: String?
    var windows: [AIQuotaWindow] = []
    var creditsText: String?
    var source: String
    var origin: AIQuotaOrigin
    var updatedAt: Date
    var error: String?
    var isBridge = false
}

@MainActor
final class AIUsageService: ObservableObject {
    @Published private(set) var providers: [AIProviderUsage] = []
    @Published private(set) var isScanning = false
    @Published private(set) var lastScan: Date?
    @Published private(set) var quotaRefreshing = false
    @Published private(set) var lastQuotaRefresh: Date?
    @Published private(set) var customAccounts: [AIAccountConfig] = []
    @Published private(set) var bridgePath: String?
    @Published var quotaProbesEnabled: Bool {
        didSet {
            guard oldValue != quotaProbesEnabled else { return }
            defaults.set(quotaProbesEnabled, forKey: Keys.quotaProbes)
            if quotaProbesEnabled { Task { await refreshQuotas() } }
        }
    }
    @Published var bridgeEnabled: Bool {
        didSet {
            guard oldValue != bridgeEnabled else { return }
            defaults.set(bridgeEnabled, forKey: Keys.bridge)
            if bridgeEnabled {
                Task { await refreshQuotas() }
            } else {
                for key in quotaCache.keys where quotaCache[key]?.isBridge == true { quotaCache.removeValue(forKey: key) }
                saveQuotaCache()
                rebuildProviders()
            }
        }
    }

    private enum Keys {
        static let quotaProbes = "ai.quotaProbesEnabled"
        static let bridge = "ai.codexBarBridgeEnabled"
        static let customAccounts = "ai.customAccounts"
    }

    private let defaults: UserDefaults
    private var refreshTimer: Timer?
    private var localByProvider: [String: [AIAccountUsage]] = [:]
    private var quotaCache: [String: AIQuotaCacheEntry] = [:]
    private var quotaInFlight = false
    private var lastQuotaAttempt: Date?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.quotaProbesEnabled = defaults.object(forKey: Keys.quotaProbes) as? Bool ?? true
        self.bridgeEnabled = defaults.object(forKey: Keys.bridge) as? Bool ?? true
        if let data = defaults.data(forKey: Keys.customAccounts),
           let list = try? JSONDecoder().decode([AIAccountConfig].self, from: data) {
            customAccounts = list
        }
        bridgePath = CodexBarCLIBridge.locate()
        loadQuotaCache()
        scan()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
    }

    deinit { refreshTimer?.invalidate() }

    // MARK: - 汇总

    var withData: [AIProviderUsage] { providers.filter(\.hasData) }
    var detectedOnly: [AIProviderUsage] { providers.filter { !$0.hasData } }
    var allAccounts: [AIAccountUsage] { providers.flatMap(\.accounts) }
    var weekTotal: Int { providers.reduce(0) { $0 + $1.weekTokens } }
    var todayTotal: Int { providers.reduce(0) { $0 + $1.todayTokens } }
    var monthTotal: Int { providers.reduce(0) { $0 + $1.accounts.reduce(0) { $0 + $1.month.total } } }
    var weekBreakdown: AITokenBreakdown { providers.reduce(AITokenBreakdown()) { $0 + $1.weekBreakdown } }
    var costTotal: Double { providers.compactMap(\.cost).reduce(0, +) }
    var quotaAccountCount: Int {
        allAccounts.filter { !$0.quotaWindows.isEmpty || ($0.quotaTotal ?? 0) > 0 }.count
    }
    var accountCount: Int { allAccounts.count }
    var allDescriptors: [AIAccountDescriptor] { AIAccountDirectory.allDescriptors(custom: customAccounts) }

    // MARK: - 扫描与刷新

    func scan(forceQuota: Bool = false) {
        guard !isScanning else {
            if forceQuota { Task { await refreshQuotas() } }
            return
        }
        isScanning = true
        let custom = customAccounts
        let now = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let descriptors = AIAccountDirectory.allDescriptors(custom: custom)
            let locals = AIUsageScanners.scanAll(descriptors: descriptors, now: now)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.localByProvider = locals
                self.rebuildProviders()
                self.isScanning = false
                self.lastScan = Date()
                let due = forceQuota || self.lastQuotaAttempt == nil
                    || Date().timeIntervalSince(self.lastQuotaAttempt!) > 600
                if due, self.quotaProbesEnabled || self.bridgeEnabled {
                    Task { await self.refreshQuotas() }
                }
            }
        }
    }

    func refreshQuotas() async {
        guard quotaProbesEnabled || bridgeEnabled, !quotaInFlight else { return }
        quotaInFlight = true
        quotaRefreshing = true
        lastQuotaAttempt = Date()
        let custom = customAccounts
        let probesOn = quotaProbesEnabled
        let bridgeOn = bridgeEnabled
        let now = Date()
        let outcome = await Task.detached(priority: .utility) {
            await AIUsageService.fetchQuotas(custom: custom, probesOn: probesOn, bridgeOn: bridgeOn, now: now)
        }.value

        for (key, new) in outcome.descriptorEntries where !new.isBridge {
            if new.windows.isEmpty, let old = quotaCache[key], !old.windows.isEmpty {
                // 新查询失败或没有窗口：保留上次成功的窗口，只更新错误说明
                var merged = old
                merged.error = new.error
                merged.source = new.source
                merged.origin = new.origin
                merged.key = new.key
                merged.providerID = new.providerID
                quotaCache[key] = merged
            } else {
                quotaCache[key] = new
            }
        }
        if outcome.bridgeQueried {
            for key in quotaCache.keys where quotaCache[key]?.isBridge == true { quotaCache.removeValue(forKey: key) }
            for (key, new) in outcome.descriptorEntries where new.isBridge { quotaCache[key] = new }
        } else if !bridgeEnabled || outcome.bridgeFound == nil {
            for key in quotaCache.keys where quotaCache[key]?.isBridge == true { quotaCache.removeValue(forKey: key) }
        }
        bridgePath = outcome.bridgeFound
        lastQuotaRefresh = Date()
        saveQuotaCache()
        quotaInFlight = false
        quotaRefreshing = false
        rebuildProviders()
    }

    private struct QuotaFetchOutcome: Sendable {
        var descriptorEntries: [String: AIQuotaCacheEntry] = [:]
        var bridgeFound: String?
        var bridgeQueried = false
    }

    nonisolated private static func fetchQuotas(custom: [AIAccountConfig], probesOn: Bool,
                                                bridgeOn: Bool, now: Date) async -> QuotaFetchOutcome {
        var outcome = QuotaFetchOutcome()
        if probesOn {
            let codexDirs = AIAccountDirectory.discover(providerID: "codex", custom: custom)
            let claudeDirs = AIAccountDirectory.discover(providerID: "claude", custom: custom)
            await withTaskGroup(of: (String, String, AIQuotaProbeResult?).self) { group in
                for descriptor in codexDirs {
                    group.addTask {
                        let result = await CodexCLIQuotaProbe.probe(home: descriptor.dir)
                        return (descriptor.id, "codex", result)
                    }
                }
                for descriptor in claudeDirs {
                    group.addTask {
                        let result = await ClaudeOAuthQuotaProbe.probe(configDir: descriptor.dir,
                                                                       isDefault: descriptor.isDefault)
                        return (descriptor.id, "claude", result)
                    }
                }
                for await (id, providerID, result) in group {
                    let source = providerID == "codex" ? "Codex CLI" : "Claude OAuth"
                    let origin: AIQuotaOrigin = providerID == "codex" ? .cli : .oauth
                    if let result, !result.windows.isEmpty || result.error != nil {
                        outcome.descriptorEntries[id] = AIQuotaCacheEntry(
                            key: id, providerID: providerID, email: result.email,
                            organization: result.organization, planLabel: result.planLabel,
                            windows: result.windows, creditsText: result.creditsText,
                            source: result.source, origin: result.origin,
                            updatedAt: result.updatedAt, error: result.error, isBridge: false
                        )
                    } else if result == nil {
                        let message = providerID == "codex"
                            ? T("未检测到 Codex CLI，无法查询官方配额")
                            : T("未找到 Claude 登录凭据，无法查询官方配额")
                        outcome.descriptorEntries[id] = AIQuotaCacheEntry(
                            key: id, providerID: providerID, source: source, origin: origin,
                            updatedAt: now, error: message, isBridge: false
                        )
                    }
                }
            }
        }
        if bridgeOn, let executable = CodexBarCLIBridge.locate() {
            outcome.bridgeFound = executable
            outcome.bridgeQueried = true
            let accounts = await CodexBarCLIBridge.fetch(executable: executable,
                                                         providerIDs: CodexBarCLIBridge.providerIDs())
            for account in accounts {
                outcome.descriptorEntries[account.key] = AIQuotaCacheEntry(
                    key: account.key, providerID: account.providerID, label: account.label,
                    email: account.email, organization: account.organization, planLabel: account.planLabel,
                    windows: account.windows, creditsText: account.creditsText,
                    source: account.source, origin: .bridge, updatedAt: now,
                    error: account.error, isBridge: true
                )
            }
        }
        return outcome
    }

    // MARK: - 账号管理

    @discardableResult
    func addCustomAccount(providerID: String, label: String, configDir: String) -> String? {
        let trimmed = configDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return T("请填写配置目录") }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else {
            return T("目录不存在")
        }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let existing = AIAccountDirectory.discover(providerID: providerID, custom: customAccounts)
        if existing.contains(where: { $0.dirPath == standardized }) { return T("这个目录已经添加过了") }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = URL(fileURLWithPath: standardized).lastPathComponent
        customAccounts.append(AIAccountConfig(providerID: providerID,
                                              label: name.isEmpty ? fallback : name,
                                              configDir: standardized))
        persistAccounts()
        scan(forceQuota: true)
        return nil
    }

    func removeCustomAccount(_ id: UUID) {
        customAccounts.removeAll { $0.id == id }
        persistAccounts()
        scan(forceQuota: false)
    }

    private func persistAccounts() {
        if let data = try? JSONEncoder().encode(customAccounts) {
            defaults.set(data, forKey: Keys.customAccounts)
        }
    }

    // MARK: - 合并

    private func applyQuota(_ entry: AIQuotaCacheEntry?, to account: inout AIAccountUsage) {
        guard let entry else { return }
        if !entry.windows.isEmpty {
            account.quotaWindows = entry.windows
            account.quotaOrigin = entry.origin
            account.quotaSource = entry.source
            account.quotaUpdatedAt = entry.updatedAt
        }
        if let email = entry.email { account.email = email }
        if let organization = entry.organization { account.organization = organization }
        if let plan = entry.planLabel { account.planLabel = plan }
        if let credits = entry.creditsText { account.creditsText = credits }
        account.quotaError = entry.error
    }

    private func mergeBridge(_ entries: [AIQuotaCacheEntry], into accounts: inout [AIAccountUsage], providerID: String) {
        guard !entries.isEmpty else { return }
        var remaining = entries
        // 本机日志不含账号标识：只有一份账号且没有实时配额时，把第一个 CLI 账号并入本机账号
        if accounts.count == 1, !accounts[0].hasLiveQuota, let first = remaining.first {
            let sameEmail = accounts[0].email == nil || first.email == nil
                || accounts[0].email?.lowercased() == first.email?.lowercased()
            if sameEmail {
                applyQuota(first, to: &accounts[0])
                remaining.removeFirst()
            }
        }
        for entry in remaining {
            if let email = entry.email?.lowercased(),
               let index = accounts.firstIndex(where: { $0.email?.lowercased() == email }) {
                applyQuota(entry, to: &accounts[index])
                continue
            }
            if accounts.count == 1, !accounts[0].hasLiveQuota, accounts[0].email == nil {
                applyQuota(entry, to: &accounts[0])
                continue
            }
            var account = AIAccountUsage(id: entry.key, providerID: providerID,
                                         label: entry.label ?? entry.email ?? T("账号"),
                                         configDir: nil, isDefault: false)
            applyQuota(entry, to: &account)
            accounts.append(account)
        }
    }

    private func rebuildProviders() {
        let descriptors = AIAccountDirectory.allDescriptors(custom: customAccounts)
        let descriptorIDs = Set(descriptors.map(\.id))
        var bases = Self.baseProviders()
        for entry in quotaCache.values where entry.isBridge {
            if !bases.contains(where: { $0.id == entry.providerID }) {
                bases.append(AIProviderUsage(id: entry.providerID, name: Self.displayName(for: entry.providerID),
                                             symbol: "sparkle", bundleID: nil, appPath: nil, installed: true))
            }
        }
        for index in bases.indices {
            let meta = bases[index]
            var accounts = localByProvider[meta.id] ?? []
            if meta.id == "codex" || meta.id == "claude" {
                accounts = accounts.filter { descriptorIDs.contains($0.id) || $0.configDir == nil }
            }
            for descriptor in descriptors where descriptor.providerID == meta.id {
                if let accountIndex = accounts.firstIndex(where: { $0.id == descriptor.id }) {
                    applyQuota(quotaCache[descriptor.id], to: &accounts[accountIndex])
                } else if let entry = quotaCache[descriptor.id],
                          !entry.windows.isEmpty || entry.email != nil || entry.planLabel != nil {
                    var account = AIAccountUsage(id: descriptor.id, providerID: meta.id, label: descriptor.label,
                                                 configDir: descriptor.dirPath, isDefault: descriptor.isDefault)
                    applyQuota(entry, to: &account)
                    accounts.append(account)
                }
            }
            let bridges = quotaCache.values
                .filter { $0.isBridge && $0.providerID == meta.id }
                .sorted { ($0.email ?? $0.label ?? "") < ($1.email ?? $1.label ?? "") }
            mergeBridge(bridges, into: &accounts, providerID: meta.id)
            bases[index].accounts = accounts
            let hasUsage = accounts.contains { $0.week.total > 0 || $0.month.total > 0 || $0.hasQuota || ($0.quotaTotal ?? 0) > 0 }
            bases[index].installed = meta.installed || hasUsage
            bases[index].icon = Self.icon(for: bases[index])
        }
        var list = bases.filter { $0.installed || $0.hasData }
        list.sort { lhs, rhs in
            if lhs.hasData != rhs.hasData { return lhs.hasData }
            if lhs.weekTokens != rhs.weekTokens { return lhs.weekTokens > rhs.weekTokens }
            if lhs.installed != rhs.installed { return lhs.installed }
            return lhs.name < rhs.name
        }
        providers = list
    }

    // MARK: - 预置提供商

    private static func displayName(for providerID: String) -> String {
        switch providerID {
        case "gemini": return "Gemini"
        case "copilot": return "GitHub Copilot"
        case "antigravity": return "Antigravity"
        case "cursor": return "Cursor"
        default: return providerID.capitalized
        }
    }

    private static func baseProviders() -> [AIProviderUsage] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let hasCodex = fm.fileExists(atPath: home.appendingPathComponent(".codex").path)
            || CodexCLIQuotaProbe.locate() != nil
        let hasClaude = fm.fileExists(atPath: home.appendingPathComponent(".claude").path)
            || fm.fileExists(atPath: home.appendingPathComponent(".config/claude").path)
            || CommandRunner.locate("claude") != nil
        return [
            AIProviderUsage(id: "codex", name: "Codex",
                            symbol: "chevron.left.forwardslash.chevron.right",
                            bundleID: "com.openai.codex", appPath: "/Applications/ChatGPT.app",
                            installed: hasCodex),
            AIProviderUsage(id: "claude", name: "Claude Code", symbol: "a.circle.fill",
                            bundleID: "com.anthropic.claudefordesktop", appPath: "/Applications/Claude.app",
                            installed: hasClaude),
            AIProviderUsage(id: "opencode", name: "opencode", symbol: "terminal",
                            bundleID: nil, appPath: nil,
                            installed: fm.fileExists(atPath: home.appendingPathComponent(".local/share/opencode/opencode.db").path)),
            AIProviderUsage(id: "workbuddy", name: "WorkBuddy", symbol: "sparkle.magnifyingglass",
                            bundleID: "com.tencent.workbuddy.mac", appPath: nil,
                            installed: fm.fileExists(atPath: home.appendingPathComponent(".workbuddy/workbuddy.db").path)),
            AIProviderUsage(id: "cursor", name: "Cursor", symbol: "cursorarrow.rays",
                            bundleID: "com.todesktop.230313mzl4w4u92", appPath: "/Applications/Cursor.app",
                            installed: fm.fileExists(atPath: "/Applications/Cursor.app")
                                || fm.fileExists(atPath: home.appendingPathComponent(".cursor/projects").path)),
            AIProviderUsage(id: "gemini", name: "Gemini", symbol: "diamond",
                            bundleID: nil, appPath: "/Applications/Gemini.app",
                            installed: fm.fileExists(atPath: home.appendingPathComponent(".gemini").path)
                                || fm.fileExists(atPath: "/Applications/Gemini.app"),
                            note: T("本地日志不含配额，可由 CodexBar CLI 读取")),
            AIProviderUsage(id: "antigravity", name: "Antigravity", symbol: "diamond.fill",
                            bundleID: "com.google.antigravity", appPath: "/Applications/Antigravity.app",
                            installed: fm.fileExists(atPath: home.appendingPathComponent(".gemini/antigravity").path)
                                || fm.fileExists(atPath: "/Applications/Antigravity.app")
                                || fm.fileExists(atPath: "/Applications/Gemini.app"),
                            note: T("会话库为加密格式，系统未提供可读用量")),
            AIProviderUsage(id: "copilot", name: "GitHub Copilot", symbol: "bird",
                            bundleID: nil, appPath: nil,
                            installed: fm.fileExists(atPath: home.appendingPathComponent(".copilot").path),
                            note: T("本地日志不含配额，可由 CodexBar CLI 读取")),
            AIProviderUsage(id: "deepseek", name: "DeepSeek Harness", symbol: "waveform",
                            bundleID: "com.deepseek.dsh", appPath: "/Applications/DeepSeek Harness.app",
                            installed: fm.fileExists(atPath: "/Applications/DeepSeek Harness.app")
                                || fm.fileExists(atPath: home.appendingPathComponent("Applications/DeepSeek Harness.app").path)
                                || fm.fileExists(atPath: home.appendingPathComponent("Library/Application Support/@deepseek-ai/dsh-desktop").path),
                            note: T("桌面端未写入可读的用量日志")),
            AIProviderUsage(id: "chatgpt-desktop", name: "ChatGPT", symbol: "brain.head.profile",
                            bundleID: nil, appPath: "/Applications/ChatGPT.app",
                            installed: fm.fileExists(atPath: "/Applications/ChatGPT.app"),
                            note: T("桌面客户端不写本地用量")),
            AIProviderUsage(id: "claude-desktop", name: "Claude Desktop", symbol: "text.bubble",
                            bundleID: "com.anthropic.claudefordesktop", appPath: "/Applications/Claude.app",
                            installed: fm.fileExists(atPath: "/Applications/Claude.app"),
                            note: T("桌面客户端不写本地用量"))
        ]
    }

    private static func icon(for provider: AIProviderUsage) -> NSImage? {
        if let bundleID = provider.bundleID,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 56, height: 56)
            return icon
        }
        if let path = provider.appPath, FileManager.default.fileExists(atPath: path) {
            let icon = NSWorkspace.shared.icon(forFile: path)
            icon.size = NSSize(width: 56, height: 56)
            return icon
        }
        return BrandMarks.image(for: provider.id, size: 56)
    }

    // MARK: - 配额缓存

    private var cacheURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aurora/AI", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent("quota-cache.json")
    }

    private func loadQuotaCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let list = try? JSONDecoder().decode([AIQuotaCacheEntry].self, from: data) else { return }
        var map: [String: AIQuotaCacheEntry] = [:]
        for entry in list { map[entry.key] = entry }
        quotaCache = map
        lastQuotaRefresh = list.map(\.updatedAt).max()
    }

    private func saveQuotaCache() {
        let url = cacheURL
        guard let data = try? JSONEncoder().encode(Array(quotaCache.values)) else { return }
        let tmp = url.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

extension AIProviderUsage {
    var displayNote: String? {
        if hasData { return nil }
        if let note = accounts.compactMap(\.note).first(where: { !$0.isEmpty }) { return note }
        return note
    }
}

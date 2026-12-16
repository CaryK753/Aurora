//  AIUsageModels.swift
//  Aurora — AI用量：数据模型、模型定价与聚合
//
//  口径说明（与 ccusage / CodexBar / Agentastic 一致）：
//  · 本地日志里同一条回复会被写成多行（Claude 按 content block、Codex 按 UI 刷新重复事件），
//    必须先按消息/请求去重再统计，否则会虚高一倍以上。
//  · token 拆成四档：未命中缓存的新输入、输出、缓存写入、缓存读取。缓存读取单价通常只有输入的
//    十分之一，把四档混成一个「总量」会让数字完全没有可比性。
//  · 费用按 API 刊例价估算（来自 models.dev 快照），订阅套餐下不是账单金额。

import AppKit
import Foundation

// MARK: - Token 拆分

struct AITokenBreakdown: Codable, Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// 输出里包含的推理 token（只做展示，不重复计费）。
    var reasoning = 0

    init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, reasoning: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
    }

    var total: Int { input + output + cacheRead + cacheWrite }
    var isEmpty: Bool { total == 0 }
    var freshTotal: Int { input + output }

    static func + (lhs: AITokenBreakdown, rhs: AITokenBreakdown) -> AITokenBreakdown {
        AITokenBreakdown(input: lhs.input + rhs.input,
                         output: lhs.output + rhs.output,
                         cacheRead: lhs.cacheRead + rhs.cacheRead,
                         cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
                         reasoning: lhs.reasoning + rhs.reasoning)
    }

    static func += (lhs: inout AITokenBreakdown, rhs: AITokenBreakdown) {
        lhs = lhs + rhs
    }

    /// 逐项相减并夹到 0，用于累计计数的差分。
    static func - (lhs: AITokenBreakdown, rhs: AITokenBreakdown) -> AITokenBreakdown {
        AITokenBreakdown(input: max(0, lhs.input - rhs.input),
                         output: max(0, lhs.output - rhs.output),
                         cacheRead: max(0, lhs.cacheRead - rhs.cacheRead),
                         cacheWrite: max(0, lhs.cacheWrite - rhs.cacheWrite),
                         reasoning: max(0, lhs.reasoning - rhs.reasoning))
    }
}

// MARK: - 定价

struct AIModelPrice: Equatable, Sendable {
    /// 美元 / 百万 token
    let input: Double
    let output: Double
    let cacheRead: Double
    let cacheWrite: Double

    init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead ?? input
        self.cacheWrite = cacheWrite ?? input
    }

    func cost(_ tokens: AITokenBreakdown) -> Double {
        (Double(tokens.input) * input
         + Double(tokens.output) * output
         + Double(tokens.cacheRead) * cacheRead
         + Double(tokens.cacheWrite) * cacheWrite) / 1_000_000
    }
}

enum AIPricing {
    /// 定价快照来源与时间，界面会直接展示，避免把估算当成账单。
    static let snapshotName = "models.dev 2026-12"

    private struct Entry {
        let key: String
        let price: AIModelPrice
    }

    /// 长键在前，保证先把 "gpt-5.4-mini" 匹配完再落到 "gpt-5.4"。
    private static let entries: [Entry] = {
        let raw: [(String, Double, Double, Double?, Double?)] = [
            // Anthropic
            ("claude-fable-5-2", 8, 40, 0.2, 10),
            ("claude-fable-5-1", 10, 50, 0.25, 12.5),
            ("claude-fable-5", 10, 50, 1, 12.5),
            ("claude-sonnet-5-5", 2, 10, 0.1, 2.5),
            ("claude-sonnet-5", 2, 10, 0.2, 2.5),
            ("claude-opus-5-5", 4, 20, 0.2, 5),
            ("claude-opus-5", 5, 25, 0.5, 6.25),
            ("claude-opus-4-8", 5, 25, 0.5, 6.25),
            ("claude-opus-4-7", 5, 25, 0.5, 6.25),
            ("claude-opus-4-6", 5, 25, 0.5, 6.25),
            ("claude-opus-4-5", 5, 25, 0.5, 6.25),
            ("claude-opus-4-1", 15, 75, 1.5, 18.75),
            ("claude-opus-4", 15, 75, 1.5, 18.75),
            ("claude-sonnet-4-6", 3, 15, 0.3, 3.75),
            ("claude-sonnet-4-5", 3, 15, 0.3, 3.75),
            ("claude-sonnet-4", 3, 15, 0.3, 3.75),
            ("claude-haiku-5-5", 0.1, 0.5, 0.01, 0.125),
            ("claude-haiku-4-5", 1, 5, 0.1, 1.25),
            ("claude-haiku-4", 1, 5, 0.1, 1.25),
            ("claude-3-7-sonnet", 3, 15, 0.3, 3.75),
            ("claude-3-5-sonnet", 3, 15, 0.3, 3.75),
            ("claude-3-5-haiku", 0.8, 4, 0.08, 1),
            // OpenAI
            ("gpt-6.3-astra", 8, 40, 0.4, 10),
            ("gpt-6.3-astra-healthcare", 8, 40, 0.4, 10),
            ("gpt-6.2-astra", 8, 40, 0.4, 10),
            ("gpt-6.2-astra-healthcare", 8, 40, 0.4, 10),
            ("gpt-6-astra", 10, 50, 1, 12.5),
            ("gpt-6-astra-healthcare", 10, 50, 1, 12.5),
            ("gpt-6.1-terra", 1, 5, 0.05, 1.25),
            ("gpt-6.1-terra-healthcare", 1, 5, 0.05, 1.25),
            ("gpt-6.2-sol", 2, 10, 0.1, 2.5),
            ("gpt-6.2-sol-healthcare", 2, 10, 0.1, 2.5),
            ("gpt-6.1-sol", 2, 10, 0.1, 2.5),
            ("gpt-6.1-sol-healthcare", 2, 10, 0.1, 2.5),
            ("gpt-6-sol", 2, 10, 0.2, 2.5),
            ("gpt-6-luna", 0.1, 0.5, 0.01, 0.125),
            ("gpt-6-luna-healthcare", 0.1, 0.5, 0.01, 0.125),
            ("gpt-5.6-sol", 5, 30, 0.5, 6.25),
            ("gpt-5.6-terra", 2, 12, 0.2, 2.5),
            ("gpt-5.6-luna", 0.2, 1.2, 0.02, 0.25),
            ("gpt-5.6", 5, 30, 0.5, 6.25),
            ("gpt-5.5-pro", 30, 180, nil, nil),
            ("gpt-5.5", 5, 30, 0.5, 6.25),
            ("gpt-5.4-pro", 30, 180, nil, nil),
            ("gpt-5.4-mini", 0.75, 4.5, 0.075, nil),
            ("gpt-5.4-nano", 0.2, 1.25, 0.02, nil),
            ("gpt-5.4", 2.5, 15, 0.25, 2.5),
            ("gpt-5.3-codex", 1.75, 14, 0.175, nil),
            ("gpt-5.2-pro", 21, 168, nil, nil),
            ("gpt-5.2", 1.75, 14, 0.175, nil),
            ("gpt-5.1-codex-max", 1.25, 10, 0.125, nil),
            ("gpt-5.1-codex-mini", 0.25, 2, 0.025, nil),
            ("gpt-5.1-codex", 1.25, 10, 0.125, nil),
            ("gpt-5.1", 1.25, 10, 0.125, nil),
            ("gpt-5-codex", 1.25, 10, 0.125, nil),
            ("gpt-5-mini", 0.25, 2, 0.025, nil),
            ("gpt-5-nano", 0.05, 0.4, 0.005, nil),
            ("gpt-5", 1.25, 10, 0.125, nil),
            ("o4-mini", 1.1, 4.4, 0.275, nil),
            ("o3", 2, 8, 0.5, nil),
            // Google
            ("gemini-3.8-flash", 0.75, 3.75, 0.075, nil),
            ("gemini-3.7-flash", 0.75, 3.75, 0.075, nil),
            ("gemini-3.6-flash", 0.75, 3.75, 0.075, nil),
            ("gemini-3.5-flash-lite", 0.3, 2.5, 0.03, nil),
            ("gemini-3.5-flash", 1.5, 9, 0.15, nil),
            ("gemini-3.1-pro-preview", 2, 12, 0.2, nil),
            ("gemini-3.1-flash-lite", 0.25, 1.5, 0.025, nil),
            ("gemini-3-flash-preview", 0.5, 3, 0.05, nil),
            ("gemini-2.5-pro", 0.75, 3.75, 0.075, nil),
            ("gemini-2.5-flash-lite", 0.1, 0.4, 0.01, nil),
            ("gemini-2.5-flash", 0.3, 2.5, 0.03, nil),
            // DeepSeek
            ("deepseek-v4-flash", 0.15, 0.6, 0.003, nil),
            ("deepseek-v4-pro", 0.66, 1.98, 0.022, nil),
            ("deepseek-chat", 0.28, 0.42, 0.028, nil),
            ("deepseek-reasoner", 0.28, 0.42, 0.028, nil),
            // Moonshot / Kimi
            ("kimi-k3.1-pro-highspeed", 4, 20, 0.2, 4),
            ("kimi-k3.1-pro", 2, 10, 0.2, 2),
            ("kimi-k3", 3, 15, 0.3, 3),
            ("kimi-k2.7-code-highspeed", 1.9, 8, 0.38, nil),
            ("kimi-k2.7-code", 0.95, 4, 0.19, nil),
            ("kimi-k2.6", 0.95, 4, 0.16, nil),
            // Zhipu GLM
            ("glm-5.4", 1.19516, 4.18306, 0.29879, 0),
            ("glm-5.3", 1.19516, 4.18306, 0.29879, 0),
            ("glm-5.2", 1.19516, 4.18306, 0.29879, 0),
            ("glm-5", 0.59758, 2.68911, 0.1494, 0),
            ("glm-4.7", 0.44819, 2.09153, 0.08964, 0),
            // xAI
            ("grok-4.7", 2, 6, 0.5, nil),
            ("grok-4.6", 2, 6, 0.5, nil),
            ("grok-4.5", 2, 6, 0.3, nil),
            ("grok-4.3", 1.25, 2.5, 0.2, nil),
            // MiniMax
            ("minimax-m3.1-flash", 0.15, 0.6, 0.015, nil),
            ("minimax-m4-highspeed", 1.6, 6.2, 0.1, nil),
            ("minimax-m4", 0.8, 3.1, 0.05, nil),
            ("minimax-m3", 0.3, 1.2, 0.06, nil),
            ("minimax-m2.7", 0.3, 1.2, 0.06, 0.375),
            ("minimax-m2.5", 0.3, 1.2, 0.03, 0.375),
            // Qwen
            ("qwen3.8-max", 2, 6, 0.25, 2.5),
            ("qwen3.8-flash", 0.113, 0.382, 0.014, 0.177),
            ("qwen3.7-max", 2.5, 7.5, 0.5, 3.125),
            ("qwen3.7-plus", 0.276, 1.101, 0.056, 0.344),
            ("qwen3.7-flash", 0.03, 0.13, 0.006, 0.0375),
            ("qwen3.6-plus", 0.5, 3, 0.05, 0.625),
            ("qwen3.6-flash", 0.25, 1.5, 0.025, 0.3125),
            ("qwen3-coder-flash", 0.3, 1.5, 0.06, 0.375),
            ("qwen3.5-plus", 0.4, 2.4, 0.04, 0.5),
            ("qwen3.5-flash", 0.1, 0.4, 0.01, 0.125)
        ]
        return raw
            .map { Entry(key: $0.0, price: AIModelPrice(input: $0.1, output: $0.2, cacheRead: $0.3, cacheWrite: $0.4)) }
            .sorted { $0.key.count > $1.key.count }
    }()

    private static let exact: [String: AIModelPrice] = {
        var map: [String: AIModelPrice] = [:]
        for entry in entries where map[entry.key] == nil { map[entry.key] = entry.price }
        return map
    }()

    /// 归一化模型名：去 provider 前缀、去 :tag、去掉 -20251101 这类日期尾巴。
    static func normalized(_ raw: String) -> String {
        var value = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = value.lastIndex(of: "/") { value = String(value[value.index(after: slash)...]) }
        if let colon = value.firstIndex(of: ":") { value = String(value[..<colon]) }
        while let range = value.range(of: "-20\\d{6}$", options: .regularExpression) {
            value.removeSubrange(range)
        }
        return value
    }

    static func price(for model: String) -> AIModelPrice? {
        let name = normalized(model)
        guard !name.isEmpty, name != "unknown", name != "<synthetic>" else { return nil }
        if let match = exact[name] { return match }
        for entry in entries where name.contains(entry.key) {
            guard let range = name.range(of: entry.key) else { continue }
            let beforeOK = range.lowerBound == name.startIndex
                || !isAlnum(name[name.index(before: range.lowerBound)])
            let afterOK = range.upperBound == name.endIndex
                || !isAlnum(name[range.upperBound])
            if beforeOK && afterOK { return entry.price }
        }
        return nil
    }

    static func cost(for model: String, tokens: AITokenBreakdown) -> Double? {
        guard let price = price(for: model) else { return nil }
        return price.cost(tokens)
    }

    private static func isAlnum(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}

// MARK: - 配额窗口与节奏

enum AIPaceState: String, Codable, Sendable {
    case ahead      // 用得比时间进度快
    case reserve    // 比时间进度宽裕
    case onTrack
}

struct AIPace: Equatable, Sendable {
    let deltaPercent: Double
    let expectedPercent: Double
    let state: AIPaceState
}

struct AIQuotaWindow: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var label: String
    /// 0…100
    var usedPercent: Double
    var resetsAt: Date?
    var windowMinutes: Int

    func pace(now: Date = Date()) -> AIPace? {
        guard windowMinutes > 0, let resetsAt else { return nil }
        let total = Double(windowMinutes) * 60
        let start = resetsAt.addingTimeInterval(-total)
        let elapsed = now.timeIntervalSince(start)
        guard elapsed >= 0, elapsed <= total else { return nil }
        let expected = elapsed / total * 100
        let delta = usedPercent - expected
        let state: AIPaceState = delta > 8 ? .ahead : (delta < -8 ? .reserve : .onTrack)
        return AIPace(deltaPercent: delta, expectedPercent: expected, state: state)
    }
}

enum AIQuotaOrigin: String, Codable, Sendable {
    case localSnapshot
    case cli
    case oauth
    case bridge
    case workBuddy
}

// MARK: - 用量明细

struct AIModelUsage: Identifiable, Equatable, Codable, Sendable {
    var id: String { model }
    var model: String
    var breakdown: AITokenBreakdown
    var cost: Double?
}

struct AIDailyUsage: Identifiable, Equatable, Codable, Sendable {
    var id: Date { date }
    var date: Date
    var breakdown: AITokenBreakdown
    var cost: Double?
}

/// 5 小时计费块（Claude 订阅的会话窗口）。由本地日志时间戳按 ccusage 规则重建。
struct AIBlockUsage: Equatable, Codable, Sendable {
    var start: Date
    var end: Date
    var breakdown: AITokenBreakdown
    var cost: Double?
    var projectedTokens: Int?
}

/// 扫描阶段的中性事件，聚合时统一去重后计价。
struct AIUsageEvent: Sendable {
    var date: Date
    var model: String
    var breakdown: AITokenBreakdown
    var sessionID: String?
    var project: String?
}

// MARK: - 账号

struct AIAccountUsage: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var providerID: String
    var label: String
    var email: String?
    var organization: String?
    var planLabel: String?
    var configDir: String?
    var isDefault = false

    var quotaWindows: [AIQuotaWindow] = []
    var quotaOrigin: AIQuotaOrigin?
    var quotaSource: String?
    var quotaUpdatedAt: Date?
    var quotaError: String?
    var creditsText: String?

    var today = AITokenBreakdown()
    var week = AITokenBreakdown()
    var month = AITokenBreakdown()
    var costToday: Double?
    var costWeek: Double?
    var costMonth: Double?
    var daily: [AIDailyUsage] = []
    var models: [AIModelUsage] = []
    var activeBlock: AIBlockUsage?
    var sessions = 0
    var lastActive: Date?
    var localSourceNote: String?
    var note: String?
    var quotaUsed: Int?
    var quotaTotal: Int?
    var unpricedModels: [String] = []

    var weekTokens: Int { week.total }
    var todayTokens: Int { today.total }
    var windowTokens: Int { activeBlock?.breakdown.total ?? 0 }
    var cost: Double? { costWeek }
    var displayName: String {
        if let email, !email.isEmpty { return email }
        return label
    }
    var hasLocalData: Bool { week.total > 0 || month.total > 0 || sessions > 0 }
    var hasQuota: Bool { !quotaWindows.isEmpty || (quotaTotal ?? 0) > 0 }
    var hasLiveQuota: Bool {
        guard !quotaWindows.isEmpty else { return false }
        return quotaOrigin == .cli || quotaOrigin == .oauth || quotaOrigin == .bridge
    }
}

struct AIProviderUsage: Identifiable {
    enum Source {
        case localLog
        case desktopOnly
    }

    let id: String
    var name: String
    var symbol: String
    var bundleID: String?
    var appPath: String?
    var installed: Bool
    var note: String?
    var icon: NSImage?
    var accounts: [AIAccountUsage] = []

    var hasData: Bool {
        accounts.contains { $0.week.total > 0 || $0.month.total > 0 || $0.hasQuota || ($0.quotaTotal ?? 0) > 0 }
    }
    var source: Source { hasData ? .localLog : .desktopOnly }
    var weekTokens: Int { accounts.reduce(0) { $0 + $1.week.total } }
    var todayTokens: Int { accounts.reduce(0) { $0 + $1.today.total } }
    var sessionCount: Int { accounts.reduce(0) { $0 + $1.sessions } }
    var lastActive: Date? { accounts.compactMap(\.lastActive).max() }
    var planLabel: String? { accounts.compactMap(\.planLabel).first }
    var quotaWindows: [AIQuotaWindow] { accounts.first(where: { !$0.quotaWindows.isEmpty })?.quotaWindows ?? [] }
    var cost: Double? {
        let values = accounts.compactMap(\.costWeek)
        return values.isEmpty ? nil : values.reduce(0, +)
    }
    /// 7 天合计的 token 拆分与估算费用（跨账号）。
    var weekBreakdown: AITokenBreakdown {
        accounts.reduce(AITokenBreakdown()) { $0 + $1.week }
    }
}

// MARK: - 账号目录

struct AIAccountConfig: Codable, Identifiable, Equatable {
    var id = UUID()
    var providerID: String
    var label: String
    var configDir: String
}

struct AIAccountDescriptor: Identifiable, Hashable, Codable {
    var providerID: String
    var label: String
    var dirPath: String
    var isDefault = false
    var id: String { "\(providerID)|\(dirPath)" }
    var dir: URL { URL(fileURLWithPath: dirPath) }
}

enum AIAccountDirectory {
    /// 默认目录 + 环境变量（CODEX_HOME / CLAUDE_CONFIG_DIR，支持逗号分隔）+ 用户自定义账号。
    static func discover(providerID: String, custom: [AIAccountConfig],
                         home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [AIAccountDescriptor] {
        let fm = FileManager.default
        let isCodex = providerID == "codex"
        let envKey = isCodex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"
        let defaultDir = home.appendingPathComponent(isCodex ? ".codex" : ".claude")
        var result: [AIAccountDescriptor] = []
        var seen = Set<String>()

        func normalizedPath(_ path: String) -> String {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        }
        func add(_ path: String, label: String, isDefault: Bool, requireExists: Bool) {
            let resolved = normalizedPath(path)
            if requireExists, !fm.fileExists(atPath: resolved) { return }
            guard seen.insert(resolved).inserted else { return }
            result.append(AIAccountDescriptor(providerID: providerID, label: label, dirPath: resolved, isDefault: isDefault))
        }

        add(defaultDir.path, label: "默认", isDefault: true, requireExists: false)
        if let raw = ProcessInfo.processInfo.environment[envKey], !raw.isEmpty {
            for part in raw.split(separator: ",") {
                let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                add(text, label: URL(fileURLWithPath: normalizedPath(text)).lastPathComponent, isDefault: false, requireExists: true)
            }
        }
        for item in custom where item.providerID == providerID {
            let fallback = URL(fileURLWithPath: normalizedPath(item.configDir)).lastPathComponent
            let label = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            add(item.configDir, label: label.isEmpty ? fallback : label, isDefault: false, requireExists: true)
        }
        return result
    }

    static func allDescriptors(custom: [AIAccountConfig]) -> [AIAccountDescriptor] {
        discover(providerID: "codex", custom: custom) + discover(providerID: "claude", custom: custom)
    }
}

// MARK: - 聚合

struct AIUsageSummary: Sendable {
    var today = AITokenBreakdown()
    var week = AITokenBreakdown()
    var month = AITokenBreakdown()
    var costToday: Double?
    var costWeek: Double?
    var costMonth: Double?
    var daily: [AIDailyUsage] = []
    var models: [AIModelUsage] = []
    var activeBlock: AIBlockUsage?
    var sessions = 0
    var lastActive: Date?
    var unpricedModels: [String] = []
}

enum AIUsageAggregator {
    /// 去重后的用量事件 → 今日 / 近 7 天 / 近 30 天、按天、按模型、当前 5 小时块。
    static func summarize(events: [AIUsageEvent], now: Date = Date(),
                          calendar: Calendar = .current) -> AIUsageSummary {
        var summary = AIUsageSummary()
        guard !events.isEmpty else { return summary }

        let sorted = events.sorted { $0.date < $1.date }
        let startOfToday = calendar.startOfDay(for: now)
        let weekStart = now.addingTimeInterval(-7 * 86_400)
        let monthStart = now.addingTimeInterval(-30 * 86_400)

        var todayPriced = false, weekPriced = false, monthPriced = false
        var todayCost = 0.0, weekCost = 0.0, monthCost = 0.0
        var unpriced = Set<String>()
        var sessionIDs = Set<String>()
        var modelBuckets: [String: (AITokenBreakdown, Double, Bool)] = [:]
        var dayBuckets: [Date: (AITokenBreakdown, Double, Bool)] = [:]

        for event in sorted {
            let cost = AIPricing.cost(for: event.model, tokens: event.breakdown)
            if cost == nil, event.breakdown.total > 0 { unpriced.insert(event.model) }
            if let session = event.sessionID, !session.isEmpty { sessionIDs.insert(session) }
            if summary.lastActive == nil || event.date > summary.lastActive! { summary.lastActive = event.date }

            if event.date >= startOfToday { summary.today += event.breakdown }
            if event.date >= weekStart {
                summary.week += event.breakdown
                var bucket = modelBuckets[event.model] ?? (AITokenBreakdown(), 0, false)
                bucket.0 += event.breakdown
                if let cost { bucket.1 += cost; bucket.2 = true }
                modelBuckets[event.model] = bucket
            }
            if event.date >= monthStart { summary.month += event.breakdown }

            if event.date >= startOfToday, let cost { todayPriced = true; todayCost += cost }
            if event.date >= weekStart, let cost { weekPriced = true; weekCost += cost }
            if event.date >= monthStart, let cost { monthPriced = true; monthCost += cost }

            let day = calendar.startOfDay(for: event.date)
            if day >= calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? weekStart {
                var bucket = dayBuckets[day] ?? (AITokenBreakdown(), 0, false)
                bucket.0 += event.breakdown
                if let cost { bucket.1 += cost; bucket.2 = true }
                dayBuckets[day] = bucket
            }
        }

        summary.costToday = todayPriced ? todayCost : nil
        summary.costWeek = weekPriced ? weekCost : nil
        summary.costMonth = monthPriced ? monthCost : nil
        summary.sessions = sessionIDs.count
        summary.unpricedModels = unpriced.sorted()

        // 近 7 天模型明细：token 多的在前
        summary.models = modelBuckets.map { model, bucket in
            AIModelUsage(model: model, breakdown: bucket.0, cost: bucket.2 ? bucket.1 : nil)
        }.sorted {
            if $0.breakdown.total != $1.breakdown.total { return $0.breakdown.total > $1.breakdown.total }
            return $0.model < $1.model
        }

        var series: [AIDailyUsage] = []
        for offset in (-6)...0 {
            let day = calendar.date(byAdding: .day, value: offset, to: startOfToday) ?? startOfToday
            let bucket = dayBuckets[day] ?? (AITokenBreakdown(), 0, false)
            series.append(AIDailyUsage(date: day, breakdown: bucket.0, cost: bucket.2 ? bucket.1 : nil))
        }
        summary.daily = series
        summary.activeBlock = activeBlock(events: sorted, now: now, calendar: calendar)
        return summary
    }

    /// 5 小时计费块：首条消息所在整点开始，5 小时后结束；之后的活动开启新块。
    static func activeBlock(events: [AIUsageEvent], now: Date, calendar: Calendar = .current) -> AIBlockUsage? {
        guard let first = events.first else { return nil }
        let blockLength: TimeInterval = 5 * 3600
        func floorHour(_ date: Date) -> Date {
            calendar.dateInterval(of: .hour, for: date)?.start ?? date
        }
        var start = floorHour(first.date)
        var end = start.addingTimeInterval(blockLength)
        var tokens = AITokenBreakdown()
        var cost = 0.0
        var priced = false

        for event in events {
            if event.date >= end {
                start = floorHour(event.date)
                end = start.addingTimeInterval(blockLength)
                tokens = AITokenBreakdown()
                cost = 0
                priced = false
            }
            tokens += event.breakdown
            if let value = AIPricing.cost(for: event.model, tokens: event.breakdown) {
                cost += value
                priced = true
            }
        }

        guard now >= start, now < end, !tokens.isEmpty else { return nil }
        let elapsed = max(now.timeIntervalSince(start), 60)
        let projected = Int(Double(tokens.total) / elapsed * blockLength)
        return AIBlockUsage(start: start, end: end, breakdown: tokens,
                            cost: priced ? cost : nil, projectedTokens: projected)
    }
}

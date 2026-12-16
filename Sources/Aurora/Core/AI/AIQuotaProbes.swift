//  AIQuotaProbes.swift
//  Aurora — AI用量：通过本机 CLI / 官方接口查询真实配额，并支持多账号
//
//  参考 CodexBar 的取数方式：
//  · Codex：直接起 `codex app-server`，走 JSON-RPC `account/read` + `account/rateLimits/read`，
//    按 CODEX_HOME 区分账号，不读 token 文件。
//  · Claude：读取本机 Claude Code 已登录的 OAuth 凭据（~/.claude/.credentials.json），
//    调用官方用量接口；不支持时可由 CodexBar CLI 兜底（它自己处理 PTY / Keychain / cookies）。
//  · 外部 CodexBar CLI（如已安装）：`codexbar usage --provider <id> --all-accounts --format json`，
//    一次拿到全部账号的官方配额，适合多用户场景。

import Foundation

struct AIQuotaProbeResult: Sendable {
    var windows: [AIQuotaWindow] = []
    var planLabel: String?
    var email: String?
    var organization: String?
    var creditsText: String?
    var source: String = ""
    var origin: AIQuotaOrigin = .cli
    var updatedAt: Date = Date()
    var error: String?
}

struct AIBridgeAccount: Sendable, Equatable {
    var key: String
    var providerID: String
    var label: String
    var email: String?
    var planLabel: String?
    var organization: String?
    var windows: [AIQuotaWindow] = []
    var creditsText: String?
    var source: String
    var error: String?
}

// MARK: - 轻量 JSON-RPC 子进程

final class AIJSONRPCProcess: @unchecked Sendable {
    private let process = Process()
    private let inputPipe = Pipe()
    private let outputPipe = Pipe()
    private let condition = NSCondition()
    private var messages: [[String: Any]] = []
    private var finished = false

    init(executable: String, arguments: [String], environment: [String: String]) throws {
        let box = MessageBox()
        self.box = box
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment { env[key] = value }
        process.environment = env
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()

        let handle = outputPipe.fileHandleForReading
        let condition = self.condition
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard !line.isEmpty, let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    box.lock.lock(); box.items.append(object); box.lock.unlock()
                    condition.lock(); condition.broadcast(); condition.unlock()
                }
            }
            box.lock.lock(); box.done = true; box.lock.unlock()
            condition.lock(); condition.broadcast(); condition.unlock()
        }
    }

    private let box: MessageBox

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              var text = String(data: data, encoding: .utf8) else { return }
        text += "\n"
        inputPipe.fileHandleForWriting.write(Data(text.utf8))
    }

    func waitForResponse(id: Int, timeout: TimeInterval) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            condition.lock()
            box.lock.lock()
            if let index = box.items.firstIndex(where: { AIJSON.int($0["id"]) == id && $0["id"] != nil }) {
                let message = box.items.remove(at: index)
                box.lock.unlock()
                condition.unlock()
                return message
            }
            let done = box.done
            box.lock.unlock()
            if done {
                condition.unlock()
                return nil
            }
            if !condition.wait(until: deadline) {
                condition.unlock()
                return nil
            }
            condition.unlock()
        }
    }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(0.4)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

private final class MessageBox: @unchecked Sendable {
    let lock = NSLock()
    var items: [[String: Any]] = []
    var done = false
}

// MARK: - Codex CLI（app-server JSON-RPC）

enum CodexCLIQuotaProbe {
    static func locate() -> String? {
        if let found = CommandRunner.locate("codex") { return found }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".bun/bin/codex").path,
            home.appendingPathComponent(".local/bin/codex").path,
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func probe(home: URL, executable: String? = nil, timeout: TimeInterval = 14) async -> AIQuotaProbeResult? {
        guard let executable = executable ?? locate() else { return nil }
        let path = home.path
        let result: AIQuotaProbeResult? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: probeSync(executable: executable, homePath: path, timeout: timeout))
            }
        }
        return result
    }

    static func probeSync(executable: String, homePath: String, timeout: TimeInterval = 14) -> AIQuotaProbeResult? {
        guard let rpc = try? AIJSONRPCProcess(executable: executable, arguments: ["app-server"],
                                              environment: ["CODEX_HOME": homePath]) else {
            return AIQuotaProbeResult(source: "Codex CLI", origin: .cli, error: T("无法启动 Codex CLI"))
        }
        defer { rpc.terminate() }
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
        rpc.send([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["clientInfo": ["name": "aurora", "title": "Aurora", "version": version]]
        ])
        guard rpc.waitForResponse(id: 1, timeout: min(timeout, 8)) != nil else {
            return AIQuotaProbeResult(source: "Codex CLI", origin: .cli, error: T("Codex CLI 未响应"))
        }
        rpc.send(["jsonrpc": "2.0", "method": "initialized", "params": [:]])
        rpc.send(["jsonrpc": "2.0", "id": 2, "method": "account/read", "params": ["refreshToken": true]])
        rpc.send(["jsonrpc": "2.0", "id": 3, "method": "account/rateLimits/read", "params": [:]])
        let accountResponse = rpc.waitForResponse(id: 2, timeout: 2.5)
        guard let limitsResponse = rpc.waitForResponse(id: 3, timeout: timeout) else {
            return AIQuotaProbeResult(source: "Codex CLI", origin: .cli, error: T("读取 Codex 配额超时"))
        }
        if let error = limitsResponse["error"] as? [String: Any] {
            return AIQuotaProbeResult(source: "Codex CLI", origin: .cli,
                                      error: AIJSON.string(error["message"]) ?? T("读取 Codex 配额失败"))
        }
        guard let result = limitsResponse["result"] as? [String: Any],
              let parsed = AICodexQuotaParser.parse(rateLimits: result, account: accountResponse?["result"] as? [String: Any]) else {
            return AIQuotaProbeResult(source: "Codex CLI", origin: .cli, error: T("Codex CLI 返回的配额格式无法识别"))
        }
        return parsed
    }
}

enum AICodexQuotaParser {
    static func parse(rateLimits result: [String: Any], account: [String: Any]? = nil, now: Date = Date()) -> AIQuotaProbeResult? {
        var windows: [AIQuotaWindow] = []
        let buckets = result["rateLimitsByLimitId"] as? [String: Any] ?? [:]
        if !buckets.isEmpty {
            let keys = buckets.keys.sorted { lhs, rhs in
                if lhs == "codex" { return true }
                if rhs == "codex" { return false }
                return lhs < rhs
            }
            for key in keys {
                guard let snapshot = buckets[key] as? [String: Any] else { continue }
                let parsed = AICodexLimits.parseWindows(snapshot, prefix: key == "codex" ? "" : key + ".")
                let bucketLabel = key == "codex" ? nil : (AIJSON.string(snapshot["limitName"]) ?? key)
                for window in parsed {
                    var updated = window
                    if let bucketLabel { updated.label = "\(bucketLabel) · \(window.label)" }
                    if !windows.contains(where: { $0.id == updated.id }) { windows.append(updated) }
                }
            }
        }
        if windows.isEmpty, let snapshot = result["rateLimits"] as? [String: Any] {
            windows = AICodexLimits.parseWindows(snapshot)
        }
        let snapshot = (result["rateLimits"] as? [String: Any])
            ?? buckets["codex"] as? [String: Any] ?? [:]

        var plan = AICodexLimits.planLabel(AIJSON.string(snapshot["planType"] ?? snapshot["plan_type"] ?? result["planType"]))
        var email: String?
        var organization: String?
        if let account {
            let info = account["account"] as? [String: Any]
            email = AIJSON.string(info?["email"]) ?? AIJSON.string(account["email"])
            organization = AIJSON.string(info?["workspaceName"]) ?? AIJSON.string(info?["organization"])
            if plan == nil { plan = AICodexLimits.planLabel(AIJSON.string(info?["planType"])) }
            if let type = AIJSON.string(info?["type"]), type == "apiKey", plan == nil { plan = "API Key" }
        }

        var credits: String?
        if let block = snapshot["credits"] as? [String: Any] {
            if (block["unlimited"] as? Bool) == true {
                credits = T("额度不限")
            } else if let balance = AIJSON.double(block["balance"]), balance > 0 {
                credits = TF("剩余额度 %@", String(format: "%.2f", balance))
            } else if let text = AIJSON.string(block["balance"]), text != "0" {
                credits = TF("剩余额度 %@", text)
            }
        }
        guard !windows.isEmpty else { return nil }
        return AIQuotaProbeResult(windows: windows, planLabel: plan, email: email, organization: organization,
                                  creditsText: credits, source: "Codex CLI", origin: .cli, updatedAt: now)
    }
}

// MARK: - Claude OAuth（读取本机已登录凭据）

struct ClaudeOAuthCredentials: Equatable {
    var accessToken: String
    var expiresAt: Date?
    var subscriptionType: String?
    var rateLimitTier: String?
}

struct AIProbeHTTPError: Error {
    let status: Int
    let message: String
}

enum ClaudeOAuthQuotaProbe {
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!
    static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    static func credentialsURL(configDir: URL, isDefault: Bool,
                               home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        var candidates = [configDir.appendingPathComponent(".credentials.json")]
        if isDefault { candidates.append(home.appendingPathComponent(".config/claude/.credentials.json")) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func readCredentials(configDir: URL, isDefault: Bool) -> ClaudeOAuthCredentials? {
        guard let url = credentialsURL(configDir: configDir, isDefault: isDefault),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = AIJSON.string(oauth["accessToken"]) else { return nil }
        let expires = AIJSON.double(oauth["expiresAt"]).map {
            Date(timeIntervalSince1970: $0 > 1e12 ? $0 / 1000 : $0)
        }
        return ClaudeOAuthCredentials(accessToken: token, expiresAt: expires,
                                      subscriptionType: AIJSON.string(oauth["subscriptionType"]),
                                      rateLimitTier: AIJSON.string(oauth["rateLimitTier"]))
    }

    static func probe(configDir: URL, isDefault: Bool, now: Date = Date()) async -> AIQuotaProbeResult? {
        guard let credentials = readCredentials(configDir: configDir, isDefault: isDefault) else { return nil }
        let plan = planLabel(subscription: credentials.subscriptionType, tier: credentials.rateLimitTier)
        if let expires = credentials.expiresAt, expires.timeIntervalSince(now) < -60 {
            return AIQuotaProbeResult(planLabel: plan, source: "Claude OAuth", origin: .oauth,
                                      error: T("Claude 登录凭据已过期，请在 Claude Code 中重新登录"))
        }
        do {
            let usage = try await fetchJSON(url: usageURL, token: credentials.accessToken)
            var profile: [String: Any]?
            if let data = try? await fetchJSON(url: profileURL, token: credentials.accessToken) { profile = data }
            var result = AIClaudeQuotaParser.parse(usage: usage, profile: profile, credentials: credentials, plan: plan, now: now)
            if result.windows.isEmpty, result.error == nil {
                result.error = T("官方用量接口没有返回配额窗口")
            }
            return result
        } catch let error as AIProbeHTTPError {
            return AIQuotaProbeResult(planLabel: plan, source: "Claude OAuth", origin: .oauth, error: error.message)
        } catch {
            return AIQuotaProbeResult(planLabel: plan, source: "Claude OAuth", origin: .oauth,
                                      error: T("查询 Claude 官方配额失败，请检查网络"))
        }
    }

    static func fetchJSON(url: URL, token: String, timeout: TimeInterval = 12) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("claude-cli/2.1.0 (external, cli)", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 {
            throw AIProbeHTTPError(status: 429, message: T("Claude 官方用量接口限流，稍后再试"))
        }
        if status == 401 || status == 403 {
            throw AIProbeHTTPError(status: status, message: T("Claude 登录凭据已失效，请重新登录 Claude Code"))
        }
        guard (200...299).contains(status) else {
            throw AIProbeHTTPError(status: status, message: TF("Claude 官方接口返回 %d", status))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIProbeHTTPError(status: status, message: T("Claude 官方接口返回格式异常"))
        }
        return json
    }

    static func planLabel(subscription: String?, tier: String?) -> String? {
        guard let subscription = subscription?.lowercased(), !subscription.isEmpty else { return nil }
        let tierText = tier?.lowercased() ?? ""
        switch subscription {
        case "max":
            if tierText.contains("20x") { return "Max 20×" }
            if tierText.contains("5x") { return "Max 5×" }
            return "Max"
        case "pro": return "Pro"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default: return subscription.capitalized
        }
    }
}

enum AIClaudeQuotaParser {
    static func parse(usage: [String: Any], profile: [String: Any]? = nil,
                      credentials: ClaudeOAuthCredentials? = nil, plan: String? = nil,
                      now: Date = Date()) -> AIQuotaProbeResult {
        var windows: [AIQuotaWindow] = []
        let specs: [(key: String, label: String, minutes: Int)] = [
            ("five_hour", T("5 小时"), 300),
            ("seven_day", T("每周"), 10080),
            ("seven_day_sonnet", T("Sonnet 每周"), 10080),
            ("seven_day_opus", T("Opus 每周"), 10080)
        ]
        for spec in specs {
            guard let block = usage[spec.key] as? [String: Any] else { continue }
            guard let used = AIJSON.double(block["utilization"] ?? block["used_percent"] ?? block["percent"]) else { continue }
            let reset = AIJSON.date(block["resets_at"] ?? block["resetsAt"])
            windows.append(AIQuotaWindow(id: spec.key, label: spec.label,
                                         usedPercent: min(max(used, 0), 100),
                                         resetsAt: reset, windowMinutes: spec.minutes))
        }
        // 新的 limits[] 形态：顶层窗口缺失时兜底
        if windows.isEmpty, let limits = usage["limits"] as? [Any] {
            for (index, raw) in limits.enumerated() {
                guard let item = raw as? [String: Any],
                      let used = AIJSON.double(item["utilization"] ?? item["used_percent"] ?? item["percent"]) else { continue }
                let minutes = AIJSON.int(item["window_minutes"] ?? item["windowDurationMins"] ?? item["windowMinutes"])
                let rawLabel = AIJSON.string(item["name"]) ?? AIJSON.string(item["title"])
                    ?? AIJSON.string(item["kind"]) ?? AIJSON.string(item["group"]) ?? ""
                let label = rawLabel.isEmpty ? AICodexLimits.windowLabel(minutes: minutes) : rawLabel
                let reset = AIJSON.date(item["resets_at"] ?? item["resetsAt"])
                windows.append(AIQuotaWindow(id: "limit_\(index)", label: label,
                                             usedPercent: min(max(used, 0), 100),
                                             resetsAt: reset, windowMinutes: minutes))
            }
        }

        var credits: String?
        if let extra = usage["extra_usage"] as? [String: Any] {
            let enabled = (extra["is_enabled"] as? Bool) ?? true
            if enabled, let used = AIJSON.double(extra["used_credits"]),
               let limit = AIJSON.double(extra["monthly_limit"]), limit > 0 {
                credits = TF("额外用量 %@", String(format: "$%.2f / $%.2f", used / 100, limit / 100))
            }
        }

        var email: String?
        var organization: String?
        if let profile {
            if let account = profile["account"] as? [String: Any] {
                email = AIJSON.string(account["email"]) ?? AIJSON.string(account["email_address"])
            }
            email = email ?? AIJSON.string(profile["email"]) ?? AIJSON.string(profile["email_address"])
            if let org = profile["organization"] as? [String: Any] {
                organization = AIJSON.string(org["name"]) ?? AIJSON.string(org["organization_name"]) ?? AIJSON.string(org["title"])
            }
            organization = organization ?? AIJSON.string(profile["organization_name"])
        }
        let resolvedPlan = plan ?? ClaudeOAuthQuotaProbe.planLabel(subscription: credentials?.subscriptionType,
                                                                  tier: credentials?.rateLimitTier)
        return AIQuotaProbeResult(windows: windows, planLabel: resolvedPlan, email: email,
                                  organization: organization, creditsText: credits,
                                  source: "Claude OAuth", origin: .oauth, updatedAt: now)
    }
}

// MARK: - 外部 CodexBar CLI

enum CodexBarCLIBridge {
    /// 只查询已安装/本机存在数据的提供商，避免白白拉起一串 CLI。
    static func providerIDs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let fm = FileManager.default
        var ids = ["claude", "codex"]
        if fm.fileExists(atPath: home.appendingPathComponent(".cursor").path)
            || fm.fileExists(atPath: "/Applications/Cursor.app") { ids.append("cursor") }
        if fm.fileExists(atPath: home.appendingPathComponent(".gemini").path) { ids.append("gemini") }
        if fm.fileExists(atPath: "/Applications/Antigravity.app") { ids.append("antigravity") }
        if fm.fileExists(atPath: home.appendingPathComponent(".copilot").path) { ids.append("copilot") }
        return ids
    }

    static func locate() -> String? {
        if let found = CommandRunner.locate("codexbar") { return found }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI",
            home.appendingPathComponent(".local/bin/codexbar").path,
            "/opt/homebrew/bin/codexbar", "/usr/local/bin/codexbar"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func fetch(executable: String, providerIDs: [String]) async -> [AIBridgeAccount] {
        var accounts: [AIBridgeAccount] = []
        await withTaskGroup(of: [AIBridgeAccount].self) { group in
            var iterator = providerIDs.makeIterator()
            var running = 0
            func addNext() -> Bool {
                guard let id = iterator.next() else { return false }
                group.addTask {
                    let first = await CommandRunner.run(executable,
                                                        ["usage", "--provider", id, "--all-accounts", "--format", "json"],
                                                        timeout: 22)
                    var parsed = parse(first.output)
                    if parsed.isEmpty {
                        // 老版本不支持 --all-accounts 时退回单账号
                        let fallback = await CommandRunner.run(executable,
                                                               ["usage", "--provider", id, "--format", "json"],
                                                               timeout: 18)
                        parsed = parse(fallback.output)
                    }
                    return parsed
                }
                return true
            }
            while running < 2, addNext() { running += 1 }
            for await batch in group {
                running -= 1
                accounts.append(contentsOf: batch)
                if addNext() { running += 1 }
            }
        }
        return accounts
    }

    /// 解析 `codexbar usage --format json`（兼容单对象、数组与 {providers:[...]}）。
    static func parse(_ text: String) -> [AIBridgeAccount] {
        guard let data = extractJSONData(from: text),
              let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var payloads: [[String: Any]] = []
        if let array = root as? [Any] {
            payloads = array.compactMap { $0 as? [String: Any] }
        } else if let dict = root as? [String: Any] {
            if let providers = dict["providers"] as? [Any] {
                payloads = providers.compactMap { $0 as? [String: Any] }
            } else if dict["provider"] != nil || dict["usage"] != nil {
                payloads = [dict]
            } else {
                for value in dict.values {
                    if let item = value as? [String: Any], item["provider"] != nil || item["usage"] != nil {
                        payloads.append(item)
                    }
                }
            }
        }

        var results: [AIBridgeAccount] = []
        var seen = Set<String>()
        for payload in payloads {
            let providerID = (AIJSON.string(payload["provider"]) ?? "unknown").lowercased()
            if providerID == "all" || providerID == "both" { continue }
            let usage = payload["usage"] as? [String: Any] ?? payload
            let identity = usage["identity"] as? [String: Any] ?? payload["identity"] as? [String: Any]
            let rawAccount = AIJSON.string(payload["account"]) ?? AIJSON.string(usage["account"])
            var email = AIJSON.string(identity?["accountEmail"]) ?? AIJSON.string(usage["accountEmail"])
                ?? AIJSON.string(payload["accountEmail"])
            if email == nil, let rawAccount, rawAccount.contains("@"), !rawAccount.contains(" ") { email = rawAccount }
            let label = email ?? rawAccount ?? TF("账号 %d", results.count + 1)
            let organization = AIJSON.string(identity?["accountOrganization"]) ?? AIJSON.string(usage["accountOrganization"])
            let plan = AIJSON.string(usage["loginMethod"]) ?? AIJSON.string(identity?["loginMethod"])
                ?? AIJSON.string(payload["plan"])

            var errorText: String?
            if let raw = payload["error"] {
                if let text = AIJSON.string(raw) { errorText = text }
                else if let dict = raw as? [String: Any] {
                    errorText = AIJSON.string(dict["message"]) ?? AIJSON.string(dict["kind"]) ?? AIJSON.string(dict["code"])
                }
            }

            var windows: [AIQuotaWindow] = []
            for slot in ["primary", "secondary", "tertiary"] {
                guard let block = usage[slot] as? [String: Any],
                      let used = AIJSON.double(block["usedPercent"] ?? block["used_percent"]) else { continue }
                let minutes = AIJSON.int(block["windowMinutes"] ?? block["window_minutes"] ?? block["windowDurationMins"])
                let reset = AIJSON.date(block["resetsAt"] ?? block["resets_at"])
                let label = minutes > 0 ? AICodexLimits.windowLabel(minutes: minutes) : T("额度")
                windows.append(AIQuotaWindow(id: slot, label: label,
                                             usedPercent: min(max(used, 0), 100),
                                             resetsAt: reset, windowMinutes: minutes))
            }

            var credits: String?
            if let block = payload["credits"] as? [String: Any] ?? usage["credits"] as? [String: Any] {
                if let remaining = AIJSON.double(block["remaining"]) {
                    credits = TF("剩余额度 %@", String(format: "%.2f", remaining))
                } else if let balance = AIJSON.double(block["balance"]), balance > 0 {
                    credits = TF("剩余额度 %@", String(format: "%.2f", balance))
                }
            }

            guard !windows.isEmpty || credits != nil || errorText != nil else { continue }
            var key = "bridge|\(providerID)|\(email ?? rawAccount ?? label)"
            if seen.contains(key) { key += "#\(results.count)" }
            seen.insert(key)
            results.append(AIBridgeAccount(key: key, providerID: providerID, label: label, email: email,
                                           planLabel: plan, organization: organization, windows: windows,
                                           creditsText: credits, source: "CodexBar CLI", error: errorText))
        }
        return results
    }

    private static func extractJSONData(from text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil { return data }
        guard let start = trimmed.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
        let open = trimmed[start]
        let close: Character = open == "{" ? "}" : "]"
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < trimmed.endIndex {
            let char = trimmed[index]
            if inString {
                if escaped { escaped = false }
                else if char == "\\" { escaped = true }
                else if char == "\"" { inString = false }
            } else if char == "\"" {
                inString = true
            } else if char == open {
                depth += 1
            } else if char == close {
                depth -= 1
                if depth == 0 {
                    let slice = trimmed[start...index]
                    return String(slice).data(using: .utf8)
                }
            }
            index = trimmed.index(after: index)
        }
        return nil
    }
}

//  AIUsageScanners.swift
//  Aurora — AI用量：本地日志扫描（Claude Code / Codex / opencode / WorkBuddy / Cursor）
//
//  参考 ccusage / CodexBar / Agentastic 的统计口径：
//  · Claude 同一条回复按 content block 写多行（message.id + requestId 相同），必须去重；
//    旁路（isSidechain）回放会复制父消息，保留非旁路的一份。
//  · Codex rollout 的 total_token_usage 是累计值，差分得到每次请求；同一累计值重复出现时增量为 0。
//  · 缓存读取单独计量并单独计价，不再混进「用量」里放大数字。

import Foundation

enum AIUsageScanners {
    static func scanAll(descriptors: [AIAccountDescriptor], now: Date = Date()) -> [String: [AIAccountUsage]] {
        var result: [String: [AIAccountUsage]] = [:]
        result["codex"] = descriptors.filter { $0.providerID == "codex" }.map { scanCodex($0, now: now) }
        result["claude"] = descriptors.filter { $0.providerID == "claude" }.map { scanClaude($0, now: now) }
        result["opencode"] = [scanOpenCode(now: now)]
        result["workbuddy"] = [scanWorkBuddy(now: now)]
        result["cursor"] = [CursorUsageScanner.scanAccount(now: now)]
        return result
    }

    // MARK: - Claude Code

    private struct ClaudeCandidate {
        var event: AIUsageEvent
        var isSidechain: Bool
    }

    static func scanClaude(_ descriptor: AIAccountDescriptor, now: Date) -> AIAccountUsage {
        var account = AIAccountUsage(id: descriptor.id, providerID: "claude", label: descriptor.label,
                                     configDir: descriptor.dirPath, isDefault: descriptor.isDefault)
        account.localSourceNote = T("会话 JSONL · 去重 + 分档计价")

        let fm = FileManager.default
        var roots = [descriptor.dir.appendingPathComponent("projects")]
        if descriptor.isDefault {
            let alt = fm.homeDirectoryForCurrentUser.appendingPathComponent(".config/claude/projects")
            if fm.fileExists(atPath: alt.path) { roots.append(alt) }
        }
        let files = AILogReader.logFiles(under: roots, days: 36, now: now)
        guard !files.isEmpty else {
            if fm.fileExists(atPath: descriptor.dir.path) {
                account.note = T("还没有可读的 Claude Code 会话日志")
            }
            return account
        }

        var events: [AIUsageEvent] = []
        var dedupe: [String: ClaudeCandidate] = [:]
        var order: [String] = []
        var anonymous: [AIUsageEvent] = []

        for file in files {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            try? AILogReader.visitLines(handle) { line in
                guard line.count > 20,
                      let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let message = object["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any] else { return }
                if let role = message["role"] as? String, role != "assistant" { return }
                let model = (message["model"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
                guard !model.isEmpty, model != "<synthetic>" else { return }

                let breakdown = AITokenBreakdown(
                    input: AIJSON.int(usage["input_tokens"]),
                    output: AIJSON.int(usage["output_tokens"]),
                    cacheRead: AIJSON.int(usage["cache_read_input_tokens"]),
                    cacheWrite: AIJSON.int(usage["cache_creation_input_tokens"])
                )
                guard !breakdown.isEmpty else { return }

                let stamp = AIJSON.date(object["timestamp"]) ?? now
                let sessionID = AIJSON.string(object["sessionId"])
                let cwd = AIJSON.string(object["cwd"])
                let project = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
                let event = AIUsageEvent(date: stamp, model: model, breakdown: breakdown,
                                         sessionID: sessionID, project: project)
                let messageID = AIJSON.string(message["id"]) ?? ""
                let requestID = AIJSON.string(object["requestId"]) ?? ""
                let isSidechain = (object["isSidechain"] as? Bool) ?? false

                let key: String
                if !messageID.isEmpty {
                    key = messageID + "|" + requestID
                } else if !requestID.isEmpty {
                    key = "req|" + requestID
                } else {
                    key = ""
                }
                guard !key.isEmpty else { anonymous.append(event); return }

                if let existing = dedupe[key] {
                    let preferNew = (existing.isSidechain && !isSidechain)
                        || (existing.isSidechain == isSidechain && breakdown.total > existing.event.breakdown.total)
                    if preferNew {
                        dedupe[key] = ClaudeCandidate(event: event, isSidechain: isSidechain)
                    }
                } else {
                    dedupe[key] = ClaudeCandidate(event: event, isSidechain: isSidechain)
                    order.append(key)
                }
            }
        }

        events.reserveCapacity(order.count + anonymous.count)
        for key in order { if let item = dedupe[key] { events.append(item.event) } }
        events.append(contentsOf: anonymous)

        let summary = AIUsageAggregator.summarize(events: events, now: now)
        apply(summary, to: &account)
        if events.isEmpty {
            account.note = T("近 30 天没有可统计的 Claude Code 用量")
        }
        return account
    }

    // MARK: - Codex

    static func scanCodex(_ descriptor: AIAccountDescriptor, now: Date) -> AIAccountUsage {
        var account = AIAccountUsage(id: descriptor.id, providerID: "codex", label: descriptor.label,
                                     configDir: descriptor.dirPath, isDefault: descriptor.isDefault)
        account.localSourceNote = T("rollout 日志 · 增量去重 + 分档计价")

        let roots = [
            descriptor.dir.appendingPathComponent("sessions"),
            descriptor.dir.appendingPathComponent("archived_sessions")
        ]
        let files = AILogReader.logFiles(under: roots, days: 36, now: now)
        guard !files.isEmpty else {
            if FileManager.default.fileExists(atPath: descriptor.dir.path) {
                account.note = T("还没有可读的 Codex 会话日志")
            }
            return account
        }

        var events: [AIUsageEvent] = []
        var latestLimits: (Date, [String: Any])?

        for file in files {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            var sessionID: String?
            var currentModel = ""
            var previous: AITokenBreakdown?

            try? AILogReader.visitLines(handle) { line in
                guard line.count > 20,
                      let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = object["payload"] as? [String: Any] else { return }
                let kind = object["type"] as? String
                let stamp = AIJSON.date(object["timestamp"]) ?? now

                if kind == "session_meta" {
                    sessionID = AIJSON.string(payload["id"]) ?? AIJSON.string(payload["session_id"])
                    return
                }
                if kind == "turn_context" {
                    if let model = AIJSON.string(payload["model"]) { currentModel = model }
                    return
                }
                guard kind == "event_msg", (payload["type"] as? String) == "token_count" else { return }

                if let limits = payload["rate_limits"] as? [String: Any],
                   !AICodexLimits.parseWindows(limits).isEmpty {
                    if latestLimits == nil || stamp > latestLimits!.0 { latestLimits = (stamp, limits) }
                }
                guard let info = payload["info"] as? [String: Any] else { return }
                guard let totalDict = info["total_token_usage"] as? [String: Any] else { return }
                let cumulative = codexBreakdown(totalDict)
                let lastDict = info["last_token_usage"] as? [String: Any]
                let last = lastDict.map(codexBreakdown) ?? AITokenBreakdown()

                let delta: AITokenBreakdown
                if let previous {
                    if cumulative.total < previous.total {
                        // 会话分叉/重置：只认本轮的 last_token_usage
                        delta = last
                    } else {
                        delta = cumulative - previous
                    }
                } else {
                    // 首条事件：正常文件累计=本轮；续接/分叉文件累计远大于本轮时只计本轮
                    delta = cumulative.total == last.total ? cumulative : last
                }
                previous = cumulative
                guard !delta.isEmpty else { return }
                events.append(AIUsageEvent(date: stamp, model: currentModel.isEmpty ? "unknown" : currentModel,
                                           breakdown: delta, sessionID: sessionID, project: nil))
            }
        }

        let summary = AIUsageAggregator.summarize(events: events, now: now)
        apply(summary, to: &account)

        if let (date, limits) = latestLimits {
            let windows = AICodexLimits.parseWindows(limits)
            if !windows.isEmpty {
                account.quotaWindows = windows
                account.quotaOrigin = .localSnapshot
                account.quotaSource = T("本地日志快照")
                account.quotaUpdatedAt = date
            }
            if let plan = AIJSON.string(limits["plan_type"] ?? limits["planType"]) {
                account.planLabel = AICodexLimits.planLabel(plan)
            }
            if let credits = limits["credits"] as? [String: Any] {
                if (credits["unlimited"] as? Bool) == true {
                    account.creditsText = T("额度不限")
                } else if let balance = AIJSON.double(credits["balance"] ?? credits["remaining"]), balance > 0 {
                    account.creditsText = TF("剩余额度 %@", String(format: "%.2f", balance))
                } else if let balanceText = AIJSON.string(credits["balance"]), balanceText != "0" {
                    account.creditsText = TF("剩余额度 %@", balanceText)
                }
            }
        }
        if events.isEmpty, latestLimits == nil {
            account.note = T("近 30 天没有可统计的 Codex 用量")
        }
        return account
    }

    /// Codex 的 input_tokens 含 cached_input_tokens，这里拆成「未缓存输入 + 缓存读取」。
    static func codexBreakdown(_ usage: [String: Any]) -> AITokenBreakdown {
        let input = AIJSON.int(usage["input_tokens"])
        let cached = AIJSON.int(usage["cached_input_tokens"])
        let cacheWrite = AIJSON.int(usage["cache_write_input_tokens"])
        let output = AIJSON.int(usage["output_tokens"])
        let reasoning = AIJSON.int(usage["reasoning_output_tokens"])
        return AITokenBreakdown(input: max(0, input - cached), output: output,
                                cacheRead: max(0, cached), cacheWrite: max(0, cacheWrite),
                                reasoning: max(0, reasoning))
    }

    // MARK: - opencode

    private static func scanOpenCode(now: Date) -> AIAccountUsage {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let db = home.appendingPathComponent(".local/share/opencode/opencode.db")
        var account = AIAccountUsage(id: "opencode|local", providerID: "opencode", label: T("本机"),
                                     configDir: db.deletingLastPathComponent().path, isDefault: true)
        guard FileManager.default.fileExists(atPath: db.path) else {
            account.note = T("未检测到 opencode 数据")
            return account
        }
        account.localSourceNote = T("本地 sqlite · message.tokens")

        let sql = """
        SELECT date(time_created/1000,'unixepoch','localtime') AS d,
               sum(COALESCE(json_extract(data,'$.tokens.total'),0)),
               round(sum(COALESCE(json_extract(data,'$.cost'),0)),4),
               count(*)
        FROM message
        WHERE json_extract(data,'$.role')='assistant'
        GROUP BY d ORDER BY d DESC LIMIT 31;
        """
        guard let output = runSQLite(db: db, sql: sql) else {
            account.note = T("数据库读取失败，可能正被占用")
            return account
        }

        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")

        var events: [AIUsageEvent] = []
        var costTotal = 0.0
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "|")
            guard fields.count >= 4, let tokens = Int(fields[1]), tokens > 0 else { continue }
            guard let day = dayFormatter.date(from: String(fields[0])) else { continue }
            let stamp = day.addingTimeInterval(12 * 3600)
            events.append(AIUsageEvent(date: stamp, model: "unknown",
                                       breakdown: AITokenBreakdown(output: tokens), sessionID: nil, project: nil))
            costTotal += Double(fields[2]) ?? 0
        }

        var sessions = 0
        var allTime = 0
        let extraSQL = "SELECT count(DISTINCT session_id), COALESCE(sum(CASE WHEN json_extract(data,'$.role')='assistant' THEN json_extract(data,'$.tokens.total') ELSE 0 END),0) FROM message;"
        if let extra = runSQLite(db: db, sql: extraSQL), let row = extra.split(separator: "\n").first {
            let fields = row.split(separator: "|")
            if fields.count >= 2 {
                sessions = Int(fields[0]) ?? 0
                allTime = Int(fields[1]) ?? 0
            }
        }

        let summary = AIUsageAggregator.summarize(events: events, now: now)
        apply(summary, to: &account)
        account.sessions = sessions
        account.models = []
        account.unpricedModels = []
        if !events.isEmpty {
            if costTotal > 0 {
                account.costMonth = costTotal
                account.costWeek = costTotal
                account.costToday = nil
            }
        } else if allTime > 0 {
            account.note = TF("近 30 天没有新记录 · 本地累计 %@ tokens", Fmt.tokens(allTime))
        } else {
            account.note = T("还没有产生用量记录")
        }
        return account
    }

    // MARK: - WorkBuddy

    private static func scanWorkBuddy(now: Date) -> AIAccountUsage {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let db = home.appendingPathComponent(".workbuddy/workbuddy.db")
        var account = AIAccountUsage(id: "workbuddy|local", providerID: "workbuddy", label: T("本机"),
                                     configDir: db.deletingLastPathComponent().path, isDefault: true)
        guard FileManager.default.fileExists(atPath: db.path) else { return account }
        account.localSourceNote = T("本地 sqlite · session_usage")

        guard let output = runSQLite(db: db, sql: "SELECT used, size, updated_at FROM session_usage;") else {
            account.note = T("数据库读取失败，可能正被占用")
            return account
        }

        var events: [AIUsageEvent] = []
        var used = 0
        var total = 0
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "|")
            guard fields.count >= 3, let rowUsed = Int(fields[0]), let rowSize = Int(fields[1]) else { continue }
            let stampMS = Double(fields[2].trimmingCharacters(in: .whitespaces)) ?? 0
            let stamp = Date(timeIntervalSince1970: stampMS > 1e12 ? stampMS / 1000 : stampMS)
            if rowUsed > 0 {
                events.append(AIUsageEvent(date: stamp, model: "unknown",
                                           breakdown: AITokenBreakdown(output: rowUsed), sessionID: nil, project: nil))
                used += rowUsed
                total += max(rowSize, 0)
            }
        }
        guard !events.isEmpty else {
            account.note = T("还没有产生用量记录")
            return account
        }
        let summary = AIUsageAggregator.summarize(events: events, now: now)
        apply(summary, to: &account)
        account.sessions = events.count
        account.models = []
        account.unpricedModels = []
        account.quotaUsed = used
        account.quotaTotal = total > 0 ? total : nil
        account.quotaOrigin = .workBuddy
        return account
    }

    // MARK: - 工具

    static func apply(_ summary: AIUsageSummary, to account: inout AIAccountUsage) {
        account.today = summary.today
        account.week = summary.week
        account.month = summary.month
        account.costToday = summary.costToday
        account.costWeek = summary.costWeek
        account.costMonth = summary.costMonth
        account.daily = summary.daily
        account.models = summary.models
        account.activeBlock = summary.activeBlock
        account.sessions = summary.sessions
        account.lastActive = summary.lastActive
        account.unpricedModels = summary.unpricedModels
    }

    private static func runSQLite(db: URL, sql: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sqlite3") else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", db.path, sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

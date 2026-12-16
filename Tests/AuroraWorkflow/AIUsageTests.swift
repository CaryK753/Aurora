import XCTest
@testable import Aurora

final class AIUsageTests: XCTestCase {
    private let fm = FileManager.default

    private func makeTempDir() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("aurora-ai-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func line(_ object: [String: Any]) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8) ?? "{}"
    }

    // MARK: - 定价

    func testPricingNormalizationAndCost() throws {
        let sonnet = try XCTUnwrap(AIPricing.price(for: "anthropic/claude-sonnet-5-5-20261201"))
        XCTAssertEqual(sonnet.input, 2, accuracy: 0.0001)
        XCTAssertEqual(sonnet.output, 10, accuracy: 0.0001)
        XCTAssertEqual(sonnet.cacheRead, 0.1, accuracy: 0.0001)
        XCTAssertEqual(sonnet.cacheWrite, 2.5, accuracy: 0.0001)

        let sol = try XCTUnwrap(AIPricing.price(for: "gpt-6.2-sol"))
        let tokens = AITokenBreakdown(input: 1_000_000, output: 500_000, cacheRead: 2_000_000, cacheWrite: 0)
        // 2*1 + 10*0.5 + 0.1*2 = 7.2
        XCTAssertEqual(sol.cost(tokens), 7.2, accuracy: 0.0001)

        XCTAssertNotNil(AIPricing.price(for: "us.anthropic.claude-opus-4-5-20251101-v1:0"))
        XCTAssertNil(AIPricing.price(for: "unknown-model"))
        XCTAssertNil(AIPricing.cost(for: "unknown", tokens: tokens))
        XCTAssertEqual(AIPricing.normalized("Claude-Sonnet-5-5-20260101"), "claude-sonnet-5-5")
    }

    // MARK: - Claude 日志去重与分档

    func testClaudeScannerDeduplicatesAndPricesByTier() throws {
        let root = try makeTempDir()
        defer { try? fm.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects/proj", isDirectory: true)
        try fm.createDirectory(at: projects, withIntermediateDirectories: true)
        let now = Date()
        let descriptor = AIAccountDescriptor(providerID: "claude", label: "测试", dirPath: root.path)

        func entry(msg: String, req: String, session: String, date: Date, model: String,
                   input: Int, output: Int, cacheRead: Int, cacheWrite: Int, sidechain: Bool = false,
                   role: String = "assistant") -> [String: Any] {
            [
                "timestamp": iso(date),
                "sessionId": session,
                "cwd": "/tmp/demo/proj",
                "isSidechain": sidechain,
                "requestId": req,
                "message": [
                    "id": msg,
                    "role": role,
                    "model": model,
                    "usage": [
                        "input_tokens": input,
                        "output_tokens": output,
                        "cache_read_input_tokens": cacheRead,
                        "cache_creation_input_tokens": cacheWrite
                    ]
                ]
            ]
        }

        let first = projects.appendingPathComponent("s1.jsonl")
        var lines: [String] = []
        lines.append(try line(entry(msg: "msg_1", req: "req_1", session: "s1", date: now.addingTimeInterval(-2400),
                                    model: "claude-sonnet-5-5", input: 1000, output: 100, cacheRead: 5000, cacheWrite: 200)))
        // 同一条回复的旁路副本（token 更大）应被丢弃
        lines.append(try line(entry(msg: "msg_1", req: "req_1", session: "s1", date: now.addingTimeInterval(-2399),
                                    model: "claude-sonnet-5-5", input: 1000, output: 999, cacheRead: 5000, cacheWrite: 200,
                                    sidechain: true)))
        lines.append(try line(entry(msg: "msg_2", req: "req_2", session: "s2", date: now.addingTimeInterval(-1200),
                                    model: "claude-opus-5-5", input: 300, output: 50, cacheRead: 1000, cacheWrite: 0)))
        lines.append(try line(entry(msg: "msg_syn", req: "req_syn", session: "s1", date: now.addingTimeInterval(-1000),
                                    model: "<synthetic>", input: 9999, output: 9999, cacheRead: 0, cacheWrite: 0)))
        lines.append(try line(entry(msg: "msg_user", req: "req_user", session: "s1", date: now.addingTimeInterval(-900),
                                    model: "claude-sonnet-5-5", input: 12345, output: 0, cacheRead: 0, cacheWrite: 0,
                                    role: "user")))
        try lines.joined(separator: "\n").write(to: first, atomically: true, encoding: .utf8)

        // 另一份会话文件复制了 msg_2（resume / fork），跨文件也应只算一次
        let second = projects.appendingPathComponent("s2.jsonl")
        let duplicate = try line(entry(msg: "msg_2", req: "req_2", session: "s2", date: now.addingTimeInterval(-1200),
                                       model: "claude-opus-5-5", input: 300, output: 50, cacheRead: 1000, cacheWrite: 0))
        try duplicate.write(to: second, atomically: true, encoding: .utf8)

        let account = AIUsageScanners.scanClaude(descriptor, now: now)
        XCTAssertEqual(account.week, AITokenBreakdown(input: 1300, output: 150, cacheRead: 6000, cacheWrite: 200))
        XCTAssertEqual(account.week.total, 7650)
        XCTAssertEqual(account.sessions, 2)
        XCTAssertEqual(account.models.count, 2)
        XCTAssertEqual(account.models.first?.model, "claude-sonnet-5-5")
        let expected = 0.004 + 0.0024
        XCTAssertEqual(try XCTUnwrap(account.costWeek), expected, accuracy: 0.000001)
        XCTAssertTrue(account.unpricedModels.isEmpty)

        let block = try XCTUnwrap(account.activeBlock)
        XCTAssertEqual(block.breakdown.total, 7650)
        XCTAssertGreaterThan(block.end, now)
        XCTAssertNotNil(block.projectedTokens)
    }

    // MARK: - Codex 增量去重

    func testCodexScannerUsesCumulativeDeltasAndKeepsQuotaSnapshot() throws {
        let root = try makeTempDir()
        defer { try? fm.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/12/16", isDirectory: true)
        try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        let now = Date()
        let descriptor = AIAccountDescriptor(providerID: "codex", label: "测试", dirPath: root.path)

        func tokenEvent(_ date: Date, input: Int, cached: Int, output: Int) -> [String: Any] {
            let total = input + output
            let usage: [String: Any] = [
                "input_tokens": input, "cached_input_tokens": cached, "cache_write_input_tokens": 0,
                "output_tokens": output, "reasoning_output_tokens": 0, "total_tokens": total
            ]
            return [
                "timestamp": iso(date),
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": ["total_token_usage": usage, "last_token_usage": usage],
                    "rate_limits": [
                        "primary": ["used_percent": 47, "window_minutes": 300, "resets_at": now.timeIntervalSince1970 + 3600],
                        "secondary": ["used_percent": 7, "window_minutes": 10080, "resets_at": now.timeIntervalSince1970 + 3 * 86400],
                        "plan_type": "team",
                        "credits": ["has_credits": false, "unlimited": false, "balance": NSNull()]
                    ]
                ]
            ]
        }

        var lines: [String] = []
        lines.append(try line(["timestamp": iso(now.addingTimeInterval(-2000)), "type": "session_meta",
                               "payload": ["id": "sess-1", "cwd": "/tmp/demo", "model_provider": "openai"]]))
        lines.append(try line(["timestamp": iso(now.addingTimeInterval(-1990)), "type": "turn_context",
                               "payload": ["model": "gpt-6.2-sol"]]))
        lines.append(try line(tokenEvent(now.addingTimeInterval(-1800), input: 800, cached: 400, output: 200)))
        // 同一累计值的重复事件（UI 刷新）不应重复计数
        lines.append(try line(tokenEvent(now.addingTimeInterval(-1700), input: 800, cached: 400, output: 200)))
        lines.append(try line(tokenEvent(now.addingTimeInterval(-1600), input: 1200, cached: 600, output: 400)))
        try lines.joined(separator: "\n").write(to: sessions.appendingPathComponent("rollout-test.jsonl"),
                                                 atomically: true, encoding: .utf8)

        let account = AIUsageScanners.scanCodex(descriptor, now: now)
        XCTAssertEqual(account.week, AITokenBreakdown(input: 600, output: 400, cacheRead: 600, cacheWrite: 0))
        XCTAssertEqual(account.week.total, 1600)
        XCTAssertEqual(account.models.first?.model, "gpt-6.2-sol")
        XCTAssertEqual(account.models.first?.breakdown.total, 1600)
        // 2*600 + 10*400 + 0.1*600 = 5260 / 1e6
        XCTAssertEqual(try XCTUnwrap(account.costWeek), 0.00526, accuracy: 0.000001)
        XCTAssertEqual(account.quotaWindows.count, 2)
        XCTAssertEqual(account.quotaWindows.first?.usedPercent, 47)
        XCTAssertEqual(account.quotaWindows.first?.windowMinutes, 300)
        XCTAssertEqual(account.planLabel, "Team")
        XCTAssertEqual(account.quotaOrigin, .localSnapshot)
        XCTAssertEqual(account.quotaUpdatedAt?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(-1600).timeIntervalSince1970, accuracy: 0.01)
    }

    // MARK: - 配额解析

    func testCodexRPCResponseParsing() throws {
        let result: [String: Any] = [
            "rateLimits": [
                "primary": ["usedPercent": 47, "windowDurationMins": 300, "resetsAt": 1_797_433_189],
                "secondary": ["usedPercent": 7, "windowDurationMins": 10080, "resetsAt": 1_798_019_989],
                "credits": ["hasCredits": true, "unlimited": false, "balance": "12.5"],
                "planType": "team"
            ],
            "rateLimitsByLimitId": [
                "codex": [
                    "limitId": "codex",
                    "primary": ["usedPercent": 47, "windowDurationMins": 300, "resetsAt": 1_797_433_189],
                    "secondary": ["usedPercent": 7, "windowDurationMins": 10080, "resetsAt": 1_798_019_989],
                    "planType": "team"
                ]
            ]
        ]
        let account: [String: Any] = [
            "account": ["type": "chatgpt", "email": "dev@example.com", "planType": "team", "workspaceName": "Aurora Labs"],
            "requiresOpenaiAuth": true
        ]
        let parsed = try XCTUnwrap(AICodexQuotaParser.parse(rateLimits: result, account: account))
        XCTAssertEqual(parsed.windows.count, 2)
        XCTAssertEqual(parsed.windows[0].id, "primary")
        XCTAssertEqual(parsed.windows[0].usedPercent, 47)
        XCTAssertEqual(parsed.windows[0].windowMinutes, 300)
        XCTAssertEqual(parsed.windows[1].usedPercent, 7)
        XCTAssertEqual(parsed.windows[1].resetsAt, Date(timeIntervalSince1970: 1_798_019_989))
        XCTAssertEqual(parsed.email, "dev@example.com")
        XCTAssertEqual(parsed.organization, "Aurora Labs")
        XCTAssertEqual(parsed.planLabel, "Team")
        XCTAssertTrue(parsed.creditsText?.contains("12.5") == true)
        XCTAssertEqual(parsed.origin, .cli)
    }

    func testClaudeOAuthUsageParsing() throws {
        let usage: [String: Any] = [
            "five_hour": ["utilization": 19.0, "resets_at": "2026-12-16T20:00:00Z"],
            "seven_day": ["utilization": 57.0, "resets_at": "2026-12-20T00:00:00Z"],
            "seven_day_sonnet": ["utilization": 12.0, "resets_at": "2026-12-20T00:00:00Z"],
            "extra_usage": ["is_enabled": true, "used_credits": 250, "monthly_limit": 1000]
        ]
        let profile: [String: Any] = [
            "account": ["email_address": "me@example.com"],
            "organization": ["name": "Personal"]
        ]
        let parsed = AIClaudeQuotaParser.parse(usage: usage, profile: profile, plan: "Max 20×")
        XCTAssertEqual(parsed.windows.map(\.id), ["five_hour", "seven_day", "seven_day_sonnet"])
        XCTAssertEqual(parsed.windows[0].usedPercent, 19)
        XCTAssertEqual(parsed.windows[0].windowMinutes, 300)
        XCTAssertNotNil(parsed.windows[0].resetsAt)
        XCTAssertEqual(parsed.email, "me@example.com")
        XCTAssertEqual(parsed.organization, "Personal")
        XCTAssertEqual(parsed.planLabel, "Max 20×")
        XCTAssertEqual(parsed.origin, .oauth)
        XCTAssertTrue(parsed.creditsText?.contains("$2.50") == true)
        XCTAssertTrue(parsed.creditsText?.contains("$10.00") == true)

        XCTAssertEqual(ClaudeOAuthQuotaProbe.planLabel(subscription: "max", tier: "default_claude_max_5x"), "Max 5×")
        XCTAssertEqual(ClaudeOAuthQuotaProbe.planLabel(subscription: "pro", tier: nil), "Pro")
    }

    func testCodexBarBridgeParsesMultiAccountAndErrors() throws {
        let payload = """
        [
          {"provider":"claude","source":"oauth","usage":{
             "primary":{"usedPercent":28,"windowMinutes":300,"resetsAt":"2026-12-16T19:15:00Z"},
             "secondary":{"usedPercent":59,"windowMinutes":10080,"resetsAt":"2026-12-20T17:00:00Z"},
             "identity":{"accountEmail":"work@example.com","loginMethod":"pro"}},
           "credits":{"remaining":12.5}},
          {"provider":"claude","account":"personal@example.com","usage":{
             "primary":{"usedPercent":5,"windowMinutes":300},
             "identity":{"accountEmail":"personal@example.com","loginMethod":"max"}}},
          {"provider":"codex","error":"No usage yet"}
        ]
        """
        let parsed = CodexBarCLIBridge.parse(payload)
        XCTAssertEqual(parsed.count, 3)
        let work = try XCTUnwrap(parsed.first { $0.email == "work@example.com" })
        XCTAssertEqual(work.windows.count, 2)
        XCTAssertEqual(work.windows[0].usedPercent, 28)
        XCTAssertEqual(work.windows[0].windowMinutes, 300)
        XCTAssertEqual(work.windows[1].usedPercent, 59)
        XCTAssertEqual(work.planLabel, "pro")
        XCTAssertTrue(work.creditsText?.contains("12.5") == true)
        XCTAssertEqual(work.source, "CodexBar CLI")

        XCTAssertNotNil(parsed.first { $0.email == "personal@example.com" })

        let failed = try XCTUnwrap(parsed.first { $0.providerID == "codex" })
        XCTAssertEqual(failed.error, "No usage yet")
        XCTAssertTrue(failed.windows.isEmpty)
        XCTAssertEqual(Set(parsed.map(\.key)).count, parsed.count, "账号 key 不应重复")

        // 外层带日志噪声时也能提取 JSON
        let noisy = "warning: something\n" + payload
        XCTAssertEqual(CodexBarCLIBridge.parse(noisy).count, 3)
    }

    // MARK: - 账号目录与节奏

    func testAccountDiscoveryIncludesCustomDirectories() throws {
        let home = try makeTempDir()
        defer { try? fm.removeItem(at: home) }
        let customDir = home.appendingPathComponent("codex-work", isDirectory: true)
        try fm.createDirectory(at: customDir, withIntermediateDirectories: true)
        let custom = [AIAccountConfig(providerID: "codex", label: "工作", configDir: customDir.path)]
        let descriptors = AIAccountDirectory.discover(providerID: "codex", custom: custom, home: home)
        XCTAssertTrue(descriptors.contains { $0.dirPath == home.appendingPathComponent(".codex").path && $0.isDefault })
        let added = try XCTUnwrap(descriptors.first { $0.dirPath == customDir.path })
        XCTAssertEqual(added.label, "工作")
        XCTAssertFalse(added.isDefault)
    }

    func testQuotaWindowPace() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 5 小时窗口已过 50%，用了 20% → 宽裕
        let reserve = AIQuotaWindow(id: "primary", label: "5h", usedPercent: 20,
                                    resetsAt: now.addingTimeInterval(2.5 * 3600), windowMinutes: 300)
        XCTAssertEqual(reserve.pace(now: now)?.state, .reserve)
        // 已过 50%，用了 80% → 偏快
        let ahead = AIQuotaWindow(id: "primary", label: "5h", usedPercent: 80,
                                  resetsAt: now.addingTimeInterval(2.5 * 3600), windowMinutes: 300)
        XCTAssertEqual(ahead.pace(now: now)?.state, .ahead)
        let onTrack = AIQuotaWindow(id: "primary", label: "5h", usedPercent: 52,
                                    resetsAt: now.addingTimeInterval(2.5 * 3600), windowMinutes: 300)
        XCTAssertEqual(onTrack.pace(now: now)?.state, .onTrack)
        XCTAssertNil(AIQuotaWindow(id: "x", label: "x", usedPercent: 1, resetsAt: nil, windowMinutes: 300).pace(now: now))
    }
}

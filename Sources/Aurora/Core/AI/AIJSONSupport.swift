//  AIJSONSupport.swift
//  Aurora — AI用量：JSON 取值、时间解析、日志读取工具

import Foundation

enum AIJSON {
    static func int(_ value: Any?) -> Int {
        if let number = value as? Int { return number }
        if let number = value as? Double { return Int(number) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) ?? 0 }
        return 0
    }

    static func double(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            return Double(trimmed)
        }
        return nil
    }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    static func dict(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    static func array(_ value: Any?) -> [Any]? {
        value as? [Any]
    }

    /// 支持 ISO8601（带/不带小数秒）与 Unix 秒/毫秒。
    static func date(_ value: Any?) -> Date? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if let date = isoFractional.date(from: trimmed) ?? isoPlain.date(from: trimmed) { return date }
            if let number = Double(trimmed) {
                return Date(timeIntervalSince1970: number > 1e12 ? number / 1000 : number)
            }
            return nil
        }
        if let number = double(value) { return Date(timeIntervalSince1970: number > 1e12 ? number / 1000 : number) }
        return nil
    }

    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return isoFractional.date(from: trimmed) ?? isoPlain.date(from: trimmed)
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}

enum AILogReader {
    /// 逐行读取，不在内存里持有整个文件。
    static func visitLines(_ handle: FileHandle, _ visit: (Data) -> Void) throws {
        var tail = Data()
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let block = try handle.read(upToCount: 64 * 1024), !block.isEmpty else { return false }
            var start = block.startIndex
            while let newline = block[start...].firstIndex(of: 0x0A) {
                if tail.isEmpty {
                    if start != newline { visit(block[start..<newline]) }
                } else {
                    tail.append(contentsOf: block[start..<newline])
                    visit(tail)
                    tail = Data()
                }
                start = newline + 1
            }
            tail.append(contentsOf: block[start...])
            return true
        }) {}
        if !tail.isEmpty { visit(tail) }
    }

    static func logFiles(under roots: [URL], days: Int, extensions: [String] = ["jsonl"],
                         limit: Int = 1200, now: Date = Date()) -> [URL] {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var result: [URL] = []
        for root in roots where fm.fileExists(atPath: root.path) {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator {
                guard extensions.contains(url.pathExtension.lowercased()) else { continue }
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true,
                      let modified = values?.contentModificationDate, modified >= cutoff else { continue }
                result.append(url)
                if result.count >= limit { return result }
            }
        }
        return result
    }
}

/// Codex 配额窗口解析（同时兼容 rollout 日志的 snake_case 与 app-server 的 camelCase）。
enum AICodexLimits {
    static func parseWindows(_ limits: [String: Any], prefix: String = "") -> [AIQuotaWindow] {
        var windows: [AIQuotaWindow] = []
        for slot in ["primary", "secondary"] {
            guard let block = limits[slot] as? [String: Any] else { continue }
            let used = AIJSON.double(block["used_percent"]) ?? AIJSON.double(block["usedPercent"])
            guard let used else { continue }
            let minutes = AIJSON.int(block["window_minutes"] ?? block["windowDurationMins"])
            let reset = AIJSON.date(block["resets_at"] ?? block["resetsAt"])
            windows.append(AIQuotaWindow(id: prefix + slot,
                                         label: windowLabel(minutes: minutes),
                                         usedPercent: min(max(used, 0), 100),
                                         resetsAt: reset,
                                         windowMinutes: minutes))
        }
        return windows
    }

    static func windowLabel(minutes: Int) -> String {
        switch minutes {
        case 0: return T("额度")
        case 300: return T("5 小时")
        case 1440: return T("每天")
        case 10080: return T("每周")
        case ..<120: return TF("%d 分钟", minutes)
        case ..<2880: return TF("%d 小时", max(1, minutes / 60))
        default: return TF("%d 天", max(1, minutes / 1440))
        }
    }

    static func planLabel(_ raw: String?) -> String? {
        guard let raw = AIJSON.string(raw) else { return nil }
        switch raw.lowercased() {
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "prolite": return "Pro Lite"
        case "promax": return "Pro Max"
        case "team": return "Team"
        case "business", "self_serve_business_usage_based", "self_serve_business_prolite": return "Business"
        case "ent26", "enterprise", "enterprise_cbp_automation", "enterprise_cbp_usage_based": return "Enterprise"
        case "edu", "edu_plus", "edu_pro": return "Edu"
        case "sci", "sci_plus": return "Science"
        case "free": return "Free"
        case "go": return "Go"
        case "unknown": return nil
        default: return raw.capitalized
        }
    }
}

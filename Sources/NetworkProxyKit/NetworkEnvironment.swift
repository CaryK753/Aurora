//  NetworkEnvironment.swift
//  Aurora — 网络环境检测：IP 画像、类型判定与纯净度评分
//
//  数据来源都是公开数据库/接口（按可用性降级，互不依赖）：
//  · ip-api.com      归属地 / ISP / ASN / proxy / hosting / mobile（免 Key，HTTP，45 次/分钟）
//  · ipwho.is        归属地 / ASN / ISP（免 Key，HTTPS，作为地理信息交叉校验）
//  · ipapi.is        机房 / VPN / 代理 / Tor / 滥用分 / 公司类型（免 Key 只有归属，免费 Key 全量）
//  · proxycheck.io   代理 / VPN / 风险分 0–100（免 Key 100 次/天，免费 Key 1000 次/天）
//  · Scamalytics     公开查询页的欺诈分 0–100（页面结构变化时自动跳过）
//
//  纯净度是 Aurora 的综合评分（0–100 越高越干净），不是任何一家的官方分数；
//  每一条扣分都会列在 factors 里，方便核对。

import Foundation

public enum IPAddressKind: String, Codable, Sendable, CaseIterable {
    case datacenter, residential, business, mobile, education, government, proxy, unknown
}

public enum PurityGrade: String, Codable, Sendable {
    case excellent, good, fair, poor, bad

    public static func from(score: Int) -> PurityGrade {
        switch score {
        case 90...: return .excellent
        case 75..<90: return .good
        case 60..<75: return .fair
        case 40..<60: return .poor
        default: return .bad
        }
    }
}

public struct PurityFactor: Codable, Equatable, Sendable {
    /// datacenter / proxy / vpn / tor / abuse / risk / fraud / blacklist
    public var reason: String
    public var delta: Int
    public var detail: String?

    public init(reason: String, delta: Int, detail: String? = nil) {
        self.reason = reason
        self.delta = delta
        self.detail = detail
    }
}

public struct IPGeoInfo: Codable, Equatable, Sendable {
    public var country = ""
    public var countryCode = ""
    public var region = ""
    public var city = ""
    public var isp = ""
    public var org = ""
    public var asn = ""
    public var asname = ""
    public var timezone = ""
    public var reverse = ""
    public var companyType = ""
    public var hostingProvider = ""

    public init() {}
}

public struct IPSourceReport: Codable, Equatable, Identifiable, Sendable {
    public var id: String { source }
    public var source: String
    public var ok: Bool
    public var note: String?
    public var isDatacenter = false
    public var isProxy = false
    public var isVPN = false
    public var isTor = false
    public var isMobile = false
    public var fraudScore: Int?
    public var abuseScore: Double?
    public var risk: Int?
    public var blacklistCount: Int?
    public var details: [String] = []

    public init(source: String, ok: Bool, note: String? = nil) {
        self.source = source
        self.ok = ok
        self.note = note
    }
}

public struct NetworkEnvironmentReport: Codable, Equatable, Sendable {
    public var ip: String
    public var queriedAt: Date
    public var viaProxy: Bool
    public var proxyPort: Int?
    public var geo: IPGeoInfo
    public var kind: IPAddressKind
    public var kindDetail: String
    public var isDatacenter: Bool
    public var isMobile: Bool
    public var isProxy: Bool
    public var isVPN: Bool
    public var isTor: Bool
    public var fraudScore: Int?
    public var abuseScorePercent: Double?
    public var riskScore: Int?
    public var blacklistCount: Int?
    public var purityScore: Int
    public var grade: PurityGrade
    public var factors: [PurityFactor]
    public var reports: [IPSourceReport]
}

public enum NetworkSourceParser {
    private static func text(_ value: Any?) -> String {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private static func flag(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String {
            return ["true", "yes", "1", "y"].contains(string.lowercased())
        }
        return false
    }

    // MARK: ip-api.com

    public static func parseIPAPI(_ data: Data) -> (geo: IPGeoInfo, report: IPSourceReport)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["status"] as? String) == "success" else { return nil }
        var geo = IPGeoInfo()
        geo.country = text(object["country"])
        geo.countryCode = text(object["countryCode"])
        geo.region = text(object["regionName"])
        geo.city = text(object["city"])
        geo.isp = text(object["isp"])
        geo.org = text(object["org"])
        geo.asn = text(object["as"])
        geo.asname = text(object["asname"])
        geo.timezone = text(object["timezone"])
        geo.reverse = text(object["reverse"])

        var report = IPSourceReport(source: "ip-api.com", ok: true)
        report.isDatacenter = flag(object["hosting"])
        report.isProxy = flag(object["proxy"])
        report.isMobile = flag(object["mobile"])
        let asText = text(object["as"])
        if !asText.isEmpty { report.details.append(asText) }
        let org = text(object["org"]).isEmpty ? text(object["isp"]) : text(object["org"])
        if !org.isEmpty { report.details.append(org) }
        return (geo, report)
    }

    // MARK: ipwho.is

    public static func parseIPWho(_ data: Data) -> (geo: IPGeoInfo, report: IPSourceReport)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["success"] as? Bool) != false else { return nil }
        var geo = IPGeoInfo()
        geo.country = text(object["country"])
        geo.countryCode = text(object["country_code"])
        geo.region = text(object["region"])
        geo.city = text(object["city"])
        if let connection = object["connection"] as? [String: Any] {
            let asn = text(connection["asn"])
            geo.asn = asn.isEmpty ? "" : (asn.lowercased().hasPrefix("as") ? asn : "AS\(asn)")
            geo.isp = text(connection["isp"])
            geo.org = text(connection["org"])
        }
        if let timezone = object["timezone"] as? [String: Any] {
            geo.timezone = text(timezone["id"])
        }
        var report = IPSourceReport(source: "ipwho.is", ok: true, note: "免 Key 仅返回归属信息")
        if !geo.isp.isEmpty { report.details.append(geo.isp) }
        if !geo.asn.isEmpty { report.details.append(geo.asn) }
        return (geo, report)
    }

    // MARK: ipapi.is

    public static func parseIPAPIIs(_ data: Data) -> (geo: IPGeoInfo, report: IPSourceReport)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil else { return nil }
        var geo = IPGeoInfo()
        if let location = object["location"] as? [String: Any] {
            geo.country = text(location["country"])
            geo.countryCode = text(location["country_code"])
            geo.city = text(location["city"])
            geo.region = text(location["region"])
            geo.timezone = text(location["timezone"])
        }
        if geo.country.isEmpty {
            geo.country = text(object["country"])
            geo.city = text(object["city"])
            geo.region = text(object["region"])
            geo.timezone = text(object["timezone"])
        }
        if let asn = object["asn"] as? [String: Any] {
            let number = text(asn["asn"])
            geo.asn = number.lowercased().hasPrefix("as") ? number : "AS\(number)"
            geo.asname = text(asn["org"]).isEmpty ? text(asn["descr"]) : text(asn["org"])
        } else if let asnText = object["asn"] as? String {
            geo.asn = asnText
        }
        if let company = object["company"] as? [String: Any] {
            geo.org = text(company["name"])
            geo.companyType = text(company["type"])
        } else if let companyText = object["company"] as? String {
            geo.org = companyText
        }
        if let hosting = object["hosting"] as? [String: Any] {
            geo.hostingProvider = text(hosting["provider"])
        }
        geo.reverse = text(object["hostname"])

        let hasFlags = ["is_datacenter", "is_proxy", "is_vpn", "is_tor"].contains { object[$0] != nil }
        var report = IPSourceReport(source: "ipapi.is", ok: true)
        report.isDatacenter = flag(object["is_datacenter"])
        report.isProxy = flag(object["is_proxy"])
        report.isVPN = flag(object["is_vpn"])
        report.isTor = flag(object["is_tor"])
        report.isMobile = flag(object["is_mobile"])
        if let raw = object["abuser_score"] {
            let parsed: Double?
            if let number = raw as? NSNumber { parsed = number.doubleValue }
            else if let string = raw as? String { parsed = Double(string.split(separator: " ").first ?? "") }
            else { parsed = nil }
            if let parsed {
                // 0–1 的口径；个别版本给百分比，大于 1 时按 0–100 归一
                report.abuseScore = min(max(parsed > 1 ? parsed / 100 : parsed, 0), 1)
            }
        }
        if let abuser = object["is_abuser"] as? Bool, abuser { report.details.append("abuser") }
        if !geo.companyType.isEmpty { report.details.append(geo.companyType) }
        if !geo.hostingProvider.isEmpty { report.details.append(geo.hostingProvider) }
        if !hasFlags { report.note = "免 Key 查询仅含归属信息（完整检测需免费 API Key）" }
        return (geo, report)
    }

    // MARK: proxycheck.io

    public static func parseProxyCheck(_ data: Data, ip: String) -> IPSourceReport? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let status = (object["status"] as? String) ?? ""
        guard status == "ok" || status == "warning" else {
            var report = IPSourceReport(source: "proxycheck.io", ok: false)
            report.note = text(object["message"]).isEmpty ? "查询被拒绝或额度已用完" : text(object["message"])
            return report
        }
        guard let item = object[ip] as? [String: Any] else { return nil }
        var report = IPSourceReport(source: "proxycheck.io", ok: true)
        report.isProxy = flag(item["proxy"])
        let type = text(item["type"])
        let lower = type.lowercased()
        if lower.contains("vpn") { report.isVPN = true }
        if lower.contains("tor") { report.isTor = true }
        if lower.contains("host") || lower.contains("server") { report.isDatacenter = true }
        if lower.contains("compromised") { report.isProxy = true }
        if let risk = item["risk"] as? NSNumber { report.risk = min(100, max(0, risk.intValue)) }
        else if let riskText = item["risk"] as? String, let value = Int(riskText) { report.risk = min(100, max(0, value)) }
        if !type.isEmpty { report.details.append(type) }
        let provider = text(item["provider"])
        if !provider.isEmpty && provider.lowercased() != "unknown" { report.details.append(provider) }
        return report
    }

    // MARK: Scamalytics（公开查询页）

    public static func parseScamalyticsHTML(_ data: Data) -> IPSourceReport? {
        guard let html = String(data: data, encoding: .utf8) else { return nil }
        let pattern = "Fraud Score:\\s*(?:<[^>]+>\\s*)*?(\\d{1,3})"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let ns = html as NSString
        guard let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else { return nil }
        let score = Int(ns.substring(with: match.range(at: 1))) ?? 0
        var report = IPSourceReport(source: "Scamalytics", ok: true)
        report.fraudScore = min(100, max(0, score))
        let riskPattern = "Risk:\\s*(?:<[^>]+>\\s*)*?([A-Za-z ]{3,20})"
        if let riskRegex = try? NSRegularExpression(pattern: riskPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
           let riskMatch = riskRegex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)),
           riskMatch.numberOfRanges >= 2 {
            let riskText = ns.substring(with: riskMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !riskText.isEmpty { report.details.append(riskText) }
        }
        return report
    }

    // MARK: Cloudflare trace

    public static func parseCloudflareTrace(_ text: String) -> (ip: String, location: String, colo: String)? {
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let index = line.firstIndex(of: "=") else { continue }
            fields[String(line[..<index])] = String(line[line.index(after: index)...])
        }
        guard let ip = fields["ip"], !ip.isEmpty else { return nil }
        return (ip, fields["loc"] ?? "", fields["colo"] ?? "")
    }
}

public enum NetworkEnvironmentClassifier {
    private static let hostingKeywords = [
        "amazon", "aws", "google cloud", "microsoft", "azure", "digitalocean", "ovh", "hetzner",
        "linode", "akamai", "vultr", "oracle cloud", "alibaba cloud", "aliyun", "tencent cloud",
        "cloudflare", "contabo", "leaseweb", "choopa", "m247", "datacamp", "cdn77", "scaleway",
        "hosting", "datacenter", "data center", "server", "cloud", "colocation", "vps"
    ]
    private static let mobileKeywords = [
        "mobile", "cellular", "wireless", "lte", "5g", "4g", "t-mobile", "verizon wireless",
        "china mobile", "china unicom", "att mobility", "docomo", "softbank", "kddi"
    ]
    private static let residentialKeywords = [
        "broadband", "telecom", "telecommunication", "comcast", "verizon", "at&t", "xfinity",
        "spectrum", "charter", "cox", "frontier", "centurylink", "bt ", "virgin media", "sky broadband",
        "china telecom", "chinanet", "china unicom", "proxad", "free sas", "orange", "vodafone",
        "deutsche telekom", "ntt", "fiber", "cable", "dsl", "internet service", "isp"
    ]
    private static let educationKeywords = ["university", "college", "school", "edu", "academic", "research network"]
    private static let governmentKeywords = ["government", "gov", "municipal", "federal", "ministry", "agency", "military", "defense"]
    private static let businessKeywords = ["business", "enterprise", "corp", "company", "bank", "inc", "llc", "ltd", "group"]

    public static func build(ip: String, viaProxy: Bool, proxyPort: Int?, geo: IPGeoInfo,
                             reports: [IPSourceReport], now: Date = Date()) -> NetworkEnvironmentReport {
        let usable = reports.filter(\.ok)
        let datacenterFlag = usable.contains { $0.isDatacenter }
        let proxyFlag = usable.contains { $0.isProxy }
        let vpnFlag = usable.contains { $0.isVPN }
        let torFlag = usable.contains { $0.isTor }
        let mobileFlag = usable.contains { $0.isMobile }

        let haystack = [geo.isp, geo.org, geo.asname, geo.hostingProvider].joined(separator: " ").lowercased()
        let type = geo.companyType.lowercased()

        let hostingHit = hostingKeywords.contains { haystack.contains($0) }
        let mobileHit = mobileKeywords.contains { haystack.contains($0) }
        let educationHit = educationKeywords.contains { haystack.contains($0) }
        let governmentHit = governmentKeywords.contains { haystack.contains($0) }
        let residentialHit = residentialKeywords.contains { haystack.contains($0) }
        let businessHit = businessKeywords.contains { haystack.contains($0) }

        var kind: IPAddressKind = .unknown
        if datacenterFlag || hostingHit || type == "hosting" {
            kind = .datacenter
        } else if mobileFlag || mobileHit {
            kind = .mobile
        } else if type == "education" || educationHit {
            kind = .education
        } else if type == "government" || governmentHit {
            kind = .government
        } else if type == "isp" || residentialHit {
            kind = .residential
        } else if ["business", "banking", "company", "enterprise"].contains(type) || businessHit {
            kind = .business
        } else if torFlag || vpnFlag || proxyFlag {
            kind = .proxy
        }

        var detailParts: [String] = []
        if !geo.hostingProvider.isEmpty { detailParts.append(geo.hostingProvider) }
        if !geo.companyType.isEmpty { detailParts.append(geo.companyType) }
        if detailParts.isEmpty, !geo.isp.isEmpty { detailParts.append(geo.isp) }
        if detailParts.isEmpty, !geo.org.isEmpty { detailParts.append(geo.org) }

        let isDatacenter = datacenterFlag || kind == .datacenter
        let fraud = usable.compactMap(\.fraudScore).max()
        let abuse = usable.compactMap(\.abuseScore).max()
        let risk = usable.compactMap(\.risk).max()
        let blacklist = usable.compactMap(\.blacklistCount).max()
        let abusePercent = abuse.map { $0 * 100 }

        var factors: [PurityFactor] = []
        var score = 100
        if isDatacenter {
            let name = geo.hostingProvider.isEmpty ? nil : geo.hostingProvider
            factors.append(PurityFactor(reason: "datacenter", delta: -25, detail: name))
            score -= 25
        }
        if torFlag {
            factors.append(PurityFactor(reason: "tor", delta: -45))
            score -= 45
        } else if vpnFlag {
            factors.append(PurityFactor(reason: "vpn", delta: -20))
            score -= 20
        } else if proxyFlag {
            factors.append(PurityFactor(reason: "proxy", delta: -25))
            score -= 25
        }
        if let abusePercent, abusePercent > 0.01 {
            let deduction = min(30, Int((abusePercent * 0.8).rounded()))
            if deduction > 0 {
                factors.append(PurityFactor(reason: "abuse", delta: -deduction,
                                            detail: String(format: "%.2f%%", abusePercent)))
                score -= deduction
            }
        }
        if let risk, risk > 0 {
            let deduction = min(30, Int((Double(risk) * 0.3).rounded()))
            if deduction > 0 {
                factors.append(PurityFactor(reason: "risk", delta: -deduction, detail: "\(risk)/100"))
                score -= deduction
            }
        }
        if let fraud, fraud > 0 {
            let deduction = min(45, Int((Double(fraud) * 0.45).rounded()))
            if deduction > 0 {
                factors.append(PurityFactor(reason: "fraud", delta: -deduction, detail: "\(fraud)/100"))
                score -= deduction
            }
        }
        if let blacklist, blacklist > 0 {
            let deduction = min(20, blacklist * 5)
            factors.append(PurityFactor(reason: "blacklist", delta: -deduction, detail: "\(blacklist)"))
            score -= deduction
        }
        score = min(100, max(0, score))

        return NetworkEnvironmentReport(
            ip: ip, queriedAt: now, viaProxy: viaProxy, proxyPort: proxyPort, geo: geo,
            kind: kind, kindDetail: detailParts.joined(separator: " · "),
            isDatacenter: isDatacenter, isMobile: mobileFlag || kind == .mobile,
            isProxy: proxyFlag, isVPN: vpnFlag, isTor: torFlag,
            fraudScore: fraud, abuseScorePercent: abusePercent, riskScore: risk, blacklistCount: blacklist,
            purityScore: score, grade: PurityGrade.from(score: score), factors: factors, reports: reports
        )
    }
}

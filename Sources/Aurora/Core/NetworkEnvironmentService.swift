//  NetworkEnvironmentService.swift
//  Aurora — 网络 › 检测：出口 IP 画像、纯净度评分与主流服务连通性
//
//  所有外部请求都通过 /usr/bin/curl 发起：指定代理端口时走本机内核（混合端口），
//  不指定时走真正的直连（不受 macOS 系统代理影响），方便对比「经代理 / 直连」。
//  IP 画像按 IP 缓存 6 小时，重复检测同一 IP 不会反复消耗公开接口的免费额度。

import Combine
import Foundation
import Network
import NetworkProxyKit

struct NetworkCurlResponse: Sendable {
    var status: Int?
    var body: String
    var error: String?
    var latencyMs: Int?
    var remoteIP: String?
    var exitCode: Int32
    var timedOut: Bool
}

enum NetworkCurl {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
    private static let marker = "__AURORA_META__"

    static func fetch(url: String, proxyPort: Int?, timeout: TimeInterval = 10,
                      headers: [String: String] = [:], includeBody: Bool = true) -> NetworkCurlResponse {
        guard URL(string: url) != nil else {
            return NetworkCurlResponse(status: nil, body: "", error: T("无效地址"), latencyMs: nil,
                                       remoteIP: nil, exitCode: -1, timedOut: false)
        }
        var arguments = [
            "-sS", "--max-time", String(format: "%.0f", timeout), "--connect-timeout", "4",
            "-A", userAgent,
            "-w", "\n\(marker)%{http_code}|%{time_total}|%{remote_ip}"
        ]
        if let proxyPort, proxyPort > 0 {
            arguments += ["--proxy", "http://127.0.0.1:\(proxyPort)"]
        } else {
            // 明确直连：忽略环境变量里的 http_proxy 等设置
            arguments += ["--noproxy", "*"]
        }
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            arguments += ["-H", "\(key): \(value)"]
        }
        if !includeBody { arguments += ["-o", "/dev/null"] }
        arguments.append(url)
        let result = CommandRunner.runSync("/usr/bin/curl", arguments, timeout: timeout + 1.5)
        var body = result.output
        var meta = ""
        if let range = result.output.range(of: marker, options: .backwards) {
            meta = String(result.output[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            body = String(result.output[..<range.lowerBound])
        }
        let fields = meta.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        var status: Int?
        if let first = fields.first, let code = Int(first.trimmingCharacters(in: .whitespaces)), code > 0 {
            status = code
        }
        var latency: Int?
        if fields.count > 1, let seconds = Double(fields[1].trimmingCharacters(in: .whitespaces)) {
            latency = Int((seconds * 1000).rounded())
        }
        let remote = fields.count > 2 ? fields[2].trimmingCharacters(in: .whitespaces) : ""
        let errorText = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
        return NetworkCurlResponse(
            status: status, body: body,
            error: errorText.isEmpty ? nil : errorText,
            latencyMs: latency,
            remoteIP: remote.isEmpty ? nil : remote,
            exitCode: result.status,
            timedOut: result.timedOut
        )
    }
}

struct NetworkConnectivityResult: Identifiable, Equatable, Sendable {
    enum State: String, Sendable { case pending, ok, restricted, failed }
    let id: String
    let name: String
    let group: ConnectivityGroup
    let url: String
    var state: State = .pending
    var statusCode: Int?
    var latencyMs: Int?
    var note: String?

    var isOK: Bool { state == .ok }
}

enum ConnectivityGroup: String, CaseIterable, Sendable {
    case overseas, domestic
}

struct ConnectivityTarget: Sendable {
    enum Kind: Sendable { case standard, apiAuth, regionSensitive }
    let id: String
    let name: String
    let group: ConnectivityGroup
    let url: String
    let kind: Kind
}

@MainActor
final class NetworkEnvironmentService: ObservableObject {
    @Published private(set) var report: NetworkEnvironmentReport?
    @Published private(set) var connectivity: [NetworkConnectivityResult] = []
    @Published private(set) var isChecking = false
    @Published private(set) var isTestingServices = false
    @Published private(set) var error: String?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var connectivityPath = ""

    private var cache: [String: NetworkEnvironmentReport] = [:]
    private let cacheTTL: TimeInterval = 6 * 3600

    init() { loadCache() }

    var isBusy: Bool { isChecking || isTestingServices }

    /// 环境检测 + 服务连通性；界面点「开始检测」时调用。
    func runAll(proxyPort: Int?, viaProxy: Bool, force: Bool = true) async {
        guard !isBusy else { return }
        await check(proxyPort: proxyPort, viaProxy: viaProxy, force: force)
        await testServices(proxyPort: proxyPort)
    }

    /// 只做环境检测（出口 IP + 类型 + 纯净度）。
    func check(proxyPort: Int?, viaProxy: Bool, force: Bool = true) async {
        guard !isChecking else { return }
        isChecking = true
        error = nil
        let ipapiisKey = UserDefaults.standard.string(forKey: "network.ipapiisKey")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let proxycheckKey = UserDefaults.standard.string(forKey: "network.proxycheckKey")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cached = cache
        let ttl = cacheTTL
        let outcome = await Task.detached(priority: .userInitiated) {
            NetworkEnvironmentProbe.probe(proxyPort: proxyPort, viaProxy: viaProxy, force: force,
                                          cached: cached, ttl: ttl,
                                          ipapiisKey: ipapiisKey, proxycheckKey: proxycheckKey)
        }.value
        isChecking = false
        switch outcome {
        case .success(let value):
            report = value
            lastUpdated = value.queriedAt
            cache[value.ip] = value
            pruneCache()
            saveCache()
        case .failure(let message):
            error = message
        }
    }

    /// 只测主流服务连通性。
    func testServices(proxyPort: Int?) async {
        guard !isTestingServices else { return }
        isTestingServices = true
        connectivity = Self.targets.map {
            NetworkConnectivityResult(id: $0.id, name: $0.name, group: $0.group, url: $0.url)
        }
        connectivityPath = proxyPort.map(String.init) ?? "direct"
        let results = await Task.detached(priority: .userInitiated) {
            NetworkEnvironmentProbe.testServices(proxyPort: proxyPort)
        }.value
        connectivity = results
        isTestingServices = false
    }

    func connectivityMatches(proxyPort: Int?) -> Bool {
        connectivityPath == (proxyPort.map(String.init) ?? "direct")
    }

    // MARK: - 目标列表

    static let targets: [ConnectivityTarget] = [
        ConnectivityTarget(id: "openai", name: "OpenAI API", group: .overseas,
                           url: "https://api.openai.com/v1/models", kind: .apiAuth),
        ConnectivityTarget(id: "chatgpt", name: "ChatGPT", group: .overseas,
                           url: "https://chatgpt.com/", kind: .standard),
        ConnectivityTarget(id: "anthropic", name: "Anthropic API", group: .overseas,
                           url: "https://api.anthropic.com/v1/models", kind: .regionSensitive),
        ConnectivityTarget(id: "claude", name: "Claude", group: .overseas,
                           url: "https://claude.ai/", kind: .standard),
        ConnectivityTarget(id: "google", name: "Google", group: .overseas,
                           url: "https://www.google.com/generate_204", kind: .standard),
        ConnectivityTarget(id: "gemini", name: "Gemini", group: .overseas,
                           url: "https://generativelanguage.googleapis.com/v1beta/models", kind: .regionSensitive),
        ConnectivityTarget(id: "youtube", name: "YouTube", group: .overseas,
                           url: "https://www.youtube.com/", kind: .standard),
        ConnectivityTarget(id: "github", name: "GitHub", group: .overseas,
                           url: "https://api.github.com/", kind: .standard),
        ConnectivityTarget(id: "netflix", name: "Netflix", group: .overseas,
                           url: "https://www.netflix.com/", kind: .standard),
        ConnectivityTarget(id: "telegram", name: "Telegram", group: .overseas,
                           url: "https://api.telegram.org/", kind: .standard),
        ConnectivityTarget(id: "x", name: "X", group: .overseas,
                           url: "https://x.com/", kind: .standard),
        ConnectivityTarget(id: "tiktok", name: "TikTok", group: .overseas,
                           url: "https://www.tiktok.com/", kind: .standard),
        ConnectivityTarget(id: "spotify", name: "Spotify", group: .overseas,
                           url: "https://open.spotify.com/", kind: .standard),
        ConnectivityTarget(id: "baidu", name: "百度", group: .domestic,
                           url: "https://www.baidu.com/", kind: .standard),
        ConnectivityTarget(id: "bilibili", name: "哔哩哔哩", group: .domestic,
                           url: "https://www.bilibili.com/", kind: .standard),
        ConnectivityTarget(id: "wechat", name: "微信", group: .domestic,
                           url: "https://weixin.qq.com/", kind: .standard)
    ]

    // MARK: - 缓存

    private var cacheURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aurora/Network", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent("environment-cache.json")
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let map = try? JSONDecoder().decode([String: NetworkEnvironmentReport].self, from: data) else { return }
        cache = map
        if let newest = map.values.map(\.queriedAt).max() {
            report = map.values.first(where: { $0.queriedAt == newest })
            lastUpdated = newest
        }
    }

    private func saveCache() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        let url = cacheURL
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func pruneCache() {
        guard cache.count > 12 else { return }
        let keep = cache.sorted { $0.value.queriedAt > $1.value.queriedAt }.prefix(12)
        cache = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }
}

// MARK: - 后台探测

enum NetworkEnvironmentProbe {
    enum Outcome: Sendable {
        case success(NetworkEnvironmentReport)
        case failure(String)
    }

    static func probe(proxyPort: Int?, viaProxy: Bool, force: Bool, cached: [String: NetworkEnvironmentReport],
                      ttl: TimeInterval, ipapiisKey: String, proxycheckKey: String) -> Outcome {
        guard let ip = discoverIP(proxyPort: proxyPort) else {
            return .failure(T("无法获取出口 IP，请检查网络或代理连接"))
        }
        if !force, let hit = cached[ip], Date().timeIntervalSince(hit.queriedAt) < ttl {
            var refreshed = hit
            refreshed.viaProxy = viaProxy
            refreshed.proxyPort = proxyPort
            return .success(refreshed)
        }

        let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ip
        var tasks: [(String, String, [String: String])] = [
            ("ipapi", "http://ip-api.com/json/\(encoded)?fields=status,message,country,countryCode,regionName,city,isp,org,as,asname,mobile,proxy,hosting,reverse,timezone,query", [:]),
            ("ipwho", "https://ipwho.is/\(encoded)", [:]),
            ("ipapiis", "https://api.ipapi.is/?q=\(encoded)", ipapiisKey.isEmpty ? [:] : ["Authorization": "Bearer \(ipapiisKey)"]),
            ("proxycheck", "https://proxycheck.io/v2/\(encoded)?vpn=1&asn=1&risk=1" + (proxycheckKey.isEmpty ? "" : "&key=\(proxycheckKey)"), [:]),
            ("scamalytics", "https://scamalytics.com/ip/\(encoded)", [:])
        ]
        if tasks.isEmpty { tasks = [] }

        let lock = NSLock()
        var responses: [String: NetworkCurlResponse] = [:]
        DispatchQueue.concurrentPerform(iterations: tasks.count) { index in
            let task = tasks[index]
            let response = NetworkCurl.fetch(url: task.1, proxyPort: proxyPort, timeout: 10,
                                             headers: task.2, includeBody: true)
            lock.lock()
            responses[task.0] = response
            lock.unlock()
        }

        var geo: IPGeoInfo?
        var reports: [IPSourceReport] = []

        func mergeGeo(_ incoming: IPGeoInfo) {
            guard var current = geo else {
                geo = incoming
                return
            }
            if current.country.isEmpty { current.country = incoming.country }
            if current.countryCode.isEmpty { current.countryCode = incoming.countryCode }
            if current.region.isEmpty { current.region = incoming.region }
            if current.city.isEmpty { current.city = incoming.city }
            if current.isp.isEmpty { current.isp = incoming.isp }
            if current.org.isEmpty { current.org = incoming.org }
            if current.asn.isEmpty { current.asn = incoming.asn }
            if current.asname.isEmpty { current.asname = incoming.asname }
            if current.timezone.isEmpty { current.timezone = incoming.timezone }
            if current.reverse.isEmpty { current.reverse = incoming.reverse }
            if current.companyType.isEmpty { current.companyType = incoming.companyType }
            if current.hostingProvider.isEmpty { current.hostingProvider = incoming.hostingProvider }
            geo = current
        }

        func failureNote(_ response: NetworkCurlResponse?) -> String {
            guard let response else { return T("未返回数据") }
            if let status = response.status, status == 429 { return T("请求过于频繁（429）") }
            if response.timedOut || response.exitCode == 28 { return T("请求超时") }
            if let status = response.status { return "HTTP \(status)" }
            return T("无法连接")
        }

        // ip-api.com
        if let response = responses["ipapi"], let data = response.body.data(using: .utf8),
           let parsed = NetworkSourceParser.parseIPAPI(data) {
            mergeGeo(parsed.geo)
            reports.append(parsed.report)
        } else {
            reports.append(IPSourceReport(source: "ip-api.com", ok: false, note: failureNote(responses["ipapi"])))
        }
        // ipwho.is
        if let response = responses["ipwho"], let data = response.body.data(using: .utf8),
           let parsed = NetworkSourceParser.parseIPWho(data) {
            mergeGeo(parsed.geo)
            reports.append(parsed.report)
        } else {
            reports.append(IPSourceReport(source: "ipwho.is", ok: false, note: failureNote(responses["ipwho"])))
        }
        // ipapi.is
        if let response = responses["ipapiis"], let data = response.body.data(using: .utf8),
           let parsed = NetworkSourceParser.parseIPAPIIs(data) {
            mergeGeo(parsed.geo)
            reports.append(parsed.report)
        } else {
            reports.append(IPSourceReport(source: "ipapi.is", ok: false, note: failureNote(responses["ipapiis"])))
        }
        // proxycheck.io
        if let response = responses["proxycheck"], let data = response.body.data(using: .utf8),
           let report = NetworkSourceParser.parseProxyCheck(data, ip: ip) {
            reports.append(report)
        } else {
            reports.append(IPSourceReport(source: "proxycheck.io", ok: false, note: failureNote(responses["proxycheck"])))
        }
        // Scamalytics（best-effort）
        if let response = responses["scamalytics"], let data = response.body.data(using: .utf8),
           let report = NetworkSourceParser.parseScamalyticsHTML(data) {
            reports.append(report)
        } else {
            reports.append(IPSourceReport(source: "Scamalytics", ok: false, note: T("查询页未返回可解析的欺诈分")))
        }

        let report = NetworkEnvironmentClassifier.build(ip: ip, viaProxy: viaProxy, proxyPort: proxyPort,
                                                        geo: geo ?? IPGeoInfo(), reports: reports)
        return .success(report)
    }

    static func discoverIP(proxyPort: Int?) -> String? {
        // 1) ipify JSON
        let ipify = NetworkCurl.fetch(url: "https://api.ipify.org?format=json", proxyPort: proxyPort,
                                      timeout: 8, includeBody: true)
        if ipify.status == 200, let data = ipify.body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ip = object["ip"] as? String, isValidIP(ip) {
            return ip.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 2) 纯文本回退
        for url in ["https://icanhazip.com", "https://ifconfig.me/ip", "https://api.ipify.org"] {
            let response = NetworkCurl.fetch(url: url, proxyPort: proxyPort, timeout: 8, includeBody: true)
            let text = response.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if response.status == 200, isValidIP(text) { return text }
        }
        // 3) Cloudflare trace
        let trace = NetworkCurl.fetch(url: "https://www.cloudflare.com/cdn-cgi/trace", proxyPort: proxyPort,
                                      timeout: 8, includeBody: true)
        if let parsed = NetworkSourceParser.parseCloudflareTrace(trace.body), isValidIP(parsed.ip) {
            return parsed.ip
        }
        return nil
    }

    static func isValidIP(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 45, !text.contains(" ") else { return false }
        return IPv4Address(text) != nil || IPv6Address(text) != nil
    }

    // MARK: 主流服务连通性

    static func testServices(proxyPort: Int?) -> [NetworkConnectivityResult] {
        let targets = NetworkEnvironmentService.targets
        var results = [NetworkConnectivityResult?](repeating: nil, count: targets.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: targets.count) { index in
            let value = evaluate(targets[index], proxyPort: proxyPort)
            lock.lock()
            results[index] = value
            lock.unlock()
        }
        return results.compactMap { $0 }
    }

    private static func evaluate(_ target: ConnectivityTarget, proxyPort: Int?) -> NetworkConnectivityResult {
        var result = NetworkConnectivityResult(id: target.id, name: target.name, group: target.group, url: target.url)
        let includeBody: Bool
        switch target.kind {
        case .standard: includeBody = false
        case .apiAuth, .regionSensitive: includeBody = true
        }
        let response = NetworkCurl.fetch(url: target.url, proxyPort: proxyPort, timeout: 8,
                                         headers: ["Accept": "*/*"], includeBody: includeBody)
        result.statusCode = response.status
        result.latencyMs = response.latencyMs
        guard let status = response.status else {
            result.state = .failed
            if response.timedOut || response.exitCode == 28 {
                result.note = T("超时")
            } else {
                switch response.exitCode {
                case 6: result.note = T("域名解析失败")
                case 7: result.note = T("连接被拒绝或不可达")
                case 35, 60: result.note = T("TLS 证书错误")
                case 56: result.note = T("连接被重置")
                default: result.note = T("无法连接")
                }
            }
            return result
        }

        let body = response.body.lowercased()
        let regionSignals = [
            "not supported in your location", "location is not supported", "not available in your country",
            "request not allowed", "unsupported_country", "unsupported region", "region not supported",
            "country, region, or territory not supported", "service is not available in your"
        ]
        let regionBlocked = regionSignals.contains { body.contains($0) }

        switch target.kind {
        case .standard:
            if (200..<400).contains(status) {
                result.state = .ok
            } else if status == 403 || status == 451 {
                result.state = .restricted
                result.note = status == 451 ? T("地区受限 (451)") : T("返回 403，可能受限")
            } else if status == 429 {
                result.state = .restricted
                result.note = T("请求过多 (429)")
            } else if status >= 500 {
                result.state = .failed
                result.note = TF("服务端错误 (%d)", status)
            } else {
                result.state = .ok
                result.note = TF("HTTP %d", status)
            }
        case .apiAuth:
            if status == 401 || (200..<300).contains(status) {
                result.state = .ok
                result.note = T("可访问（需鉴权）")
            } else if status == 403, regionBlocked {
                result.state = .restricted
                result.note = T("地区受限")
            } else if status == 403 || status == 429 || status == 400 || status == 404 {
                result.state = .ok
                result.note = TF("可访问（HTTP %d）", status)
            } else if status >= 500 {
                result.state = .failed
                result.note = TF("服务端错误 (%d)", status)
            } else {
                result.state = .ok
            }
        case .regionSensitive:
            if regionBlocked || status == 451 {
                result.state = .restricted
                result.note = T("地区受限")
            } else if status >= 500 {
                result.state = .failed
                result.note = TF("服务端错误 (%d)", status)
            } else if (200..<500).contains(status) {
                result.state = .ok
                result.note = status == 401 || status == 403 || status == 400 ? T("可访问（需鉴权）") : nil
            } else {
                result.state = .failed
                result.note = TF("HTTP %d", status)
            }
        }
        return result
    }
}

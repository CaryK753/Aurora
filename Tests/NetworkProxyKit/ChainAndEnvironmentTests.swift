import XCTest
@testable import NetworkProxyKit

final class ChainAndEnvironmentTests: XCTestCase {
    private func node(_ name: String, host: String) throws -> ProxyNode {
        try ProxyNode(["name": name, "type": "ss", "server": host, "port": 443,
                       "cipher": "aes-128-gcm", "password": "secret"])
    }

    private func subscription() throws -> ProxySubscription {
        ProxySubscription(nodes: [
            try node("Entry", host: "entry.example.com"),
            try node("Relay", host: "relay.example.com"),
            try node("Exit", host: "exit.example.com")
        ])
    }

    private func config(settings: ProxySettings) throws -> [String: Any] {
        let data = try ProxyConfiguration.generate(settings: settings, subscription: try subscription(), mainlandFile: nil)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func proxies(_ config: [String: Any]) -> [[String: Any]] {
        (config["proxies"] as? [[String: Any]]) ?? []
    }

    // MARK: - 链式代理

    func testChainAddsDialerProxyForExitAndHiddenRelays() throws {
        var settings = ProxySettings()
        settings.mode = .rule
        settings.bypassMainland = false
        settings.selectedNode = "Exit"
        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Entry", "Relay"])

        let config = try config(settings: settings)
        let list = proxies(config)
        let entry = try XCTUnwrap(list.first { ($0["name"] as? String) == "Entry" })
        XCTAssertNil(entry["dialer-proxy"], "入口节点应保持直接出站")
        let exit = try XCTUnwrap(list.first { ($0["name"] as? String) == "Exit" })
        let exitDialer = try XCTUnwrap(exit["dialer-proxy"] as? String)
        XCTAssertTrue(exitDialer.hasPrefix("aurora-chain-1-Relay"))
        let relayCopy = try XCTUnwrap(list.first { ($0["name"] as? String) == exitDialer })
        XCTAssertEqual(relayCopy["dialer-proxy"] as? String, "Entry")
        XCTAssertEqual(relayCopy["server"] as? String, "relay.example.com")

        // 策略组仍然只包含原始节点名，选中的出口名没变
        let groups = try XCTUnwrap(config["proxy-groups"] as? [[String: Any]])
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group["proxies"] as? [String], ["Entry", "Relay", "Exit"])

        // 原始 Relay 节点保持不带 dialer-proxy（只有隐藏副本带）
        let relayOriginal = try XCTUnwrap(list.first { ($0["name"] as? String) == "Relay" })
        XCTAssertNil(relayOriginal["dialer-proxy"])
    }

    func testSingleRelayChainsExitDirectlyThroughEntry() throws {
        var settings = ProxySettings()
        settings.mode = .rule
        settings.bypassMainland = false
        settings.selectedNode = "Exit"
        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Entry"])
        let config = try config(settings: settings)
        let exit = try XCTUnwrap(proxies(config).first { ($0["name"] as? String) == "Exit" })
        XCTAssertEqual(exit["dialer-proxy"] as? String, "Entry")
        XCTAssertEqual(proxies(config).count, 3, "单跳链不需要额外代理条目")
    }

    func testDisabledChainLeavesConfigUntouched() throws {
        var settings = ProxySettings()
        settings.mode = .rule
        settings.bypassMainland = false
        settings.selectedNode = "Exit"
        settings.proxyChain = ProxyChainSettings(enabled: false, relays: ["Entry"])
        let config = try config(settings: settings)
        XCTAssertEqual(proxies(config).count, 3)
        XCTAssertTrue(proxies(config).allSatisfy { $0["dialer-proxy"] == nil })
    }

    func testChainValidation() throws {
        let subscription = try subscription()
        var settings = ProxySettings()
        settings.selectedNode = "Exit"

        settings.proxyChain = ProxyChainSettings(enabled: true, relays: [])
        XCTAssertThrowsError(try ProxyChainPlanner.plan(settings: settings, subscription: subscription)) { error in
            XCTAssertTrue((error as? ProxyFailure)?.message.contains("至少需要一个前置节点") == true)
        }
        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Entry", "Entry"])
        XCTAssertThrowsError(try ProxyChainPlanner.plan(settings: settings, subscription: subscription))
        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Missing"])
        XCTAssertThrowsError(try ProxyChainPlanner.plan(settings: settings, subscription: subscription))
        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Exit"])
        XCTAssertThrowsError(try ProxyChainPlanner.plan(settings: settings, subscription: subscription))

        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Entry", "Relay"])
        let plan = try XCTUnwrap(try ProxyChainPlanner.plan(settings: settings, subscription: subscription))
        XCTAssertEqual(plan.hops, ["Entry", "Relay", "Exit"])
        XCTAssertEqual(plan.displayName, "Entry → Relay → Exit")
    }

    func testChainConfigPassesEngineValidationWhenAvailable() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let core = ProcessInfo.processInfo.environment["AURORA_PROXY_TEST_CORE"]
            ?? "\(home)/Library/Application Support/Aurora/Network/mihomo"
        guard FileManager.default.isExecutableFile(atPath: core) else {
            throw XCTSkip("No local mihomo binary found")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aurora-chain-\(UUID().uuidString)", isDirectory: true)
        try ProxyProfileStorage.prepare(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var settings = ProxySettings()
        settings.mode = .global
        settings.bypassMainland = false
        settings.selectedNode = "Exit"
        settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Entry", "Relay"])
        let url = directory.appendingPathComponent("active.json")
        try ProxyProfileStorage.save(ProxyConfiguration.generate(settings: settings, subscription: try subscription(), mainlandFile: nil), to: url)
        let check = Process()
        check.executableURL = URL(fileURLWithPath: core)
        check.arguments = ["-t", "-d", directory.path, "-f", url.path]
        let output = Pipe()
        check.standardOutput = output
        check.standardError = output
        try check.run()
        let diagnostic = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        check.waitUntilExit()
        XCTAssertEqual(check.terminationStatus, 0, diagnostic)
    }

    func testProxyChainPersistsInProfile() throws {
        var profile = ProxyProfile()
        profile.settings.proxyChain = ProxyChainSettings(enabled: true, relays: ["Entry", "Relay"])
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(ProxyProfile.self, from: data)
        XCTAssertEqual(decoded.settings.proxyChain, profile.settings.proxyChain)
    }

    func testLegacyProfileDecodesWithoutProxyChain() throws {
        let legacy = #"{"settings":{"selectedNode":"A","mode":"rule"},"subscriptions":[]}"#
        let profile = try JSONDecoder().decode(ProxyProfile.self, from: Data(legacy.utf8))
        XCTAssertFalse(profile.settings.proxyChain.enabled)
        XCTAssertTrue(profile.settings.proxyChain.relays.isEmpty)
    }

    // MARK: - 公开数据源解析

    func testIPAPIParsingFlagsAndGeo() throws {
        let json = """
        {"status":"success","country":"Japan","countryCode":"JP","regionName":"Tokyo","city":"Tokyo",
         "isp":"NTT Communications","org":"NTT","as":"AS4713 NTT","asname":"OCN","mobile":false,
         "proxy":true,"hosting":false,"reverse":"p123.net","timezone":"Asia/Tokyo","query":"1.2.3.4"}
        """
        let parsed = try XCTUnwrap(NetworkSourceParser.parseIPAPI(Data(json.utf8)))
        XCTAssertEqual(parsed.geo.countryCode, "JP")
        XCTAssertEqual(parsed.geo.asn, "AS4713 NTT")
        XCTAssertFalse(parsed.report.isDatacenter)
        XCTAssertTrue(parsed.report.isProxy)
        XCTAssertFalse(parsed.report.isMobile)
    }

    func testIPAPIIsHandlesAnonymousAndFullResponses() throws {
        let anonymous = """
        {"ip":"77.216.213.25","hostname":"vmi.example","is_bogon":false,"company":"Tele2 Sverige AB",
         "asn":"AS51167 Contabo GmbH","city":"Kista","region":"Stockholm","country":"Sweden",
         "timezone":"Europe/Berlin","docs":"https://ipapi.is/free-tier.html"}
        """
        let anon = try XCTUnwrap(NetworkSourceParser.parseIPAPIIs(Data(anonymous.utf8)))
        XCTAssertEqual(anon.geo.org, "Tele2 Sverige AB")
        XCTAssertEqual(anon.geo.asn, "AS51167 Contabo GmbH")
        XCTAssertEqual(anon.geo.country, "Sweden")
        XCTAssertNotNil(anon.report.note, "免 Key 响应要标注仅含归属信息")
        XCTAssertFalse(anon.report.isDatacenter)

        let full = """
        {"ip":"1.2.3.4","is_datacenter":true,"is_vpn":false,"is_proxy":true,"is_tor":false,
         "is_abuser":true,"abuser_score":"0.0123 (Low)",
         "asn":{"asn":15169,"org":"Google LLC","descr":"Google"},
         "company":{"name":"Google LLC","type":"hosting"},
         "hosting":{"provider":"Google Cloud"},
         "location":{"country":"United States","country_code":"US","city":"Mountain View"},
         "hostname":"dns.google"}
        """
        let parsed = try XCTUnwrap(NetworkSourceParser.parseIPAPIIs(Data(full.utf8)))
        XCTAssertTrue(parsed.report.isDatacenter)
        XCTAssertTrue(parsed.report.isProxy)
        XCTAssertEqual(parsed.geo.companyType, "hosting")
        XCTAssertEqual(parsed.geo.hostingProvider, "Google Cloud")
        XCTAssertEqual(parsed.geo.asn, "AS15169")
        XCTAssertEqual(parsed.report.abuseScore ?? 0, 0.0123, accuracy: 0.00001)
        XCTAssertNil(parsed.report.note)
    }

    func testProxyCheckAndScamalyticsParsing() throws {
        let proxycheck = """
        {"status":"ok","1.2.3.4":{"asn":"AS51167","provider":"Contabo GmbH","risk":33,"proxy":"no","type":"Hosting"}}
        """
        let report = try XCTUnwrap(NetworkSourceParser.parseProxyCheck(Data(proxycheck.utf8), ip: "1.2.3.4"))
        XCTAssertTrue(report.ok)
        XCTAssertTrue(report.isDatacenter)
        XCTAssertFalse(report.isProxy)
        XCTAssertEqual(report.risk, 33)

        let vpn = """
        {"status":"ok","1.2.3.4":{"risk":50,"proxy":"yes","type":"VPN","provider":"NordVPN"}}
        """
        let vpnReport = try XCTUnwrap(NetworkSourceParser.parseProxyCheck(Data(vpn.utf8), ip: "1.2.3.4"))
        XCTAssertTrue(vpnReport.isVPN)
        XCTAssertTrue(vpnReport.isProxy)
        XCTAssertEqual(vpnReport.risk, 50)

        let html = "<html><body><div>Fraud Score: 42</div><div>Risk: Medium</div></body></html>"
        let scam = try XCTUnwrap(NetworkSourceParser.parseScamalyticsHTML(Data(html.utf8)))
        XCTAssertEqual(scam.fraudScore, 42)
        XCTAssertEqual(scam.details, ["Medium"])
    }

    func testCloudflareTraceParsing() {
        let text = "fl=123\nh=cloudflare.com\nip=203.0.113.9\nloc=US\ncolo=LAX\n"
        let parsed = NetworkSourceParser.parseCloudflareTrace(text)
        XCTAssertEqual(parsed?.ip, "203.0.113.9")
        XCTAssertEqual(parsed?.location, "US")
        XCTAssertEqual(parsed?.colo, "LAX")
    }

    // MARK: - 类型判定与纯净度

    func testDatacenterScoreDeductions() {
        var geo = IPGeoInfo()
        geo.isp = "Contabo GmbH"
        geo.asn = "AS51167"
        geo.companyType = "hosting"
        var ipapi = IPSourceReport(source: "ip-api.com", ok: true)
        ipapi.isDatacenter = true
        var pc = IPSourceReport(source: "proxycheck.io", ok: true)
        pc.isDatacenter = true
        pc.risk = 33
        var scam = IPSourceReport(source: "Scamalytics", ok: true)
        scam.fraudScore = 0

        let report = NetworkEnvironmentClassifier.build(ip: "1.2.3.4", viaProxy: false, proxyPort: nil,
                                                        geo: geo, reports: [ipapi, pc, scam])
        XCTAssertEqual(report.kind, .datacenter)
        XCTAssertEqual(report.purityScore, 65) // 100 - 25(机房) - 10(risk 33*0.3=9.9→10)
        XCTAssertEqual(report.grade, .fair)
        XCTAssertEqual(report.factors.map(\.reason), ["datacenter", "risk"])
    }

    func testResidentialIPStaysCleanAndUnknownHostingHeuristics() {
        var geo = IPGeoInfo()
        geo.isp = "Comcast Cable Broadband"
        geo.asn = "AS7922"
        var ipapi = IPSourceReport(source: "ip-api.com", ok: true)
        ipapi.isDatacenter = false
        let clean = NetworkEnvironmentClassifier.build(ip: "2.2.2.2", viaProxy: true, proxyPort: 17890,
                                                       geo: geo, reports: [ipapi], now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(clean.kind, .residential)
        XCTAssertEqual(clean.purityScore, 100)
        XCTAssertEqual(clean.grade, .excellent)
        XCTAssertTrue(clean.factors.isEmpty)

        var hostingGeo = IPGeoInfo()
        hostingGeo.asn = "AS24940 Hetzner Online GmbH"
        hostingGeo.org = "Hetzner Online GmbH"
        let heuristics = NetworkEnvironmentClassifier.build(ip: "3.3.3.3", viaProxy: false, proxyPort: nil,
                                                            geo: hostingGeo, reports: [])
        XCTAssertEqual(heuristics.kind, .datacenter)
        XCTAssertTrue(heuristics.isDatacenter)
        XCTAssertEqual(heuristics.purityScore, 75)
    }

    func testTorAndVPNScoring() {
        var vpn = IPSourceReport(source: "proxycheck.io", ok: true)
        vpn.isVPN = true
        vpn.risk = 50
        var scam = IPSourceReport(source: "Scamalytics", ok: true)
        scam.fraudScore = 40
        let vpnReport = NetworkEnvironmentClassifier.build(ip: "4.4.4.4", viaProxy: false, proxyPort: nil,
                                                            geo: IPGeoInfo(), reports: [vpn, scam])
        // 100 - 20(vpn) - 15(risk 50*0.3) - 18(fraud 40*0.45) = 47
        XCTAssertEqual(vpnReport.purityScore, 47)
        XCTAssertEqual(vpnReport.grade, .poor)

        var tor = IPSourceReport(source: "ipapi.is", ok: true)
        tor.isTor = true
        let torReport = NetworkEnvironmentClassifier.build(ip: "5.5.5.5", viaProxy: false, proxyPort: nil,
                                                            geo: IPGeoInfo(), reports: [tor])
        XCTAssertEqual(torReport.purityScore, 55)
        XCTAssertTrue(torReport.factors.contains(where: { $0.reason == "tor" }))
    }
}

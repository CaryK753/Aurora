//  NetworkEnvironmentTab.swift
//  Aurora — 网络 › 检测：出口 IP 归属、类型标签、纯净度评分与主流服务连通性

import NetworkProxyKit
import SwiftUI

struct NetworkEnvironmentTab: View {
    @ObservedObject var system: SystemProxyService
    @ObservedObject var service: NetworkEnvironmentService

    @State private var useProxy = true
    @State private var showBreakdown = false
    @State private var showKeys = false
    @AppStorage("network.ipapiisKey") private var ipapiisKey = ""
    @AppStorage("network.proxycheckKey") private var proxycheckKey = ""

    private var proxyPort: Int? {
        useProxy && system.isRunning ? system.profile.settings.localPort : nil
    }
    private var viaProxy: Bool { proxyPort != nil }

    var body: some View {
        VStack(spacing: 12) {
            controlCard
            if let report = service.report {
                identityCard(report)
                sourcesCard(report)
            } else if service.isChecking {
                GlassCard(padding: 14) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(T("正在检测出口 IP 与纯净度…"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            servicesCard
            footer
        }
        .onAppear {
            useProxy = system.isRunning
        }
        .task { await autoRunIfNeeded() }
    }

    @MainActor
    private func autoRunIfNeeded() async {
        guard !service.isBusy else { return }
        let port = proxyPort
        let pathChanged = service.report.map { $0.viaProxy != viaProxy || (viaProxy && $0.proxyPort != port) } ?? true
        if service.report == nil || pathChanged {
            await service.check(proxyPort: port, viaProxy: viaProxy, force: false)
        }
        if service.connectivity.isEmpty || !service.connectivityMatches(proxyPort: port) {
            await service.testServices(proxyPort: port)
        }
    }

    // MARK: - 控制卡

    private var controlCard: some View {
        GlassCard(padding: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    SectionLabel(text: T("网络环境检测"), symbol: "checkmark.shield")
                    Spacer()
                    if let date = service.lastUpdated {
                        Text(Fmt.relative(date)).font(.system(size: 9)).foregroundStyle(.tertiary)
                    }
                }
                if system.isRunning {
                    NetworkChoiceControl(selection: $useProxy, options: [(true, "经代理"), (false, "直连")])
                    Text(useProxy
                         ? TF("通过本机代理 127.0.0.1:%d 检测节点出口 IP", system.profile.settings.localPort)
                         : T("绕过代理，按直连路径检测"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                } else {
                    Text(T("代理未运行，将按直连路径检测。应用系统代理后可检测节点出口 IP。"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    NetworkPrimaryButton(title: service.isBusy ? T("正在检测…") : T("开始检测"),
                                         busy: service.isBusy,
                                         busyTitle: T("正在检测…")) {
                        Task { await service.runAll(proxyPort: proxyPort, viaProxy: viaProxy, force: true) }
                    }
                    .disabled(service.isBusy)
                    Spacer(minLength: 4)
                    if let error = service.error {
                        Text(error)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
    }

    // MARK: - 出口 IP 卡片

    private func identityCard(_ report: NetworkEnvironmentReport) -> some View {
        GlassCard(padding: 13) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(flagEmoji(report.geo.countryCode))
                                .font(.system(size: 18))
                            Text(report.ip)
                                .font(.system(size: 18, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        Text(locationText(report.geo))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !report.geo.isp.isEmpty {
                            Text(report.geo.isp)
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("\(report.purityScore)")
                                .font(.system(size: 24, weight: .semibold, design: .rounded))
                                .foregroundStyle(gradeColor(report.grade))
                                .monospacedDigit()
                            Text(T("分"))
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        Text(T("纯净度") + " · " + gradeText(report.grade))
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(gradeColor(report.grade))
                    }
                }

                MeterBar(value: Double(report.purityScore) / 100, height: 5,
                         gradient: LinearGradient(colors: [gradeColor(report.grade).opacity(0.55), gradeColor(report.grade)],
                                                  startPoint: .leading, endPoint: .trailing))

                // 类型标签
                HStack(spacing: 5) {
                    NetworkChip(text: kindText(report.kind), tint: kindColor(report.kind), maxWidth: 120)
                    if report.isDatacenter { NetworkChip(text: "IDC", tint: AuroraTheme.warn, maxWidth: 50) }
                    if report.isProxy { NetworkChip(text: T("代理"), tint: AuroraTheme.warn, maxWidth: 50) }
                    if report.isVPN { NetworkChip(text: "VPN", tint: AuroraTheme.warn, maxWidth: 50) }
                    if report.isTor { NetworkChip(text: "Tor", tint: AuroraTheme.danger, maxWidth: 50) }
                    if report.isMobile { NetworkChip(text: T("移动"), tint: AuroraTheme.accent, maxWidth: 50) }
                    Spacer(minLength: 0)
                    NetworkChip(text: report.viaProxy ? T("经代理") : T("直连"), tint: .secondary, maxWidth: 60)
                }

                if !report.kindDetail.isEmpty {
                    Text(T("类型依据") + " · " + report.kindDetail)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }

                // 归属明细
                VStack(alignment: .leading, spacing: 3) {
                    if !report.geo.asn.isEmpty || !report.geo.asname.isEmpty {
                        detailLine(T("ASN"), [report.geo.asn, report.geo.asname].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    if !report.geo.org.isEmpty { detailLine(T("组织"), report.geo.org) }
                    if !report.geo.timezone.isEmpty { detailLine(T("时区"), report.geo.timezone) }
                    if !report.geo.reverse.isEmpty { detailLine("rDNS", report.geo.reverse) }
                    if let fraud = report.fraudScore { detailLine(T("欺诈分"), "\(fraud)/100") }
                    if let risk = report.riskScore { detailLine(T("风险分"), "\(risk)/100") }
                    if let abuse = report.abuseScorePercent, abuse > 0 {
                        detailLine(T("滥用分"), String(format: "%.2f%%", abuse))
                    }
                }

                DisclosureGroup(isExpanded: $showBreakdown) {
                    VStack(alignment: .leading, spacing: 5) {
                        if report.factors.isEmpty {
                            Text(T("未发现扣分项（或可用数据源未返回风险信号）"))
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        } else {
                            ForEach(Array(report.factors.enumerated()), id: \.offset) { _, factor in
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(factorColor(factor.reason))
                                        .frame(width: 4.5, height: 4.5)
                                    Text(factorText(factor))
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 4)
                                    Text("\(factor.delta)")
                                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(AuroraTheme.danger)
                                        .monospacedDigit()
                                }
                            }
                        }
                        Text(T("纯净度为 Aurora 综合评分：从 100 起按机房属性、代理/VPN/Tor、滥用分、风险分、欺诈分与黑名单逐项扣分。"))
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 5)
                } label: {
                    Text(T("评分构成"))
                        .font(.system(size: 10))
                }
            }
        }
    }

    private func detailLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 数据来源

    private func sourcesCard(_ report: NetworkEnvironmentReport) -> some View {
        GlassCard(padding: 13) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    SectionLabel(text: T("数据来源"), symbol: "cylinder.split.1x2")
                    Spacer()
                    let okCount = report.reports.filter(\.ok).count
                    Text("\(okCount)/\(report.reports.count)")
                        .font(.system(size: 8.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
                ForEach(report.reports) { item in
                    sourceRow(item)
                }
                DisclosureGroup(isExpanded: $showKeys) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(T("可选：填写免费 API Key 可解锁完整检测字段与更高每日额度；留空则使用免 Key 公开接口。"))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        keyField("ipapi.is API Key", text: $ipapiisKey)
                        keyField("proxycheck.io API Key", text: $proxycheckKey)
                    }
                    .padding(.top, 4)
                } label: {
                    Text(T("数据源与 API Key"))
                        .font(.system(size: 10))
                }
            }
        }
    }

    private func sourceRow(_ item: IPSourceReport) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(item.ok ? AuroraTheme.ok : Color.secondary.opacity(0.4))
                .frame(width: 5, height: 5)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.source)
                        .font(.system(size: 10, weight: .medium))
                    if item.ok {
                        if item.isDatacenter { sourceTag(T("机房"), AuroraTheme.warn) }
                        if item.isProxy { sourceTag(T("代理"), AuroraTheme.warn) }
                        if item.isVPN { sourceTag(T("VPN"), AuroraTheme.warn) }
                        if item.isTor { sourceTag(T("Tor"), AuroraTheme.danger) }
                        if item.isMobile { sourceTag(T("移动"), AuroraTheme.accent) }
                        if let fraud = item.fraudScore {
                            Text(TF("欺诈分 %d", fraud))
                                .font(.system(size: 8.5, weight: .medium, design: .rounded))
                                .foregroundStyle(fraud >= 50 ? AuroraTheme.danger : .secondary)
                                .monospacedDigit()
                        }
                        if let risk = item.risk {
                            Text(TF("风险 %d", risk))
                                .font(.system(size: 8.5, weight: .medium, design: .rounded))
                                .foregroundStyle(risk >= 60 ? AuroraTheme.danger : .secondary)
                                .monospacedDigit()
                        }
                        if let abuse = item.abuseScore, abuse > 0.0001 {
                            Text(String(format: T("滥用 %.2f%%"), abuse * 100))
                                .font(.system(size: 8.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                if let note = item.note, !note.isEmpty {
                    Text(T(note))
                        .font(.system(size: 8.5))
                        .foregroundStyle(item.ok ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.secondary))
                        .lineLimit(2)
                }
                if !item.details.isEmpty {
                    Text(item.details.joined(separator: " · "))
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func sourceTag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 7.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private func keyField(_ placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Text(placeholder)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .frame(width: 128, alignment: .leading)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 9.5, design: .monospaced))
        }
    }

    // MARK: - 服务连通性

    private var servicesCard: some View {
        GlassCard(padding: 13) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    SectionLabel(text: T("主流服务连通性"), symbol: "antenna.radiowaves.left.and.right")
                    Spacer()
                    if service.isTestingServices {
                        ProgressView().controlSize(.mini)
                    } else if !service.connectivity.isEmpty {
                        let ok = service.connectivity.filter { $0.state == .ok }.count
                        Text(TF("可用 %d/%d", ok, service.connectivity.count))
                            .font(.system(size: 9, weight: .medium, design: .rounded))
                            .foregroundStyle(ok == service.connectivity.count ? AuroraTheme.ok : .secondary)
                            .monospacedDigit()
                    }
                    NetworkQuietButton(title: service.isTestingServices ? T("测试中…") : T("重新测试")) {
                        Task { await service.testServices(proxyPort: proxyPort) }
                    }
                    .disabled(service.isBusy)
                }

                if service.connectivity.isEmpty {
                    Text(T("开始检测后，会通过当前路径逐个访问 OpenAI、Anthropic、Google、GitHub、Netflix、Telegram 以及国内常用服务。"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(ConnectivityGroup.allCases, id: \.self) { group in
                        let items = service.connectivity.filter { $0.group == group }
                        if !items.isEmpty {
                            Text(group == .overseas ? T("海外常用") : T("国内服务"))
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 4) {
                                ForEach(items) { item in
                                    serviceRow(item)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func serviceRow(_ item: NetworkConnectivityResult) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(stateColor(item.state))
                .frame(width: 5.5, height: 5.5)
            Text(item.name)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 2)
            if let latency = item.latencyMs, item.state == .ok {
                Text("\(latency) ms")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(latency < 400 ? AuroraTheme.ok : .secondary)
                    .monospacedDigit()
            }
            Text(stateText(item))
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(item.state == .ok ? AuroraTheme.ok : stateColor(item.state))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.035)))
        .help([item.url, item.statusCode.map { "HTTP \($0)" }, item.note].compactMap { $0 }.joined(separator: " · "))
    }

    private func stateText(_ item: NetworkConnectivityResult) -> String {
        switch item.state {
        case .pending: return T("测试中…")
        case .ok: return T("可用")
        case .restricted: return T("受限")
        case .failed: return T("不可用")
        }
    }

    private func stateColor(_ state: NetworkConnectivityResult.State) -> Color {
        switch state {
        case .pending: return Color.secondary.opacity(0.4)
        case .ok: return AuroraTheme.ok
        case .restricted: return AuroraTheme.warn
        case .failed: return AuroraTheme.danger
        }
    }

    // MARK: - 文案与配色

    private func flagEmoji(_ code: String) -> String {
        let upper = code.uppercased()
        guard upper.count == 2 else { return "🌐" }
        let base: UInt32 = 0x1F1E6
        var scalars = String.UnicodeScalarView()
        for scalar in upper.unicodeScalars {
            guard let value = UnicodeScalar(base + scalar.value - 65) else { return "🌐" }
            scalars.append(value)
        }
        return String(scalars)
    }

    private func locationText(_ geo: IPGeoInfo) -> String {
        var parts: [String] = []
        if !geo.country.isEmpty { parts.append(geo.country) }
        if !geo.region.isEmpty, geo.region != geo.country { parts.append(geo.region) }
        if !geo.city.isEmpty { parts.append(geo.city) }
        return parts.isEmpty ? T("归属地未知") : parts.joined(separator: " · ")
    }

    private func kindText(_ kind: IPAddressKind) -> String {
        switch kind {
        case .datacenter: return T("机房 / 数据中心")
        case .residential: return T("住宅宽带")
        case .business: return T("商业 / 企业")
        case .mobile: return T("移动网络")
        case .education: return T("教育网络")
        case .government: return T("政府机构")
        case .proxy: return T("代理 / VPN 出口")
        case .unknown: return T("未分类")
        }
    }

    private func kindColor(_ kind: IPAddressKind) -> Color {
        switch kind {
        case .datacenter: return AuroraTheme.warn
        case .residential: return AuroraTheme.ok
        case .business: return AuroraTheme.accent
        case .mobile, .education, .government: return AuroraTheme.accent
        case .proxy: return AuroraTheme.warn
        case .unknown: return .secondary
        }
    }

    private func gradeText(_ grade: PurityGrade) -> String {
        switch grade {
        case .excellent: return T("优秀")
        case .good: return T("良好")
        case .fair: return T("一般")
        case .poor: return T("较差")
        case .bad: return T("差")
        }
    }

    private func gradeColor(_ grade: PurityGrade) -> Color {
        switch grade {
        case .excellent, .good: return AuroraTheme.ok
        case .fair: return AuroraTheme.warn
        case .poor, .bad: return AuroraTheme.danger
        }
    }

    private func factorText(_ factor: PurityFactor) -> String {
        let label: String
        switch factor.reason {
        case "datacenter": label = T("机房 / 数据中心 IP")
        case "proxy": label = T("命中代理特征")
        case "vpn": label = T("命中 VPN 特征")
        case "tor": label = T("Tor 出口节点")
        case "abuse": label = T("滥用分偏高")
        case "risk": label = T("proxycheck 风险分")
        case "fraud": label = T("Scamalytics 欺诈分")
        case "blacklist": label = T("外部黑名单命中")
        default: label = factor.reason
        }
        if let detail = factor.detail, !detail.isEmpty { return "\(label)（\(detail)）" }
        return label
    }

    private func factorColor(_ reason: String) -> Color {
        switch reason {
        case "tor", "blacklist": return AuroraTheme.danger
        case "proxy", "vpn", "abuse", "risk", "fraud": return AuroraTheme.warn
        default: return AuroraTheme.accent
        }
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: "info.circle")
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
            Text(T("IP 数据来自 ip-api.com、ipwho.is、ipapi.is、proxycheck.io、Scamalytics 等公开数据源，按可用性降级。纯净度是 Aurora 的综合评分，不是厂商官方评级；不同数据库口径可能不一致，已逐项列在「数据来源」里。"))
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 4)
    }
}

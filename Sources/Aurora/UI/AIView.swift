//  AIView.swift
//  Aurora — AI用量：官方配额（CLI/凭据）+ 去重后的本地 token 统计 + 多账号

import SwiftUI

struct AIView: View {
    @ObservedObject var service: AIUsageService
    @ObservedObject var state: AppState

    @State private var accountSelection: [String: String] = [:]
    @State private var expandedSources = false
    @State private var newAccountProvider = "codex"
    @State private var newAccountLabel = ""
    @State private var newAccountPath = ""
    @State private var accountError: String?

    init(state: AppState) {
        self.state = state
        self.service = state.ai
    }

    var body: some View {
        VStack(spacing: 12) {
            summaryCard
            ForEach(service.withData) { provider in
                providerCard(provider)
            }
            if !service.detectedOnly.isEmpty {
                detectedCard
            }
            dataSourceCard
            footer
        }
    }

    // MARK: - 汇总

    private var summaryCard: some View {
        GlassCard(padding: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SectionLabel(text: T("近 7 天用量"), symbol: "sparkles")
                    Spacer(minLength: 0)
                    Button {
                        service.scan(forceQuota: true)
                        state.showToast(T("正在刷新用量与配额"), symbol: "arrow.clockwise")
                    } label: {
                        HStack(spacing: 4) {
                            if service.isScanning || service.quotaRefreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise").font(.system(size: 8, weight: .bold))
                            }
                            Text(service.quotaRefreshing ? T("查询配额…") : T("刷新"))
                                .font(.system(size: 9, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .disabled(service.isScanning || service.quotaRefreshing)
                }

                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(Fmt.tokens(service.weekTotal))
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(T("tokens"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    if service.costTotal > 0 {
                        Text(TF("API 等价 %@", costText(service.costTotal)))
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    metric(T("今日"), Fmt.tokens(service.todayTotal))
                    metric(T("30 天"), Fmt.tokens(service.monthTotal))
                    metric(T("有配额账号"), "\(service.quotaAccountCount)")
                    metric(T("账号"), "\(service.accountCount)")
                }

                if service.withData.isEmpty {
                    Text(T("没有读到本地用量或官方配额。先跑一次任意 harness，或展开底部「账号与数据源」检查 CLI / 凭据。"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    let mix = service.weekBreakdown
                    tokenMix(mix)
                    if mix.total > 0 {
                        Text(TF("其中缓存读取 %@，已单独计量、按缓存价估算", Fmt.tokens(mix.cacheRead)))
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func costText(_ value: Double) -> String {
        if value >= 100 { return String(format: "$%.0f", value) }
        if value >= 1 { return String(format: "$%.2f", value) }
        return String(format: "$%.3f", value)
    }

    // MARK: - Token 拆分条

    private func tokenMix(_ breakdown: AITokenBreakdown) -> some View {
        let segments: [(String, Int, Color)] = [
            (T("新输入"), breakdown.input, AuroraTheme.accent),
            (T("输出"), breakdown.output, AuroraTheme.ok),
            (T("缓存写"), breakdown.cacheWrite, AuroraTheme.warn),
            (T("缓存读"), breakdown.cacheRead, Color(red: 0.65, green: 0.55, blue: 0.95))
        ].filter { $0.1 > 0 }
        let total = max(segments.reduce(0) { $0 + $1.1 }, 1)
        return VStack(alignment: .leading, spacing: 5) {
            GeometryReader { proxy in
                let spacing: CGFloat = 1.5
                let available = max(proxy.size.width - spacing * CGFloat(max(segments.count - 1, 0)), 1)
                HStack(spacing: spacing) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(segment.2)
                            .frame(width: max(2, available * CGFloat(segment.1) / CGFloat(total)))
                    }
                }
            }
            .frame(height: 5)

            HStack(spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    HStack(spacing: 3) {
                        Circle().fill(segment.2).frame(width: 4.5, height: 4.5)
                        Text("\(segment.0) \(Fmt.tokens(segment.1))")
                            .font(.system(size: 8))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 提供商卡片

    private func selectedAccount(for provider: AIProviderUsage) -> AIAccountUsage? {
        if let id = accountSelection[provider.id], let match = provider.accounts.first(where: { $0.id == id }) {
            return match
        }
        return provider.accounts.first
    }

    private func providerCard(_ provider: AIProviderUsage) -> some View {
        GlassCard(padding: 13) {
            VStack(alignment: .leading, spacing: 9) {
                if let account = selectedAccount(for: provider) {
                    providerHeader(provider, account: account)
                    if provider.accounts.count > 1 {
                        accountChips(provider)
                    }
                    Divider().opacity(0.35)
                    accountBody(provider: provider, account: account)
                }
            }
        }
    }

    private func providerHeader(_ provider: AIProviderUsage, account: AIAccountUsage) -> some View {
        HStack(spacing: 9) {
            appIcon(provider)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text(provider.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if let plan = account.planLabel, !plan.isEmpty {
                        Text(plan)
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(AuroraTheme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(AuroraTheme.accent.opacity(0.14)))
                            .lineLimit(1)
                    }
                    if provider.accounts.count > 1 {
                        Text(TF("%d 个账号", provider.accounts.count))
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                            .lineLimit(1)
                    }
                }
                Text(accountSubtitle(provider, account))
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 1) {
                Text(Fmt.tokens(account.week.total))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(AuroraTheme.accent)
                    .monospacedDigit()
                if let cost = account.costWeek {
                    Text(costText(cost))
                        .font(.system(size: 8.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
        }
    }

    private func accountSubtitle(_ provider: AIProviderUsage, _ account: AIAccountUsage) -> String {
        var parts: [String] = []
        if provider.accounts.count > 1 || account.email != nil {
            parts.append(account.displayName)
        }
        if let org = account.organization, !org.isEmpty, org != account.displayName { parts.append(org) }
        if !account.quotaWindows.isEmpty, let source = account.quotaSource {
            if let updated = account.quotaUpdatedAt {
                parts.append("\(source) · \(Fmt.relative(updated))")
            } else {
                parts.append(source)
            }
        } else if let note = account.quotaError {
            parts.append(note)
        } else if let source = account.localSourceNote {
            parts.append(source)
        }
        if let last = account.lastActive {
            parts.append(TF("最近活动 %@", Fmt.relative(last)))
        }
        if parts.isEmpty {
            parts.append(provider.installed ? T("已安装") : T("未检测到"))
        }
        return parts.joined(separator: " · ")
    }

    private func accountChips(_ provider: AIProviderUsage) -> some View {
        let selectedID = selectedAccount(for: provider)?.id
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(provider.accounts) { account in
                    let active = account.id == selectedID
                    Button {
                        accountSelection[provider.id] = account.id
                    } label: {
                        HStack(spacing: 4) {
                            Text(account.displayName)
                                .font(.system(size: 9, weight: active ? .semibold : .regular))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 150, alignment: .leading)
                            if let window = account.quotaWindows.first {
                                Text(Fmt.percent(window.usedPercent / 100))
                                    .font(.system(size: 8, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .opacity(0.85)
                            }
                        }
                        .foregroundStyle(active ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.secondary))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background {
                            Capsule().fill(active
                                ? AnyShapeStyle(AuroraTheme.accentGradient)
                                : AnyShapeStyle(Color.primary.opacity(0.05)))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.vertical, 1)
        }
    }

    // MARK: - 单个账号内容

    @ViewBuilder
    private func accountBody(provider: AIProviderUsage, account: AIAccountUsage) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if !account.quotaWindows.isEmpty {
                VStack(spacing: 6) {
                    ForEach(account.quotaWindows) { window in
                        quotaRow(window)
                    }
                }
                if let credits = account.creditsText, !credits.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "creditcard").font(.system(size: 8))
                        Text(credits).font(.system(size: 8.5))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.tertiary)
                }
                if account.quotaOrigin == .localSnapshot {
                    Text(T("以上为本地日志里的最近一次配额快照，安装并登录 Codex CLI 后可获取实时配额。"))
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = account.quotaError, !error.isEmpty {
                    Text(error)
                        .font(.system(size: 8.5))
                        .foregroundStyle(.orange.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let used = account.quotaUsed, let total = account.quotaTotal, total > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(T("会话用量")).font(.system(size: 8.5)).foregroundStyle(.tertiary)
                        Spacer()
                        Text("\(Fmt.tokens(used)) / \(Fmt.tokens(total))")
                            .font(.system(size: 8.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    MeterBar(value: min(Double(used) / Double(total), 1), height: 5)
                }
            } else if let error = account.quotaError, !error.isEmpty {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "info.circle").font(.system(size: 8.5))
                    Text(error).font(.system(size: 8.5)).lineLimit(2)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.tertiary)
            }

            if provider.id == "claude" || provider.id == "codex" {
                if let block = account.activeBlock {
                    blockRow(block)
                }
            }

            HStack(spacing: 8) {
                metric(T("今日"), Fmt.tokens(account.today.total))
                metric(T("7 天"), Fmt.tokens(account.week.total))
                metric(T("30 天"), Fmt.tokens(account.month.total))
                metric(T("会话"), "\(account.sessions)")
            }

            if account.week.total > 0 {
                tokenMix(account.week)
                dailyBars(account.daily)
            }

            if !account.models.isEmpty {
                modelRows(account.models)
            }

            if !account.unpricedModels.isEmpty {
                Text(TF("未定价模型：%@（只计 token，不计入费用估算）", account.unpricedModels.prefix(3).joined(separator: "、")))
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }

            if let note = account.note, !note.isEmpty {
                Text(note)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func quotaRow(_ window: AIQuotaWindow) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                Text(window.label)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.secondary)
                if let pace = window.pace() {
                    paceChip(pace)
                }
                Spacer(minLength: 0)
                if let reset = window.resetsAt {
                    Text(resetLabel(reset))
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                }
                Text(Fmt.percent(window.usedPercent / 100))
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(window.usedPercent > 85 ? AuroraTheme.danger : .primary.opacity(0.8))
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
            }
            MeterBar(
                value: window.usedPercent / 100,
                height: 5,
                gradient: window.usedPercent > 85
                    ? LinearGradient(colors: [AuroraTheme.warn, AuroraTheme.danger], startPoint: .leading, endPoint: .trailing)
                    : nil
            )
        }
    }

    private func paceChip(_ pace: AIPace) -> some View {
        let text: String
        let color: Color
        switch pace.state {
        case .ahead:
            text = TF("偏快 %.0f%%", pace.deltaPercent)
            color = AuroraTheme.warn
        case .reserve:
            text = TF("宽裕 %.0f%%", -pace.deltaPercent)
            color = AuroraTheme.ok
        case .onTrack:
            text = T("节奏正常")
            color = .secondary
        }
        return Text(text)
            .font(.system(size: 7.5, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.12)))
            .lineLimit(1)
    }

    private func resetLabel(_ date: Date) -> String {
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0 else { return T("即将重置") }
        if seconds < 3600 { return TF("%d 分钟后重置", max(1, Int(seconds / 60))) }
        if seconds < 86400 { return TF("%d 小时后重置", max(1, Int(seconds / 3600))) }
        return TF("%d 天后重置", max(1, Int(seconds / 86400)))
    }

    private func blockRow(_ block: AIBlockUsage) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 8.5))
                .foregroundStyle(AuroraTheme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(T("当前 5 小时计费块（本地日志）"))
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(blockDetail(block))
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Fmt.tokens(block.breakdown.total))
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.85))
                    .monospacedDigit()
                if let cost = block.cost {
                    Text(costText(cost))
                        .font(.system(size: 8, design: .rounded))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AuroraTheme.accent.opacity(0.07)))
    }

    private func blockDetail(_ block: AIBlockUsage) -> String {
        let remaining = max(0, block.end.timeIntervalSinceNow)
        var parts: [String] = []
        if remaining < 3600 {
            parts.append(TF("%d 分钟后结束", max(1, Int(remaining / 60))))
        } else {
            parts.append(TF("%d 小时后结束", max(1, Int(remaining / 3600))))
        }
        if let projected = block.projectedTokens, projected > block.breakdown.total {
            parts.append(TF("按当前速度预计 %@", Fmt.tokens(projected)))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func appIcon(_ provider: AIProviderUsage) -> some View {
        if let icon = provider.icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                }
        } else {
            IconBadge(symbol: provider.symbol, size: 26, style: .tinted)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shortModel(_ raw: String) -> String {
        if raw == "unknown" { return T("未标注模型") }
        var value = raw
        if let slash = value.lastIndex(of: "/") { value = String(value[value.index(after: slash)...]) }
        while let range = value.range(of: "-20\\d{6}$", options: .regularExpression) {
            value.removeSubrange(range)
        }
        return value
    }

    private func modelRows(_ models: [AIModelUsage]) -> some View {
        let top = Array(models.prefix(4))
        let peak = max(top.map { $0.breakdown.total }.max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 5) {
            Text(T("模型（近 7 天）"))
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
            ForEach(top) { item in
                VStack(spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(shortModel(item.model))
                            .font(.system(size: 9, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(Fmt.tokens(item.breakdown.total))
                            .font(.system(size: 8.5, design: .rounded))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(item.cost.map(costText) ?? "—")
                            .font(.system(size: 8.5, design: .rounded))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                    MeterBar(value: CGFloat(item.breakdown.total) / CGFloat(peak), height: 2.5)
                }
            }
        }
    }

    private func dailyBars(_ daily: [AIDailyUsage]) -> some View {
        let peak = max(daily.map { $0.breakdown.total }.max() ?? 1, 1)
        return HStack(alignment: .bottom, spacing: 5) {
            ForEach(daily) { day in
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(AuroraTheme.accent.opacity(day.breakdown.total > 0 ? 0.75 : 0.16))
                        .frame(height: max(3, CGFloat(day.breakdown.total) / CGFloat(peak) * 24))
                        .frame(maxWidth: .infinity)
                    Text(dayLabel(day.date))
                        .font(.system(size: 7))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(height: 38, alignment: .bottom)
    }

    private func dayLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EE"
        formatter.locale = Locale(identifier: L10n.effective == "en" ? "en_US" : "zh_CN")
        return formatter.string(from: date)
    }

    // MARK: - 只检测到安装

    private var detectedCard: some View {
        GlassCard(padding: 12) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    SectionLabel(text: T("已安装 · 暂无可用用量"), symbol: "app.dashed")
                    Spacer()
                    Text("\(service.detectedOnly.count)")
                        .font(.system(size: 8.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
                ForEach(service.detectedOnly) { provider in
                    HStack(spacing: 7) {
                        if let icon = provider.icon {
                            Image(nsImage: icon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 15, height: 15)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .opacity(0.85)
                        } else {
                            Image(systemName: provider.symbol)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .frame(width: 15)
                        }
                        Text(provider.name)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(provider.displayNote ?? T("无本地用量"))
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    // MARK: - 账号与数据源

    private var dataSourceCard: some View {
        GlassCard(padding: 12) {
            DisclosureGroup(isExpanded: $expandedSources) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $service.quotaProbesEnabled) {
                        Text(T("通过本机 CLI / 已登录凭据查询官方配额"))
                            .font(.system(size: 10.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    Text(T("Codex 通过 codex app-server 读取；Claude 读取本机 Claude Code 已登录凭据并只请求 Anthropic 官方用量接口。结果只缓存在本机。"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle(isOn: $service.bridgeEnabled) {
                        Text(T("读取 CodexBar CLI 汇总的配额与账号"))
                            .font(.system(size: 10.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    Text(service.bridgePath.map { TF("已检测到 CodexBar：%@", $0) } ?? T("未检测到 codexbar 命令（安装 CodexBar 后可在其设置里安装 CLI）"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .truncationMode(.middle)

                    Divider().opacity(0.4)

                    Text(T("账号与配置目录"))
                        .font(.system(size: 10, weight: .semibold))
                    ForEach(service.allDescriptors) { descriptor in
                        descriptorRow(descriptor)
                    }

                    HStack(spacing: 6) {
                        Picker("", selection: $newAccountProvider) {
                            Text("Codex").tag("codex")
                            Text("Claude Code").tag("claude")
                        }
                        .labelsHidden()
                        .frame(width: 106)
                        TextField(T("名称（可选）"), text: $newAccountLabel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10))
                    }
                    HStack(spacing: 6) {
                        TextField(newAccountProvider == "codex" ? "~/.codex-work" : "~/.claude-work", text: $newAccountPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .onSubmit { addAccount() }
                        NetworkQuietButton(title: T("添加账号"), tint: AuroraTheme.accent) { addAccount() }
                    }
                    if let accountError {
                        Text(accountError)
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                    Text(T("本地日志不含账号标识：多账号用不同配置目录区分（CODEX_HOME / CLAUDE_CONFIG_DIR）。配额按账号分别查询与展示。"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 9))
                    Text(T("账号与数据源")).font(.system(size: 10.5, weight: .medium))
                    Spacer()
                    Text(service.bridgePath != nil ? T("CodexBar CLI 已连接") : T("本机日志 + CLI"))
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func descriptorRow(_ descriptor: AIAccountDescriptor) -> some View {
        let custom = service.customAccounts.first { item in
            item.providerID == descriptor.providerID
                && URL(fileURLWithPath: (item.configDir as NSString).expandingTildeInPath).standardizedFileURL.path == descriptor.dirPath
        }
        return HStack(spacing: 6) {
            Text(descriptor.providerID == "codex" ? "Codex" : "Claude")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(AuroraTheme.accent)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(AuroraTheme.accent.opacity(0.12)))
            Text(descriptor.label)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
            Text(descriptor.dirPath.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if let custom {
                Button {
                    service.removeCustomAccount(custom.id)
                } label: {
                    Image(systemName: "trash").font(.system(size: 9))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(T("移除这个账号"))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.035)))
    }

    private func addAccount() {
        if let error = service.addCustomAccount(providerID: newAccountProvider, label: newAccountLabel, configDir: newAccountPath) {
            accountError = error
        } else {
            accountError = nil
            newAccountLabel = ""
            newAccountPath = ""
            state.showToast(T("已添加账号"), symbol: "person.badge.plus")
        }
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: "lock.shield")
                .font(.system(size: 8.5))
                .foregroundStyle(.tertiary)
            Text(T("配额来自本机 CLI / 已登录凭据；本地日志按消息去重并分档计价，费用为 API 刊例价估算"))
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 4)
    }
}

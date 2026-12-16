//  ProxyChain.swift
//  Aurora — 链式代理：让当前出口节点经过一串前置节点再出站
//
//  mihomo 的代理支持 `dialer-proxy`：建立连接时先连到 dialer-proxy 指向的代理，再由它去连当前节点。
//  这里把前置节点按「入口 → … → 最后一跳」串起来：
//  · 第一个前置节点保持原名，直接出站；
//  · 之后的前置节点生成隐藏副本（改名 + dialer-proxy 指向上一跳）；
//  · 当前选中的出口节点原地补上 `dialer-proxy`，节点名不变，策略组与选择逻辑无需改动。

import Foundation

public struct ProxyChainSettings: Codable, Equatable {
    public var enabled: Bool
    /// 前置代理节点名，按顺序：入口在前，靠近出口的在后。
    public var relays: [String]

    public init(enabled: Bool = false, relays: [String] = []) {
        self.enabled = enabled
        self.relays = relays
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        relays = try container.decodeIfPresent([String].self, forKey: .relays) ?? []
    }
}

public struct ProxyChainPlan {
    /// 出口节点原名（保持不变，只是补上 dialer-proxy）。
    public let exitNode: String
    /// 出口节点要写的 dialer-proxy 值（最后一跳在配置里的代理名）。
    public let exitDialer: String
    /// 需要追加到 proxies 的隐藏中间跳副本。
    public let extraProxies: [[String: Any]]
    /// 给界面展示的完整链路：入口 → … → 出口。
    public let hops: [String]

    public var displayName: String { hops.joined(separator: " → ") }
}

public enum ProxyChainPlanner {
    public static func plan(settings: ProxySettings, subscription: ProxySubscription) throws -> ProxyChainPlan? {
        let chain = settings.proxyChain
        guard chain.enabled else { return nil }
        let relays = chain.relays
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !relays.isEmpty else { throw ProxyFailure("链式代理至少需要一个前置节点") }

        let nodes = subscription.nodes.filter { !$0.isLikelyStatusEntry }
        var dictionaries: [String: [String: Any]] = [:]
        var order: [String] = []
        for node in nodes where dictionaries[node.name] == nil {
            guard let dictionary = try? node.dictionary() else { continue }
            dictionaries[node.name] = dictionary
            order.append(node.name)
        }
        guard Set(relays).count == relays.count else { throw ProxyFailure("链式代理的前置节点不能重复") }
        for relay in relays where dictionaries[relay] == nil {
            throw ProxyFailure("链式代理的前置节点不在当前节点列表里")
        }
        let exit = settings.selectedNode
        guard !exit.isEmpty, dictionaries[exit] != nil else { throw ProxyFailure("请先选择可用的代理节点") }
        guard !relays.contains(exit) else { throw ProxyFailure("前置节点不能和当前出口节点相同") }

        var taken = Set(order)
        var extra: [[String: Any]] = []
        var previous = relays[0]
        var hops: [String] = [relays[0]]

        for (index, relay) in relays.enumerated().dropFirst() {
            var dictionary = dictionaries[relay] ?? [:]
            let name = uniqueName(index: index, relay: relay, taken: &taken)
            dictionary["name"] = name
            dictionary["dialer-proxy"] = previous
            extra.append(dictionary)
            previous = name
            hops.append(relay)
        }
        hops.append(exit)
        return ProxyChainPlan(exitNode: exit, exitDialer: previous, extraProxies: extra, hops: hops)
    }

    /// 界面预检用：不抛错，返回第一条问题（nil 表示可用）。
    public static func issue(settings: ProxySettings, subscription: ProxySubscription) -> String? {
        guard settings.proxyChain.enabled else { return nil }
        do {
            _ = try plan(settings: settings, subscription: subscription)
            return nil
        } catch let failure as ProxyFailure {
            return failure.message
        } catch {
            return "链式代理配置无效"
        }
    }

    private static func uniqueName(index: Int, relay: String, taken: inout Set<String>) -> String {
        let base = "aurora-chain-\(index)-\(relay)"
        var candidate = base
        var suffix = 2
        while taken.contains(candidate) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        taken.insert(candidate)
        return candidate
    }
}

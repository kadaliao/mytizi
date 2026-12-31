import XCTest
import MytiziKit
@testable import MytiziCore

final class YAMLTests: XCTestCase {
    func testScalarsAreAlwaysQuotedSoYAMLCannotReinterpretThem() {
        let yaml = YAML.map([("mode", "no"), ("a", "198.18.0.1/16"), ("n", 7), ("b", true)])
        XCTAssertEqual(yaml.render(), "mode: \"no\"\na: \"198.18.0.1/16\"\nn: 7\nb: true\n")
    }

    func testKeysThatAreNotPlainGetQuoted() {
        let yaml = YAML.map([("+.lan", .strings(["1.1.1.1"])), ("fake-ip-range", "x")])
        XCTAssertEqual(yaml.render(), "\"+.lan\":\n  - \"1.1.1.1\"\nfake-ip-range: \"x\"\n")
    }

    func testNestedMapsAndArraysOfMaps() {
        let yaml = YAML.map([
            ("tun", .map([("enable", true), ("dns-hijack", .strings(["any:53"]))])),
            ("groups", .array([
                .map([("name", "A"), ("use", .strings(["sub"]))]),
                .map([("name", "B"), ("proxies", .strings([]))]),
            ])),
            ("empty", .map([])),
        ])
        XCTAssertEqual(yaml.render(), """
        tun:
          enable: true
          dns-hijack:
            - "any:53"
        groups:
          - name: "A"
            use:
              - "sub"
          - name: "B"
            proxies: []
        empty: {}

        """)
    }

    func testQuotingEscapesControlCharactersAndKeepsChinese() {
        XCTAssertEqual(YAML.quote("a\"b\\c\nd\u{1}"), "\"a\\\"b\\\\c\\nd\\u0001\"")
        XCTAssertEqual(YAML.quote("节点-香港"), "\"节点-香港\"")
    }
}

final class RuleCatalogTests: XCTestCase {
    private let domainPattern = "^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$"

    func testAllDomainsAreWellFormedLowercase() {
        for domain in RuleCatalog.directDomains + RuleCatalog.proxyDomains + RuleCatalog.linkedinDomains {
            XCTAssertNotNil(domain.range(of: domainPattern, options: .regularExpression), "格式不合法：\(domain)")
        }
    }

    func testNoDomainAppearsTwice() {
        let all = RuleCatalog.directDomains + RuleCatalog.proxyDomains + RuleCatalog.linkedinDomains
        let duplicates = Dictionary(grouping: all, by: { $0 }).filter { $1.count > 1 }.keys.sorted()
        XCTAssertEqual(duplicates, [])
    }

    /// 一个域名如果是另一个的子域，后者已经覆盖前者，留着只会让清单越来越难维护。
    func testNoEntryIsRedundantBecauseAParentIsAlreadyListed() {
        for list in [RuleCatalog.directDomains, RuleCatalog.proxyDomains] {
            let set = Set(list)
            for domain in list {
                var parent = domain
                while let dot = parent.firstIndex(of: ".") {
                    parent = String(parent[parent.index(after: dot)...])
                    XCTAssertFalse(set.contains(parent), "\(domain) 已被 \(parent) 覆盖")
                }
            }
        }
    }

    /// 直连与代理互相不能覆盖，否则同一个域名的去向取决于规则先后，难以推理。
    func testDirectAndProxyListsNeverShadowEachOther() {
        let direct = Set(RuleCatalog.directDomains)
        for domain in RuleCatalog.proxyDomains + RuleCatalog.linkedinDomains {
            var candidate = domain
            while true {
                XCTAssertFalse(direct.contains(candidate), "\(domain) 与直连清单中的 \(candidate) 冲突")
                guard let dot = candidate.firstIndex(of: ".") else { break }
                candidate = String(candidate[candidate.index(after: dot)...])
            }
        }
    }

    /// 此前同类工具踩坑记录里的关键域名必须在内置清单里。
    func testTailscaleDomainsNeverGetFakeIP() {
        // Tailscale 把 socket 绑在物理网卡上，fake-ip 会被发到网关黑洞；这些域名必须返回真实地址。
        for domain in ["+.tailscale.com", "+.tailscale.io", "+.ts.net"] {
            XCTAssertTrue(RuleCatalog.fakeIPFilter.contains(domain), domain)
        }
        XCTAssertEqual(RuleCatalog.tunRouteExclude, ["100.64.0.0/10"])
        XCTAssertTrue(RuleCatalog.privateIPv4.contains("100.64.0.0/10"), "路由层排除之外，规则里也保持直连（mixed-port 入口用）")
    }

    func testKnownProblemDomainsArePinned() {
        let direct = Set(RuleCatalog.directDomains)
        for domain in ["qpic.cn", "qlogo.cn", "weixin.com", "feishu.cn", "feishucdn.com", "byteimg.com", "larksuite.com", "hdslb.com", "alicdn.com"] {
            XCTAssertTrue(direct.contains(domain), "缺少直连域名 \(domain)")
        }
        let proxy = Set(RuleCatalog.proxyDomains)
        for domain in [
            "googlevideo.com", "googleusercontent.com", "ytimg.com", "twimg.com",
            "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
            "clau.de", "claudemcpclient.com", "claudemcpcontent.com", "claude.app", "anthropic.auth0.com",
        ] {
            XCTAssertTrue(proxy.contains(domain), "缺少代理域名 \(domain)")
        }
    }
}

final class ConfigBuilderTests: XCTestCase {
    private func options(_ configure: (inout ConfigOptions) -> Void = { _ in }) -> ConfigOptions {
        var options = ConfigOptions(controllerPort: 19097, controllerSecret: "s3cret")
        configure(&options)
        return options
    }

    func testRuleLadderOrder() {
        let rules = ConfigBuilder.rules(options {
            $0.customRules = ["DOMAIN-SUFFIX,example.com,PROXY"]
            $0.directHosts = ["sub.example.org"]
        })
        func index(_ prefix: String) -> Int {
            guard let i = rules.firstIndex(where: { $0.hasPrefix(prefix) }) else {
                XCTFail("缺少规则 \(prefix)"); return -1
            }
            return i
        }
        XCTAssertEqual(rules.first, "DOMAIN-SUFFIX,example.com,PROXY", "自定义规则必须最先匹配")
        XCTAssertLessThan(index("DOMAIN,sub.example.org"), index("IP-CIDR,10.0.0.0/8"))
        XCTAssertLessThan(index("IP-CIDR,192.168.0.0/16"), index("DOMAIN-SUFFIX,qpic.cn,DIRECT"))
        XCTAssertLessThan(index("DOMAIN-SUFFIX,qpic.cn,DIRECT"), index("GEOSITE,cn,DIRECT"))
        XCTAssertLessThan(index("DOMAIN-SUFFIX,googlevideo.com,PROXY"), index("GEOSITE,cn,DIRECT"),
                          "海外固定域名要先于 GeoSite，防止数据库把它们误判成国内")
        XCTAssertLessThan(index("DOMAIN-SUFFIX,gov.ua,PROXY"), index("GEOSITE,cn,DIRECT"), "gov.ua 不能落到 GEOIP 兜底")
        XCTAssertLessThan(index("GEOSITE,cn,DIRECT"), index("AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"))
        XCTAssertLessThan(index("AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"), index("GEOSITE,geolocation-!cn"))
        XCTAssertLessThan(index("AND,((NETWORK,UDP),(DST-PORT,8443)),REJECT"), index("GEOSITE,geolocation-!cn"))
        XCTAssertLessThan(index("GEOSITE,geolocation-!cn"), index("GEOIP,CN,DIRECT"))
        XCTAssertEqual(rules.last, "MATCH,PROXY", "兜底必须是代理，且是最后一条")
    }

    /// 节点支持 UDP 时，代理规则会先接住 QUIC；拦截必须排在它前面，QUIC 才会回退 TCP。
    func testQUICIsRejectedBeforeEachPinnedProxyRule() {
        let rules = ConfigBuilder.rules(options())
        let targets = RuleCatalog.proxyDomains.map { ($0, "PROXY") } + RuleCatalog.linkedinDomains.map { ($0, "LINKEDIN") }
        for (domain, group) in targets {
            guard let reject = rules.firstIndex(of: "AND,((NETWORK,UDP),(DST-PORT,443/8443),(DOMAIN-SUFFIX,\(domain))),REJECT"),
                  let proxy = rules.firstIndex(of: "DOMAIN-SUFFIX,\(domain),\(group)")
            else { XCTFail("缺少 \(domain) 的规则"); continue }
            XCTAssertLessThan(reject, proxy, domain)
        }
    }

    /// 节点不支持 UDP 时 mihomo 会跳过 PROXY 规则、最后直连；兜底必须先试节点，再放行校时与 Apple，最后拒绝。
    func testUnmatchedUDPNeverFallsThroughToDirect() {
        XCTAssertEqual(Array(ConfigBuilder.rules(options()).suffix(6)), [
            "GEOIP,CN,DIRECT",
            "NETWORK,UDP,PROXY",
            "AND,((NETWORK,UDP),(DST-PORT,123)),DIRECT",
            "AND,((NETWORK,UDP),(IP-CIDR,17.0.0.0/8)),DIRECT",
            "NETWORK,UDP,REJECT",
            "MATCH,PROXY",
        ])
    }

    /// gstatic 会被自带国内分流的中转节点直连，测不到境外那一段；旧设置里存的默认值要换掉，用户自己填的不动。
    func testLegacyHealthCheckURLIsMigrated() throws {
        func load(_ json: String) throws -> String {
            try SettingsStore.decoder.decode(AppSettings.self, from: Data(json.utf8)).healthCheckURL
        }
        XCTAssertFalse(ConfigBuilder.defaultHealthCheckURL.contains("gstatic"))
        XCTAssertEqual(try load(#"{"healthCheckURL": "https://www.gstatic.com/generate_204"}"#), ConfigBuilder.defaultHealthCheckURL)
        XCTAssertEqual(try load("{}"), ConfigBuilder.defaultHealthCheckURL)
        XCTAssertEqual(try load(#"{"healthCheckURL": "https://example.com/204"}"#), "https://example.com/204")
    }

    func testClaudeUDPIsRejectedRightAfterItsProxyRule() {
        let rules = ConfigBuilder.rules(options())
        XCTAssertFalse(RuleCatalog.claudeDomains.isEmpty)
        XCTAssertFalse(RuleCatalog.claudeDomains.contains("openai.com"))
        for domain in RuleCatalog.claudeDomains {
            guard let proxy = rules.firstIndex(of: "DOMAIN-SUFFIX,\(domain),PROXY"),
                  let reject = rules.firstIndex(of: "AND,((NETWORK,UDP),(DOMAIN-SUFFIX,\(domain))),REJECT")
            else { XCTFail("缺少 \(domain) 的规则"); continue }
            XCTAssertLessThan(proxy, reject, "节点支持 UDP 时应先走代理")
            XCTAssertLessThan(reject, rules.firstIndex(of: "GEOSITE,cn,DIRECT")!, "UDP 拒绝要排在任何可能直连的兜底之前")
        }
    }

    func testEveryRuleTargetsAKnownPolicy() {
        for rule in ConfigBuilder.rules(options()) {
            let parts = rule.split(separator: ",").map(String.init)
            XCTAssertTrue(
                parts.contains { ["DIRECT", "PROXY", "REJECT", ConfigBuilder.linkedinGroup].contains($0) } || rule.hasPrefix("AND,"),
                "规则没有已知目标：\(rule)")
        }
    }

    /// LinkedIn 按来源 IP 把"大陆"访客 302 到 linkedin.cn。它的域名要先于 GeoSite 交给 LINKEDIN 组，
    /// 国内站 linkedin.cn 不能被拉进来。
    func testLinkedInGoesToItsOwnGroupBeforeGeoSite() {
        let rules = ConfigBuilder.rules(options())
        let geosite = rules.firstIndex(of: "GEOSITE,cn,DIRECT")!
        for domain in ["linkedin.com", "licdn.com", "lnkd.in"] {
            guard let i = rules.firstIndex(of: "DOMAIN-SUFFIX,\(domain),LINKEDIN") else {
                XCTFail("缺少 \(domain) 的规则"); continue
            }
            XCTAssertLessThan(i, geosite)
        }
        XCTAssertFalse(rules.contains { $0.contains("linkedin.cn") || $0.contains("licdn.cn") })
    }

    /// 全部节点都被 LinkedIn 跳转时，url-test 退回第一个成员；第一个必须是选可用节点的兜底组，
    /// 不能是订阅里的某个节点（可能是"剩余流量"之类的假节点），也不能是空组（mihomo 会塞进 COMPATIBLE＝直连）。
    /// 兜底组也不能是 AUTO/PROXY：启动瞬间被测一次会让 AUTO 缓存 10 秒 COMPATIBLE，全部流量直连；
    /// 兜底组本身用不缓存结果的 fallback，免得 LinkedIn 在启动后的 10 秒里直连。
    func testLinkedInGroupTestsWithLinkedInAndFallsBackToItsOwnGroup() {
        let text = ConfigBuilder.build(options()).render()
        XCTAssertTrue(text.contains("""
          - name: "LINKEDIN-FALLBACK"
            type: "fallback"
            use:
              - "sub"
            url: "https://cp.cloudflare.com/generate_204"
        """), text)
        let group = """
          - name: "LINKEDIN"
            type: "url-test"
            proxies:
              - "LINKEDIN-FALLBACK"
            use:
              - "sub"
            url: "https://www.linkedin.com/"
            expected-status: "200"
        """
        XCTAssertTrue(text.contains(group), text)
        XCTAssertFalse(text.contains("\n    filter:"), "按名字过滤可能得到空组，空组等于直连")
    }

    func testIPv6IsOffEverywhere() {
        let text = ConfigBuilder.build(options()).render()
        XCTAssertTrue(text.contains("\nipv6: false\n"))
        XCTAssertTrue(text.contains("  ipv6: false\n"), "dns.ipv6 必须关闭，否则会返回 AAAA 让应用绕开 TUN")
        XCTAssertFalse(text.contains("inet6-address"), "不创建 IPv6 TUN 地址")
    }

    func testTunDNSAndGeoDefaults() {
        let text = ConfigBuilder.build(options()).render()
        XCTAssertTrue(text.contains("enhanced-mode: \"fake-ip\""))
        for suffix in ["+.apple.com", "+.cdn-apple.com"] {
            XCTAssertTrue(RuleCatalog.fakeIPFilter.contains(suffix), "Apple 域名需要真实 IP：\(suffix)")
        }
        XCTAssertTrue(text.contains("\"any:53\"") && text.contains("\"tcp://any:53\""))
        XCTAssertTrue(text.contains("geo-auto-update: false"), "内置数据库，不允许核心联网更新")
        XCTAssertTrue(text.contains("auto-detect-interface: true"))
        XCTAssertTrue(text.contains("external-controller: \"127.0.0.1:19097\""), "控制器只监听回环")
        XCTAssertTrue(text.contains("allow-lan: false"))
        XCTAssertTrue(text.contains("route-exclude-address:\n    - \"100.64.0.0/10\""), "Tailscale 的地址段在路由层就不进 TUN")
    }

    func testDomesticDNSIsNotRacedWithTheFallback() {
        let text = ConfigBuilder.build(options()).render()
        XCTAssertTrue(text.contains("""

          nameserver:
            - "119.29.29.29"
          fallback:
            - "223.5.5.5"
          fallback-filter:
            geoip: false

        """), "核心对 nameserver 是谁先答用谁，备用只能放在 fallback：\n\(text)")
        for key in ["default-nameserver", "proxy-server-nameserver"] {
            XCTAssertTrue(text.contains("  \(key):\n    - \"119.29.29.29\"\n    - \"223.5.5.5\"\n"), "\(key) 没有 fallback，两个都要")
        }
    }

    func testEgressInterfaceIsPinnedOnlyWhenKnown() {
        let auto = ConfigBuilder.build(options()).render()
        XCTAssertFalse(auto.contains("interface-name"), "没拿到路由表时交给核心自动检测")
        let pinned = ConfigBuilder.build(options { $0.egressInterface = "en0" }).render()
        XCTAssertTrue(pinned.contains("\ninterface-name: \"en0\"\n"), "出站绑定到物理网卡，其他 VPN 抢了默认路由也抢不走")
        XCTAssertTrue(pinned.contains("auto-detect-interface: true"), "自动检测保留为兜底（核心里显式 interface-name 优先）")
        XCTAssertFalse(ConfigBuilder.build(options { $0.egressInterface = "" }).render().contains("interface-name"))
    }

    func testMixedPortIsOptional() {
        XCTAssertFalse(ConfigBuilder.build(options()).render().contains("mixed-port"))
        let text = ConfigBuilder.build(options { $0.mixedPort = 17897 }).render()
        XCTAssertTrue(text.hasPrefix("mixed-port: 17897\n"))
    }

    func testLocalDNSPolicyOnlyUsesRealRouterAddresses() {
        let none = ConfigBuilder.build(options { $0.localDNS = ["198.18.0.2", "127.0.0.1"] }).render()
        XCTAssertFalse(none.contains("nameserver-policy"), "指向 TUN 自身的 DNS 会造成解析回环")
        let some = ConfigBuilder.build(options { $0.localDNS = ["192.168.2.1"] }).render()
        XCTAssertTrue(some.contains("\"+.lan\":\n      - \"192.168.2.1\""))
    }

    func testGroupsReferenceTheProvider() {
        let text = ConfigBuilder.build(options()).render()
        XCTAssertTrue(text.contains("name: \"AUTO\"") && text.contains("type: \"url-test\""))
        XCTAssertTrue(text.contains("name: \"PROXY\"") && text.contains("type: \"select\""))
        XCTAssertTrue(text.contains("proxy-providers:\n  sub:\n    type: \"file\""))
    }

    // MARK: 用真实核心校验（需要先运行 scripts/fetch-core.sh）

    func testGeneratedConfigPassesMihomoValidation() throws {
        let core = try TestSupport.requireCore()
        let home = try TestSupport.makeCoreHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try TestSupport.sampleClashSubscription.write(
            to: home.appendingPathComponent("providers/sub.yaml"), atomically: true, encoding: .utf8)

        let config = ConfigBuilder.build(options {
            $0.mixedPort = 17897
            $0.directHosts = ["sub.example.org"]
            $0.customRules = ["DOMAIN-SUFFIX,example.com,PROXY", "IP-CIDR,203.0.113.0/24,DIRECT,no-resolve"]
            $0.localDNS = ["192.168.2.1"]
            $0.egressInterface = "en0"
        }).render()
        let configURL = home.appendingPathComponent("config.yaml")
        try config.write(to: configURL, atomically: true, encoding: .utf8)

        let result = Shell.run(core.path, ["-t", "-d", home.path, "-f", configURL.path], timeout: 30)
        XCTAssertTrue(result.succeeded, "mihomo -t 失败：\n\(result.combined)")
        XCTAssertTrue(result.combined.contains("test is successful"), result.combined)
    }

    func testProbeConfigPassesMihomoValidation() throws {
        let core = try TestSupport.requireCore()
        let home = try TestSupport.makeCoreHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try TestSupport.sampleClashSubscription.write(
            to: home.appendingPathComponent("providers/sub.yaml"), atomically: true, encoding: .utf8)
        let configURL = home.appendingPathComponent("probe.yaml")
        try ConfigBuilder.buildProbe(controllerPort: 19098, secret: "x").render()
            .write(to: configURL, atomically: true, encoding: .utf8)

        let result = Shell.run(core.path, ["-t", "-d", home.path, "-f", configURL.path], timeout: 30)
        XCTAssertTrue(result.succeeded, "mihomo -t 失败：\n\(result.combined)")
    }
}

final class CustomRulesTests: XCTestCase {
    func testParsesCommentsAliasesAndNoResolve() throws {
        let text = """
        # 我的规则
        DOMAIN-SUFFIX,example.com,代理
        domain,api.example.com , direct   # 行尾说明

        IP-CIDR,203.0.113.0/24,DIRECT,no-resolve
        """
        XCTAssertEqual(try CustomRules.parse(text), [
            "DOMAIN-SUFFIX,example.com,PROXY",
            "DOMAIN,api.example.com,DIRECT",
            "IP-CIDR,203.0.113.0/24,DIRECT,no-resolve",
        ])
    }

    func testReportsLineNumbers() {
        XCTAssertThrowsError(try CustomRules.parse("# ok\nDOMAIN,only-two")) { error in
            XCTAssertEqual((error as? CustomRuleError)?.line, 2)
        }
        XCTAssertThrowsError(try CustomRules.parse("MATCH,x,PROXY")) { error in
            XCTAssertEqual((error as? CustomRuleError)?.line, 1)
        }
        XCTAssertThrowsError(try CustomRules.parse("DOMAIN,a.com,SOMEWHERE"))
        XCTAssertThrowsError(try CustomRules.parse("DOMAIN,a.com,PROXY,no-resolve"), "no-resolve 只对 IP/GEOIP 规则有意义")
    }
}

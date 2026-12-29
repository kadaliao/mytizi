import Foundation
import MytiziKit

public struct ConfigOptions {
    public var controllerPort: Int
    public var controllerSecret: String
    /// 本机回环上的 HTTP/SOCKS 端口，仅供 App 自检和"订阅刷新走代理"使用；nil 表示不监听。
    public var mixedPort: Int?
    public var tun: Bool
    /// provider 文件相对 core-home 的路径。
    public var providerPath: String
    /// 必须直连的域名（订阅所在主机），排在所有规则之前，保证节点全挂时还能刷新订阅。
    public var directHosts: [String]
    public var customRules: [String]
    public var healthCheckURL: String
    /// 原网络的本地 DNS（路由器），只用于 .lan 之类的本地域名。
    public var localDNS: [String]
    /// 固定的出口网卡（物理默认网卡，如 en0）。nil 时由核心自动检测——但自动检测会被开了 exit node 的
    /// Tailscale 之类的 VPN 抢走（它们的 utun 会排到默认路由第一位），所以 App 总是尽量填上它。
    public var egressInterface: String?

    public init(
        controllerPort: Int, controllerSecret: String, mixedPort: Int? = nil, tun: Bool = true,
        providerPath: String = ConfigBuilder.providerPath, directHosts: [String] = [],
        customRules: [String] = [], healthCheckURL: String = ConfigBuilder.defaultHealthCheckURL,
        localDNS: [String] = [], egressInterface: String? = nil
    ) {
        self.controllerPort = controllerPort
        self.controllerSecret = controllerSecret
        self.mixedPort = mixedPort
        self.tun = tun
        self.providerPath = providerPath
        self.directHosts = directHosts
        self.customRules = customRules
        self.healthCheckURL = healthCheckURL
        self.localDNS = localDNS
        self.egressInterface = egressInterface
    }
}

/// 把"极简设置"翻译成一份固定结构的 mihomo 配置。
///
/// 规则阶梯（先匹配先生效，每一级都有存在的理由，见 RuleCatalog）：
///   1. 用户自定义规则          —— 高级用户的覆盖口，小白不会看到
///   2. 订阅主机 DIRECT         —— 节点全挂时仍能刷新订阅
///   3. 内网/局域网 DIRECT      —— 含 Apple 推送（TCP 5223）
///   4. 国内平台与 CDN DIRECT   —— 纯域名，不受 DNS 漂移影响
///   5. 海外固定域名 PROXY      —— 先于 GeoSite，防止数据库过期/DNS 污染；
///      每个域名前面先 REJECT 它的 UDP 443/8443，让 QUIC 回退 TCP；
///      LinkedIn 域名走 LINKEDIN 组（只选不会被跳到 linkedin.cn 的节点）；
///      紧跟 Claude 域名的 UDP REJECT，节点不转发 UDP 时不会掉到 DIRECT
///   6. GeoSite 国内 DIRECT、UDP 443/8443 REJECT（让 QUIC 回退 TCP）、GeoSite 海外 PROXY
///   7. GEOIP,CN DIRECT         —— 兜底：域名没命中任何列表时按 IP 归属判断
///   8. 其余 UDP                —— 走 PROXY；节点不转发 UDP 时只放行校时与 Apple 网段，别的 REJECT
///   9. MATCH PROXY
public enum ConfigBuilder {
    public static let providerName = "sub"
    public static let providerPath = "./providers/sub.yaml"
    public static let proxyGroup = "PROXY"
    public static let autoGroup = "AUTO"
    public static let linkedinGroup = "LINKEDIN"
    public static let linkedinFallbackGroup = "LINKEDIN-FALLBACK"
    /// 测速地址必须是中转服务器也会送去境外的域名。gstatic 在国内有节点、被 geosite:cn 收录，
    /// 自带国内分流的中转节点会从国内直接访问它：境外那一段断了，测速照样通过，延迟也偏低。
    public static let defaultHealthCheckURL = "https://cp.cloudflare.com/generate_204"
    /// 0.4.4 及更早的默认测速地址，已写进用户的 settings.json，读取时换成新的默认值。
    static let legacyHealthCheckURL = "https://www.gstatic.com/generate_204"

    public static func build(_ options: ConfigOptions) -> YAML {
        var top: [(String, YAML)] = [
            ("allow-lan", false),
            ("bind-address", "127.0.0.1"),
            ("mode", "rule"),
            ("log-level", "info"),
            // IPv6 在三处同时关闭：核心、DNS（不返回 AAAA）、以及 helper 在系统层的关闭。
            ("ipv6", false),
            ("unified-delay", true),
            ("tcp-concurrent", true),
            ("find-process-mode", "off"),
            // GeoIP/GeoSite 随 App 内置，禁止核心联网更新，避免首次启动卡在下载上。
            ("geo-auto-update", false),
            ("geodata-mode", false),
            ("external-controller", .string("127.0.0.1:\(options.controllerPort)")),
            ("secret", .string(options.controllerSecret)),
            ("profile", .map([("store-selected", true), ("store-fake-ip", true)])),
        ]
        if let port = options.mixedPort {
            top.insert(("mixed-port", .int(port)), at: 0)
        }
        // 出站绑定到物理网卡。核心里显式的 interface-name 优先于 tun.auto-detect-interface，
        // 后者只在这里为空时才生效（作为没拿到路由表时的兜底）。helper 会随网络变化更新它。
        if let egress = options.egressInterface, !egress.isEmpty {
            top.append(("interface-name", .string(egress)))
        }

        top.append(("tun", tun(options)))
        top.append(("dns", dns(options)))
        top.append(("sniffer", sniffer()))
        top.append(("proxy-providers", .map([(providerName, .map([
            ("type", "file"),
            ("path", .string(options.providerPath)),
            ("health-check", .map([
                ("enable", true), ("url", .string(options.healthCheckURL)),
                ("interval", 600), ("lazy", true),
            ])),
        ]))])))
        top.append(("proxy-groups", .array([
            .map([
                ("name", .string(autoGroup)), ("type", "url-test"),
                ("use", .strings([providerName])), ("url", .string(options.healthCheckURL)),
                ("interval", 300), ("tolerance", 50), ("lazy", true),
            ]),
            .map([
                ("name", .string(proxyGroup)), ("type", "select"),
                ("proxies", .strings([autoGroup])), ("use", .strings([providerName])),
            ]),
            // LinkedIn 的兜底：订阅里第一个可用的节点。不能拿 AUTO/PROXY 兜底：
            // 写进 proxies 的成员会在核心启动的一瞬间被测一次，那时订阅还没加载，
            // url-test 会把选出的 COMPATIBLE（＝直连）缓存 10 秒，AUTO 被这样"污染"后全部流量都会直连。
            // fallback 组每次连接都现选、不缓存，所以用它。
            .map([
                ("name", .string(linkedinFallbackGroup)), ("type", "fallback"),
                ("use", .strings([providerName])), ("url", .string(options.healthCheckURL)),
                ("interval", 300), ("lazy", true),
            ]),
            // 用 LinkedIn 本身给每个节点测速，被跳到 linkedin.cn（302）的算不可用。
            // 兜底组写在 proxies 里，排在订阅节点前面：全部节点都不合格（或还没测过）时，
            // url-test 退回第一个成员，也就是兜底组选的可用节点。
            // 不能用按名字过滤的空组，也不能只用订阅节点：空组会塞进 COMPATIBLE（＝直连），
            // 订阅的第一个节点又常常是"剩余流量"之类的假节点。
            .map([
                ("name", .string(linkedinGroup)), ("type", "url-test"),
                ("proxies", .strings([linkedinFallbackGroup])), ("use", .strings([providerName])),
                ("url", .string(RuleCatalog.linkedinTestURL)),
                ("expected-status", .string(RuleCatalog.linkedinExpectedStatus)),
                ("interval", 600), ("tolerance", 50), ("lazy", true),
            ]),
        ])))
        top.append(("rules", .strings(rules(options))))
        return .map(top)
    }

    static func tun(_ options: ConfigOptions) -> YAML {
        .map([
            ("enable", .bool(options.tun)),
            ("stack", "mixed"),
            ("auto-route", true),
            ("auto-detect-interface", true),
            ("strict-route", false),
            ("inet4-address", .strings(["\(AppInfo.tunGateway)/30"])),
            // 别的 VPN 自己负责的地址段（Tailscale 的 100.64.0.0/10）在路由层就不进 TUN，
            // 否则 DIRECT 会把包从物理网卡发出去，而不是交给对方的 utun。
            ("route-exclude-address", .strings(RuleCatalog.tunRouteExclude)),
            ("dns-hijack", .strings(["any:53", "tcp://any:53"])),
        ])
    }

    static func dns(_ options: ConfigOptions) -> YAML {
        // 这两项没有 fallback 可用，同时问两个：节点域名解析不出来，整个代理都连不上。
        let bootstrap = RuleCatalog.domesticDNS + RuleCatalog.domesticFallbackDNS
        var pairs: [(String, YAML)] = [
            ("enable", true),
            ("ipv6", false),
            ("use-hosts", true),
            ("enhanced-mode", "fake-ip"),
            ("fake-ip-range", "198.18.0.1/16"),
            ("fake-ip-filter", .strings(RuleCatalog.fakeIPFilter)),
            ("default-nameserver", .strings(bootstrap)),
            ("nameserver", .strings(RuleCatalog.domesticDNS)),
            ("fallback", .strings(RuleCatalog.domesticFallbackDNS)),
            // geoip 默认开着：解析结果不是中国 IP 就改用 fallback 的，备用就成了境外域名的主 DNS。
            ("fallback-filter", .map([("geoip", false)])),
            ("proxy-server-nameserver", .strings(bootstrap)),
        ]
        let local = options.localDNS.filter { !$0.hasPrefix("198.18.") && $0 != "127.0.0.1" }
        if !local.isEmpty {
            pairs.append(("nameserver-policy", .map(
                ["+.lan", "+.home.arpa", "+.localdomain"].map { ($0, YAML.strings(local)) }
            )))
        }
        return .map(pairs)
    }

    static func sniffer() -> YAML {
        .map([
            ("enable", true),
            ("force-dns-mapping", true),
            ("parse-pure-ip", true),
            ("override-destination", true),
            ("sniff", .map([
                ("HTTP", .map([("ports", .array([80, "8080-8880"]))])),
                ("TLS", .map([("ports", .array([443, 8443]))])),
                ("QUIC", .map([("ports", .array([443, 8443]))])),
            ])),
            ("skip-domain", .strings(RuleCatalog.snifferSkip)),
        ])
    }

    public static func rules(_ options: ConfigOptions) -> [String] {
        var rules: [String] = []
        rules += options.customRules
        rules += options.directHosts.map { "DOMAIN,\($0),DIRECT" }
        rules.append("AND,((NETWORK,TCP),(DST-PORT,5223),(IP-CIDR,17.0.0.0/8)),DIRECT")
        rules += RuleCatalog.privateIPv4.map { "IP-CIDR,\($0),DIRECT,no-resolve" }
        rules.append("GEOSITE,private,DIRECT")
        rules += RuleCatalog.directDomains.map { "DOMAIN-SUFFIX,\($0),DIRECT" }
        // 必须排在这些域名的代理规则之前：节点支持 UDP 时代理规则会先接住 QUIC，后面的通用拦截轮不到。
        // UDP 的目标由核心用国内 DNS 解析，这些域名大多被污染，QUIC 发出去也没有回应，浏览器要等它超时才退回 TCP。
        rules += (RuleCatalog.proxyDomains + RuleCatalog.linkedinDomains).map {
            "AND,((NETWORK,UDP),(DST-PORT,443/8443),(DOMAIN-SUFFIX,\($0))),REJECT"
        }
        rules += RuleCatalog.proxyDomains.map { "DOMAIN-SUFFIX,\($0),\(proxyGroup)" }
        rules += RuleCatalog.linkedinDomains.map { "DOMAIN-SUFFIX,\($0),\(linkedinGroup)" }
        // 出口支持 UDP 时上面的规则先匹配，不受影响；不支持时在这里拦下，而不是落到 DIRECT。
        rules += RuleCatalog.claudeDomains.map { "AND,((NETWORK,UDP),(DOMAIN-SUFFIX,\($0))),REJECT" }
        rules += [
            "GEOSITE,apple@cn,DIRECT",
            "GEOSITE,microsoft@cn,DIRECT",
            "GEOSITE,cn,DIRECT",
            "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT",
            "AND,((NETWORK,UDP),(DST-PORT,8443)),REJECT",
            "GEOSITE,geolocation-!cn,\(proxyGroup)",
            "GEOIP,CN,DIRECT",
            // mihomo 会跳过出口不支持 UDP 的规则，全部跳过后直连，对方就看到真实 IP，所以最后要 REJECT。
            // 节点支持 UDP 时第一条就接住了，后面三条只在不支持时生效：校时没有 TCP 可退，
            // FaceTime 的中转服务器在 Apple 自有网段，这两样照旧直连。
            "NETWORK,UDP,\(proxyGroup)",
            "AND,((NETWORK,UDP),(DST-PORT,123)),DIRECT",
            "AND,((NETWORK,UDP),(IP-CIDR,17.0.0.0/8)),DIRECT",
            "NETWORK,UDP,REJECT",
            "MATCH,\(proxyGroup)",
        ]
        return rules
    }

    /// 仅用于解析订阅的探测配置：不监听任何端口、不启用 TUN/DNS，由 App 以普通用户身份运行。
    public static func buildProbe(controllerPort: Int, secret: String, providerPath: String = providerPath) -> YAML {
        .map([
            ("log-level", "warning"),
            ("ipv6", false),
            ("geo-auto-update", false),
            ("external-controller", .string("127.0.0.1:\(controllerPort)")),
            ("secret", .string(secret)),
            ("dns", .map([("enable", false)])),
            ("proxy-providers", .map([(providerName, .map([
                ("type", "file"), ("path", .string(providerPath)),
            ]))])),
            ("rules", .strings(["MATCH,DIRECT"])),
        ])
    }
}

// MARK: 自定义规则

public struct CustomRuleError: Error, Equatable, CustomStringConvertible {
    public var line: Int
    public var message: String
    public var description: String { "第 \(line) 行：\(message)" }
}

/// 解析 custom-rules.txt。每行一条规则，`#` 开头为注释，行尾 ` # 说明` 也会被忽略。
/// 目标只允许 PROXY / DIRECT / REJECT（也接受 代理 / 直连 / 拒绝），其余在这里直接报行号，
/// 不让一份写坏的规则拖到 `mihomo -t` 才整体失败。
public enum CustomRules {
    static let allowedTypes: Set<String> = [
        "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "IP-CIDR", "IP-CIDR6", "GEOIP", "GEOSITE",
        "PROCESS-NAME", "DST-PORT",
    ]
    static let targetAliases: [String: String] = [
        "PROXY": "PROXY", "DIRECT": "DIRECT", "REJECT": "REJECT",
        "代理": "PROXY", "直连": "DIRECT", "拒绝": "REJECT",
    ]

    public static func parse(_ text: String) throws -> [String] {
        var result: [String] = []
        for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let range = line.range(of: " #") { line = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces) }
            if line.isEmpty || line.hasPrefix("#") { continue }
            let number = index + 1
            let parts = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3 else {
                throw CustomRuleError(line: number, message: "格式应为 类型,值,目标，例如 DOMAIN-SUFFIX,example.com,PROXY")
            }
            let type = parts[0].uppercased()
            guard allowedTypes.contains(type) else {
                throw CustomRuleError(line: number, message: "不支持的规则类型 \(parts[0])")
            }
            guard !parts[1].isEmpty else { throw CustomRuleError(line: number, message: "缺少匹配值") }
            guard let target = targetAliases[parts[2].uppercased()] ?? targetAliases[parts[2]] else {
                throw CustomRuleError(line: number, message: "目标必须是 PROXY、DIRECT 或 REJECT，收到 \(parts[2])")
            }
            var rule = [type, parts[1], target]
            if parts.count > 3 {
                guard parts.count == 4, parts[3].lowercased() == "no-resolve", type.hasPrefix("IP-CIDR") || type == "GEOIP" else {
                    throw CustomRuleError(line: number, message: "多余的参数 \(parts[3...].joined(separator: ","))")
                }
                rule.append("no-resolve")
            }
            result.append(rule.joined(separator: ","))
        }
        return result
    }
}

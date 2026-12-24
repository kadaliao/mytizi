import Foundation

/// Claude 直连保护用到的常量和规则文本。helper 用它加载规则，App 用它生成卸载脚本和诊断报告。
///
/// 保护的做法：用系统自带的 pf 防火墙，拦掉所有不经隧道（utun）、直接发往 Anthropic 网段的连接。
/// 规则只看目标地址和出口网卡，与核心是否在运行无关，所以没连接、断开、核心崩溃时照样生效。
public enum DirectBlockSpec {
    /// 规则所在的锚点。系统的 /etc/pf.conf 自带 `anchor "com.apple/*"`，会求值这个名字下的规则，
    /// 所以不需要修改 pf.conf。
    public static let anchor = "com.apple/291.MyTizi.Claude"
    public static let table = "mytizi_claude"

    /// 拦截的目标。Claude 的主要域名都解析到 Anthropic 自己的网段，按地址拦就够了：
    /// claude.ai、claude.com、api.anthropic.com、console.anthropic.com、platform.claude.com、
    /// claudeusercontent.com 都在前两段里；后面几个是放在 Google Cloud 上的专属地址。
    /// 官方文档列出的 Anthropic 主机（含 sso.claude.com、mcp-proxy.anthropic.com、downloads.claude.ai）
    /// 2026-12-24 逐个解析核对过，全部落在这张表里。
    /// 规则清单里的 anthropic.auth0.com 不用管：那个 Auth0 租户已经不存在，没有客户端会连它。
    /// 登录时的人机验证（hcaptcha.com、challenges.cloudflare.com）是第三方的共用地址，按地址拦不了，
    /// 也不需要拦：claude.ai 本身被拦住，登录流程到不了那一步。
    public static let networks: [String] = [
        "160.79.104.0/21",        // Anthropic 自有网段（ARIN: Anthropic, PBC）
        "2607:6bc0::/32",
        "35.190.46.17/32",        // downloads.claude.ai
        "2600:1901:0:b25e::/64",
        "34.54.194.141/32",       // s-cdn.anthropic.com
        "34.36.57.103/32",        // a-cdn.anthropic.com
    ]

    /// 自检地址：文档保留地址（TEST-NET-2，RFC 5737），不属于任何真实站点。
    /// 它和上面的网段在同一条规则里，向它发起连接就能确认规则在生效，不必碰 Anthropic 的真实地址。
    public static let selfTestAddress = "198.51.100.1"

    /// 放行的 utun 网卡数量。本 App 的 TUN 和其他 VPN 都是 utunN，编号由系统分配，更大的编号极少见。
    static let tunnelInterfaces = 128

    /// pf 规则：先放行 utun 网卡，再拒绝其余网卡上发往这些地址的连接。
    /// `block return` 让应用立刻失败，而不是等到超时。
    public static func rules() -> String {
        let tunnels = (0..<tunnelInterfaces).map { "utun\($0)" }.joined(separator: ", ")
        let addresses = (networks + [selfTestAddress]).joined(separator: ", ")
        return """
        # Managed by MyTizi. Turn off "Claude direct-connection block" in MyTizi's advanced settings to remove.
        # Blocks connections to Anthropic (Claude) that do not go through a tunnel (utun).
        # \(selfTestAddress) is a documentation address (RFC 5737) used for the self test.
        table <\(table)> const { \(addresses) }
        pass out quick on { \(tunnels) } to <\(table)>
        block return out quick to <\(table)>

        """
    }
}

// Package config 把"极简设置"翻译成一份固定结构的 mihomo 配置。
//
// 规则阶梯与 macOS 版相同（先匹配先生效）：
//  1. 用户自定义规则          —— 高级用户的覆盖口
//  2. 订阅主机 DIRECT         —— 节点全挂时仍能刷新订阅
//  3. Windows 联网检测 DIRECT —— 节点挂了任务栏也不会显示"无 Internet"（Windows 独有）
//  4. 内网/局域网 DIRECT
//  5. 国内平台与 CDN DIRECT   —— 纯域名，不受 DNS 漂移影响
//  6. 海外固定域名 PROXY      —— 先于 GeoSite，防止数据库过期/DNS 污染；
//     每个域名前面先 REJECT 它的 UDP 443/8443，让 QUIC 回退 TCP；
//     LinkedIn 域名走 LINKEDIN 组（只选不会被跳到 linkedin.cn 的节点）；
//     紧跟 Claude 域名的 UDP REJECT，节点不转发 UDP 时不会掉到 DIRECT
//  7. GeoSite 国内 DIRECT、UDP 443/8443 REJECT（让 QUIC 回退 TCP）、GeoSite 海外 PROXY
//  8. GEOIP,CN DIRECT         —— 兜底
//  9. 其余 UDP                —— 走 PROXY；节点不转发 UDP 时只放行校时与 Apple 网段，别的 REJECT
//  10. MATCH PROXY
//
// 与 macOS 版的差异（都是 Windows 网络栈决定的）：
//   - tun.strict-route 打开：mihomo 用随进程消失的 WFP 动态规则拦掉其他网卡上的 53 端口和全部 IPv6 出站，
//     等价于 macOS 版"改系统 DNS + 关 IPv6"，但不修改任何持久设置，核心崩溃也不会把网络留在半改状态。
//   - tun.stack 用 gvisor：system/mixed 栈在 Windows 上会往防火墙里写一条永久的入站规则。
//   - 不写 interface-name：Windows 上的 auto-detect-interface 本来就跳过 Wintun 这类虚拟网卡
//     （Tailscale 也是 Wintun），开了 exit node 也抢不走核心的出站。
package config

import (
	"fmt"

	"github.com/kadaliao/mytizi/windows/internal/appinfo"
	"github.com/kadaliao/mytizi/windows/internal/rules"
	y "github.com/kadaliao/mytizi/windows/internal/yamlx"
)

const (
	ProviderName          = "sub"
	ProviderPath          = "./providers/sub.yaml"
	ProxyGroup            = "PROXY"
	AutoGroup             = "AUTO"
	LinkedinGroup         = "LINKEDIN"
	LinkedinFallbackGroup = "LINKEDIN-FALLBACK"
	// DefaultHealthCheckURL 必须是中转服务器也会送去境外的域名。gstatic 在国内有节点、被 geosite:cn 收录，
	// 自带国内分流的中转节点会从国内直接访问它：境外那一段断了，测速照样通过，延迟也偏低。
	DefaultHealthCheckURL = "https://cp.cloudflare.com/generate_204"
	// LegacyHealthCheckURL 是 0.4.4 及更早的默认值，已写进用户的 settings.json，读取时换成新的默认值。
	LegacyHealthCheckURL = "https://www.gstatic.com/generate_204"
)

// Options 是生成配置所需的全部输入。
type Options struct {
	ControllerPort   int
	ControllerSecret string
	// MixedPort 是本机回环上的 HTTP/SOCKS 端口；0 表示不监听。
	MixedPort int
	TUN       bool
	// StrictRoute 打开时拦截其他网卡上的 DNS 与 IPv6（见包注释）。
	StrictRoute bool
	// DirectHosts 是必须直连的域名（订阅所在主机），排在内置规则之前。
	DirectHosts    []string
	CustomRules    []string
	HealthCheckURL string
	// LocalDNS 是原网络的本地 DNS（路由器），只用于 .lan 之类的本地域名。
	LocalDNS []string
	// TailscaleDNS 为 true 时把 *.ts.net 交给 Tailscale 的 MagicDNS（100.100.100.100）解析。
	// strict-route 会拦掉系统发往 Tailscale 网卡的 DNS，只有核心自己去问才问得到。
	TailscaleDNS bool
}

// Build 生成连接用的完整配置。
func Build(o Options) y.Map {
	if o.HealthCheckURL == "" {
		o.HealthCheckURL = DefaultHealthCheckURL
	}
	top := y.Map{}
	if o.MixedPort > 0 {
		top = append(top, y.Pair{Key: "mixed-port", Value: y.Int(o.MixedPort)})
	}
	top = append(top,
		y.Pair{Key: "allow-lan", Value: y.Bool(false)},
		y.Pair{Key: "bind-address", Value: y.String("127.0.0.1")},
		y.Pair{Key: "mode", Value: y.String("rule")},
		y.Pair{Key: "log-level", Value: y.String("info")},
		// IPv6 在三处同时关闭：核心、DNS（不返回 AAAA）、以及 strict-route 在系统层的拦截。
		y.Pair{Key: "ipv6", Value: y.Bool(false)},
		y.Pair{Key: "unified-delay", Value: y.Bool(true)},
		y.Pair{Key: "tcp-concurrent", Value: y.Bool(true)},
		// strict：只有规则里出现 PROCESS-NAME 时才去查进程，自定义规则里的 PROCESS-NAME 才能生效。
		y.Pair{Key: "find-process-mode", Value: y.String("strict")},
		// GeoIP/GeoSite 随 App 内置，禁止核心联网更新，避免首次启动卡在下载上。
		y.Pair{Key: "geo-auto-update", Value: y.Bool(false)},
		y.Pair{Key: "geodata-mode", Value: y.Bool(false)},
		y.Pair{Key: "external-controller", Value: y.String(fmt.Sprintf("127.0.0.1:%d", o.ControllerPort))},
		y.Pair{Key: "secret", Value: y.String(o.ControllerSecret)},
		y.Pair{Key: "profile", Value: y.Map{
			{Key: "store-selected", Value: y.Bool(true)},
			{Key: "store-fake-ip", Value: y.Bool(true)},
		}},
		y.Pair{Key: "tun", Value: tun(o)},
		y.Pair{Key: "dns", Value: dns(o)},
		y.Pair{Key: "sniffer", Value: sniffer()},
		y.Pair{Key: "proxy-providers", Value: y.Map{{Key: ProviderName, Value: y.Map{
			{Key: "type", Value: y.String("file")},
			{Key: "path", Value: y.String(ProviderPath)},
			{Key: "health-check", Value: y.Map{
				{Key: "enable", Value: y.Bool(true)},
				{Key: "url", Value: y.String(o.HealthCheckURL)},
				{Key: "interval", Value: y.Int(600)},
				{Key: "lazy", Value: y.Bool(true)},
			}},
		}}}},
		y.Pair{Key: "proxy-groups", Value: y.Array{
			y.Map{
				{Key: "name", Value: y.String(AutoGroup)},
				{Key: "type", Value: y.String("url-test")},
				{Key: "use", Value: y.Strings([]string{ProviderName})},
				{Key: "url", Value: y.String(o.HealthCheckURL)},
				{Key: "interval", Value: y.Int(300)},
				{Key: "tolerance", Value: y.Int(50)},
				{Key: "lazy", Value: y.Bool(true)},
			},
			y.Map{
				{Key: "name", Value: y.String(ProxyGroup)},
				{Key: "type", Value: y.String("select")},
				{Key: "proxies", Value: y.Strings([]string{AutoGroup})},
				{Key: "use", Value: y.Strings([]string{ProviderName})},
			},
			// LinkedIn 的兜底：订阅里第一个可用的节点。不能拿 AUTO/PROXY 兜底：
			// 写进 proxies 的成员会在核心启动的一瞬间被测一次，那时订阅还没加载，
			// url-test 会把选出的 COMPATIBLE（＝直连）缓存 10 秒，AUTO 被这样"污染"后全部流量都会直连。
			// fallback 组每次连接都现选、不缓存，所以用它。
			y.Map{
				{Key: "name", Value: y.String(LinkedinFallbackGroup)},
				{Key: "type", Value: y.String("fallback")},
				{Key: "use", Value: y.Strings([]string{ProviderName})},
				{Key: "url", Value: y.String(o.HealthCheckURL)},
				{Key: "interval", Value: y.Int(300)},
				{Key: "lazy", Value: y.Bool(true)},
			},
			// 用 LinkedIn 本身给每个节点测速，被跳到 linkedin.cn（302）的算不可用。
			// 兜底组写在 proxies 里，排在订阅节点前面：全部节点都不合格（或还没测过）时，
			// url-test 退回第一个成员，也就是兜底组选的可用节点。
			// 不能用按名字过滤的空组，也不能只用订阅节点：空组会塞进 COMPATIBLE（＝直连），
			// 订阅的第一个节点又常常是"剩余流量"之类的假节点。
			y.Map{
				{Key: "name", Value: y.String(LinkedinGroup)},
				{Key: "type", Value: y.String("url-test")},
				{Key: "proxies", Value: y.Strings([]string{LinkedinFallbackGroup})},
				{Key: "use", Value: y.Strings([]string{ProviderName})},
				{Key: "url", Value: y.String(rules.LinkedinTestURL)},
				{Key: "expected-status", Value: y.String(rules.LinkedinExpectedStatus)},
				{Key: "interval", Value: y.Int(600)},
				{Key: "tolerance", Value: y.Int(50)},
				{Key: "lazy", Value: y.Bool(true)},
			},
		}},
		y.Pair{Key: "rules", Value: y.Strings(Rules(o))},
	)
	return top
}

func tun(o Options) y.Map {
	return y.Map{
		{Key: "enable", Value: y.Bool(o.TUN)},
		{Key: "device", Value: y.String(appinfo.TunDevice)},
		{Key: "stack", Value: y.String("gvisor")},
		{Key: "auto-route", Value: y.Bool(true)},
		{Key: "auto-detect-interface", Value: y.Bool(true)},
		{Key: "strict-route", Value: y.Bool(o.StrictRoute)},
		{Key: "inet4-address", Value: y.Strings([]string{appinfo.TunGateway + "/30"})},
		// 别的 VPN 自己负责的地址段（Tailscale 的 100.64.0.0/10）在路由层就不进 TUN。
		{Key: "route-exclude-address", Value: y.Strings(rules.TunRouteExclude)},
		{Key: "dns-hijack", Value: y.Strings([]string{"any:53", "tcp://any:53"})},
	}
}

func dns(o Options) y.Map {
	// 这两项没有 fallback 可用，同时问两个：节点域名解析不出来，整个代理都连不上。
	bootstrap := append(append([]string(nil), rules.DomesticDNS...), rules.DomesticFallbackDNS...)
	pairs := y.Map{
		{Key: "enable", Value: y.Bool(true)},
		{Key: "ipv6", Value: y.Bool(false)},
		{Key: "use-hosts", Value: y.Bool(true)},
		{Key: "enhanced-mode", Value: y.String("fake-ip")},
		{Key: "fake-ip-range", Value: y.String("198.18.0.1/16")},
		{Key: "fake-ip-filter", Value: y.Strings(rules.FakeIPFilter)},
		{Key: "default-nameserver", Value: y.Strings(bootstrap)},
		{Key: "nameserver", Value: y.Strings(rules.DomesticDNS)},
		{Key: "fallback", Value: y.Strings(rules.DomesticFallbackDNS)},
		// geoip 默认开着：解析结果不是中国 IP 就改用 fallback 的，备用就成了境外域名的主 DNS。
		{Key: "fallback-filter", Value: y.Map{{Key: "geoip", Value: y.Bool(false)}}},
		{Key: "proxy-server-nameserver", Value: y.Strings(bootstrap)},
	}
	var policy y.Map
	if local := usableLocalDNS(o.LocalDNS); len(local) > 0 {
		for _, suffix := range []string{"+.lan", "+.home.arpa", "+.localdomain"} {
			policy = append(policy, y.Pair{Key: suffix, Value: y.Strings(local)})
		}
	}
	if o.TailscaleDNS {
		policy = append(policy, y.Pair{Key: "+.ts.net", Value: y.Strings([]string{rules.TailscaleDNS})})
	}
	if len(policy) > 0 {
		pairs = append(pairs, y.Pair{Key: "nameserver-policy", Value: policy})
	}
	return pairs
}

func usableLocalDNS(servers []string) []string {
	var out []string
	for _, s := range servers {
		if len(s) >= 7 && s[:7] == "198.18." || s == "127.0.0.1" || s == "" || s == rules.TailscaleDNS {
			continue
		}
		out = append(out, s)
	}
	return out
}

func sniffer() y.Map {
	return y.Map{
		{Key: "enable", Value: y.Bool(true)},
		{Key: "force-dns-mapping", Value: y.Bool(true)},
		{Key: "parse-pure-ip", Value: y.Bool(true)},
		{Key: "override-destination", Value: y.Bool(true)},
		{Key: "sniff", Value: y.Map{
			{Key: "HTTP", Value: y.Map{{Key: "ports", Value: y.Array{y.Int(80), y.String("8080-8880")}}}},
			{Key: "TLS", Value: y.Map{{Key: "ports", Value: y.Array{y.Int(443), y.Int(8443)}}}},
			{Key: "QUIC", Value: y.Map{{Key: "ports", Value: y.Array{y.Int(443), y.Int(8443)}}}},
		}},
		{Key: "skip-domain", Value: y.Strings(rules.SnifferSkip)},
	}
}

// Rules 返回完整的规则阶梯（顺序由测试固定）。
func Rules(o Options) []string {
	var out []string
	out = append(out, o.CustomRules...)
	for _, host := range o.DirectHosts {
		if host != "" {
			out = append(out, "DOMAIN,"+host+",DIRECT")
		}
	}
	for _, d := range rules.WindowsDirect {
		out = append(out, "DOMAIN-SUFFIX,"+d+",DIRECT")
	}
	out = append(out, "AND,((NETWORK,TCP),(DST-PORT,5223),(IP-CIDR,17.0.0.0/8)),DIRECT")
	for _, cidr := range rules.PrivateIPv4 {
		out = append(out, "IP-CIDR,"+cidr+",DIRECT,no-resolve")
	}
	out = append(out, "GEOSITE,private,DIRECT")
	for _, d := range rules.DirectDomains() {
		out = append(out, "DOMAIN-SUFFIX,"+d+",DIRECT")
	}
	// 必须排在这些域名的代理规则之前：节点支持 UDP 时代理规则会先接住 QUIC，后面的通用拦截轮不到。
	// UDP 的目标由核心用国内 DNS 解析，这些域名大多被污染，QUIC 发出去也没有回应，浏览器要等它超时才退回 TCP。
	for _, list := range [][]string{rules.ProxyDomains(), rules.LinkedinDomains} {
		for _, d := range list {
			out = append(out, "AND,((NETWORK,UDP),(DST-PORT,443/8443),(DOMAIN-SUFFIX,"+d+")),REJECT")
		}
	}
	for _, d := range rules.ProxyDomains() {
		out = append(out, "DOMAIN-SUFFIX,"+d+","+ProxyGroup)
	}
	for _, d := range rules.LinkedinDomains {
		out = append(out, "DOMAIN-SUFFIX,"+d+","+LinkedinGroup)
	}
	// 出口支持 UDP 时上面的规则先匹配，不受影响；不支持时在这里拦下，而不是落到 DIRECT。
	for _, d := range rules.ClaudeDomains() {
		out = append(out, "AND,((NETWORK,UDP),(DOMAIN-SUFFIX,"+d+")),REJECT")
	}
	out = append(out,
		"GEOSITE,apple@cn,DIRECT",
		"GEOSITE,microsoft@cn,DIRECT",
		"GEOSITE,cn,DIRECT",
		"AND,((NETWORK,UDP),(DST-PORT,443)),REJECT",
		"AND,((NETWORK,UDP),(DST-PORT,8443)),REJECT",
		"GEOSITE,geolocation-!cn,"+ProxyGroup,
		"GEOIP,CN,DIRECT",
		// mihomo 会跳过出口不支持 UDP 的规则，全部跳过后直连，对方就看到真实 IP，所以最后要 REJECT。
		// 节点支持 UDP 时第一条就接住了，后面三条只在不支持时生效：校时没有 TCP 可退，
		// FaceTime 的中转服务器在 Apple 自有网段，这两样照旧直连（Windows 上保持与 macOS 版一致）。
		"NETWORK,UDP,"+ProxyGroup,
		"AND,((NETWORK,UDP),(DST-PORT,123)),DIRECT",
		"AND,((NETWORK,UDP),(IP-CIDR,17.0.0.0/8)),DIRECT",
		"NETWORK,UDP,REJECT",
		"MATCH,"+ProxyGroup,
	)
	return out
}

// BuildProbe 生成仅用于解析订阅的探测配置：不监听任何代理端口、不启用 TUN/DNS，由 App 以普通用户身份运行。
func BuildProbe(controllerPort int, secret string) y.Map {
	return y.Map{
		{Key: "log-level", Value: y.String("warning")},
		{Key: "ipv6", Value: y.Bool(false)},
		{Key: "geo-auto-update", Value: y.Bool(false)},
		{Key: "external-controller", Value: y.String(fmt.Sprintf("127.0.0.1:%d", controllerPort))},
		{Key: "secret", Value: y.String(secret)},
		{Key: "dns", Value: y.Map{{Key: "enable", Value: y.Bool(false)}}},
		{Key: "proxy-providers", Value: y.Map{{Key: ProviderName, Value: y.Map{
			{Key: "type", Value: y.String("file")},
			{Key: "path", Value: y.String(ProviderPath)},
		}}}},
		{Key: "rules", Value: y.Strings([]string{"MATCH,DIRECT"})},
	}
}

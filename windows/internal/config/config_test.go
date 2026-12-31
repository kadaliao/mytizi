package config

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kadaliao/mytizi/windows/internal/rules"
	"github.com/kadaliao/mytizi/windows/internal/testutil"
	y "github.com/kadaliao/mytizi/windows/internal/yamlx"
)

func TestYAMLScalarsAreAlwaysQuoted(t *testing.T) {
	got := y.Render(y.Map{{"mode", y.String("no")}, {"a", y.String("198.18.0.1/16")}, {"n", y.Int(7)}, {"b", y.Bool(true)}})
	want := "mode: \"no\"\na: \"198.18.0.1/16\"\nn: 7\nb: true\n"
	if got != want {
		t.Fatalf("got %q want %q", got, want)
	}
}

func TestYAMLNesting(t *testing.T) {
	got := y.Render(y.Map{
		{"+.lan", y.Strings([]string{"1.1.1.1"})},
		{"tun", y.Map{{"enable", y.Bool(true)}, {"dns-hijack", y.Strings([]string{"any:53"})}}},
		{"groups", y.Array{
			y.Map{{"name", y.String("A")}, {"use", y.Strings([]string{"sub"})}},
			y.Map{{"name", y.String("B")}, {"proxies", y.Strings(nil)}},
		}},
		{"empty", y.Map{}},
	})
	want := `"+.lan":
  - "1.1.1.1"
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
`
	if got != want {
		t.Fatalf("got:\n%s\nwant:\n%s", got, want)
	}
}

func TestQuoteEscapes(t *testing.T) {
	if got := y.Quote("a\"b\\c\nd\x01"); got != `"a\"b\\c\nd\u0001"` {
		t.Fatalf("got %s", got)
	}
	if got := y.Quote("节点-香港"); got != `"节点-香港"` {
		t.Fatalf("got %s", got)
	}
}

func indexOf(list []string, item string) int {
	for i, v := range list {
		if v == item {
			return i
		}
	}
	return -1
}

func TestRuleLadderOrder(t *testing.T) {
	rules := Rules(Options{
		CustomRules: []string{"DOMAIN-SUFFIX,custom.example,DIRECT"},
		DirectHosts: []string{"sub.example.com"},
	})
	order := []string{
		"DOMAIN-SUFFIX,custom.example,DIRECT",
		"DOMAIN,sub.example.com,DIRECT",
		"DOMAIN-SUFFIX,msftconnecttest.com,DIRECT",
		"IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
		"GEOSITE,private,DIRECT",
		"DOMAIN-SUFFIX,qq.com,DIRECT",
		"AND,((NETWORK,UDP),(DST-PORT,443/8443),(DOMAIN-SUFFIX,youtube.com)),REJECT",
		"AND,((NETWORK,UDP),(DST-PORT,443/8443),(DOMAIN-SUFFIX,linkedin.com)),REJECT",
		"DOMAIN-SUFFIX,youtube.com,PROXY",
		"DOMAIN-SUFFIX,claude.ai,PROXY",
		"DOMAIN-SUFFIX,gov.ua,PROXY",
		"DOMAIN-SUFFIX,linkedin.com,LINKEDIN",
		"AND,((NETWORK,UDP),(DOMAIN-SUFFIX,claude.ai)),REJECT",
		"GEOSITE,cn,DIRECT",
		"AND,((NETWORK,UDP),(DST-PORT,443)),REJECT",
		"AND,((NETWORK,UDP),(DST-PORT,8443)),REJECT",
		"GEOSITE,geolocation-!cn,PROXY",
		"GEOIP,CN,DIRECT",
		"NETWORK,UDP,PROXY",
		"AND,((NETWORK,UDP),(DST-PORT,123)),DIRECT",
		"AND,((NETWORK,UDP),(IP-CIDR,17.0.0.0/8)),DIRECT",
		"NETWORK,UDP,REJECT",
		"MATCH,PROXY",
	}
	last := -1
	for _, rule := range order {
		i := indexOf(rules, rule)
		if i < 0 {
			t.Fatalf("缺少规则 %s", rule)
		}
		if i <= last {
			t.Fatalf("规则 %s 的位置不对（%d ≤ %d）", rule, i, last)
		}
		last = i
	}
	if rules[len(rules)-1] != "MATCH,PROXY" {
		t.Fatal("MATCH 必须是最后一条")
	}
}

// 节点支持 UDP 时，代理规则会先接住 QUIC；拦截必须排在它前面，QUIC 才会回退 TCP。
func TestQUICIsRejectedBeforeEachPinnedProxyRule(t *testing.T) {
	list := Rules(Options{})
	check := func(domain, group string) {
		reject := indexOf(list, "AND,((NETWORK,UDP),(DST-PORT,443/8443),(DOMAIN-SUFFIX,"+domain+")),REJECT")
		proxy := indexOf(list, "DOMAIN-SUFFIX,"+domain+","+group)
		if reject < 0 || proxy < 0 || reject > proxy {
			t.Errorf("%s 的 QUIC 拦截应在代理规则之前（%d、%d）", domain, reject, proxy)
		}
	}
	for _, d := range rules.ProxyDomains() {
		check(d, ProxyGroup)
	}
	for _, d := range rules.LinkedinDomains {
		check(d, LinkedinGroup)
	}
}

// LinkedIn 按来源 IP 把"大陆"访客 302 到 linkedin.cn。它的域名要先于 GeoSite 交给 LINKEDIN 组，
// 国内站 linkedin.cn 不能被拉进来。
func TestLinkedInGoesToItsOwnGroupBeforeGeoSite(t *testing.T) {
	rules := Rules(Options{})
	geosite := indexOf(rules, "GEOSITE,cn,DIRECT")
	for _, d := range []string{"linkedin.com", "licdn.com", "lnkd.in"} {
		i := indexOf(rules, "DOMAIN-SUFFIX,"+d+",LINKEDIN")
		if i < 0 || i > geosite {
			t.Errorf("%s 应在 GeoSite 之前交给 LINKEDIN（位置 %d）", d, i)
		}
	}
	for _, r := range rules {
		if strings.Contains(r, "linkedin.cn") || strings.Contains(r, "licdn.cn") {
			t.Errorf("国内站不应被代理：%s", r)
		}
	}
}

// 全部节点都被 LinkedIn 跳转时，url-test 退回第一个成员；第一个必须是选可用节点的兜底组，
// 不能是订阅里的某个节点（可能是"剩余流量"之类的假节点），也不能是空组（mihomo 会塞进 COMPATIBLE＝直连）。
// 兜底组也不能是 AUTO/PROXY：启动瞬间被测一次会让 AUTO 缓存 10 秒 COMPATIBLE，全部流量直连；
// 兜底组本身用不缓存结果的 fallback，免得 LinkedIn 在启动后的 10 秒里直连。
func TestLinkedInGroupTestsWithLinkedInAndFallsBackToItsOwnGroup(t *testing.T) {
	text := y.Render(Build(Options{ControllerPort: 9097, ControllerSecret: "s"}))
	for _, want := range []string{
		"  - name: \"LINKEDIN-FALLBACK\"\n    type: \"fallback\"\n    use:\n      - \"sub\"\n    url: \"https://cp.cloudflare.com/generate_204\"\n",
		"  - name: \"LINKEDIN\"\n    type: \"url-test\"\n    proxies:\n      - \"LINKEDIN-FALLBACK\"\n    use:\n      - \"sub\"\n" +
			"    url: \"https://www.linkedin.com/\"\n    expected-status: \"200\"\n",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("配置里缺少：\n%s\n实际：\n%s", want, text)
		}
	}
	if strings.Contains(text, "\n    filter:") {
		t.Error("按名字过滤可能得到空组，空组等于直连")
	}
}

func TestWindowsSpecificTunSettings(t *testing.T) {
	text := y.Render(Build(Options{ControllerPort: 9097, ControllerSecret: "s3cret-value", TUN: true, StrictRoute: true}))
	for _, want := range []string{
		"  stack: \"gvisor\"",
		"  strict-route: true",
		"  device: \"MyTizi\"",
		"  auto-detect-interface: true",
		"    - \"198.18.0.1/30\"",
		"    - \"100.64.0.0/10\"",
		"ipv6: false",
		"enhanced-mode: \"fake-ip\"",
		"external-controller: \"127.0.0.1:9097\"",
		"find-process-mode: \"strict\"",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("配置里缺少 %q", want)
		}
	}
	if strings.Contains(text, "interface-name") {
		t.Error("Windows 版不应固定 interface-name")
	}
	if strings.Contains(text, "mixed-port") {
		t.Error("没有要求时不应监听 mixed-port")
	}
}

func TestDNSPolicy(t *testing.T) {
	text := y.Render(Build(Options{LocalDNS: []string{"192.168.1.1", "198.18.0.2", "127.0.0.1"}, TailscaleDNS: true}))
	if !strings.Contains(text, "\"+.lan\":\n      - \"192.168.1.1\"") {
		t.Errorf("本地域名应交给路由器 DNS：\n%s", text)
	}
	if strings.Contains(text, "- \"198.18.0.2\"\n") {
		t.Error("TUN 自己的 DNS 不能出现在 nameserver-policy 里")
	}
	if !strings.Contains(text, "\"+.ts.net\":\n      - \"100.100.100.100\"") {
		t.Error("开着 Tailscale 时 ts.net 应交给 MagicDNS")
	}
	plain := y.Render(Build(Options{}))
	if strings.Contains(plain, "nameserver-policy") {
		t.Error("没有本地 DNS 也没有 Tailscale 时不应生成 nameserver-policy")
	}
}

func TestDomesticDNSIsNotRacedWithTheFallback(t *testing.T) {
	text := y.Render(Build(Options{}))
	want := "\n  nameserver:\n    - \"119.29.29.29\"\n  fallback:\n    - \"223.5.5.5\"\n  fallback-filter:\n    geoip: false\n"
	if !strings.Contains(text, want) {
		t.Errorf("核心对 nameserver 是谁先答用谁，备用只能放在 fallback：\n%s", text)
	}
	for _, key := range []string{"default-nameserver", "proxy-server-nameserver"} {
		if !strings.Contains(text, "  "+key+":\n    - \"119.29.29.29\"\n    - \"223.5.5.5\"\n") {
			t.Errorf("%s 没有 fallback，两个都要", key)
		}
	}
}

func TestCustomRules(t *testing.T) {
	rules, err := ParseCustomRules("\ufeff# 注释\r\ndomain-suffix, example.com , 代理 # 行尾说明\r\nIP-CIDR,10.1.0.0/16,DIRECT,no-resolve\r\nPROCESS-NAME,WeChat.exe,直连\r\n")
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"DOMAIN-SUFFIX,example.com,PROXY", "IP-CIDR,10.1.0.0/16,DIRECT,no-resolve", "PROCESS-NAME,WeChat.exe,DIRECT"}
	if strings.Join(rules, "|") != strings.Join(want, "|") {
		t.Fatalf("got %v", rules)
	}
	bad := map[string]string{
		"DOMAIN,example.com":                      "第 1 行",
		"\nRULE-SET,x,PROXY":                      "第 2 行",
		"DOMAIN,example.com,AUTO":                 "目标必须",
		"DOMAIN,example.com,DIRECT,no-resolve":    "多余的参数",
		"DOMAIN,,DIRECT":                          "缺少匹配值",
		"AND,((DOMAIN,x)),DIRECT":                 "不支持",
		"DOMAIN-KEYWORD,a(b,DIRECT":               "不允许的字符",
		"IP-CIDR,1.2.3.0/24,DIRECT,no-resolve,xx": "多余的参数",
	}
	for input, message := range bad {
		_, err := ParseCustomRules(input)
		if err == nil || !strings.Contains(err.Error(), message) {
			t.Errorf("%q 应报错包含 %q，实际 %v", input, message, err)
		}
	}
}

// 生成的配置必须通过真实 mihomo 的 -t 校验（与 macOS 版的测试相同）。
func TestGeneratedConfigPassesCoreValidation(t *testing.T) {
	core := testutil.RequireCore(t)
	home := testutil.CoreHome(t)
	if err := os.WriteFile(filepath.Join(home, "providers", "sub.yaml"), []byte(testutil.SampleClashSubscription), 0o600); err != nil {
		t.Fatal(err)
	}
	custom, err := ParseCustomRules("DOMAIN-SUFFIX,corp.example,DIRECT\nPROCESS-NAME,WeChat.exe,DIRECT")
	if err != nil {
		t.Fatal(err)
	}
	for _, strict := range []bool{true, false} {
		text := y.Render(Build(Options{
			ControllerPort: 19097, ControllerSecret: "abcdef123456", TUN: true, StrictRoute: strict,
			DirectHosts: []string{"sub.example.com"}, CustomRules: custom,
			LocalDNS: []string{"192.168.1.1"}, TailscaleDNS: true, MixedPort: 17890,
		}))
		path := filepath.Join(home, "config.yaml")
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		out, err := exec.Command(core, "-t", "-d", home, "-f", path).CombinedOutput()
		if err != nil {
			t.Fatalf("mihomo -t 失败（strict=%v）：%v\n%s\n配置：\n%s", strict, err, out, text)
		}
	}
	probe := y.Render(BuildProbe(19098, "abcdef"))
	path := filepath.Join(home, "probe.yaml")
	if err := os.WriteFile(path, []byte(probe), 0o600); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command(core, "-t", "-d", home, "-f", path).CombinedOutput(); err != nil {
		t.Fatalf("探测配置没有通过校验：%v\n%s", err, out)
	}
}

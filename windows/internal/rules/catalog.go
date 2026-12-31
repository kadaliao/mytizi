// Package rules 是内置域名清单，与 macOS 版的 Sources/MytiziCore/RuleCatalog.swift 保持一致
// （catalog_parity_test.go 会逐项对比，改了一边忘了另一边测试就会失败）。
//
// 全部使用 DOMAIN-SUFFIX（纯域名匹配，不依赖 DNS 解析结果）。为什么不能只靠 GEOIP,CN 兜底：
//   - 国内平台的图片/视频 CDN 会通过 HTTPDNS、多 CDN 调度返回不同地区的 IP，
//     GEOIP 判定会在 DIRECT 和代理之间漂移，表现为"接口正常、图片/视频反复失败"。
//   - 微信图片依赖自家 HTTPDNS 取 CDN 地址后按 IP 直连，必须保持直连。
//   - 飞书 API 与它的图片 CDN（feishucdn.com、byteimg.com 等）必须走同一个出口。
//   - 海外媒体（YouTube、Gemini 生成视频、Claude）在国内 DNS 污染最严重，
//     解析结果一旦被判成 CN 就会直连失败，所以用域名固定走代理。
package rules

// Group 是一组同类域名，名字只用于阅读与诊断。
type Group struct {
	Name    string
	Domains []string
}

// DirectGroups：国内平台与 CDN → 直连。
var DirectGroups = []Group{
	{"腾讯 / 微信 / QQ", []string{
		"qq.com", "qq.com.cn", "weixin.com", "wechat.com", "wechatapp.com", "weixinbridge.com",
		"qpic.cn", "qlogo.cn", "gtimg.com", "gtimg.cn", "idqqimg.com", "url.cn",
		"myqcloud.com", "qcloud.com", "tencent.com", "tencent-cloud.com", "tencentcs.com",
		"tencentyun.com", "tencentmusic.com", "tenpay.com", "weiyun.com", "foxmail.com",
		"cdn-go.cn", "sogou.com",
	}},
	{"阿里 / 淘宝 / 钉钉", []string{
		"alibaba.com", "alibabacloud.com", "alibaba-inc.com", "aliyun.com", "aliyuncs.com",
		"alicdn.com", "alipay.com", "alipayobjects.com", "taobao.com", "tmall.com",
		"tbcdn.cn", "taobaocdn.com", "mmstat.com", "1688.com", "dingtalk.com",
		"dingtalkapps.com", "aliyundrive.com", "alipan.com", "quark.cn", "uc.cn",
		"ucweb.com", "youku.com", "ykimg.com", "amap.com", "autonavi.com", "cainiao.com",
		"ele.me", "eleme.cn", "fliggy.com", "alikunlun.com", "alikunlun.net",
	}},
	{"字节 / 抖音 / 飞书", []string{
		"bytedance.com", "bytedance.net", "douyin.com", "douyinpic.com", "douyinvod.com",
		"douyincdn.com", "douyinstatic.com", "iesdouyin.com", "byteimg.com", "ibyteimg.com",
		"ibytedtos.com", "bytecdn.cn", "bytegoofy.com", "ixigua.com", "toutiao.com",
		"snssdk.com", "pstatp.com", "zijieapi.com", "zjcdn.com", "volces.com",
		"volcengine.com", "volccdn.com", "amemv.com", "jianying.com",
		"feishu.cn", "feishucdn.com", "feishupkg.com", "larksuite.com", "larkoffice.com",
		"larksuitecdn.com",
	}},
	{"百度", []string{
		"baidu.com", "bdstatic.com", "bdimg.com", "bcebos.com", "baidubce.com",
		"baidupcs.com", "baidustatic.com", "baiducontent.com",
	}},
	{"哔哩哔哩", []string{
		"bilibili.com", "bilivideo.com", "bilivideo.cn", "hdslb.com", "biliapi.net",
		"biliapi.com", "acgvideo.com", "b23.tv", "biligame.com",
	}},
	{"网易", []string{
		"163.com", "126.net", "127.net", "netease.com", "163yun.com", "netease.im",
		"kaola.com", "youdao.com",
	}},
	{"微博 / 新浪", []string{
		"weibo.com", "weibo.cn", "sinaimg.cn", "sina.com.cn", "sina.cn", "sinajs.cn", "t.cn",
	}},
	{"小红书 / 快手", []string{
		"xiaohongshu.com", "xhscdn.com", "xhslink.com",
		"kuaishou.com", "kwimgs.com", "yximgs.com", "gifshow.com", "ksapisrv.com",
		"kuaishouzt.com", "ksyun.com", "ksyuncs.com",
	}},
	{"电商 / 本地生活", []string{
		"jd.com", "360buyimg.com", "jdpay.com", "meituan.com", "meituan.net", "dianping.com",
		"dpfile.com", "sankuai.com", "pinduoduo.com", "pddpic.com", "yangkeduo.com",
		"ctrip.com", "xiaomi.com", "mi.com", "miui.com", "mi-img.com", "miwifi.com",
	}},
	{"社区 / 内容 / 视频", []string{
		"zhihu.com", "zhimg.com", "csdn.net", "csdnimg.cn",
		"cnblogs.com", "juejin.cn", "jianshu.com", "jianshu.io", "gitee.com", "oschina.net",
		"ximalaya.com", "xmcdn.com", "iqiyi.com", "qiyipic.com", "71.am", "mgtv.com",
		"hitv.com", "sohu.com", "itc.cn", "ifeng.com",
	}},
	{"手机厂商 / 运营商 / 支付", []string{
		"huawei.com", "hicloud.com", "huaweicloud.com", "dbankcdn.com", "vmall.com",
		"hihonor.com", "oppo.com", "heytapmobi.com", "vivo.com.cn",
		"10086.cn", "chinamobile.com", "10010.com", "chinaunicom.com", "189.cn", "ctyun.cn",
		"unionpay.com",
	}},
	{"国内 CDN 与云厂商", []string{
		"qiniucdn.com", "qbox.me", "qnssl.com", "qiniudn.com", "qiniu.com",
		"upyun.com", "upaiyun.com", "ucloud.cn", "chinacache.net", "chinanetcenter.com",
		"wscdns.com", "cdn20.com", "ctdns.net", "ourdvsss.com", "ourwebcdn.com",
		"ourwebpic.com", "tbcache.com", "myhuaweicloud.com",
	}},
}

// ProxyGroups：这些域名即使 GeoSite 数据库过期或 DNS 被污染也要走代理，所以排在 GEOSITE 之前。
var ProxyGroups = []Group{
	// usercontent.google.com 承载 Gemini 生成的媒体，已被 google.com 覆盖；
	// googleusercontent.com 是另一个独立域名，必须单独保留。
	{"Google / YouTube / Gemini", []string{
		"google.com", "googleapis.com", "gstatic.com", "googleusercontent.com",
		"ytimg.com", "ggpht.com", "youtube.com", "youtu.be", "googlevideo.com",
	}},
	// Claude 按来源 IP 做风控，这组域名的 UDP 还要额外拦截，见 ClaudeDomains。
	{"Claude", []string{
		"claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
		"clau.de", "claudemcpclient.com", "claudemcpcontent.com", "claude.app", "anthropic.auth0.com",
	}},
	{"OpenAI", []string{
		"openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com",
	}},
	{"开发 / 社交 / 资讯", []string{
		"github.com", "githubusercontent.com", "githubassets.com", "twitter.com", "x.com",
		"twimg.com", "t.co", "facebook.com", "fbcdn.net", "instagram.com", "whatsapp.com",
		"whatsapp.net", "telegram.org", "t.me", "telegra.ph", "wikipedia.org",
		"wikimedia.org", "reddit.com", "redd.it", "redditmedia.com", "discord.com",
		"discordapp.com", "discord.gg", "netflix.com", "nflxvideo.net", "spotify.com",
		"scdn.co",
	}},
	// 内置 GeoSite 的 geolocation-!cn 不含 gov.ua，只能落到 GEOIP 兜底：解析被污染成国内 IP 时会直连。
	{"乌克兰政府", []string{"gov.ua"}},
}

// PrivateIPv4：本地 / 内网。
var PrivateIPv4 = []string{
	"10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
	"192.168.0.0/16", "100.64.0.0/10", "224.0.0.0/4",
}

// TunRouteExclude 是不进 TUN 的地址段（tun.route-exclude-address）：Tailscale 等 VPN 的 CGNAT 段由它们自己的网卡负责。
var TunRouteExclude = []string{"100.64.0.0/10"}

// FakeIPFilter：这些域名不使用 fake-ip——时间同步、STUN、连通性检测、本地域名需要真实地址。
var FakeIPFilter = []string{
	"*.lan", "*.local", "*.localdomain", "*.home.arpa", "localhost.ptlogin2.qq.com",
	"time.*.com", "time.*.gov", "time.*.edu.cn", "ntp.*.com", "*.ntp.org.cn", "+.pool.ntp.org",
	"stun.*.*", "stun.*.*.*", "+.stun.*.*", "+.stun.*.*.*",
	"+.msftconnecttest.com", "+.msftncsi.com",
	"+.apple.com", "+.cdn-apple.com",
	"+.srv.nintendo.net", "+.stun.playstation.net", "xbox.*.microsoft.com", "+.xboxlive.com",
	// Tailscale 把自己的 socket 绑在物理网卡上，拿到 fake-ip 会直接发给网关然后黑洞。
	"+.tailscale.com", "+.tailscale.io", "+.ts.net",
}

// SnifferSkip：嗅探器不改写目标地址的域名。微信按 HTTPDNS 给出的 IP 直连，SNI/Host 只是占位。
var SnifferSkip = []string{
	"+.weixin.qq.com", "+.weixin.qq.com.cn", "+.push.apple.com",
}

// DomesticDNS 是国内 DNS，仅用于 DIRECT 流量与 GEOIP 兜底的解析。
// 只放一个：核心会同时问列表里的每一个、谁先答用谁。有的网络里 223.5.5.5 答得更快，
// 给的 CDN 节点却连不上（飞书、京东、苹果的直连全部超时），和它并列就会拿到坏地址。
var DomesticDNS = []string{"119.29.29.29"}

// DomesticFallbackDNS 是备用的国内 DNS，只在 DomesticDNS 没有给出地址时才用它的结果。
var DomesticFallbackDNS = []string{"223.5.5.5"}

// WindowsDirect 是 Windows 独有的直连域名（macOS 版没有）：
// 系统的联网检测（NCSI）测的是"本地网络能不能上网"，走代理的话节点一挂，
// 任务栏就会显示"无 Internet"，商店、Outlook 之类会跟着拒绝联网。
var WindowsDirect = []string{"msftconnecttest.com", "msftncsi.com"}

// TailscaleDNS 是 Tailscale 的 MagicDNS 地址。
const TailscaleDNS = "100.100.100.100"

// DirectDomains 返回所有直连域名（按组顺序）。
func DirectDomains() []string { return flatten(DirectGroups) }

// ProxyDomains 返回所有固定走代理的域名（按组顺序）。
func ProxyDomains() []string { return flatten(ProxyGroups) }

// ClaudeDomains 返回 Claude 的域名。mihomo 遇到出口不支持 UDP 的规则会跳过、继续往下匹配，
// 全部跳过后落到 DIRECT；订阅里不带 udp: true 的节点、HTTP 节点都不转发 UDP，于是发往 Claude
// 非 443 端口的 UDP 会直连、暴露国内 IP（443 端口有 QUIC 拦截兜底）。所以每个域名后面跟一条 UDP 拒绝。
func ClaudeDomains() []string {
	for _, g := range ProxyGroups {
		if g.Name == "Claude" {
			return g.Domains
		}
	}
	return nil
}

// LinkedinDomains 交给单独的组。LinkedIn 按访问时的来源 IP 判断地区：判成大陆就 302 到 www.linkedin.cn
// （领英职场），不缓存、不靠 cookie。走了代理也可能被跳：按延迟选出的多半是香港等近处节点，
// 其中一些出口会被 LinkedIn 判成大陆。所以用 LinkedIn 本身测速，只在不被跳转的节点里选。
// linkedin.cn / licdn.cn 是国内站，不在这里。
var LinkedinDomains = []string{"linkedin.com", "licdn.com", "lnkd.in"}

// LinkedIn 组的测速地址与期望状态码。mihomo 测速用 HEAD、不跟随跳转，
// 被判成大陆的出口拿到 302，只有 200 才算可用。
const (
	LinkedinTestURL        = "https://www.linkedin.com/"
	LinkedinExpectedStatus = "200"
)

func flatten(groups []Group) []string {
	var out []string
	for _, g := range groups {
		out = append(out, g.Domains...)
	}
	return out
}

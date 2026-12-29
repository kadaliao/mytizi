# MyTizi 设计说明

一个极简的 macOS TUN 代理客户端：粘贴一个订阅链接，点一个按钮，其余（规则、DNS、IPv6、国内 CDN）都不让用户面对。

## 1. 目标与非目标

**目标**

- 只需要一个远端订阅链接；图形界面只有「连接 / 断开」「线路」「订阅信息」「遇到问题」。
- 以 TUN 方式接管系统流量；内置 GeoIP/GeoSite 兜底；连接期间关闭 IPv6；国内常用平台及其 CDN 固定直连。
- 出问题时一键复制「运行情况 + 日志位置 + 自动结论」交给 AI 排查。
- 没连接时 Claude 不会从本机 IP 直连（macOS，见 §5 的「Claude 直连保护」）。

**非目标（v1）**

- 多订阅、多配置切换；自定义规则 UI（只有一个文本文件入口，面向高级用户）。
- 使用订阅里自带的规则/策略组（只取节点）。
- Network Extension / 系统扩展（见 §2）。
- 自动替换 App、开机自启。更新只做版本检测并打开下载页。

## 2. 关键决策

| 决策 | 选择 | 理由 |
| --- | --- | --- |
| 如何做 TUN | 内置 **mihomo** + 一次性安装的 **root LaunchDaemon helper** | 开发者账号只有 Apple Development，没有 Developer ID，Network Extension 无法分发给别人；"内置核心 + 特权 helper"是同类工具里已经被验证稳定的路线。 |
| 提权方式 | 首次连接弹**一次**管理员授权，安装 helper；之后零弹窗 | 旧方案靠 `sudo` 凭据缓存，GUI 进程没有终端，需要伪终端 + askpass 绕一圈；helper 常驻后启停都不再需要密码。 |
| 订阅格式 | **交给 mihomo 自己解析**（`file` provider） | Clash YAML、base64 链接列表、ss/vmess/vless/trojan/hysteria2… 全部支持，App 不实现任何解析；`CoreProbe` 起一个无监听端口的临时实例读出节点，和真正连接时用同一个解析器。 |
| 订阅由谁下载 | **App 下载**，mihomo 只读本地文件 | 能给出"链接失效/拿到网页/服务器拒绝"这类人话错误；能离线用缓存；避免连接时"先有鸡还是先有蛋"。 |
| DNS | `fake-ip` + TUN `dns-hijack` + **系统 DNS 指向 198.18.0.2** | 路由器 DNS 在同一网段（on-link），包不会进 TUN，必须改系统 DNS 才能保证域名规则生效。`.2` 是 mihomo fake-ip 池保留地址，不会被分配。 |
| 国内 DNS | `nameserver` 只放 **119.29.29.29**，223.5.5.5 放在 `fallback`（`fallback-filter.geoip: false`） | 核心同时问 `nameserver` 里的每一个、谁先答用谁。实测有的网络里 223.5.5.5 答得更快，给的 CDN 节点却连不上，飞书、京东、苹果的直连全部超时。主 DNS 没有给出地址时才用备用；它完全不应答时，每个域名第一次要多等约 5 秒，可能要重试一次。 |
| IPv6 | 核心 `ipv6:false`、DNS 不返回 AAAA、**helper 在系统层关闭**（带恢复） | TUN 只接管 IPv4，应用拿到 IPv6 地址会直接绕过规则（真实案例：twimg.com 解析到 IPv6 地址后绕过 TUN，连接被重置）。 |
| 与 Tailscale 等 VPN 共存 | 核心出站网卡**固定在物理默认网卡**（`interface-name`，helper 随路由表更新）；`100.64.0.0/10` 在路由层排除；Tailscale 域名不用 fake-ip | mihomo 在 macOS 上只加 1/8…128/1 子网路由，不动默认路由；别的 VPN 一开 exit node 就会把自己的 utun 排到默认路由第一位，而 `auto-detect-interface` 取的正是它，代理流量会整个被接走。Tailscale 自己把 socket 绑在物理网卡上，拿到 fake-ip 会发到网关黑洞。 |
| 没连接时的 Claude | helper 用系统防火墙 **pf** 拦掉不经 utun、发往 Anthropic 网段的连接；**默认开启**，开关在高级设置 | "核心一退出就还原网络"保证了不断网，代价是开机后还没连接、手动断开、核心崩溃的每一刻，Claude 客户端都带着登录态从本机 IP 直连。大陆 IP 直连到得了 Anthropic（实测 `api.anthropic.com` 回 403 `Request not allowed`），账号会因地区被封。规则阶梯管不到核心没在运行的时候，只有内核里的规则管得到。只拦 Anthropic 自己的网段，别的流量照旧直连，"不断网"的原则不变。 |
| 地理库 | `geoip.metadb` + `geosite.dat` **随 App 内置**，`geo-auto-update:false` | 核心首次启动联网下载会卡住/失败；用户在国内最需要它的时候恰恰下不到。 |
| 配置格式 | 自己的小型 YAML 输出器，所有字符串加引号 | 配置只写不读，不引入 YAML 库；避免 `no`/`on`/`+.lan` 被当成别的类型。 |
| 工程形态 | SwiftPM（无 xcodeproj）+ 脚本拼装 `.app` | 不需要维护 xcodeproj，命令行即可构建/测试/打包。 |

## 3. 架构

```
MyTizi.app（SwiftUI，普通用户）
 ├─ AppModel          状态机：订阅 / 连接 / 轮询 / 诊断
 ├─ MytiziCore        订阅抓取、CoreProbe、ConfigBuilder、规则目录、诊断、HelperClient/Installer
 └─ Contents/
     ├─ Helpers/mytizi-helper          ┐
     └─ Resources/core/{mihomo,        │ 首次连接时由管理员授权安装到系统目录
        geoip.metadb,geosite.dat,      │
        components.json}               ┘
                │  Unix socket /var/run/mytizi.sock（0600，属于安装者；每个连接再校验 uid）
                ▼
com.mytizi.helper（root LaunchDaemon，KeepAlive）
 ├─ CoreSupervisor    写配置 → mihomo -t 校验 → 启动 → 等控制接口 → 等 TUN 网卡 → 接管网络
 ├─ NetworkGuard      DNS / IPv6 的接管与恢复（恢复点先落盘再修改）
 ├─ DirectBlock       Claude 直连保护：加载 pf 规则、每分钟核对并自检；与核心是否在运行无关
 └─ mihomo（root，TUN）  控制接口只监听 127.0.0.1，密钥每次连接随机
```

系统位置：

| 内容 | 路径 |
| --- | --- |
| helper / plist | `/Library/PrivilegedHelperTools/com.mytizi.helper`、`/Library/LaunchDaemons/com.mytizi.helper.plist` |
| 核心、地理库、工作目录 | `/Library/Application Support/MyTizi/{bin/mihomo, core-home/}` |
| 组件清单 | `/Library/Application Support/MyTizi/components.json` |
| 网络恢复点 | `/Library/Application Support/MyTizi/network-state.json` |
| Claude 直连保护 | `/Library/Application Support/MyTizi/{direct-block.json（开关）, direct-block.pf（规则）}`；pf 锚点 `com.apple/291.MyTizi.Claude` |
| 日志（用户可读） | `/Library/Logs/MyTizi/{helper.log, mihomo.log, helper.stderr.log}`、`~/Library/Logs/MyTizi/app.log` |
| 用户设置 | `~/Library/Application Support/MyTizi/{settings.json, subscription.txt, custom-rules.txt, last-config.redacted.yaml}` |

组件是否需要更新由 `components.json`（各二进制的 SHA-256）与包内清单对比决定，而不是版本号：改了任何一个文件都会触发"更新组件"，且只弹一次授权。

## 4. 规则阶梯

先匹配先生效（实现：`ConfigBuilder.rules`，顺序由测试固定）：

1. **自定义规则**（`custom-rules.txt`，高级用户的覆盖口，带行号校验）
2. **订阅主机 DIRECT** —— 节点全挂时仍能刷新订阅
3. **内网/局域网 DIRECT**（含 Apple 推送 TCP 5223）
4. **国内平台与 CDN 域名 DIRECT**（`RuleCatalog.directGroups`，纯域名，不依赖 DNS）
5. **海外固定域名 → PROXY**（`RuleCatalog.proxyGroups`）—— 先于 GeoSite，防止数据库过期或 DNS 污染；每个域名的代理规则之前先 **REJECT 它的 UDP 443/8443**：节点支持 UDP 时代理规则会先接住 QUIC，第 6 级的通用拦截轮不到，而 UDP 目标由核心用国内 DNS 解析，被污染的域名（YouTube、Google）发出去没有回应；紧跟 **Claude 域名的 UDP REJECT**：mihomo 遇到出口不支持 UDP 的规则会跳过继续匹配、最后落到 DIRECT，订阅里不带 `udp: true` 的节点会让 Claude 的 UDP 直连、暴露国内 IP；**LinkedIn 域名**（`RuleCatalog.linkedinDomains`）走单独的 `LINKEDIN` 组，见下
6. `GEOSITE,apple@cn / microsoft@cn / cn` DIRECT → **UDP 443/8443 REJECT**（迫使 QUIC 回退 TCP）→ `GEOSITE,geolocation-!cn` PROXY
7. **`GEOIP,CN` DIRECT** —— 兜底：域名没命中任何列表时按解析出的 IP 归属判断
8. **其余 UDP** → PROXY；节点不转发 UDP 时，只有校时（123 端口）和 Apple 网段（FaceTime）直连，别的 REJECT，否则会落到 DIRECT、暴露真实 IP
9. `MATCH` → PROXY

测速地址用 `cp.cloudflare.com` 而不是常见的 `www.gstatic.com`：后者在国内有节点、被 `geosite:cn` 收录，自带国内分流的中转节点会从国内直接访问它，境外那一段断了测速照样通过。旧版本已把它写进 `settings.json`，读取设置时自动换成新地址。

为什么国内 CDN 不能只靠 `GEOIP,CN`（继承自同类工具的踩坑记录）：

- 国内平台的图片/视频 CDN 通过 HTTPDNS 和多 CDN 调度，GEOIP 判定会在 DIRECT 与代理之间漂移，表现为"接口正常、图片/视频反复失败"。
- 微信图片依赖自家 HTTPDNS 取 CDN 地址后**按 IP 直连**，SNI/Host 只是占位：嗅探器的目标改写会把请求送到别的 CDN 集群，所以 `weixin.qq.com` 在 `sniffer.skip-domain` 里。
- 飞书 API 与它的图片 CDN（`feishucdn.com`、`byteimg.com`…）必须同一出口。
- YouTube/Gemini 媒体/Claude 在国内 DNS 污染最严重，解析结果一旦被判成 CN 就直连失败，所以用域名固定走代理。

LinkedIn 为什么单独一个组：LinkedIn 按访问时的来源 IP 判断地区，判成大陆就 302 到 `www.linkedin.cn`（领英职场），不缓存、不靠 cookie。走了代理也可能被跳：AUTO 按延迟选出的多半是香港等近处节点，其中一些出口会被 LinkedIn 判成大陆。

- `LINKEDIN` 是 url-test 组，用 `https://www.linkedin.com/` 给每个节点测速，`expected-status: 200`（mihomo 测速用 HEAD、不跟随跳转，被跳转的出口拿到 302，算不可用），只在不被跳转的节点里按延迟选。
- 兜底成员 `LINKEDIN-FALLBACK`（订阅里第一个可用节点）写在 `proxies` 里，排在订阅节点前面；全部节点都不合格时 url-test 退回它，结果和没有这个组时一样。
- 几个踩过的坑：按节点名过滤可能得到空组，mihomo 的空组会塞进 `COMPATIBLE`（等于直连）；只用订阅节点时，全部不合格会退回订阅的第一个节点，那常常是"剩余流量"之类的假节点；拿 AUTO/PROXY 兜底时，写进 `proxies` 的成员会在核心启动瞬间被测一次，那时订阅还没加载，AUTO 会把 `COMPATIBLE` 缓存 10 秒（url-test 的 `singledo`），连接后头 10 秒全部流量直连。兜底组因此用不缓存结果的 `fallback` 类型。
- 已知代价：刚连上的约 10 秒内，LinkedIn 测速还没完成，访问 LinkedIn 会先走兜底节点，可能仍被跳一次；之后刷新即可。

`RuleCatalog` 的测试保证：格式合法、无重复、无被父域名覆盖的冗余项、直连与代理清单互不遮蔽、上述关键域名一定在列。

## 5. 网络接管与崩溃安全

连接成功的判据是**内核层面的证据**：控制接口应答 + `getifaddrs` 里真的出现 `198.18.0.1` 的 utun 网卡，而不是"进程起来了"。

`NetworkGuard` 的顺序约束：

1. 先对所有已启用、挂在 `enN/bridgeN` 上的网络服务做**快照**（DNS 与 IPv6 设置，手动 IPv6 连地址/前缀/路由器一起记）；
2. **恢复点写盘并 fsync**；
3. 才修改系统；中途任何一步失败，整体回滚，不留半改状态；
4. 恢复全部成功才删除恢复点，否则保留，下次 helper 启动继续重试。

触发恢复的时机：用户断开、核心**非预期退出**（立即）、helper 收到 SIGTERM（关机/卸载）、helper 启动时发现遗留恢复点（崩溃/断电后）。停止时先还原 DNS 再杀核心，避免应用解析到已无人应答的地址。连接期间每 20 秒补接管新插入的网卡（幂等，已记录的服务不会被二次快照覆盖）。

**出口固定**（`RoutingTable` + `CoreSupervisor.pinEgress`）：App 生成配置时从 `netstat -rn` 取第一条挂在 `enN/bridgeN` 上的默认路由写进 `interface-name`；helper 启动后再核对一次，之后由 `NWPathMonitor` 回调与 20 秒定时器持续核对，变了就 `PATCH /configs` 并清掉旧连接。暂时没有默认路由（离线、切换中）时不动，避免抖动。诊断报告会单独指出“另一个 VPN 接管了默认路由”（出口已固定时只是提醒）和“Tailscale 覆盖了系统 DNS”。

### Claude 直连保护（`DirectBlockSpec` + `DirectBlock`）

规则只有三行，加载在锚点 `com.apple/291.MyTizi.Claude` 里（系统自带的 `/etc/pf.conf` 已经引用了 `com.apple/*`，所以**不改 pf.conf**）：

```
table <mytizi_claude> const { 160.79.104.0/21, 2607:6bc0::/32, …, 198.51.100.1 }
pass out quick on { utun0, …, utun127 } to <mytizi_claude>
block return out quick to <mytizi_claude>
```

- **连着时没有影响**：应用拿到的是 fake-ip（不在表里），或者真实地址但包走 utun（第二行放行）；核心自己连的是节点服务器，也不在表里。
- **没连着时**：发往 Anthropic 的包只能从物理网卡出去，命中第三行。`return` 让应用立刻收到"连接被拒绝"，而不是等超时。
- **连着但规则把 Claude 判成了直连**（写错的自定义规则、UDP 漏到 DIRECT）：核心从物理网卡拨出去，同样被拒绝。
- 网段清单（`DirectBlockSpec.networks`）是 Anthropic 自己的地址段，加上 `downloads.claude.ai`、`s-cdn` / `a-cdn.anthropic.com` 所在的几个 Google 负载均衡地址。[官方文档](https://code.claude.com/docs/en/network-config)列出的 Anthropic 主机（`api.anthropic.com`、`claude.ai`、`claude.com`、`platform.claude.com`、`sso.claude.com`、`mcp-proxy.anthropic.com`、`downloads.claude.ai`、`*.claudeusercontent.com` 等）2026-12-24 逐个解析核对过，全部落在表里。规则清单里的 `anthropic.auth0.com` 不用管：那个 Auth0 租户已经不存在（返回 `Unknown host`），桌面端和 Claude Code 里都没有引用它。登录时的人机验证（`hcaptcha.com`、`challenges.cloudflare.com`）在第三方的共用地址上，按 IP 拦不了也不需要拦——`claude.ai` 被拦住后登录流程到不了那一步。Anthropic 以后新增的网段要随版本更新（规则文本变了，helper 会自动重新加载）。

生命周期与 `NetworkGuard` 相反：它不是"连接时接管、断开时还原"，而是**一直在**。

- 开关由 helper 落盘（`direct-block.json`）。helper 是开机即起的 LaunchDaemon，启动时按开关加载规则，不需要 App 运行，也不需要有人点连接。内核里的 pf 规则重启后就没了，所以每次开机都要重新加载。
- 之后每 60 秒核对一次（开机头半分钟多核对两次，系统自己也在那时加载 pf.conf）：规则不在就重新加载，pf 被关了就 `pfctl -E` 重新打开。保护关闭时一条 pfctl 都不跑。
- **自检**（`DirectBlockProbe`）：规则在不等于拦得住（别的软件可能整个替换了 pf 的主规则）。每次核对都从物理网卡向表里的文档保留地址 `198.51.100.1`（RFC 5737，不属于任何站点）发起一次 TCP 连接，立刻被拒绝才算生效；连接超时或连通就报"没有生效"；没有网络时不下结论。自检不碰 Anthropic 的地址。
- helper 收到 SIGTERM（更新组件、关机）时**不动** pf：规则留在内核里，helper 重启的间隙照样拦得住。只有用户关掉开关或卸载后台组件才清除。
- App 的角色只是同步开关：`AppModel.syncDirectBlock` 发现 helper 报告的状态与设置不一致就发一次 `setDirectBlock`。IPC 版本号没有变——旧 helper 的状态里没有 `directBlock` 字段，App 据此知道它不支持，等组件更新后再同步。

已知的边界：

- pf 是我们用 `pfctl -E` 打开的话，令牌只记在 helper 的内存里；关闭保护时归还。helper 中途重启过就不再归还，pf 保持打开到下次重启电脑（只剩系统默认规则，没有实际影响）。
- pf 原本由别的程序打开、对方后来关掉时，最长要等 60 秒才会被重新打开。
- 用户升级 App 后，要重新连接一次（更新后台组件，需要一次管理员授权）保护才开始生效。
- Windows 版没有这项保护，见 §11。

## 6. 安全模型

- helper 只服务安装它的那个用户：socket 文件 `0600` 且属于该用户，每个连接再用 `getpeereid` 校验 uid；helper 拒绝 `--owner-uid 0` 启动。
- 直连保护的请求只带一个开关；规则文本、锚点名、文件路径都编译在 helper 里，App 无法让 helper 加载任意 pf 规则。
- helper 只接受固定形状的请求；写入文件路径必须匹配 `^providers/[A-Za-z0-9._-]{1,64}$`；配置先过 `mihomo -t` 才启动。
- 核心、地理库、helper 都复制到 root 拥有的系统目录后才执行，不从用户可写位置执行。
- 安装脚本以内联方式通过 `osascript … with administrator privileges` 执行（不落临时文件，避免 TOCTOU）；安装前先校验包内文件与清单哈希一致。
- **已知的信任边界**：能以该用户身份读 App 内存/设置的进程，等价于能控制 helper 与 mihomo 控制接口（与 Clash Verge 等同类产品相同）。控制密钥每次连接随机，只存在于内存与 root 目录，不写入用户目录。
- 订阅链接（含 token）以 `0600` 存于 `settings.json`；诊断报告一律脱敏（见 §7）。

## 7. 「遇到问题 → 复制诊断信息」

目标：拿到这段文本的 AI **不需要任何背景**就能开始排查。入口：主界面底部「遇到问题」、失败卡片上的按钮、菜单栏、`⌘⇧C`；命令行 `MyTizi --diagnose [--full]`（给没有图形界面的 AI/同事）。

报告结构（`DiagnosticsReport`）：

1. **给 AI 的说明**：架构要点（TUN 地址、DNS 指向、规则顺序、日志格式 `match X using Y`）+「现象 → 可能原因」对照表；
2. **自动识别的结论**（`DiagnosticsAnalyzer`，纯函数）：组件未装/过期、核心崩溃、找不到 TUN 网卡、**另一个 TUN 抢同一地址段**、系统 DNS 未指向 TUN、**断开后 DNS 仍指向 198.18.0.2（会断网）并给出修复命令**、IPv6 仍开、系统代理指向死端口、**失效的 `/etc/resolver/*`**、**Claude 直连保护开着却没有生效**（生成报告时现做一次自检，以它为准）/ 后台组件是旧版 / 开关没同步 / 被关闭、其他代理/VPN 进程、订阅过期/流量用尽/超过 7 天未更新、**“直连正常但所有代理超时” → 节点服务器连不上**（区分 TCP 超时、端口拒绝、TLS/认证失败）、核心日志高频错误签名；
3. 当前状态、订阅（仅主机）、线路延迟；
4. **实机自检**：经真实网络栈访问国内站、国内 CDN（腾讯/阿里）、海外站（5 个探测并发执行），并对照核心日志确认**实际命中的规则与出口**，与预期不符会标出；
5. 系统网络事实（默认路由、scutil DNS、各服务 DNS/IPv6、系统代理、utun、`/etc/resolver`、冲突进程）；
6. **所有文件与日志的绝对路径 + 可直接执行的命令**（能读文件的 AI 可以自己继续查）；
7. 日志尾部：App、helper、核心的警告与错误。「完整版」另含最近 200 行连接日志（含访问过的域名，发送前请自行确认）。

脱敏（`Redactor`）：订阅链接及其 token、控制密钥按原文精确替换；`token=`/`Authorization`/`password`/协议链接/UUID 按模式替换；家目录替换为 `~`。保留域名与 IP（排查所需），摘要版不含连接日志。

## 8. 代码结构

```
Sources/
  MytiziKit/        共享：AppInfo、SystemPaths、IPC 协议、Unix socket、Shell、RotatingLog、
                    DirectBlockSpec（pf 规则文本）、DirectBlockProbe（自检）
  MytiziCore/       YAML、RuleCatalog、ConfigBuilder、SubscriptionService、CoreProbe、MihomoAPI、
                    HelperClient/Installer、SystemFacts、SelfTest、Diagnostics*、Redactor、UpdateChecker
  MytiziHelperKit/  NetworkSetup(解析)、NetworkGuard、DirectBlock、CoreSupervisor、HelperServer
  MytiziHelper/     helper 入口（LaunchDaemon）
  MyTizi/           SwiftUI：AppModel、Views、App、命令行诊断、DEBUG 快照渲染
scripts/            fetch-core.sh（拉取并校验核心/地理库）、build-app.sh、make-icon.swift
core.lock           固定的 mihomo 版本与 SHA-256
```

## 9. 验证状态（诚实版）

**已自动化验证**（`swift test`，155 项，约 8 秒）

- 配置：生成的配置通过真实 mihomo v1.19.32 的 `-t`；规则阶梯顺序、IPv6 全关、TUN/DNS 默认值。
- 订阅：本地 HTTP 服务器上的真实 `URLSession` 抓取（头部、HTTP 错误、网页、不可达）；**Clash YAML 与 base64 的 ss/trojan/vmess 列表都由真实 mihomo 解析出节点**；垃圾内容得到 0 节点。
- helper 生命周期（真实 mihomo，不开 TUN）：启动/停止/重启、**核心被 `kill -9` 后立即还原 DNS/IPv6**、先还原 DNS 再停核心、配置无效不碰网络、socket 访问控制（外来 uid 被拒）、路径穿越被拒。
- 网络接管：在有状态的 networksetup 模拟器上验证快照、回滚、崩溃后由新实例恢复、二次接管不覆盖原始值、恢复失败保留恢复点。
- Claude 直连保护：规则文本经**系统自带的 `pfctl -n`** 做语法检查（不需要 root）；在有状态的 pfctl 模拟器上验证加载、pf 已被别人打开时不重复加引用、规则被清掉或 pf 被关后自动补回、重启后由新实例按落盘的开关重新加载、网段清单变化后换掉内核里的旧规则、关闭时清规则并归还引用、pfctl 失败时的报告；自检用回环网卡上的真实套接字验证"被拒绝 / 能连通 / 没有网络"三种结论。**没有自动化覆盖**：真正以 root 往内核里加载规则——见下面的真机验证。
- 安装脚本：plist 经 `plutil -lint`；脚本语法；**把系统路径替换到临时目录后真实执行**，校验文件布局、权限与"清单最后写、最后才启动"。
- 诊断：解析器用真实机器输出做样本；脱敏不泄漏；每条自动结论都有对应测试。
- 打包：通用二进制（arm64+x86_64）、ad-hoc 签名通过 `codesign --verify`、清单哈希与包内文件逐一吻合、dmg 校验通过、App 能启动。

**真机验证**

维护者已在真机上试用，基本流程（添加订阅、连接、使用、断开）正常。以下场景还没有系统化的回归记录，改动相关代码后请按 [TESTING.md](TESTING.md) 手动验证：

- 系统层 `networksetup -setv6off/-setv6automatic` 与 DNS 设置/恢复的边界情况（手动 IPv6、多网卡、崩溃恢复）；
- **Claude 直连保护在 0.4.6 发版时还没有在真机上以 root 跑过**（开发机没有免密 sudo）。同一套做法（`com.apple/*` 下的锚点、`block return`、绑定物理网卡的自检）在维护者自用的另一个工具里长期运行，自检代码也在那条已生效的规则上验证过会得到"被拦住"；MyTizi 自己的 helper 加载规则、重启后恢复、卸载后清除这三步只在模拟的 pfctl 上测过，按 TESTING.md 第 12 项在真机上验证；
- 睡眠唤醒、Wi-Fi/有线切换；与其他 TUN 共存（必须先退出其他会开 TUN 的代理软件）；
- Intel 机器，以及全新机器上 Gatekeeper 的「仍要打开」流程。

## 10. 后续

- 联调后根据真实日志调整 DNS/嗅探细节；
- 自启动与开机自动连接（`SMAppService`）、可原地替换的签名更新（目前只检测新版本并打开下载页）；
- 订阅里的规则可选启用；多订阅；
- 「线路」自动故障转移的更多反馈（目前由 `url-test` 负责）。

## 11. Windows 版

代码在 `windows/`（Go），开发与打包说明见 [windows/README.md](../windows/README.md)。产品形态、规则阶梯、诊断报告结构与 macOS 版相同；下面只记录 Windows 上不同的地方和理由。

| 决策 | 选择 | 理由 |
| --- | --- | --- |
| 语言与界面 | Go + Wails v3（WebView2），界面是纯 HTML/CSS/JS | SwiftUI 不能在 Windows 上用；Go 能在 macOS/Linux 上交叉编译出 Windows 程序（不需要 cgo），App、服务、诊断共用一套代码；Wails v3 自带托盘与单实例。 |
| 特权组件 | Windows 服务 `MyTiziHelper`（LocalSystem，自动启动，没连接时空闲），由安装程序注册 | 对应 macOS 的 LaunchDaemon。安装时授权一次，之后 App 以普通用户身份运行、不再弹 UAC。服务没装好时 App 提供"修复后台组件"（弹一次 UAC 运行 `mytizi-service.exe install`）；服务被停止时 App 无需授权即可拉起（服务 DACL 给本机登录用户开了启动权限）。 |
| IPC | 命名管道 `\\.\pipe\MyTizi.Helper`，按行 JSON 一问一答 | 管道 DACL：SYSTEM/管理员完全控制，本机登录用户（IU）读写；客户端连接后核对管道属主必须是 SYSTEM/管理员，防止服务不在时被别的程序抢注同名管道骗取订阅。 |
| 谁生成配置 | **服务**生成；App 只发订阅原文 + 几项设置（直连主机、本地 DNS、自定义规则、测速地址、strict-route），服务逐项校验 | 核心以 SYSTEM 身份运行，能任意改配置就等于能借它读写文件（`external-ui` 之类）。Go 两端共用 `config` 包，App 侧只留一份脱敏副本。 |
| DNS 与 IPv6 | 不改系统设置，改用 mihomo 的 `tun.strict-route` | strict-route 在 Windows 上把 TUN 网卡的 DNS 设为 198.18.0.2、跃点数设为 0，并用 **WFP 动态会话**拦掉其他网卡上的 53 端口与全部 IPv6 出站。动态会话随 mihomo 进程关闭自动消失，所以没有恢复点、没有"崩溃后断网"，macOS 版的 NetworkGuard 在这里不需要。可在高级设置里关闭（"严格接管"）。 |
| TUN 协议栈 | `gvisor` | `system`/`mixed` 栈在 Windows 上会往防火墙里写一条永久入站规则，卸载后也留着。 |
| 出口网卡 | 不写 `interface-name`，交给 `auto-detect-interface` | Windows 上它按"跃点最小的默认路由"选网卡，并跳过 Wintun 这类虚拟网卡（Tailscale 也是 Wintun），exit node 抢不走核心出站。TAP 型 VPN 抢默认路由时诊断会指出。 |
| Windows 独有直连 | `msftconnecttest.com`、`msftncsi.com` | 系统联网检测走代理时，节点一挂任务栏就显示"无 Internet"，商店、Outlook 跟着拒绝联网。 |
| Tailscale | 检测到 Tailscale 网卡时，`+.ts.net` 交给 100.100.100.100 解析 | strict-route 会拦掉系统发往 Tailscale 网卡的 DNS（NRPT 规则），只有核心自己去问 MagicDNS 才问得到。 |
| 核心的生死 | 核心放进"句柄关闭即结束"的作业对象 | 服务崩溃或被强杀时核心一起结束，网卡与 WFP 规则随之消失；服务管理器 2 秒后重启服务。 |
| 系统目录 | `%ProgramData%\MyTizi`，服务启动时强制 DACL；所有者不是 SYSTEM/管理员或是联接点的目录先挪走再重建 | 普通用户可以在 ProgramData 下抢先建目录，SYSTEM 往里写日志就等于替他写任意文件。`core-home` 只有 SYSTEM/管理员可读（配置里有控制密钥），日志目录普通用户可读。 |
| 断开后 | 服务清空系统 DNS 缓存 | 连接期间缓存的都是 198.18.x.x 的 fake-ip。 |
| 分发 | NSIS 安装包，每个架构一个（x64 / arm64），没有代码签名 | Wintun 驱动必须与系统架构一致。缺 WebView2 运行时的机器由安装程序静默补装。首次运行会被 SmartScreen 拦一下。 |

**还没有的功能**：Claude 直连保护只在 macOS 版里（pf 是 macOS 的防火墙）。Windows 上对应的做法是一条不随 mihomo 进程消失的 WFP 持久过滤器，由服务加载，目前没有做；Windows 版没连接时 Claude 仍会从本机 IP 直连。

**验证状态**

- 自动化（`cd windows && go test ./...`，macOS 与 Windows CI 都跑）：配置经真实 mihomo `-t`；规则清单与 macOS 版逐项一致；订阅抓取与解析（真实 mihomo）；服务的进程管理（启停、重启换进程、核心被杀判为崩溃、非法参数进不了核心、刷新订阅不重启）；状态机（假服务 + 假控制接口）；以及除 TUN 外全部用真实组件的集成测试（服务 + IPC + 订阅 + 诊断）。
- 端到端（CI 的全新 Windows 虚拟机，`windows/e2e`）：静默安装 → 服务与目录权限 → 真实 Wintun 网卡 → 系统 DNS 返回 fake-ip、直发 8.8.8.8:53 被劫持 → 国内直连、海外经本机测试节点（对照核心日志）→ `--diagnose` 自检 → 核心被杀后网络恢复 → 服务被强杀时核心随之结束且服务自动重启 → 断开复原 → 界面截图 → 卸载后服务、文件、网卡、ProgramData 全部清理。
- 还没有人工真机试过：家用 Windows 上的睡眠唤醒、Wi-Fi/有线切换、与 Tailscale 共存、杀毒软件误报、中文系统下 `route print` 的解析、ARM 版 Windows。见 [TESTING.md](TESTING.md) 的 Windows 部分。

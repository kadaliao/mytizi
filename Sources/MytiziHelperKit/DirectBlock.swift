import Foundation
import MytiziKit

/// Claude 直连保护：把 DirectBlockSpec 里的 pf 规则加载进系统防火墙，并一直看着它。
///
/// 为什么需要：本 App 的原则是"核心一退出就把网络还原"，用户不会因此断网。代价是没连接的每一刻
/// ——开机后还没点连接、手动断开、核心崩溃——Claude 客户端都会带着登录态从本机 IP 直连。
/// 大陆 IP 直连是到得了 Anthropic 的（对方回 403），而 Anthropic 按来源 IP 做地区风控，结果是封号。
///
/// 规则生效后：
///   - 连着时没有影响：应用拿到的是 fake-ip，或者真实地址但包进了 utun；
///   - 没连着时，发往 Anthropic 的包只能从物理网卡出去，被当场拒绝；
///   - 连着但规则把 Claude 判成了直连（写错的自定义规则），核心从物理网卡拨出去，同样被拒绝。
///
/// 内核里的 pf 规则重启后就没了，所以开关落盘：helper 是开机即起的 LaunchDaemon，
/// 启动时按开关重新加载，之后定期核对规则还在、pf 还开着，并用自检确认真的拦得住。
public final class DirectBlock {
    static let pfctl = "/sbin/pfctl"

    private let statePath: String
    private let rulesPath: String
    private let runner: CommandRunner
    private let probe: () -> DirectBlockProbe.Outcome
    private let log: (String) -> Void

    /// 串行化 setEnabled / reconcile。
    private let lock = NSLock()
    /// 只保护 `cached`。status 查询很频繁，不能排在一串 pfctl 后面。
    private let cacheLock = NSLock()
    private var cached: DirectBlockStatus
    private var enabled: Bool
    /// 本进程用 `pfctl -E` 打开 pf 时拿到的引用令牌，关闭保护时归还，让 pf 回到原来的状态。
    /// 只记在内存里：helper 重启后不再归还，pf 保持打开（只剩系统默认规则，没有影响），重启电脑后复原。
    private var pfToken: String?
    private var timer: DispatchSourceTimer?
    /// 最近一次写进日志的结论，只在持有 `lock` 时读写。
    private var lastLogged: String?

    private struct Persisted: Codable { var enabled: Bool }

    public init(
        statePath: String = SystemPaths.directBlockState, rulesPath: String = SystemPaths.directBlockRules,
        runner: CommandRunner = SystemCommandRunner(),
        probe: @escaping () -> DirectBlockProbe.Outcome = { DirectBlockProbe.run(interface: RoutingTable.physicalEgress()) },
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.statePath = statePath
        self.rulesPath = rulesPath
        self.runner = runner
        self.probe = probe
        self.log = log
        let saved = FileManager.default.contents(atPath: statePath)
            .flatMap { try? JSONDecoder().decode(Persisted.self, from: $0) }
        enabled = saved?.enabled ?? false
        cached = DirectBlockStatus(enabled: enabled)
    }

    /// 绝不阻塞：返回最近一次核对的结论。
    public func status() -> DirectBlockStatus {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cached
    }

    // MARK: 开关

    /// 打开或关闭保护，立即生效。开关先落盘：即使后面的步骤失败，下次核对也会接着做。
    @discardableResult
    public func setEnabled(_ value: Bool) throws -> DirectBlockStatus {
        lock.lock(); defer { lock.unlock() }
        try write(JSONEncoder().encode(Persisted(enabled: value)), to: statePath)
        enabled = value
        log("直连保护：\(value ? "开启" : "关闭")")
        return value ? applyLocked() : removeLocked()
    }

    /// 核对一次：规则不在就重新加载，pf 被关了就重新打开，再自检。关闭着时什么都不做。
    @discardableResult
    public func reconcile() -> DirectBlockStatus {
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return status() }
        return applyLocked()
    }

    /// helper 启动时调用：立刻核对一次，之后每分钟一次。
    /// 开机时系统自己也会加载 /etc/pf.conf，所以头半分钟多核对两次。
    public func startMonitoring(queue: DispatchQueue = .global(qos: .utility)) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 60)
        timer.setEventHandler { [weak self] in self?.reconcile() }
        timer.resume()
        self.timer = timer
        for delay in [5.0, 20.0] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.reconcile() }
        }
    }

    // MARK: 加载

    private func applyLocked() -> DirectBlockStatus {
        // 1) 规则文件。内容变了（升级后网段有增减）也要重新加载。
        let wanted = DirectBlockSpec.rules()
        var reload = false
        if (try? String(contentsOfFile: rulesPath, encoding: .utf8)) != wanted {
            do {
                try write(Data(wanted.utf8), to: rulesPath)
                reload = true
            } catch {
                return finish(active: false, problem: "写入规则文件失败：\(error.localizedDescription)")
            }
        }

        // 2) 规则在不在内核里。
        if !reload {
            let shown = runner.run(Self.pfctl, ["-a", DirectBlockSpec.anchor, "-s", "rules"])
            reload = !shown.combined.contains("block return")
        }
        if reload {
            let loaded = runner.run(Self.pfctl, ["-a", DirectBlockSpec.anchor, "-f", rulesPath])
            guard loaded.succeeded else {
                return finish(active: false, problem: "加载防火墙规则失败：\(Self.brief(loaded))")
            }
            log("直连保护：已加载防火墙规则")
        }

        // 3) pf 开着没有。-E 按引用计数打开，不影响其他也在用 pf 的程序。
        let info = runner.run(Self.pfctl, ["-s", "info"])
        guard info.succeeded else {
            return finish(active: false, problem: "读取防火墙状态失败：\(Self.brief(info))")
        }
        if !info.combined.contains("Status: Enabled") {
            let opened = runner.run(Self.pfctl, ["-E"])
            guard opened.succeeded else {
                return finish(active: false, problem: "打开系统防火墙失败：\(Self.brief(opened))")
            }
            pfToken = Self.token(in: opened.combined)
            log("直连保护：已打开系统防火墙（pf）")
        }

        // 4) 自检：规则在不等于拦得住（别的软件可能整个替换了 pf 的主规则）。
        switch probe() {
        case .blocked:
            return finish(active: true, problem: nil)
        case .offline:
            return finish(active: nil, problem: nil)
        case let .notBlocked(reason):
            return finish(active: false, problem: "规则已加载，但自检没有被拦住（\(reason)）。可能有其他软件替换了系统防火墙的规则。")
        }
    }

    private func removeLocked() -> DirectBlockStatus {
        let flushed = runner.run(Self.pfctl, ["-a", DirectBlockSpec.anchor, "-F", "all"])
        try? FileManager.default.removeItem(atPath: rulesPath)
        if let token = pfToken {
            _ = runner.run(Self.pfctl, ["-X", token])
            pfToken = nil
        }
        return finish(active: nil, problem: flushed.succeeded ? nil : "清除防火墙规则失败：\(Self.brief(flushed))。重启电脑后规则会消失。")
    }

    /// 记下结论；只在结论变化时写日志，免得每分钟一行。
    /// "没有网络、测不了"不算结论：笔记本每次睡眠唤醒都会经过它，不为此来回写日志。
    private func finish(active: Bool?, problem: String?) -> DirectBlockStatus {
        let status = DirectBlockStatus(enabled: enabled, active: active, problem: problem, checkedAt: Date())
        cacheLock.lock()
        cached = status
        cacheLock.unlock()

        let verdict: String?
        if let problem {
            verdict = problem
        } else if !status.enabled {
            verdict = "已移除规则"
        } else {
            verdict = active == true ? "生效" : nil
        }
        if let verdict, verdict != lastLogged {
            lastLogged = verdict
            log("直连保护：\(verdict)")
        }
        return status
    }

    // MARK: 工具

    /// `pfctl -E` 的输出里有一行 `Token : 1234567890`。
    static func token(in output: String) -> String? {
        guard let range = output.range(of: #"Token\s*:\s*(\d+)"#, options: .regularExpression) else { return nil }
        return output[range].split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// pfctl 每次都会往 stderr 写几行与结果无关的提示，只留最后一行有内容的。
    static func brief(_ result: ShellResult) -> String {
        if result.timedOut { return "命令超时" }
        let noise = ["No ALTQ support", "ALTQ related functions", "Use of -f option", "present in the main ruleset", "See /etc/pf.conf"]
        let lines = result.combined.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in !line.isEmpty && !noise.contains { line.contains($0) } }
        return lines.last ?? "退出码 \(result.status)"
    }

    private func write(_ data: Data, to path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let temp = path + ".tmp"
        guard FileManager.default.createFile(atPath: temp, contents: data, attributes: [.posixPermissions: 0o644]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp])
        }
        if rename(temp, path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

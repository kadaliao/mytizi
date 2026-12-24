import Foundation
import XCTest
import MytiziKit
@testable import MytiziHelperKit

/// 在内存里模拟内核的 pf：锚点里加载了什么、pf 开没开、发出过哪些引用令牌。
final class FakePF: CommandRunner {
    var anchors: [String: String] = [:]
    var enabled = false
    var tokens: [String] = []
    var commands: [[String]] = []
    var failOn: (([String]) -> Bool)?
    private var nextToken: UInt64 = 17_557_441_549_811_840_000

    static let noise = "No ALTQ support in kernel\nALTQ related functions disabled\n"

    /// 重启电脑：内核里的规则和 pf 的开关都回到初始状态，磁盘上的文件不变。
    func reboot() {
        anchors = [:]
        enabled = false
        tokens = []
    }

    func ran(_ arguments: String...) -> Int { commands.filter { $0 == arguments }.count }
    func ran(flag: String) -> Int { commands.filter { $0.contains(flag) }.count }

    func run(_ executable: String, _ arguments: [String]) -> ShellResult {
        commands.append(arguments)
        XCTAssertEqual(executable, "/sbin/pfctl")
        func ok(_ stdout: String = "", _ stderr: String = "") -> ShellResult {
            ShellResult(status: 0, stdout: stdout, stderr: Self.noise + stderr, timedOut: false)
        }
        if failOn?(arguments) == true {
            return ShellResult(status: 1, stdout: "", stderr: Self.noise + "pfctl: /dev/pf: Operation not permitted\n", timedOut: false)
        }
        switch arguments {
        case ["-s", "info"]:
            return ok(enabled ? "Status: Enabled for 0 days 00:03:12           Debug: Urgent\n" : "Status: Disabled                              Debug: Urgent\n")
        case ["-E"]:
            nextToken += 1
            enabled = true
            tokens.append(String(nextToken))
            return ok("", "pf enabled\nToken : \(nextToken)\n")
        default:
            break
        }
        if arguments.count == 2, arguments[0] == "-X" {
            tokens.removeAll { $0 == arguments[1] }
            if tokens.isEmpty { enabled = false }
            return ok()
        }
        guard arguments.count >= 3, arguments[0] == "-a" else { return ShellResult(status: 1, stdout: "", stderr: "unexpected \(arguments)", timedOut: false) }
        let anchor = arguments[1]
        switch Array(arguments[2...]) {
        case ["-s", "rules"]:
            // 真实的 pfctl 会把规则展开后打印；这里只需要保留 block 那一行。
            let rules = (anchors[anchor] ?? "").split(separator: "\n").filter { $0.hasPrefix("pass") || $0.hasPrefix("block") }
            return ok(rules.joined(separator: "\n"))
        case ["-F", "all"]:
            anchors[anchor] = nil
            return ok("", "rules cleared\n")
        default:
            if arguments[2] == "-f", arguments.count == 4, let text = try? String(contentsOfFile: arguments[3], encoding: .utf8) {
                anchors[anchor] = text
                return ok("", "pfctl: Use of -f option, could result in flushing of rules\npresent in the main ruleset added by the system at startup.\nSee /etc/pf.conf for further details.\n")
            }
            return ShellResult(status: 1, stdout: "", stderr: "pfctl: cannot load \(arguments.last ?? "")", timedOut: false)
        }
    }
}

final class DirectBlockTests: XCTestCase {
    var work: URL!
    var pf: FakePF!
    var outcome: DirectBlockProbe.Outcome = .blocked
    var logLines: [String] = []

    var statePath: String { work.appendingPathComponent("support/direct-block.json").path }
    var rulesPath: String { work.appendingPathComponent("support/direct-block.pf").path }

    override func setUp() {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("block-\(UUID().uuidString.prefix(8))")
        pf = FakePF()
        outcome = .blocked
        logLines = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: work)
    }

    /// 自检的结论按 pf 的真实状态给：规则在、pf 开着才拦得住。个别测试用 `outcome` 覆盖。
    private func makeBlock() -> DirectBlock {
        DirectBlock(statePath: statePath, rulesPath: rulesPath, runner: pf, probe: { [unowned self] in
            guard outcome == .blocked else { return outcome }
            let loaded = pf.anchors[DirectBlockSpec.anchor]?.contains("block return") == true
            return loaded && pf.enabled ? .blocked : .notBlocked("自检连接超时")
        }, log: { [unowned self] in logLines.append($0) })
    }

    func testOffByDefaultAndDoesNothing() {
        let block = makeBlock()
        XCTAssertEqual(block.status(), DirectBlockStatus(enabled: false))
        XCTAssertEqual(block.reconcile().enabled, false)
        XCTAssertEqual(pf.commands, [], "没开启时一条 pfctl 都不该跑")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rulesPath))
    }

    func testEnableLoadsRulesTurnsPFOnAndRemembers() throws {
        let block = makeBlock()
        let status = try block.setEnabled(true)
        XCTAssertEqual(status.enabled, true)
        XCTAssertEqual(status.active, true)
        XCTAssertNil(status.problem)
        XCTAssertNotNil(status.checkedAt)
        XCTAssertEqual(block.status(), status, "status() 返回最近一次的结论")

        XCTAssertEqual(pf.anchors[DirectBlockSpec.anchor], DirectBlockSpec.rules(), "加载的就是规则文件的内容")
        XCTAssertEqual(try String(contentsOfFile: rulesPath, encoding: .utf8), DirectBlockSpec.rules())
        XCTAssertTrue(pf.enabled)
        XCTAssertEqual(pf.tokens.count, 1)
        XCTAssertEqual(Array(pf.anchors.keys), [DirectBlockSpec.anchor], "只动自己的锚点")
        XCTAssertTrue(try String(contentsOfFile: statePath, encoding: .utf8).contains("true"))
    }

    func testPFAlreadyEnabledByAnotherProgramIsLeftAlone() throws {
        pf.enabled = true
        pf.tokens = ["someone-else"]
        let block = makeBlock()
        XCTAssertEqual(try block.setEnabled(true).active, true)
        XCTAssertEqual(pf.ran("-E"), 0, "已经开着就不再加引用")

        try block.setEnabled(false)
        XCTAssertEqual(pf.ran(flag: "-X"), 0, "不是自己打开的，关闭时不能去关")
        XCTAssertTrue(pf.enabled)
        XCTAssertEqual(pf.tokens, ["someone-else"])
    }

    func testHealthyReconcileOnlyChecks() throws {
        let block = makeBlock()
        try block.setEnabled(true)
        pf.commands = []
        XCTAssertEqual(block.reconcile().active, true)
        XCTAssertEqual(pf.commands, [["-a", DirectBlockSpec.anchor, "-s", "rules"], ["-s", "info"]], "一切正常时只看不改")
    }

    func testReconcileRestoresFlushedRulesAndDisabledPF() throws {
        let block = makeBlock()
        try block.setEnabled(true)

        // 别的程序清掉了我们的规则，还把 pf 关了。
        pf.anchors = [:]
        pf.enabled = false
        pf.tokens = []
        let status = block.reconcile()
        XCTAssertEqual(status.active, true)
        XCTAssertEqual(pf.anchors[DirectBlockSpec.anchor], DirectBlockSpec.rules())
        XCTAssertTrue(pf.enabled)
    }

    func testRulesSurviveARebootBecauseTheSwitchIsOnDisk() throws {
        try makeBlock().setEnabled(true)
        pf.reboot()
        XCTAssertNil(pf.anchors[DirectBlockSpec.anchor], "重启后内核里没有规则")

        // helper 开机启动：新的实例，只有磁盘上的开关。
        let afterBoot = makeBlock()
        XCTAssertEqual(afterBoot.status().enabled, true)
        XCTAssertNil(afterBoot.status().active, "核对之前不下结论")
        XCTAssertEqual(afterBoot.reconcile().active, true)
        XCTAssertEqual(pf.anchors[DirectBlockSpec.anchor], DirectBlockSpec.rules())
        XCTAssertTrue(pf.enabled)
    }

    func testStartMonitoringLoadsRulesWithoutAnyRequest() throws {
        try makeBlock().setEnabled(true)
        pf.reboot()
        let block = makeBlock()
        block.startMonitoring(queue: DispatchQueue(label: "test.direct-block"))
        let deadline = Date().addingTimeInterval(3)
        while block.status().active != true, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(block.status().active, true, "开机后没有 App 来请求，规则也要自己加载")
    }

    func testDisableFlushesRemovesTheFileAndGivesPFBack() throws {
        let block = makeBlock()
        try block.setEnabled(true)
        let status = try block.setEnabled(false)
        XCTAssertEqual(status, DirectBlockStatus(enabled: false, active: nil, problem: nil, checkedAt: status.checkedAt))
        XCTAssertNil(pf.anchors[DirectBlockSpec.anchor])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rulesPath))
        XCTAssertFalse(pf.enabled, "pf 是我们打开的，关闭保护时归还引用")
        XCTAssertEqual(pf.tokens, [])
        XCTAssertTrue(try String(contentsOfFile: statePath, encoding: .utf8).contains("false"))

        pf.commands = []
        XCTAssertEqual(makeBlock().reconcile().enabled, false)
        XCTAssertEqual(pf.commands, [], "关闭后重启 helper 不会再加载")
    }

    func testUpgradedRulesAreReloadedEvenThoughOldOnesAreInPlace() throws {
        let old = "table <\(DirectBlockSpec.table)> const { 160.79.104.0/21 }\nblock return out quick to <\(DirectBlockSpec.table)>\n"
        try FileManager.default.createDirectory(at: work.appendingPathComponent("support"), withIntermediateDirectories: true)
        try old.write(toFile: rulesPath, atomically: true, encoding: .utf8)
        try #"{"enabled":true}"#.write(toFile: statePath, atomically: true, encoding: .utf8)
        pf.anchors[DirectBlockSpec.anchor] = old
        pf.enabled = true

        XCTAssertEqual(makeBlock().reconcile().active, true)
        XCTAssertEqual(pf.anchors[DirectBlockSpec.anchor], DirectBlockSpec.rules(), "网段清单变了，内核里的旧规则要换掉")
    }

    func testLoadedButNotEffectiveIsReported() throws {
        // 规则都在，但别的软件替换了 pf 的主规则，我们的锚点没有被求值。
        outcome = .notBlocked("自检连接超时")
        let status = try makeBlock().setEnabled(true)
        XCTAssertEqual(status.enabled, true)
        XCTAssertEqual(status.active, false)
        XCTAssertTrue(status.problem?.contains("自检没有被拦住") == true, status.problem ?? "nil")
        XCTAssertTrue(status.problem?.contains("自检连接超时") == true)
    }

    func testOfflineLeavesTheVerdictOpen() throws {
        outcome = .offline
        let status = try makeBlock().setEnabled(true)
        XCTAssertNil(status.active, "没有网络测不了，既不说生效也不说没生效")
        XCTAssertNil(status.problem)
        XCTAssertNotNil(pf.anchors[DirectBlockSpec.anchor], "规则照样加载")
    }

    func testPfctlFailuresAreReportedWithoutTheNoise() throws {
        pf.failOn = { $0.contains("-f") }
        let block = makeBlock()
        let status = try block.setEnabled(true)
        XCTAssertEqual(status.active, false)
        XCTAssertEqual(status.problem, "加载防火墙规则失败：pfctl: /dev/pf: Operation not permitted")
        XCTAssertFalse(pf.enabled, "规则没加载成功就不去开 pf")

        // 下一次核对接着做，不需要用户再点一次。
        pf.failOn = nil
        XCTAssertEqual(block.reconcile().active, true)

        pf.failOn = { $0 == ["-E"] }
        pf.reboot()
        XCTAssertEqual(block.reconcile().problem, "打开系统防火墙失败：pfctl: /dev/pf: Operation not permitted")
    }

    func testFailedFlushIsReportedButTheSwitchStaysOff() throws {
        let block = makeBlock()
        try block.setEnabled(true)
        pf.failOn = { $0.contains("-F") }
        let status = try block.setEnabled(false)
        XCTAssertEqual(status.enabled, false)
        XCTAssertTrue(status.problem?.contains("清除防火墙规则失败") == true)
        XCTAssertEqual(makeBlock().status().enabled, false)
    }

    func testUnwritableStateFails() {
        // 状态文件的上级是个普通文件：写不进去，开关不能假装成功。
        FileManager.default.createFile(atPath: work.path, contents: Data())
        XCTAssertThrowsError(try makeBlock().setEnabled(true))
        XCTAssertEqual(pf.commands, [])
    }

    func testLogsOnlyWhenTheVerdictChanges() throws {
        let block = makeBlock()
        try block.setEnabled(true)
        let afterEnable = logLines.count
        for _ in 0..<5 { block.reconcile() }
        XCTAssertEqual(logLines.count, afterEnable, "每分钟核对一次，结论没变就不写日志")
        XCTAssertTrue(logLines.contains("直连保护：生效"), "\(logLines)")

        // 睡眠唤醒：没网 → 有网。"测不了"不是结论，来回切换不写日志。
        for next in [DirectBlockProbe.Outcome.offline, .blocked, .offline, .blocked] {
            outcome = next
            block.reconcile()
        }
        XCTAssertEqual(logLines.count, afterEnable)
        XCTAssertEqual(block.status().active, true)

        outcome = .notBlocked("自检连接超时")
        block.reconcile()
        block.reconcile()
        XCTAssertEqual(logLines.count, afterEnable + 1)
        XCTAssertTrue(logLines.last?.contains("自检没有被拦住") == true)

        outcome = .blocked
        block.reconcile()
        XCTAssertEqual(logLines.last, "直连保护：生效", "恢复了也要留一行")
    }

    /// 用系统自带的 pfctl 跑一遍：没有 root 时它打不开 /dev/pf，什么都改不了，
    /// 正好验证真实的报错会被整理成一句话，而不是把 pfctl 的提示原样甩给用户。
    func testRealPfctlWithoutRootReportsACleanProblem() throws {
        guard getuid() != 0 else { throw XCTSkip("以 root 运行时会真的加载规则，不在自动化测试里做") }
        guard FileManager.default.isExecutableFile(atPath: DirectBlock.pfctl) else { throw XCTSkip("没有 pfctl") }
        let block = DirectBlock(statePath: statePath, rulesPath: rulesPath, runner: SystemCommandRunner(), probe: { .blocked })
        let status = try block.setEnabled(true)
        XCTAssertEqual(status.enabled, true, "开关照样记下，等有权限时接着做")
        XCTAssertEqual(status.active, false)
        XCTAssertEqual(status.problem, "加载防火墙规则失败：pfctl: /dev/pf: Permission denied")
    }

    func testTokenParsing() {
        XCTAssertEqual(DirectBlock.token(in: "No ALTQ support in kernel\npf enabled\nToken : 17557441549811840459\n"), "17557441549811840459")
        XCTAssertNil(DirectBlock.token(in: "pfctl: pf already enabled\n"))
    }
}

/// 经 helper 的请求入口打开、关闭保护。
final class DirectBlockRequestTests: XCTestCase {
    var work: URL!
    var pf: FakePF!

    override func setUp() {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("block-req-\(UUID().uuidString.prefix(8))")
        pf = FakePF()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: work)
    }

    private func makeServer(withBlock: Bool = true) -> HelperServer {
        let paths = HelperPaths(
            coreBinary: work.appendingPathComponent("mihomo").path, coreHome: work.appendingPathComponent("home").path,
            networkState: work.appendingPathComponent("state.json").path, helperLog: work.appendingPathComponent("helper.log").path,
            coreLog: work.appendingPathComponent("core.log").path, socket: work.appendingPathComponent("s.sock").path)
        let log = RotatingLog(path: paths.helperLog)
        let supervisor = CoreSupervisor(
            paths: paths, network: NetworkGuard(statePath: paths.networkState, runner: pf), log: log,
            coreLog: RotatingLog(path: paths.coreLog), egressDetector: { nil })
        let block = DirectBlock(
            statePath: work.appendingPathComponent("direct-block.json").path, rulesPath: work.appendingPathComponent("direct-block.pf").path,
            runner: pf, probe: { .blocked })
        return HelperServer(paths: paths, ownerUID: getuid(), supervisor: supervisor, directBlock: withBlock ? block : nil, log: log)
    }

    func testSetDirectBlockRoundTrip() {
        let server = makeServer()
        XCTAssertEqual(server.handle(HelperRequest(method: .status)).status?.directBlock, DirectBlockStatus(enabled: false))

        let on = server.handle(HelperRequest(method: .setDirectBlock, directBlock: true))
        XCTAssertTrue(on.ok, "\(String(describing: on.error))")
        XCTAssertEqual(on.status?.phase, .stopped, "和核心是否在运行无关")
        XCTAssertEqual(on.status?.directBlock?.enabled, true)
        XCTAssertEqual(on.status?.directBlock?.active, true)
        XCTAssertNotNil(pf.anchors[DirectBlockSpec.anchor])
        XCTAssertEqual(server.handle(HelperRequest(method: .status)).status?.directBlock?.active, true, "之后每次问状态都带着")

        let off = server.handle(HelperRequest(method: .setDirectBlock, directBlock: false))
        XCTAssertEqual(off.status?.directBlock?.enabled, false)
        XCTAssertNil(pf.anchors[DirectBlockSpec.anchor])
    }

    func testBadRequests() {
        XCTAssertEqual(makeServer().handle(HelperRequest(method: .setDirectBlock)).error?.code, "bad-request")
        let bare = makeServer(withBlock: false)
        XCTAssertEqual(bare.handle(HelperRequest(method: .setDirectBlock, directBlock: true)).error?.code, "unsupported")
        XCTAssertNil(bare.handle(HelperRequest(method: .status)).status?.directBlock)
        XCTAssertEqual(pf.commands, [])
    }

    /// 新 App 遇到旧 helper、旧 App 遇到新 helper，状态都要能读。
    func testStatusStaysCompatibleAcrossVersions() throws {
        let old = Data(#"{"phase":"running","changes":{"dnsServices":[],"ipv6Services":[]}}"#.utf8)
        XCTAssertNil(try IPCCoding.decoder.decode(HelperStatus.self, from: old).directBlock, "旧 helper 的状态里没有这一项")

        let status = HelperStatus(phase: .stopped, directBlock: DirectBlockStatus(enabled: true, active: false, problem: "x", checkedAt: Date(timeIntervalSince1970: 1_790_000_000)))
        let decoded = try IPCCoding.decoder.decode(HelperStatus.self, from: IPCCoding.encoder.encode(status))
        XCTAssertEqual(decoded, status)

        let request = try IPCCoding.decoder.decode(HelperRequest.self, from: Data(#"{"method":"status"}"#.utf8))
        XCTAssertNil(request.directBlock)
    }
}

import Darwin
import Foundation
import XCTest
@testable import MytiziKit

final class DirectBlockSpecTests: XCTestCase {
    /// 规则文本交给系统自带的 pfctl 做语法检查（-n 只解析不加载，不需要 root）。
    func testRulesPassTheRealPfctlParser() throws {
        guard FileManager.default.isExecutableFile(atPath: "/sbin/pfctl") else { throw XCTSkip("没有 /sbin/pfctl") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString.prefix(8)).rules")
        defer { try? FileManager.default.removeItem(at: file) }
        try DirectBlockSpec.rules().write(to: file, atomically: true, encoding: .utf8)
        let result = Shell.run("/sbin/pfctl", ["-n", "-f", file.path], timeout: 10)
        XCTAssertTrue(result.succeeded, result.combined)
        XCTAssertFalse(result.combined.contains("syntax error"), result.combined)

        // 反例：确认这个检查真的会拒绝写坏的规则，而不是什么都放过。
        try "block return out quick to <missing".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(Shell.run("/sbin/pfctl", ["-n", "-f", file.path], timeout: 10).succeeded)
    }

    func testTunnelsPassBeforeEverythingElseIsBlocked() throws {
        let lines = DirectBlockSpec.rules().split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("table <\(DirectBlockSpec.table)> const {"))
        XCTAssertTrue(lines[1].hasPrefix("pass out quick on {"), "放行必须排在拒绝之前，而且带 quick")
        XCTAssertEqual(lines[2], "block return out quick to <\(DirectBlockSpec.table)>", "return：应用立刻失败，而不是等超时")
        for name in ["utun0,", "utun9,", "utun127 }"] { XCTAssertTrue(lines[1].contains(name), name) }
        XCTAssertFalse(lines[1].contains("en0"), "物理网卡不能放行")
    }

    func testTableCoversAnthropicAndTheSelfTestAddress() {
        let table = DirectBlockSpec.rules().split(separator: "\n").first { $0.hasPrefix("table") }.map(String.init) ?? ""
        for network in DirectBlockSpec.networks + [DirectBlockSpec.selfTestAddress] {
            XCTAssertTrue(table.contains(network), "规则里缺少 \(network)")
        }
        XCTAssertTrue(DirectBlockSpec.networks.contains("160.79.104.0/21"), "claude.ai 与 api.anthropic.com 所在的网段")
        XCTAssertTrue(DirectBlockSpec.networks.contains("2607:6bc0::/32"))
        XCTAssertEqual(Set(DirectBlockSpec.networks).count, DirectBlockSpec.networks.count, "不重复")
    }

    func testNetworksAreValidCIDRs() {
        for network in DirectBlockSpec.networks {
            let parts = network.split(separator: "/")
            XCTAssertEqual(parts.count, 2, network)
            let family = network.contains(":") ? AF_INET6 : AF_INET
            var buffer = [UInt8](repeating: 0, count: 16)
            XCTAssertEqual(inet_pton(family, String(parts[0]), &buffer), 1, network)
            let bits = Int(parts[1]) ?? -1
            XCTAssertTrue((8...(family == AF_INET ? 32 : 128)).contains(bits), network)
        }
    }

    /// 自检地址必须是文档保留地址：不属于任何真实站点，也不是 Anthropic 的地址。
    func testSelfTestAddressIsADocumentationAddress() {
        XCTAssertTrue(DirectBlockSpec.selfTestAddress.hasPrefix("198.51.100."), "TEST-NET-2（RFC 5737）")
    }

    func testAnchorIsEvaluatedByTheStockPfConf() {
        XCTAssertTrue(DirectBlockSpec.anchor.hasPrefix("com.apple/"), "系统 pf.conf 只引用了 anchor \"com.apple/*\"")
        XCTAssertFalse(DirectBlockSpec.anchor.contains(" "))
    }
}

/// 自检的三种结论。用回环网卡上的真实套接字验证：没人监听的端口会回 RST，
/// 和 pf 的 `block return` 对连接方来说是同一个结果（ECONNREFUSED）。
final class DirectBlockProbeTests: XCTestCase {
    func testNoInterfaceMeansOffline() {
        XCTAssertEqual(DirectBlockProbe.run(interface: nil), .offline)
        XCTAssertEqual(DirectBlockProbe.run(interface: ""), .offline)
        XCTAssertEqual(DirectBlockProbe.run(interface: "en987"), .offline)
    }

    func testRefusedConnectionCountsAsBlocked() throws {
        // 绑一个端口再关掉，得到一个确定没人监听的端口。
        let (listener, port) = try Self.listen()
        close(listener)
        let started = Date()
        XCTAssertEqual(DirectBlockProbe.run(interface: "lo0", address: "127.0.0.1", port: port, timeout: 2), .blocked)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "被拒绝应当立刻返回，不等超时")
    }

    func testReachableAddressMeansNotBlocked() throws {
        let (listener, port) = try Self.listen()
        defer { close(listener) }
        guard case let .notBlocked(reason) = DirectBlockProbe.run(interface: "lo0", address: "127.0.0.1", port: port, timeout: 2) else {
            return XCTFail("能连通就说明没有被拦住")
        }
        XCTAssertTrue(reason.contains("可以连通"), reason)
    }

    func testErrorClassification() {
        XCTAssertEqual(DirectBlockProbe.classify(ECONNREFUSED), .blocked)
        XCTAssertEqual(DirectBlockProbe.classify(ENETUNREACH), .offline, "没有路由是没联网，不能说规则没生效")
        XCTAssertEqual(DirectBlockProbe.classify(ENETDOWN), .offline)
        guard case .notBlocked = DirectBlockProbe.classify(ETIMEDOUT) else { return XCTFail("超时说明包发出去了") }
        guard case .notBlocked = DirectBlockProbe.classify(EHOSTUNREACH) else { return XCTFail() }
    }

    private static func listen() throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw -> Int32 in
                guard Darwin.bind(fd, raw, length) == 0, Darwin.listen(fd, 4) == 0 else { return -1 }
                return getsockname(fd, raw, &length)
            }
        }
        guard fd >= 0, bound == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        return (fd, UInt16(bigEndian: address.sin_port))
    }
}

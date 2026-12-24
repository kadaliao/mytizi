import Darwin
import Foundation

/// Claude 直连保护的自检：从物理网卡向一个地址发起 TCP 连接，看它是不是被防火墙当场拒绝。
///
/// 套接字绑在指定网卡上（IP_BOUND_IF），不走路由表里指向 TUN 的路由，所以连接着的时候也测得出
/// "物理网卡这条路是不是被拦住了"。不需要 root，App 和 helper 都能跑。
public enum DirectBlockProbe {
    public enum Outcome: Equatable {
        /// 连接被立刻拒绝：规则在生效。
        case blocked
        /// 没有被拒绝（超时、连通或别的错误）：规则没有生效。附带原因。
        case notBlocked(String)
        /// 没有可用的物理网卡或网络，测不了。
        case offline
    }

    /// - Parameters:
    ///   - interface: 物理出口网卡，例如 en0；nil 表示当前没有默认路由。
    ///   - timeout: 规则生效时 pf 立刻拒绝，只有没生效时才会等满。
    public static func run(
        interface: String?, address: String = DirectBlockSpec.selfTestAddress, port: UInt16 = 443,
        timeout: TimeInterval = 1.5
    ) -> Outcome {
        guard let interface, !interface.isEmpty else { return .offline }
        var index = if_nametoindex(interface)
        guard index != 0 else { return .offline }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .notBlocked("创建套接字失败：\(describe(errno))") }
        defer { close(fd) }
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return .offline
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &target.sin_addr) == 1 else { return .notBlocked("自检地址无效：\(address)") }

        let connected = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return .notBlocked("自检地址可以连通") }
        let immediate = errno
        if immediate != EINPROGRESS { return classify(immediate) }

        var waiter = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&waiter, 1, Int32(timeout * 1000))
        if ready == 0 { return .notBlocked("自检连接超时") }
        if ready < 0 { return .notBlocked("自检连接失败：\(describe(errno))") }

        var pending: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length) == 0 else {
            return .notBlocked("自检连接失败：\(describe(errno))")
        }
        return pending == 0 ? .notBlocked("自检地址可以连通") : classify(pending)
    }

    static func classify(_ code: Int32) -> Outcome {
        switch code {
        case ECONNREFUSED:
            return .blocked
        case ENETDOWN, ENETUNREACH, EADDRNOTAVAIL:
            // 网卡没有地址或没有路由：还没连上网，不能据此说规则没生效。
            return .offline
        default:
            return .notBlocked("自检连接失败：\(describe(code))")
        }
    }

    private static func describe(_ code: Int32) -> String {
        "\(String(cString: strerror(code)))（errno \(code)）"
    }
}

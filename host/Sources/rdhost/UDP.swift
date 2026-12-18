import Foundation

final class UDP {
    let fd: Int32
    private var closed = false

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NSError(domain: "rdhost", code: 3, userInfo: [NSLocalizedDescriptionKey: "socket() failed"]) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var buf: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        // A short receive timeout lets the receive thread notice when the host is stopped.
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = INADDR_ANY
        let r = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else {
            throw NSError(domain: "rdhost", code: 4, userInfo: [NSLocalizedDescriptionKey: "cannot bind UDP port \(port): \(String(cString: strerror(errno)))"])
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    func send(_ d: Data, to: sockaddr_in) {
        guard !closed else { return }
        var a = to
        d.withUnsafeBytes { p in
            _ = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, p.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func recv() -> (Data, sockaddr_in)? {
        guard !closed else { return nil }
        var buf = [UInt8](repeating: 0, count: 2048)
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
        }
        guard n > 0 else { return nil }
        return (Data(buf[0..<n]), a)
    }
}

func addrString(_ a: sockaddr_in) -> String {
    var a = a
    var s = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &a.sin_addr, &s, socklen_t(INET_ADDRSTRLEN))
    return "\(String(cString: s)):\(UInt16(bigEndian: a.sin_port))"
}

#if canImport(CryptoKit) && canImport(Darwin)
import Darwin
import Foundation

final class ClusterLink {
    static let maxFrame = 96 << 20
    static let maxHandshakeFrame = 128
    static let defaultHandshakeSeconds: TimeInterval = 10
    static let firstFrameSeconds: TimeInterval = 2
    let fd: Int32
    let remote: String
    private(set) var peerID = ""
    private var channel: ClusterChannel?
    private let lock = NSLock()
    private var timeout: TimeInterval?
    private var handshakeDeadline: Date?

    init(fd: Int32, remote: String) {
        self.fd = fd
        self.remote = remote
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            Darwin.close(fd)
            closed = true
        }
    }
    private var closed = false

    static func connect(_ address: String, defaultPort: UInt16, timeout: TimeInterval = 5) throws -> ClusterLink {
        let (host, port) = parse(address, defaultPort: defaultPort)
        var hints = addrinfo(
            ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else {
            throw ClusterError.unreachable("Couldn't find \(host) on the network.")
        }
        defer { freeaddrinfo(result) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let started = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                var ready = started == 0
                if !ready && errno == EINPROGRESS {
                    var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&poller, 1, Int32(timeout * 1_000)) == 1 {
                        var failure: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length)
                        ready = failure == 0
                    }
                }
                if ready {
                    _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
                    return ClusterLink(fd: fd, remote: "\(host):\(port)")
                }
                Darwin.close(fd)
            }
            cursor = info.pointee.ai_next
        }
        throw ClusterError.unreachable("\(host):\(port) didn't answer. Is RoachNet running there with Cluster on?")
    }

    static func parse(_ address: String, defaultPort: UInt16) -> (String, UInt16) {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            return (host, rest.hasPrefix(":") ? UInt16(rest.dropFirst()) ?? defaultPort : defaultPort)
        }
        let parts = trimmed.split(separator: ":")
        if parts.count == 2, let port = UInt16(parts[1]) { return (String(parts[0]), port) }
        return (trimmed, defaultPort)
    }

    func setTimeout(_ seconds: TimeInterval) {
        timeout = seconds
        applyTimeout(seconds)
    }

    private func applyTimeout(_ seconds: TimeInterval?) {
        var value = timeval(tv_sec: 0, tv_usec: 0)
        if let seconds {
            let bounded = seconds.isFinite ? min(max(seconds, 0.001), 31_536_000) : 31_536_000
            value = timeval(tv_sec: Int(bounded), tv_usec: Int32((bounded - Double(Int(bounded))) * 1_000_000))
        }
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    private func beginHandshake() {
        handshakeDeadline = Date().addingTimeInterval(timeout ?? ClusterLink.defaultHandshakeSeconds)
    }

    private func endHandshake() {
        handshakeDeadline = nil
        applyTimeout(timeout)
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw ClusterError.unreachable("The connection to \(remote) dropped.") }
                offset += sent
            }
        }
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < count {
                if let deadline = handshakeDeadline {
                    let left = deadline.timeIntervalSinceNow
                    guard left > 0 else {
                        throw ClusterError.unreachable("\(remote) took too long over the handshake.")
                    }
                    applyTimeout(min(left, timeout ?? left))
                }
                let got = Darwin.read(fd, raw.baseAddress! + offset, count - offset)
                if got < 0 && errno == EINTR { continue }
                if got < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    if let deadline = handshakeDeadline, deadline.timeIntervalSinceNow <= 0 {
                        throw ClusterError.unreachable("\(remote) took too long over the handshake.")
                    }
                    throw ClusterError.unreachable("\(remote) stopped answering.")
                }
                guard got > 0 else { throw ClusterError.unreachable("The connection to \(remote) closed.") }
                offset += got
            }
        }
        return data
    }

    private func sendFrame(_ payload: Data) throws {
        let body: Data
        if channel != nil { body = try channel!.seal(payload) } else { body = payload }
        var length = UInt32(body.count).bigEndian
        try writeAll(Data(bytes: &length, count: 4) + body)
    }

    private func receiveFrame() throws -> Data {
        let header = try readExactly(4)
        let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian)
        guard length <= (channel == nil ? ClusterLink.maxHandshakeFrame : ClusterLink.maxFrame) else {
            throw ClusterError.protocolError("\(remote) sent a frame that is too large.")
        }
        let body = try readExactly(length)
        guard channel != nil else { return body }
        do { return try channel!.open(body) } catch {
            throw ClusterError.protocolError("A frame from \(remote) failed its integrity check.")
        }
    }

    func handshakeAsInitiator(key: ClusterKey, nodeID: Data) throws {
        beginHandshake()
        defer { endHandshake() }
        let nonce = ClusterHandshake.nonce()
        try sendFrame(ClusterHandshake.magic + nodeID + nonce)
        let reply = try receiveFrame()
        guard reply.count == 16 + 32 + 32 else {
            throw ClusterError.protocolError("\(remote) isn't a RoachNet Cluster node.")
        }
        let theirID = reply.prefix(16)
        let theirNonce = reply.dropFirst(16).prefix(32)
        let theirProof = reply.suffix(32)
        guard
            ClusterHandshake.proof(key, "responder", nonce, Data(theirNonce), nodeID, Data(theirID)) == Data(theirProof)
        else {
            throw ClusterError.wrongCluster
        }
        try sendFrame(ClusterHandshake.proof(key, "initiator", nonce, Data(theirNonce), nodeID, Data(theirID)))
        channel = ClusterChannel(key: key, initiatorNonce: nonce, responderNonce: Data(theirNonce), initiator: true)
        peerID = Data(theirID).map { String(format: "%02x", $0) }.joined()
        let (welcome, _) = try receive()
        guard welcome["ok"].truthy else { throw ClusterError.wrongCluster }
    }

    func handshakeAsResponder(key: ClusterKey, nodeID: Data) throws {
        beginHandshake()
        defer { endHandshake() }
        let handshakeEnds = handshakeDeadline
        let helloBy = Date().addingTimeInterval(ClusterLink.firstFrameSeconds)
        handshakeDeadline = handshakeEnds.map { min($0, helloBy) } ?? helloBy
        let hello = try receiveFrame()
        handshakeDeadline = handshakeEnds
        guard hello.count == 4 + 16 + 32, hello.prefix(4) == ClusterHandshake.magic else {
            throw ClusterError.protocolError("\(remote) isn't a RoachNet Cluster node.")
        }
        let theirID = Data(hello.dropFirst(4).prefix(16))
        let theirNonce = Data(hello.suffix(32))
        let nonce = ClusterHandshake.nonce()
        try sendFrame(nodeID + nonce + ClusterHandshake.proof(key, "responder", theirNonce, nonce, theirID, nodeID))
        let proof = try receiveFrame()
        guard proof == ClusterHandshake.proof(key, "initiator", theirNonce, nonce, theirID, nodeID) else {
            throw ClusterError.wrongCluster
        }
        channel = ClusterChannel(key: key, initiatorNonce: theirNonce, responderNonce: nonce, initiator: false)
        peerID = theirID.map { String(format: "%02x", $0) }.joined()
        try send(["ok": true])
    }

    func send(_ header: JSON, _ payload: Data = Data()) throws {
        let head = header.serializedData()
        var length = UInt32(head.count).bigEndian
        try sendFrame(Data(bytes: &length, count: 4) + head + payload)
    }

    func receive() throws -> (JSON, Data) {
        let frame = try receiveFrame()
        guard frame.count >= 4 else { throw ClusterError.protocolError("\(remote) sent an empty message.") }
        let length = Int(frame.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian)
        guard length <= frame.count - 4 else { throw ClusterError.protocolError("\(remote) sent a broken message.") }
        let header = (try? JSON.parse(String(decoding: frame.dropFirst(4).prefix(length), as: UTF8.self))) ?? .null
        return (header, Data(frame.dropFirst(4 + length)))
    }

    func request(_ header: JSON, _ payload: Data = Data(), timeout: TimeInterval = 300) throws -> (JSON, Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw ClusterError.unreachable("The connection to \(remote) is closed.") }
        setTimeout(timeout)
        try send(header, payload)
        let reply = try receive()
        if let message = reply.0["error"].stringValue { throw ClusterError.remote(message) }
        return reply
    }
}

final class ClusterListener {
    let fd: Int32
    let port: UInt16
    private var running = true

    init(host: String, port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClusterError.unreachable("Couldn't open the cluster port.") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr(host)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw ClusterError.unreachable("The cluster port \(port) is in use.")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.fd = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    func run(admit: @escaping (String) -> Bool, handle: @escaping (ClusterLink) -> Void) {
        let thread = Thread { [weak self] in
            while let self, self.running {
                var peer = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let client = withUnsafeMutablePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(self.fd, $0, &length) }
                }
                guard client >= 0 else { if errno == EINTR { continue } else { break } }
                let address = String(cString: inet_ntoa(peer.sin_addr))
                guard admit(address) else {
                    Darwin.close(client)
                    continue
                }
                let link = ClusterLink(fd: client, remote: address + ":\(UInt16(bigEndian: peer.sin_port))")
                Thread.detachNewThread { handle(link) }
            }
        }
        thread.name = "roachnet-cluster-listener"
        thread.start()
    }

    func stop() {
        running = false
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

struct ClusterHandshakeGate {
    static let perAddress = 4
    static let total = 32
    static let reserved = 8
    static let maxKnown = 64
    private var counts: [String: Int] = [:]
    private(set) var inFlight = 0
    private var known: [String] = []

    var knownCount: Int { known.count }
    func isKnown(_ address: String) -> Bool { known.contains(address) }

    mutating func enter(_ address: String) -> Bool {
        let places = isKnown(address) ? Self.total : Self.total - Self.reserved
        guard inFlight < places, counts[address, default: 0] < Self.perAddress else { return false }
        counts[address, default: 0] += 1
        inFlight += 1
        return true
    }

    mutating func leave(_ address: String) {
        guard let count = counts[address] else { return }
        counts[address] = count > 1 ? count - 1 : nil
        inFlight -= 1
    }

    mutating func remember(_ address: String) {
        known.removeAll { $0 == address }
        known.append(address)
        if known.count > Self.maxKnown { known.removeFirst(known.count - Self.maxKnown) }
    }

    static func address(of remote: String) -> String {
        guard let colon = remote.lastIndex(of: ":") else { return remote }
        return String(remote[..<colon])
    }
}
#endif

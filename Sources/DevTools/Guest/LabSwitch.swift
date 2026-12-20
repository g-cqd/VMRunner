import Darwin
import Foundation
import GuestConsole
import Synchronization

/// The switch of a lab network: every helper started with `--lan` sends its second card's frames here, and the switch passes
/// them on (ADR-0061). One thread, one datagram socket: the guests' frames arrive on it from many peers and leave through it.
struct LabSwitch {
    struct Statistics: Equatable, Sendable {
        var received = 0
        var unicast = 0
        var flooded = 0
        var dropped = 0
        var failedSends = 0
    }

    /// One peer, by the path it bound; the address is kept as received so a reply needs no rebuilding.
    struct Peer: Hashable, Sendable {
        var address: sockaddr_un
        var length: socklen_t

        static func == (left: Self, right: Self) -> Bool { left.path == right.path }
        func hash(into hasher: inout Hasher) { hasher.combine(path) }

        private var path: [UInt8] {
            withUnsafeBytes(of: address.sun_path) { raw in unsafe Array(raw.prefix { $0 != 0 }) }
        }
    }

    /// The switch's socket in its scratch directory.
    static let socketName = "switch.sock"
    private static func switchAddress(_ octets: ArraySlice<UInt8>) -> UInt64 { LearningSwitch<Self.Peer>.address(octets) }

    static let minimumFrame = 14
    /// A frame fits a 9000-byte jumbo MTU plus headroom.
    static let frameLimit = 65_536
    private static let stopRequested = Atomic<Bool>(false)

    let socketPath: String
    let maximumSeconds: Int

    /// Creates `directory` (mode 0700) if it is missing, and refuses one that is not this user's alone.
    static func preparePrivateDirectory(_ directory: URL) throws {
        let path = directory.path
        if !FileManager.default.fileExists(atPath: path) {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var status = stat()
        guard unsafe stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw ToolError("\(path) is not a directory")
        }
        guard status.st_uid == getuid(), status.st_mode & 0o077 == 0 else {
            throw ToolError("\(path) must belong to you alone (mode 0700); other users could reach the lab's sockets")
        }
    }

    /// Serves until `maximumSeconds` pass, or SIGINT or SIGTERM, then removes its socket. Blocks.
    func run(onListening: () -> Void = {}) throws -> Statistics {
        let descriptor = try LocalDatagramSocket.bound(at: socketPath, bufferSize: 4 << 20)
        defer {
            close(descriptor)
            _ = unsafe unlink(socketPath)
        }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = unsafe setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        Self.installSignalHandlers()
        onListening()

        var forwarding = LearningSwitch<Peer>()
        var statistics = Statistics()
        var buffer = [UInt8](repeating: 0, count: Self.frameLimit)
        let deadline = ContinuousClock.now + .seconds(maximumSeconds)
        while !Self.stopRequested.load(ordering: .relaxed), ContinuousClock.now < deadline {
            var sender = sockaddr_un()
            var senderLength = socklen_t(MemoryLayout<sockaddr_un>.size)
            let count = buffer.withUnsafeMutableBytes { frame in
                withUnsafeMutablePointer(to: &sender) { pointer in
                    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        unsafe recvfrom(descriptor, frame.baseAddress, frame.count, 0, address, &senderLength)
                    }
                }
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ToolError("the lab switch's socket failed: \(unsafe String(cString: strerror(errno)))")
            }
            statistics.received += 1
            guard count >= Self.minimumFrame else {
                statistics.dropped += 1
                continue
            }
            let destination = Self.switchAddress(buffer[0..<6])
            let source = Self.switchAddress(buffer[6..<12])
            let peer = Peer(address: sender, length: senderLength)
            switch forwarding.forward(destination: destination, source: source, from: peer) {
            case .unicast(let target):
                Self.send(buffer, count: count, to: target, on: descriptor, statistics: &statistics)
                statistics.unicast += 1
            case .flood:
                for target in forwarding.ports where target != peer {
                    Self.send(buffer, count: count, to: target, on: descriptor, statistics: &statistics)
                }
                statistics.flooded += 1
            case .drop:
                statistics.dropped += 1
            }
        }
        return statistics
    }

    private static func send(_ frame: [UInt8], count: Int, to peer: Peer, on descriptor: Int32, statistics: inout Statistics) {
        var address = peer.address
        // Non-blocking send: a stalled peer drops the frame immediately instead of blocking the switch loop.
        let sent = frame.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) { pointer in
                unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                    unsafe sendto(descriptor, bytes.baseAddress, count, MSG_DONTWAIT, target, peer.length)
                }
            }
        }
        // A full receive queue at the peer drops the frame, as a congested switch port would; the guest's TCP retransmits.
        if sent < 0 { statistics.failedSends += 1 }
    }

    private static func installSignalHandlers() {
        stopRequested.store(false, ordering: .relaxed)
        var action = sigaction()
        unsafe action.__sigaction_u.__sa_handler = { _ in Self.stopRequested.store(true, ordering: .relaxed) }
        action.sa_flags = 0  // no SA_RESTART: the blocked recvfrom must return so the loop sees the request
        unsafe sigemptyset(&action.sa_mask)
        for signalNumber in [SIGINT, SIGTERM] { _ = unsafe sigaction(signalNumber, &action, nil) }
    }
}

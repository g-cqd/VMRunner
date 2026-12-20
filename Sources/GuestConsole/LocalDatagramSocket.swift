import Foundation

/// A local (`AF_UNIX`) datagram socket for the lab network: the helper's card talks to the switch over one (ADR-0061).
///
/// A datagram socket keeps message boundaries, which is what an Ethernet frame needs, and a bound-and-connected one is the
/// shape `VZFileHandleNetworkDeviceAttachment` takes besides a socket pair.
package enum LocalDatagramSocket {
    /// A socket bound at `path`, optionally connected to `peer`, sized up to `bufferSize` for sends and up to four times that
    /// for receives (the framework asks for at least double).
    ///
    /// macOS refuses `setsockopt(SO_SNDBUF / SO_RCVBUF)` above `kern.ipc.maxsockbuf` with `ENOBUFS` and leaves the small
    /// `AF_UNIX` default untouched; we therefore step down by halves from the requested target until the kernel accepts the
    /// largest buffer it permits.
    ///
    /// Only this user's own stale socket at `path` is replaced; anything else in the way is an error, so a typo cannot delete a
    /// file. The socket is made private (mode 0600). The caller owns the descriptor.
    package static func bound(at path: String, connectedTo peer: String? = nil, bufferSize: Int) throws -> Int32 {
        try removeStaleSocket(at: path)
        let descriptor = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw ConsoleError.system(call: "socket", code: errno) }
        do {
            guard ConsoleSocket.prepare(descriptor, nonBlocking: false) else { throw ConsoleError.system(call: "fcntl", code: errno) }
            let sendTarget = Int32(clamping: bufferSize)
            let receiveTarget = Int32(
                clamping: bufferSize.multipliedReportingOverflow(by: 4).overflow ? bufferSize : bufferSize * 4)
            applyLargestBuffer(descriptor: descriptor, option: SO_SNDBUF, target: sendTarget)
            applyLargestBuffer(descriptor: descriptor, option: SO_RCVBUF, target: receiveTarget)
            let bound = try unsafe ConsoleSocket.withAddress(path) { address, length in unsafe Darwin.bind(descriptor, address, length) }
            guard bound == 0 else { throw ConsoleError.system(call: "bind", code: errno) }
            guard unsafe chmod(path, 0o600) == 0 else { throw ConsoleError.system(call: "chmod", code: errno) }
            if let peer {
                let connected = try unsafe ConsoleSocket.withAddress(peer) { address, length in
                    unsafe Darwin.connect(descriptor, address, length)
                }
                guard connected == 0 else { throw ConsoleError.system(call: "connect", code: errno) }
            }
            return descriptor
        } catch {
            close(descriptor)
            _ = unsafe unlink(path)
            throw error
        }
    }

    private static func applyLargestBuffer(descriptor: Int32, option: Int32, target: Int32) {
        let size = socklen_t(MemoryLayout<Int32>.size)
        var current = target
        while current >= 65_536 {
            // Reads one Int32 from the stack.
            if unsafe setsockopt(descriptor, SOL_SOCKET, option, &current, size) == 0 { return }
            current /= 2
        }
    }

    /// Removes a socket of this user at `path`; absent is fine, anything else is refused.
    private static func removeStaleSocket(at path: String) throws {
        var status = stat()
        guard unsafe lstat(path, &status) == 0 else {
            if errno == ENOENT { return }
            throw ConsoleError.system(call: "lstat", code: errno)
        }
        guard status.st_mode & S_IFMT == S_IFSOCK else { throw ConsoleError.notASocket(path) }
        guard status.st_uid == getuid() else { throw ConsoleError.notOwnedByUser(path) }
        guard unsafe unlink(path) == 0 else { throw ConsoleError.system(call: "unlink", code: errno) }
    }
}

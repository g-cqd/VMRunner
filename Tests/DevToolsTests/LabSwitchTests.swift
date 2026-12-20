import Foundation
import GuestConsole
import Testing
import VMHelperCore

@testable import DevTools

/// The lab network (ADR-0061): the switch's forwarding rules alone, the descriptor and plan that carry a second card, and the
/// switch itself over real local sockets.
struct LabSwitchTests {
    private typealias Switch = LearningSwitch<Int>
    private let macA = Switch.address([0x02, 0, 0, 0, 0, 0x0A])
    private let macB = Switch.address([0x02, 0, 0, 0, 0, 0x0B])
    private let macC = Switch.address([0x02, 0, 0, 0, 0, 0x0C])
    private let broadcast = Switch.address([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])

    // MARK: Forwarding rules

    @Test
    func anUnknownDestinationIsFloodedAndTheSenderIsLearned() {
        var forwarding = Switch()
        #expect(forwarding.forward(destination: macB, source: macA, from: 1) == .flood)
        #expect(forwarding.forward(destination: macA, source: macB, from: 2) == .unicast(1))
        #expect(forwarding.forward(destination: macB, source: macA, from: 1) == .unicast(2))
    }

    @Test
    func broadcastAndMulticastAlwaysFloodAndAreNeverLearnedAsASource() {
        var forwarding = Switch()
        #expect(forwarding.forward(destination: broadcast, source: macA, from: 1) == .flood)
        #expect(forwarding.forward(destination: Switch.address([0x33, 0x33, 0, 0, 0, 1]), source: macB, from: 2) == .flood)
        // A group address used as a source must not become a unicast target.
        #expect(forwarding.forward(destination: macC, source: broadcast, from: 3) == .flood)
        #expect(forwarding.forward(destination: broadcast, source: macC, from: 3) == .flood)
        #expect(forwarding.forward(destination: macA, source: macB, from: 2) == .unicast(1))
    }

    @Test
    func aDestinationOnTheArrivalPortIsDropped() {
        var forwarding = Switch()
        _ = forwarding.forward(destination: broadcast, source: macA, from: 1)
        _ = forwarding.forward(destination: broadcast, source: macB, from: 1)
        #expect(forwarding.forward(destination: macB, source: macA, from: 1) == .drop)
    }

    @Test
    func aHostThatMovesIsRelearnedOnItsNewPort() {
        var forwarding = Switch()
        _ = forwarding.forward(destination: broadcast, source: macA, from: 1)
        _ = forwarding.forward(destination: broadcast, source: macA, from: 2)
        #expect(forwarding.forward(destination: macA, source: macB, from: 3) == .unicast(2))
    }

    @Test
    func portsBeyondTheLimitAreDroppedAndTheTableStaysBounded() {
        var forwarding = Switch()
        for port in 0..<Switch.maximumPorts {
            _ = forwarding.forward(destination: broadcast, source: Switch.address([0x02, 0, 0, 0, 1, UInt8(port)]), from: port)
        }
        #expect(forwarding.ports.count == Switch.maximumPorts)
        #expect(forwarding.forward(destination: broadcast, source: macA, from: 1000) == .drop)
        #expect(forwarding.ports.count == Switch.maximumPorts)
    }

    @Test
    func theAddressIsTheSixOctetsFirstOctetMostSignificant() {
        #expect(Switch.address([0x02, 0x76, 0x6D, 0x72, 0x00, 0x01]) == 0x0276_6D72_0001)
        #expect(Switch.address([1, 2, 3, 4, 5, 6, 7, 8]) == 0x0102_0304_0506)
    }

    // MARK: Descriptor and plan

    @Test
    func aLanPlanNamesTheSwitchSocketTheHelperSocketAndTheMac() throws {
        let scratch = try GuestScratch(path: "/tmp/vmr-lan-a", workingDirectory: URL(filePath: "/"))
        var plan = GuestPlan()
        plan.lan = GuestPlan.LAN(switchDirectory: URL(filePath: "/tmp/vmr-lab"), mac: "02:76:6d:72:00:01")
        let descriptor = try plan.descriptor(
            files: NetbootFiles(directory: scratch.netbootDirectory, version: "3.24.2"), scratch: scratch)
        try descriptor.validate()
        #expect(
            descriptor.lan
                == HelperDescriptor.LAN(
                    switchSocket: "/tmp/vmr-lab/switch.sock", bindSocket: "/tmp/vmr-lan-a/guest/lan.sock", mac: "02:76:6d:72:00:01"))
        #expect(descriptor.readWritePaths.contains("/tmp/vmr-lan-a/guest/lan.sock"))
    }

    @Test(arguments: [
        "", "02:76:6d:72:00", "02:76:6d:72:00:0g", "00:76:6d:72:00:01", "03:76:6d:72:00:01", "01:00:5e:00:00:01", "02-76-6d-72-00-01",
    ])
    func aMacThatIsNotLocallyAdministeredUnicastIsRefused(_ mac: String) {
        #expect(!HelperDescriptor.LAN.isAcceptableMAC(mac), "\(mac)")
        var plan = GuestPlan()
        plan.lan = GuestPlan.LAN(switchDirectory: URL(filePath: "/tmp/vmr-lab"), mac: mac)
        #expect(throws: ToolError.self) { try plan.validate() }
    }

    @Test
    func theLanSocketsMustDifferFitAndBePlain() {
        var base = HelperDescriptor(
            name: "g", cpuCount: 1, memoryMiB: 512, boot: .init(kind: .kernel, kernel: "/tmp/k", initrd: "/tmp/i"), disks: [], network: .nat
        )
        base.lan = .init(switchSocket: "/tmp/a.sock", bindSocket: "/tmp/a.sock", mac: "02:00:00:00:00:01")
        #expect(throws: HelperFailure.self) { try base.validate() }
        base.lan = .init(switchSocket: "/tmp/" + String(repeating: "x", count: 120), bindSocket: "/tmp/b.sock", mac: "02:00:00:00:00:01")
        #expect(throws: HelperFailure.self) { try base.validate() }
        base.lan = .init(switchSocket: "/tmp/a b\n.sock", bindSocket: "/tmp/b.sock", mac: "02:00:00:00:00:01")
        #expect(throws: (any Error).self) { try base.validate() }
        base.lan = .init(switchSocket: "/tmp/a.sock", bindSocket: "/tmp/b.sock", mac: "02:00:00:00:00:01")
        #expect(throws: Never.self) { try base.validate() }
    }

    @Test
    func aSandboxedHelperRefusesALanCardInsteadOfGrantingHalfOfIt() throws {
        var descriptor = HelperDescriptor(
            name: "g", cpuCount: 1, memoryMiB: 512, boot: .init(kind: .kernel, kernel: "/tmp/k", initrd: "/tmp/i"), disks: [], network: .nat
        )
        descriptor.lan = .init(switchSocket: "/tmp/a.sock", bindSocket: "/tmp/b.sock", mac: "02:00:00:00:00:01")
        #expect(throws: HelperFailure.self) { try SandboxGrants(descriptor: descriptor, descriptorPath: nil, level: .standard) }
    }

    // MARK: The command

    /// Regression: a lint-driven refactor moved the command into its own type and, with no `commandName`, renamed it
    /// `guest-switch-command`: `vmr guest switch`, which ADR-0061 and every lab script use, did not exist, and no unit test ran the CLI.
    @Test
    func theGuestSwitchCommandIsCalledSwitch() async throws {
        let directory = URL(filePath: "/tmp/vmr-labcmd-\(UInt32.random(in: 0 ..< .max))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let help = try await VMR.vmr(["guest", "--help"], in: directory)
        #expect(help.output.contains("\n  switch "), "\(help.output)")
        #expect(!help.output.contains("guest-switch-command"))
        let switchHelp = try await VMR.vmr(["guest", "switch", "--help"], in: directory)
        #expect(switchHelp.status == 0 && switchHelp.output.contains("--directory") && switchHelp.output.contains("--max-seconds"))
    }

    @Test
    func theGuestSwitchCommandServesItsSocketAndStopsOnItsTimeLimit() async throws {
        let directory = URL(filePath: "/tmp/vmr-labrun-\(UInt32.random(in: 0 ..< .max))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let run = try await VMR.vmr(["guest", "switch", "--directory", directory.path, "--max-seconds", "2"], in: directory)
        #expect(run.status == 0, "\(run.combined)")
        #expect(run.output.contains("lab switch ended: 0 frames in"), "\(run.output)")
        // the switch removed its socket on the way out
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: LabSwitch.socketName).path))
    }

    // MARK: The switch over real sockets

    @Test
    func theSwitchFloodsABroadcastLearnsAndThenSendsUnicastOnly() async throws {
        let directory = URL(filePath: "/tmp/vmr-lab-test-\(UInt32.random(in: 0 ..< .max))")
        try LabSwitch.preparePrivateDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socketPath = directory.appending(path: LabSwitch.socketName).path
        let ready = AsyncStream<Void>.makeStream()
        let server = Task.detached {
            try LabSwitch(socketPath: socketPath, maximumSeconds: 20).run { ready.continuation.yield() }
        }
        var iterator = ready.stream.makeAsyncIterator()
        _ = await iterator.next()

        let one = try LocalDatagramEndpoint(path: directory.appending(path: "one.sock").path, switchPath: socketPath)
        let two = try LocalDatagramEndpoint(path: directory.appending(path: "two.sock").path, switchPath: socketPath)
        let three = try LocalDatagramEndpoint(path: directory.appending(path: "three.sock").path, switchPath: socketPath)
        defer {
            for endpoint in [one, two, three] { endpoint.close() }
        }

        let macOne: [UInt8] = [0x02, 0, 0, 0, 0, 1]
        let macTwo: [UInt8] = [0x02, 0, 0, 0, 0, 2]
        let broadcastFrame = Self.frame(to: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], from: macOne, payload: "hello")
        // `one` sends a broadcast while it is the only port: nobody else is there to hear it.
        one.send(broadcastFrame)
        // `three` becomes a port by sending a frame addressed to `one`; `one` is already learned, so only `one` receives it.
        three.send(Self.frame(to: macOne, from: [0x02, 0, 0, 0, 0, 3], payload: "from-three"))
        #expect(one.receive(timeout: 3).map { Array($0.suffix(10)) } == Array("from-three".utf8))
        #expect(two.receive(timeout: 1) == nil)  // `two` is not a port yet and was never a target

        // `two` joins by broadcasting: every other port (one, three) hears it, and its address is learned.
        two.send(Self.frame(to: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], from: macTwo, payload: "hi-all"))
        #expect(one.receive(timeout: 3).map { Array($0.suffix(6)) } == Array("hi-all".utf8))
        #expect(three.receive(timeout: 3).map { Array($0.suffix(6)) } == Array("hi-all".utf8))
        #expect(two.receive(timeout: 1) == nil)  // never echoed back to its sender

        // From here on `one` -> `two` is unicast: `three` hears nothing, `two` hears exactly the frame.
        one.send(Self.frame(to: macTwo, from: macOne, payload: "unicast-12"))
        #expect(two.receive(timeout: 3).map { Array($0.suffix(10)) } == Array("unicast-12".utf8))
        #expect(three.receive(timeout: 1) == nil)
        // a runt (shorter than an Ethernet header) is dropped, not forwarded
        one.send([1, 2, 3])
        #expect(two.receive(timeout: 1) == nil)
        server.cancel()
    }

    @Test
    func oversizedBufferTargetStepsDownInsteadOfLeavingTinyDefault() throws {
        let directory = URL(filePath: "/tmp/vmr-buf-test-\(UInt32.random(in: 0 ..< .max))")
        try LabSwitch.preparePrivateDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "big.sock").path
        // 64 MiB exceeds macOS kern.ipc.maxsockbuf; stepping down must still raise SO_RCVBUF well above the 2 KiB default.
        let descriptor = try LocalDatagramSocket.bound(at: path, bufferSize: 64 << 20)
        defer {
            Darwin.close(descriptor)
            _ = unsafe unlink(path)
        }
        var actualReceive: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        let status = unsafe getsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &actualReceive, &length)
        #expect(status == 0)
        #expect(actualReceive >= 262_144, "expected stepped-down SO_RCVBUF >= 256 KiB, got \(actualReceive)")
    }

    @Test
    func aStalledPeerDropsFramesWithoutBlockingOtherPortsOnTheSwitch() async throws {
        let directory = URL(filePath: "/tmp/vmr-burst-test-\(UInt32.random(in: 0 ..< .max))")
        try LabSwitch.preparePrivateDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socketPath = directory.appending(path: LabSwitch.socketName).path
        let ready = AsyncStream<Void>.makeStream()
        let server = Task.detached {
            try LabSwitch(socketPath: socketPath, maximumSeconds: 10).run { ready.continuation.yield() }
        }
        var iterator = ready.stream.makeAsyncIterator()
        _ = await iterator.next()

        let sender = try LocalDatagramEndpoint(path: directory.appending(path: "sender.sock").path, switchPath: socketPath)
        let stalled = try LocalDatagramEndpoint(path: directory.appending(path: "stalled.sock").path, switchPath: socketPath)
        let healthy = try LocalDatagramEndpoint(path: directory.appending(path: "healthy.sock").path, switchPath: socketPath)
        defer {
            for endpoint in [sender, stalled, healthy] { endpoint.close() }
        }

        let macSender: [UInt8] = [0x02, 0, 0, 0, 0, 1]
        let macStalled: [UInt8] = [0x02, 0, 0, 0, 0, 2]
        let macHealthy: [UInt8] = [0x02, 0, 0, 0, 0, 3]
        // Teach the switch every port's MAC address.
        stalled.send(Self.frame(to: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], from: macStalled, payload: "hi"))
        healthy.send(Self.frame(to: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], from: macHealthy, payload: "hi"))
        _ = healthy.receive(timeout: 2)
        // Flood the stalled peer (which never calls recv) with 1,500-byte frames to saturate its receive buffer.
        let bigPayload = String(repeating: "A", count: 1400)
        let floodFrame = Self.frame(to: macStalled, from: macSender, payload: bigPayload)
        for _ in 0..<2_000 { sender.send(floodFrame) }
        // Immediately send to the healthy peer: the switch must not be blocked on the stalled peer.
        sender.send(Self.frame(to: macHealthy, from: macSender, payload: "still-alive"))
        #expect(healthy.receive(timeout: 3).map { Array($0.suffix(11)) } == Array("still-alive".utf8))
        server.cancel()
    }

    private static func frame(to destination: [UInt8], from source: [UInt8], payload: String) -> [UInt8] {
        destination + source + [0x08, 0x00] + Array(payload.utf8)
    }
}

/// A datagram socket bound at `path` and connected to the switch, as a helper's card is.
private final class LocalDatagramEndpoint: @unchecked Sendable {  // immutable after init; the descriptor is only used from the test task
    private let descriptor: Int32
    private let path: String

    init(path: String, switchPath: String) throws {
        self.path = path
        descriptor = try LocalDatagramSocket.bound(at: path, connectedTo: switchPath, bufferSize: 1 << 20)
    }

    func send(_ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { unsafe Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
    }

    func receive(timeout seconds: Int) -> [UInt8]? {
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        _ = unsafe setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 2048)
        let count = buffer.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress, $0.count, 0) }
        return count > 0 ? Array(buffer.prefix(count)) : nil
    }

    func close() {
        Darwin.close(descriptor)
        _ = unsafe unlink(path)
    }
}

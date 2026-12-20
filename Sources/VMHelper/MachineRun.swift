import Foundation
import GuestConsole
import PrivateInterfaces
import VMHelperCore
import Virtualization

/// Boots the machine and waits until it stops, fails, receives a save/stop signal, or hits an optional time limit.
@MainActor
struct MachineRun {
    let descriptor: HelperDescriptor
    let emitter: Emitter
    /// Positive seconds to auto-stop after, or `nil` for an indefinite daemon run (e.g. a CI runner guest).
    let runSeconds: Int?
    /// Read command lines from standard input while the machine runs (`--commands`).
    var takesCommands = false
    /// Restore from `macPlatform.savedState` when the file exists instead of cold-booting.
    var restoreSavedState = false

    /// How a run ended.
    enum Outcome: Sendable {
        case guestStopped
        case failed(String)
        case timeLimit
        case saveAndStop
        case stopRequested
    }

    func run() async throws {
        guard VZVirtualMachine.isSupported else {
            throw HelperFailure.configurationRejected("virtualization is not supported on this host")
        }
        let built = try MachineConfiguration.build(descriptor, creatingVariableStore: true)
        // The host end of a file-handle network stays open until the process exits.
        _ = built.hostDescriptor

        // The console is served before the machine starts, so the first client sees the guest's first output.
        let console = try serveConsole(built)
        let network = built.networkStack.map { FilteredNetwork(stack: $0, emitter: emitter, policyPath: descriptor.networkPolicy) }
        network?.start()
        let commands = takesCommands ? readCommands(for: network) : nil
        do {
            try await runMachine(built)
        } catch {
            commands?.cancel()
            await stop(console)
            await network?.stop()
            throw error
        }
        commands?.cancel()
        await stop(console)
        await network?.stop()
    }

    private func readCommands(for network: FilteredNetwork?) -> Task<Void, Never> {
        Task { @MainActor in
            for await line in StandardInputCommands.stream() {
                switch line {
                case .command(let command):
                    if let network {
                        network.apply(command)
                    } else {
                        emitter.emit(.policy, message: "this machine has no filtered network", check: "rejected")
                    }
                case .unreadable(let reason):
                    emitter.emit(.policy, message: reason, check: "rejected")
                }
            }
        }
    }

    private func serveConsole(_ built: MachineConfiguration.Built) throws -> ConsoleBridge? {
        guard let settings = descriptor.console, let host = built.consoleDescriptor else { return nil }
        let bridge: ConsoleBridge
        do {
            bridge = try ConsoleBridge(guestDescriptor: host, socketPath: settings.socket)
        } catch {
            close(host)
            throw HelperFailure.virtualMachine("cannot serve the console on \(settings.socket): \(error)")
        }
        bridge.start()
        emitter.emit(.consoleReady, message: settings.socket)
        return bridge
    }

    private func stop(_ console: ConsoleBridge?) async {
        guard let console else { return }
        console.stop()
        await console.waitUntilFinished()
    }

    private func startVsockForwarders(for machine: VZVirtualMachine) -> [PortForwarder] {
        guard let forwards = descriptor.macPlatform?.vsockForwards, !forwards.isEmpty,
            machine.socketDevices.first is VZVirtioSocketDevice
        else { return [] }
        let box = MachineBox(machine)
        var started: [PortForwarder] = []
        for forward in forwards {
            do {
                let dir = URL(filePath: forward.socket).deletingLastPathComponent().path
                try ConsoleBridge.makePrivateDirectory(at: dir)
                let port = forward.port
                let forwarder = try PortForwarder(socketPath: forward.socket) {
                    await Self.openVsock(box: box, port: port)
                }
                forwarder.start()
                started.append(forwarder)
            } catch {
                emitter.emit(.error, message: "vsock forward port \(forward.port) failed: \(error)")
            }
        }
        return started
    }

    @MainActor
    private static func openVsock(box: MachineBox, port: UInt32) async -> PortForwarder.Channel? {
        guard let machine = box.machine, let device = machine.socketDevices.first as? VZVirtioSocketDevice else { return nil }
        return await withCheckedContinuation { continuation in
            device.connect(toPort: port) { result in
                switch result {
                case .success(let connection):
                    let duplicate = dup(connection.fileDescriptor)
                    guard duplicate >= 0 else {
                        connection.close()
                        continuation.resume(returning: nil)
                        return
                    }
                    let keeper = ConnectionKeeper(connection)
                    continuation.resume(returning: PortForwarder.Channel(descriptor: duplicate) { keeper.release() })
                case .failure:
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func buildStartOptions() throws -> VZMacOSVirtualMachineStartOptions? {
        guard descriptor.boot.kind == .macOS, let prov = descriptor.macPlatform?.provisioning else { return nil }
        let options = VZMacOSVirtualMachineStartOptions()
        if #available(macOS 27.0, *) {
            let password = try String(contentsOfFile: prov.passwordFile, encoding: .utf8)
                .trimmingCharacters(in: .newlines)
            let guestProv = VZMacGuestProvisioningOptions()
            guestProv.fullName = prov.fullName
            guestProv.username = prov.username
            guestProv.password = password
            guestProv.logsInAutomatically = prov.logsInAutomatically
            guestProv.enablesRemoteLogin = prov.enablesRemoteLogin
            try options.setGuestProvisioning(guestProv)
        }
        return options
    }

    private func installSignalSources(delegate: Delegate) -> [any DispatchSourceSignal] {
        // A signal source needs a queue: the main one keeps its handlers serialized with VZVirtualMachine.
        signal(SIGUSR1, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler { delegate.finish(.saveAndStop) }
        usr1.resume()
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { delegate.finish(.stopRequested) }
        term.resume()
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { delegate.finish(.stopRequested) }
        intr.resume()
        return [usr1, term, intr]
    }

    private func runMachine(_ built: MachineConfiguration.Built) async throws {
        let machine = VZVirtualMachine(configuration: built.configuration)
        let delegate = Delegate()
        machine.delegate = delegate

        let signals = installSignalSources(delegate: delegate)
        defer {
            for source in signals { source.cancel() }
        }

        emitter.emit(.booting)
        try await start(machine)

        let forwarders = startVsockForwarders(for: machine)
        defer {
            for forwarder in forwarders { forwarder.stop() }
        }
        emitter.emit(.running)

        let limit: Task<Void, Never>? = runSeconds.map { seconds in
            Task { @MainActor in
                // Cancelled when the machine stops first: the sleep then throws, and nothing is finished.
                guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
                delegate.finish(.timeLimit)
            }
        }
        defer { limit?.cancel() }

        try await conclude(machine, delegate: delegate, outcome: await delegate.firstOutcome())
    }

    /// Restores the saved state when asked and there is one, else boots, with the start options a macOS guest takes.
    private func start(_ machine: VZVirtualMachine) async throws {
        do {
            if restoreSavedState, let path = descriptor.macPlatform?.savedState, FileManager.default.fileExists(atPath: path) {
                try await machine.restoreMachineStateFrom(url: URL(filePath: path))
                try await machine.resume()
            } else if let options = try buildStartOptions() {
                try await machine.start(options: options)
            } else {
                try await machine.start()
            }
        } catch {
            throw HelperFailure.virtualMachine("the machine failed to start: \(error.localizedDescription)")
        }
    }

    /// Stops, saves or reports the machine as the first `outcome` says.
    private func conclude(_ machine: VZVirtualMachine, delegate: Delegate, outcome: Outcome) async throws {
        switch outcome {
        case .guestStopped:
            emitter.emit(.stopped, message: "guest")
        case .saveAndStop:
            guard let path = descriptor.macPlatform?.savedState else {
                try await machine.stop()
                emitter.emit(.stopped, message: "no savedState path")
                return
            }
            try await machine.pause()
            let compressed = try await SnapshotAndMemorySPI.saveState(of: machine, to: URL(filePath: path))
            emitter.emit(.stopped, message: compressed ? "saved compressed" : "saved")
        case .stopRequested:
            // Graceful ACPI/button request has 2 s (fitting inside `vmr guest stop`'s 5 s SIGTERM grace window)
            // before forcing `machine.stop()` and resuming the delegate wait (`machine.stop()` does not fire
            // `guestDidStop(_:)`, so `force` must also wake `firstOutcome()`).
            if (try? machine.requestStop()) == nil {
                try? await machine.stop()
            } else {
                let force = Task { @MainActor in
                    guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                    try? await machine.stop()
                    delegate.finish(.stopRequested)
                }
                _ = await delegate.firstOutcome()
                force.cancel()
            }
            emitter.emit(.stopped, message: "signal")
        case .timeLimit:
            do {
                try await machine.stop()
            } catch {
                throw HelperFailure.virtualMachine("the machine did not stop at the time limit: \(error.localizedDescription)")
            }
            emitter.emit(.stopped, message: "time limit")
        case .failed(let message):
            throw HelperFailure.virtualMachine("the machine stopped with an error: \(message)")
        }
    }

    private final class MachineBox: @unchecked Sendable {  // SAFETY: its weak reference is read on @MainActor only (openVsock)
        weak var machine: VZVirtualMachine?
        init(_ machine: VZVirtualMachine) { self.machine = machine }
    }

    private final class ConnectionKeeper: @unchecked Sendable {  // SAFETY: set at init, released once by PortForwarder's completion
        private var connection: VZVirtioSocketConnection?
        init(_ connection: VZVirtioSocketConnection) { self.connection = connection }
        func release() {
            connection?.close()
            connection = nil
        }
    }

    final class Delegate: NSObject, VZVirtualMachineDelegate, Sendable {
        private let stream: AsyncStream<Outcome>
        private let continuation: AsyncStream<Outcome>.Continuation

        override init() {
            (stream, continuation) = AsyncStream.makeStream(of: Outcome.self)
            super.init()
        }

        func firstOutcome() async -> Outcome {
            for await outcome in stream { return outcome }
            return .failed("the outcome stream ended without a result")
        }

        func finish(_ outcome: Outcome) { continuation.yield(outcome) }
        func guestDidStop(_ virtualMachine: VZVirtualMachine) { continuation.yield(.guestStopped) }
        func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
            continuation.yield(.failed(error.localizedDescription))
        }
    }
}

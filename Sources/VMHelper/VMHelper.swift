import Foundation
import VMHelperCore
import Virtualization

/// The headless helper of VMRunner: boots one Linux or macOS guest from a JSON descriptor, restores macOS IPSWs,
/// clones APFS CoW bundles, and reports structured JSON events over standard output.
///
///     VMHelper --dry-run [--descriptor PATH|-]
///     VMHelper --probe   [--descriptor PATH|-]
///     VMHelper --start   [--descriptor PATH|-] [--run-seconds N] [--no-time-limit] [--restore] [--commands]
///     VMHelper --install-macos --ipsw PATH --bundle DIR [--cpus N] [--memory-mib N] [--disk-gib N]
///     VMHelper --clone   --from DIR --to DIR
@main
struct VMHelper {
    enum Mode: String {
        case dryRun = "--dry-run"
        case probe = "--probe"
        case start = "--start"
        case installMacOS = "--install-macos"
        case clone = "--clone"
    }

    struct Arguments {
        var mode: Mode
        var descriptorPath: String?
        var runSeconds: Int?
        var takesCommands: Bool
        var restoreSavedState: Bool
        var ipswPath: String?
        var bundlePath: String?
        var fromPath: String?
        var toPath: String?
        var cpuCount: Int
        var memoryMiB: Int
        var diskGiB: Int

        static let defaultRunSeconds = 30

        init(_ arguments: [String]) throws {
            var mode: Mode?
            var path: String?
            var seconds: Int? = Self.defaultRunSeconds
            var noTimeLimit = false
            var commands = false
            var restore = false
            var ipsw: String?
            var bundle: String?
            var from: String?
            var to: String?
            var cpus = 6
            var memMiB = 10_240
            var diskGiB = 64

            var rest = arguments.makeIterator()
            while let argument = rest.next() {
                if let requested = Mode(rawValue: argument) {
                    guard mode == nil else { throw HelperFailure.usage("give exactly one mode flag") }
                    mode = requested
                } else if argument == "--descriptor" {
                    guard let value = rest.next() else { throw HelperFailure.usage("--descriptor needs a path, or - for standard input") }
                    path = value == "-" ? nil : value
                } else if argument == "--run-seconds" {
                    guard let value = rest.next(), let parsed = Int(value), parsed > 0 else {
                        throw HelperFailure.usage("--run-seconds needs a positive number")
                    }
                    seconds = parsed
                } else if argument == "--no-time-limit" {
                    noTimeLimit = true
                } else if argument == "--commands" {
                    commands = true
                } else if argument == "--restore" {
                    restore = true
                } else if argument == "--ipsw" {
                    guard let value = rest.next() else { throw HelperFailure.usage("--ipsw needs a path") }
                    ipsw = value
                } else if argument == "--bundle" {
                    guard let value = rest.next() else { throw HelperFailure.usage("--bundle needs a directory path") }
                    bundle = value
                } else if argument == "--from" {
                    guard let value = rest.next() else { throw HelperFailure.usage("--from needs a directory path") }
                    from = value
                } else if argument == "--to" {
                    guard let value = rest.next() else { throw HelperFailure.usage("--to needs a directory path") }
                    to = value
                } else if argument == "--cpus" {
                    guard let value = rest.next(), let parsed = Int(value), parsed > 0 else {
                        throw HelperFailure.usage("--cpus needs a positive integer")
                    }
                    cpus = parsed
                } else if argument == "--memory-mib" {
                    guard let value = rest.next(), let parsed = Int(value), parsed >= 1024 else {
                        throw HelperFailure.usage("--memory-mib needs at least 1024")
                    }
                    memMiB = parsed
                } else if argument == "--disk-gib" {
                    guard let value = rest.next(), let parsed = Int(value), parsed >= 16 else {
                        throw HelperFailure.usage("--disk-gib needs at least 16")
                    }
                    diskGiB = parsed
                } else {
                    throw HelperFailure.usage("unknown argument \(argument)")
                }
            }
            guard let mode else { throw HelperFailure.usage("give one mode: --dry-run, --probe, --start, --install-macos, or --clone") }
            guard !commands || (mode == .start && path != nil) else {
                throw HelperFailure.usage("--commands goes with --start and a --descriptor path: standard input carries the commands")
            }
            self.mode = mode
            descriptorPath = path
            runSeconds = noTimeLimit ? nil : seconds
            takesCommands = commands
            restoreSavedState = restore
            ipswPath = ipsw
            bundlePath = bundle
            fromPath = from
            toPath = to
            cpuCount = cpus
            memoryMiB = memMiB
            self.diskGiB = diskGiB
        }
    }

    @MainActor
    static func main() async {
        let emitter = Emitter()
        let status: Int32
        do {
            status = try await run(Arguments(Array(CommandLine.arguments.dropFirst())), emitter)
        } catch let failure as HelperFailure {
            emitter.emit(.error, message: failure.message)
            status = failure.exitStatus
        } catch {
            emitter.emit(.error, message: "\(error)")
            status = HelperFailure.virtualMachine("").exitStatus
        }
        exit(status)
    }

    @MainActor
    private static func run(_ arguments: Arguments, _ emitter: Emitter) async throws -> Int32 {
        switch arguments.mode {
        case .installMacOS:
            guard let ipsw = arguments.ipswPath, let bundle = arguments.bundlePath else {
                throw HelperFailure.usage("--install-macos requires --ipsw and --bundle")
            }
            try await MacOSInstaller.install(
                ipswPath: ipsw, bundlePath: bundle, cpuCount: arguments.cpuCount,
                memoryMiB: arguments.memoryMiB, diskGiB: arguments.diskGiB, emitter: emitter)
        case .clone:
            guard let from = arguments.fromPath, let to = arguments.toPath else {
                throw HelperFailure.usage("--clone requires --from and --to")
            }
            try MacOSInstaller.clone(from: from, to: to, emitter: emitter)
        case .probe:
            let descriptor = try readDescriptor(at: arguments.descriptorPath).canonicalized()
            Probe(descriptor: descriptor, emitter: emitter).run()
        case .dryRun:
            let descriptor = try readDescriptor(at: arguments.descriptorPath).canonicalized()
            let built = try MachineConfiguration.build(descriptor, creatingVariableStore: false)
            built.release()
            emitter.emit(.validated)
        case .start:
            let descriptor = try readDescriptor(at: arguments.descriptorPath).canonicalized()
            var run = MachineRun(
                descriptor: descriptor, emitter: emitter, runSeconds: arguments.runSeconds,
                takesCommands: arguments.takesCommands, restoreSavedState: arguments.restoreSavedState)
            run.takesCommands = arguments.takesCommands
            try await run.run()
        }
        return 0
    }

    private static func readDescriptor(at path: String?) throws -> HelperDescriptor {
        let data: Data
        if let path {
            guard let contents = FileManager.default.contents(atPath: path) else {
                throw HelperFailure.missingFile("cannot read the descriptor \(path)")
            }
            data = contents
        } else {
            data = (try? FileHandle.standardInput.readToEnd()) ?? Data()
        }
        return try HelperDescriptor.parse(data)
    }
}

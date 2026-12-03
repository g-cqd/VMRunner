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
            var parsed = Parsed()
            var rest = arguments.makeIterator()
            while let argument = rest.next() {
                try parsed.take(argument, from: &rest)
            }
            guard let mode = parsed.mode else {
                throw HelperFailure.usage("give one mode: --dry-run, --probe, --start, --install-macos, or --clone")
            }
            guard !parsed.commands || (mode == .start && parsed.descriptor != nil) else {
                throw HelperFailure.usage("--commands goes with --start and a --descriptor path: standard input carries the commands")
            }
            self.mode = mode
            descriptorPath = parsed.descriptor
            runSeconds = parsed.noTimeLimit ? nil : parsed.runSeconds
            takesCommands = parsed.commands
            restoreSavedState = parsed.restore
            ipswPath = parsed.ipsw
            bundlePath = parsed.bundle
            fromPath = parsed.from
            toPath = parsed.to
            cpuCount = parsed.cpus
            memoryMiB = parsed.memoryMiB
            diskGiB = parsed.diskGiB
        }

        /// The flags as they are read, each kind of option by a table: a switch, a path, a number with a floor.
        private struct Parsed {
            var mode: Mode?
            var descriptor: String?
            var runSeconds = Arguments.defaultRunSeconds
            var noTimeLimit = false
            var commands = false
            var restore = false
            var ipsw: String?
            var bundle: String?
            var from: String?
            var to: String?
            var cpus = 6
            var memoryMiB = 10_240
            var diskGiB = 64

            /// A number option: where it goes, its floor, and what its error says it needs.
            private struct Number {
                let field: WritableKeyPath<Parsed, Int>
                let least: Int
                let needs: String
            }

            // Computed, not stored: key paths are not Sendable, and the tables are read once per argument.
            private static var switches: [String: WritableKeyPath<Self, Bool>] {
                ["--no-time-limit": \.noTimeLimit, "--commands": \.commands, "--restore": \.restore]
            }
            private static var paths: [String: (field: WritableKeyPath<Self, String?>, needs: String)] {
                [
                    "--ipsw": (\.ipsw, "a path"), "--bundle": (\.bundle, "a directory path"),
                    "--from": (\.from, "a directory path"), "--to": (\.to, "a directory path"),
                ]
            }
            private static var numbers: [String: Number] {
                [
                    "--run-seconds": Number(field: \.runSeconds, least: 1, needs: "a positive number"),
                    "--cpus": Number(field: \.cpus, least: 1, needs: "a positive integer"),
                    "--memory-mib": Number(field: \.memoryMiB, least: 1_024, needs: "at least 1024"),
                    "--disk-gib": Number(field: \.diskGiB, least: 16, needs: "at least 16"),
                ]
            }

            mutating func take(_ argument: String, from rest: inout IndexingIterator<[String]>) throws {
                if let requested = Mode(rawValue: argument) {
                    guard mode == nil else { throw HelperFailure.usage("give exactly one mode flag") }
                    mode = requested
                } else if argument == "--descriptor" {
                    guard let value = rest.next() else {
                        throw HelperFailure.usage("--descriptor needs a path, or - for standard input")
                    }
                    descriptor = value == "-" ? nil : value
                } else if let field = Self.switches[argument] {
                    self[keyPath: field] = true
                } else if let path = Self.paths[argument] {
                    guard let value = rest.next() else { throw HelperFailure.usage("\(argument) needs \(path.needs)") }
                    self[keyPath: path.field] = value
                } else if let number = Self.numbers[argument] {
                    guard let value = rest.next(), let parsed = Int(value), parsed >= number.least else {
                        throw HelperFailure.usage("\(argument) needs \(number.needs)")
                    }
                    self[keyPath: number.field] = parsed
                } else {
                    throw HelperFailure.usage("unknown argument \(argument)")
                }
            }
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

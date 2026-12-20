import ArgumentParser
import Foundation
import GuestConsole
import VMHelperCore

struct GuestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guest",
        abstract: "Run a small Linux guest in a scratch directory and act on it through its console.",
        discussion: """
            The real-guest runs of CONTRIBUTING.md and the first piece of the automation server (roadmap 0005): `fetch` downloads \
            Alpine's netboot image, `start` boots it with 2 CPUs and 2 GiB at most behind a console socket, `exec` and `console` \
            act on the guest through that socket, and `stop` ends it. Everything is under the --directory you give, which is \
            never your Library. `start` boots a virtual machine: agents run it only when the owner has authorised real-guest \
            runs for the session.
            """,
        subcommands: [Fetch.self, Start.self, GuestSwitchCommand.self, Exec.self, Console.self, Policy.self, Flows.self, Stop.self]
    )

    /// `--directory`, shared by the commands that work on a scratch directory.
    struct DirectoryOptions: ParsableArguments {
        @Option(name: .long, help: ArgumentHelp("The scratch directory (never inside your Library).", valueName: "dir"))
        var directory: String

        func scratch() throws -> GuestScratch {
            try GuestScratch(path: directory, workingDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        }
    }

    struct Fetch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download a guest image into an empty scratch directory.",
            subcommands: [AlpineNetbootCommand.self]
        )
    }

    struct AlpineNetbootCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "alpine-netboot",
            abstract: "Download, check and unpack the newest signed Alpine aarch64 netboot image.",
            discussion: """
                From https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/ over https: the newest release that \
                has a .asc signature, checked against its .sha256 and, when gpg is installed, against Alpine's release key \
                (fetched from alpinelinux.org and accepted only with the fingerprint \(AlpineNetboot.keyFingerprint)). The \
                archive is listed before it is unpacked and refused if it holds anything but plain files inside the target. \
                Yields netboot/vmlinuz-virt, netboot/Image-virt (the kernel the framework boots), netboot/initramfs-virt and \
                netboot/modloop-virt. The directory must be new or empty.
                """
        )

        @OptionGroup var target: DirectoryOptions

        func run() async throws {
            try await perform {
                _ = try await NetbootFetch(scratch: target.scratch()).run()
                return 0
            }
        }
    }

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "START A VIRTUAL MACHINE from the fetched image and wait for its console prompt.",
            discussion: """
                Writes a descriptor (kernel, initramfs, NAT, a console socket), builds and signs the headless helper, starts it \
                detached with a pid file and a log under DIR/guest, and waits until the console shows a prompt. The helper stops \
                the machine after --max-seconds whatever happens. Only the repository owner, or an agent the owner has \
                authorised for the session, runs this.
                """
        )

        @OptionGroup var project: ProjectOptions
        @OptionGroup var target: DirectoryOptions

        @Option(name: .long, help: ArgumentHelp("Processors for the guest (1 or 2).", valueName: "n"))
        var cpus = 2

        @Option(name: .long, help: ArgumentHelp("Memory for the guest in MiB (512 to 2048).", valueName: "mib"))
        var memoryMib = 2_048

        @Option(name: .long, help: ArgumentHelp("Hard limit on the machine's run time, in seconds.", valueName: "seconds"))
        var maxSeconds = GuestPlan.defaultMaximumSeconds

        @Option(name: .long, help: ArgumentHelp("How long to wait for the machine and its prompt, in seconds.", valueName: "seconds"))
        var bootTimeout = 180

        @Option(
            name: .long,
            help: ArgumentHelp("The kernel command line (default: console=hvc0 ip=dhcp and the release's repository).", valueName: "line"))
        var commandLine: String?

        @Option(
            name: .long, help: ArgumentHelp("The helper's build configuration: debug or release.", valueName: "configuration"),
            transform: { text in
                guard let value = AppBundler.Configuration(rawValue: text) else {
                    throw ValidationError("'\(text)' is not debug or release")
                }
                return value
            })
        var configuration = AppBundler.Configuration.release

        @Option(name: .long, help: ArgumentHelp("A helper binary built already, signed here instead of building one.", valueName: "path"))
        var helper: String?

        @Option(
            name: .long,
            help: ArgumentHelp(
                "The guest's network: nat (the framework's) or filtered (the app's, judged by a policy).", valueName: "mode"),
            transform: { text in
                guard let value = HelperDescriptor.Network(rawValue: text), value == .nat || value == .filtered else {
                    throw ValidationError("'\(text)' is not nat or filtered")
                }
                return value
            })
        var net = HelperDescriptor.Network.nat

        @Option(
            name: .long,
            help: ArgumentHelp("With --net filtered: the network policy as JSON (default: the default policy).", valueName: "file"))
        var policy: String?

        @Option(
            name: .long, help: ArgumentHelp("With --net filtered: what a denied TCP connection sees: reset or drop.", valueName: "action"),
            transform: { text in
                guard let value = HelperDescriptor.DenyAction(rawValue: text) else {
                    throw ValidationError("'\(text)' is not reset or drop")
                }
                return value
            })
        var denyAction = HelperDescriptor.DenyAction.reset

        @Option(
            name: .long,
            help: ArgumentHelp(
                "Add a second card on the lab switch started in this directory (`vmr guest switch`); needs --lan-mac.", valueName: "dir"))
        var lan: String?

        @Option(name: .long, help: ArgumentHelp("With --lan: the second card's MAC address, such as 02:76:6d:72:00:01.", valueName: "mac"))
        var lanMac: String?

        func run() async throws {
            try await perform {
                var plan = GuestPlan(cpuCount: cpus, memoryMiB: memoryMib, commandLine: commandLine)
                switch (lan, lanMac) {
                case (nil, nil): break
                case (let directory?, let mac?):
                    let switchScratch = try GuestScratch(path: directory, workingDirectory: project.workingDirectory())
                    plan.lan = GuestPlan.LAN(switchDirectory: switchScratch.root, mac: mac.lowercased())
                default: throw ToolError.usage("--lan and --lan-mac go together")
                }
                plan.network = net
                plan.denyAction = denyAction
                plan.policyFile = policy.map { URL(fileURLWithPath: $0, relativeTo: project.workingDirectory()).standardizedFileURL }
                var start = GuestStart(scratch: try target.scratch(), plan: plan, root: try project.packageRoot())
                start.configuration = configuration
                start.prebuilt = helper.map { URL(fileURLWithPath: $0, relativeTo: project.workingDirectory()).standardizedFileURL }
                start.maximumSeconds = maxSeconds
                start.bootTimeout = .seconds(bootTimeout)
                return try await start.run()
            }
        }
    }

    struct Exec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run one command in the guest through its console; print its output and exit with its status.",
            discussion: """
                Logs in as root if the console shows a login prompt, types `echo START; command; echo END_$?` and reads the output \
                back between the markers. Exits with the command's status; 124 when it ran out of time, 125 when the console \
                could not be used (nothing serving it, another client attached, closed). The command is one line.
                """
        )

        @Argument(help: ArgumentHelp("The console socket `vmr guest start` printed.", valueName: "socket"))
        var socket: String

        @Option(name: .long, help: ArgumentHelp("The user to log in as if the console asks.", valueName: "user"))
        var user = "root"

        @Option(name: .long, help: ArgumentHelp("Seconds the command may take.", valueName: "seconds"))
        var timeout = 60

        @Argument(parsing: .postTerminator, help: ArgumentHelp("The command, after `--`.", valueName: "command"))
        var command: [String] = []

        func validate() throws {
            guard !command.isEmpty else { throw ValidationError("give the command after `--`") }
            guard timeout > 0 else { throw ValidationError("--timeout must be positive") }
        }

        func run() async throws {
            try await perform {
                let result = try await GuestExec(
                    socket: socket, command: Self.shellCommand(from: command), user: user, timeout: .seconds(timeout)
                )
                .run()
                let shown = Self.displayed(Array(result.output.utf8), toTerminal: isatty(STDOUT_FILENO) == 1)
                try FileHandle.standardOutput.write(contentsOf: Data(shown))
                return result.status
            }
        }

        /// Builds the guest shell command line from post-`--` arguments.
        ///
        /// A single argument is passed verbatim so callers can hand a raw shell snippet (`-- "echo a; echo b"`).
        /// Multiple arguments are POSIX-quoted whenever an argument is empty or contains shell metacharacters, so
        /// `-- sh -c "ulimit -n 200000; /tmp/hold"` reaches the guest `sh -c` intact instead of splitting on `;`.
        static func shellCommand(from arguments: [String]) -> String {
            guard arguments.count > 1 else { return arguments.first ?? "" }
            return arguments.map(Self.posixQuote).joined(separator: " ")
        }

        private static func posixQuote(_ argument: String) -> String {
            guard !argument.isEmpty else { return "''" }
            let needsQuotes = argument.unicodeScalars.contains { scalar in
                let code = scalar.value
                let safe =
                    (code >= 0x30 && code <= 0x39) || (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A)
                    || code == 0x2D || code == 0x2E || code == 0x2F || code == 0x3A || code == 0x3D || code == 0x5F
                    || code == 0x40 || code == 0x2B || code == 0x2C
                return !safe
            }
            guard needsQuotes else { return argument }
            return "'\(argument.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
        }

        /// What `exec` writes to standard output. On a terminal the guest's output passes through a fresh
        /// ``ConsoleOutputFilter``, as the console client's does; a pipe or a file gets the bytes as the guest sent them, since
        /// a script or an agent parses them.
        static func displayed(_ output: [UInt8], toTerminal: Bool) -> [UInt8] {
            guard toTerminal else { return output }
            var filter = ConsoleOutputFilter()
            return filter.pass(output[...])
        }
    }

    struct Console: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Attach this terminal to the guest's console (Ctrl-] detaches).",
            discussion: """
                Every key goes to the guest as typed. What the guest prints is filtered before it reaches this terminal: text, \
                colours, cursor movement and erasing pass; window titles, the clipboard, hyperlinks, queries that make the \
                terminal answer, mode changes (alternate screen, mouse, bracketed paste, keypad and keyboard modes) and resets \
                are removed, so the guest cannot set this terminal's title, clipboard or modes, or make it answer. --raw passes \
                everything unchanged, for a guest you trust whose full-screen programs need it, and turns the usual modes off \
                when the session ends. \
                Ctrl-] detaches. SIGHUP, SIGINT, SIGQUIT, SIGPIPE and SIGTERM end the session the same way, put the terminal \
                back, and exit with 128 plus the signal's number. If the client itself crashes, `stty sane` puts the terminal \
                back. The console takes one client at a time.
                """
        )

        @Argument(help: ArgumentHelp("The console socket `vmr guest start` printed.", valueName: "socket"))
        var socket: String

        @Flag(help: "Pass the guest's output to this terminal unchanged (only for a guest you trust).")
        var raw = false

        func run() async throws {
            try await perform { try ConsoleAttach.run(socket: socket, raw: raw) }
        }
    }

    /// How a command names the guest it means: a console socket, a helper's pid, or the scratch directory.
    struct GuestArgument: ParsableArguments {
        @Argument(help: ArgumentHelp("The guest: its console socket, its helper's pid, or its scratch directory.", valueName: "guest"))
        var guest: String

        func scratch() async throws -> GuestScratch {
            try await GuestTarget.scratch(
                for: guest, workingDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        }
    }

    struct Policy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Give a running guest with a filtered network a new policy, without restarting it.",
            discussion: """
                Replaces the policy file the guest's helper reads, tells the helper to read it again and waits for its answer. \
                Flows the new policy no longer allows are cut unless --keep-open-flows is given. Exits 1 when the helper rejected \
                the file or did not answer in time.
                """
        )

        @OptionGroup var target: GuestArgument

        @Argument(help: ArgumentHelp("The policy as JSON.", valueName: "file"))
        var file: String

        @Flag(help: "Leave open flows alone even when the new policy would not allow them.")
        var keepOpenFlows = false

        @Option(name: .long, help: ArgumentHelp("Seconds to wait for the helper's answer.", valueName: "seconds"))
        var timeout = 10

        func run() async throws {
            try await perform {
                var update = GuestPolicy(
                    scratch: try await target.scratch(),
                    file: URL(fileURLWithPath: file, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                        .standardizedFileURL)
                update.terminatingOpenFlows = !keepOpenFlows
                update.timeout = .seconds(timeout)
                let answer = try await update.run()
                Output.out("\(answer.applied ? "applied" : "rejected"): \(answer.message)")
                return answer.applied ? 0 : 1
            }
        }
    }

    struct Flows: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print what a filtered guest's connections did: the helper's flow events and its counters.",
            discussion: """
                Reads the helper's log. A line is the transport, the outcome (allowed, denied, answered, closed, revoked), the \
                destination and the reason; the time is seconds since the helper started.
                """
        )

        @OptionGroup var target: GuestArgument

        @Option(name: .long, help: ArgumentHelp("How many of the newest lines to print.", valueName: "n"))
        var last = 50

        @Option(name: .long, help: ArgumentHelp("Only lines with this outcome.", valueName: "outcome"))
        var only: String?

        func run() async throws {
            try await perform {
                var flows = GuestFlows(scratch: try await target.scratch())
                flows.last = last
                flows.outcome = only
                for line in try flows.lines() { Output.out(line) }
                return 0
            }
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stop the guest started from a scratch directory and remove its socket.",
            discussion:
                "SIGTERM to the recorded helper, SIGKILL after five seconds; only a process still running what was recorded."
        )

        @OptionGroup var target: DirectoryOptions

        func run() async throws {
            try await perform {
                try await GuestStop(scratch: target.scratch()).run()
                return 0
            }
        }
    }
}

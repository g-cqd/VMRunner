public import Foundation

/// What a headless helper boots: one Linux guest, described in JSON and read from a path or from standard input.
///
/// The descriptor is the only input the helper trusts the launcher with, and the sandbox profile is generated from it,
/// so every path in it is checked (`SandboxPath`) before it reaches a profile, an entitlement or the framework.
public struct HelperDescriptor: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let nameLimit = 64

    public var version: Int
    public var name: String
    public var cpuCount: Int
    public var memoryMiB: Int
    public var boot: Boot
    public var disks: [Disk]
    /// An installation ISO, attached as a read-only USB mass-storage device.
    public var installerISO: String?
    public var network: Network
    /// A serial console served on a local socket: the guest's first serial port (`hvc0`) is bridged to it. Absent: the port
    /// goes to the helper's standard error.
    public var console: Console?
    /// `filtered` only: the network policy the stack enforces, as the JSON the app stores for it. Read when the machine starts
    /// and again on each `policy` command (`HelperCommand`). Absent: the default policy (the internet, no private networks).
    public var networkPolicy: String?
    /// `filtered` only: what the guest sees when the policy denies a TCP connection.
    public var denyAction: DenyAction
    /// `macOS` boot only: platform artifacts, VirtioFS shares, vsock forwards, snapshot state, and provisioning.
    public var macPlatform: HelperMacPlatform?
    /// A second virtio card on a host-side layer-2 switch (ADR-0061), next to `network`. Absent: no second card.
    public var lan: LAN?

    public enum DenyAction: String, Codable, Sendable {
        /// The connection is refused at once.
        case reset
        /// Nothing is said, so the guest's attempt times out.
        case drop
    }

    public struct Console: Codable, Equatable, Sendable {
        /// A local socket path holds at most this many bytes (`sockaddr_un.sun_path` minus its terminating NUL).
        public static let socketPathLimit = 103

        /// Where the helper listens. The directory must exist and be private to the user; the socket is created with mode 0600
        /// and removed when the helper ends.
        public var socket: String

        public init(socket: String) {
            self.socket = socket
        }
    }

    /// A second card whose frames go to a switch process on this Mac over a local datagram socket, so several helpers can share one
    /// layer-2 segment (the framework's NAT keeps guests apart from each other). Neither socket carries a secret: both are local
    /// sockets inside the user's private scratch directory.
    public struct LAN: Codable, Equatable, Sendable {
        /// Where the switch listens (`vmr guest switch`).
        public var switchSocket: String
        /// Where the helper binds its own end, so the switch can answer it. Created by the helper and removed when it ends.
        public var bindSocket: String
        /// The card's MAC address: six hex octets, locally administered and unicast (`02:xx:xx:xx:xx:xx` style).
        public var mac: String

        public init(switchSocket: String, bindSocket: String, mac: String) {
            self.switchSocket = switchSocket
            self.bindSocket = bindSocket
            self.mac = mac
        }

        /// `mac` is six colon-separated hex octets whose first has the locally-administered bit set and the multicast bit clear.
        public static func isAcceptableMAC(_ text: String) -> Bool {
            let octets = text.split(separator: ":", omittingEmptySubsequences: false)
            guard octets.count == 6, octets.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }),
                let first = UInt8(octets[0], radix: 16)
            else { return false }
            return first & 0x02 != 0 && first & 0x01 == 0
        }
    }

    public struct Boot: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// UEFI firmware boots the disks and the ISO; `variableStore` holds its variables.
            case efi
            /// The framework loads `kernel` (and `initrd`) directly.
            case kernel
            /// Apple Silicon macOS boot loader (`VZMacOSBootLoader`); requires `macPlatform`.
            case macOS
        }

        public var kind: Kind
        /// EFI only: the variable store, created by the helper when the file does not exist and the machine starts.
        public var variableStore: String?
        /// Kernel only.
        public var kernel: String?
        public var initrd: String?
        public var commandLine: String?

        public init(kind: Kind, variableStore: String? = nil, kernel: String? = nil, initrd: String? = nil, commandLine: String? = nil) {
            self.kind = kind
            self.variableStore = variableStore
            self.kernel = kernel
            self.initrd = initrd
            self.commandLine = commandLine
        }
    }

    public struct Disk: Codable, Equatable, Sendable {
        public var path: String
        public var readOnly: Bool

        public init(path: String, readOnly: Bool = false) {
            self.path = path
            self.readOnly = readOnly
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode(String.self, forKey: .path)
            readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        }
    }

    public enum Network: String, Codable, Sendable {
        /// No network card.
        case none
        /// The framework's NAT attachment; its per-machine service does the networking, not the helper.
        case nat
        /// A virtio card on one end of a datagram socket pair; the helper holds the other end. The helper runs no stack on
        /// it, so the guest sees a link that goes nowhere; it exists to show that the attachment works inside a sandbox.
        case fileHandle
        /// A virtio card on the same kind of socket pair, with the app's user-mode network stack on the other end: the helper
        /// judges every connection of the guest by `networkPolicy` and reports what it did as `flow` events.
        case filtered
    }

    public init(
        version: Int = Self.currentVersion, name: String, cpuCount: Int = 2, memoryMiB: Int = 1024, boot: Boot, disks: [Disk] = [],
        installerISO: String? = nil, network: Network = .none, console: Console? = nil, networkPolicy: String? = nil,
        denyAction: DenyAction = .reset, macPlatform: HelperMacPlatform? = nil, lan: LAN? = nil
    ) {
        self.version = version
        self.name = name
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.boot = boot
        self.disks = disks
        self.installerISO = installerISO
        self.network = network
        self.console = console
        self.networkPolicy = networkPolicy
        self.denyAction = denyAction
        self.macPlatform = macPlatform
        self.lan = lan
    }

    /// `version`, `name` and `boot` are required; everything else has the default the memberwise initializer has.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        name = try container.decode(String.self, forKey: .name)
        cpuCount = try container.decodeIfPresent(Int.self, forKey: .cpuCount) ?? 2
        memoryMiB = try container.decodeIfPresent(Int.self, forKey: .memoryMiB) ?? 1024
        boot = try container.decode(Boot.self, forKey: .boot)
        disks = try container.decodeIfPresent([Disk].self, forKey: .disks) ?? []
        installerISO = try container.decodeIfPresent(String.self, forKey: .installerISO)
        network = try container.decodeIfPresent(Network.self, forKey: .network) ?? .none
        console = try container.decodeIfPresent(Console.self, forKey: .console)
        networkPolicy = try container.decodeIfPresent(String.self, forKey: .networkPolicy)
        denyAction = try container.decodeIfPresent(DenyAction.self, forKey: .denyAction) ?? .reset
        macPlatform = try container.decodeIfPresent(HelperMacPlatform.self, forKey: .macPlatform)
        lan = try container.decodeIfPresent(LAN.self, forKey: .lan)
    }

    // MARK: Reading

    /// The descriptor in `data`, checked. A malformed or unacceptable one is `HelperFailure.invalidDescriptor`.
    public static func parse(_ data: Data) throws -> Self {
        let descriptor: Self
        do {
            descriptor = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw HelperFailure.invalidDescriptor("the descriptor is not valid JSON for this helper: \(error.localizedDescription)")
        }
        try descriptor.validate()
        return descriptor
    }

    /// The boot's fields agree with its kind: each kind's own present, the others' absent.
    private func validateBoot() throws {
        switch boot.kind {
        case .efi:
            guard boot.variableStore != nil else { throw HelperFailure.invalidDescriptor("an efi boot needs a variableStore") }
            guard boot.kernel == nil, boot.initrd == nil, boot.commandLine == nil, macPlatform == nil else {
                throw HelperFailure.invalidDescriptor("kernel, initrd, commandLine and macPlatform do not belong to an efi boot")
            }
        case .kernel:
            guard boot.kernel != nil else { throw HelperFailure.invalidDescriptor("a kernel boot needs a kernel") }
            guard boot.variableStore == nil, macPlatform == nil else {
                throw HelperFailure.invalidDescriptor("variableStore and macPlatform do not belong to a kernel boot")
            }
        case .macOS:
            guard let macPlatform else { throw HelperFailure.invalidDescriptor("a macOS boot needs macPlatform") }
            guard boot.variableStore == nil, boot.kernel == nil, boot.initrd == nil, boot.commandLine == nil else {
                throw HelperFailure.invalidDescriptor("variableStore, kernel, initrd and commandLine do not belong to a macOS boot")
            }
            try macPlatform.validate()
        }
    }

    public func validate() throws {
        guard version == Self.currentVersion else {
            throw HelperFailure.invalidDescriptor(
                "unsupported descriptor version \(version); this helper reads version \(Self.currentVersion)")
        }
        guard !name.isEmpty, name.count <= Self.nameLimit,
            name.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else {
            throw HelperFailure.invalidDescriptor("the name must be 1 to \(Self.nameLimit) printable characters")
        }
        guard cpuCount >= 1, memoryMiB >= 1 else {
            throw HelperFailure.invalidDescriptor("cpuCount and memoryMiB must be positive")
        }
        try validateBoot()
        // A kernel boot with an initial ramdisk can run from memory alone (a netboot image does).
        let runsFromMemory = boot.kind == .kernel && boot.initrd != nil
        guard !disks.isEmpty || installerISO != nil || runsFromMemory else {
            throw HelperFailure.invalidDescriptor("the machine needs a disk, an installerISO or a kernel boot with an initrd")
        }
        guard network == .filtered || (networkPolicy == nil && denyAction == .reset) else {
            throw HelperFailure.invalidDescriptor("networkPolicy and denyAction belong to a filtered network")
        }
        for path in readPaths + readWritePaths {
            try SandboxPath.validate(path)
        }
        if let lan {
            try SandboxPath.validate(lan.switchSocket)
            try SandboxPath.validate(lan.bindSocket)
            for path in [lan.switchSocket, lan.bindSocket] where path.utf8.count > Console.socketPathLimit {
                throw HelperFailure.invalidDescriptor(
                    "the lan socket path is \(path.utf8.count) bytes; a local socket path holds at most \(Console.socketPathLimit)")
            }
            guard lan.switchSocket != lan.bindSocket else {
                throw HelperFailure.invalidDescriptor("the lan switch socket and the helper's own socket must differ")
            }
            guard LAN.isAcceptableMAC(lan.mac) else {
                throw HelperFailure.invalidDescriptor("the lan mac must be six hex octets, locally administered and unicast")
            }
        }
        if let console {
            try SandboxPath.validate(console.socket)
            guard console.socket.utf8.count <= Console.socketPathLimit else {
                let length = console.socket.utf8.count
                throw HelperFailure.invalidDescriptor(
                    "the console socket path is \(length) bytes; a local socket path holds at most \(Console.socketPathLimit)")
            }
        }
    }

    // MARK: Paths

    /// Files the helper only reads: the ISO, the kernel and the initial ramdisk, the network policy, read-only disks, and macOS read-only platform files.
    public var readPaths: [String] {
        var paths = disks.filter(\.readOnly).map(\.path)
        paths += [installerISO, boot.kernel, boot.initrd, networkPolicy].compactMap(\.self)
        if let macPlatform { paths += macPlatform.readPaths }
        return Self.unique(paths)
    }

    /// Files the helper reads and writes: writable disks, EFI variable store, and macOS writable platform files.
    public var readWritePaths: [String] {
        var paths = disks.filter { !$0.readOnly }.map(\.path) + [boot.variableStore].compactMap(\.self)
        if let macPlatform { paths += macPlatform.readWritePaths }
        if let lan { paths += [lan.bindSocket] }
        return Self.unique(paths)
    }

    private static func unique(_ paths: [String]) -> [String] {
        Array(Set(paths)).sorted()
    }

    /// The descriptor with each path resolved through symbolic links (a sandbox matches the real path, and `/tmp` is a link
    /// to `/private/tmp`). A file that does not exist yet is resolved through its directory.
    public func canonicalized() throws -> Self {
        func resolve(_ path: String) throws -> String {
            let resolved: String
            if let real = SandboxPath.realPath(path) {
                resolved = real
            } else {
                let url = URL(filePath: path)
                guard let directory = SandboxPath.realPath(url.deletingLastPathComponent().path) else { return path }
                resolved = directory == "/" ? "/" + url.lastPathComponent : directory + "/" + url.lastPathComponent
            }
            try SandboxPath.validate(resolved)
            return resolved
        }
        var copy = self
        copy.boot.variableStore = try boot.variableStore.map(resolve)
        copy.boot.kernel = try boot.kernel.map(resolve)
        copy.boot.initrd = try boot.initrd.map(resolve)
        copy.installerISO = try installerISO.map(resolve)
        copy.networkPolicy = try networkPolicy.map(resolve)
        copy.disks = try disks.map { Disk(path: try resolve($0.path), readOnly: $0.readOnly) }
        copy.console = try console.map { Console(socket: try resolve($0.socket)) }
        copy.lan = try lan.map { LAN(switchSocket: try resolve($0.switchSocket), bindSocket: try resolve($0.bindSocket), mac: $0.mac) }
        copy.macPlatform = try macPlatform.map { try $0.canonicalized(using: resolve) }
        // Resolving can lengthen a path (`/tmp` is `/private/tmp`), so the limits are checked on the result.
        try copy.validate()
        return copy
    }
}

/// The paths a sandbox is asked to allow. They end up inside a profile and inside a signature, so they are plain,
/// absolute, normalised file names or nothing.
public enum SandboxPath {
    public static let lengthLimit = 1024

    /// Refuses a path that is not absolute or not normalised, or that holds a character able to end a quoted string or
    /// truncate the path: a quote, a backslash, or any control character (a newline and a NUL included).
    /// Parentheses, semicolons and spaces are harmless inside the quoted string a profile puts a path in, and are accepted.
    public static func validate(_ path: String) throws {
        guard path.hasPrefix("/"), path.utf8.count <= lengthLimit else {
            throw HelperFailure.invalidDescriptor("path \(describe(path)) must be absolute and at most \(lengthLimit) bytes")
        }
        guard path.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && $0 != "\"" && $0 != "\\" }) else {
            throw HelperFailure.invalidDescriptor("path \(describe(path)) holds a quote, a backslash or a control character")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !components.isEmpty, components != [""] else {
            throw HelperFailure.invalidDescriptor("the root directory cannot be granted")
        }
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw HelperFailure.invalidDescriptor("path \(describe(path)) must not hold empty, '.' or '..' components")
        }
    }

    /// `realpath(3)`: the path with every symbolic link resolved (unlike `URL.resolvingSymlinksInPath`, which turns
    /// `/private/tmp` back into `/tmp`), or `nil` when it does not exist.
    public static func realPath(_ path: String) -> String? {
        // `realpath` allocates the result with malloc when the second argument is nil; it is copied and freed here.
        guard let resolved = unsafe realpath(path, nil) else { return nil }
        defer { unsafe free(resolved) }
        return unsafe String(cString: resolved)
    }

    /// The path with control characters made visible, for an error message.
    static func describe(_ path: String) -> String {
        let shown = path.unicodeScalars.map { $0.value < 0x20 || $0.value == 0x7F ? "\\u{\(String($0.value, radix: 16))}" : String($0) }
        return "'" + shown.joined() + "'"
    }
}

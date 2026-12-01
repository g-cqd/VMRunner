import Foundation

/// macOS guest configuration fields for `HelperDescriptor` when `boot.kind == .macOS`: platform files, VirtioFS shares,
/// vsock-to-Unix-socket forwards, saved-state snapshot path, and first-boot automated provisioning (macOS 27+).
public struct HelperMacPlatform: Codable, Equatable, Sendable {
    public var hardwareModel: String
    public var machineIdentifier: String
    public var auxiliaryStorage: String
    /// Optional fixed locally-administered MAC address so DHCP leases stay stable across boots.
    public var macAddress: String?
    /// Optional compressed VM saved-state file (restored on start when `--restore` is passed; written on `save` / SIGUSR1).
    public var savedState: String?
    /// Optional host-directory shares exposed via VirtioFS (e.g., read-only Xcode & Swift toolchains).
    public var shares: [Share]
    /// Optional guest vsock ports relayed to private host Unix sockets (`0600` in `0700` dir).
    public var vsockForwards: [VsockForward]
    /// Optional first-boot automated provisioning (`VZMacGuestProvisioningOptions`, macOS 27+ guests only).
    public var provisioning: Provisioning?
    /// Allow kernel memory overcommitment via `PrivateInterfaces` SPI when available (fails closed).
    public var allowMemoryOvercommitment: Bool

    public struct Share: Codable, Equatable, Sendable {
        public var tag: String
        public var path: String
        public var readOnly: Bool

        public init(tag: String, path: String, readOnly: Bool = true) {
            self.tag = tag
            self.path = path
            self.readOnly = readOnly
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tag = try container.decode(String.self, forKey: .tag)
            path = try container.decode(String.self, forKey: .path)
            readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? true
        }
    }

    public struct VsockForward: Codable, Equatable, Sendable {
        public var port: UInt32
        public var socket: String

        public init(port: UInt32, socket: String) {
            self.port = port
            self.socket = socket
        }
    }

    public struct Provisioning: Codable, Equatable, Sendable {
        public var fullName: String
        public var username: String
        /// Path to a `0600` file containing the initial password (never embedded in plaintext JSON descriptors or logs).
        public var passwordFile: String
        public var logsInAutomatically: Bool
        public var enablesRemoteLogin: Bool

        public init(
            fullName: String,
            username: String,
            passwordFile: String,
            logsInAutomatically: Bool = true,
            enablesRemoteLogin: Bool = true
        ) {
            self.fullName = fullName
            self.username = username
            self.passwordFile = passwordFile
            self.logsInAutomatically = logsInAutomatically
            self.enablesRemoteLogin = enablesRemoteLogin
        }
    }

    public init(
        hardwareModel: String,
        machineIdentifier: String,
        auxiliaryStorage: String,
        macAddress: String? = nil,
        savedState: String? = nil,
        shares: [Share] = [],
        vsockForwards: [VsockForward] = [],
        provisioning: Provisioning? = nil,
        allowMemoryOvercommitment: Bool = false
    ) {
        self.hardwareModel = hardwareModel
        self.machineIdentifier = machineIdentifier
        self.auxiliaryStorage = auxiliaryStorage
        self.macAddress = macAddress
        self.savedState = savedState
        self.shares = shares
        self.vsockForwards = vsockForwards
        self.provisioning = provisioning
        self.allowMemoryOvercommitment = allowMemoryOvercommitment
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hardwareModel = try container.decode(String.self, forKey: .hardwareModel)
        machineIdentifier = try container.decode(String.self, forKey: .machineIdentifier)
        auxiliaryStorage = try container.decode(String.self, forKey: .auxiliaryStorage)
        macAddress = try container.decodeIfPresent(String.self, forKey: .macAddress)
        savedState = try container.decodeIfPresent(String.self, forKey: .savedState)
        shares = try container.decodeIfPresent([Share].self, forKey: .shares) ?? []
        vsockForwards = try container.decodeIfPresent([VsockForward].self, forKey: .vsockForwards) ?? []
        provisioning = try container.decodeIfPresent(Provisioning.self, forKey: .provisioning)
        allowMemoryOvercommitment = try container.decodeIfPresent(Bool.self, forKey: .allowMemoryOvercommitment) ?? false
    }

    public func validate() throws {
        for path in [hardwareModel, machineIdentifier, auxiliaryStorage] {
            try SandboxPath.validate(path)
        }
        if let savedState { try SandboxPath.validate(savedState) }
        for share in shares {
            guard !share.tag.isEmpty, share.tag.utf8.count <= 36,
                share.tag.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E })
            else {
                throw HelperFailure.invalidDescriptor("share tag '\(share.tag)' must be 1..36 printable ASCII characters")
            }
            try SandboxPath.validate(share.path)
        }
        for forward in vsockForwards {
            guard forward.port > 0 else {
                throw HelperFailure.invalidDescriptor("vsock forward port must be positive")
            }
            try SandboxPath.validate(forward.socket)
            guard forward.socket.utf8.count <= HelperDescriptor.Console.socketPathLimit else {
                throw HelperFailure.invalidDescriptor(
                    "vsock forward socket path exceeds \(HelperDescriptor.Console.socketPathLimit) bytes")
            }
        }
        if let provisioning {
            guard !provisioning.username.isEmpty, !provisioning.fullName.isEmpty else {
                throw HelperFailure.invalidDescriptor("provisioning username and fullName must be non-empty")
            }
            try SandboxPath.validate(provisioning.passwordFile)
        }
    }

    public var readPaths: [String] {
        var paths = [hardwareModel, machineIdentifier]
        paths += shares.filter(\.readOnly).map(\.path)
        if let passwordFile = provisioning?.passwordFile { paths.append(passwordFile) }
        return paths
    }

    public var readWritePaths: [String] {
        var paths = [auxiliaryStorage]
        if let savedState { paths.append(savedState) }
        paths += shares.filter { !$0.readOnly }.map(\.path)
        return paths
    }

    public func canonicalized(using resolve: (String) throws -> String) throws -> Self {
        var copy = self
        copy.hardwareModel = try resolve(hardwareModel)
        copy.machineIdentifier = try resolve(machineIdentifier)
        copy.auxiliaryStorage = try resolve(auxiliaryStorage)
        copy.savedState = try savedState.map(resolve)
        copy.shares = try shares.map { Share(tag: $0.tag, path: try resolve($0.path), readOnly: $0.readOnly) }
        copy.vsockForwards = try vsockForwards.map { VsockForward(port: $0.port, socket: try resolve($0.socket)) }
        if var prov = copy.provisioning {
            prov.passwordFile = try resolve(prov.passwordFile)
            copy.provisioning = prov
        }
        return copy
    }
}

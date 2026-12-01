import Foundation
import PrivateInterfaces
import VMHelperCore
import Virtualization

/// Headless macOS IPSW restore (`VMHelper --install-macos --ipsw <path> --bundle <dir>`) and APFS CoW bundle cloning
/// (`VMHelper --clone <src> --to <dst>`), using `VZMacOSInstaller` and APFS copy-on-write cloning.
enum MacOSInstaller {
    struct BundleLayout {
        let directory: URL
        var disk: URL { directory.appending(path: "disk.img") }
        var auxiliaryStorage: URL { directory.appending(path: "aux.img") }
        var hardwareModel: URL { directory.appending(path: "hardware-model.bin") }
        var machineIdentifier: URL { directory.appending(path: "machine-id.bin") }
        var savedState: URL { directory.appending(path: "vm-state.vzvmsave") }
        var descriptor: URL { directory.appending(path: "descriptor.json") }
    }

    @MainActor
    static func install(
        ipswPath: String,
        bundlePath: String,
        cpuCount: Int,
        memoryMiB: Int,
        diskGiB: Int,
        emitter: Emitter
    ) async throws {
        try SandboxPath.validate(ipswPath)
        try SandboxPath.validate(bundlePath)
        guard FileManager.default.fileExists(atPath: ipswPath) else {
            throw HelperFailure.missingFile("IPSW not found at \(ipswPath)")
        }
        let layout = BundleLayout(directory: URL(filePath: bundlePath))
        try FileManager.default.createDirectory(
            at: layout.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let ipswURL = URL(filePath: ipswPath)
        let image = try await VZMacOSRestoreImage.image(from: ipswURL)
        guard let requirement = image.mostFeaturefulSupportedConfiguration else {
            throw HelperFailure.configurationRejected("IPSW has no hardware model supported by this Mac")
        }

        try requirement.hardwareModel.dataRepresentation.write(to: layout.hardwareModel, options: .atomic)
        let machineID = VZMacMachineIdentifier()
        try machineID.dataRepresentation.write(to: layout.machineIdentifier, options: .atomic)
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: layout.auxiliaryStorage, hardwareModel: requirement.hardwareModel, options: .allowOverwrite)
        try createSparseDisk(at: layout.disk, sizeGiB: diskGiB)

        let mac = VZMACAddress.randomLocallyAdministered().string
        let platform = HelperMacPlatform(
            hardwareModel: layout.hardwareModel.path,
            machineIdentifier: layout.machineIdentifier.path,
            auxiliaryStorage: layout.auxiliaryStorage.path,
            macAddress: mac,
            savedState: layout.savedState.path,
            allowMemoryOvercommitment: false
        )
        let descriptor = HelperDescriptor(
            name: layout.directory.lastPathComponent,
            cpuCount: max(cpuCount, requirement.minimumSupportedCPUCount),
            memoryMiB: max(memoryMiB, Int(requirement.minimumSupportedMemorySize >> 20)),
            boot: .init(kind: .macOS),
            disks: [.init(path: layout.disk.path, readOnly: false)],
            network: .nat,
            macPlatform: platform
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(descriptor).write(to: layout.descriptor, options: .atomic)

        let built = try MachineConfiguration.build(descriptor, creatingVariableStore: false)
        defer { built.release() }
        let machine = VZVirtualMachine(configuration: built.configuration)
        let installer = VZMacOSInstaller(virtualMachine: machine, restoringFromImageAt: ipswURL)
        emitter.emit(.booting, message: "restoring macOS \(image.buildVersion) into \(bundlePath)")

        let progressTask = Task { @MainActor in
            var last = -1
            while !Task.isCancelled {
                let percent = Int((installer.progress.fractionCompleted * 100).rounded())
                if percent != last, percent % 5 == 0 || percent == 100 {
                    last = percent
                    emitter.emit(.policy, message: "install \(percent)%", check: "progress")
                }
                if installer.progress.isFinished { break }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        defer { progressTask.cancel() }
        try await installer.install()
        emitter.emit(.stopped, message: "installed \(image.buildVersion)")
    }

    static func clone(from sourcePath: String, to destinationPath: String, emitter: Emitter) throws {
        try SandboxPath.validate(sourcePath)
        try SandboxPath.validate(destinationPath)
        let fileManager = FileManager.default
        let source = BundleLayout(directory: URL(filePath: sourcePath))
        let destination = BundleLayout(directory: URL(filePath: destinationPath))
        if fileManager.fileExists(atPath: destination.directory.path) {
            try fileManager.removeItem(at: destination.directory)
        }
        try fileManager.createDirectory(
            at: destination.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        for item in [source.disk, source.auxiliaryStorage, source.hardwareModel, source.savedState] {
            if fileManager.fileExists(atPath: item.path) {
                try fileManager.copyItem(at: item, to: destination.directory.appending(path: item.lastPathComponent))
            }
        }
        if fileManager.fileExists(atPath: source.savedState.path) {
            try fileManager.copyItem(at: source.machineIdentifier, to: destination.machineIdentifier)
        } else {
            try VZMacMachineIdentifier().dataRepresentation.write(to: destination.machineIdentifier, options: .atomic)
        }
        if fileManager.fileExists(atPath: source.descriptor.path) {
            let text = try String(contentsOf: source.descriptor, encoding: .utf8)
                .replacingOccurrences(of: source.directory.path, with: destination.directory.path)
            try text.write(to: destination.descriptor, atomically: true, encoding: .utf8)
        }
        emitter.emit(.stopped, message: "cloned to \(destinationPath)")
    }

    private static func createSparseDisk(at url: URL, sizeGiB: Int) throws {
        // O_CREAT | O_EXCL | O_NOFOLLOW prevents clobbering or following symlinks in bundle directory.
        let path = url.path
        _ = unsafe unlink(path)
        let fd = unsafe Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw HelperFailure.virtualMachine("cannot create disk \(path) (errno \(errno))") }
        defer { close(fd) }
        let bytes = off_t(max(sizeGiB, 16)) * 1024 * 1024 * 1024
        guard ftruncate(fd, bytes) == 0 else {
            throw HelperFailure.virtualMachine("cannot size sparse disk \(path) to \(sizeGiB) GiB (errno \(errno))")
        }
    }
}

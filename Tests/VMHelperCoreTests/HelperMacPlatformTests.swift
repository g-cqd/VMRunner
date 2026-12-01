import Foundation
import Testing

@testable import VMHelperCore

struct HelperMacPlatformTests {
    private func validDescriptor(
        shares: [HelperMacPlatform.Share] = [],
        forwards: [HelperMacPlatform.VsockForward] = [],
        provisioning: HelperMacPlatform.Provisioning? = nil
    ) -> HelperDescriptor {
        HelperDescriptor(
            name: "ci-macos-27",
            cpuCount: 6,
            memoryMiB: 10_240,
            boot: .init(kind: .macOS),
            disks: [.init(path: "/Volumes/ExT2/ci-vm/images/base/disk.img", readOnly: false)],
            network: .nat,
            macPlatform: HelperMacPlatform(
                hardwareModel: "/Volumes/ExT2/ci-vm/images/base/hardware-model.bin",
                machineIdentifier: "/Volumes/ExT2/ci-vm/images/base/machine-id.bin",
                auxiliaryStorage: "/Volumes/ExT2/ci-vm/images/base/aux.img",
                macAddress: "02:aa:bb:cc:dd:ee",
                savedState: "/Volumes/ExT2/ci-vm/images/base/vm-state.vzvmsave",
                shares: shares,
                vsockForwards: forwards,
                provisioning: provisioning,
                allowMemoryOvercommitment: true
            )
        )
    }

    @Test func `macOS descriptor round-trips through JSON and exposes exact sandbox read/write paths`() throws {
        let original = validDescriptor(
            shares: [
                .init(tag: "xcode", path: "/Applications/Xcode.app", readOnly: true),
                .init(tag: "cache", path: "/Volumes/ExT2/ci-vm/cache", readOnly: false),
            ],
            forwards: [.init(port: 2222, socket: "/tmp/ci-vm/ssh.sock")],
            provisioning: .init(fullName: "CI Runner", username: "runner", passwordFile: "/Volumes/ExT2/ci-vm/pw")
        )
        let data = try JSONEncoder().encode(original)
        let parsed = try HelperDescriptor.parse(data)
        #expect(parsed == original)
        #expect(parsed.readPaths.contains("/Applications/Xcode.app"))
        #expect(parsed.readPaths.contains("/Volumes/ExT2/ci-vm/images/base/hardware-model.bin"))
        #expect(parsed.readPaths.contains("/Volumes/ExT2/ci-vm/pw"))
        #expect(!parsed.readPaths.contains("/Volumes/ExT2/ci-vm/cache"))
        #expect(parsed.readWritePaths.contains("/Volumes/ExT2/ci-vm/images/base/disk.img"))
        #expect(parsed.readWritePaths.contains("/Volumes/ExT2/ci-vm/images/base/aux.img"))
        #expect(parsed.readWritePaths.contains("/Volumes/ExT2/ci-vm/images/base/vm-state.vzvmsave"))
        #expect(parsed.readWritePaths.contains("/Volumes/ExT2/ci-vm/cache"))
    }

    @Test func `macOS boot rejects missing macPlatform, invalid share tags, and zero vsock port`() throws {
        var missing = validDescriptor()
        missing.macPlatform = nil
        #expect(throws: HelperFailure.self) { try missing.validate() }

        let badTag = validDescriptor(shares: [.init(tag: "bad tag with spaces", path: "/Applications/Xcode.app")])
        #expect(throws: HelperFailure.self) { try badTag.validate() }

        let zeroPort = validDescriptor(forwards: [.init(port: 0, socket: "/tmp/a.sock")])
        #expect(throws: HelperFailure.self) { try zeroPort.validate() }
    }
}

import Foundation
import Testing
import Virtualization

@testable import PrivateInterfaces

/// Contract tests for `SnapshotAndMemorySPI` (memory overcommitment & compressed VM state save on macOS 27 / Darwin 26).
struct SnapshotAndMemorySPITests {
    private static let resolver = RuntimeMethodResolver()

    private struct FakeResolver: MethodResolver {
        let map: [String: MethodLookup]
        func lookup(className: String, selector: String) -> MethodLookup {
            map["\(className).\(selector)"] ?? .methodMissing
        }
    }

    static let hostSupportsMemoryOvercommitment: Bool =
        OSBuild.running.flatMap(OSBuild.init).map { SnapshotAndMemorySPI.darwin26Range.contains($0) } ?? false

    @Test(.enabled(if: hostSupportsMemoryOvercommitment, "requires macOS 27 (Darwin 26) Virtualization.framework"))
    func `memory overcommitment selectors match encodings and round-trip on live configuration`() {
        let status = SnapshotAndMemorySPI.enableMemoryOvercommitment(on: VZVirtualMachineConfiguration())
        #expect(status == .available)
        #expect(SnapshotAndMemorySPI.compressedSaveStatus() == .available)
    }

    @Test func `kill switches block memory overcommitment and compressed save before lookup`() {
        struct FailIfCalled: MethodResolver {
            func lookup(className: String, selector: String) -> MethodLookup {
                Issue.record("must not call runtime lookup when killed: \(className).\(selector)")
                return .classMissing
            }
        }
        let ctx = PrivateCapabilityContext(
            osBuild: "26B131",
            killed: [.memoryOvercommitment, .compressedStateSave],
            resolver: FailIfCalled()
        )
        #expect(
            SnapshotAndMemorySPI.enableMemoryOvercommitment(on: VZVirtualMachineConfiguration(), in: ctx)
                == .unavailable(.killSwitch)
        )
        #expect(SnapshotAndMemorySPI.compressedSaveStatus(in: ctx) == .unavailable(.killSwitch))
    }

    @Test func `compressed save rejects mismatched encoding and out-of-range OS build`() {
        let badEncoding = FakeResolver(map: [
            "_VZVirtualMachineSaveOptions.setCompress:": .found(encoding: "v20@0:8i16"),
            "_VZVirtualMachineSaveOptions.compress": .found(encoding: "B16@0:8"),
            "VZVirtualMachine._saveMachineStateToURL:options:completionHandler:": .found(encoding: "v40@0:8@16@24@?32"),
        ])
        let ctx = PrivateCapabilityContext(osBuild: "26B131", killed: [], resolver: badEncoding)
        guard
            case .unavailable(.encodingMismatch(let selector, let expected, let found)) =
                SnapshotAndMemorySPI.compressedSaveStatus(in: ctx)
        else {
            Issue.record("expected encodingMismatch")
            return
        }
        #expect(selector == "setCompress:")
        #expect(expected == "v@:B")
        #expect(found == "v@:i")

        let oldOS = PrivateCapabilityContext(osBuild: "25G83", killed: [], resolver: badEncoding)
        guard case .unavailable(.osBuildOutsideRange) = SnapshotAndMemorySPI.compressedSaveStatus(in: oldOS) else {
            Issue.record("expected osBuildOutsideRange on Darwin 25")
            return
        }
    }
}

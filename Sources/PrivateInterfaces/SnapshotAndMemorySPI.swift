package import Foundation
package import Virtualization

/// Memory-overcommitment and compressed saved-state switches on `VZVirtualMachineConfiguration` / `VZVirtualMachine`,
/// verified on macOS 27 (Darwin 26) builds. Every call checks the capability contract (`OSBuild`, kill switch, class,
/// selector, type encoding) and fails closed to the public framework behaviour when unavailable.
package enum SnapshotAndMemorySPI {
    private static let configClassName = "VZVirtualMachineConfiguration"
    private static let saveOptionsClassName = "_VZVirtualMachineSaveOptions"
    private static let machineClassName = "VZVirtualMachine"

    /// Darwin 26 range (macOS 27.x) where `_setMemoryOvercommitmentAllowed:` and `_VZVirtualMachineSaveOptions`
    /// were verified against the live Virtualization.framework binary.
    package static let darwin26Range = OSBuild(major: 26, letter: "A", count: 0)...OSBuild(major: 26, letter: "Z", count: 99_999)

    package static let memoryOvercommitmentEntry = CapabilityEntry(
        id: .memoryOvercommitment,
        builds: darwin26Range,
        setter: MethodContract(
            className: configClassName, selector: "_setMemoryOvercommitmentAllowed:", encoding: "v@:B"),
        getter: MethodContract(
            className: configClassName, selector: "_memoryOvercommitmentAllowed", encoding: "B@:")
    )

    package static let saveOptionsCompress = MethodContract(
        className: saveOptionsClassName, selector: "setCompress:", encoding: "v@:B")
    package static let saveOptionsCompressGetter = MethodContract(
        className: saveOptionsClassName, selector: "compress", encoding: "B@:")
    package static let saveWithOptions = MethodContract(
        className: machineClassName, selector: "_saveMachineStateToURL:options:completionHandler:", encoding: "v@:@@@?")

    /// Whether compressed state saving can be used on this host (kill switch, OS build, and all three selectors).
    package static func compressedSaveStatus(in context: PrivateCapabilityContext = .current()) -> PrivateCapabilityStatus {
        if context.killed.contains(.compressedStateSave) { return .unavailable(.killSwitch) }
        guard let text = context.osBuild, let build = OSBuild(text) else { return .unavailable(.osBuildUnreadable) }
        guard darwin26Range.contains(build) else {
            return .unavailable(
                .osBuildOutsideRange(
                    build: text, verified: "\(darwin26Range.lowerBound) to \(darwin26Range.upperBound)"))
        }
        for contract in [saveOptionsCompress, saveOptionsCompressGetter, saveWithOptions] {
            switch context.resolver.lookup(className: contract.className, selector: contract.selector) {
            case .classMissing: return .unavailable(.classMissing(contract.className))
            case .methodMissing: return .unavailable(.selectorMissing(class: contract.className, selector: contract.selector))
            case .found(let encoding):
                let stripped = String(encoding.filter { !$0.isNumber })
                if stripped != contract.encoding {
                    return .unavailable(.encodingMismatch(selector: contract.selector, expected: contract.encoding, found: stripped))
                }
            }
        }
        return .available
    }

    /// Enables kernel memory overcommitment on `configuration`, failing closed when the contract does not hold.
    package static func enableMemoryOvercommitment(
        on configuration: VZVirtualMachineConfiguration,
        in context: PrivateCapabilityContext = .current(),
        registry: CapabilityRegistry = .standard
    ) -> PrivateCapabilityStatus {
        #if VMRUNNER_NO_PRIVATE_INTERFACES
            return .unavailable(.killSwitch)
        #else
            guard let registered = registry.entries[memoryOvercommitmentEntry.id] else {
                return .unavailable(.notRegistered)
            }
            return registered.apply(true, to: configuration, in: context)
        #endif
    }

    /// Saves `machine`'s state to `url` with compression enabled via `_VZVirtualMachineSaveOptions` when the contract
    /// holds; falls back to the public `saveMachineStateTo(url:)` otherwise. Returns whether compression SPI was used.
    @MainActor
    package static func saveState(
        of machine: VZVirtualMachine,
        to url: URL,
        compressed: Bool = true,
        in context: PrivateCapabilityContext = .current()
    ) async throws -> Bool {
        #if !VMRUNNER_NO_PRIVATE_INTERFACES
            if compressed, compressedSaveStatus(in: context).isAvailable,
                let optionsClass = NSClassFromString(saveOptionsClassName) as? NSObject.Type,
                let machineClass = NSClassFromString(machineClassName),
                machine.isKind(of: machineClass)
            {
                let setCompressSel = NSSelectorFromString(saveOptionsCompress.selector)
                let getCompressSel = NSSelectorFromString(saveOptionsCompressGetter.selector)
                let saveSel = NSSelectorFromString(saveWithOptions.selector)
                if let setMethod = unsafe class_getInstanceMethod(optionsClass, setCompressSel),
                    let getMethod = unsafe class_getInstanceMethod(optionsClass, getCompressSel),
                    let saveMethod = unsafe class_getInstanceMethod(machineClass, saveSel)
                {
                    let options = optionsClass.init()
                    typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
                    typealias GetBool = @convention(c) (AnyObject, Selector) -> Bool
                    typealias SaveWithOpts =
                        @convention(c) (
                            AnyObject, Selector, NSURL, AnyObject, @escaping @convention(block) (NSError?) -> Void
                        ) -> Void
                    // SAFETY: Contracts verified in `compressedSaveStatus(in:)` against live ObjC type encodings.
                    let setCompress = unsafe unsafeBitCast(method_getImplementation(setMethod), to: SetBool.self)
                    let getCompress = unsafe unsafeBitCast(method_getImplementation(getMethod), to: GetBool.self)
                    let saveWithOpts = unsafe unsafeBitCast(method_getImplementation(saveMethod), to: SaveWithOpts.self)
                    setCompress(options, setCompressSel, true)
                    if getCompress(options, getCompressSel) {
                        do {
                            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                                saveWithOpts(machine, saveSel, url as NSURL, options) { error in
                                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                                }
                            }
                            return true
                        } catch {
                            // Fall back cleanly to the public saveMachineStateTo(url:) API.
                        }
                    }
                }
            }
        #endif
        try await machine.saveMachineStateTo(url: url)
        return false
    }
}

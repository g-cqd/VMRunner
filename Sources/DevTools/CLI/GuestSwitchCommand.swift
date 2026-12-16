import ArgumentParser
import Foundation

/// `vmr guest switch`: the layer-2 switch of a lab network (ADR-0061).
struct GuestSwitchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "switch",
        abstract: "Run a layer-2 switch for a lab network of guests (ADR-0061); stays in the foreground until stopped.",
        discussion: """
            Guests started with `vmr guest start --lan DIR --lan-mac MAC` add a second network card that talks to this switch, \
            so they share one Ethernet segment (the framework's NAT keeps guests apart). The switch learns addresses and \
            floods broadcasts; it runs no DHCP: give each guest an address with `ip addr add` on its second card. It listens on \
            DIR/\(LabSwitch.socketName), stops at --max-seconds, on SIGINT or on SIGTERM, and removes its socket.
            """
    )

    @OptionGroup var target: GuestCommand.DirectoryOptions

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Hard limit on the switch's run time, in seconds (\(GuestPlan.maximumSecondsLimit) at most).", valueName: "seconds"))
    var maxSeconds = GuestPlan.defaultMaximumSeconds

    func run() async throws {
        guard (1...GuestPlan.maximumSecondsLimit).contains(maxSeconds) else {
            throw ValidationError("--max-seconds must be from 1 to \(GuestPlan.maximumSecondsLimit)")
        }
        let scratch = try target.scratch()
        try LabSwitch.preparePrivateDirectory(scratch.root)
        let path = scratch.root.appending(path: LabSwitch.socketName).path
        let statistics = try LabSwitch(socketPath: path, maximumSeconds: maxSeconds).run {
            Output.out("lab switch listening on \(path) for at most \(maxSeconds) s")
        }
        Output.out(
            "lab switch ended: \(statistics.received) frames in, \(statistics.unicast) unicast, \(statistics.flooded) flooded, "
                + "\(statistics.dropped) dropped, \(statistics.failedSends) sends failed")
    }
}

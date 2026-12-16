/// The forwarding rules of a layer-2 learning switch, apart from any socket so they can be tested alone (ADR-0061).
///
/// A frame's source address is learned against the port it arrived on; a frame goes to the port its destination was learned on,
/// and to every other port when the destination is a broadcast, a multicast or not known yet.
struct LearningSwitch<Port: Hashable & Sendable>: Sendable {
    /// Ports beyond this many are ignored: the lab is a handful of machines, and a bound keeps a flood of new senders from
    /// growing the table without end.
    static var maximumPorts: Int { 64 }

    /// Where a frame goes.
    enum Egress: Equatable, Sendable {
        case unicast(Port)
        /// Every known port except the one the frame came from.
        case flood
        /// Nowhere: the destination is on the port it came from, or the sender is one port too many.
        case drop
    }

    private var table: [UInt64: Port] = [:]
    private(set) var ports: [Port] = []

    /// The six octets of an Ethernet address as one number, first octet most significant.
    static func address(_ octets: some Collection<UInt8>) -> UInt64 {
        octets.prefix(6).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    /// Whether `address` is a group address (broadcast or multicast): the first octet's low bit.
    static func isGroup(_ address: UInt64) -> Bool { (address >> 40) & 0x01 != 0 }

    /// Learns `source` on `port` and says where a frame for `destination` goes.
    mutating func forward(destination: UInt64, source: UInt64, from port: Port) -> Egress {
        if !ports.contains(port) {
            guard ports.count < Self.maximumPorts else { return .drop }
            ports.append(port)
        }
        if !Self.isGroup(source) { table[source] = port }
        if Self.isGroup(destination) { return .flood }
        guard let known = table[destination] else { return .flood }
        return known == port ? .drop : .unicast(known)
    }
}

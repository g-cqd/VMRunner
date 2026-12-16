---
status: accepted
date: 2026-12-16
---
# 0061 — A lab network joins guests on one layer-2 segment through a host-side switch

## Context

`vmr guest` runs one Alpine guest behind the framework's NAT. Two guests started that way cannot reach each other: with both
on `192.168.64.0/24`, a ping and a TCP connection between them time out, and neither guest's neighbour table gets the other's
MAC address (observed on macOS 26 with Linux 7.3 guests; ARP stays `incomplete`). The framework's NAT keeps guests apart.
Benchmarks and Linux server work need several guests that do talk to each other (a server and a load generator, or a cluster).

## Decision

1. **A second, optional card.** `HelperDescriptor.lan` adds a virtio network card next to `network`. Its attachment is a
   `VZFileHandleNetworkDeviceAttachment` over a local datagram socket bound at `lan.bindSocket` and connected to
   `lan.switchSocket` (the shape vfkit and gvisor-tap-vsock use). The NAT card stays, so a guest keeps its path to the host and
   to the internet.
2. **A switch process, `vmr guest switch --directory DIR`.** It binds `DIR/switch.sock` (mode 0600, in a 0700 directory it
   checks), learns source addresses per sender, forwards unicast to the learned port, floods broadcast, multicast and unknown
   destinations to every other port, never echoes a frame back to its sender, and drops runts. At most 64 ports; it stops at
   `--max-seconds`, on SIGINT or on SIGTERM and removes its socket. The forwarding rules are `LearningSwitch`, a value type with
   no socket, so they are unit-tested alone.
3. **No DHCP, no new listening port.** Guests take addresses with `ip addr add` on the second card. Nothing listens on a TCP or UDP
   port: both ends are local sockets, reachable only by this user.
4. **The card's MAC is chosen by the caller** (`--lan-mac`), six hex octets, locally administered and unicast, so a run is
   reproducible and two guests cannot be given a group address.
5. **A sandboxed helper does not get a lan card.** `SandboxGrants` refuses a descriptor with `lan`: neither engine can express
   the grant of one socket pair, and a half-granted card would fail late and confusingly.

## Consequences

- Two guests on the lab network reached each other: 4/4 pings each way (0% loss, about 0.3 ms round trip), and a TCP message in each
  direction (Linux 7.3.9-virt aarch64 guests, 2 CPUs and 1 GiB each).
- The switch is a user-space relay on one thread: it is for functional tests and modest benchmarks, and its throughput bounds any
  number measured across it. A result taken over the lab network must say so.
- Frames cross a datagram socket, so a guest's maximum frame is bounded by the socket buffer (the helper sets 4× the send buffer for
  receiving, as the framework asks).
- Not done: a pcap tap, rate limiting, and more than 64 ports.

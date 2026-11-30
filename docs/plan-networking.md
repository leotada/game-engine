# Plan: Networking

> **Status:** pending · Priority: low · See [roadmap.md](roadmap.md)

## Objective

Authoritative client/server multiplayer primitives: transport, POD serialization, tick synchronization, and entity state replication, for 2–8 players.

- **Internet play** goes primarily through platform services (Steam, Epic Online Services, PlayFab), which provide identity, lobbies, invites, NAT traversal and relay.
- **LAN, development and tests** use a built-in UDP backend that needs no third-party SDK.
- The engine owns the networking model. Each platform plugs in through a **modular connector**, and game code does not change when the backend changes.

## Current State

- The engine is single-player; `engine.net` and sockets do not exist in the public API.
- ECS components are already POD — excellent for binary snapshotting and delta compression.
- Box3D physics is not cross-platform deterministic by default → v1 targets **authoritative server + client-side interpolation**, not lockstep simulation.

## Out of Scope

- Our own matchmaking service or relay servers (those come from the platform backends)
- Advanced anti-cheat
- Complete game replay / demo recording
- Peer-to-peer (P2P) mesh architectures. A listen server reached over a platform's P2P or relay transport is in scope: it is still a star with one authority
- Complex reliability protocols (large sliding windows, NACK streams) — the UDP backend uses selective ACKs for entity spawn, despawn, and critical game events; platform backends use their own reliable channels

## Connector Architecture

Replication, serialization and tick code talk only to the engine's connector API. A backend implements two separate parts:

| Part | Responsibility |
|:---|:---|
| **Transport** | Connect, disconnect, send and receive on reliable and unreliable channels, peer addressing |
| **Session services** | User identity, lobby create/search/join, invites, join-from-overlay. Optional: the UDP backend only offers direct connect |

Constraints:

- Peers are identified by an opaque POD ID, never by an IP address, because platform transports address users.
- Backends are optional. A build without any platform SDK compiles and runs (same idea as the optional `steadygc`).
- Proposed: select the backend at build time (dub configuration) and use compile-time dispatch, with no class interfaces. A third party must be able to add a backend without editing `engine.net` internals.
- SDK bindings are manual `extern(C)` declarations. Proprietary SDK headers and binaries are not committed to the repository; the developer supplies them.
- Platform callbacks are pumped once per frame by the engine, and the engine side stays `@nogc`.

## Dependencies

- Stable physics simulation for the chosen demo ([plan-physics-api.md](plan-physics-api.md))
- Binary byte serializer for `isPod!T` types
- For each platform backend: its SDK, a developer account and an application/product ID

## Phases

### NET-1 — Connector API and UDP Transport

- [ ] Transport and session-services API in `engine.net`, designed against the platform models (user-addressed peers, lobbies, asynchronous results) so it does not have to be redone in NET-6
- [ ] In-memory loopback backend for unit tests
- [ ] UDP via POSIX `extern(C)` sockets (no third-party dependencies)
- [ ] Minimal `@trusted` wrapper in `engine.net.transport`
- [ ] Non-blocking I/O with selective ACK headers for critical messages

**DoD:** Two separate local processes exchange UDP datagrams over localhost through the connector API, and the same test passes on the loopback backend.

### NET-2 — POD Serialization

- [ ] Bit/byte stream writer for `isPod!T` structs
- [ ] Compact serialization for `EntityId`, `Vec3`, and `Quat`
- [ ] Zero `string` types on the wire — protocol IDs or fixed buffers only

**DoD:** Round-trip serialization of a POD component buffer with zero GC allocations.

### NET-3 — Fixed Tick Model

- [ ] Fixed server simulation tick rate (30 or 60 Hz) decoupled from display refresh
- [ ] Client input queue buffer + snapshot interpolation
- [ ] Documented clock synchronization vs physics substeps

**DoD:** Client smoothly interpolates the position of a remote physics body without stuttering over a local network.

### NET-4 — Entity Replication

- [ ] Replication sets for active gameplay components
- [ ] Entity spawn and despawn protocol packets
- [ ] Authority and ownership tracking (assigning client input to pawns)

**DoD:** Remotely spawned entity appears, updates, and despawns consistently on both host and client.

### NET-5 — Multiplayer Demo

- [ ] 2-player mini-game (e.g. 3D Pong or arena combat)
- [ ] Standalone dedicated host and client binaries

**DoD:** A playable 2-player match runs smoothly over LAN.

### NET-6 — Steam Backend

- [ ] Bindings to the Steamworks flat C API
- [ ] Transport over Steam Networking Sockets (including relay)
- [ ] Identity, lobbies and overlay invites
- [ ] Export pipeline ships the redistributable ([export-guide.md](export-guide.md))
- [ ] "Writing a networking backend" guide

**DoD:** The NET-5 demo runs over the internet between two Steam accounts on different networks, with no game code changes.

### NET-7 — Epic Online Services Backend

- [ ] Bindings to the EOS C SDK
- [ ] P2P transport, identity and lobbies

**DoD:** Same as NET-6, with two Epic accounts.

### NET-8 — PlayFab Backend (Microsoft)

- [ ] Spike first: confirm which PlayFab libraries cover transport and lobbies (expected: PlayFab Party and PlayFab Multiplayer), their C API and per-platform support, especially Linux
- [ ] Transport, identity and lobbies on the supported platforms

**DoD:** Same as NET-6, on the platforms the spike confirms.

## Acceptance Criteria

1. Two processes synchronize replicated entities at ≥ 30 Hz stably over LAN.
2. Network payloads are strictly POD without GC pointers.
3. Single-player performance remains completely unaffected (networking is 100% opt-in).
4. Switching backends requires only build configuration and initialization settings, not game code changes.
5. The engine builds and its tests pass with no platform SDK installed.

## References

- [plan-physics-api.md](plan-physics-api.md)
- [gc-safe-architecture-plan.md](gc-safe-architecture-plan.md)
- [plan-split-screen.md](plan-split-screen.md) (several local players on one client)

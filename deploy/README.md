# 8Remote TCP relay

From the repository root, run `cargo run --offline -p eightremote-relay`.
The default address is `127.0.0.1:48731`. The relay requires no provisioned credentials.
Use the host app's relay invite and supply the same relay address to both clients.
The relay acknowledges host registration with `WAIT\n`. The host can then share the invite and the viewer can connect. Both endpoints receive `OK\n` when joined. Each sharing attempt uses a fresh room and ticket.
A physical iPhone or iPad needs an address it can reach from its own network.

| Environment variable | Default | Accepted values |
| --- | --- | --- |
| `EIGHTREMOTE_RELAY_BIND` | `127.0.0.1:48731` | Numeric socket address |
| `EIGHTREMOTE_RELAY_MAX_ENDPOINTS` | `128` | 2–512 connections |
| `EIGHTREMOTE_RELAY_MAX_ROOMS` | `32` | 1–256 waiting and active rooms |

The room limit is capped at half the endpoint limit to allow a viewer connection for each waiting host. The 120-second prelude and pairing timeout starts at socket acceptance. Active pairs close after 60 seconds without forwarded bytes or 15 seconds of blocked writes in either direction. Room IDs and tickets are single-use for the life of the relay process, including when an accepted host disconnects before pairing. The process remembers up to one million used rooms and tickets in memory. At that limit, it rejects new hosts until an operator restarts it. Clients must generate fresh rooms and tickets after a relay restart.

Run this alpha on a trusted private network or VPN. The relay has no user authentication or per-user resource quotas, so reachable clients can exhaust listener capacity. The relay reads routing preludes in plaintext. The clients authenticate and encrypt the forwarded stream with a separate peer secret. Treat routing tickets as private and keep them out of logs.

To build and run in a container from the repository root:

```sh
docker build -f deploy/Dockerfile -t eightremote-relay .
docker run --rm --env-file deploy/relay.env.example eightremote-relay
```

The example leaves the listener on loopback inside the container. To make the relay reachable from outside the container, explicitly choose the container bind address and host port mapping. The relay implements opaque TCP forwarding. WebRTC, ICE and TURN are deferred.

Run the loopback integration tests on a machine that permits binding local sockets with `cargo test --offline -p eightremote-relay -- --ignored`.

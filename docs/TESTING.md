# Testing 8Remote

Run the build and basic checks in the [README](../README.md) on an Apple silicon Mac. These additional scripts cover address selection, keyboard repeat, input cleanup and invite handling using test fixtures.

```sh
bash scripts/test-host-lan-binding.sh
bash scripts/test-peer-address-policy.sh
bash scripts/test-saved-route-policy.sh
bash scripts/test-physical-backspace-repeat.sh
bash scripts/test-host-input-failure.sh
bash scripts/test-invite-pasteboard.sh
bash scripts/test-status-tone.sh
```

## Manual release checks

Use a test Mac and a blank document. Keep real invites and camera images out of bug reports.

- With sharing off, confirm Help and Privacy open offline. The viewer should require an invite or saved pairing.
- Pair over a trusted LAN. Try both Scan and Paste. Confirm a blank invite cannot connect.
- Keep remote input off. Confirm the viewer receives video and the Mac rejects attempted input. Enable input locally and check a click, drag, two-finger scroll and key repeat.
- Disconnect during a drag or a held key. Verify the Mac releases input. Test sleep, screen lock, permission loss, viewer backgrounding, and a failed connection.
- Reconnect to a saved Mac. Verify that stopping sharing prevents access, and that Reset Pairing invalidates the old invite.
- Test different supported OS versions and an IPv6-only network. Record observed behavior separately from simulator and loopback evidence.

A display refresh count, decoded frame count and visible presentation rate measure different things. Avoid interpreting any one of them as a latency measurement.

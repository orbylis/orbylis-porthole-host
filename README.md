# orbylis-porthole-host

Remote Control: the computer's end of [Porthole](../orbylis-porthole). Turned on in Settings, Sharing.

- `orbylis-porthole-hostd` (root) listens on the Tailscale addresses only, port 7444 (HTTPS). Signing in takes the
  name and password of a person of this computer; five failures lock the address and the account for 15 minutes.
  It passes a signed-in viewer to that person's agent, starting a desktop with no screen if they are signed out.
- `orbylis-porthole-agent` (per person, socket-activated) is the desktop: a virtual monitor the viewer's size, video
  (AV1, H.265 or H.264, on the graphics card), Opus sound, keyboard, mouse, clipboard. Paired computers reach it
  through [orbylis-pairing](../orbylis-pairing), with no password.
- Gala (`set_porthole_client`) locks or unlocks, turns the screens here off, and locks when this computer's own
  keyboard or mouse is used.

The protocol is TailRemote's (written from its behaviour; none of its code), with AV1, the viewer's scale and HDR added.

### HDR

A viewer with an HDR screen sends `"hdr": true` with its offer. The virtual screen is switched to the BT.2100 colour
mode, captured as 10-bit BT.2020 PQ (by `capture.c`, as GStreamer's PipeWire source knows no 10-bit formats) and
encoded as AV1 or H.265 main10. The reply says `"hdr": true`. The stream then has PQ and BT.2020 primaries with
**BT.709's YUV matrix**, whatever its own header says, and the viewer reads it so. H.264 stays SDR.

This needs orbylis-mutter 51.2-1.orbylis11 or later (virtual monitors that can be HDR). With an NVIDIA encoder the
conversion is the card's; with a VA (Intel, AMD) encoder it is done on the processor, about 40 frames a second at 4K.

## Build and test

    ./build.sh [container]    # a Fedora 45 container with the -devel packages

The tests cover the sign-in limits and that requests go only to the right person's socket. Everything else was tried
by hand against a throwaway headless desktop; `orbylis-porthole-agent-test`, which is never installed, takes
`--test-socket PATH` and `--test-trusted` for that.

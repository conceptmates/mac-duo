# Mac Duo

Use one Mac from another over a direct, AirPlay-style Wi-Fi link: screen, keyboard and
mouse, clipboard, and drag-and-drop files. No shared Apple ID or router needed. Built only
on Apple frameworks.

- **Mac Duo Host** (the Mac being controlled) runs from the menu bar. It captures the screen
  with ScreenCaptureKit, encodes HEVC on the hardware encoder (VideoToolbox, low-latency
  mode), and replays keyboard and mouse input with CGEvent.
- **Mac Duo** (the viewer) finds the host with Bonjour, decodes on its own hardware,
  plays frames at an even pace (AirPlay-like smoothing), and draws the pointer locally so
  it never lags.

## Features

- **Direct link.** Connects over AWDL, the peer-to-peer Wi-Fi that AirPlay and AirDrop
  use, so traffic never goes through your router. `--link lan` uses the router instead.
- **Tailscale from anywhere.** When the other Mac isn't nearby, the viewer connects over your
  own [Tailscale](https://tailscale.com) network, and goes back to the direct link once the
  Macs are near each other again. See [Away from home](#away-from-home).
- **Pairing code.** Connections use TLS with a key made from a code shown in the host's
  menu. No Apple ID is involved.
- **Several viewers at once.** Up to 4 Macs can watch and control the host together. A
  viewer that stops responding for 3 s is dropped so it can't freeze the others.
- **Smoothness setting.** Automatic (waits only as long as the link needs), Fastest (no
  buffer), Balanced (60 ms) or Smoothest (120 ms, like AirPlay).
- **Clipboard sharing in both directions.** Text, rich text, HTML and images. Items that
  password managers mark as private are never sent.
- **Drag and drop files.** Drop files or folders on the viewer window to send them to the
  host, or drop them on the host's menu-bar icon to send them to every viewer. They arrive
  in `~/Downloads`. Large files are sent in small pieces so the video keeps playing.
- **Flow control.** The viewer acknowledges every frame. When the link backs up, the host
  pauses encoding and lowers the bitrate instead of letting frames queue up.
- **Open at Login** setting on both apps. The host turns it on by default.

## Install

Homebrew:

```sh
brew tap conceptmates/macduo && brew trust conceptmates/macduo   # newer Homebrew asks to trust outside taps
brew install --cask conceptmates/macduo/mac-duo        # viewer (the Mac you sit at)
brew install --cask conceptmates/macduo/mac-duo-host   # host (the Mac being controlled)
```

Or with curl:

```sh
curl -fsSL https://raw.githubusercontent.com/conceptmates/mac-duo/main/install.sh | bash          # viewer
curl -fsSL https://raw.githubusercontent.com/conceptmates/mac-duo/main/install.sh | bash -s host  # host
curl -fsSL https://raw.githubusercontent.com/conceptmates/mac-duo/main/install.sh | bash -s both  # both
```

Run the same command again to update. Apple-silicon Macs get an arm64 build, Intel Macs a
universal one. The apps are signed with Mac Duo's own certificate rather than notarized by
Apple, so both installers clear the download quarantine flag.

## Build

```sh
./build.sh
```

This produces universal (`dist/`) and Apple-silicon-only (`dist/arm64/`) copies of
`Mac Duo.app` and `Mac Duo Host.app`. Requires macOS 14+ and Xcode.

Signing uses a local self-signed identity, so macOS keeps the host's Screen Recording
and Accessibility permissions across rebuilds. Point `SIGN_KC` / `SIGN_KC_PASS` at your
own keychain, or set `SIGN_ID`. Without either, the apps are signed ad-hoc and the
permissions must be granted again after each rebuild.

## First run

1. On the Mac to control, open **Mac Duo Host**. Allow Screen Recording and Accessibility
   when its window asks, then relaunch it.
2. On the other Mac, open **Mac Duo** and enter the pairing code from the host's menu.
   Allow local network access when macOS asks.

## Away from home

1. Install Tailscale on both Macs and turn it on. They must be in the same tailnet, or the
   host shared into the viewer's.
2. Connect once while the Macs are near each other. The host tells the viewer its Tailscale
   address. If they were never nearby, copy the address from the host's menu and enter it
   under **Mac Duo → Connection → Tailscale Address…**

**Connection** also offers *Direct Link Only* and *Tailscale Only* (`--link direct`,
`--link tailscale`; `--link auto` is the default). The host must be awake, so turn off
automatic sleep there. Over Tailscale the picture starts at a lower quality and improves as
far as the internet connection allows, and clipboards over 1 MB aren't sent (drop the file on the window instead).

## Layout

| Path | What |
|---|---|
| `Sources/BeamCore` | Wire protocol, TLS/PSK setup, clipboard, file transfer, login item |
| `Sources/BeamHost` | Capture, encoder, input injection, multi-viewer server, menu-bar app |
| `Sources/BeamView` | Viewer window, playout buffer, input capture |
| `Sources/BeamProbe` | CLI test client: latency, fps, file transfer |
| `tools/` | Icon renderer and test animations |

The internal names still say "Beam", the project's working title. Keeping the bundle IDs
the same lets existing permissions and pairing carry over.

## Releasing

Bump `VERSION`, commit, then run `tools/release.sh`. It builds and signs the apps, uploads
the zips to a GitHub release, and updates the casks in
[conceptmates/homebrew-macduo](https://github.com/conceptmates/homebrew-macduo).

## License

MIT. See [LICENSE](LICENSE).

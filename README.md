<p align="center">
  <img src="docs/macrdp/icon.png" width="128" height="128" alt="MacRDP icon">
</p>

<h1 align="center">MacRDP</h1>

<p align="center"><b>English</b> · <a href="README.ru.md">Русский</a></p>

<p align="center">
  A fast native Remote Desktop (RDP) client for macOS.<br>
  GPU rendering, hardware H.264 and your connections as a wall of all-in-one computers.
</p>

<p align="center">
  <a href="https://github.com/Uugsx/MacRDP/releases/latest"><b>⬇︎ Download the latest version</b></a>
  &nbsp;·&nbsp; macOS 27.2+ · Apple Silicon
  &nbsp;·&nbsp; <a href="#built-on-freerdp">built on FreeRDP</a>
</p>

<p align="center">
  <img src="docs/macrdp/main-grid.png" alt="MacRDP main window: connections shown as all-in-one computers">
</p>

> The app interface is currently in Russian. The screenshots below show it as it is.

## Features

- **Connections as all-in-one computers.** Every server gets its own colour, and its screen shows a snapshot of your last session. A list view is available too.
- **Sidebar:** Favourites, Devices, Recent, Apps and your own groups. Search, sorting and a reachability filter.
- **Passwords in the macOS Keychain.** No passwords in settings files; "Forget" removes a saved password.
- **Import of `.rdp` files** from Windows and other clients (passwords inside the files are not imported).
- **One-click port check:** see whether a server is reachable before you sign in.
- **Speed:** hardware H.264 decoding (RDPGFX/AVC), network auto-detection, a low-bandwidth profile for mobile internet and VPN.
- **Display:** HiDPI/Retina, fit to window, resolution follows the window size, full screen.
- **Resources:** shared clipboard (text, images, and files and folders in both directions) and sound from the remote computer.
- **Updates:** checks GitHub for a new version at launch (once a day) and from the MacRDP menu; it only tells you and opens the download page. Turn the launch check off: `defaults write FreeRDP.Mac MacRDPAutoUpdateCheck -bool NO`.
- Light and dark themes, keyboard shortcuts (⌘N, ⌘F, ⌘D, ⌘R, ⌘S, ⌘,).

## Speed

The main goal of MacRDP is a remote desktop on the Mac that feels responsive:

- **GPU rendering (Metal).** Remote frames are drawn by MacRDP's own Metal renderer instead of
  regular AppKit drawing. It also works on Retina at full resolution.
- **Hardware H.264 decoding.** The video stream from the server (RDPGFX/AVC) is decoded by the Mac's
  media engine. If it is not available, MacRDP falls back to the regular path and the picture keeps going.
- **Smooth trackpad scrolling.** Precise trackpad and Magic Mouse deltas are accumulated and sent to the
  server without jerks or page jumps.
- **Stable transport.** The connection runs over TCP, which is more reliable over VPN and mobile networks.
- **Built-in measurements.** Frame rate, decode and render time, input-to-frame latency, RTT and traffic
  (`defaults write FreeRDP.Mac MacRDPPerf -bool YES`) plus a separate rendering benchmark, so speed-ups
  are checked with numbers rather than by eye.

## Screenshots

| Connection list | Credentials |
| --- | --- |
| <img src="docs/macrdp/main-list.png" alt="List view"> | <img src="docs/macrdp/settings-credentials.png" alt="Credentials and the Keychain password"> |

| Display | Speed |
| --- | --- |
| <img src="docs/macrdp/settings-display.png" alt="Display settings"> | <img src="docs/macrdp/settings-speed.png" alt="Speed profile"> |

## Installation

1. Download `MacRDP-<version>.dmg` from [Releases](https://github.com/Uugsx/MacRDP/releases/latest).
2. Open the disk image and drag **MacRDP** to **Applications**.
3. First launch. The app is not notarized by Apple, so macOS asks for confirmation:
   open **System Settings → Privacy & Security** and click **Open Anyway** next to MacRDP.
   You only need to do this once.

   Or run a single command in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/MacRDP.app
   ```

**Requirements:** a Mac with Apple Silicon (M1 or later), macOS 27.2 or later.

> The first time a saved password is read, macOS may ask for Keychain access — click "Always Allow".

## Where data is stored

| What | Where |
| --- | --- |
| Connections and settings | `~/Library/Preferences/FreeRDP.Mac.plist` |
| Passwords | macOS Keychain (service `com.freerdp.MacRDP.v2`) |
| Session snapshots | `~/Library/Application Support/MacRDP/Thumbnails` (can be turned off in Appearance) |

## Building from source

You need the Xcode Command Line Tools, CMake, Ninja and libraries from Homebrew:

```bash
brew install cmake ninja openssl@3 ffmpeg json-c libusb libpng
```

```bash
cmake --preset macrdp-arm64-release
```

```bash
cmake --build --preset macrdp-arm64-release
```

The app is built at `build/mac-arm64-release-arm/client/Mac/cli/MacRDP.app`.

A disk image with all libraries bundled inside:

```bash
client/Mac/cli/package-macrdp.sh 1.0.0
```

The macOS client code lives in [`client/Mac`](client/Mac) (the connection window is [`client/Mac/cli/ConnectionDialog.m`](client/Mac/cli/ConnectionDialog.m)).
The icon is generated by [`client/Mac/cli/MacRDPIcon.swift`](client/Mac/cli/MacRDPIcon.swift).

## Built on FreeRDP

MacRDP is a standalone macOS app. It uses [FreeRDP](https://github.com/FreeRDP/FreeRDP) as its RDP
protocol engine: the encryption, networking and compression formats needed to talk to Windows. Many RDP
clients work this way: the protocol is shared, while speed and usability come from what is built on top.

Made in MacRDP (more than 10,000 lines of new code):

- the Metal renderer, H.264 decoder and frame handling improvements, smooth scrolling, speed measurements;
- the whole macOS app: connection window, settings, sign-in and certificate dialogs, clipboard;
- connection storage, Keychain passwords, `.rdp` import, session snapshots, the icon and the visual design.

The original FreeRDP readme: [README.FreeRDP.md](README.FreeRDP.md).

MacRDP is not affiliated with the FreeRDP project or with Microsoft. Remote Desktop Protocol and Windows are trademarks of Microsoft.

## License

[Apache License 2.0](LICENSE), same as FreeRDP. Copyright belongs to the FreeRDP authors and the MacRDP authors.

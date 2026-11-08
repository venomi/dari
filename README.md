# mRemoteNG for macOS

A native macOS client for mRemoteNG connection files (`confCons.xml` and backups exported on Windows).
RDP sessions run inside the app, as tabs in the detail pane, using an embedded FreeRDP 3 engine.
Other protocols are handed off to macOS apps (Screen Sharing for VNC, Terminal for SSH/Telnet, the browser for HTTP/S).

## Requirements

- macOS 13 or later, Xcode (Swift 5.9+)
- FreeRDP 3: `brew install freerdp pkg-config`
  - Installed somewhere other than Homebrew? Set `FREERDP_PREFIX` to its install prefix.

## Build

```sh
swift build                 # debug build
./build-app.sh              # release mRemoteNG.app + zip, FreeRDP dylibs bundled into Contents/Frameworks
```

`build-app.sh` signs with a Developer ID certificate when one is in the keychain, otherwise ad-hoc.

## Layout

- `Sources/CFreeRDPBridge/`: small C facade over libfreerdp3 (session thread, frame buffer, input)
- `Sources/mRemoteNGmac/RDP/`: Swift session wrapper, render/input view, tab manager
- `Sources/mRemoteNGmac/Parsing`, `Crypto/`: mRemoteNG file format and password decryption
- `scripts/bundle-dylibs.py`: copies the FreeRDP dependency closure into the app bundle

## Known limitations

- RDP clipboard, audio and drive redirection are not wired up yet.
- The Homebrew FreeRDP build pulls in ffmpeg (including GPL x264/x265) and targets the build machine's macOS version; build FreeRDP from source without ffmpeg/X11 before distributing.

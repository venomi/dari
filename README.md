# mRemoteNG for macOS

A native macOS client for mRemoteNG connections. It keeps its own encrypted connection list and imports and exports mRemoteNG files (`confCons.xml` and backups exported on Windows).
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

## Connections

- Add connections and folders with the + button, File ▸ New Connection / New Folder, or a folder's context menu. Changes are saved as they are made.
- The list lives in `~/Library/Application Support/mRemoteNG/connections.xml`: mRemoteNG's XML format with full-file encryption, under a random key kept in the login Keychain (`com.mremoteng.mac`). Without that Keychain item the file cannot be read, so use Export to back up or move connections.
- File ▸ Import Connections… (or dropping a file on the window) adds the connections of a mRemoteNG file to the list, asking for the file's password when it has one.
- File ▸ Export Connections… writes everything, and a row's Export… writes that connection or folder, to a mRemoteNG file fully encrypted with a password you choose. The file uses mRemoteNG's full-file encryption layout; opening it in mRemoteNG on Windows has not been tested.

## Layout

- `Sources/CFreeRDPBridge/`: small C facade over libfreerdp3 (session thread, frame buffer, input)
- `Sources/mRemoteNGmac/RDP/`: Swift session wrapper, render/input view, tab manager
- `Sources/mRemoteNGmac/Parsing`, `Crypto/`: mRemoteNG file format and encryption
- `Sources/mRemoteNGmac/Models/ConnectionStore.swift`: the encrypted connection list
- `scripts/bundle-dylibs.py`: copies the FreeRDP dependency closure into the app bundle

## RDP features

- Graphics pipeline (RDP 8+) with H.264/AVC444 and progressive RemoteFX on 32-bit sessions
- Remote pointer shapes, scaled with the desktop
- Clipboard text and images in both directions (polled every 0.5 s; also flows between sessions)
- Clipboard file copy in both directions: copy in Finder and paste in the session, or copy on the server and paste in Finder (files download when pasted, with a progress window showing the current file, size, speed and time left, and a Cancel button; Korean names are sent composed)
- Audio playback on the Mac ("Bring to this computer")
- "Disk Drives" shares the Mac home folder as drive `Mac`
- Automatic resize follows the tab size via the display control channel (Smart Size scales instead)
- Retina: sessions render at native pixel density with Windows scaling at 200%; toggle with Session ▸ Use Retina Resolution
- Korean input: with a Korean input source enabled on the Mac, sessions request the Korean layout and a Korean 103/106-key keyboard so the remote Windows IME composes Hangul. Han/Eng: tap right ⌘, the Han/Eng key on Apple Korean keyboards, or Caps Lock when Session ▸ Caps Lock Switches Korean/English is on

## Known limitations

- Microphone, printer, port and smart card redirection are not supported.
- Files copied on the server are only offered on the Mac, not to other open sessions; files copied from a server can no longer be pasted once that session disconnects or the server copies something else.
- The Homebrew FreeRDP build pulls in ffmpeg (including GPL x264/x265) and targets the build machine's macOS version; build FreeRDP from source without ffmpeg/X11 before distributing.

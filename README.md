# Dari

Dari is a native macOS remote connection manager. It keeps its own encrypted connection list and imports and exports mRemoteNG connection files (`confCons.xml` and backups exported on Windows).

> **Not affiliated with mRemoteNG.** Dari is an independent project, not an official macOS version of mRemoteNG and not endorsed or supported by the mRemoteNG project. mRemoteNG is named only to describe file compatibility. Please report problems with Dari here, not to mRemoteNG. See [NOTICE.md](NOTICE.md).

RDP, VNC and SSH sessions run inside the app, as tabs in the detail pane: RDP and VNC with embedded FreeRDP 3 and LibVNCClient engines, SSH with the system's OpenSSH client in an embedded terminal (SwiftTerm).
Android phones are mirrored and controlled over Wi-Fi in a tab as well, with adb and the scrcpy server bundled in the app (see [Android phones](#android-phones)).
Other protocols are handed off to macOS apps (Terminal for Telnet, the browser for HTTP/S).

## Install

Download `Dari-x.y.z-macOS.zip` from [Releases](https://github.com/venomi/dari/releases) (macOS 27.2 or later, Apple silicon), unzip it and move **Dari** to Applications.

### First launch: "Move to Trash?"

Dari is not yet signed with an Apple Developer ID or notarized by Apple. macOS marks everything downloaded from the internet, and for an app that is not notarized it only offers **Move to Trash** (or says the app "is damaged"); Control-click ▸ Open no longer gets past it on current macOS. Click **Done** (not Move to Trash), then remove the download mark once in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/Dari.app
```

Then open Dari as usual. Do this again after installing each new version, since each download is marked again. Alternatively, after the first refused launch, System Settings ▸ Privacy & Security ▸ **Open Anyway** allows that copy.

The command only removes the "downloaded from the internet" mark from Dari, so run it only for a copy you got from this repository. To check a download, compare `shasum -a 256 Dari-x.y.z-macOS.zip` with the SHA-256 in the release notes.

## Requirements (building from source)

- macOS 13 or later, Xcode (Swift 5.9+)
- FreeRDP 3: `brew install freerdp pkg-config`
  - Installed somewhere other than Homebrew? Set `FREERDP_PREFIX` to its install prefix.
- LibVNCClient: `brew install libvncserver`
  - Installed somewhere other than Homebrew? Set `LIBVNC_PREFIX` to its install prefix.
- Xcode's Metal Toolchain, to compile SwiftTerm's shaders: `xcodebuild -downloadComponent MetalToolchain`
- adb, bundled into the app for Android sessions: `brew install --cask android-platform-tools`
  - Elsewhere? Set `ADB` to its path.
  - `build-app.sh` also downloads the scrcpy server (`scripts/fetch-scrcpy-server.sh`, checked against its SHA-256) into `vendor/`. For a `swift build` run, run that script once.

## Build

```sh
swift build                 # debug build
./build-app.sh              # release Dari.app + zip, FreeRDP and LibVNCClient dylibs bundled into Contents/Frameworks
VERSION=1.1.0 ./build-app.sh  # the same, with a version number (see Versions and releases)
```

`build-app.sh` signs with a Developer ID certificate when one is in the keychain, otherwise ad-hoc.

## Connections

- Add connections and folders with the + button, File ▸ New Connection / New Folder, or a folder's context menu. Changes are saved as they are made.
- The list lives in `~/Library/Application Support/Dari/connections.xml`: mRemoteNG's XML format with full-file encryption, under a random key kept in the login Keychain (`io.github.venomi.dari`). Without that Keychain item the file cannot be read, so use Export to back up or move connections.
- File ▸ Import Connections… (or dropping a file on the window) adds the connections of a mRemoteNG file to the list, asking for the file's password when it has one.
- File ▸ Export Connections… writes everything, and a row's Export… writes that connection or folder, to a mRemoteNG file fully encrypted with a password you choose. The file uses mRemoteNG's full-file encryption layout; opening it in mRemoteNG on Windows has not been tested.

### Upgrading from "mRemoteNG for macOS"

Dari's first launch copies what the earlier name saved: settings (`com.mremoteng.mac`), the connection list (`~/Library/Application Support/mRemoteNG/`) and, when it is first read, the Keychain key. macOS may ask once whether Dari may use the key stored by the old app; choose Always Allow. The old copies are left in place and can be deleted once Dari shows your connections.

## Android phones

Protocol **Android** mirrors a phone's screen in a tab and controls it with the mouse and keyboard, over Wi-Fi. Nothing is installed on the phone: Dari's bundled adb pushes the scrcpy server to the phone for each session, and it ends with the session.

- **Pairing** (Android 11 or later). Turn on Settings ▸ Developer options ▸ Wireless debugging on the phone (Developer options appear after tapping Build number seven times in About phone). In the connection's edit sheet, click **Pair Phone…** and scan the QR code from "Pair device with QR code", or enter the address and six-digit code from "Pair device with pairing code". The phone and the Mac must be on the same network.
- A paired phone is found by its mDNS name, so the connection keeps working when the phone's address or Wireless debugging port changes. Wireless debugging must be on when connecting; Android turns it off on networks it has not seen before.
- **Android 10 and earlier** have no Wireless debugging: the pairing sheet's USB tab makes a phone connected by USB listen on Wi-Fi (`adb tcpip 5555`) until it restarts. A connection can also name any address the phone listens on, or the serial of a phone on USB.
- **Input**: click and drag to touch, right click (or Esc) for Back, middle click for Home, scroll to scroll, pinch on the trackpad to zoom. Text is composed by the Mac's input method; ASCII is typed, and other text (Korean, for example) is pasted through the phone's clipboard, which it replaces. ⌘C/⌘X/⌘V copy, cut and paste between the Mac and the phone; other ⌘ shortcuts are sent as Ctrl (⌘A, ⌘Z). The bar under the screen has Back, Home, Recent apps, volume, rotate, notifications, screen off and power.
- **Settings**: resolution limit, bit rate, H.264 or H.265, the phone's sound on the Mac (Android 11 or later), clipboard sync, turning the phone's screen off while mirroring, view only.
- The scrcpy server must match the protocol version the client speaks (`AndroidServer.version` and `scripts/fetch-scrcpy-server.sh`); update both together, after checking scrcpy's `doc/develop.md` for protocol changes.

## Languages

Settings (⌘,) ▸ General ▸ Language: System Default, English, 한국어, 日本語, 简体中文, 繁體中文, Deutsch, Français, Español, Português (Brasil), Русский. macOS sets an app's language at launch, so Dari offers to restart.

The translations are in `Localization/<language>.lproj/Localizable.strings`, keyed by the English text. After changing UI text:

```sh
scripts/localization.py keys     # list every key in the code (Localization/keys.json), from the Swift compiler
scripts/localization.py check    # per language: missing keys, unused keys, placeholder mismatches
```

Add the missing keys to each language, or put `{ "English": "translation" }` in a JSON file and run `scripts/localization.py write <language> <file.json>` to regenerate that language's file. Text that is not a SwiftUI literal needs `String(localized:)` to be found.

## Versions and releases

- `build-app.sh` writes the version shown to users (`CFBundleShortVersionString`, from `VERSION`, default 1.0.0) and a build number (`CFBundleVersion`, from `BUILD`, default the git commit count). Dari ▸ About Dari shows both.
- To release: pick the next version (major.minor.patch), run `VERSION=x.y.z ./build-app.sh`, tag the commit (`git tag vx.y.z && git push --tags`) and attach `Dari-x.y.z-macOS.zip` to a GitHub release with its changes.
- Update check: Dari ▸ Check for Updates…, and once a day at launch (Settings ▸ General ▸ Check for Updates Automatically), Dari reads the repository's latest release from the GitHub API and compares its tag with its own version. If it is newer it shows the release notes and offers Download (the attached zip, plus the release page), Later or Skip This Version. Nothing is downloaded or installed on its own, and the request sends only the app version (as the User-Agent).
- For the check to see a release, it must be published (not a draft or pre-release), its tag must be the version (`v1.2.0` or `1.2.0`), and the app built with `VERSION=1.2.0` should be attached as `Dari-1.2.0-macOS.zip`. The repository is `AppIdentity.githubRepository` in `Sources/Dari/Models/AppIdentity.swift`; update it if the repository is renamed (GitHub also redirects the old name).

## License

Dari is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full text.

Copyright © 2026 the Dari contributors.

The libraries bundled with the app keep their own licenses, all compatible with GPL-3.0 (see below).

## Notices and licenses

- [NOTICE.md](NOTICE.md): Dari's relationship to mRemoteNG, and the third-party software it bundles.
- `build-app.sh` collects the license texts of every bundled library (`scripts/collect-licenses.py`) into `Dari.app/Contents/Resources/ThirdPartyLicenses.txt`; Dari ▸ About Dari ▸ Licenses… shows them with the notice.

## Layout

- `Sources/CFreeRDPBridge/`: small C facade over libfreerdp3 (session thread, frame buffer, input)
- `Sources/CVNCBridge/`: small C facade over LibVNCClient (session thread, frame buffer, input)
- `Sources/Dari/RDP/`, `VNC/`: Swift session wrappers and input views for each protocol
- `Sources/Dari/Sessions/`: tab manager and the shared render view
- `Sources/Dari/SSH/`: SSH tab (OpenSSH in a SwiftTerm terminal), its shared control connection, an SFTP v3 client and the remote file panel
- `Sources/Dari/Parsing`, `Crypto/`: mRemoteNG file format and encryption
- `Sources/Dari/Models/ConnectionStore.swift`: the encrypted connection list
- `Sources/Dari/App/`: About window, the language setting and the update check
- `Localization/`: translations, one `.lproj` folder per language
- `scripts/bundle-dylibs.py`: copies the FreeRDP and LibVNCClient dependency closure into the app bundle
- `scripts/collect-licenses.py`, `scripts/localization.py`: license notices and translation checks

## RDP features

- Mouse side buttons (4 and 5) are Windows' Back and Forward.
- Keys and buttons that macOS takes mid-press (Mission Control on a mouse button or ⌃↑, ⌘Tab, a hot key) are released on the remote: when the app or window loses focus, and before the next mouse or wheel event if the Mac no longer holds them. Otherwise Windows would keep Ctrl held (the wheel zooms) or the middle button held (auto-scroll).
- Graphics pipeline (RDP 8+) with H.264/AVC444 and progressive RemoteFX on 32-bit sessions
- Remote pointer shapes, scaled with the desktop
- Clipboard text and images in both directions (polled every 0.5 s; also flows between sessions)
- Clipboard file copy in both directions: copy in Finder and paste in the session, or copy on the server and paste in Finder (files download when pasted, with a progress window showing the current file, size, speed and time left, and a Cancel button; Korean names are sent composed)
- Drag files or folders from Finder onto a session to copy them there: they go on that session's clipboard, the drop point is clicked to focus the window under it, and Ctrl+V is sent, so they land in that window's current folder (not in a folder icon you drop them on). Needs clipboard redirection on
- Audio playback on the Mac ("Bring to this computer")
- "Disk Drives" shares the Mac home folder as drive `Mac`
- Automatic resize follows the tab size via the display control channel (Smart Size scales instead)
- Retina: sessions render at native pixel density with Windows scaling at 200%; toggle with Session ▸ Use Retina Resolution
- Korean input: with a Korean input source enabled on the Mac, sessions request the Korean layout and a Korean 103/106-key keyboard so the remote Windows IME composes Hangul. Han/Eng: tap right ⌘, the Han/Eng key on Apple Korean keyboards, or Caps Lock when Session ▸ Caps Lock Switches Korean/English is on. For Ubuntu and other GNOME desktops, set the connection's Remote OS to Linux, which sends Shift+Space: GNOME Remote Desktop does not pass right Alt or the Hangul key on to ibus-hangul
- Shortcuts: ⌘ acts as Ctrl (⌘V sends Ctrl+V) and as the Windows key when tapped alone. With Remote OS set to Linux, ⌘C sends Ctrl+Insert, which copies in terminals as well as other apps (Ctrl+C would stop the running command). In a Linux terminal, paste with ⌘⇧V (Ctrl+Shift+V); Ctrl+V there inserts the next key literally

## VNC features

- Connects to Macs (Screen Sharing or Remote Management turned on) and to Linux or other VNC servers; use the VNC or ARD protocol
- Sign-in with a VNC password or, for Macs, an account name and password; saved credentials are used first, otherwise the app asks
- With Automatic Resize on (the default; "Resize Remote Desktop to Fit the Tab" in the VNC settings), the remote desktop follows the tab size, in points, on servers that offer the ExtendedDesktopSize extension (e.g. TigerVNC). Other servers, and Smart Size, keep their size and the desktop is scaled to fit the tab. Frames are decoded on the session thread into shared GPU memory (two IOSurfaces, swapped per update) and scaled by Core Animation, so the main thread does no per-frame copying or drawing, even for 5K/6K Macs
- Remote pointer shapes where the server sends them
- Clipboard text in both directions (UTF-8 with servers that support the extended clipboard, Latin-1 otherwise)
- "View Only" sends no input
- Speed settings per connection: Image Quality (Fast, Balanced, High: the JPEG quality of the Tight encoding), Encoding, Compression and Colors (Thousands halves the data with little visible loss; 256 colors sends the least). mRemoteNG's default encoding value, Hextile, is treated as Automatic. Image Quality and Thousands of colors are saved in this app's own `VNCImageQuality` and `VNC16BitColor` attributes, which mRemoteNG on Windows drops when it saves the file
- Keyboard: for a Mac, ⌘ and ⌥ are the remote Command and Option keys. For other servers ⌘ acts as Ctrl in shortcuts (⌘C sends Ctrl+C) and as the Super key when tapped alone, right ⌘ tapped alone sends Han/Eng, and ⌥ is Alt. Text is composed by the remote computer's input method
- Korean and other composed text on a Mac: macOS Screen Sharing types the characters it receives without running its own input method, so the text is composed by this Mac's input method and the finished characters are sent (Unicode keysyms); the syllable being composed shows at the bottom of the session until it is finished. Switch Korean/English on this Mac as usual (Caps Lock, the Han/Eng key, or right ⌘ tapped alone); the remote Mac's input source does not matter
- Pointers from a Retina Mac, which Screen Sharing sends at twice the desktop's scale, are shown at their real size

## SSH features

- Runs `/usr/bin/ssh` in a terminal tab, so host keys (`~/.ssh/known_hosts`), keys, the ssh agent and `~/.ssh/config` work as in Terminal; host key questions are answered in the tab
- A saved password is typed at ssh's own password prompt (`user@host's password:` or `(user@host) Password:`), once per connection; if it is refused, or the prompt names another host (for example through a `~/.ssh/config` alias), the prompt is left to you. Prompts from the server, such as sudo's, never get it
- SSH Options are passed to ssh as extra command-line options (`-A -o ServerAliveInterval=30`)
- Font and size in Settings (⌘,) ▸ Terminal, for all SSH tabs including open ones; ⌘+ and ⌘- (Session menu) change the size and ⌘0 resets it to 13 pt
- Copy and paste with ⌘C and ⌘V, ⌘W closes the tab; ⌥ types special characters as in Terminal rather than acting as Meta
- Logging out closes the tab; when ssh itself fails (refused, timed out, connection lost) the tab stays open with ssh's message and a Reconnect button

### Remote files (upload and download)

- A file panel beside the terminal (Session ▸ Show Remote Files, ⇧⌘F) lists the server's files over SFTP. It takes 15% of the tab's width; drag the divider to change that, and the new share is kept for every SSH tab and the next launch. Click a column header (Name, Size, Modified) to sort by it, again to reverse; folders stay on top, and the order is kept the same way. It uses the tab's own connection: ssh runs as an OpenSSH control master (`ControlMaster`, a per-tab socket in `/tmp/mremoteng-<uid>/`, `ControlPersist`), so there is no second sign-in. The tab ends the master when it closes
- Upload: drop files or folders from the Finder on the terminal (into the shell's current folder) or on the panel (into the folder shown, or onto a folder row). Items that already exist are replaced, skipped or the upload cancelled, as you choose
- Download: drag files or folders from the panel to the Finder or the desktop, double-click a file (to Downloads), or use the context menu (Download to Downloads, Download To…). A name that is taken gets a number
- Transfers run one at a time, with progress and Cancel at the bottom of the panel
- The panel follows the shell's folder when the shell reports it (OSC 7). Most servers' shells don't over SSH; the panel's ⋯ menu ▸ Report Terminal Folder… has the one line to add to `~/.bashrc` or `~/.zshrc`. Without it, files dropped on the terminal go to the folder shown in the panel. Reports from another machine (a nested ssh) are ignored
- Files move as the user who signed in, not one switched to with `sudo` or `su`. The server needs the SFTP subsystem (on by default in OpenSSH)

## Known limitations

- Microphone, printer, port and smart card redirection are not supported.
- Files copied on the server are only offered on the Mac, not to other open sessions; files copied from a server can no longer be pasted once that session disconnects or the server copies something else.
- VNC: no file transfer or audio; remote resize only on servers with ExtendedDesktopSize; the Auth Mode and proxy settings are not used.
- LibVNCClient is GPL-2.0-or-later, so a distributed build falls under the GPL.
- The Homebrew FreeRDP build pulls in ffmpeg (including GPL x264/x265) and targets the build machine's macOS version; build FreeRDP from source without ffmpeg/X11 before distributing.

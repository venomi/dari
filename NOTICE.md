# Dari — notices

## Relationship to mRemoteNG

Dari is an independent project. It is **not affiliated with, endorsed by or supported by the mRemoteNG project** or its developers, and it is not an official macOS version of mRemoteNG.

The name mRemoteNG appears in Dari only to describe compatibility: Dari reads and writes mRemoteNG connection files (`confCons.xml`), including their encryption. Please report problems with Dari to Dari's own issue tracker, not to mRemoteNG.

Dari was modelled on mRemoteNG for Windows (<https://github.com/mRemoteNG/mRemoteNG>, GPL-2.0): its connection settings, file format and tabbed layout. It was developed in November 2026 as "mRemoteNG for macOS", modified and extended for macOS (embedded RDP, VNC and SSH sessions, SFTP file transfers, an encrypted connection store), and renamed Dari on 28 November 2026.

## License

Dari itself is licensed under the GNU General Public License, version 3 or (at your option) any later version (GPL-3.0-or-later); see `LICENSE`. Copyright © 2026 the Dari contributors.

## Third-party software

Dari's app bundle includes the libraries below. The full license texts are in `Dari.app/Contents/Resources/ThirdPartyLicenses.txt`, and in the app under Dari ▸ About Dari ▸ Licenses.

| Component | Used for | License |
|---|---|---|
| FreeRDP 3 (with WinPR) | RDP sessions | Apache-2.0 |
| LibVNCClient (libvncserver) | VNC and ARD sessions | GPL-2.0-or-later |
| SwiftTerm | SSH terminal | MIT |
| adb (Android SDK Platform-Tools) | Android sessions: pairing and connecting to phones | Apache-2.0 and others (its `NOTICE.txt`) |
| scrcpy server | Android sessions: runs on the phone, sends its screen and sound | Apache-2.0 |
| CryptoSwift | Legacy AES-CBC files | zlib-style |
| FFmpeg (libavcodec and others) | FreeRDP audio and video codecs | GPL-3.0-or-later (Homebrew build) |
| x264, x265 | via FFmpeg | GPL-2.0-or-later |
| OpenSSL | TLS for RDP | Apache-2.0 |
| LAME, mpg123, libusb | via FreeRDP and FFmpeg | LGPL |
| dav1d, libvpx, opus, svt-av1, libvmaf, libjpeg-turbo, jansson, libcbor, libfido2, uriparser, xz, libX11 and X.org libraries | via FreeRDP and FFmpeg | BSD, MIT, IJG and similar permissive licenses |

The list in the app is generated from the libraries actually bundled when `build-app.sh` runs (`scripts/collect-licenses.py`), so it stays exact when Homebrew versions change.

The OpenSSH client (`/usr/bin/ssh`) that SSH tabs run is part of macOS and is not bundled.

Android sessions speak the protocol of scrcpy (<https://github.com/Genymobile/scrcpy>, Apache-2.0) with the scrcpy server; Dari's client side is its own, written in Swift. Dari is not affiliated with Genymobile or the scrcpy project.

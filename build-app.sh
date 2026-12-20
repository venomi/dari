#!/bin/bash
set -euo pipefail

APP_NAME="Dari"
BUNDLE_ID="io.github.venomi.dari"
# Version shown to users (CFBundleShortVersionString) and the build number
# (CFBundleVersion). Override per build: VERSION=1.2.0 BUILD=42 ./build-app.sh
VERSION="${VERSION:-1.0.0}"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
# The Swift code targets macOS 13; the bundled libraries may need more (below).
MIN_MACOS="13.0"
BINARY_TARGET="Dari"
APP_BUNDLE="${APP_NAME}.app"
ENTITLEMENTS="Dari.entitlements"

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

echo "▶ Building release binary..."
swift build -c release --arch arm64 2>&1 | grep -v "^$"

BINARY_PATH=".build/release/${BINARY_TARGET}"

echo "▶ Creating .app bundle..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${BINARY_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

# ── FreeRDP libraries ────────────────────────────────────────────────────────
echo "▶ Bundling FreeRDP libraries..."
python3 scripts/bundle-dylibs.py "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

# ── Android: adb and the scrcpy server ──────────────────────────────────────
# adb comes from Android's platform-tools (brew install --cask android-platform-tools,
# or ADB=/path/to/adb); the scrcpy server is downloaded and checked by its script.
echo "▶ Bundling adb and the scrcpy server..."
ADB_SRC="${ADB:-$(command -v adb || true)}"
if [ -z "${ADB_SRC}" ]; then
    echo "error: adb not found. Install it: brew install --cask android-platform-tools" >&2
    exit 1
fi
ADB_SRC="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "${ADB_SRC}")"
mkdir -p "${APP_BUNDLE}/Contents/Helpers"
cp "${ADB_SRC}" "${APP_BUNDLE}/Contents/Helpers/adb"
export ADB_NOTICE="$(dirname "${ADB_SRC}")/NOTICE.txt"
scripts/fetch-scrcpy-server.sh
cp vendor/scrcpy/scrcpy-server-v* "${APP_BUNDLE}/Contents/Resources/"

# ── Localizations and notices ───────────────────────────────────────────────
echo "▶ Copying localizations and license notices..."
LOCALIZATIONS_XML=""
for lproj in Localization/*.lproj; do
    cp -R "${lproj}" "${APP_BUNDLE}/Contents/Resources/"
    lang="$(basename "${lproj}" .lproj)"
    LOCALIZATIONS_XML+="        <string>${lang}</string>"$'\n'
done
cp NOTICE.md "${APP_BUNDLE}/Contents/Resources/NOTICE.md"
cp LICENSE "${APP_BUNDLE}/Contents/Resources/LICENSE"
python3 scripts/collect-licenses.py "${APP_BUNDLE}" > "${APP_BUNDLE}/Contents/Resources/ThirdPartyLicenses.txt"

# ── Minimum macOS ───────────────────────────────────────────────────────────
# Homebrew builds its libraries for the Mac it runs on, so the bundle can need a
# newer macOS than the Swift code. Declare the highest requirement, so an older
# Mac refuses to open the app instead of crashing at launch.
for f in "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" "${APP_BUNDLE}"/Contents/Frameworks/*.dylib "${APP_BUNDLE}"/Contents/Helpers/*; do
    v=$(vtool -show-build "$f" 2>/dev/null | awk '/minos/ {print $2; exit}')
    if [ -n "$v" ] && [ "$(printf '%s\n%s\n' "$MIN_MACOS" "$v" | sort -V | tail -1)" = "$v" ]; then
        MIN_MACOS="$v"
    fi
done
echo "▶ Minimum macOS: ${MIN_MACOS}"

# ── Info.plist ──────────────────────────────────────────────────────────────
cat > "${APP_BUNDLE}/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
${LOCALIZATIONS_XML}
    </array>
    <key>CFBundleVersion</key>
    <string>${BUILD}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleSignature</key>
    <string>????</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Dari is not affiliated with or endorsed by the mRemoteNG project.</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>xml</string>
            </array>
            <key>CFBundleTypeName</key>
            <string>mRemoteNG Connections File</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
        </dict>
    </array>
    <key>NSAppleEventsUsageDescription</key>
    <string>Dari uses Terminal to open Telnet and other connections.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Dari connects to computers and Android phones on your network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_adb-tls-pairing._tcp</string>
        <string>_adb-tls-connect._tcp</string>
        <string>_adb._tcp</string>
    </array>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "${APP_BUNDLE}/Contents/PkgInfo"

# ── App Icon ─────────────────────────────────────────────────────────────────
echo "▶ Installing app icon..."
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUNDLED_ICNS="${SCRIPT_DIR}/Sources/Dari/Resources/AppIcon.icns"
ICONSET_DIR="$(mktemp -d -t dari)/Dari.iconset"
ICNS_OUT="${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

if [ -f "${BUNDLED_ICNS}" ]; then
    cp "${BUNDLED_ICNS}" "${ICNS_OUT}"
    echo "  App icon installed (bundled .icns)."
else
    # Generate macOS-style icon via Python/Pillow
    mkdir -p "${ICONSET_DIR}"
    python3 - "${ICONSET_DIR}" << 'PYEOF'
import sys, math, os
from PIL import Image, ImageDraw, ImageFilter

def create_icon(size=1024):
    s = size / 1024.0
    img = Image.new('RGBA', (size, size), (0,0,0,0))
    strip = Image.new('RGBA', (1, size))
    for y in range(size):
        t = y / (size - 1)
        strip.putpixel((0, y), (int(21+(13-21)*t), int(101+(71-101)*t), int(192+(161-192)*t), 255))
    bg = strip.resize((size, size), Image.NEAREST)
    cr = int(size * 0.22)
    mask = Image.new('L', (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0,0,size-1,size-1], radius=cr, fill=255)
    bg.putalpha(mask); img.paste(bg, mask=bg.split()[3])
    hl = Image.new('RGBA', (size, size), (0,0,0,0))
    ImageDraw.Draw(hl).ellipse([int(-0.25*size),int(-0.35*size),int(1.25*size),int(0.45*size)], fill=(255,255,255,22))
    img.alpha_composite(hl)
    draw = ImageDraw.Draw(img)
    lw = max(3, int(38*s))
    mx1,my1,mx2,my2,mr = int(90*s),int(155*s),int(934*s),int(660*s),int(30*s)
    draw.rounded_rectangle([mx1,my1,mx2,my2], radius=mr, outline=(255,255,255,215), width=lw)
    ip = lw+int(5*s)
    draw.rounded_rectangle([mx1+ip,my1+ip,mx2-ip,my2-ip], radius=max(2,mr-ip//2), fill=(200,220,255,28))
    cx = size//2; sn_h=int(92*s); sn_w=int(64*s)
    draw.rectangle([cx-sn_w//2,my2,cx+sn_w//2,my2+sn_h], fill=(255,255,255,195))
    bw,bh = int(255*s),int(25*s)
    draw.rounded_rectangle([cx-bw//2,my2+sn_h,cx+bw//2,my2+sn_h+bh], radius=bh//2, fill=(255,255,255,195))
    sc_cx=(mx1+mx2)//2; sc_cy=(my1+my2)//2-int(10*s)
    hub_r=int(52*s); spoke_r=int(34*s); arm=int(190*s); line_w=max(2,int(15*s))
    spokes=[(int(sc_cx+arm*math.cos(math.radians(d))),int(sc_cy+arm*math.sin(math.radians(d)))) for d in [270,30,150]]
    for sp in spokes: draw.line([sc_cx,sc_cy,sp[0],sp[1]], fill=(255,255,255,160), width=line_w)
    draw.ellipse([sc_cx-hub_r,sc_cy-hub_r,sc_cx+hub_r,sc_cy+hub_r], fill=(255,255,255,255))
    hd=int(22*s); draw.ellipse([sc_cx-hd,sc_cy-hd,sc_cx+hd,sc_cy+hd], fill=(25,80,180,200))
    for sp in spokes: draw.ellipse([sp[0]-spoke_r,sp[1]-spoke_r,sp[0]+spoke_r,sp[1]+spoke_r], fill=(255,255,255,205))
    return img

iconset = sys.argv[1]
base = create_icon(1024)
for sz in [16,32,64,128,256,512,1024]:
    base.resize((sz,sz),Image.LANCZOS).save(f'{iconset}/icon_{sz}x{sz}.png')
    if sz<=512: base.resize((sz*2,sz*2),Image.LANCZOS).save(f'{iconset}/icon_{sz}x{sz}@2x.png')
print('Icon generated.')
PYEOF
    if iconutil -c icns "${ICONSET_DIR}" -o "${ICNS_OUT}" 2>/dev/null; then
        echo "  App icon generated and installed."
        cp "${ICNS_OUT}" "${BUNDLED_ICNS}" 2>/dev/null || true
    fi
    rm -rf "${ICONSET_DIR}"
fi

# ── Code Signing ─────────────────────────────────────────────────────────────
echo "▶ Signing..."

# Detect Developer ID Application certificate
DEV_ID=$(security find-identity -v -p codesigning 2>/dev/null \
    | grep "Developer ID Application" \
    | head -1 \
    | sed 's/.*"\(.*\)".*/\1/' || true)

if [ -n "$DEV_ID" ]; then
    echo "  Developer ID found: ${DEV_ID}"
    for lib in "${APP_BUNDLE}"/Contents/Frameworks/*.dylib "${APP_BUNDLE}"/Contents/Helpers/*; do
        codesign --force --sign "${DEV_ID}" --options runtime --timestamp "$lib"
    done
    codesign --force --sign "${DEV_ID}" \
        --entitlements "${ENTITLEMENTS}" \
        --options runtime \
        --timestamp \
        "${APP_BUNDLE}"
    echo "  Signed with Developer ID (hardened runtime + timestamp)."
    SIGNED_WITH_DEV_ID=true
else
    echo "  No Developer ID — using ad-hoc signature."
    for lib in "${APP_BUNDLE}"/Contents/Frameworks/*.dylib; do
        codesign --force --sign - "$lib"
    done
    codesign --force --sign - --options runtime "${APP_BUNDLE}"/Contents/Helpers/*
    # Ad-hoc signatures carry no Team ID, so hardened-runtime library validation
    # would refuse the bundled FreeRDP dylibs. Developer ID builds keep it on.
    ADHOC_ENTITLEMENTS="$(mktemp -t dari-entitlements).plist"
    cp "${ENTITLEMENTS}" "${ADHOC_ENTITLEMENTS}"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "${ADHOC_ENTITLEMENTS}"
    codesign --force --sign - \
        --entitlements "${ADHOC_ENTITLEMENTS}" \
        --options runtime \
        "${APP_BUNDLE}"
    SIGNED_WITH_DEV_ID=false
fi

codesign --verify --deep --strict "${APP_BUNDLE}" && echo "  Signature OK."

# ── Package ───────────────────────────────────────────────────────────────────
echo "▶ Creating distribution ZIP..."
ZIP_NAME="${APP_NAME}-${VERSION}-macOS.zip"
rm -f "${ZIP_NAME}"
ditto -c -k --keepParent "${APP_BUNDLE}" "${ZIP_NAME}"

# ── Notarization (only when Developer ID is available) ───────────────────────
if [ "${SIGNED_WITH_DEV_ID}" = true ]; then
    echo ""
    echo "▶ Notarization"
    echo "  To notarize (removes Gatekeeper warning for all users):"
    echo ""
    echo "  1. Create an App-Specific Password at appleid.apple.com"
    echo "     and store it: xcrun notarytool store-credentials AC_PASSWORD"
    echo "         --apple-id  your@email.com"
    echo "         --team-id   XXXXXXXXXX   (from developer.apple.com)"
    echo "         --password  <app-specific-password>"
    echo ""
    echo "  2. Submit and wait:"
    echo "     xcrun notarytool submit ${ZIP_NAME} \\"
    echo "         --keychain-profile AC_PASSWORD --wait"
    echo ""
    echo "  3. Staple the ticket:"
    echo "     xcrun stapler staple ${APP_BUNDLE}"
    echo "     ditto -c -k --keepParent ${APP_BUNDLE} ${ZIP_NAME}  # rezip"
    echo ""
    echo "  Or run: ./notarize.sh (if it exists)"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
BUNDLE_SIZE=$(du -sh "${APP_BUNDLE}" | cut -f1)
ZIP_SIZE=$(du -sh "${ZIP_NAME}" | cut -f1)

echo ""
echo "✅ Done!"
echo "   App bundle : ${APP_BUNDLE} (${BUNDLE_SIZE})"
echo "   ZIP        : ${ZIP_NAME} (${ZIP_SIZE})"
if [ "${SIGNED_WITH_DEV_ID}" = true ]; then
    echo "   Signed     : Developer ID (notarize to remove Gatekeeper warning)"
else
    echo "   Signed     : ad-hoc — recipients must Right-click > Open first time"
    echo ""
    echo "   To enable Gatekeeper-free distribution, you need:"
    echo "   1. Apple Developer Program — https://developer.apple.com/programs/"
    echo "      (enroll, \$99/year)"
    echo "   2. In Xcode: Settings > Accounts > Manage Certificates"
    echo "      → create 'Developer ID Application' certificate"
    echo "   3. Re-run this script — it will auto-detect and use the certificate"
fi

#!/bin/sh
# Builds dist/BrotherICA-<version>.pkg, which installs the module to /Library/Image Capture/Devices.
#
# Without further settings the module is signed ad hoc and the package stays unsigned, which is enough for
# this Mac. For other Macs set CODESIGN_IDENTITY and INSTALLER_IDENTITY to Developer ID certificates.
set -eu

cd "$(dirname "$0")/.."

version=${VERSION:-0.1.0}
identifier=local.brscan.BrotherICA
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root=$work/root
app="$root/Library/Image Capture/Devices/BrotherICA.app"
pkg=dist/BrotherICA-$version.pkg

swift build -c release --product BrotherICA

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" dist
cp .build/release/BrotherICA "$app/Contents/MacOS/BrotherICA"
sed "s/@VERSION@/$version/g" packaging/Info.plist > "$app/Contents/Info.plist"
cp packaging/Resources/DeviceInfo.plist packaging/Resources/DeviceMatchingInfo.plist "$app/Contents/Resources/"

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --strict "$app"

# The installer would otherwise move the module to any other copy of this bundle it finds on the disk.
pkgbuild --analyze --root "$root" "$work/component.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$work/component.plist"

set -- --root "$root" --component-plist "$work/component.plist" --scripts packaging/scripts \
    --identifier "$identifier" --version "$version" --install-location /
if [ -n "${INSTALLER_IDENTITY:-}" ]; then
    set -- "$@" --sign "$INSTALLER_IDENTITY" --timestamp
fi
pkgbuild "$@" "$pkg"

echo "$pkg"

#!/bin/bash
# Build both Swift executables without writing into the tracked app bundle.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
template="$root/resources/llama-menu.app"
out=${1:-"$root/.build"}
[[ "$out" = /* ]] || out="$PWD/$out"
# Check the nearest existing directory before mkdir can touch the template.
parent=$out
while [[ ! -d "$parent" ]]; do parent=${parent%/*}; parent=${parent:-/}; done
parent=$(cd -- "$parent" && pwd -P)
case "$parent/" in
    "$template/"*) echo 'build.sh: output must not be inside the tracked app bundle' >&2; exit 1 ;;
esac
mkdir -p "$out"
out=$(cd -- "$out" && pwd -P)
app="$out/llama-menu.app"
launcher="$out/llama-launch"
if [[ "$app" -ef "$template" ]]; then
    echo 'build.sh: output must not be the tracked app bundle' >&2
    exit 1
fi
if [[ -L "$app" ]] || { [[ -e "$app" ]] &&
    [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null) != com.local.llama-menu ]]; }; then
    echo 'build.sh: refusing to replace output that is not a llama-menu bundle' >&2
    exit 1
fi
if [[ -L "$launcher" || ( -e "$launcher" && ! -f "$launcher" ) ]]; then
    echo 'build.sh: refusing to replace unexpected llama-launch output' >&2
    exit 1
fi
if ! xcrun --find swiftc >/dev/null; then
    echo 'build.sh: install Xcode or Xcode Command Line Tools (xcode-select --install).' >&2
    exit 1
fi

# Keep temporary checkout paths out of Swift's embedded source locations.
cd -- "$root"
target="$(uname -m)-apple-macosx14.0"
src=Sources
shared=("$src/Shared/Launch/LaunchCore.swift" "$src/Shared/Launch/OwnedChild.swift"
    "$src/Shared/Discovery/ProbeClient.swift" "$src/Shared/Discovery/ServerInventory.swift"
    "$src/Shared/Tailnet/TailnetValidation.swift" "$src/Shared/Tailnet/GatewayPublication.swift")
stage=$(mktemp -d "$out/.llama-build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
staged_app="$stage/llama-menu.app"

xcrun swiftc -target "$target" -file-prefix-map "$root=." -Xlinker -reproducible \
    -o "$stage/llama-launch" "${shared[@]}" \
    "$src/CLI/Tailnet.swift" "$src/CLI/TailnetGateway.swift" "$src/CLI/TailnetRelay.swift" "$src/CLI/llama-launch.swift"
ditto "$template" "$staged_app"
iconset="$stage/Robot.iconset"
mkdir -p "$iconset" "$staged_app/Contents/Resources" "$staged_app/Contents/MacOS"
xcrun swift scripts/render-app-icon.swift "$iconset"
/usr/bin/iconutil -c icns -o "$staged_app/Contents/Resources/Robot.icns" "$iconset"

# Selector stubs can make the app's objc_msgSend GOT slot vary between links.
menu_flags=(-Xlinker -reproducible)
frontend_help=$(xcrun swiftc -frontend -help-hidden)
if printf '%s\n' "$frontend_help" | grep -Eq '^[[:space:]]*-disable-objc-msgsend-selector-stubs([[:space:]]|$)'; then
    menu_flags+=(-Xfrontend -disable-objc-msgsend-selector-stubs)
fi
xcrun swiftc -target "$target" -file-prefix-map "$root=." "${menu_flags[@]}" \
    -o "$staged_app/Contents/MacOS/llama-menu" \
    "${shared[@]}" "$src/Menu/MemoryProtection.swift" "$src/Menu/MenuObservation.swift" "$src/Menu/llama-menu.swift" -framework Cocoa
/usr/bin/codesign --force --sign - --timestamp=none "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"

# Retire the previous bundle inside our private stage rather than deleting
# directly at the user-supplied output path.
if [[ -d "$app" ]]; then mv -- "$app" "$stage/previous.app"; fi
mv -- "$staged_app" "$app"
mv -- "$stage/llama-launch" "$launcher"

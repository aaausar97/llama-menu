#!/bin/bash
# Build both Swift executables without writing into the tracked app bundle.
set -eu

root=$(cd -- "$(dirname -- "$0")" && pwd)
out=${1:-"$root/.build"}
mkdir -p "$out"
out=$(cd -- "$out" && pwd)
if [[ "$out/llama-menu.app" -ef "$root/llama-menu.app" ]]; then
    echo 'build.sh: output must not be the tracked app bundle' >&2
    exit 1
fi
if ! xcrun --find swiftc >/dev/null; then
    echo 'build.sh: install Xcode or Xcode Command Line Tools (xcode-select --install).' >&2
    exit 1
fi

target="$(uname -m)-apple-macosx14.0"
shared=("$root/LaunchCore.swift" "$root/OwnedChild.swift" "$root/ProbeClient.swift" "$root/ServerInventory.swift"
    "$root/Tailnet.swift" "$root/GatewayPublication.swift")
xcrun swiftc -target "$target" -o "$out/llama-launch" "${shared[@]}" \
    "$root/TailnetGateway.swift" "$root/TailnetRelay.swift" "$root/llama-launch.swift"
ditto "$root/llama-menu.app" "$out/llama-menu.app"
mkdir -p "$out/llama-menu.app/Contents/MacOS"
xcrun swiftc -target "$target" -o "$out/llama-menu.app/Contents/MacOS/llama-menu" \
    "${shared[@]}" "$root/MenuObservation.swift" "$root/llama-menu.swift" -framework Cocoa

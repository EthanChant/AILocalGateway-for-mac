#!/bin/bash
# Runs `swift <arguments>` for this package, e.g. `Scripts/swiftpm.sh build` or `Scripts/swiftpm.sh test`.
#
# Normally this is the same as calling `swift` directly. It exists for one broken setup: Command Line
# Tools that were updated over an old install can keep stale "*.private.swiftinterface" files next to
# SwiftPM's PackageDescription library, and then every package fails with "Invalid manifest". In that
# case SwiftPM is pointed at a clean copy of those libraries inside .build/ instead.
set -euo pipefail
cd "$(dirname "$0")/.."

libs="$(dirname "$(dirname "$(xcrun --find swift)")")/lib/swift/pm"
stale="$libs/ManifestAPI/PackageDescription.swiftmodule/arm64-apple-macos.private.swiftinterface"
current="$libs/ManifestAPI/libPackageDescription.dylib"
if [[ -f "$stale" && "$stale" -ot "$current" ]]; then
    copy="$PWD/.build/pm-libs"
    if [[ ! -d "$copy" ]]; then
        mkdir -p "$copy"
        cp -R "$libs/ManifestAPI" "$libs/PluginAPI" "$copy/"
        find "$copy" -name '*.private.swiftinterface' -delete
    fi
    export SWIFTPM_CUSTOM_LIBS_DIR="$copy"
fi

# Swift Testing's macro plugin lives in a folder of its own. With Command Line Tools alone (no Xcode),
# SwiftPM does not always tell the compiler about it, and tests then fail to compile, so name it here.
flags=()
testing="$(dirname "$libs")/host/plugins/testing"
if [[ -d "$testing" && $# -gt 0 && ( "$1" == "build" || "$1" == "test" ) ]]; then
    flags=(-Xswiftc -plugin-path -Xswiftc "$testing")
fi
command="${1:-}"
[[ $# -gt 0 ]] && shift
exec swift $command ${flags[@]+"${flags[@]}"} "$@"

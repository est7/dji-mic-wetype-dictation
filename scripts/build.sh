#!/bin/sh
# Build, test, check, install, or package dji-mic-wetype-dictation.
#   scripts/build.sh build     compile for this Mac into .build/
#   scripts/build.sh test      compile and run the unit tests
#   scripts/build.sh check     validate the Karabiner rule (structure; Karabiner lint when installed)
#   scripts/build.sh install   build, then copy the helper to ~/.local/bin (the path the rule calls)
#   scripts/build.sh dist      universal binary + rule + docs as dist/*.tar.gz (+ .sha256)
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
name=dji-mic-wetype-dictation
rule="$root/karabiner/$name.json"
min_macos=13.0

find_karabiner_cli() {
    for candidate in \
        "/Applications/Karabiner-Elements.app/Contents/Helpers/karabiner_cli" \
        "/Library/Application Support/org.pqrs/Karabiner-Elements/bin/karabiner_cli"
    do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

compile() { # compile <output> <extra swiftc args...>
    out=$1
    shift
    swiftc -O -swift-version 5 "$@" "$root/Sources/Core.swift" "$root/Sources/main.swift" -o "$out"
}

case "${1:-build}" in
build)
    mkdir -p "$root/.build"
    compile "$root/.build/$name"
    echo "built $root/.build/$name"
    ;;
test)
    mkdir -p "$root/.build"
    swiftc -swift-version 5 "$root/Sources/Core.swift" "$root/Tests/main.swift" -o "$root/.build/session-tests"
    "$root/.build/session-tests"
    ;;
check)
    # The send branch must precede the Fn branch (first match wins), and every
    # key_code must be the last "to" entry so the key stays held, not tapped.
    jq -e '
        .rules | length == 1 and (.[0].manipulators as $m
        | ($m[0].conditions | map(.type) | index("expression_if") != null)
        and ($m[0].to[-1].key_code == "return_or_enter")
        and ($m[0].to | map(.set_variable | select(. != null) | select(.name == "wetype_send_until") | .value) == [0])
        and ($m[1].conditions | map(.type) == ["device_if"])
        and ($m[1].to[-1].key_code == "fn")
        and all($m[]; (.to | map(has("key_code")) | index(true)) == (.to | length) - 1))
    ' "$rule" > /dev/null || { echo "Karabiner rule structure check failed" >&2; exit 1; }
    if karabiner_cli=$(find_karabiner_cli); then
        "$karabiner_cli" --lint-complex-modifications "$rule"
    else
        echo "karabiner_cli not found; skipped Karabiner lint"
    fi
    echo "Karabiner rule ok"
    ;;
install)
    "$0" build
    mkdir -p "$HOME/.local/bin"
    install -m 0755 "$root/.build/$name" "$HOME/.local/bin/$name"
    echo "installed $HOME/.local/bin/$name"
    ;;
dist)
    work="$root/.build/dist"
    rm -rf "$work" "$root/dist"
    mkdir -p "$work/$name" "$root/dist"
    compile "$work/$name-arm64" -target "arm64-apple-macos$min_macos"
    compile "$work/$name-x86_64" -target "x86_64-apple-macos$min_macos"
    lipo -create "$work/$name-arm64" "$work/$name-x86_64" -output "$work/$name/$name"
    codesign --force --sign - "$work/$name/$name"
    cp "$rule" "$root/README.md" "$root/LICENSE" "$work/$name/"
    archive="$root/dist/$name-macos-universal.tar.gz"
    tar -C "$work" -czf "$archive" "$name"
    (cd "$root/dist" && shasum -a 256 "$(basename "$archive")" > "$(basename "$archive").sha256")
    echo "packaged $archive"
    ;;
*)
    echo "usage: build.sh build|test|check|install|dist" >&2
    exit 64
    ;;
esac

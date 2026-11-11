#!/bin/sh
# Install the latest dji-mic-wetype-dictation release into ~/.local/bin,
# the path the bundled Karabiner rule calls.
set -eu

repo=est7/dji-mic-wetype-dictation
name=dji-mic-wetype-dictation
asset=$name-macos-universal.tar.gz
base=https://github.com/$repo/releases/latest/download

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/$asset" "$base/$asset"
curl -fsSL -o "$tmp/$asset.sha256" "$base/$asset.sha256"
(cd "$tmp" && shasum -a 256 -c "$asset.sha256" >/dev/null)
tar -C "$tmp" -xzf "$tmp/$asset"

mkdir -p "$HOME/.local/bin"
install -m 0755 "$tmp/$name/$name" "$HOME/.local/bin/$name"
echo "installed $HOME/.local/bin/$name"
echo "next: import the Karabiner rule (see README):"
echo "  karabiner://karabiner/assets/complex_modifications/import?url=https://raw.githubusercontent.com/$repo/main/karabiner/$name.json"

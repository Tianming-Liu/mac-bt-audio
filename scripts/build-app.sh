#!/bin/bash
set -euo pipefail

case "${1-}" in
    "") install_app=false ;;
    --install) install_app=true ;;
    *) printf '用法：%s [--install]\n' "$0" >&2; exit 2 ;;
esac
if (( $# > 1 )); then
    printf '用法：%s [--install]\n' "$0" >&2
    exit 2
fi

cd "$(dirname "$0")/.."
swift build -c release --product MacBTAudioApp
binary="$(swift build -c release --show-bin-path)/MacBTAudioApp"

mkdir -p dist
staging="$(mktemp -d dist/.MacBTAudio.XXXXXX)"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/MacBTAudio.app"
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$binary" "$bundle/Contents/MacOS/MacBTAudioApp"
install -m 644 scripts/MacBTAudio.Info.plist "$bundle/Contents/Info.plist"

plutil -lint "$bundle/Contents/Info.plist"
codesign --force --deep --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
rm -rf dist/MacBTAudio.app
mv "$bundle" dist/MacBTAudio.app
printf '已生成 %s/dist/MacBTAudio.app\n' "$PWD"

if "$install_app"; then
    destination=/Applications/MacBTAudio.app
    ditto dist/MacBTAudio.app "$destination"
    codesign --verify --deep --strict "$destination"
    printf '已安装 %s\n' "$destination"
fi

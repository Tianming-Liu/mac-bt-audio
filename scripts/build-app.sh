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

check_app_stopped() {
    local executable="$1/Contents/MacOS/MacBTAudioApp"
    local processes
    [[ -f "$executable" ]] || return 0
    # Match the executable file even when launched through a relative path.
    if processes="$(/usr/sbin/lsof -t -a -d txt -- "$executable" 2>&1)"; then
        printf 'MacBTAudio 正在运行。请先从菜单栏退出应用，再重新安装。\n' >&2
        return 1
    elif [[ $? != 1 || -n "$processes" ]]; then
        printf '无法确认 MacBTAudio 是否已退出，安装已中止。\n%s\n' "$processes" >&2
        return 1
    fi
}

install_bundle() (
    install_dir="${destination%/*}"
    lock="$install_dir/.MacBTAudio.install.lock"
    if ! mkdir "$lock"; then
        printf '无法锁定 MacBTAudio 安装目录：%s\n' "$lock" >&2
        exit 1
    fi
    trap 'rmdir "$lock"' EXIT

    install_staging="$(mktemp -d "$install_dir/.MacBTAudio.XXXXXX")"
    pending="$install_staging/MacBTAudio.app"
    previous="$install_staging/previous.app"
    installed=false
    cleanup_install() {
        if ! "$installed" && [[ -e "$previous" || -L "$previous" ]]; then
            if [[ -e "$destination" || -L "$destination" ]] || ! mv -h "$previous" "$destination"; then
                printf '无法恢复旧应用。旧应用保留在 %s\n' "$previous" >&2
                return
            fi
        fi
        rm -rf "$install_staging"
    }
    trap 'cleanup_install; rmdir "$lock"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    ditto dist/MacBTAudio.app "$pending"
    codesign --verify --deep --strict "$pending"
    check_app_stopped "$destination"
    if [[ -e "$destination" || -L "$destination" ]]; then
        mv -h "$destination" "$previous"
    fi
    mv "$pending" "$install_dir/"
    if ! codesign --verify --deep --strict "$destination"; then
        mv -h "$destination" "$pending"
        exit 1
    fi
    installed=true
    printf '已安装 %s\n' "$destination"
)

cd "$(dirname "$0")/.."
if "$install_app"; then
    destination=/Applications/MacBTAudio.app
    check_app_stopped "$destination"
fi

swift build -c release --product MacBTAudioApp
binary="$(swift build -c release --show-bin-path)/MacBTAudioApp"

mkdir -p dist
staging="$(mktemp -d dist/.MacBTAudio.XXXXXX)"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/MacBTAudio.app"
iconset="$staging/AppIcon.iconset"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$iconset"
install -m 755 "$binary" "$bundle/Contents/MacOS/MacBTAudioApp"
install -m 644 scripts/MacBTAudio.Info.plist "$bundle/Contents/Info.plist"
swift scripts/generate-app-icon.swift "$iconset"
iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/AppIcon.icns"

plutil -lint "$bundle/Contents/Info.plist"
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning |
        awk '/"Apple Development:/ && !found { print $2; found = 1 }')"
    if [[ -z "$IDENTITY" ]]; then
        IDENTITY=-
        printf '未找到有效的 Apple Development 证书，使用 ad-hoc 签名。\n' >&2
    fi
fi
codesign --force --deep --sign "$IDENTITY" "$bundle"
codesign --verify --deep --strict "$bundle"
rm -rf dist/MacBTAudio.app
mv "$bundle" dist/MacBTAudio.app
printf '已生成 %s/dist/MacBTAudio.app\n' "$PWD"

if "$install_app"; then
    install_bundle
fi

printf '签名身份：%s\n' "$IDENTITY"
codesign -d -r - dist/MacBTAudio.app

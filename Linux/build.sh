#!/bin/bash

set -e
shopt -s nullglob

cd "$(dirname "$0")"

if ! command -v fusermount &>/dev/null; then
    # Docker doesn't support FUSE
    export APPIMAGE_EXTRACT_AND_RUN=1
fi

rm -rf staging/tmp
mkdir -p staging/tmp staging/linuxdeploy

swift build --package-path .. -c release --product xtool
bin="$(swift build --package-path .. -c release --show-bin-path)"
strip "${bin}/xtool"

curr_git_info="$(git ls-remote https://github.com/linuxdeploy/linuxdeploy refs/tags/continuous)"
if [[ -z "$curr_git_info" ]]; then
    echo "[error] Could not resolve linuxdeploy continuous tag" >&2
    exit 1
fi

curr_arch="$(uname -m)"

if [[ -f staging/linuxdeploy/git.json ]]; then
    if ! cmp -s staging/linuxdeploy/git.json <(echo "$curr_git_info"); then
        echo "[info] Updating linuxdeploy"
        rm -rf staging/linuxdeploy/linuxdeploy.AppImage
    fi
else
    echo "[info] Downloading linuxdeploy"
    rm -rf staging/linuxdeploy/linuxdeploy.AppImage
fi

if [[ ! -f staging/linuxdeploy/linuxdeploy.AppImage ]]; then
    curl -fsSL "https://github.com/linuxdeploy/linuxdeploy/releases/download/continuous/linuxdeploy-${curr_arch}.AppImage" \
        -o staging/linuxdeploy/linuxdeploy.AppImage
    chmod +x staging/linuxdeploy/linuxdeploy.AppImage
    echo "$curr_git_info" > staging/linuxdeploy/git.json
fi

mkdir -p staging/tmp/AppDir/usr/bin
find "${bin}"/ -maxdepth 1 \( -name '*.resources' -or -name '*.bundle' \) -print0 | xargs -0 -I {} cp -a {} "${PWD}/staging/tmp/AppDir/usr/bin/"

# bundle the Darwin toolchain in XToolSupport's resources (Bundle.module)
echo "[info] Building Darwin toolchain"
"${bin}/xtool" darwin-toolchain export --arch "${curr_arch}" \
    staging/tmp/AppDir/usr/bin/xtool_XToolSupport.bundle/darwin-toolchain

export LINUXDEPLOY_OUTPUT_VERSION="${XTOOL_VERSION:-unversioned}"
export LDAI_OUTPUT="staging/tmp/xtool-${curr_arch}.AppImage"
export LDAI_UPDATE_INFORMATION="gh-releases-zsync|xtool-org|xtool|latest|xtool-${curr_arch}.AppImage.zsync"
./staging/linuxdeploy/linuxdeploy.AppImage \
    --appdir staging/tmp/AppDir \
    --output appimage \
    -e "${bin}/xtool" \
    -d xtool.desktop \
    -i xtool.png
mkdir -p packages
mv -f "staging/tmp/xtool-${curr_arch}.AppImage" "./xtool-${curr_arch}.AppImage.zsync" packages/

rm -rf staging/tmp

echo "[info] Success!"

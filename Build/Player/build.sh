#!/usr/bin/env bash
set -euo pipefail
scripts="$PWD/Build/Player"
out="$PWD/.work/player"
src="$PWD/.work/nxnative"
rev=2e72ad2ad02848d399e5f3789f0da551711fbb40
export GAME=0100535012974000 DM_IOS_RENDERER=legacy DM_LEGACY_TARGET=a10x GFXAPI=vulkan
export DM_IOS_DEPLOYMENT_TARGET=16.1 IPHONEOS_DEPLOYMENT_TARGET=16.1
export DM_SCHEME_NAME=DmIOS DM_APP_VERSION=1.0 DM_DISPLAY_NAME=Classic
export DM_BUNDLE_ID="com.ieazzyi.nxforge.classic.$GAME" DM_TEAM_ID=0000000000
export DM_APP_CATEGORY=public.app-category.games DM_LANG=ru-RU DM_SHOW_FPS=NO DM_FORK_PATCHES=NXClassic
mkdir -p "$out"
if [[ ! -d "$src/.git" ]]; then
    git init -q "$src"
    git -C "$src" fetch -q --depth=1 https://github.com/widmonstertony/nxnative.git "$rev"
    git -C "$src" checkout -q --detach "$rev"
fi
test "$(git -C "$src" rev-parse HEAD)" = "$rev"
if ! python3 -c 'import sys; assert sys.version_info >= (3,12)' ; then
    brew list python@3.12 >/dev/null 2>&1 || brew install python@3.12
    export PATH="$(brew --prefix python@3.12)/libexec/bin:$PATH"
fi
export DM_PYTHON=$(command -v python3)
if ! xcrun --sdk iphoneos metal -v >/dev/null 2>&1; then
    xcodebuild -downloadComponent MetalToolchain
fi
python3 "$scripts/prepare.py" "$src"
cd "$src/dm/ios"
python3 tools/gen_build.py ../host Gen > Gen/dm.xcconfig
echo 'OTHER_LDFLAGS = $(inherited) $(DM_FRAMEWORKS) -Wl,-segprot,__TEXT,rwx,rx -Wl,-segprot,__DMmainW,rw,rw -Wl,-segprot,__DMsdkW,rw,rw' >> Gen/dm.xcconfig
python3 ../games/settings.py "$GAME" Gen/dm Gen/dm/control.nacp Gen/dm/launcher.json
python3 tools/stage_profile_env.py "../games/$GAME" Gen/dm/env.txt
xcodegen generate -q
plutil -replace DMTitleID -string "$GAME" -- Gen/Info.plist
dd="$out/dd"
if ! xcodebuild -project DmIOS.xcodeproj -scheme DmIOS -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$dd" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
    DM_COPY_GAME_RESOURCES=NO DM_XCODE_OUTPUT_ROOT="$dd" SYMROOT="$dd/Build/Products" \
    OBJROOT="$dd/Build/Intermediates.noindex" build > "$out/build.log" 2>&1; then
    grep -m 20 -E 'error:|Undefined symbols|^ld:|referenced from:' "$out/build.log" || true
    tail -12 "$out/build.log"
    exit 1
fi
python3 "$scripts/freeze.py" "$dd/Build/Products/Release-iphoneos/DmIOS.app" "$out/Classic/$GAME" "$src"

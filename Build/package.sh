#!/usr/bin/env bash
# Called from the repository root after building the native libraries.
set -euo pipefail
ROOT="$PWD"
SRC="$ROOT/.engine"
OUT="$ROOT/.work"
SDK=iphoneos
BASE_APP=("$OUT"/Payload/*.app)
test "${#BASE_APP[@]}" = 1
BASE_APP="${BASE_APP[0]}"
test -s "$BASE_APP/host-prebuilt.dylib"
test -s "$BASE_APP/Frameworks/RyujinxShaderBridge.framework/RyujinxShaderBridge"
chain="$(awk '!/^#/ && NF {print $1; exit}' "$SRC/scripts/rust-shader-chain.txt")"
test "$(plutil -extract shader_chain raw "$BASE_APP/HyperBuild.plist")" = "$chain"
test "$(plutil -extract rust_shader_chain raw "$BASE_APP/HyperBuild.plist")" = "$chain"

# The Classic player is compiled from its own sources, without the user's game.
# If it fails, surface that separately and preserve the regular build.
if [[ ! -s .work/player/Classic/0100535012974000/player.z ]]; then
    if bash Build/Player/build.sh; then
        echo 'Classic arm64 player ready'
    else
        echo '::warning::Classic player build failed. Standard build only.'
        rm -rf "$OUT/player/Classic"
    fi
fi
# On a native rebuild, exercise the Swift writer and Rust reader together.
# Native cache hits restore only the verified archives, not the patched sources.
if [[ -f "$SRC/crates/ibuilder-ffi/src/forge_image.rs" ]]; then
    (
        export FORGE_NUP_FIXTURE="$OUT/port-test.nup"
        rm -f "$FORGE_NUP_FIXTURE"
        swiftc App/ForgePort.swift Tests/PortChecks.swift -o "$OUT/port-fixture"
        "$OUT/port-fixture"
        test -s "$FORGE_NUP_FIXTURE"
        cd "$SRC"
        RUSTUP_TOOLCHAIN="${RUST}" cargo test --locked --lib -p ibuilder-ffi -p ibuilder-rewrite -p ibuilder-shadersplit -p ibuilder-pipeline -- forge_
    )
fi
python3 Build/prepare.py ui "$SRC"
swift Build/icon.swift "$SRC/ios-app/HyperCore/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
plutil -lint "$SRC"/ios-app/HyperCore/Localization/ru.lproj/*.strings
ln -sfn "$SRC/build/shim/device" "$SRC/build/shim/current"
mkdir -p "$SRC/ios-app/Frameworks"
cp -R "$BASE_APP/Frameworks/RyujinxShaderBridge.framework" "$SRC/ios-app/Frameworks/"
(cd "$SRC/ios-app" && xcodegen generate --quiet)
version="$(date -u +%Y%m%d%H%M)"
if ! xcodebuild -project "$SRC/ios-app/HyperCore.xcodeproj" \
     -scheme HyperCore -configuration Release -sdk "$SDK" \
     -destination 'generic/platform=iOS' -derivedDataPath "$OUT/DerivedData" \
     CURRENT_PROJECT_VERSION="$version" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
     CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build >"$OUT/xcode.log" 2>&1; then
    grep -m 40 -E 'error:|Undefined symbols|^ld:|referenced from:|^fatal:' "$OUT/xcode.log" || true
    tail -15 "$OUT/xcode.log"
    exit 1
fi
echo 'SwiftUI application linked'
mkdir -p "$ROOT/dist" "$OUT/stage/Payload"
APP="$OUT/stage/Payload/NXForgeGG.app"
cp -R "$OUT/DerivedData/Build/Products/Release-iphoneos/HyperCore.app" "$APP"
cp -R "$BASE_APP/dm" "$BASE_APP/host-prebuilt.dylib" "$BASE_APP/HyperBuild.plist" "$APP/"
python3 Build/identity.py "$OUT/base.ipa" "$APP"
cp -R Licenses "$APP/"
if [[ -s "$OUT/player/Classic/0100535012974000/size.txt" ]]; then
    cp -R "$OUT/player/Classic" "$APP/"
fi
cp "$SRC"/ios-app/HyperCore/Fonts/OFL-*.txt "$APP/Licenses/"
python3 "$SRC/scripts/scrub-build-paths.py" "$APP/HyperCore"
for fw in "$APP"/Frameworks/*.framework; do
    codesign --force --sign - --timestamp=none "$fw"
done
# Keep the exact host bytes that the build identity and framework caches describe.
codesign --verify "$APP/host-prebuilt.dylib"
codesign --force --sign - --timestamp=none --entitlements \
    "$SRC/ios-app/HyperCore/Support/HyperCore.entitlements" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
bash "$SRC/scripts/check-no-spawn.sh" "$APP"
(cd "$OUT/stage" && zip -qry "$ROOT/dist/NXForgeGG.ipa" Payload)
bash "$SRC/scripts/verify-ipa.sh" "$ROOT/dist/NXForgeGG.ipa" device
python3 Build/verify.py "$ROOT/dist/NXForgeGG.ipa"
(cd dist && shasum -a 256 NXForgeGG.ipa | tee NXForgeGG.ipa.sha256)

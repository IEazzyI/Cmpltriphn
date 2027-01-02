#!/usr/bin/env bash
set -euo pipefail
env -u IPHONEOS_DEPLOYMENT_TARGET xcrun --sdk macosx clang -target "$(uname -m)-apple-macos14.0" -std=c11 -Wall -Wextra -Werror -O2 Tests/SMChecks.c -o "$RUNNER_TEMP/sm-checks"
"$RUNNER_TEMP/sm-checks"
swiftc .engine/ios-app/HyperCore/Library/TouchLayoutLogic.swift App/ForgeButtons.swift App/ForgePolicy.swift Tests/ButtonChecks.swift -o "$RUNNER_TEMP/button-checks"
"$RUNNER_TEMP/button-checks"
swiftc App/ForgePort.swift Tests/PortChecks.swift -o "$RUNNER_TEMP/port-checks"
"$RUNNER_TEMP/port-checks"
python3 Tests/test_distribution.py
bash .engine/scripts/gate-swift-tests.sh
python3 Build/prepare.py ui .engine
system_dir=.engine/ios-app/HyperCore/System
swiftc "$system_dir/LogRedactor.swift" "$system_dir/AirReportLogic.swift" Tests/DiagnosticChecks.swift -o "$RUNNER_TEMP/diagnostic-checks"
"$RUNNER_TEMP/diagnostic-checks"
# Exercise the actual patched export planner without the device-only signing code.
sed -n '/^struct ExportPlanInfo: Equatable {$/,/^}$/p' .engine/ios-app/HyperCore/System/IPAExport.swift > "$RUNNER_TEMP/ExportPlanInfo.swift"
swiftc -D FORGE_EXPORT_PLAN App/ForgeRules.swift "$RUNNER_TEMP/ExportPlanInfo.swift" Tests/main.swift -o "$RUNNER_TEMP/forge-tests"
"$RUNNER_TEMP/forge-tests"
cd .engine
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -fsyntax-only -fobjc-arc -fmodules -target arm64-apple-ios26.0 -isysroot "$sdk" ios-app/HyperCore/App/ForgeControls.m ios-app/HyperCore/App/ForgeIO.m
# Type check the integrated app independently from the native archive cache.
find ios-app/HyperCore -name '*.swift' -type f | sort > "$RUNNER_TEMP/sources.list"
xcrun --sdk iphoneos swiftc -typecheck -parse-as-library -swift-version 5 \
    -target arm64-apple-ios26.0 -sdk "$sdk" -strict-concurrency=minimal \
    -import-objc-header ios-app/HyperCore/Support/Bridging-Header.h \
    -I crates/ibuilder-ffi/include -I contracts \
    -module-name HyperCore @"$RUNNER_TEMP/sources.list"

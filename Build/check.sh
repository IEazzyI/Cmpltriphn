#!/usr/bin/env bash
set -euo pipefail
swiftc .engine/ios-app/HyperCore/Library/TouchLayoutLogic.swift App/ForgeButtons.swift Tests/ButtonChecks.swift -o "$RUNNER_TEMP/button-checks"
"$RUNNER_TEMP/button-checks"
swiftc App/ForgePort.swift Tests/PortChecks.swift -o "$RUNNER_TEMP/port-checks"
"$RUNNER_TEMP/port-checks"
python3 Tests/test_distribution.py
swiftc App/ForgeRules.swift Tests/main.swift -o "$RUNNER_TEMP/forge-tests"
"$RUNNER_TEMP/forge-tests"
bash .engine/scripts/gate-swift-tests.sh
python3 Build/prepare.py ui .engine
cd .engine
# As in 0.8.5, use the pinned engine's unmodified launch and graphics settings.
git diff --exit-code HEAD -- ios-app/HyperCore/{Engine/{ChainRunner,PerfLog,DynamicScaleGovernor},App/BootOverlay,Library/GameSettingsCard}.swift
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -fsyntax-only -fobjc-arc -fmodules -target arm64-apple-ios26.0 -isysroot "$sdk" \
    ios-app/HyperCore/App/ForgeTouchCamera.m
# Type check the integrated app independently from the native archive cache.
find ios-app/HyperCore -name '*.swift' -type f | sort > "$RUNNER_TEMP/sources.list"
xcrun --sdk iphoneos swiftc -typecheck -parse-as-library -swift-version 5 \
    -target arm64-apple-ios26.0 -sdk "$sdk" -strict-concurrency=minimal \
    -import-objc-header ios-app/HyperCore/Support/Bridging-Header.h \
    -I crates/ibuilder-ffi/include -I contracts \
    -module-name HyperCore @"$RUNNER_TEMP/sources.list"

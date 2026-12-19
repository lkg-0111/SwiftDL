#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -f "$out/routes" "$out/actions" "$out/login" "$out/releases"; rmdir "$out"' EXIT
python3 Tests/localization.py
for script in Sources/Safari/*.js; do node --check "$script"; done
node Tests/safari-mirror.cjs
api=Sources/SwiftDL/GitHubAPI.swift
swiftc "$api" Tests/GitHubAPITests.swift -o "$out/routes"
"$out/routes"
swiftc "$api" Tests/GitHubActionsTests.swift -o "$out/actions"
"$out/actions"
swiftc "$api" Sources/SwiftDL/GitHubDeviceLogin.swift Tests/GitHubDeviceLoginTests.swift -o "$out/login"
"$out/login"

swiftc "$api" Tests/ReleaseCheck.swift -o "$out/releases"
"$out/releases"

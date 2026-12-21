#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p target
swiftc -swift-version 6 -parse-as-library apps/macos/Sources/OpenUUApp/Host/InjectedKeyFlags.swift \
  apps/macos/Tests/InjectedKeyFlagsTests.swift -o target/test-injected-key-flags
target/test-injected-key-flags

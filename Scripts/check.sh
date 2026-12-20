#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
check_dir="$(mktemp -d)"
trap 'rm -rf "$check_dir"' EXIT
swiftc -swift-version 6 AppZap/UninstallScanner.swift AppZap/AdminMove.swift AppZap/PrivilegedJob.swift AppZap/ZapHistory.swift Tests/ScannerChecks.swift -o "$check_dir/scanner-checks"
"$check_dir/scanner-checks"

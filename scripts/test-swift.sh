#!/bin/sh
# Compiles the pure Swift in ios/Core, the store, the sync status and the refetch paging with their tests for macOS, and runs it.
set -e
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/rnck-swift-tests"
xcrun swiftc -O -lsqlite3 -o "$OUT" ios/Core/*.swift ios/Store/*.swift \
  ios/Sync/RecordCodec.swift ios/Sync/SyncStatusTracker.swift ios/Sync/ZoneRefetch.swift ios/Tests/main.swift
"$OUT"

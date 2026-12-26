#!/bin/zsh
set -e
cd "$(dirname "$0")/../.."
mkdir -p build
xcrun swiftc -O -swift-version 5 -o build/ghost-ink tools/ghost-ink/*.swift Shared/GhostInk.swift Shared/RemotePicture.swift Shared/TileStream.swift
exec build/ghost-ink

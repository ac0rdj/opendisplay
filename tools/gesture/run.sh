#!/bin/zsh
set -e
cd "$(dirname "$0")/../.."
mkdir -p build
xcrun swiftc -O -swift-version 5 -o build/gesture tools/gesture/main.swift Shared/TwoFingerFilter.swift Mac/GesturePlayer.swift Mac/ScrollSmoother.swift Mac/ScrollPhaser.swift
exec build/gesture "$@"

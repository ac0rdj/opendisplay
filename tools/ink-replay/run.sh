#!/bin/zsh
# Usage: tools/ink-replay/run.sh <recording>...
set -e
root=${0:A:h}/../..
mkdir -p $root/build
xcrun swiftc -O -swift-version 5 -o $root/build/ink-replay $root/tools/ink-replay/main.swift $root/Shared/{GhostInk,RemotePicture,TileStream}.swift
exec $root/build/ink-replay "$@"

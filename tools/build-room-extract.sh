#!/bin/bash
# Builds the Mac CLI from the same Swift file the app uses.
cd "$(dirname "$0")/.." && swiftc -O ios/BlueSplatLab/BlueSplatLab/RoomExtract.swift tools/room-extract-src/main.swift -o tools/room-extract

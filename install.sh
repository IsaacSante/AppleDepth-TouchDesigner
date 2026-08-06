#!/bin/bash
# Build AppleDepth and install it where TouchDesigner looks for plugins.
set -euo pipefail

cd "$(dirname "$0")"

# This plugin is macOS/Apple Silicon only: it links Vision and CoreML, and
# CMakeLists.txt builds arm64 exclusively.
if [ "$(uname -s)" != "Darwin" ]; then
    echo "This plugin requires macOS — it links Apple's Vision and CoreML frameworks."
    echo "Detected: $(uname -s). Stopping."
    exit 1
fi

if [ "$(uname -m)" != "arm64" ]; then
    echo "WARNING: no Apple Silicon detected (found $(uname -m))."
    echo "The build targets arm64 only, so the plugin will not load in an Intel"
    echo "build of TouchDesigner. Continuing anyway — press Ctrl-C to stop."
    echo
fi

if ! command -v cmake >/dev/null 2>&1; then
    echo "cmake not found. Install it with:  brew install cmake"
    exit 1
fi

if ! xcode-select -p >/dev/null 2>&1; then
    echo "Xcode Command Line Tools not found. Install them with:  xcode-select --install"
    exit 1
fi

# The first configure downloads the CoreML model (~50 MB) and bakes it
# into the plugin bundle. Subsequent runs skip the download.
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
cmake --install build

echo
echo "Installed to ~/Library/Application Support/Derivative/TouchDesigner099/Plugins/"
echo "Restart TouchDesigner — the node appears under Custom -> Apple Depth."

#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

# The Metal compiler ships in a cryptex that macOS mounts at a per-boot path:
#
#   /var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-<version>.<suffix>/Metal.xctoolchain/usr/bin/metal
#
# Xcode and SwiftPM resolve `xcrun --find metal` when they plan a build and write
# the resolved absolute path into the cached build plan (XCBuildData) and into
# the dependency files for MLX's Metal shaders. The suffix changes on every boot,
# so the first build after a reboot tries to spawn a path that no longer exists:
#
#   error: unable to spawn process '.../MetalToolchain-v27.2.47.0.Ocmqzo/.../metal'
#          (No such file or directory)
#
# Record the path each build uses and, when it has moved, drop the cached plans
# and Metal intermediates so the build re-plans against the current mount.
#
# This runs on every Makefile build and test, so a reboot no longer needs a
# manual wipe of .build/out and .build/Build.

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MARKER="$PROJECT_ROOT/.build/.metal-toolchain-path"

CURRENT="$(xcrun --find metal 2>/dev/null || true)"
if [ -z "$CURRENT" ]; then
    # No Metal toolchain installed at all. Leave the marker alone and let the
    # build report it: xcodebuild -downloadComponent MetalToolchain
    exit 0
fi

PREVIOUS=""
if [ -f "$MARKER" ]; then
    PREVIOUS="$(cat "$MARKER")"
fi

if [ "$CURRENT" = "$PREVIOUS" ]; then
    exit 0
fi

mkdir -p "$PROJECT_ROOT/.build"

if [ -n "$PREVIOUS" ]; then
    echo "Metal toolchain path changed since the last build:"
    echo "  was: $PREVIOUS"
    echo "  now: $CURRENT"
    echo "Dropping cached build plans so they re-plan against the current mount..."

    for data_dir in "$PROJECT_ROOT/.build/out/Intermediates.noindex/XCBuildData" \
                    "$PROJECT_ROOT/.build/Build/Intermediates.noindex/XCBuildData"; do
        [ -d "$data_dir" ] || continue
        rm -rf "$data_dir"/*.xcbuilddata
    done

    # MLX compiles its Metal shaders with `metal`; its dependency files record
    # the old path too.
    for metal_dir in "$PROJECT_ROOT"/.build/out/Intermediates.noindex/mlx-swift.build/*/mlx-swift_Cmlx-b.build/Metal \
                     "$PROJECT_ROOT"/.build/Build/Intermediates.noindex/mlx-swift.build/*/mlx-swift_Cmlx-b.build/Metal; do
        [ -d "$metal_dir" ] || continue
        rm -rf "$metal_dir"
    done
fi

printf '%s\n' "$CURRENT" > "$MARKER"

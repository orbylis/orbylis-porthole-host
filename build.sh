#!/bin/bash
# Builds and tests in the build container (Fedora 45 with the -devel packages): ./build.sh [container]
here=$(dirname "$(readlink -f "$0")")
exec podman exec -w "$here" "${1:-porthole-build}" bash -c '
    [ -d ../.build/porthole-host-build ] || meson setup ../.build/porthole-host-build
    ninja -C ../.build/porthole-host-build && meson test -C ../.build/porthole-host-build --print-errorlogs
'

#!/usr/bin/env bash
# Runs INSIDE the build container (see Dockerfile.linux). Inputs: /src (repo, read-only), /out (assets), env VER, TESTS.
set -euo pipefail
mkdir -p /work && cd /src && tar --exclude=desktop/node_modules --exclude=desktop/src-tauri/target --exclude=desktop/dist \
  -cf - desktop services agent/dist | tar -xf - -C /work
cd /work/desktop
mkdir -p /cache/npm && npm config set cache /cache/npm && npm ci --silent
export CARGO_TARGET_DIR=/cache/target XDG_CACHE_HOME=/cache/xdg
if [ "${TESTS:-1}" = 1 ]; then cargo test --manifest-path src-tauri/Cargo.toml 2>&1 | tail -3; fi
IM_AGENTS_DIR=/work/agent/dist node scripts/copy-agents.mjs | tail -1

# linuxdeploy-plugin-appimage ships as an AppImage whose runtime refuses to start under Rosetta ("Exec format error").
# Its contents run fine, so unpack it once (offset = end of the ELF section headers) and give Tauri a wrapper script
# under the file name it looks for. Everything is cached in the /cache volume.
TC=$XDG_CACHE_HOME/tauri; PLUG=$TC/linuxdeploy-plugin-appimage.AppImage; EX=$TC/plugin-appimage-ex
mkdir -p "$TC"
if [ ! -x "$EX/AppRun" ]; then
  curl -fsSL -o /tmp/plugin.AppImage https://github.com/linuxdeploy/linuxdeploy-plugin-appimage/releases/download/continuous/linuxdeploy-plugin-appimage-x86_64.AppImage
  OFF=$(python3 -c 'import struct;d=open("/tmp/plugin.AppImage","rb").read(64);o=struct.unpack_from("<Q",d,0x28)[0];s,n=struct.unpack_from("<HH",d,0x3A);print(o+s*n)')
  rm -rf "$EX"; unsquashfs -q -o "$OFF" -d "$EX" /tmp/plugin.AppImage >/dev/null
fi
printf '#!/bin/sh\nexec "%s/AppRun" "$@"\n' "$EX" > "$PLUG"; chmod +x "$PLUG"

npx tauri build --bundles appimage,deb
B=$CARGO_TARGET_DIR/release/bundle
cp "$(ls $B/appimage/*_${VER}_*.AppImage | head -1)" "/out/InternetMonitor_${VER}_amd64.AppImage"
cp "$(ls $B/deb/*_${VER}_*.deb | head -1)" "/out/InternetMonitor_${VER}_amd64.deb"
chmod 755 /out/*.AppImage

#!/usr/bin/env bash
# Build every release artifact on THIS Mac (no GitHub runners), verify them, and optionally publish.
#
#   scripts/release-local.sh [--version X.Y.Z] [--only agents,mac,windows,linux] [--skip-tests] [--publish]
#
# Output: dist/release/ (all release assets + one combined SHA256SUMS, exactly what the in-app updater expects).
# Nothing is uploaded unless --publish is given; --publish needs the vX.Y.Z tag to exist (see "Releases & auto-update" in the README).
#
# Tools used (all local): Go, Swift, Node, Rust + cargo-xwin + makensis + Homebrew LLVM (Windows cross build), Docker/Colima (Linux build).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

VERSION=""; ONLY="agents,mac,windows,linux"; TESTS=1; PUBLISH=0
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2;;
    --only) ONLY="$2"; shift 2;;
    --skip-tests) TESTS=0; shift;;
    --publish) PUBLISH=1; shift;;
    -h|--help) sed -n 2,11p "$0"; exit 0;;
    *) echo "unknown option $1" >&2; exit 2;;
  esac
done
want() { [[ ",$ONLY," == *",$1,"* ]]; }

# version = desktop/tauri.conf.json unless given; every place that carries a version must agree
CONF_VER=$(node -p "require('./desktop/src-tauri/tauri.conf.json').version")
VERSION="${VERSION:-$CONF_VER}"
fail=0
for pair in "desktop/package.json:$(node -p "require('./desktop/package.json').version")" \
            "desktop/src-tauri/tauri.conf.json:$CONF_VER" \
            "desktop/src-tauri/Cargo.toml:$(sed -n 's/^version = "\(.*\)"/\1/p' desktop/src-tauri/Cargo.toml | head -1)" \
            "build-app.sh:$(sed -n 's/^VERSION="${VERSION:-\(.*\)}"/\1/p' build-app.sh)"; do
  f="${pair%%:*}"; v="${pair#*:}"
  [ "$v" = "$VERSION" ] || { echo "version mismatch: $f has $v, expected $VERSION" >&2; fail=1; }
done
[ $fail = 0 ] || { echo "Fix the versions above (or pass --version) and rerun." >&2; exit 1; }

OUT="$ROOT/dist/release"
mkdir -p "$OUT"
# drop installers from other versions so they are never uploaded with this release
find "$OUT" -maxdepth 1 -name 'InternetMonitor_*' ! -name "InternetMonitor_${VERSION}_*" -delete
T0=$(date +%s)
step() { printf '\n\033[1;36m==> %s\033[0m  (+%ds)\n' "$1" $(( $(date +%s) - T0 )); }

# ---- agents (Go cross-compile: seconds) -------------------------------------------------------------------------
if want agents || want linux || want windows; then
  step "agents: tests + 8 cross builds"
  ( cd agent
    [ $TESTS = 1 ] && go test ./... 2>&1 | grep -v "no test files" | grep -v '^ok' || true
    make release VERSION="$(sed -n 's/^VERSION ?= //p' Makefile)" >/dev/null )
  ls agent/dist | grep -c imonitord | xargs -I{} echo "{} agent binaries"
fi
if want agents; then
  cp agent/dist/imonitord-* "$OUT"/
fi

# ---- Mac app (universal) ----------------------------------------------------------------------------------------
if want mac; then
  step "mac: tests + universal app"
  [ $TESTS = 1 ] && ( cd app && swift test 2>&1 | grep -E "✘|Test run with" )
  VERSION="$VERSION" ./build-app.sh >/dev/null
  cp dist/InternetMonitor-macOS-universal.zip "$OUT"/
  codesign --verify --deep --strict dist/InternetMonitor.app && echo "mac: signature ok, archs: $(lipo -archs dist/InternetMonitor.app/Contents/MacOS/InternetMonitor)"
fi

# ---- desktop shared prep ----------------------------------------------------------------------------------------
if want windows || want linux; then
  step "desktop: typecheck + unit tests"
  ( cd desktop
    [ -d node_modules ] || npm ci --silent
    npm run -s typecheck
    [ $TESTS = 1 ] && npm test 2>&1 | grep -E "Tests |fail" || true
    IM_AGENTS_DIR="$ROOT/agent/dist" node scripts/copy-agents.mjs | tail -1 )
fi

# ---- Windows installer (cross-compiled from macOS with cargo-xwin + NSIS) ---------------------------------------
if want windows; then
  step "windows: NSIS installer (cargo-xwin cross build)"
  # clang-cl/llvm-lib come from Homebrew LLVM; the COFF linker is Rust's bundled rust-lld via a small shim
  # (scripts/local/bin/lld-link), so no separate lld install is needed.
  export PATH="$ROOT/scripts/local/bin:$(brew --prefix llvm)/bin:$PATH"
  # NSIS has its data path compiled in, so it must come from a Homebrew in the default /opt/homebrew prefix.
  export PATH="/opt/homebrew/bin:$PATH"
  for t in makensis clang-cl lld-link cargo-xwin; do command -v $t >/dev/null || { echo "missing tool: $t (brew install makensis llvm; cargo install cargo-xwin)" >&2; exit 1; }; done
  rustup target add x86_64-pc-windows-msvc >/dev/null 2>&1 || true
  ( cd desktop && npx tauri build --runner cargo-xwin --target x86_64-pc-windows-msvc --bundles nsis )
  # the bundle dir keeps older versions' installers, so pick this version's explicitly
  EXE=$(ls desktop/src-tauri/target/x86_64-pc-windows-msvc/release/bundle/nsis/*_${VERSION}_x64-setup.exe | head -1)
  cp "$EXE" "$OUT/InternetMonitor_${VERSION}_x64-setup.exe"
fi

# ---- Linux AppImage + deb (disposable amd64 container) ----------------------------------------------------------
if want linux; then
  step "linux: AppImage + deb (docker, linux/amd64)"
  # A dedicated Colima VM (profile "imonitor": 8 CPU, 12 GB, Rosetta for linux/amd64). It is started if needed and stopped
  # again afterwards, and the default Docker context / Colima profile are never touched.
  export DOCKER_CONTEXT=colima-imonitor
  STARTED_VM=0
  if ! colima status -p imonitor >/dev/null 2>&1; then
    colima start -p imonitor --vm-type vz --vz-rosetta --cpu 8 --memory 12 --disk 40 --runtime docker >/dev/null 2>&1
    STARTED_VM=1
    docker context use colima >/dev/null 2>&1 || true   # colima start switches the current context; put it back
  fi
  docker info >/dev/null 2>&1 || { echo "could not reach the imonitor Colima VM" >&2; exit 1; }
  docker build -q --platform linux/amd64 -t imonitor-linux-build -f scripts/local/Dockerfile.linux scripts/local >/dev/null
  # sources are copied into the container (not bind-mounted) so the Mac's target/ and node_modules are never touched;
  # cargo + npm caches live in named volumes, so only the first run is slow.
  docker run --rm --platform linux/amd64 -v imonitor-cache:/cache -v "$ROOT":/src:ro -v "$OUT":/out \
    -e VER="$VERSION" -e TESTS="$TESTS" imonitor-linux-build bash /src/scripts/local/linux-build.sh
  [ $STARTED_VM = 1 ] && [ "${KEEP_VM:-0}" != 1 ] && colima stop -p imonitor >/dev/null 2>&1 || true
fi

# ---- checksums --------------------------------------------------------------------------------------------------
step "checksums"
( cd "$OUT"
  rm -f SHA256SUMS
  ls | grep -v '^SHA256SUMS' | sort | xargs shasum -a 256 > SHA256SUMS
  cat SHA256SUMS )
echo; echo "Done in $(( $(date +%s) - T0 )) s. Assets in dist/release/"

# ---- publish ----------------------------------------------------------------------------------------------------
if [ $PUBLISH = 1 ]; then
  TAG="v$VERSION"
  step "publish $TAG"
  git rev-parse "$TAG" >/dev/null 2>&1 || { echo "tag $TAG does not exist locally: commit, 'git tag $TAG && git push origin $TAG' first" >&2; exit 1; }
  if gh release view "$TAG" >/dev/null 2>&1; then
    gh release upload "$TAG" "$OUT"/* --clobber
  else
    gh release create "$TAG" "$OUT"/* --title "Internet Monitor $TAG" --generate-notes --verify-tag
  fi
fi

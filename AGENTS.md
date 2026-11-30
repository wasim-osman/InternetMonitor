# Internet Monitor: agent instructions

## Releases: always build locally, never on GitHub runners

Windows and Linux builds use the local VM/cross-build pipeline. Do not rely on the GitHub Actions release workflow
(it is a fallback only, used when the user explicitly asks for it).

1. Bump the version everywhere (desktop/package.json, desktop/src-tauri/tauri.conf.json, desktop/src-tauri/Cargo.toml,
   build-app.sh, agent/Makefile + cmd/imonitord/main.go + app IMCore `bundledAgentVersion` when the agent changed).
2. Build everything on this Mac: `scripts/release-local.sh` (about 7 min; add `--skip-tests` only if tests just ran).
   - Windows: cross-compiled with cargo-xwin + NSIS (no VM needed).
   - Linux: runs in a throwaway linux/amd64 container inside the dedicated Colima profile `imonitor`
     (the script starts and stops it; never touch the default Colima profile or switch the docker context).
3. Commit, tag `vX.Y.Z`, push the tag.
4. Publish the local artifacts: `scripts/release-local.sh --only none --publish`
   (uploads dist/release/* incl. the combined SHA256SUMS; asset names must match what the in-app updater expects).

Never run `gh workflow run` / wait on the GitHub release workflow to produce artifacts.
The CI release workflow is manual-only (workflow_dispatch), so pushing a tag does not start it.

Setup and troubleshooting: README "Releases & auto-update".

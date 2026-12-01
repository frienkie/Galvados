---
name: wine-bottle-data-safety
description: Use when changing Wine bottle provisioning, profile/AppData migration, font or registry links, bottle creation/deletion, per-bottle compatibility DLLs, detection and opt-in installation of game-local graphics wrappers, WinMM proxies, and launch overrides, per-game opt-in display settings, shared save folders/settings and their launch/exit migration, or any behavior that may affect user saves or runtime data.
---

# Wine bottle data safety

## Scope

Use this skill for code in `GalvadosKit/Sources/GalvadosKit/Wine/`, bottle lifecycle operations, and callers that create, update, migrate, or remove Wine bottles. Read the relevant implementation and callers before changing behavior.

## Required workflow

1. Trace the full path from the UI/CLI caller through `Bottle`, `BottleData`, `Wine`, and `WineBottleProvisioning` as relevant. Confirm which paths are per-bottle, shared, runtime-owned, or user-owned.
2. Preserve user data by default. Never delete, recreate, or overwrite a bottle, game folder, save, or shared `AppData` to make an operation easier. Do not run destructive tests against real user paths.
3. Make provisioning idempotent and safe to retry. Use explicit markers/versioning only where existing conventions support it; preserve unknown files and directories.
4. For migrations, merge/copy before switching links, handle name conflicts deterministically, retain recoverable backups until success, and restore the original on failure. Verify symlink targets and avoid following a user-controlled link into an unrelated location.
5. Keep path handling explicit (standardized URLs, file type checks, expected parent roots). Treat bottle names, executable paths, and imported metadata as untrusted input; do not build shell commands by interpolating them.
6. Consider concurrent launches and provisioning. Preserve existing actor/lock isolation and avoid duplicate destructive work for the same bottle.
7. Use Enhanced Compatibility Mode for detection of existing legacy wrappers and WinMM proxies. Keep wrapper detection and installation opt-in behind its separate per-program control; enabling Enhanced Compatibility Mode alone must never install a wrapper. Suggest an install only from a clear supported PE architecture and static import match (including direct local x86 engine DLLs imported by an executable that does not directly import graphics APIs). DirectDraw uses cnc-ddraw configured for borderless fullscreen (`fullscreen=true`, `windowed=true`) and aspect-ratio preservation (`maintas=true`); Direct3D 8/9 uses the pinned x86 DxWrapper release with `FullscreenWindowMode = 1` and installs its matching `d3d8`/`d3d9` stub(s), core DLL, and INI; preserve legacy dgVoodoo detection without installing or removing it. Install only after the user selects the exact game folder in the native panel, and keep any scoped access until installation finishes. Pin and hash-check upstream archives and stream only fixed members. Stage and publish without overwriting any game-local file; roll back only files from the current attempt. Never install at launch or replace game-local WinMM. Coordinate publication with launch leases, and ask users to quit games in the folder first (external and relaunched processes are not tracked). Preserve explicit launch overrides; only adjust backend-generated defaults for detected wrapper DLLs. Prepare the WinMM bridge only inside the selected bottle without overwriting user system DLLs or changing the shared runtime or the selected graphics backend. Record receipts for files installed by Galvados; when the user disables wrapper installation, offer removal only for unchanged regular files that match both the recorded inode/device and content hash, after fresh folder authorization and the exclusive folder lock. Never remove manually installed, altered, symlinked, or legacy files; retain receipts for anything not safely removed. Do not automatically remove residual compatibility files, receipts, or backups from older installs.
8. Treat `EmulateModeset` as a separate per-game opt-in, off by default. Wine 4.8.5 reads `EmulateModeset` from `HKCU\Software\Wine\AppDefaults\<exe>\X11 Driver` in Win32u on macOS too. Build the path from explicit components, including the separators before the executable and after `HKCU`; leave malformed legacy keys untouched. Do not overwrite existing per-app values. A disabled launch may remove only a tagged Galvados-owned value with its receipt; update registry caches only after successful commands.
9. For shared saves, never re-link all of `AppData`. Migrate recognized legacy links without changing their targets, keep excluded system and cache paths local, and use managed launch and exit hooks to reconcile selected directories. Resolve ordinary file conflicts by modification time (keep the destination on ties) and stage replacements with a recovery copy.
10. Add or adapt tests using temporary directories and synthetic fixtures. Assert both the expected result and preservation of unrelated files; clean only the test's own temporary root.
11. Follow the project’s verification policy: compile UI changes; leave backend builds and runtime checks to the user and report what was not verified.

## Review checklist

- Can this operation lose saves if it fails halfway through?
- Does it distinguish regular files, directories, and symlinks before mutation?
- Is cleanup limited to artifacts this code owns and can identify?
- Can concurrent calls race or invalidate caches?
- Are paths and error cases observable in logs without exposing private user data?

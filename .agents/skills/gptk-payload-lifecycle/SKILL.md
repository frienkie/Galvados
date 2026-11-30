---
name: gptk-payload-lifecycle
description: Use when changing GPTK/D3DMetal payload discovery, validation, signing checks, import, deployment, replacement, or removal.
---

# GPTK payload lifecycle

## Scope

Use for `GPTKImporter`, `GPTKDiskImage`, D3DMetal readiness/deployment, and UI or CLI flows that import or remove GPTK. GPTK/D3DMetal is proprietary Apple software that users obtain independently; this repository must not fetch, bundle, or redistribute it.

## Required workflow

1. Trace the full lifecycle: user-selected source → security-scoped access or mounted image → payload location → validation → staged store → deployment/readiness → removal. Read all relevant `GPTKImporter+*.swift` extensions, not only the entry point.
2. Keep source handling local and user-initiated. Preserve security-scoped resource and disk-image mount cleanup with `defer`; do not leave mounts or temporary copies behind on success or failure.
3. Validate before mutation. Require the expected payload layout, required files, supported version metadata, Apple code signatures, and sealed framework contents using the project's existing checks. Fail closed if authenticity cannot be established.
4. Treat bundle contents, paths, symlinks, and metadata as untrusted. Reject unexpected links/special files and prevent path traversal or writes outside the intended store. Do not execute imported payload contents during validation.
5. Use staging and atomic replacement patterns. Do not remove the current known-good store until the new payload is fully copied and revalidated. On failure, clean only the operation's staging area and leave the known-good payload intact.
6. Keep deployment conditional on the existing runtime capability/readiness checks. Do not silently weaken signature, version, or authenticity checks for compatibility.
7. Add tests using temporary stores and synthetic payload fixtures; inject signature verification where the code provides a seam. Never use or modify an installed user's actual GPTK store in tests.
8. Build the relevant Xcode scheme/package and report test limitations.

## Review checklist

- Is the payload independently obtained from Apple and never bundled by this project?
- Are authenticity and completeness checked both before and immediately before store replacement?
- Can a failed copy, signature check, or record write leave the only valid payload lost?
- Are cleanup and removal restricted to the intended store root?
- Are user-facing errors localized and specific without leaking private filesystem details?

---
name: swiftui-localization
description: Use when changing SwiftUI/AppKit screens, user-facing strings, accessibility, or the English source strings catalog.
---

# SwiftUI and localization

## Scope

Use for UI work in `Galvados/`, especially `Views/`, view models, sheets, alerts, settings, menus, accessibility, and `Galvados/Localizable.xcstrings`.

## Required workflow

1. Inspect the target view, its navigation/presentation context, related view model, and nearby localization entries. Follow existing SwiftUI/AppKit patterns instead of introducing a parallel design system.
2. Put new user-facing copy in `Galvados/Localizable.xcstrings` and reference it with localization keys. The catalog source language is English. Follow neighboring key naming and argument/plural conventions; preserve existing translations and avoid unrelated catalog churn.
3. Keep user-visible text concise and actionable. Provide an accessible label or help description for icon-only controls; keep keyboard and focus behavior consistent with the surrounding UI.
4. Check layout at narrow and wide window sizes, long localized strings, Dynamic Type where supported, and empty/loading/error states. Prefer native macOS controls and semantic SwiftUI components.
5. Do not introduce hard-coded user-facing English strings in views, including alerts, button labels, accessibility values, or validation errors.
6. If behavior changes, preserve existing state ownership and async cancellation/error handling. Avoid expensive work directly in `body` and avoid detached tasks unless there is a concrete isolation/lifetime reason.
7. Build the affected Xcode scheme. If runtime preview is available, inspect the actual screen; otherwise state that the UI was not visually verified.

## Review checklist

- Are all newly introduced visible strings in the string catalog?
- Do placeholder indices/types and plural variants match the call site?
- Are controls accessible without relying on icons or color alone?
- Do failure and empty states explain what the user can do next?
- Did the change avoid unrelated localization edits and layout regressions?

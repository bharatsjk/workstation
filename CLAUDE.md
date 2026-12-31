# Workstation

Native macOS 26 utility suite. The feature list is `docs/CHECKLIST.md`. What is verified, experimental or blocked is in `docs/STATUS.md`.

## Commands
- Build: `swift build -j 4`. Test: `scripts/test.sh [filter]` (adds the flags Swift Testing needs without Xcode). Use `JOBS=2` when other builds run.
- Ledger: `scripts/features.py` rebuilds `FEATURES.md` from `docs/ledger/*.tsv` and fails on missing or duplicate IDs, or evidence naming a test that does not exist.

## Layout
- `WSCore`: registry, modules, modes and journal, storage, theme, shared views. Every tool depends on it, so keep changes small.
- `WSSystem`, `WSFiles`, `WSDeveloper`, `WSMedia`: tool groups. Each depends on WSCore only.
- `Workstation`: the app shell, palette, menu bar, home, privacy, productivity, modes.

## Rules
- Every action is a `Command`. Buttons use `CommandButton` or `suite.commands.run`, so permission checks and previews cannot be skipped. Irreversible or destructive commands need a preview.
- Anything a module starts is held by its `ModuleScope`. Sampling starts only when `suite.readings.isWatched` or the user opts in, and stops when neither holds.
- Reversible system settings are exposed as a `SettingControl` so modes can journal and restore them.
- `suite.isIsolated` means tests or demo data. No real system reads that reveal personal content, no writes, no network.
- Put system access behind a small protocol only where a test needs a fake. Parse tool output in pure functions and test those with fixtures.
- Unavailable is `nil` plus a reason. Never zero, never invented.
- No private APIs (no dlopen/dlsym of private frameworks, no private IOKit calls), no sudo, no shell string interpolation (use `Tool.run`), no silent downloads, no speculative HID writes.
- Off by default: clipboard capture, discovery, recording, login launch, background automation, AI access. Ask for a permission only when the user runs the feature.
- Never put clipboard text, file contents or secrets in `suite.log`.
- Delete means Trash, with a preview.

## Interface
Quiet instrument panel. Use `Page`, `Block`, `Row`, `ReadingStrip`, `TrendChart`, `EmptyNote`, `Tag`, `CommandButton`, `.buttonStyle(.ws/.wsPrimary/.wsDanger)` and `@Environment(\.theme)`. Serif only for page and mode names, and `Page` already does that. Sentence case, plain verbs, tabular figures. No gradients, glows, status dots, card grids or color-only meaning. One primary action per page. Every icon-only button needs an accessibility label and help text.

`Tag`, `Row` and friends come from WSCore. `Block` is the section container and `EmptyNote` the empty state, because `Section` and `Empty` collide with SwiftUI and Combine.

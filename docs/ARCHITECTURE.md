# Architecture

One resident process. `Suite` holds the shared services, `ModuleHost` creates only the tools that are on, and each tool puts its timers, observers and tasks in a `ModuleScope` that is closed when the tool is turned off or the app quits.

| Piece | Responsibility |
|---|---|
| `CommandRegistry` | The only way to act. Checks caller grants, availability, inputs, permission and preview, in that order, then runs a cancellable task. |
| `SettingControl` | One reversible setting with read, write and a tolerance for hardware rounding. |
| `Journal` | SQLite rows written before each mode change: previous value, value set, session and status. |
| `ModeEngine` | Plans without writing, applies accepted steps, and restores only values the suite still owns. Mode changes are serialized. |
| `Readings` | Latest values, bounded series and the set of viewers. No visible viewer means no sampling. |
| `WakeKeeper` | The only holder of sleep assertions. |
| `Vault`, `SecretStore` | AES-GCM with a Keychain key. |
| `Tool` | Runs system tools without a shell, with timeout and cancellation. |

## Restore rules
- Current value equals what the mode set: write the previous value back.
- Current value differs: a person changed it, so keep it.
- A later mode changed the same setting: hand the earlier baseline to that mode and step aside.
- Device missing or write refused: keep the row open, name the setting and offer Retry.
- After a crash or quit, open rows are offered on the next launch. Nothing is restored without a request.

## Decisions
- Swift package and command line tools only, so Xcode is not needed. `scripts/build-app.sh` assembles and ad-hoc signs the bundle.
- Swift 5 language mode. The Swift 6 compiler still reports most data-race problems as warnings.
- SQLite for all stored state. No dependencies.
- The window is built on demand and released on close. Closing it returns the app to menu bar only.
- Palette shortcut is Option Space. It avoids Spotlight and the Command K palettes many apps use, and can be changed.
- Private APIs are not used, which leaves external monitor hardware brightness, display rotation, charge limits and Razer lighting blocked.

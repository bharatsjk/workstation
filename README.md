# Workstation

A native macOS 26 utility: one menu bar item, a keyboard palette and a full window when you want it. 25 tools share one process, one command registry and one restore journal.

![Overview](docs/screenshots/overview.png)

This is a **v1.0.0 release candidate**. It has only been tried on one Mac, a MacBook Air M4. Many features are tested against simulated devices and still need a check on real hardware. See [the status page](docs/STATUS.md) before you rely on it.

## Build and test

```bash
scripts/build-app.sh        # dist/Workstation.app, ad-hoc signed for this Mac, plus a zip and checksum
scripts/test.sh             # every suite, each in its own process
scripts/features.py         # rebuilds FEATURES.md and checks all 547 IDs
scripts/measure.py 300 idle # also: monitoring, automation, effects, window, launch, palette
scripts/conditions.py       # launch and quit with no network, Ollama, drive or permissions
```

Needs macOS 26 and the Xcode command line tools (`xcode-select --install`). No packages are downloaded. There is no notarized download, so you build the app yourself.

## Try it without touching anything

```bash
open -n dist/Workstation.app --args --demo
```

The demo uses made-up data in a temporary folder. It cannot change a setting, read personal content or use the network.

## A short walkthrough

1. Open `dist/Workstation.app`. It asks for nothing. The window closes to a single menu bar symbol.
2. Press **Option Space**. Type an app name and press Return, or try `48 * 1.15` or `20 km to miles`.
3. On **Overview**, read CPU, memory pressure, the external drive and power. Turn Monitor off in Settings, Tools, and the readings stop.
4. Open **Gaming, Steam check**. If Steam points to an old drive name, both paths are shown. Nothing changes until you confirm the repair.
5. Open **Modes, Gaming**. Each line shows the current value, the new one and whether it can be undone. Apply it, then press **Restore**.
6. For a first real action, run **Keep this Mac awake** for one minute from the palette, then **Let this Mac sleep**.

macOS asks for a permission only when you first use a feature that needs it. Clipboard history, recording, device discovery, login launch, automation triggers and agent access are off until you turn them on.

## If something goes wrong

- **A mode left a setting changed.** Open Modes and press Restore. Rows stay listed until they are put back, also after a crash.
- **A drive or device was missing.** Reconnect it and press Restore again.
- **Start over.** Quit, then move `~/Library/Application Support/Workstation` to the Trash.
- **Remove it.** Quit and move the app to the Trash. It installs no helpers.

## Layout

`WSCore` holds the shared services. `WSSystem`, `WSFiles`, `WSDeveloper` and `WSMedia` hold the tools. `Workstation` is the shell. [Architecture](docs/ARCHITECTURE.md) has the details, and [the checklist](docs/CHECKLIST.md) lists every planned feature.

## License

The code is under the [MIT License](LICENSE). The bundled Bodoni Moda font has its own licence, the [SIL Open Font License](Resources/Fonts/BodoniModa-OFL.txt).

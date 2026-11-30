# Touchbar Codex

Your Codex pet on your MacBook Touch Bar — showing live Codex CLI & Codex Desktop activity, context usage, and rate limits right on the Touch Bar.

Adapted and extended from [Touchbar Claude](https://github.com/nokzon/touchbar-claude) for OpenAI Codex, with live support for the pet you selected in Codex. Support for Antigravity and more coding agents coming soon.

## What it shows

- **Ready** (`idle`): Your pet idles, blinks, strolls across the Touch Bar, and waves.
- **Working** (`working`): Your pet codes away on its laptop with rising code blocks, sparks, rotating status verbs, active tool action, and elapsed time.
- **Needs you** (`waiting`): Your pet raises its hand with a bobbing `?` indicator whenever Codex asks for permission.
- **Done** (`done`): Your pet celebrates with confetti bursts, jumping, and cheering after a turn finishes (holds for 60s before returning to idle).

## Pet Selection

Touchbar Codex automatically reads your selected pet from `~/.codex/config.toml` (`[desktop] selected-avatar-id`) and `~/.codex/.codex-global-state.json`, and bundles all 9 built-in Codex pets (`Codex`, `Dewey`, `Fireball`, `Hoots`, `Rocky`, `Seedy`, `Stacky`, `BSOD`, `Null Signal`) plus any custom pets in `~/.codex/pets/`.

You can also switch pets anytime from the menu bar icon -> **Pet**, or keep **Follow Codex** selected to sync automatically.

## Tap and hold

- **Tap** the Touch Bar pet to jump directly back to the app hosting your Codex session (Codex Desktop, Terminal, iTerm2, VS Code, Cursor, etc.).
- **Hold** the Touch Bar pet — or click the menu bar icon -> **Show Session Details (15s)** — to toggle the details view for 15 seconds:
  - Model & reasoning effort (resolved from `~/.codex/models_cache.json`)
  - Context window usage (`used / limit` + color gauge)
  - Plan rate limits (`5 HOURS`, `WEEK`, `MONTH` with reset countdowns & gauges, shown for 5 minutes after the latest reply)
  - Project & git branch

## Install

```bash
cd path/to/touchbar-codex
./install.sh
```

To start Touchbar Codex automatically at login:

```bash
./install.sh --login
```

### What `install.sh` does

1. Runs `./build.sh` to compile `build/Touchbar Codex.app` and bundle the Codex pet spritesheets from `/Applications/ChatGPT.app/Contents/Resources/app.asar` (if installed).
2. Copies `hooks/codexbar-hook.sh` to `~/.codex/codexbar/codexbar-hook.sh`.
3. Safely merges Touchbar Codex hook entries into `~/.codex/hooks.json` (backing up to `~/.codex/hooks.json.codexbar-backup` and keeping any existing hooks intact).
4. Launches `build/Touchbar Codex.app`.

## Everyday use

- **Start it**: `open "build/Touchbar Codex.app"`
- **After editing code**: `./build.sh`, then quit from the menu bar icon and open again
- **Switch pet or preview animations**: menu bar icon -> **Pet** / **Preview animation**
- **Hide / Quit**: menu bar icon -> **Hide from Touch Bar** / **Quit Touchbar Codex**

## Uninstall

```bash
./install.sh --uninstall
```

## License

MIT License — see [LICENSE](LICENSE). Based on [Touchbar Claude](https://github.com/nokzon/touchbar-claude) by Janelle Tan.

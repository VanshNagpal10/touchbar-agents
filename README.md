# Touchbar Codex

Your Codex pet on your MacBook Touch Bar — showing live **Codex Desktop** & **Codex CLI** activity, model & context usage, rate limits, and active project right on the Touch Bar.

Adapted and extended from [Touchbar Claude](https://github.com/nokzon/touchbar-claude) for OpenAI Codex, with automatic sync for the pet you selected in Codex. Support for **Antigravity** and more coding agents coming soon.

![Touchbar Codex Working](assets/state-working.png)

---

## What it shows

Touchbar Codex tracks both **Codex Desktop (`ChatGPT.app`)** and **Codex CLI** in real time and animates your pet across every stage of a turn:

- **Ready** (`idle`) — Your pet idles, blinks, strolls across the Touch Bar, and waves while waiting for your prompt.

  ![Ready state](assets/state-idle.png)

- **Working** (`working`) — Your pet codes away on its laptop with rising code blocks, sparks, rotating status verbs, active tool action, and an elapsed timer.

  ![Working state](assets/state-working.png)

- **Needs you** (`waiting`) — Your pet raises its hand with a bobbing `?` indicator whenever Codex asks for approval or input.

  ![Waiting state](assets/state-waiting.png)

- **Done** (`done`) — Your pet celebrates with confetti bursts and cheering when a turn finishes (holds for 60s before returning to idle).

  ![Done state](assets/state-done.png)

---

## Tap & hold — Session Details

- **Tap** the Touch Bar pet to jump straight back to the app hosting your active Codex session (Codex Desktop, Terminal, iTerm2, VS Code, Cursor, etc.).
- **Hold** the Touch Bar pet — or click the menu bar icon → **Show Session Details (15s)** — to view live session metrics for 15 seconds:
  - **Model & reasoning effort** (resolved from `~/.codex/models_cache.json`)
  - **Context window usage** (`used / limit` + color gauge)
  - **Plan rate limits** (`5 HOURS`, `WEEK`, `MONTH` with reset countdowns & gauges, shown for 5 minutes after the latest reply)
  - **Project & git branch**

![Session Details](assets/session-details.png)

---

## Choose your pet

You can choose from **all 9 built-in Codex pets** (`Codex`, `Dewey`, `Fireball`, `Hoots`, `Rocky`, `Seedy`, `Stacky`, `BSOD`, `Null Signal`) plus any custom pets in `~/.codex/pets/`.

Touchbar Codex automatically syncs with the pet you select in Codex (`~/.codex/config.toml` → `selected-avatar-id`), or you can switch pets anytime from the menu bar icon → **Pet**.

| | |
| --- | --- |
| **Seedy** ![Seedy](assets/pet-seedy.png) | **BSOD** ![BSOD](assets/pet-bsod.png) |
| **Hoots** ![Hoots](assets/pet-hoots.png) | **Dewey** ![Dewey](assets/pet-dewey.png) |

---

## Requirements

- macOS on a MacBook with a Touch Bar
- [OpenAI Codex](https://openai.com/codex/) (Desktop via `ChatGPT.app` and/or `codex` CLI)
- Xcode Command Line Tools (`swiftc`)

---

## Install

```bash
git clone https://github.com/VanshNagpal10/touchbar-codex.git
cd touchbar-codex
./install.sh
```

To start Touchbar Codex automatically at login:

```bash
./install.sh --login
```

### What `install.sh` does

1. Runs `./build.sh` to compile `build/Touchbar Codex.app` and extract the Codex pet spritesheets from `/Applications/ChatGPT.app/Contents/Resources/app.asar` (if installed).
2. Copies `hooks/codexbar-hook.sh` to `~/.codex/codexbar/codexbar-hook.sh`.
3. Safely merges Touchbar Codex hook entries into `~/.codex/hooks.json` (backing up to `~/.codex/hooks.json.codexbar-backup` and keeping existing hooks intact) and marks them trusted via `codex app-server`.
4. Launches `build/Touchbar Codex.app`.

---

## Everyday use

- **Start it:** `open "build/Touchbar Codex.app"`
- **After editing code:** `./build.sh`, then quit from the menu bar icon and open again
- **Switch pet or preview animations:** menu bar icon → **Pet** / **Preview animation**
- **Hide / Quit:** menu bar icon → **Hide from Touch Bar** / **Quit Touchbar Codex**

---

## Uninstall

```bash
./install.sh --uninstall
```

---

## License

MIT License — see [LICENSE](LICENSE). Based on [Touchbar Claude](https://github.com/nokzon/touchbar-claude) by Janelle Tan.

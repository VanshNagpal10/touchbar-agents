# Touchbar Codex

Your Codex & Antigravity companion on your MacBook Touch Bar — showing live **Codex Desktop**, **Codex CLI**, and **Antigravity** activity, context usage, rate limits/quotas, and active project right on the Touch Bar.

Adapted and extended from [Touchbar Claude](https://github.com/nokzon/touchbar-claude) for OpenAI Codex and Google Antigravity, with automatic sync for the pet you selected in Codex and a custom Zero-G Astronaut Bot for Antigravity.

![Touchbar Codex](assets/cover.jpg)

---

## What it shows

Touchbar Codex tracks **Codex Desktop (`ChatGPT.app`)**, **Codex CLI**, and **Antigravity** in real time and animates your mascot across every stage of a turn:

- **Ready** (`idle`) — Your pet idles, blinks, strolls across the Touch Bar, and waves while giving you one-tap **Quick Actions** (`+ New`, `Open <project>`, `Details`).

  ![Ready state with quick actions](assets/idle-quick-actions.png)

- **Working** (`working`) — Your pet codes away on its laptop with rising code blocks, sparks, rotating status verbs, **live tool targets** (e.g. `Editing Mascot.swift · 12s`, `Running git status · 4s`), an elapsed timer, and a live **`+lines / -lines`** diff counter pill when files change.

  ![Working state](assets/state-working.png)

- **Needs you** (`waiting`) — Your pet raises its hand with a bobbing `?` indicator, shows the exact pending command/file, and replaces the right side of the bar with **`✓ Allow`**, **`✕ Deny`**, and **`Open`** buttons so you can respond directly from the Touch Bar without switching windows.

  ![Waiting state with Allow and Deny buttons](assets/waiting-approval.png)

- **Done** (`done`) — Your pet celebrates with confetti bursts and cheering when a turn finishes (holds for 60s before returning to idle) alongside the turn's `+lines / -lines` summary.

  ![Done state](assets/state-done.png)

---

## Interactive Touch Bar Controls

- **Approve / Deny from the Touch Bar:** When Codex requests tool or command approval, tap **`✓ Allow`** or **`✕ Deny`** directly on the Touch Bar (resolves Codex CLI `PermissionRequest` hooks in place without switching windows, or focuses Codex Desktop / clicks the approval prompt when Accessibility is enabled), or tap **`Open`** to inspect it in the app.
- **Quick Actions on Idle:**
  - **`+ New`** — Opens a fresh Codex thread (`codex://threads/new`) or a new Antigravity conversation (`antigravity://open`).
  - **`Open <project>`** — Opens your last active project folder in your configured editor from `~/.codex/config.toml` (VS Code, Cursor, Xcode, Zed) or Finder.
  - **`Details`** — Toggles Session Details.
- **Attention Pulse When Unfocused:** If you're working in Chrome, Xcode, or another app while a background agent finishes or hits a permission prompt, the entire Touch Bar gently pulses until you tap it or switch back:
  - **Red pulse (`Needs you`)** — Alerts you immediately when an agent needs approval or input:

    ![Red attention pulse on waiting](assets/pulse-waiting.png)

  - **Green pulse (`Done!`)** — Celebrates when a background task finishes:

    ![Green attention pulse on done](assets/pulse-done.png)
- **Tap & Hold:**
  - **Tap** the pet or status area to jump straight back to the app hosting your active Codex session (Codex Desktop, Terminal, iTerm2, VS Code, Cursor, etc.).
  - **Tap & hold** the pet — or click the menu bar icon → **Show Session Details (15s)** — to view live session metrics:
    - **Model & reasoning effort** (resolved from `~/.codex/models_cache.json`)
    - **Context window usage** (`used / limit` + color gauge)
    - **Plan rate limits** (`5 HOURS`, `WEEK`, `MONTH` with reset countdowns & gauges, shown for 5 minutes after the latest reply)
    - **Project & git branch**
  - **Inside Session Details:** tap anywhere on the usage/details strip to close it back to the main bar, or tap the pet on the left to open Codex.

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

## Antigravity Support

Touchbar Codex now includes first-class **Antigravity** support with automatic agent switching:

- **Auto-Switch (`Agent → Auto`):** Automatically switches between **Codex** and **Antigravity** based on whichever agent is actively working, waiting, or focused — or lock to either one anytime from the menu bar → **Agent**.
- **Custom Zero-G Astronaut Bot:** Antigravity gets its own custom pixel-art Zero-G Astronaut Bot on the Touch Bar and menu bar, complete with floating idle, holo-console coding, `?` beacon waiting, and confetti celebration animations.
- **Live Usage, Quota & Tool Details:**
  - Live tool targets (`Editing Mascot.swift`, `Running ...`) and `+lines / -lines` diff counts from Antigravity transcripts
  - **Model & Plan** (e.g. `Gemini 4 Hydrogen`, `Pro`), **Context Window** (`used / 1M`), **Model Quota % + reset countdown**, and **Prompt / Flow Credits** polled directly from Antigravity's local Language Server
  - **`+ New`** opens the New Conversation composer in Antigravity (`antigravity://open`), **`Open <project>`** opens your active Antigravity workspace, and tapping the bot jumps straight back to Antigravity.

---

## Requirements

- macOS on a MacBook with a Touch Bar
- [OpenAI Codex](https://openai.com/codex/) (Desktop via `ChatGPT.app` and/or `codex` CLI) and/or **Antigravity**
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

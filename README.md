# TouchBar Agents

Your **Codex**, **Antigravity**, and **Claude Code** companion on your MacBook Touch Bar — showing live agent activity, tool targets, line diffs, context usage, rate limits/quotas, and active projects right on the Touch Bar.

Built for **OpenAI Codex** (Desktop & CLI), **Google Antigravity**, and **Claude Code** — originally adapted from [Touchbar Claude](https://github.com/nokzon/touchbar-claude) and expanded into a unified multi-agent Touch Bar companion with automatic agent switching, custom pixel mascots, full-bar attention alerts, and one-tap controls.

![TouchBar Agents](assets/cover.jpg)

---

## What it shows

TouchBar Agents tracks **Codex Desktop (`ChatGPT.app`)**, **Codex CLI**, **Antigravity**, and **Claude Code** in real time and animates your active agent's mascot across every stage of a turn:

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

- **Approve / Deny from the Touch Bar:** When Codex or Claude Code requests tool or command approval, tap **`✓ Allow`** or **`✕ Deny`** directly on the Touch Bar (resolves CLI `PermissionRequest` hooks in place without switching windows, or focuses the app when needed), or tap **`Open`** to inspect it in the app.
- **Quick Actions on Idle:**
  - **`+ New`** — Opens a fresh Codex thread (`codex://threads/new`), a new Antigravity conversation (`antigravity://open`), or launches a new Claude Code terminal session.
  - **`Open <project>`** — Opens your last active project folder in your configured editor from `~/.codex/config.toml` (VS Code, Cursor, Xcode, Zed) or Finder.
  - **`Details`** — Toggles Session Details.
- **Attention Pulse When Unfocused:** If you're working in Chrome, Xcode, or another app while a background agent finishes or hits a permission prompt, the entire Touch Bar gently pulses until you tap it or switch back:
  - **Red pulse (`Needs you`)** — Alerts you immediately when an agent needs approval or input:

    ![Red attention pulse on waiting](assets/pulse-waiting.png)

  - **Green pulse (`Done!`)** — Celebrates when a background task finishes:

    ![Green attention pulse on done](assets/pulse-done.png)
- **Tap & Hold:**
  - **Tap** the pet or status area to jump straight back to the app hosting your active session (Codex Desktop, Antigravity, Terminal, iTerm2, VS Code, Cursor, etc.).
  - **Tap & hold** the pet — or click the menu bar icon → **Show Session Details (15s)** — to view live session metrics:
    - **Model & reasoning effort**
    - **Context window usage** (`used / limit` + color gauge)
    - **Plan rate limits & quotas** (`5 HOURS`, `WEEK`, `MONTH` or model quota + credits with reset countdowns & gauges)
    - **Project & git branch**
  - **Inside Session Details:** tap anywhere on the usage/details strip to close it back to the main bar, or tap the pet on the left to jump to the active agent.

![Session Details](assets/session-details.png)

---

## Multi-Agent Mascots & Features

### Codex
You can choose from **all 9 built-in Codex pets** (`Codex`, `Dewey`, `Fireball`, `Hoots`, `Rocky`, `Seedy`, `Stacky`, `BSOD`, `Null Signal`) plus any custom pets in `~/.codex/pets/`.

TouchBar Agents automatically syncs with the pet you select in Codex (`~/.codex/config.toml` → `selected-avatar-id`), or you can switch pets anytime from the menu bar icon → **Pet**.

| | |
| --- | --- |
| **Seedy** ![Seedy](assets/pet-seedy.png) | **BSOD** ![BSOD](assets/pet-bsod.png) |
| **Hoots** ![Hoots](assets/pet-hoots.png) | **Dewey** ![Dewey](assets/pet-dewey.png) |

---

### Antigravity Support

TouchBar Agents includes first-class **Antigravity** support with automatic agent switching:

- **Auto-Switch (`Agent → Auto`):** Automatically switches between **Codex**, **Antigravity**, and **Claude Code** based on whichever agent is actively working, waiting, or focused — or lock to any one anytime from the menu bar → **Agent**.
- **Custom Zero-G Astronaut Bot:** Antigravity gets its own custom pixel-art Zero-G Astronaut Bot on the Touch Bar and menu bar, complete with floating idle, holo-console coding, `?` beacon waiting, and confetti celebration animations.
- **Live Usage, Quota & Tool Details:**
  - Live tool targets (`Editing Mascot.swift`, `Running ...`) and `+lines / -lines` diff counts from Antigravity transcripts
  - **Model & Plan** (e.g. `Gemini 4 Hydrogen`, `Pro`), **Context Window** (`used / 1M`), **Model Quota % + reset countdown**, and **Prompt / Flow Credits** polled directly from Antigravity's local Language Server
  - **`+ New`** opens the New Conversation composer in Antigravity (`antigravity://open`), **`Open <project>`** opens your active Antigravity workspace, and tapping the bot jumps straight back to Antigravity.

---

### Claude Code Support

TouchBar Agents also supports **Claude Code** out of the box alongside Codex and Antigravity:

- **Iconic Clay-Orange Pixel Mascot:** Shows the classic Claude Code pixel mascot in clay orange (`#D97757`) on both the menu bar and Touch Bar.
- **Interactive Permission Prompts & Tool Targets:** Displays live tool targets (`Editing ...`, `Running ...`), line diff badges, and **`✓ Allow` / `✕ Deny` / `Open`** actions directly on the Touch Bar via Claude Code `PermissionRequest` hooks.
- **Usage & Transcript Telemetry:** Shows active model & effort, context window fill, and `5 HOURS` / `WEEK` rate limits from Claude Code statusline & JSONL transcripts, plus **`+ New`** to open a fresh Claude Code session.

---

## Requirements

- macOS on a MacBook with a Touch Bar
- Any combination of:
  - [OpenAI Codex](https://openai.com/codex/) (Desktop via `ChatGPT.app` and/or `codex` CLI)
  - **Antigravity**
  - [Claude Code](https://docs.anthropic.com/en/docs/claude-code)
- Xcode Command Line Tools (`swiftc`)

---

## Install

```bash
git clone https://github.com/VanshNagpal10/touchbar-agents.git
cd touchbar-agents
./install.sh
```

To start TouchBar Agents automatically at login:

```bash
./install.sh --login
```

### What `install.sh` does

1. Runs `./build.sh` to compile `build/TouchBar Agents.app` and extract the Codex pet spritesheets from `/Applications/ChatGPT.app/Contents/Resources/app.asar` (if installed).
2. Copies `hooks/codexbar-hook.sh` to `~/.codex/codexbar/codexbar-hook.sh`, safely merges Codex hook entries into `~/.codex/hooks.json` (backing up to `~/.codex/hooks.json.codexbar-backup`), and marks them trusted via `codex app-server`.
3. If Claude Code is detected (`~/.claude` or `claude` CLI), copies `hooks/claudebar-hook.sh` and `hooks/claudebar-statusline.sh` to `~/.claude/claudebar/` and safely merges Claude hooks & statusline config into `~/.claude/settings.json` (backing up to `~/.claude/settings.json.claudebar-backup`).
4. Launches `build/TouchBar Agents.app`.

---

## Everyday use

- **Start it:** `open "build/TouchBar Agents.app"`
- **After editing code:** `./build.sh`, then quit from the menu bar icon and open again
- **Switch agent, pet, or preview animations:** menu bar icon → **Agent** / **Pet** / **Preview animation**
- **Hide / Quit:** menu bar icon → **Hide from Touch Bar** / **Quit TouchBar Agents**

---

## Uninstall

```bash
./install.sh --uninstall
```

---

## License

MIT License — see [LICENSE](LICENSE). Based on [Touchbar Claude](https://github.com/nokzon/touchbar-claude) by Janelle Tan.

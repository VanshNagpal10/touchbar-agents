# TouchBar Agents

Your **Codex**, **Antigravity**, and **Claude Code** companion on your MacBook Touch Bar — showing live agent activity, tool targets, line diffs, context usage, rate limits/quotas, active projects, one-tap reasoning effort toggles, and background alert chimes right on the Touch Bar.

Built for **OpenAI Codex** (Desktop & CLI), **Google Antigravity**, and **Claude Code** — originally adapted from [Touchbar Claude](https://github.com/nokzon/touchbar-claude) and expanded into a unified multi-agent Touch Bar companion with automatic agent switching, custom pixel mascots, full-bar attention alerts, interactive Session Details controls, and macOS sound/banner notifications.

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
  - **`+ New`** — Opens a fresh Codex thread (`codex://threads/new`), a new Antigravity conversation (`antigravity://open`), or launches a new Claude Code session.
  - **`Open <project>`** — Opens your last active project folder in your configured editor from `~/.codex/config.toml` (VS Code, Cursor, Xcode, Zed) or Finder.
  - **`Presets`** — Opens a native scrollable Touch Bar strip (`NSScrollView`) of one-tap slash commands, agent skills, and custom presets.
  - **`Chats`** / **`Threads`** — Opens a scrollable Chat / Thread Switcher displaying your recent conversations across projects.
- **Attention Pulse When Unfocused:** If you're working in Chrome, Xcode, or another app while a background agent finishes or hits a permission prompt, the entire Touch Bar gently pulses until you tap it or switch back:
  - **Red pulse (`Needs you`)** — Alerts you immediately when an agent needs approval or input:

    ![Red attention pulse on waiting](assets/pulse-waiting.png)

  - **Green pulse (`Done!`)** — Celebrates when a background task finishes:

    ![Green attention pulse on done](assets/pulse-done.png)
- **macOS Sound Chime & Notification Banners:**
  - Plays an optional, subtle macOS system sound chime (`Glass` on **Done!**, `Tink` on **Needs you** by default) and can optionally post macOS notification banners whenever any background agent finishes or needs approval while unfocused.
  - Monitors **Codex**, **Antigravity**, and **Claude Code** simultaneously in the background (even while another agent is shown), deduplicates per-session episodes to prevent double-firing, and stays silent if that session's app is already frontmost.
  - Configurable right from the menu bar → **Alerts** (**Sound Chime**, **Notification Banner**, **Chime on Done!**, **Chime on Needs you**, and **Chime Sound** picker: `Auto`, `Glass`, `Tink`, `Pop`, `Ping`, `Purr`, `Submarine`), persisted in `UserDefaults`. Clicking a notification banner jumps straight to that agent session.
- **Tap, Hold & Interactive Session Details:**
  - **Tap** the pet or status area to jump straight back to the app hosting your active session (Codex Desktop, Antigravity, Terminal, iTerm2, Ghostty, Warp, VS Code, Cursor, etc.).
  - **Tap & hold** the pet or Touch Bar (or click menu bar icon → **Show Session Details (15s)**) to view live session metrics:
    - **Model & reasoning effort** (interactive pill for quick-toggling effort or viewing model quotas)
    - **Context window usage** (`used / limit` + color gauge)
    - **Plan rate limits & quotas** (`5 HOURS`, `WEEK`, `MONTH` or model quota + credits with reset countdowns & gauges)
    - **Project & git branch**
  - **Model Switcher & Reasoning Effort Quick-Toggle (`Low` / `Med` / `High` / `XHigh`):**
    - **Codex:** Tap the **`MODEL ▾`** button inside Session Details to open an inline Touch Bar model picker showing all models available on your account (`model/list` & `~/.codex/models_cache.json`, e.g. `GPT-6-Luna`, `GPT-5.6-Terra`, `GPT-5.6-Luna`) and switch `model` in `~/.codex/config.toml` via `codex app-server` (`config/batchWrite`), or tap **`EFFORT ↻`** to cycle `model_reasoning_effort` (`low` → `medium` → `high` → `xhigh`) with immediate inline feedback (`SAVED ✓`).
    - **Claude Code:** Tap **`MODEL ▾`** inside Session Details to pick between `Opus`, `Sonnet`, and `Haiku` (or custom configured models) in `~/.claude/settings.json`, or tap **`EFFORT ↻`** to cycle `effortLevel` (`low` / `medium` / `high` / `xhigh`) atomically with synced transcript and statusline state.
  - **Preset Commands & Slash Workflows Strip:** Tap **`Presets`** on Idle (or choose **Show Presets & Workflows (20s)** from the menu bar) to swipe through scrollable Apple-style Touch Bar pills tailored to the active agent (with **`‹ Back`** or mascot tap to return):
    - **Antigravity:** Launches `antigravity://open?prompt=...` pre-filled with built-in slash commands (`/plan`, `/boost`, `/grill-me`, `/goal`, `/teamwork`, `/browser`, `/schedule`, `/compact`), quick prompts (`Review Changes`, `Fix Tests`), and skills discovered from `~/.gemini/antigravity/builtin/skills/` and `~/.gemini/config/plugins/`.
    - **Codex:** Opens instant code review (`codex://threads/<id>?view=review` when a thread ID is active), pre-filled new threads (`codex://threads/new?prompt=...&path=...`), Skills (`codex://skills`), and `.system` skills from `~/.codex/skills/.system/` (`$review-agent`, `$skill-creator`, `$skill-installer`, `$openai-docs`, `$imagegen`).
    - **Claude Code:** Launches `claude://code/new?prompt=...&folder=...` in Claude Desktop or opens Terminal in your active workspace running `claude` with `/plan`, `/review`, `/compact`, `/init`, `/doctor`, plus commands/skills discovered from `~/.claude/commands/`, `~/.claude/skills/`, and installed plugins.
    - **Custom Presets:** Add or edit your own presets in `~/.config/touchbar-agents/presets.json` (`"presets": [{ "title", "prompt", "url", "agent" }]`, accessible via menu bar **Edit Custom Presets…**).
  - **Interactive Chat / Thread Switcher (`Chats` / `Threads`):** Tap **`Chats`** (Antigravity / Claude) or **`Threads`** (Codex) on Idle — or choose **Switch Chat / Thread (20s)** from the menu bar — to expand your most recent sessions with project badge, relative time, live status dot, and title (`portfolio`, `touchbar-codex`, `touchbar-agents`, etc.):
    - **Antigravity:** Lists recent conversations from `~/.gemini/antigravity/conversation_summaries.db` and jumps directly to the selected chat or project workspace (`antigravity://open?project=...`, plus direct row selection when Accessibility is enabled).
    - **Codex:** Lists recent non-archived threads from `~/.codex/state_5.sqlite` and jumps straight to any thread via `codex://threads/<id>`.
    - **Claude Code:** Lists recent sessions from `~/.claude/history.jsonl` and live sessions, activating active Desktop/terminal sessions or resuming past CLI conversations with `claude --resume <id>`.
  - **Antigravity Live Multi-Model Quotas:**
    - Tap the **`MODEL`** or **`QUOTA`** pill inside Antigravity Session Details to open an inline Touch Bar view showing live remaining quota `%`, color-coded gauges, active-model indicator (`•`), and reset timers across all models from `GetUserStatus` (e.g., `Gemini 4 Hydrogen`, `Gemini 4 Carbon`, `Gemini 4 Neon`, `Claude Opus 5.5`, `Claude Sonnet 5.5`).
    - Tap **`‹ Back`** to return to Session Details, tap the mascot on the left (`pt.x < 50`) to jump to Antigravity, or tap elsewhere on the details strip (`pt.x >= 50`) to close back to the main bar.

![Session Details](assets/session-details.png)

---

## Multi-Agent Mascots & Features

### Codex
You can choose from **all 9 built-in Codex pets** (`Codex`, `Dewey`, `Fireball`, `Hoots`, `Rocky`, `Seedy`, `Stacky`, `BSOD`, `Null Signal`) plus any custom pets in `~/.codex/pets/`.

- **Config Sync & Quick-Toggles:** Automatically syncs with your active pet in `~/.codex/config.toml` (`selected-avatar-id`), lets you switch between all account-available Codex models (`GPT-6-Luna`, `GPT-5.6-Terra`, `GPT-5.6-Luna`, etc.) right from the Session Details **`MODEL ▾`** button, and cycles `model_reasoning_effort` (`low` / `medium` / `high` / `xhigh`) from the **`EFFORT ↻`** button via `codex app-server` (`config/batchWrite`).
- **Desktop + CLI Tracking:** Monitors Codex Desktop (`ChatGPT.app`) SQLite + `.jsonl` rollouts alongside Codex CLI `hooks.json` events, line diffs, and `✓ Allow` / `✕ Deny` approvals.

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
  - **Model & Plan** (e.g. `Gemini 4 Hydrogen`, `Pro`), **Context Window** (`used / 1M`), **Model Quota % + reset countdown**, and **Prompt / Flow Credits** polled directly from Antigravity's local Language Server (`GetUserStatus`, bypassing system HTTP proxies for loopback RPCs)
  - **Inline Multi-Model Quotas View:** Tap **`MODEL`** or **`QUOTA`** inside Session Details to inspect live remaining quota `%` across all models (`Gemini 4 Hydrogen`, `Gemini 4 Carbon`, `Gemini 4 Neon`, `Claude Opus 5.5`, `Claude Sonnet 5.5`) and tap **`‹ Back`** to return
  - **`+ New`** opens the New Conversation composer in Antigravity (`antigravity://open`), **`Open <project>`** opens your active Antigravity workspace, and tapping the bot jumps straight back to Antigravity.

---

### Claude Code Support

TouchBar Agents also supports **Claude Code** out of the box alongside Codex and Antigravity:

- **Iconic Clay-Orange Pixel Mascot:** Shows the classic Claude Code pixel mascot in clay orange (`#D97757`) on both the menu bar and Touch Bar.
- **Interactive Permission Prompts & Tool Targets:** Displays live tool targets (`Editing ...`, `Running ...`), line diff badges, and **`✓ Allow` / `✕ Deny` / `Open`** actions directly on the Touch Bar via Claude Code `PermissionRequest` hooks.
- **Usage, Model & Effort Quick-Toggles:** Shows active model & effort (`perTurnEffort` / statusline / `~/.claude/settings.json`), context window fill, and `5 HOURS` / `WEEK` rate limits, supports switching models (`MODEL ▾`) and cycling `effortLevel` (`EFFORT ↻`: `low` / `medium` / `high` / `xhigh`) right from Session Details, and includes **`+ New`** to open a fresh Claude Code session.

---

## Requirements

- macOS 11+ on a MacBook with a Touch Bar (Universal Binary: Apple Silicon & Intel)
- Any combination of:
  - [OpenAI Codex](https://openai.com/codex/) (Desktop via `ChatGPT.app` and/or `codex` CLI)
  - **Antigravity**
  - [Claude Code](https://docs.anthropic.com/en/docs/claude-code)
- *Only if building from source:* Xcode / Xcode Command Line Tools (`swiftc`)

---

## Install

### Option 1: Standalone App (`.dmg`, No Cloning Required)

1. Download the latest `TouchBar-Agents-*-universal.dmg` from [GitHub Releases](https://github.com/VanshNagpal10/touchbar-agents/releases).
2. Drag **`TouchBar Agents.app`** into **`Applications`**.
3. **First launch (unsigned open-source build):** If macOS says *"Apple could not verify 'TouchBar Agents'"*, either click **Open Anyway** in **System Settings → Privacy & Security**, or run once:
   ```bash
   xattr -d com.apple.quarantine "/Applications/TouchBar Agents.app"
   ```
4. Launch **TouchBar Agents** from **Applications** or **Spotlight (`⌘Space`)** — it automatically sets up Codex CLI & Claude Code hooks on first launch (Antigravity works out of the box), extracts any local Codex pet spritesheets, and lets you enable **Start at Login** from the menu bar icon.

### Option 2: Build & Install from Source

```bash
git clone https://github.com/VanshNagpal10/touchbar-agents.git
cd touchbar-agents
./install.sh
```

To also start TouchBar Agents automatically at login:

```bash
./install.sh --login
```

### Packaging a Distributable `.dmg`

```bash
./package_dmg.sh
```

Outputs a compressed Universal `.dmg` (`arm64` + `x86_64`) with SHA-256 checksum into `dist/`.

### What Setup Does

1. Compiles `TouchBar Agents.app` (`arm64` + `x86_64`) and bundles hook scripts plus `AppIcon.icns`.
2. Installs/updates `~/.codex/codexbar/codexbar-hook.sh`, safely merges Codex hook entries into `~/.codex/hooks.json` (backing up to `~/.codex/hooks.json.codexbar-backup`), and marks them trusted via `codex app-server`.
3. If Claude Code is detected (`~/.claude` or `claude` CLI), installs/updates `~/.claude/claudebar/` hook/statusline scripts and merges them into `~/.claude/settings.json` (backing up to `~/.claude/settings.json.claudebar-backup`).
4. Installs to **`/Applications/TouchBar Agents.app`** and launches it.

---

## Everyday use

- **Launch anytime:** Open **TouchBar Agents** from **Applications** or Spotlight (`⌘Space`) — launching again while running wakes the Touch Bar strip
- **Start at Login / Re-sync Hooks:** Menu bar icon → **Start at Login** / **Setup / Repair Agent Hooks…**
- **Configure alerts, agent, pet, presets, chats, or preview animations:** Menu bar icon → **Alerts** / **Agent** / **Pet** / **Show Presets & Workflows (20s)** / **Switch Chat / Thread (20s)** / **Edit Custom Presets…** / **Preview animation**
- **Hide / Quit:** Menu bar icon → **Hide from Touch Bar** / **Quit TouchBar Agents**

---

## Uninstall

```bash
./install.sh --uninstall
```
*(Or drag `/Applications/TouchBar Agents.app` to Trash and turn off **Start at Login** first.)*

---

## License

MIT License — see [LICENSE](LICENSE). Based on [Touchbar Claude](https://github.com/nokzon/touchbar-claude) by Janelle Tan.

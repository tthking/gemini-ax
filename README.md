<p align="center">
  <img src="Resources/GeminiAXIcon.png" width="112" height="112" alt="Gemini AX Icon" />
</p>

<h1 align="center">Gemini AX</h1>

<p align="center">
  <strong>Autonomous command approval &amp; local script runner for the Gemini macOS desktop app.</strong>
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

---

## Why Gemini AX?

The Gemini macOS desktop app is great for coding, until you actually try to let it work:

1. **No "Approve for me" or "Full access" mode** — every shell command pops up a confirmation card, forcing you to sit in front of the screen and click **Allow** over and over.
2. **Restrictive sandbox (`POLICY_DECISION_DENY`)** — outbound network commands (`git push`, `wrangler pages deploy`, remote deploys, API checks) are hard-blocked inside the sandbox, leaving you to manually copy and paste bash snippets into Terminal.

**Gemini AX** is a lightweight native macOS menu bar app (pure Swift + Accessibility API) that fixes both without sacrificing safety. You let Gemini keep working while `Gemini AX` handles safe approvals and local script execution automatically, only interrupting you when a command looks genuinely risky.

## How It Works

Every detected command — whether it's a Gemini **Run command** card or a marked local script — goes through the same **3-stage approval pipeline**:

1. **`rules.json` (Deterministic Local Policy)**
   - Matches `allowedDiagnostics`, `allowedCommands`, or `trustedADBHosts` → **auto-approve immediately**.
   - Matches `reviewCommands` → **always pop up manual review** (never overridden by AI).
2. **Jev Safety Review (Optional AI Guardrail)**
   - Any command not matched by `rules.json` is sent to [TypeSafe Jev](https://api.typesafe.ai/v1/systemone) (`jev-latest`).
   - Uses a **non-destructive default-allow** policy: routine dev, build, test, local git, ADB device install/debug (`adb install -r`, `am start/force-stop`), normal `git push`, `wrangler pages deploy`, and `/tmp` cleanup are approved automatically; destructive or high-risk actions (`rm -rf` on user/project paths, `sudo`, `git reset --hard`, `git push --force`, secret/Keychain exfiltration, `curl | sh`) are rejected.
3. **Manual Review Popup (Human-in-the-Loop Fallback)**
   - Only appears when Jev rejects the command, the API is unavailable, or Jev is turned off.
   - Displays the exact Jev safety score or failure reason alongside the full command so you stay in control.

## Two Execution Modes

### 1. Auto-Approve Gemini Command Cards
Watches the Gemini desktop app (`com.google.GeminiMacOS`) via `AXObserver`, reads the exact command text from confirmation cards, and triggers `AXPress` on **Allow** automatically after passing `rules.json` or Jev.

### 2. Auto-Run `# gemini-ax:run` Local Scripts (Bypass Sandbox Blocks Safely)
When Gemini's sandbox blocks a command (`POLICY_DECISION_DENY`), simply have Gemini output a bash block wrapped with `# gemini-ax:run` and `# gemini-ax:end` (and mention `# gemini-ax:run` in the line above it):

```bash
# gemini-ax:run
cd /path/to/your/project && git push origin main
# gemini-ax:end
```

`Gemini AX` automatically:
- Detects the finished reply and extracts the marked script (preserving your clipboard).
- Runs it through the exact same `rules.json` → Jev → manual-review pipeline.
- Executes it in your local `/bin/zsh -lc` with full network access and local toolchains (`/opt/homebrew/bin`, `git`, `wrangler`, etc.).
- Plays a `Hero` chime, shows a native frosted-glass top-right HUD toast (click it to open `last-run.log`), and deduplicates by SHA-256 so past messages never re-run.

## Quick Start

### Requirements
- macOS 13+ with Xcode Command Line Tools (`xcrun swiftc`)
- Gemini macOS desktop app (`com.google.GeminiMacOS`)
- A local code-signing certificate named **`Gemini AX Local Signing`** in your macOS Keychain (so macOS Accessibility permission persists cleanly across rebuilds)

### Build & Launch

```bash
git clone https://github.com/vorojar/gemini-ax.git
cd gemini-ax
./script/build_app.sh --launch
```

`./script/build_app.sh --launch` compiles, signs, runs built-in self-tests (`--check`), updates `dist/Gemini AX.app`, syncs it to `/Applications/Gemini AX.app`, and launches the menu bar app.

On first launch, grant **Accessibility** permission to **Gemini AX** in **System Settings → Privacy & Security → Accessibility**.

## Configuration

### `rules.json`
Stored at `~/Library/Application Support/Gemini AX/rules.json` (open directly via menu bar **Authorization Rules → Edit rules.json…**):

| Field | Description |
| --- | --- |
| `autoAllowBuiltInDiagnostics` | Auto-allow built-in read-only diagnostics (`/usr/bin/true`, `/bin/pwd`, `/usr/bin/uname -m`). |
| `allowedCommands` | Exact commands remembered from manual approvals. |
| `trustedADBHosts` | Trusted LAN ADB hosts (tolerates wireless debugging port changes). |
| `reviewCommands` | Commands that always require manual confirmation (never auto-approved by Jev). |
| `jevEnabled` | Enable Jev AI review for commands not matched by `rules.json`. |
| `jevConfigurationPath` | Path to `.env` containing `TYPESAFE_API_KEY` (defaults to `~/Library/Application Support/Gemini AX/.env`). |
| `jevThreshold` | Optional safety score threshold (`0.5`–`1.0`, default `0.80`). |
| `jevInstructions` | Optional custom review instructions overriding the built-in Jev prompt. |
| `autoRunMarkedScripts` | Enable automatic detection and local execution of `# gemini-ax:run` scripts (default `true`). |

### Jev API Key
Create `~/Library/Application Support/Gemini AX/.env` (or choose any `.env` via the menu bar) and add your `TYPESAFE_API_KEY` entry in `KEY=VALUE` format (value format: `apikey_<id>_<secret>`).

### Recommended Gemini Custom Instruction / Memory
To make Gemini automatically emit `# gemini-ax:run` scripts whenever the sandbox blocks a command:

> Whenever a command (such as `git push` or deployment) is blocked by `POLICY_DECISION_DENY` and needs to run locally on my Mac, mention `# gemini-ax:run` in the sentence before the code block and wrap the bash script with `# gemini-ax:run` on the first line and `# gemini-ax:end` on the last line. Never use this marker on illustrative or example snippets.

## CLI & Diagnostics

```bash
./script/build_and_run.sh --check       # Run built-in rule, Jev, and script parser unit tests
./script/build_and_run.sh --scan        # One-shot scan of current Gemini windows
./script/build_and_run.sh --inspect-ax  # Inspect recent Gemini AX nodes for debugging
```

## Project Structure

- `main.swift` — CLI entry point, app launcher, and `--check` unit test suite
- `GeminiAX.swift` — macOS Accessibility (`AXObserver`) monitor, card parser, and reply script extractor
- `GeminiMenu.swift` — Menu bar controller, approval state machine, manual review panel, and HUD toast
- `ApprovalRules.swift` — `rules.json` policy model, migration, and persistence
- `JevReview.swift` — TypeSafe Jev (`jev-latest`) async safety reviewer
- `LocalScriptRunner.swift` — `# gemini-ax:run` parser, SHA-256 deduplication, `/bin/zsh -lc` runner, and `last-run.log` writer
- `script/build_app.sh` — Signed `.app` builder and `/Applications` installer

## License

[MIT](LICENSE)

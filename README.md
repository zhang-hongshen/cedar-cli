# Cedar CLI

Run `cedar` in your terminal to explore a codebase, edit files, and run commands with a local model.

Cedar CLI shares downloaded models and skills with the [Cedar Mac app](https://github.com/zhang-hongshen/Cedar). Conversations and MCP settings stay separate.

## Requirements

- macOS 15 or later on Apple silicon (`arm64`)

## Installation

1. **Install or update via curl**

   ```bash
   curl -fsSL https://raw.githubusercontent.com/zhang-hongshen/cedar-cli/main/install.sh | sh
   ```

2. **Download from GitHub Releases**

   Download and extract `cedar_<version>_macos_arm64.tar.gz` from [GitHub Releases](https://github.com/zhang-hongshen/cedar-cli/releases). From the extracted folder, copy the executable and its resource bundles together. Link only `cedar` into a directory on your `PATH`.

   ```bash
   mkdir -p ~/.local/lib/cedar ~/.local/bin
   cp -R cedar *.bundle ~/.local/lib/cedar/
   ln -s ~/.local/lib/cedar/cedar ~/.local/bin/cedar
   ```

The installer accepts `CEDAR_CLI_VERSION` for a release tag, `CEDAR_CLI_INSTALL_DIR` for the executable and bundles, and `CEDAR_CLI_BIN_DIR` for the `cedar` link.

## Usage

Run `cedar` in your project folder to start a conversation.

```bash
cd /path/to/your-project
cedar
```

If you need a model, search for one and download it from the Cedar prompt.

```text
/model search qwen
/model pull mlx-community/Qwen3-8B-4bit
```

Use `--cd` to work in another folder. You can include a request when you start Cedar.

```bash
cedar --cd /path/to/project
cedar --cd /path/to/project "Explain how the app starts"
```

---

## CLI options

| Option | Description |
| --- | --- |
| `-C, --cd <DIR>` | Tell the agent to use the specified directory as its working root |
| `--version`, `-h, --help` | Print version or help |

---

## Interactive workflow

- **Steer a reply in progress** — Press `Enter` to add context or correct the direction while the assistant works. It keeps the output so far and lets a running tool finish before using your update.
- **Interactive approvals & prompts**: review tool calls (`y` allow once, `a` always allow, `n` deny) and answer structured `request_user_input` prompts directly in the terminal.
- **Skills (`$<skill>`)**: invoke a skill inline in any prompt with `$<skill-name>` (for example `$review check the diff`). Run `/skills` to see discovered skills.
- **Voice input (`Fn`, switch mode with `/voice`)**: dictate directly into the composer using local on-device speech recognition with a live waveform inside the input box—in `hold` mode (default), hold `Fn` to record and release to transcribe; in `toggle` mode, press `Fn` once to start and press `Fn` again to stop (press `Esc` to cancel). Run `/voice` (`/voice hold`, `/voice toggle`) to switch modes.
- **Clipboard paste (`Ctrl+V`)**: paste screenshots, images, videos, audio, or PDFs directly from the macOS clipboard into the composer—they appear as inline tokens such as `[IMAGE #1]` or `[PDF #1]` and are attached when you send the message.
- **Shell escape (`!<command>`)**: prefix any line with `!` (for example `!git status`) to run a local shell command immediately in the working directory.
- **Multi-line input**: wrap blocks in `"""` on their own lines, or end a line with `\` to continue on the next line.
- **Quick permission cycling (`Shift+Tab`)**: press `Shift+Tab` in the composer at any time to cycle through permission levels without losing your current input.
- **Session controls** — Press `Ctrl+C` to stop a reply. To exit, press `Ctrl+D` at an empty prompt or enter `/exit`.

---

## Permission levels

Use `/permission` (or press `Shift+Tab` in the composer) to change the permission level for the current session. CLI permission changes never overwrite Cedar desktop settings.

| Level | Description |
| --- | --- |
| `ask` | Prompt for approval before edits or commands |
| `auto` *(default)* | Edit inside the workspace automatically; ask for sensitive actions |
| `full-access` | Run tools without asking for approval |

---

## Status line (`/statusline`)

Run `/statusline` to customize the right-aligned footer status line below the prompt: use `↑`/`↓` to navigate, `Space` to toggle items, `←`/`→` to reorder, `r` to reset defaults, and `Enter` to save. Items whose data is unavailable (such as `git-branch` outside a Git repository) are omitted automatically.

Available items:

- `current-dir` — working directory *(default)*
- `permission` — current permission level *(default)*
- `model` — active local model *(default)*
- `context-used` — used context window percentage *(default)*
- `git-branch` — current Git branch
- `context-remaining` — remaining context window percentage
- `context-window` — model context window size
- `conversation-name` — current conversation title or short ID

You can also pass items directly (`/statusline current-dir permission model context-used`) or reset with `/statusline reset`.

---

## Slash commands

| Command | Description |
| --- | --- |
| `/resume [id]` | Resume a saved conversation in the current project |
| `/delete` | Delete the current conversation and start a fresh one |
| `/rewind [turn]` | Interactively choose a conversation turn to rewind to (or pass a turn number) |
| `/new` | Clear the terminal and start a fresh conversation |
| `/compact` | Compact conversation context |
| `/model [query]` | Switch installed local model, or run `/model search <q>`, `/model pull <id>`, `/model remove [query]` (`/model rm`) |
| `/dir [path\|rm]` | Browse, search, add, or remove (`/dir rm`) extra writable working directories (alias `/add-dir`) |
| `/permission [level]` | Choose or set permission level (`ask`, `auto`, `full-access`) |
| `/statusline` | Configure footer status line items and order |
| `/voice [hold\|toggle]` | Switch `Fn` voice input between hold-to-talk and press-to-toggle |
| `/skills` | List discovered skills (invoke inline with `$<skill-name>`) |
| `/mcp [refresh [id]]` | List servers and show the active configuration path (`~/.cedar/mcp.json` on `main`). Use `/mcp refresh` to sync tools. |
| `/tasks` | Show tasks/tickets in the current project |
| `/diff` | Show `git status -s` and `git diff --stat` in the working directory |
| `/help`, `/?`, `?` | Show commands and keyboard shortcuts |
| `/exit`, `/quit`, `/q` | Exit the session |

---

## License

See [LICENSE](LICENSE).

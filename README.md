# Claude Assistant for Godot 4

Build scenes, scripts and whole games in the Godot editor by asking Claude.

The plugin gives Claude a set of editor tools: it can create scenes, add and configure nodes, write and check GDScript, connect signals, set up input actions, run the game, read its log and look at the viewport. You can use those tools in two ways:

| | **Claude dock** (in the editor) | **Claude Code** (MCP) |
|---|---|---|
| Where you type | A "Claude" panel inside Godot | Claude Code in your terminal, IDE or desktop app |
| What it needs | A Claude API key (billed per token) | Your Claude Code login |
| Best for | Quick work without leaving the editor | Bigger jobs: Claude Code can also read and edit any file, run commands and use git |

Both work at the same time, and they use the same tools.

Requires **Godot 4.7** or later. It is tested on 4.7.2 and uses the 4.5+ `Logger` API and the 4.7 `EditorDock` API.

## Install

1. Copy `addons/claude_assistant/` into your project's `addons/` folder.
2. In Godot, open **Project → Project Settings → Plugins** and enable **Claude Assistant**.

A **Claude** dock appears on the right. The Output panel prints the MCP address.

This folder is also a small Godot project with the plugin already enabled, so you can open it in Godot to try the plugin.

## Option A: chat in the Claude dock

1. Get an API key from the [Claude Console](https://platform.claude.com/), under API Keys.
2. In Godot, open **Editor → Editor Settings → Claude Assistant** and paste it into **Api Key**. Alternatively, set the `ANTHROPIC_API_KEY` environment variable before starting Godot.
3. Type what you want in the dock and press **Ctrl+Enter**. For example:
   > Make a 2D platformer: a player that runs and jumps with placeholder graphics, a few platforms, and set it as the main scene.

Each step appears in the dock as it happens. **Stop** halts the run, and **New chat** clears the conversation.

Editor Settings → Claude Assistant:

| Setting | Default | |
|---|---|---|
| Api Key | (empty) | Stored in your editor settings, not in the project |
| Model | `claude-opus-5-5` | Any Claude model ID |
| Effort | `high` | `low`, `medium`, `high`, `xhigh` or `max`: more effort means more careful work and more tokens |
| Max Tool Steps | 60 | How many rounds of tool calls one message may use before Claude pauses |
| Mcp Server Enabled / Port | on / 6550 | See Option B |
| Allow Code Execution | on | Enables the `execute_editor_script` tool, for both the dock and Claude Code |

Requests use prompt caching, so repeated tool definitions and conversation history cost less. They also enable server-side fallback, so if the model declines a request, another model can finish it.

## Option B: use Claude Code

With the plugin enabled, the editor runs an MCP server at `http://127.0.0.1:6550/mcp`. It only accepts connections from this computer. Connect Claude Code to it:

```powershell
claude mcp add --transport http godot http://127.0.0.1:6550/mcp
```

You can also copy the `.mcp.json` file from this folder into your project root. Claude Code then offers the server automatically when you run `claude` in that folder.

Keep the Godot editor open with your project loaded. Then start `claude` in the project folder and ask for what you want. Claude Code combines its own file and shell tools with the editor tools. The dock shows a line each time Claude Code uses one.

## The tools

| Tool | What it does |
|---|---|
| `get_project_info` | Project name, Godot version, main scene, open scenes, autoloads, input actions, script classes |
| `list_files`, `read_file` | Browse and read project files |
| `write_file`, `edit_file` | Create, overwrite or edit project files. GDScript files are re-checked, and parse errors are returned |
| `check_script` | Check a GDScript file for parse errors |
| `get_scene_tree` | The node tree of the scene open in the editor |
| `create_scene`, `open_scene`, `save_scene` | Scene files |
| `add_node`, `instantiate_scene`, `remove_node`, `move_node` | Edit the node tree (undoable) |
| `set_node_properties`, `get_node_properties` | Read and write node properties, including script `@export` variables (undoable) |
| `attach_script`, `connect_signal` | Scripts and signal connections (undoable) |
| `get_class_info` | Look up a Godot class's properties, methods and signals in your engine version |
| `set_project_setting`, `add_input_action` | Project settings and the Input Map |
| `run_project`, `stop_project`, `read_game_log` | Run the game and read its output and errors |
| `get_editor_log` | Recent editor output and errors |
| `capture_viewport` | Screenshot of the 2D/3D viewport or the editor, so Claude can see the result |
| `execute_editor_script` | Run GDScript in the editor for anything else (can be turned off) |

Property values are converted to the property's type. You can write vectors as `[x, y]`, colors as `"#ff0000"`, enums by name, and resources inline, for example `{"type": "RectangleShape2D", "size": [32, 32]}`.

Any editor errors or warnings produced while a tool runs are added to its result, so Claude can see and fix its own mistakes.

## Good to know

- **Undo:** Node and property changes go through the editor's undo history, so **Ctrl+Z** reverts them. File writes go straight to disk and can't be undone with Ctrl+Z, so use version control.
- **Saving:** Scene changes stay in memory until saved. Claude is told to save, and you can also save yourself.
- **Scripts open in the script editor:** If Claude rewrites a script you have open, Godot asks whether to reload it from disk. Choose **Reload**. Saving your stale copy would overwrite Claude's change.
- **Input Map:** Actions added by Claude work in the game right away. The Input Map tab in Project Settings shows them after you restart the editor.
- **Game log:** `read_game_log` reads `user://logs/godot.log`. This needs file logging, which is on by default on desktop.
- **Security:** The MCP server listens only on 127.0.0.1 and rejects requests from web pages (non-local `Origin`). Any program running on your computer could still call it. If that matters to you, turn off **Allow Code Execution**, or turn off the server when you aren't using it.

## Files

```
addons/claude_assistant/
  plugin.cfg, plugin.gd   EditorPlugin: settings, dock, MCP server lifecycle
  tools.gd                The editor toolset (shared by both front ends)
  chat_panel.gd           The Claude dock: Messages API client and tool-use loop
  mcp_server.gd           MCP server (Streamable HTTP, JSON responses) over TCPServer
  prompts.gd              Guidance given to Claude in both modes
  log_capture.gd          Logger that captures editor output and errors
  json_util.gd            JSON writer that keeps integers as integers
```

For testing against a proxy or a mock server, the dock honours `ANTHROPIC_BASE_URL`.

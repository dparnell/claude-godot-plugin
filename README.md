# Claude Assistant for Godot 4

Build scenes, scripts and whole games in the Godot editor by asking Claude.

The plugin gives Claude a set of editor tools: it can create scenes, add and configure nodes, write and check GDScript, connect signals, set up input actions, run the game, read its log and look at the viewport.

It runs **Claude Code with your Claude login** (Pro or Max subscription). There is no API key and no per-token API billing; usage counts against your subscription's limits. You can use it in two ways:

| | **Claude dock** (in the editor) | **Claude Code** (your own terminal) |
|---|---|---|
| Where you type | A "Claude" panel inside Godot | Claude Code in your terminal, IDE or desktop app |
| How it connects | The dock runs Claude Code over the [Agent Client Protocol](https://agentclientprotocol.com) (ACP) | Claude Code connects to the plugin's MCP server |
| Tools | Claude Code's own tools plus the Godot editor tools | The same |

Both can run at the same time.

## Requirements

- **Godot 4.7** or later. The plugin is tested on 4.7.2 and uses the 4.5+ `Logger` API and the 4.7 `EditorDock` API.
- **Claude Code**, logged in with your Claude account (run `claude` once and log in).
- For the dock: **Node.js 22** or later, so `npx` can run the ACP adapter [`@agentclientprotocol/claude-agent-acp`](https://github.com/agentclientprotocol/claude-agent-acp). The first message downloads the adapter, which takes a little while; after that it starts quickly.

## Install

1. Copy `addons/claude_assistant/` into your project's `addons/` folder.
2. In Godot, open **Project → Project Settings → Plugins** and enable **Claude Assistant**.

A **Claude** dock appears on the right. The Output panel prints the MCP address.

This folder is also a small Godot project with the plugin already enabled, so you can open it in Godot to try the plugin.

## Option A: chat in the Claude dock

Type what you want in the dock and press **Ctrl+Enter**. For example:

> Make a 2D platformer: a player that runs and jumps with placeholder graphics, a few platforms, and set it as the main scene.

The first message starts Claude Code in the background, in the project folder. Claude's replies stream into the dock, with a line for each tool it uses.

- **What you see:** A spinner and a moving bar at the top show when Claude is working. Each tool call gets a row with its status (running, done or failed). Claude's task plan appears as a checklist. Code blocks are syntax-highlighted, GDScript in your editor theme's colors, and have a **Copy** button.
- **Images:** When Claude produces an image, the dock shows it in the conversation. This includes viewport screenshots, image files Claude writes, and images that appear in the project while it works, for example from a script it runs. Click an image from the project to select it in the FileSystem dock. At most 12 images are shown per message.
- **Sending images:** Paste an image into the message box with **Ctrl+V** (Cmd+V on macOS), or drag image files onto it from the FileSystem dock or your file manager. Thumbnails appear above the box; click **×** on one to remove it. Large images are scaled down before sending. Godot itself copies files dragged in from outside the editor into the folder selected in the FileSystem dock.

- **Permissions:** When Claude wants to do something that needs approval (such as running a command), the dock shows **Allow/Reject** buttons. The mode menu at the bottom changes how much Claude may do without asking, for example *Accept edits*, or *Plan*, where Claude plans without changing anything. The dock remembers the mode you choose for each project and switches new chats to it.
- **Login:** If Claude Code isn't logged in, or its login has expired, the dock shows a login panel. Log in, then click **Retry**. See [Troubleshooting](#troubleshooting).
- **Files:** Claude is told to write project files with the editor's `write_file` and `edit_file` tools, not shell commands, so scripts are reloaded and re-checked right away. If a shell command does change files, the dock rescans the project afterwards so the FileSystem dock stays current. The dock refuses writes outside the project folder.
- **History:** The conversation is kept when you close the editor. When you reopen the project, the dock shows it again. Your next message reopens the same Claude Code session, so Claude remembers it too. The history is saved in the project's `.godot/editor/claude_chat.json`, which isn't committed to version control. Images in it are saved at a reduced size. To delete it, click the bin button at the top of the dock and confirm. This clears the dock and the saved file, and your next message starts a new Claude Code session. Claude Code's own record of the session, in your user folder, isn't deleted.
- **Stop** cancels the current turn. **New chat** (+) starts a fresh conversation and forgets the saved one.

Editor Settings → Claude Assistant:

| Setting | Default | |
|---|---|---|
| Agent Command | `npx -y @agentclientprotocol/claude-agent-acp` | The ACP agent to run. Use a full path if Godot can't find `npx` (for example when Node comes from a version manager), or point it at a standalone adapter build. |
| Mcp Server Enabled / Port | on / 6550 | The editor tools server, used by the dock and by Claude Code |
| Allow Code Execution | on | Enables the `execute_editor_script` tool |

## Option B: use Claude Code in your own terminal

With the plugin enabled, the editor runs an MCP server at `http://127.0.0.1:6550/mcp`. It only accepts connections from this computer. Connect Claude Code to it:

```powershell
claude mcp add --transport http godot http://127.0.0.1:6550/mcp
```

You can also copy the `.mcp.json` file from this folder into your project root. Claude Code then offers the server automatically when you run `claude` in that folder.

Keep the Godot editor open with your project loaded. Then start `claude` in the project folder and ask for what you want.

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

## Troubleshooting

### "Failed to authenticate" or "OAuth session expired"

The dock uses the login Claude Code saved on your computer. When that login expires, Claude replies with an error such as:

> Failed to authenticate: OAuth session expired and could not be refreshed

and the dock opens its login panel. To fix it:

1. Log in again. Either click **Claude Subscription** in the login panel, or run this in a terminal:

   ```powershell
   claude
   ```

   Then type `/login` inside Claude Code, finish signing in in the browser, and exit.

   On Windows the **Claude Subscription** button opens a login window. On macOS and Linux it copies the login command to the clipboard for you to paste into a terminal.
2. Click **Retry** in the dock. Retry restarts Claude Code, so it picks up the new login, and sends your last message again.

There's no need to restart Godot. If the error keeps coming back, check that `claude` works on its own in a terminal; the dock can only use a login that works there.

### The dock can't start Claude Code

The dock shows the agent's own error output under the message. Common causes:

- **`npx` not found:** Godot doesn't see your Node.js install, which often happens when Node comes from a version manager. Set **Agent Command** in Editor Settings → Claude Assistant to use the full path to `npx`.
- **Node.js too old:** The adapter needs Node.js 22 or later. Check with `node --version`.
- **The first start is slow:** `npx` downloads the adapter the first time it runs. Wait for it to finish; later starts are quick.

### Claude doesn't have the Godot tools

The **MCP** indicator at the bottom of the dock should be green; hover over it to see the server address. If it's amber, the server isn't running. If its tooltip says the port is unavailable, another program is using port 6550. Change **Mcp Server Port** in Editor Settings → Claude Assistant, then click **New chat**.

## Files

```
addons/claude_assistant/
  plugin.cfg, plugin.gd   EditorPlugin: settings, dock, MCP server lifecycle
  tools.gd                The editor toolset (shared by both front ends)
  chat_panel.gd           The Claude dock (ACP client UI: chat, permissions, modes, login)
  chat_view.gd            The chat transcript: message cards, tool rows, plan, markdown
  gdscript_highlighter.gd GDScript syntax highlighting using the editor theme's colors
  acp_client.gd           Runs the ACP agent process and speaks JSON-RPC over its stdio
  mcp_server.gd           MCP server (Streamable HTTP, JSON responses) over TCPServer
  prompts.gd              Guidance given to Claude in both modes
  log_capture.gd          Logger that captures editor output and errors
  json_util.gd            JSON writer that keeps integers as integers
```

@tool
extends VBoxContainer
## The Claude dock: an Agent Client Protocol (ACP) client. It runs Claude Code
## (through the claude-agent-acp adapter) as a child process, so it uses your
## Claude Code login instead of API billing. Claude gets the editor tools
## through the plugin's MCP server, which is passed to the session.

const AcpClient := preload("acp_client.gd")
const JsonUtil := preload("json_util.gd")

const S_AGENT_COMMAND := "claude_assistant/agent_command"
const DEFAULT_AGENT_COMMAND := "npx -y @agentclientprotocol/claude-agent-acp"
const PROTOCOL_VERSION := 1
const AUTH_REQUIRED := -32000
## Text Claude Code produces when its saved login is missing or no longer works.
const AUTH_FAILURE_PATTERN := "(?i)(failed to authenticate|oauth (session|token)[^\\n]*(expired|invalid|revoked)|please run /login|not logged in|authentication_error|invalid api key|401 unauthorized)"

var tools  # tools.gd
var plugin: EditorPlugin
var mcp_url := ""  # set by the plugin while its MCP server is listening

var _acp: AcpClient
var _initialized := false
var _initializing := false
var _agent_caps: Dictionary = {}
var _auth_methods: Array = []
var _session_id := ""
var _creating_session := false
var _queued_prompt := ""
var _last_prompt := ""
var _auth_failed := ""  # the login error seen during the current turn, if any
var _auth_re := RegEx.create_from_string(AUTH_FAILURE_PATTERN)
var _busy := false
var _modes: Array = []
var _permission_id: Variant = null
var _live_text := ""
var _live_message_id: Variant = null
var _tool_calls := {}  # toolCallId -> {title, status, reported}
var _stderr_tail: PackedStringArray = []

var _scroll: ScrollContainer
var _history: RichTextLabel
var _live: RichTextLabel
var _status: Label
var _mode_btn: OptionButton
var _perm_panel: PanelContainer
var _perm_label: RichTextLabel
var _perm_buttons: HFlowContainer
var _auth_panel: PanelContainer
var _auth_label: RichTextLabel
var _auth_buttons: HFlowContainer
var _input: TextEdit
var _send_btn: Button
var _stop_btn: Button
var _mcp_label: Label


func setup(p_plugin: EditorPlugin, p_tools) -> void:
	plugin = p_plugin
	tools = p_tools


func _ready() -> void:
	name = "Claude"
	custom_minimum_size = Vector2(260, 200)
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_acp = AcpClient.new()
	_acp.notified.connect(_on_notification)
	_acp.requested.connect(_on_agent_request)
	_acp.exited.connect(_on_agent_exited)
	_acp.stderr_line.connect(_on_stderr)
	_build_ui()
	_welcome()


func poll() -> void:
	if _acp:
		_acp.poll()


func shutdown() -> void:
	if _acp:
		_acp.stop()


func set_mcp_status(text: String, url: String) -> void:
	mcp_url = url
	if _mcp_label:
		_mcp_label.text = text
		_mcp_label.tooltip_text = text


# --------------------------------------------------------------------------
# UI
# --------------------------------------------------------------------------

func _build_ui() -> void:
	var bar := HBoxContainer.new()
	add_child(bar)
	_status = Label.new()
	_status.text = "Ready"
	_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status.clip_text = true
	bar.add_child(_status)
	_mode_btn = OptionButton.new()
	_mode_btn.visible = false
	_mode_btn.tooltip_text = "Permission mode: how much Claude may do without asking"
	_mode_btn.item_selected.connect(_on_mode_selected)
	bar.add_child(_mode_btn)
	var new_btn := Button.new()
	new_btn.text = "New chat"
	new_btn.tooltip_text = "Start a new conversation"
	new_btn.pressed.connect(_new_chat)
	bar.add_child(new_btn)

	_scroll = ScrollContainer.new()
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	add_child(_scroll)
	var col := VBoxContainer.new()
	col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_scroll.add_child(col)
	_history = _make_rtl()
	col.add_child(_history)
	_live = _make_rtl()
	col.add_child(_live)

	_perm_panel = PanelContainer.new()
	_perm_panel.visible = false
	add_child(_perm_panel)
	var pv := VBoxContainer.new()
	_perm_panel.add_child(pv)
	_perm_label = _make_rtl()
	pv.add_child(_perm_label)
	_perm_buttons = HFlowContainer.new()
	pv.add_child(_perm_buttons)

	_auth_panel = PanelContainer.new()
	_auth_panel.visible = false
	add_child(_auth_panel)
	var av := VBoxContainer.new()
	_auth_panel.add_child(av)
	_auth_label = _make_rtl()
	av.add_child(_auth_label)
	_auth_buttons = HFlowContainer.new()
	av.add_child(_auth_buttons)

	_input = TextEdit.new()
	_input.placeholder_text = "Ask Claude to build something…  (Ctrl+Enter to send)"
	_input.custom_minimum_size = Vector2(0, 90)
	_input.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_input.gui_input.connect(_on_input_gui)
	add_child(_input)

	var row := HBoxContainer.new()
	add_child(row)
	_mcp_label = Label.new()
	_mcp_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_mcp_label.add_theme_font_size_override("font_size", 11)
	_mcp_label.modulate = Color(1, 1, 1, 0.6)
	_mcp_label.clip_text = true
	row.add_child(_mcp_label)
	_stop_btn = Button.new()
	_stop_btn.text = "Stop"
	_stop_btn.disabled = true
	_stop_btn.pressed.connect(_on_stop)
	row.add_child(_stop_btn)
	_send_btn = Button.new()
	_send_btn.text = "Send"
	_send_btn.pressed.connect(_on_send)
	row.add_child(_send_btn)


func _make_rtl() -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = true
	r.selection_enabled = true
	r.context_menu_enabled = true
	r.fit_content = true
	r.focus_mode = Control.FOCUS_CLICK
	r.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return r


func _welcome() -> void:
	_history.clear()
	_live.clear()
	_history.append_text("[b]Claude for Godot[/b]\n")
	_history.append_text("[color=#aaaaaa]Describe what to build, e.g. [i]\"Make a 2D platformer player with a jump, and a level to test it in.\"[/i]\nThis runs Claude Code with your Claude login. Claude edits the open scene (Ctrl+Z undoes scene edits) and writes files in this project.[/color]\n\n")


func _say(bbcode: String) -> void:
	_history.append_text(bbcode)
	_scroll_to_end()


func _scroll_to_end() -> void:
	if not is_inside_tree():
		return
	await get_tree().process_frame
	if is_instance_valid(_scroll):
		_scroll.scroll_vertical = int(_scroll.get_v_scroll_bar().max_value)


func _set_status(t: String) -> void:
	_status.text = t
	_status.tooltip_text = t


func _set_busy(b: bool) -> void:
	_busy = b
	_send_btn.disabled = b
	_stop_btn.disabled = not b


func _esc(s: String) -> String:
	return s.replace("[", "[lb]")


func _markdown(text: String) -> String:
	var out := ""
	var parts := text.split("```")
	var bold := RegEx.create_from_string("\\*\\*(.+?)\\*\\*")
	var code := RegEx.create_from_string("`([^`\\n]+)`")
	for i in parts.size():
		var part := parts[i]
		if i % 2 == 1:
			var nl := part.find("\n")
			var body := part.substr(nl + 1) if nl >= 0 else part
			out += "[bgcolor=#00000040][code]%s[/code][/bgcolor]\n" % _esc(body.strip_edges(false, true))
		else:
			var t := _esc(part)
			t = bold.sub(t, "[b]$1[/b]", true)
			t = code.sub(t, "[code]$1[/code]", true)
			out += t
	return out


func _on_input_gui(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and event.keycode in [KEY_ENTER, KEY_KP_ENTER] \
			and (event.ctrl_pressed or event.meta_pressed):
		_input.accept_event()
		_on_send()


# --------------------------------------------------------------------------
# Conversation
# --------------------------------------------------------------------------

func _on_send() -> void:
	var text := _input.text.strip_edges()
	if text.is_empty() or _busy:
		return
	_input.text = ""
	_say("[color=#7fb2ff][b]You[/b][/color]\n%s\n\n" % _esc(text))
	_last_prompt = text
	_set_busy(true)
	if _session_id.is_empty():
		_queued_prompt = text
		_ensure_session()
	else:
		_prompt(text)


func _new_chat() -> void:
	if _busy:
		_on_stop()
	_session_id = ""
	_queued_prompt = ""
	_tool_calls.clear()
	_set_busy(false)
	_hide_permission()
	_auth_panel.visible = false
	_mode_btn.visible = false
	_welcome()
	_set_status("Ready")


func _on_stop() -> void:
	if _permission_id != null:
		_acp.respond(_permission_id, {"outcome": {"outcome": "cancelled"}})
		_hide_permission()
	if not _session_id.is_empty() and _busy:
		_acp.notify("session/cancel", {"sessionId": _session_id})
		_set_status("Stopping…")
	else:
		_queued_prompt = ""
		_set_busy(false)
		_set_status("Ready")


func _agent_command() -> String:
	var es := EditorInterface.get_editor_settings()
	var cmd := str(es.get_setting(S_AGENT_COMMAND)).strip_edges() if es.has_setting(S_AGENT_COMMAND) else ""
	return cmd if not cmd.is_empty() else DEFAULT_AGENT_COMMAND


func _ensure_session() -> void:
	if not _acp.is_running():
		_initialized = false
		_initializing = false
		_stderr_tail.clear()
		var cmd := _agent_command()
		_set_status("Starting Claude Code…")
		if _acp.start(cmd) != OK:
			_fail("Could not start the agent: [code]%s[/code]. Check Editor Settings → Claude Assistant → Agent Command." % _esc(cmd))
			return
	if not _initialized:
		if _initializing:
			return
		_initializing = true
		_acp.request("initialize", {
			"protocolVersion": PROTOCOL_VERSION,
			"clientCapabilities": {
				"fs": {"readTextFile": true, "writeTextFile": true},
				"terminal": false,
				"auth": {"terminal": true},
			},
			"clientInfo": {"name": "godot-claude-assistant", "title": "Godot Claude Assistant", "version": "2.0.0"},
		}, _on_initialized)
		return
	_new_session()


func _on_initialized(result: Variant, error: Variant) -> void:
	_initializing = false
	if error != null:
		_fail("The agent didn't start: %s" % _err_text(error))
		return
	_initialized = true
	_agent_caps = result.get("agentCapabilities", {}) if result is Dictionary else {}
	_auth_methods = result.get("authMethods", []) if result is Dictionary else []
	_new_session()


func _new_session() -> void:
	if _creating_session:
		return
	_creating_session = true
	_set_status("Opening a session…")
	var servers: Array = []
	var mcp_caps: Dictionary = _agent_caps.get("mcpCapabilities", {})
	if not mcp_url.is_empty():
		if mcp_caps.get("http", false):
			servers.append({"type": "http", "name": "godot", "url": mcp_url, "headers": []})
		else:
			_say("[color=#e0a040]This agent can't take the editor's MCP server over HTTP, so Claude won't have the Godot tools unless the project's .mcp.json lists it.[/color]\n\n")
	else:
		_say("[color=#e0a040]The plugin's MCP server is off (Editor Settings → Claude Assistant), so Claude won't have the Godot editor tools.[/color]\n\n")
	_acp.request("session/new", {"cwd": _project_dir(), "mcpServers": servers}, _on_session_created)


func _on_session_created(result: Variant, error: Variant) -> void:
	_creating_session = false
	if error != null:
		if int(error.get("code", 0)) == AUTH_REQUIRED:
			_show_auth()
			return
		_fail("Could not open a session: %s" % _err_text(error))
		return
	_auth_panel.visible = false
	_session_id = str(result.get("sessionId", ""))
	_update_modes(result.get("modes"))
	_set_status("Ready")
	if not _queued_prompt.is_empty():
		var text := _queued_prompt
		_queued_prompt = ""
		_prompt(text)
	else:
		_set_busy(false)


func _prompt(text: String) -> void:
	_auth_failed = ""
	_set_busy(true)
	_set_status("Claude is working…")
	_acp.request("session/prompt", {"sessionId": _session_id, "prompt": [{"type": "text", "text": text}]}, _on_prompt_done)


func _on_prompt_done(result: Variant, error: Variant) -> void:
	_flush_live()
	_hide_permission()
	_set_busy(false)
	if error != null:
		var msg := str(error.get("message", "")) if error is Dictionary else str(error)
		if _auth_re.search(msg):
			_show_auth(msg)
			return
		_fail("Claude stopped with an error: %s" % _err_text(error))
		return
	if not _auth_failed.is_empty():
		_show_auth(_auth_failed)
		return
	var reason := str(result.get("stopReason", "end_turn")) if result is Dictionary else "end_turn"
	match reason:
		"cancelled":
			_say("[color=#aaaaaa](Stopped.)[/color]\n\n")
		"refusal":
			_say("[color=#e06060]Claude declined this request.[/color]\n\n")
		"max_tokens", "max_turn_requests":
			_say("[color=#e0a040](Claude hit a limit. Say \"continue\" to keep going.)[/color]\n\n")
	_set_status("Ready")


func _fail(bbcode: String) -> void:
	_flush_live()
	_say("[color=#e06060]%s[/color]\n" % bbcode)
	if not _stderr_tail.is_empty():
		_say("[color=#888888][font_size=11]Agent output:\n%s[/font_size][/color]\n" % _esc("\n".join(_stderr_tail.slice(-12))))
	_say("\n")
	_queued_prompt = ""
	_set_busy(false)
	_set_status("Error")


func _err_text(error: Variant) -> String:
	if error is Dictionary:
		var msg := str(error.get("message", "unknown error"))
		if error.get("data") != null:
			msg += " (%s)" % JsonUtil.stringify(error.data).left(300)
		return _esc(msg)
	return _esc(str(error))


func _project_dir() -> String:
	var dir := ProjectSettings.globalize_path("res://").trim_suffix("/")
	return dir.replace("/", "\\") if OS.get_name() == "Windows" else dir


func _on_agent_exited(reason: String) -> void:
	var was_active := _busy or _creating_session or _initializing
	_initialized = false
	_initializing = false
	_creating_session = false
	_session_id = ""
	_mode_btn.visible = false
	_hide_permission()
	if was_active:
		_fail(_esc(reason))
	else:
		_set_status("Agent stopped; it restarts with your next message")


func _on_stderr(line: String) -> void:
	if _busy:
		_check_auth(line)
	_stderr_tail.append(line)
	if _stderr_tail.size() > 50:
		_stderr_tail = _stderr_tail.slice(-50)


# --------------------------------------------------------------------------
# Session updates
# --------------------------------------------------------------------------

func _on_notification(method: String, params: Dictionary) -> void:
	if method != "session/update" or str(params.get("sessionId", "")) != _session_id:
		return
	var u: Dictionary = params.get("update", {})
	match str(u.get("sessionUpdate", "")):
		"agent_message_chunk":
			var mid = u.get("messageId")
			if mid != null and _live_message_id != null and mid != _live_message_id:
				_flush_live()
			_live_message_id = mid
			var c: Dictionary = u.get("content", {})
			if c.get("type") == "text":
				_live_text += str(c.get("text", ""))
				_check_auth(_live_text)
				_live.clear()
				_live.append_text("[color=#d08770][b]Claude[/b][/color]\n" + _markdown(_live_text))
				_scroll_to_end()
		"agent_thought_chunk":
			_set_status("Claude is thinking…")
		"tool_call":
			_flush_live()
			_update_tool(u)
		"tool_call_update":
			_update_tool(u)
		"plan":
			_flush_live()
			var lines: PackedStringArray = []
			for e in u.get("entries", []):
				var mark := "✓" if e.get("status") == "completed" else ("▸" if e.get("status") == "in_progress" else "○")
				lines.append("  %s %s" % [mark, _esc(str(e.get("content", "")))])
			_say("[color=#aaaaaa][font_size=12]Plan:\n%s[/font_size][/color]\n\n" % "\n".join(lines))
		"current_mode_update":
			_select_mode(str(u.get("currentModeId", "")))
		"usage_update":
			if u.get("used") != null and u.get("size") != null and float(u.size) > 0:
				_status.tooltip_text = "Context: %d%% used" % int(100.0 * float(u.used) / float(u.size))


func _flush_live() -> void:
	if not _live_text.strip_edges().is_empty():
		_history.append_text("[color=#d08770][b]Claude[/b][/color]\n" + _markdown(_live_text) + "\n\n")
	_live_text = ""
	_live_message_id = null
	_live.clear()


func _update_tool(u: Dictionary) -> void:
	var id := str(u.get("toolCallId", ""))
	var tc: Dictionary = _tool_calls.get(id, {"title": "tool", "status": "pending", "reported": false})
	if u.get("title") != null:
		tc.title = str(u.title)
	if u.get("status") != null:
		tc.status = str(u.status)
	_tool_calls[id] = tc
	match tc.status:
		"pending", "in_progress":
			_set_status("▸ " + tc.title)
		"completed", "failed":
			if tc.reported:
				return
			tc.reported = true
			var ok: bool = tc.status == "completed"
			var line := "[color=%s][font_size=12]%s %s[/font_size][/color]\n" % ["#88aa88" if ok else "#e06060", "✓" if ok else "✗", _esc(tc.title)]
			if not ok:
				var detail := _tool_text(u.get("content", []))
				_check_auth(detail)
				if not detail.is_empty():
					line += "[color=#aa7777][font_size=11]  %s[/font_size][/color]\n" % _esc(detail.left(300))
			_say(line)
			_set_status("Claude is working…")


func _tool_text(content: Variant) -> String:
	if not content is Array:
		return ""
	for item in content:
		if item is Dictionary and item.get("type") == "content" and item.get("content") is Dictionary:
			var c: Dictionary = item.content
			if c.get("type") == "text":
				return str(c.get("text", "")).split("\n")[0]
	return ""


# --------------------------------------------------------------------------
# Modes
# --------------------------------------------------------------------------

func _update_modes(modes: Variant) -> void:
	_mode_btn.clear()
	_modes = []
	if not modes is Dictionary:
		_mode_btn.visible = false
		return
	_modes = modes.get("availableModes", [])
	for m in _modes:
		_mode_btn.add_item(str(m.get("name", m.get("id"))))
		_mode_btn.set_item_tooltip(_mode_btn.item_count - 1, str(m.get("description", "")))
	_mode_btn.visible = _modes.size() > 1
	_select_mode(str(modes.get("currentModeId", "")))


func _select_mode(mode_id: String) -> void:
	for i in _modes.size():
		if str(_modes[i].get("id")) == mode_id:
			_mode_btn.select(i)


func _on_mode_selected(index: int) -> void:
	if _session_id.is_empty() or index >= _modes.size():
		return
	var mode_id := str(_modes[index].get("id"))
	_acp.request("session/set_mode", {"sessionId": _session_id, "modeId": mode_id}, _on_mode_set)


func _on_mode_set(_result: Variant, error: Variant) -> void:
	if error != null:
		_say("[color=#e06060]Could not change mode: %s[/color]\n\n" % _err_text(error))


# --------------------------------------------------------------------------
# Requests from the agent
# --------------------------------------------------------------------------

func _on_agent_request(id: Variant, method: String, params: Dictionary) -> void:
	match method:
		"session/request_permission":
			_show_permission(id, params)
		"fs/read_text_file":
			_fs_read(id, params)
		"fs/write_text_file":
			_fs_write(id, params)
		_:
			_acp.respond_error(id, -32601, "Method not supported by this client: " + method)


func _show_permission(id: Variant, params: Dictionary) -> void:
	if _permission_id != null:
		_acp.respond(_permission_id, {"outcome": {"outcome": "cancelled"}})
	_flush_live()
	_permission_id = id
	var tc: Dictionary = params.get("toolCall", {})
	var known: Dictionary = _tool_calls.get(str(tc.get("toolCallId", "")), {})
	var title := str(tc.get("title")) if tc.get("title") != null else str(known.get("title", "Claude wants to use a tool"))
	var text := "[b]Allow?[/b] %s" % _esc(title)
	var raw = tc.get("rawInput")
	if raw is Dictionary and raw.has("command"):
		text += "\n[code]%s[/code]" % _esc(str(raw.command).left(400))
	var content = tc.get("content")
	if content is Array:
		for item in content:
			if item is Dictionary and item.get("type") == "diff":
				text += "\n[color=#aaaaaa]Edits %s[/color]" % _esc(str(item.get("path", "")))
	_perm_label.clear()
	_perm_label.append_text(text)
	for c in _perm_buttons.get_children():
		c.queue_free()
	for opt in params.get("options", []):
		var b := Button.new()
		b.text = str(opt.get("name", opt.get("optionId")))
		if str(opt.get("kind", "")).begins_with("reject"):
			b.modulate = Color(1, 0.75, 0.75)
		b.pressed.connect(_on_permission_chosen.bind(str(opt.get("optionId")), b.text, title))
		_perm_buttons.add_child(b)
	_perm_panel.visible = true
	_set_status("Waiting for your approval")


func _on_permission_chosen(option_id: String, label: String, title: String) -> void:
	if _permission_id == null:
		return
	_acp.respond(_permission_id, {"outcome": {"outcome": "selected", "optionId": option_id}})
	_say("[color=#aaaaaa][font_size=12]%s: %s[/font_size][/color]\n" % [_esc(label), _esc(title)])
	_hide_permission()
	_set_status("Claude is working…")


func _hide_permission() -> void:
	_permission_id = null
	if _perm_panel:
		_perm_panel.visible = false


## Absolute path -> res:// path, or "" when outside the project.
func _to_res(path: String) -> String:
	var abs_path := path.replace("\\", "/").simplify_path()
	var root := ProjectSettings.globalize_path("res://").replace("\\", "/").trim_suffix("/")
	var windows := OS.get_name() == "Windows"
	var a := abs_path.to_lower() if windows else abs_path
	var r := root.to_lower() if windows else root
	if a == r:
		return "res://"
	if a.begins_with(r + "/"):
		return "res://" + abs_path.substr(root.length() + 1)
	return ""


func _fs_read(id: Variant, params: Dictionary) -> void:
	var path := str(params.get("path", ""))
	var res := _to_res(path)
	var file := res if not res.is_empty() else path
	if not FileAccess.file_exists(file):
		_acp.respond_error(id, -32002, "File not found: " + path)
		return
	var text := FileAccess.get_file_as_string(file)
	if params.get("line") != null or params.get("limit") != null:
		var lines := text.split("\n")
		var start := maxi(0, (int(params.line) if params.get("line") != null else 1) - 1)
		var count := int(params.limit) if params.get("limit") != null else lines.size()
		text = "\n".join(lines.slice(start, start + count))
	_acp.respond(id, {"content": text})


func _fs_write(id: Variant, params: Dictionary) -> void:
	var path := str(params.get("path", ""))
	var res := _to_res(path)
	if res.is_empty() or res == "res://":
		_acp.respond_error(id, -32602, "Writes are limited to the Godot project folder: " + path)
		return
	# write_file also reloads scripts and refreshes the FileSystem dock.
	var result: Dictionary = tools.execute("write_file", {"path": res, "content": str(params.get("content", ""))})
	if result.is_error:
		_acp.respond_error(id, -32603, str(result.content[0].text))
	else:
		_acp.respond(id, {})


# --------------------------------------------------------------------------
# Login
# --------------------------------------------------------------------------

## Remember a login failure seen in the agent's output; the login panel opens when the turn ends.
func _check_auth(text: String) -> void:
	# Checked on every chunk, so the saved line grows as the message streams in.
	if not text.is_empty():
		var m := _auth_re.search(text)
		if m:
			var start := text.rfind("\n", m.get_start()) + 1
			var end := text.find("\n", m.get_end())
			_auth_failed = text.substr(start, (end if end >= 0 else text.length()) - start).strip_edges()


func _show_auth(reason: String = "") -> void:
	_flush_live()
	_set_busy(false)
	_set_status("Log in to continue")
	_auth_label.clear()
	var text := "[b]Claude Code needs you to log in again.[/b]\n"
	if not reason.is_empty():
		text += "[color=#e0a040]%s[/color]\n" % _esc(reason.left(300))
	text += "Log in with your Claude account (or run [code]claude /login[/code] in a terminal), then press [b]Retry[/b]. Retry restarts Claude Code so it picks up the new login"
	text += ", and sends your last message again." if not _last_prompt.is_empty() else "."
	_auth_label.append_text(text)
	for c in _auth_buttons.get_children():
		c.queue_free()
	for m in _auth_methods:
		if not m is Dictionary:
			continue
		var b := Button.new()
		b.text = str(m.get("name", m.get("id")))
		b.tooltip_text = str(m.get("description", ""))
		b.pressed.connect(_on_auth_method.bind(m))
		_auth_buttons.add_child(b)
	var retry := Button.new()
	retry.text = "Retry"
	retry.pressed.connect(_on_auth_retry)
	_auth_buttons.add_child(retry)
	_auth_panel.visible = true


func _on_auth_retry() -> void:
	_auth_panel.visible = false
	# A running agent may keep using the old credentials, so start a fresh one.
	_acp.stop()
	_initialized = false
	_initializing = false
	_creating_session = false
	_session_id = ""
	_auth_failed = ""
	_mode_btn.visible = false
	if _queued_prompt.is_empty():
		_queued_prompt = _last_prompt
	_say("[color=#aaaaaa]Restarting Claude Code…[/color]\n\n")
	_set_busy(true)
	_ensure_session()


func _on_auth_method(m: Dictionary) -> void:
	if str(m.get("type", "")) == "terminal":
		var args: PackedStringArray = []
		for a in m.get("args", []):
			args.append(str(a))
		var cmd := _agent_command() + " " + " ".join(args)
		if OS.get_name() == "Windows":
			OS.create_process("cmd.exe", ["/d", "/c", cmd + " & pause"], true)
			_say("[color=#aaaaaa]Opened a login window. Finish logging in there, then press Retry.[/color]\n\n")
		else:
			DisplayServer.clipboard_set(cmd)
			_say("[color=#aaaaaa]Run this in a terminal (copied to the clipboard), then press Retry:\n[code]%s[/code][/color]\n\n" % _esc(cmd))
	else:
		_acp.request("authenticate", {"methodId": str(m.get("id"))}, _on_authenticated)


func _on_authenticated(_result: Variant, error: Variant) -> void:
	if error != null:
		_say("[color=#e06060]Login failed: %s[/color]\n\n" % _err_text(error))
	else:
		_on_auth_retry()

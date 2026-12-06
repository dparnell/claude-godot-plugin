@tool
extends VBoxContainer
## The Claude dock: an Agent Client Protocol (ACP) client. It runs Claude Code
## (through the claude-agent-acp adapter) as a child process, so it uses your
## Claude Code login instead of API billing. Claude gets the editor tools
## through the plugin's MCP server, which is passed to the session.

const AcpClient := preload("acp_client.gd")
const JsonUtil := preload("json_util.gd")
const ChatView := preload("chat_view.gd")
const Prompts := preload("prompts.gd")

const S_AGENT_COMMAND := "claude_assistant/agent_command"
const DEFAULT_AGENT_COMMAND := "npx -y @agentclientprotocol/claude-agent-acp"
const PROTOCOL_VERSION := 1
const AUTH_REQUIRED := -32000
const INVALID_PARAMS := -32602
## Text Claude Code produces when its saved login is missing or no longer works.
const AUTH_FAILURE_PATTERN := "(?i)(failed to authenticate|oauth (session|token)[^\\n]*(expired|invalid|revoked)|please run /login|not logged in|authentication_error|invalid api key|401 unauthorized)"
## Tool kinds that may change files behind the editor's back (shell commands, edits).
const FILE_CHANGING_KINDS := ["execute", "edit", "delete", "move"]
## Tool kinds that only look at files: an image they touch is not new.
const READ_ONLY_KINDS := ["read", "search", "fetch", "think"]
## Most images shown per turn, so a batch of generated sprites can't flood the chat.
const MAX_IMAGES_PER_TURN := 12
## How long after a turn ends to keep watching for image files it wrote.
const IMAGE_WATCH_SEC := 8.0
## Most images you can attach to one message.
const MAX_ATTACHMENTS := 8
## Where the permission mode you last chose is kept (per project, in the editor's
## project metadata).
const MODE_META_SECTION := "claude_assistant"
const MODE_META_KEY := "permission_mode"
## The conversation is saved here, in the project's .godot/editor folder, so it
## survives editor restarts without ending up in version control.
const HISTORY_FILE := "claude_chat.json"
const HISTORY_SAVE_DELAY := 1.0
## Attached images are scaled down to this longest side before sending
## (larger images cost more and Claude scales them down anyway).
const ATTACHMENT_MAX_SIZE := 1568

const SHIMMER_SHADER := """
shader_type canvas_item;
uniform vec4 tint : source_color = vec4(0.85, 0.47, 0.34, 1.0);
uniform float phase = 0.0;
void fragment() {
	float x = fract(UV.x * 0.7 - phase);
	float band = smoothstep(0.0, 0.3, x) * (1.0 - smoothstep(0.3, 0.6, x));
	COLOR = vec4(tint.rgb, tint.a * (0.15 + 0.85 * band));
}
"""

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
var _send_system_prompt := true
var _queued_prompt := ""
var _queued_images: Array[Image] = []
var _has_queued := false  # a message is waiting for the session to open
var _last_images: Array[Image] = []
var _attachments: Array[Image] = []  # images attached to the message being written
var _last_prompt := ""
var _auth_failed := ""  # the login error seen during the current turn, if any
var _auth_re := RegEx.create_from_string(AUTH_FAILURE_PATTERN)
var _busy := false
var _modes: Array = []
var _permission_id: Variant = null
var _tool_calls := {}  # toolCallId -> {title, kind, status}
var _stderr_tail: PackedStringArray = []
var _rescan_at := -1.0  # time to rescan the project files, or -1
var _save_at := -1.0  # time to save the conversation, or -1
var _resume_session_id := ""  # a Claude Code session to reopen with the next message
var _shown_images := {}  # image data hash or file path -> modified time, so each shows once
var _turn_images := 0  # images shown this turn
var _hidden_images := 0  # images over the per-turn limit
var _image_watch_until := 0.0

var _view: ChatView
var _status: Label
var _status_icon: TextureRect
var _shimmer: ColorRect
var _shimmer_phase := 0.0
var _spin_index := 0
var _spin_timer := 0.0
var _mode_btn: OptionButton
var _perm_panel: PanelContainer
var _perm_label: RichTextLabel
var _perm_buttons: HFlowContainer
var _perm_tween: Tween
var _auth_panel: PanelContainer
var _auth_label: RichTextLabel
var _auth_buttons: HFlowContainer
var _input: TextEdit
var _attach_strip: HFlowContainer
var _clear_btn: Button
var _clear_confirm: ConfirmationDialog
var _send_btn: Button
var _stop_btn: Button
var _mcp_label: Label
var _t: Theme
var _scale := 1.0


func setup(p_plugin: EditorPlugin, p_tools) -> void:
	plugin = p_plugin
	tools = p_tools


func _ready() -> void:
	name = "Claude"
	custom_minimum_size = Vector2(260, 200)
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_t = EditorInterface.get_editor_theme()
	_scale = EditorInterface.get_editor_scale()
	_acp = AcpClient.new()
	_acp.notified.connect(_on_notification)
	_acp.requested.connect(_on_agent_request)
	_acp.exited.connect(_on_agent_exited)
	_acp.stderr_line.connect(_on_stderr)
	_build_ui()
	_welcome()
	var efs := EditorInterface.get_resource_filesystem()
	if efs:
		efs.resources_reimported.connect(_on_resources_reimported)
	get_window().files_dropped.connect(_on_os_files_dropped)
	_load_history()
	_view.transcript_changed.connect(_save_soon)
	_view.transcript_changed.connect(_update_clear_button)
	_update_clear_button()


## Called every frame by the plugin.
func poll() -> void:
	if _acp:
		_acp.poll()
	if _busy and _shimmer:
		var dt := get_process_delta_time()
		_shimmer_phase = fmod(_shimmer_phase + dt * 0.6, 1.0)
		(_shimmer.material as ShaderMaterial).set_shader_parameter("phase", _shimmer_phase)
		_shimmer.queue_redraw()  # keep animating while the editor is in low-processor mode
		_spin_timer += dt
		if _spin_timer >= 0.09:
			_spin_timer = 0.0
			_spin_index = (_spin_index + 1) % 8
			_status_icon.texture = _icon("Progress%d" % (_spin_index + 1))
	if _save_at > 0 and Time.get_ticks_msec() / 1000.0 >= _save_at:
		_save_history()
	if _rescan_at > 0 and Time.get_ticks_msec() / 1000.0 >= _rescan_at:
		_rescan_at = -1.0
		var fs := EditorInterface.get_resource_filesystem()
		if not fs.is_scanning():
			fs.scan()


func shutdown() -> void:
	_save_history()
	if _acp:
		_acp.stop()


func set_mcp_status(text: String, url: String) -> void:
	mcp_url = url
	if _mcp_label:
		_mcp_label.text = "● MCP" if not url.is_empty() else "○ MCP"
		_mcp_label.add_theme_color_override("font_color", _t.get_color("success_color" if not url.is_empty() else "warning_color", "Editor"))
		_mcp_label.tooltip_text = text + ("\nClaude has the Godot editor tools." if not url.is_empty() else "\nClaude won't have the Godot editor tools.")


# --------------------------------------------------------------------------
# UI
# --------------------------------------------------------------------------

func _icon(icon_name: String) -> Texture2D:
	return _t.get_icon(icon_name, "EditorIcons") if _t.has_icon(icon_name, "EditorIcons") else _t.get_icon("Node", "EditorIcons")


func _build_ui() -> void:
	add_theme_constant_override("separation", int(4 * _scale))
	var bar := HBoxContainer.new()
	add_child(bar)
	_status_icon = TextureRect.new()
	_status_icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_status_icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	_status_icon.custom_minimum_size = Vector2(16, 16) * _scale
	_status_icon.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	bar.add_child(_status_icon)
	_status = Label.new()
	_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status.clip_text = true
	_status.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	bar.add_child(_status)
	_clear_btn = Button.new()
	_clear_btn.icon = _icon("Remove")
	_clear_btn.flat = true
	_clear_btn.disabled = true
	_clear_btn.tooltip_text = "Clear the conversation and its saved history"
	_clear_btn.pressed.connect(_on_clear_pressed)
	bar.add_child(_clear_btn)
	_clear_confirm = ConfirmationDialog.new()
	_clear_confirm.title = "Clear chat history"
	_clear_confirm.dialog_text = "Clear this conversation?\n\nIt is removed from the dock and from the saved history, and your next message starts a new Claude Code session. This can't be undone."
	_clear_confirm.ok_button_text = "Clear"
	_clear_confirm.dialog_autowrap = true
	_clear_confirm.min_size = Vector2i(int(360 * _scale), 0)
	_clear_confirm.confirmed.connect(_clear_history)
	add_child(_clear_confirm)
	var new_btn := Button.new()
	new_btn.icon = _icon("Add")
	new_btn.flat = true
	new_btn.tooltip_text = "New chat"
	new_btn.pressed.connect(_new_chat)
	bar.add_child(new_btn)

	_shimmer = ColorRect.new()
	_shimmer.custom_minimum_size = Vector2(0, 2 * _scale)
	var sh := Shader.new()
	sh.code = SHIMMER_SHADER
	var mat := ShaderMaterial.new()
	mat.shader = sh
	mat.set_shader_parameter("tint", ChatView.CLAUDE_COLOR)
	_shimmer.material = mat
	_shimmer.modulate.a = 0.0
	add_child(_shimmer)

	_view = ChatView.new()
	add_child(_view)

	_perm_panel = _framed_panel(_t.get_color("warning_color", "Editor"))
	var pv := VBoxContainer.new()
	_perm_panel.add_child(pv)
	_perm_label = _rtl()
	pv.add_child(_perm_label)
	_perm_buttons = HFlowContainer.new()
	pv.add_child(_perm_buttons)
	add_child(_perm_panel)

	_auth_panel = _framed_panel(ChatView.CLAUDE_COLOR)
	var av := VBoxContainer.new()
	_auth_panel.add_child(av)
	_auth_label = _rtl()
	av.add_child(_auth_label)
	_auth_buttons = HFlowContainer.new()
	av.add_child(_auth_buttons)
	add_child(_auth_panel)

	_attach_strip = HFlowContainer.new()
	_attach_strip.visible = false
	_attach_strip.add_theme_constant_override("h_separation", int(6 * _scale))
	_attach_strip.add_theme_constant_override("v_separation", int(6 * _scale))
	add_child(_attach_strip)

	_input = TextEdit.new()
	_input.placeholder_text = "Ask Claude to build something…  (Ctrl+Enter to send, Ctrl+V to paste an image)"
	_input.custom_minimum_size = Vector2(0, 80 * _scale)
	_input.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_input.gui_input.connect(_on_input_gui)
	# TextEdit keeps its own text drops; this adds image files from the FileSystem dock.
	_input.set_drag_forwarding(Callable(), _can_drop_data, _drop_data)
	add_child(_input)

	var row := HBoxContainer.new()
	add_child(row)
	_mode_btn = OptionButton.new()
	_mode_btn.visible = false
	_mode_btn.flat = true
	_mode_btn.fit_to_longest_item = false
	_mode_btn.clip_text = false
	_mode_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_mode_btn.tooltip_text = "Permission mode: how much Claude may do without asking"
	_mode_btn.item_selected.connect(_on_mode_selected)
	# The MCP indicator takes the spare room when the mode menu is hidden.
	_mode_btn.visibility_changed.connect(func() -> void:
		_mcp_label.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN if _mode_btn.visible else Control.SIZE_EXPAND_FILL)
	row.add_child(_mode_btn)
	_mcp_label = Label.new()
	_mcp_label.text = "MCP"
	_mcp_label.mouse_filter = Control.MOUSE_FILTER_PASS
	_mcp_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_mcp_label.add_theme_font_size_override("font_size", int(_t.get_font_size("main_size", "EditorFonts") * 0.8))
	row.add_child(_mcp_label)
	_stop_btn = Button.new()
	_stop_btn.text = "Stop"
	_stop_btn.icon = _icon("Stop")
	_stop_btn.disabled = true
	_stop_btn.pressed.connect(_on_stop)
	row.add_child(_stop_btn)
	_send_btn = Button.new()
	_send_btn.text = "Send"
	_send_btn.icon = _icon("ArrowUp") if _t.has_icon("ArrowUp", "EditorIcons") else _icon("Play")
	_send_btn.pressed.connect(_on_send)
	var send_sb := StyleBoxFlat.new()
	send_sb.bg_color = ChatView.CLAUDE_COLOR.darkened(0.15)
	send_sb.set_corner_radius_all(int(4 * _scale))
	send_sb.content_margin_left = 10 * _scale
	send_sb.content_margin_right = 10 * _scale
	var send_hover := send_sb.duplicate()
	send_hover.bg_color = ChatView.CLAUDE_COLOR
	var send_disabled := send_sb.duplicate()
	send_disabled.bg_color = ChatView.CLAUDE_COLOR.darkened(0.6)
	_send_btn.add_theme_stylebox_override("normal", send_sb)
	_send_btn.add_theme_stylebox_override("hover", send_hover)
	_send_btn.add_theme_stylebox_override("pressed", send_sb)
	_send_btn.add_theme_stylebox_override("disabled", send_disabled)
	_send_btn.add_theme_color_override("font_color", Color.WHITE)
	_send_btn.add_theme_color_override("font_hover_color", Color.WHITE)
	_send_btn.add_theme_color_override("icon_normal_color", Color.WHITE)
	row.add_child(_send_btn)
	_set_status("Ready")


func _framed_panel(color: Color) -> PanelContainer:
	var p := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = _t.get_color("base_color", "Editor").lerp(color, 0.1)
	sb.border_color = color
	sb.set_border_width_all(int(max(1.0, 1.5 * _scale)))
	sb.set_corner_radius_all(int(6 * _scale))
	sb.set_content_margin_all(8 * _scale)
	p.add_theme_stylebox_override("panel", sb)
	p.visible = false
	return p


func _rtl() -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = true
	r.fit_content = true
	r.selection_enabled = true
	r.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r.add_theme_stylebox_override("normal", StyleBoxEmpty.new())
	r.add_theme_stylebox_override("focus", StyleBoxEmpty.new())
	return r


func _welcome() -> void:
	_view.clear()
	_view.add_banner("Claude for Godot",
		"[color=#aaaaaa]Describe what to build, e.g. [i]\"Make a 2D platformer player with a jump, and a level to test it in.\"[/i]\n" \
		+ "This runs Claude Code with your Claude login. Scene edits can be undone with Ctrl+Z.[/color]")


func _set_status(t: String) -> void:
	_status.text = t
	_status.tooltip_text = t
	if not _busy:
		_status_icon.texture = _icon("StatusSuccess") if t == "Ready" else (_icon("StatusError") if t == "Error" else _icon("Info") if _t.has_icon("Info", "EditorIcons") else _icon("Node"))
		_status_icon.modulate = _t.get_color("success_color", "Editor") if t == "Ready" else Color(1, 1, 1, 0.7)


func _set_busy(b: bool) -> void:
	_busy = b
	_send_btn.disabled = b
	_stop_btn.disabled = not b
	_status_icon.modulate = Color(1, 1, 1) if b else _status_icon.modulate
	var tw := _shimmer.create_tween()
	tw.tween_property(_shimmer, "modulate:a", 1.0 if b else 0.0, 0.25)
	if not b:
		_view.set_thinking(false)


func _esc(s: String) -> String:
	return s.replace("[", "[lb]")


func _on_input_gui(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and event.keycode in [KEY_ENTER, KEY_KP_ENTER] \
			and (event.ctrl_pressed or event.meta_pressed):
		_input.accept_event()
		_on_send()
	elif event is InputEventKey and event.pressed and event.keycode == KEY_V \
			and (event.ctrl_pressed or event.meta_pressed) and not event.shift_pressed \
			and DisplayServer.clipboard_has_image():
		_add_attachment(DisplayServer.clipboard_get_image())
		# Copying an image in some apps also puts text (a name or URL) on the
		# clipboard; paste just the image.
		_input.accept_event()


# --------------------------------------------------------------------------
# Attached images
# --------------------------------------------------------------------------

func _add_attachment(img: Image) -> void:
	if img == null or img.is_empty():
		return
	if _attachments.size() >= MAX_ATTACHMENTS:
		_note("You can attach up to %d images to one message." % MAX_ATTACHMENTS, "warning")
		return
	img = img.duplicate()
	if img.is_compressed():
		img.decompress()
	var longest := maxi(img.get_width(), img.get_height())
	if longest > ATTACHMENT_MAX_SIZE:
		var k := float(ATTACHMENT_MAX_SIZE) / longest
		img.resize(maxi(1, int(img.get_width() * k)), maxi(1, int(img.get_height() * k)), Image.INTERPOLATE_LANCZOS)
	_attachments.append(img)
	_refresh_attachments()
	_input.grab_focus()


func _refresh_attachments() -> void:
	for c in _attach_strip.get_children():
		c.queue_free()
	_attach_strip.visible = not _attachments.is_empty()
	var side := 56 * _scale
	for i in _attachments.size():
		var img := _attachments[i]
		var cell := PanelContainer.new()
		var sb := StyleBoxFlat.new()
		sb.bg_color = _t.get_color("dark_color_2", "Editor")
		sb.set_corner_radius_all(int(4 * _scale))
		sb.set_content_margin_all(2 * _scale)
		sb.set_border_width_all(maxi(1, int(_scale)))
		sb.border_color = ChatView.CLAUDE_COLOR.darkened(0.2)
		cell.add_theme_stylebox_override("panel", sb)
		var holder := Control.new()
		holder.custom_minimum_size = Vector2(side, side)
		cell.add_child(holder)
		var rect := TextureRect.new()
		rect.texture = ImageTexture.create_from_image(img)
		rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		if maxi(img.get_width(), img.get_height()) <= 128:
			rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		rect.tooltip_text = "%d×%d" % [img.get_width(), img.get_height()]
		holder.add_child(rect)
		rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		var remove := Button.new()
		remove.icon = _icon("Close")
		remove.tooltip_text = "Remove this image"
		remove.focus_mode = Control.FOCUS_NONE
		remove.add_theme_constant_override("icon_max_width", int(10 * _scale))
		remove.pressed.connect(func() -> void:
			_attachments.remove_at(i)
			_refresh_attachments())
		holder.add_child(remove)
		remove.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT)
		cell.modulate.a = 0.0
		cell.create_tween().tween_property(cell, "modulate:a", 1.0, 0.18)
		_attach_strip.add_child(cell)


## Image files dragged from the FileSystem dock onto the dock are attached.
func _can_drop_data(_at: Vector2, data: Variant) -> bool:
	return not _dropped_image_paths(data).is_empty()


func _drop_data(_at: Vector2, data: Variant) -> void:
	for path in _dropped_image_paths(data):
		var full := ProjectSettings.globalize_path(path)
		_add_attachment(ChatView.image_from_file(full))
		# You supplied this image, so don't echo it back as one Claude produced.
		_shown_images[full] = FileAccess.get_modified_time(full)


func _dropped_image_paths(data: Variant) -> PackedStringArray:
	var out := PackedStringArray()
	if data is Dictionary and data.get("type") == "files" and data.get("files") is PackedStringArray:
		for path: String in data.files:
			if path.get_extension().to_lower() in ChatView.IMAGE_EXTS:
				out.append(path)
	return out


## Image files dropped from the operating system (Explorer, Finder) onto the dock.
func _on_os_files_dropped(files: PackedStringArray) -> void:
	if not is_visible_in_tree() or not get_global_rect().has_point(get_global_mouse_position()):
		return
	for path in files:
		if path.get_extension().to_lower() in ChatView.IMAGE_EXTS:
			_add_attachment(ChatView.image_from_file(path))


func _note(bbcode: String, kind: String = "info") -> void:
	_view.add_note(bbcode, kind)


# --------------------------------------------------------------------------
# Conversation
# --------------------------------------------------------------------------

func _on_send() -> void:
	var text := _input.text.strip_edges()
	if (text.is_empty() and _attachments.is_empty()) or _busy:
		return
	_input.text = ""
	var images := _attachments.duplicate()
	_attachments.clear()
	_refresh_attachments()
	_view.add_user(text, images)
	_last_prompt = text
	_last_images = images
	_set_busy(true)
	_view.set_thinking(true, "Starting…" if _session_id.is_empty() else "Thinking…")
	if _session_id.is_empty():
		_queued_prompt = text
		_queued_images = images
		_has_queued = true
		_ensure_session()
	else:
		_prompt(text, images)


func _new_chat() -> void:
	if _busy:
		_on_stop()
	_session_id = ""
	_resume_session_id = ""
	_clear_queue()
	_tool_calls.clear()
	_shown_images.clear()
	_set_busy(false)
	_hide_permission()
	_auth_panel.visible = false
	_mode_btn.visible = false
	_welcome()
	_set_status("Ready")


func _on_clear_pressed() -> void:
	_clear_confirm.popup_centered()


## Forget the conversation: clear the dock, delete the saved history and don't
## reopen the old Claude Code session.
func _clear_history() -> void:
	_new_chat()
	_save_history()  # an empty transcript deletes the file


func _update_clear_button() -> void:
	if _clear_btn:
		_clear_btn.disabled = not _view.has_transcript()


func _on_stop() -> void:
	if _permission_id != null:
		_acp.respond(_permission_id, {"outcome": {"outcome": "cancelled"}})
		_hide_permission()
	if not _session_id.is_empty() and _busy:
		_acp.notify("session/cancel", {"sessionId": _session_id})
		_set_status("Stopping…")
	else:
		_clear_queue()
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
			"clientInfo": {"name": "godot-claude-assistant", "title": "Godot Claude Assistant", "version": "2.1.0"},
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
	_send_system_prompt = true
	_new_session()


func _new_session() -> void:
	if _creating_session:
		return
	_creating_session = true
	_set_status("Opening a session…")
	var servers := _mcp_servers()
	var reopen := _reopen_method()
	if not reopen.is_empty():
		_set_status("Reopening the conversation…")
		var rid := _resume_session_id
		_acp.request(reopen, {"sessionId": rid, "cwd": _project_dir(), "mcpServers": servers},
				func(result: Variant, error: Variant) -> void: _on_session_reopened(rid, result, error))
		return
	if not _resume_session_id.is_empty():
		_resume_session_id = ""
		_note("This agent can't reopen earlier conversations, so Claude won't remember the one above.", "warning")
	var params := {"cwd": _project_dir(), "mcpServers": servers}
	# Give Claude the Godot guidance (use the editor's file tools, not shell redirection, ...)
	# when the agent accepts extra system prompt text.
	var session_caps = _agent_caps.get("sessionCapabilities")
	if _send_system_prompt and session_caps is Dictionary and session_caps.get("systemPrompt") != null:
		params["systemPrompt"] = {"mode": "append", "content": [{"type": "text", "text": Prompts.guidance()}]}
	_acp.request("session/new", params, _on_session_created)


func _mcp_servers() -> Array:
	var servers: Array = []
	var mcp_caps: Dictionary = _agent_caps.get("mcpCapabilities", {}) if _agent_caps.get("mcpCapabilities") is Dictionary else {}
	if not mcp_url.is_empty():
		if mcp_caps.get("http", false):
			servers.append({"type": "http", "name": "godot", "url": mcp_url, "headers": []})
		else:
			_note("This agent can't take the editor's MCP server over HTTP, so Claude won't have the Godot tools unless the project's .mcp.json lists it.", "warning")
	else:
		_note("The plugin's MCP server is off (Editor Settings → Claude Assistant), so Claude won't have the Godot editor tools.", "warning")
	return servers


## How the agent can reopen _resume_session_id: "session/load" (replays the
## history, which is ignored here since the dock already shows it),
## "session/resume", or "" when there's nothing to reopen or it can't.
func _reopen_method() -> String:
	if _resume_session_id.is_empty():
		return ""
	if _agent_caps.get("loadSession", false):
		return "session/load"
	var session_caps = _agent_caps.get("sessionCapabilities")
	if session_caps is Dictionary and session_caps.get("resume") != null:
		return "session/resume"
	return ""


func _on_session_reopened(rid: String, result: Variant, error: Variant) -> void:
	_creating_session = false
	if error != null:
		if error is Dictionary and int(error.get("code", 0)) == AUTH_REQUIRED:
			_show_auth()  # keep _resume_session_id for the retry
			return
		_resume_session_id = ""
		_note("Claude Code couldn't reopen the conversation above (%s), so this is a new one and Claude won't remember it." % _err_text(error), "warning")
		_new_session()
		return
	_resume_session_id = ""
	_auth_panel.visible = false
	_session_id = rid
	_update_modes(result.get("modes") if result is Dictionary else null)
	_set_status("Ready")
	_save_soon()
	_restore_mode(_after_session_ready)


func _on_session_created(result: Variant, error: Variant) -> void:
	_creating_session = false
	if error != null:
		var code := int(error.get("code", 0)) if error is Dictionary else 0
		if code == AUTH_REQUIRED:
			_show_auth()
			return
		if code == INVALID_PARAMS and _send_system_prompt:
			_send_system_prompt = false  # retry without the optional system prompt
			_new_session()
			return
		_fail("Could not open a session: %s" % _err_text(error))
		return
	_auth_panel.visible = false
	_session_id = str(result.get("sessionId", ""))
	_save_soon()
	_update_modes(result.get("modes"))
	_set_status("Ready")
	_restore_mode(_after_session_ready)


func _after_session_ready() -> void:
	if _has_queued:
		var text := _queued_prompt
		var images := _queued_images
		_clear_queue()
		_prompt(text, images)
	else:
		_set_busy(false)


# --------------------------------------------------------------------------
# Conversation history
# --------------------------------------------------------------------------

func _history_path() -> String:
	return EditorInterface.get_editor_paths().get_project_settings_dir().path_join(HISTORY_FILE)


func _save_soon() -> void:
	_save_at = Time.get_ticks_msec() / 1000.0 + HISTORY_SAVE_DELAY


## Save what the dock shows, and the Claude Code session to reopen.
func _save_history() -> void:
	_save_at = -1.0
	if _view == null:
		return
	var transcript := _view.get_transcript()
	var path := _history_path()
	if transcript.is_empty():
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
		return
	var session := _session_id if not _session_id.is_empty() else _resume_session_id
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		push_warning("Claude Assistant: couldn't save the chat history to %s" % path)
		return
	f.store_string(JSON.stringify({"version": 1, "session_id": session, "transcript": transcript}))


func _load_history() -> void:
	var path := _history_path()
	if not FileAccess.file_exists(path):
		return
	var data = JSON.parse_string(FileAccess.get_file_as_string(path))
	if not data is Dictionary or not data.get("transcript") is Array or (data.transcript as Array).is_empty():
		return
	_view.load_transcript(data.transcript)
	_resume_session_id = str(data.get("session_id", ""))
	var text := "Your earlier conversation."
	if not _resume_session_id.is_empty():
		text += " Claude Code reopens it with your next message, so Claude remembers it."
	text += " [b]New chat[/b] (+) starts afresh, and the bin button clears it."
	_view.add_note(text, "info", false)


func _clear_queue() -> void:
	_queued_prompt = ""
	_queued_images = []
	_has_queued = false


func _prompt(text: String, images: Array[Image] = []) -> void:
	_auth_failed = ""
	_turn_images = 0
	_hidden_images = 0
	_set_busy(true)
	_set_status("Claude is working…")
	_view.set_thinking(true, "Thinking…")
	var blocks: Array = []
	if not text.is_empty():
		blocks.append({"type": "text", "text": text})
	if not images.is_empty():
		var prompt_caps = _agent_caps.get("promptCapabilities")
		if prompt_caps is Dictionary and prompt_caps.get("image", false):
			for img in images:
				blocks.append({"type": "image", "mimeType": "image/png", "data": Marshalls.raw_to_base64(img.save_png_to_buffer())})
		else:
			_note("This agent doesn't accept images, so only the text was sent.", "warning")
	if blocks.is_empty():
		_set_busy(false)
		_set_status("Ready")
		return
	_acp.request("session/prompt", {"sessionId": _session_id, "prompt": blocks}, _on_prompt_done)


func _on_prompt_done(result: Variant, error: Variant) -> void:
	_view.end_stream()
	_hide_permission()
	_set_busy(false)
	_schedule_rescan()
	_image_watch_until = Time.get_ticks_msec() / 1000.0 + IMAGE_WATCH_SEC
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
			_note("Stopped.")
		"refusal":
			_note("Claude declined this request.", "error")
		"max_tokens", "max_turn_requests":
			_note("Claude hit a limit. Say \"continue\" to keep going.", "warning")
	_set_status("Ready")


func _fail(bbcode: String) -> void:
	_view.end_stream()
	var text := bbcode
	if not _stderr_tail.is_empty():
		text += "\n[font_size=%d][color=#888888]Agent output:\n%s[/color][/font_size]" % [
			int(_t.get_font_size("main_size", "EditorFonts") * 0.85), _esc("\n".join(_stderr_tail.slice(-12)))]
	_note(text, "error")
	_clear_queue()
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
	if not _session_id.is_empty():
		_resume_session_id = _session_id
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


## Rescan the project shortly, so files Claude changed with shell commands show
## up in the FileSystem dock and changed scripts are reloaded.
func _schedule_rescan() -> void:
	_rescan_at = Time.get_ticks_msec() / 1000.0 + 0.4


# --------------------------------------------------------------------------
# Session updates
# --------------------------------------------------------------------------

func _on_notification(method: String, params: Dictionary) -> void:
	if method != "session/update" or str(params.get("sessionId", "")) != _session_id:
		return
	var u: Dictionary = params.get("update", {})
	match str(u.get("sessionUpdate", "")):
		"agent_message_chunk":
			var c: Dictionary = u.get("content", {}) if u.get("content") is Dictionary else {}
			if c.get("type") == "text":
				_view.stream_append(str(c.get("text", "")), u.get("messageId"))
				_check_auth(_view.streamed_text())
				_set_status("Claude is writing…")
			elif c.get("type") == "image":
				_show_content_images(c, "Image from Claude")
		"agent_thought_chunk":
			_set_status("Claude is thinking…")
			if not _has_running_tool():
				_view.set_thinking(true, "Thinking…")
		"tool_call", "tool_call_update":
			_update_tool(u)
		"plan":
			_view.show_plan(u.get("entries", []) if u.get("entries") is Array else [])
		"current_mode_update":
			_select_mode(str(u.get("currentModeId", "")))
		"usage_update":
			if u.get("used") != null and u.get("size") != null and float(u.size) > 0:
				_status.tooltip_text = "%s\nContext: %d%% used" % [_status.text, int(100.0 * float(u.used) / float(u.size))]


func _has_running_tool() -> bool:
	for id in _tool_calls:
		if _tool_calls[id].status in ["pending", "in_progress"]:
			return true
	return false


func _update_tool(u: Dictionary) -> void:
	var id := str(u.get("toolCallId", ""))
	var tc: Dictionary = _tool_calls.get(id, {"title": "Tool", "kind": "other", "status": "pending"})
	if u.get("title") != null:
		tc.title = str(u.title)
	if u.get("kind") != null:
		tc.kind = str(u.kind)
	if u.get("status") != null:
		tc.status = str(u.status)
	if not tc.has("paths"):
		tc.paths = PackedStringArray()
	for path in _tool_paths(u):
		if not path in tc.paths:
			tc.paths.append(path)
	_tool_calls[id] = tc
	var detail := ""
	if tc.status == "failed":
		detail = _tool_text(u.get("content", []))
		_check_auth(detail)
	_view.tool_update(id, tc.title, tc.kind, tc.status, detail.left(300))
	match tc.status:
		"pending", "in_progress":
			_set_status(tc.title)
		"completed", "failed":
			if tc.kind in FILE_CHANGING_KINDS:
				_schedule_rescan()
			_show_content_images(u.get("content"), _view._pretty_tool_title(tc.title).text)
			_show_content_images(u.get("rawOutput"), _view._pretty_tool_title(tc.title).text)
			if tc.status == "completed" and not tc.kind in READ_ONLY_KINDS:
				for path in tc.paths:
					_show_image_file(path)
			if _busy and not _has_running_tool():
				_view.set_thinking(true, "Thinking…")
				_set_status("Claude is working…")


# --------------------------------------------------------------------------
# Images the agent produces
# --------------------------------------------------------------------------

## Show image blocks ({type: "image", data, mimeType}) found anywhere in content.
func _show_content_images(content: Variant, caption: String) -> void:
	var found: Array[Dictionary] = []
	_find_images(content, found, 0)
	for block in found:
		var data := str(block.data)
		var key := "data:%d:%d" % [data.length(), data.hash()]
		if _shown_images.has(key):
			continue
		_shown_images[key] = true
		var tex := ChatView.texture_from_base64(data, str(block.get("mimeType", block.get("mime", ""))))
		if tex:
			_add_image(tex, caption)


func _find_images(v: Variant, out: Array[Dictionary], depth: int) -> void:
	if depth > 6:
		return
	if v is Dictionary:
		if v.get("type") == "image" and v.get("data") is String:
			out.append(v)
			return
		for k in v:
			_find_images(v[k], out, depth + 1)
	elif v is Array:
		for item in v:
			_find_images(item, out, depth + 1)


## File paths a tool call names: its locations, and path arguments.
func _tool_paths(u: Dictionary) -> PackedStringArray:
	var paths := PackedStringArray()
	if u.get("locations") is Array:
		for loc in u.locations:
			if loc is Dictionary and loc.get("path") is String:
				paths.append(loc.path)
	var raw = u.get("rawInput")
	if raw is Dictionary:
		for k in ["file_path", "path", "filePath", "output", "output_path"]:
			if raw.get(k) is String:
				paths.append(raw[k])
	return paths


## Show an image file if it is new or has changed since it was last shown.
func _show_image_file(path: String) -> void:
	if not path.get_extension().to_lower() in ChatView.IMAGE_EXTS:
		return
	var full := path.replace("\\", "/")
	if full.begins_with("res://") or full.begins_with("user://"):
		full = ProjectSettings.globalize_path(full)
	elif full.is_relative_path():
		full = ProjectSettings.globalize_path("res://" + full)
	if not FileAccess.file_exists(full):
		return
	var mtime := FileAccess.get_modified_time(full)
	if _shown_images.get(full) == mtime:
		return
	_shown_images[full] = mtime
	var tex := ChatView.texture_from_file(full)
	if tex == null:
		return
	var local := ProjectSettings.localize_path(full)
	var in_project := local.begins_with("res://")
	_add_image(tex, local if in_project else full, local if in_project else "")


func _add_image(tex: Texture2D, caption: String, path: String = "") -> void:
	_turn_images += 1
	if _turn_images > MAX_IMAGES_PER_TURN:
		_hidden_images += 1
		if _hidden_images == 1:
			_view.add_note("More images were produced; only the first %d are shown." % MAX_IMAGES_PER_TURN)
		return
	_view.add_image(tex, "%s  ·  %d×%d" % [caption, tex.get_width(), tex.get_height()], path)
	if _busy and not _has_running_tool():
		_view.set_thinking(true, "Thinking…")


## Images that appear in the project during a turn (written by a shell command
## or a script, for example) are imported by the editor; show those too.
func _on_resources_reimported(paths: PackedStringArray) -> void:
	if not _busy and Time.get_ticks_msec() / 1000.0 > _image_watch_until:
		return
	for path in paths:
		_show_image_file(path)


func _tool_text(content: Variant) -> String:
	if not content is Array:
		return ""
	for item in content:
		if item is Dictionary and item.get("type") == "content" and item.get("content") is Dictionary:
			var c: Dictionary = item.content
			if c.get("type") == "text":
				return str(c.get("text", "")).strip_edges().split("\n")[0]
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
	EditorInterface.get_editor_settings().set_project_metadata(MODE_META_SECTION, MODE_META_KEY, mode_id)
	_acp.request("session/set_mode", {"sessionId": _session_id, "modeId": mode_id}, _on_mode_set)


## Switch a new session to the mode you last chose in this project, then call
## done (also when there is nothing to restore).
func _restore_mode(done: Callable) -> void:
	var saved := str(EditorInterface.get_editor_settings().get_project_metadata(MODE_META_SECTION, MODE_META_KEY, ""))
	var index := -1
	for i in _modes.size():
		if str(_modes[i].get("id")) == saved:
			index = i
	if saved.is_empty() or index < 0 or _mode_btn.selected == index:
		done.call()
		return
	var previous := _mode_btn.selected
	_mode_btn.select(index)
	_acp.request("session/set_mode", {"sessionId": _session_id, "modeId": saved}, func(_result: Variant, error: Variant) -> void:
		if error != null:
			_mode_btn.select(previous)
			_note("Could not switch to your last permission mode: %s" % _err_text(error), "warning")
		else:
			_note("Permission mode: %s (your last choice)" % _esc(str(_modes[index].get("name", saved))))
		done.call())


func _on_mode_set(_result: Variant, error: Variant) -> void:
	if error != null:
		_note("Could not change mode: %s" % _err_text(error), "error")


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
	_view.end_stream()
	_view.set_thinking(false)
	_permission_id = id
	var tc: Dictionary = params.get("toolCall", {}) if params.get("toolCall") is Dictionary else {}
	var known: Dictionary = _tool_calls.get(str(tc.get("toolCallId", "")), {})
	var title := str(tc.get("title")) if tc.get("title") != null else str(known.get("title", "Claude wants to use a tool"))
	var warn := _t.get_color("warning_color", "Editor").to_html(false)
	var text := "[color=#%s][b]Allow this?[/b][/color]\n%s" % [warn, _esc(title)]
	var raw = tc.get("rawInput")
	if raw is Dictionary and raw.has("command"):
		text += "\n[bgcolor=#00000055][code]%s[/code][/bgcolor]" % _esc(str(raw.command).left(400))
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
		var kind := str(opt.get("kind", ""))
		if kind.begins_with("reject"):
			b.icon = _icon("Close") if _t.has_icon("Close", "EditorIcons") else null
			b.modulate = Color(1, 0.78, 0.78)
		else:
			b.icon = _icon("StatusSuccess")
		b.pressed.connect(_on_permission_chosen.bind(str(opt.get("optionId")), b.text, title))
		_perm_buttons.add_child(b)
	_perm_panel.visible = true
	_perm_panel.modulate.a = 0.0
	if _perm_tween:
		_perm_tween.kill()
	_perm_tween = _perm_panel.create_tween()
	_perm_tween.tween_property(_perm_panel, "modulate:a", 1.0, 0.2)
	_perm_tween.tween_property(_perm_panel, "self_modulate", Color(1.25, 1.2, 1.1), 0.5).set_trans(Tween.TRANS_SINE)
	_perm_tween.tween_property(_perm_panel, "self_modulate", Color(1, 1, 1), 0.5).set_trans(Tween.TRANS_SINE)
	_set_status("Waiting for your approval")


func _on_permission_chosen(option_id: String, label: String, title: String) -> void:
	if _permission_id == null:
		return
	_acp.respond(_permission_id, {"outcome": {"outcome": "selected", "optionId": option_id}})
	_note("%s: %s" % [_esc(label), _esc(title)])
	_hide_permission()
	_set_status("Claude is working…")


func _hide_permission() -> void:
	_permission_id = null
	if _perm_tween:
		_perm_tween.kill()
		_perm_tween = null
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
	_view.end_stream()
	_set_busy(false)
	_set_status("Log in to continue")
	_auth_label.clear()
	var text := "[b]Claude Code needs you to log in again.[/b]\n"
	if not reason.is_empty():
		text += "[color=#%s]%s[/color]\n" % [_t.get_color("warning_color", "Editor").to_html(false), _esc(reason.left(300))]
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
		b.icon = _icon("ExternalLink")
		b.tooltip_text = str(m.get("description", ""))
		b.pressed.connect(_on_auth_method.bind(m))
		_auth_buttons.add_child(b)
	var retry := Button.new()
	retry.text = "Retry"
	retry.icon = _icon("Reload")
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
	if not _session_id.is_empty():
		_resume_session_id = _session_id
	_session_id = ""
	_auth_failed = ""
	_mode_btn.visible = false
	if not _has_queued:
		_queued_prompt = _last_prompt
		_queued_images = _last_images
		_has_queued = not (_last_prompt.is_empty() and _last_images.is_empty())
	_note("Restarting Claude Code…")
	_set_busy(true)
	_view.set_thinking(true, "Starting…")
	_ensure_session()


func _on_auth_method(m: Dictionary) -> void:
	if str(m.get("type", "")) == "terminal":
		var args: PackedStringArray = []
		for a in m.get("args", []):
			args.append(str(a))
		var cmd := _agent_command() + " " + " ".join(args)
		if OS.get_name() == "Windows":
			OS.create_process("cmd.exe", ["/d", "/c", cmd + " & pause"], true)
			_note("Opened a login window. Finish logging in there, then press Retry.")
		else:
			DisplayServer.clipboard_set(cmd)
			_note("Run this in a terminal (copied to the clipboard), then press Retry:\n[code]%s[/code]" % _esc(cmd))
	else:
		_acp.request("authenticate", {"methodId": str(m.get("id"))}, _on_authenticated)


func _on_authenticated(_result: Variant, error: Variant) -> void:
	if error != null:
		_note("Login failed: %s" % _err_text(error), "error")
	else:
		_on_auth_retry()

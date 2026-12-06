@tool
extends VBoxContainer
## The Claude chat dock: talks to the Claude API (Messages API, tool use) and
## runs the editor tools Claude asks for.

const JsonUtil := preload("json_util.gd")
const Prompts := preload("prompts.gd")

const API_URL := "https://api.anthropic.com/v1/messages"
const API_VERSION := "2026-10-21"
const FALLBACK_BETA := "server-side-fallback-2026-07-01"
const RETRY_CODES := [408, 429, 500, 502, 503, 504, 529]

const S_API_KEY := "claude_assistant/api_key"
const S_MODEL := "claude_assistant/model"
const S_EFFORT := "claude_assistant/effort"
const S_MAX_STEPS := "claude_assistant/max_tool_steps"

signal _api_done(result: Dictionary)

var tools  # tools.gd
var plugin: EditorPlugin

var _messages: Array = []
var _busy := false
var _stop := false
var _http: HTTPRequest

var _log: RichTextLabel
var _input: TextEdit
var _send_btn: Button
var _stop_btn: Button
var _status: Label
var _mcp_label: Label
var _usage_in := 0
var _usage_out := 0


func setup(p_plugin: EditorPlugin, p_tools) -> void:
	plugin = p_plugin
	tools = p_tools


func _ready() -> void:
	name = "Claude"
	custom_minimum_size = Vector2(260, 200)
	size_flags_vertical = Control.SIZE_EXPAND_FILL

	var bar := HBoxContainer.new()
	add_child(bar)
	_status = Label.new()
	_status.text = "Ready"
	_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status.clip_text = true
	bar.add_child(_status)
	var new_btn := Button.new()
	new_btn.text = "New chat"
	new_btn.tooltip_text = "Start a new conversation"
	new_btn.pressed.connect(_new_chat)
	bar.add_child(new_btn)

	_log = RichTextLabel.new()
	_log.bbcode_enabled = true
	_log.selection_enabled = true
	_log.context_menu_enabled = true
	_log.scroll_following = true
	_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log.focus_mode = Control.FOCUS_CLICK
	add_child(_log)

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

	_http = HTTPRequest.new()
	_http.timeout = 600.0
	_http.use_threads = true
	_http.request_completed.connect(_on_request_completed)
	add_child(_http)

	_welcome()


func set_mcp_status(text: String) -> void:
	if _mcp_label:
		_mcp_label.text = text
		_mcp_label.tooltip_text = text


func note_mcp_call(tool_name: String, is_error: bool) -> void:
	if _log:
		_log.append_text("[color=#8888aa][font_size=11]⇄ Claude Code used %s%s[/font_size][/color]\n" % [_esc(tool_name), " (error)" if is_error else ""])


# --------------------------------------------------------------------------
# UI
# --------------------------------------------------------------------------

func _welcome() -> void:
	_log.clear()
	_log.append_text("[b]Claude for Godot[/b]\n")
	_log.append_text("[color=#aaaaaa]Describe what to build — e.g. [i]\"Make a 2D platformer player with a jump, and a level to test it in.\"[/i]\nClaude edits the open scene (Ctrl+Z undoes scene edits) and writes files in this project.[/color]\n")
	if _api_key().is_empty():
		_log.append_text("\n[color=#e0a040]Set your API key first: Editor → Editor Settings → Claude Assistant → Api Key (or set the ANTHROPIC_API_KEY environment variable before starting Godot).[/color]\n")
	_log.append_text("\n")


func _new_chat() -> void:
	if _busy:
		return
	_messages.clear()
	_usage_in = 0
	_usage_out = 0
	_welcome()
	_set_status("Ready")


func _on_input_gui(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and event.keycode in [KEY_ENTER, KEY_KP_ENTER] \
			and (event.ctrl_pressed or event.meta_pressed):
		_input.accept_event()
		_on_send()


func _on_send() -> void:
	var text := _input.text.strip_edges()
	if text.is_empty() or _busy:
		return
	if _api_key().is_empty():
		_log.append_text("[color=#e06060]No API key. Set it in Editor Settings → Claude Assistant → Api Key.[/color]\n\n")
		return
	_input.text = ""
	_log.append_text("[color=#7fb2ff][b]You[/b][/color]\n%s\n\n" % _esc(text))
	_messages.append({"role": "user", "content": text})
	_run()


func _on_stop() -> void:
	_stop = true
	_set_status("Stopping…")
	if _http.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		_http.cancel_request()
		_api_done.emit({"cancelled": true})


func _set_busy(b: bool) -> void:
	_busy = b
	_send_btn.disabled = b
	_stop_btn.disabled = not b


func _set_status(t: String) -> void:
	_status.text = t
	_status.tooltip_text = t


func _esc(s: String) -> String:
	return s.replace("[", "[lb]")


func _render_markdown(text: String) -> void:
	var parts := text.split("```")
	for i in parts.size():
		var part := parts[i]
		if i % 2 == 1:
			var nl := part.find("\n")
			var code := part.substr(nl + 1) if nl >= 0 else part
			_log.append_text("[bgcolor=#00000040][code]%s[/code][/bgcolor]\n" % _esc(code.strip_edges(false, true)))
		else:
			var t := _esc(part)
			# **bold** and `code`
			var re := RegEx.create_from_string("\\*\\*(.+?)\\*\\*")
			t = re.sub(t, "[b]$1[/b]", true)
			re = RegEx.create_from_string("`([^`\\n]+)`")
			t = re.sub(t, "[code]$1[/code]", true)
			_log.append_text(t)
	_log.append_text("\n\n")


# --------------------------------------------------------------------------
# Settings
# --------------------------------------------------------------------------

func _setting(key: String, default: Variant) -> Variant:
	var es := EditorInterface.get_editor_settings()
	return es.get_setting(key) if es.has_setting(key) else default


func _api_key() -> String:
	var k := str(_setting(S_API_KEY, "")).strip_edges()
	return k if not k.is_empty() else OS.get_environment("ANTHROPIC_API_KEY").strip_edges()


# --------------------------------------------------------------------------
# Agent loop
# --------------------------------------------------------------------------

func _run() -> void:
	_set_busy(true)
	_stop = false
	var max_steps := int(_setting(S_MAX_STEPS, 60))
	var steps := 0
	while not _stop:
		steps += 1
		if steps > max_steps:
			_log.append_text("[color=#e0a040]Reached the limit of %d steps (Editor Settings → Claude Assistant → Max Tool Steps). Say \"continue\" to keep going.[/color]\n\n" % max_steps)
			break
		_set_status("Claude is thinking…")
		var resp: Dictionary = await _call_api()
		if resp.is_empty() or _stop:
			break
		var content: Array = resp.get("content", [])
		_messages.append({"role": "assistant", "content": content})
		var usage: Dictionary = resp.get("usage", {})
		_usage_in += int(usage.get("input_tokens", 0)) + int(usage.get("cache_read_input_tokens", 0)) + int(usage.get("cache_creation_input_tokens", 0))
		_usage_out += int(usage.get("output_tokens", 0))

		var tool_uses: Array = []
		for block in content:
			match str(block.get("type", "")):
				"text":
					if not str(block.text).strip_edges().is_empty():
						_log.append_text("[color=#d08770][b]Claude[/b][/color]\n")
						_render_markdown(str(block.text))
				"tool_use":
					tool_uses.append(block)
		var stop_reason := str(resp.get("stop_reason", ""))
		if stop_reason == "refusal":
			_log.append_text("[color=#e06060]Claude declined this request.[/color]\n\n")
			break
		if tool_uses.is_empty():
			if stop_reason == "max_tokens":
				_log.append_text("[color=#e0a040](The reply hit the output limit. Say \"continue\".)[/color]\n\n")
			break

		# Run every tool call, then return all results in one user message.
		var results: Array = []
		for tu in tool_uses:
			if _stop:
				results.append({"type": "tool_result", "tool_use_id": tu.id, "content": "Stopped by the user before this ran.", "is_error": true})
				continue
			var input = tu.get("input", {})
			_set_status("Running %s…" % tu.name)
			_log.append_text("[color=#88aa88][font_size=12]▸ %s %s[/font_size][/color]\n" % [_esc(str(tu.name)), _esc(_brief_args(input))])
			var res: Dictionary
			if stop_reason == "max_tokens" and tu == tool_uses[-1]:
				res = {"content": [{"type": "text", "text": "Your output was cut off by the token limit, so this call may be incomplete and was not run. Split large content into smaller pieces (e.g. write_file then edit_file)."}], "is_error": true}
			else:
				res = tools.execute(str(tu.name), input)
			_log.append_text("[color=%s][font_size=11]  %s[/font_size][/color]\n" % ["#e06060" if res.is_error else "#777777", _esc(_brief_result(res))])
			results.append(_to_api_result(str(tu.id), res))
			await get_tree().process_frame  # let the editor redraw between tools
		_messages.append({"role": "user", "content": results})
		_log.append_text("\n")
	_set_busy(false)
	_set_status("Ready — %s in / %s out tokens this chat" % [_k(_usage_in), _k(_usage_out)] if not _stop else "Stopped")


func _k(n: int) -> String:
	return str(n) if n < 1000 else "%.1fk" % (n / 1000.0)


func _brief_args(input: Variant) -> String:
	if not input is Dictionary:
		return ""
	var parts: PackedStringArray = []
	for k in input:
		var v: String = input[k] if input[k] is String else JsonUtil.stringify(input[k])
		v = v.replace("\n", " ")
		if v.length() > 60:
			v = v.substr(0, 57) + "…"
		parts.append("%s=%s" % [k, v])
	return " ".join(parts)


func _brief_result(res: Dictionary) -> String:
	var t := ""
	for b in res.content:
		if b.type == "text":
			t = str(b.text)
			break
		elif b.type == "image":
			t = "(image)"
	t = t.split("\n")[0]
	return t if t.length() <= 140 else t.substr(0, 137) + "…"


func _to_api_result(id: String, res: Dictionary) -> Dictionary:
	var blocks: Array = []
	for b in res.content:
		if b.type == "image":
			blocks.append({"type": "image", "source": {"type": "base64", "media_type": b.mime, "data": b.data}})
		else:
			blocks.append({"type": "text", "text": b.text})
	var out := {"type": "tool_result", "tool_use_id": id, "content": blocks}
	if res.is_error:
		out["is_error"] = true
	return out


func _call_api() -> Dictionary:
	var body := {
		"model": str(_setting(S_MODEL, "claude-opus-5-5")),
		"max_tokens": 16000,
		"system": [{"type": "text", "text": Prompts.guidance()}],
		"tools": tools.definitions(),
		"messages": _messages,
		"output_config": {"effort": str(_setting(S_EFFORT, "high"))},
		"cache_control": {"type": "ephemeral"},
		"fallbacks": "default",
	}
	var headers := PackedStringArray([
		"content-type: application/json",
		"x-api-key: " + _api_key(),
		"anthropic-version: " + API_VERSION,
		"anthropic-beta: " + FALLBACK_BETA,
	])
	var payload := JsonUtil.stringify(body)
	var attempt := 0
	while true:
		var base := OS.get_environment("ANTHROPIC_BASE_URL").strip_edges().trim_suffix("/")
		var url := (base + "/v1/messages") if not base.is_empty() else API_URL
		var err := _http.request(url, headers, HTTPClient.METHOD_POST, payload)
		if err != OK:
			_error("Could not start the request: " + error_string(err))
			return {}
		var r: Dictionary = await _api_done
		if r.has("cancelled"):
			return {}
		var code: int = r.code
		var text: String = r.body.get_string_from_utf8()
		if r.result == HTTPRequest.RESULT_SUCCESS and code == 200:
			var parsed = JSON.parse_string(text)
			if parsed is Dictionary:
				return parsed
			_error("Unreadable response from the API.")
			return {}
		var retryable: bool = r.result != HTTPRequest.RESULT_SUCCESS or code in RETRY_CODES
		if retryable and attempt < 4 and not _stop:
			attempt += 1
			var wait := pow(2.0, attempt)
			for h in r.headers:
				if str(h).to_lower().begins_with("retry-after:"):
					wait = clampf(float(str(h).split(":")[1].strip_edges()), 1.0, 60.0)
			_set_status("API busy (%s), retrying in %ds…" % [code if code else "network", int(wait)])
			await get_tree().create_timer(wait).timeout
			continue
		var msg := "HTTP %d" % code if r.result == HTTPRequest.RESULT_SUCCESS else "network error (%d)" % r.result
		var err_json = JSON.parse_string(text) if not text.is_empty() else null
		if err_json is Dictionary and err_json.get("error") is Dictionary:
			msg += ": " + str(err_json.error.get("message", ""))
		if code == 401:
			msg += "\nCheck the API key in Editor Settings → Claude Assistant."
		_error(msg)
		return {}
	return {}


func _on_request_completed(result: int, code: int, headers: PackedStringArray, body: PackedByteArray) -> void:
	_api_done.emit({"result": result, "code": code, "headers": headers, "body": body})


func _error(msg: String) -> void:
	_log.append_text("[color=#e06060]%s[/color]\n\n" % _esc(msg))

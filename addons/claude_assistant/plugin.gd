@tool
extends EditorPlugin
## Claude Assistant: build things in Godot with Claude.
##  - A "Claude" dock that runs Claude Code over the Agent Client Protocol (ACP),
##    using your Claude Code login.
##  - An MCP server on 127.0.0.1 that gives Claude the editor tools, both in the
##    dock's sessions and in Claude Code sessions you start yourself.

const Tools := preload("tools.gd")
const McpServer := preload("mcp_server.gd")
const ChatPanel := preload("chat_panel.gd")
const LogCapture := preload("log_capture.gd")
const Prompts := preload("prompts.gd")

const S_AGENT_COMMAND := "claude_assistant/agent_command"
const S_MCP_ENABLED := "claude_assistant/mcp_server_enabled"
const S_MCP_PORT := "claude_assistant/mcp_server_port"
const S_ALLOW_CODE := "claude_assistant/allow_code_execution"

var _log_capture
var _tools
var _mcp
var _panel
var _dock: EditorDock
var _mcp_state := ""


func _enter_tree() -> void:
	_register_settings()
	_log_capture = LogCapture.new()
	OS.add_logger(_log_capture)
	_tools = Tools.new(self, _log_capture)

	_mcp = McpServer.new(_tools)
	_mcp.instructions = Prompts.guidance()

	_panel = ChatPanel.new()
	_panel.setup(self, _tools)
	_dock = EditorDock.new()
	_dock.title = "Claude"
	_dock.layout_key = "claude_assistant"
	_dock.default_slot = EditorDock.DOCK_SLOT_RIGHT_UL
	_dock.add_child(_panel)
	add_dock(_dock)

	_apply_mcp_settings()
	EditorInterface.get_editor_settings().settings_changed.connect(_apply_mcp_settings)


func _exit_tree() -> void:
	var es := EditorInterface.get_editor_settings()
	if es.settings_changed.is_connected(_apply_mcp_settings):
		es.settings_changed.disconnect(_apply_mcp_settings)
	if _panel:
		_panel.shutdown()
	if _mcp:
		_mcp.stop()
		_mcp = null
	if _dock:
		remove_dock(_dock)
		_dock.queue_free()
		_dock = null
	if _log_capture:
		OS.remove_logger(_log_capture)
		_log_capture = null
	_tools = null


func _process(_delta: float) -> void:
	if _mcp:
		_mcp.poll()
	if _panel:
		_panel.poll()


func _register_settings() -> void:
	# Remove settings from the old API-key mode if they were never changed.
	var es := EditorInterface.get_editor_settings()
	var obsolete := {"claude_assistant/api_key": "", "claude_assistant/model": "claude-opus-5-5",
		"claude_assistant/effort": "high", "claude_assistant/max_tool_steps": 60}
	for key in obsolete:
		if es.has_setting(key) and es.get_setting(key) == obsolete[key]:
			es.erase(key)
	_add_setting(S_AGENT_COMMAND, ChatPanel.DEFAULT_AGENT_COMMAND, TYPE_STRING, PROPERTY_HINT_NONE, "")
	_add_setting(S_MCP_ENABLED, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_add_setting(S_MCP_PORT, 6550, TYPE_INT, PROPERTY_HINT_RANGE, "1024,65535")
	_add_setting(S_ALLOW_CODE, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")


func _add_setting(key: String, default: Variant, type: int, hint: int, hint_string: String) -> void:
	var es := EditorInterface.get_editor_settings()
	if not es.has_setting(key):
		es.set_setting(key, default)
	es.set_initial_value(key, default, false)
	es.add_property_info({"name": key, "type": type, "hint": hint, "hint_string": hint_string})


func _apply_mcp_settings() -> void:
	var es := EditorInterface.get_editor_settings()
	var enabled := bool(es.get_setting(S_MCP_ENABLED))
	var port := int(es.get_setting(S_MCP_PORT))
	var state := "%s:%d" % [enabled, port]
	if state == _mcp_state:
		return
	_mcp_state = state
	if not enabled:
		_mcp.stop()
		_panel.set_mcp_status("MCP server off", "")
		return
	var err: Error = _mcp.start(port)
	if err == OK:
		var url := "http://127.0.0.1:%d/mcp" % port
		_panel.set_mcp_status("MCP: " + url, url)
		print_rich("[color=#d08770]Claude Assistant:[/color] MCP server listening on %s — connect Claude Code with:\n  claude mcp add --transport http godot %s" % [url, url])
	else:
		_panel.set_mcp_status("MCP: port %d unavailable" % port, "")
		push_warning("Claude Assistant: could not listen on 127.0.0.1:%d (%s). Change the port in Editor Settings → Claude Assistant." % [port, error_string(err)])

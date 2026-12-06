@tool
extends RefCounted
## The editor toolset Claude uses to build things in Godot.
##
## Shared by the in-editor chat dock (Claude API tool use) and the MCP server
## (Claude Code). Every tool runs on the main thread and returns:
##   { "content": [ {type:"text", text} | {type:"image", data, mime} ], "is_error": bool }
## Scene edits go through the editor's undo/redo, so Ctrl+Z works on them.

const SETTING_ALLOW_CODE := "claude_assistant/allow_code_execution"

var plugin: EditorPlugin
var log_capture  # log_capture.gd instance, may be null

var _defs: Array[Dictionary] = []
var _reported: PackedStringArray = []  # log lines a tool already put in its own result


func _init(p_plugin: EditorPlugin, p_log_capture) -> void:
	plugin = p_plugin
	log_capture = p_log_capture
	_build_definitions()


# --------------------------------------------------------------------------
# Public API
# --------------------------------------------------------------------------

## Tool definitions: [{ name, description, input_schema }]
func definitions() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for d in _defs:
		if d.name == "execute_editor_script" and not code_execution_allowed():
			continue
		out.append({"name": d.name, "description": d.description, "input_schema": d.input_schema})
	return out


func code_execution_allowed() -> bool:
	var es := EditorInterface.get_editor_settings()
	return not es.has_setting(SETTING_ALLOW_CODE) or bool(es.get_setting(SETTING_ALLOW_CODE))


func execute(tool_name: String, args: Variant) -> Dictionary:
	if typeof(args) != TYPE_DICTIONARY:
		args = {}
	var method := "_t_" + tool_name
	if not has_method(method) or (tool_name == "execute_editor_script" and not code_execution_allowed()):
		return _result("Unknown tool: " + tool_name, true)
	var marker: int = log_capture.mark() if log_capture else 0
	_reported.clear()
	var raw: Variant = call(method, args)
	var res: Dictionary
	if raw is Dictionary and raw.has("content"):
		res = raw
	elif raw is Dictionary and raw.has("error"):
		res = _result(str(raw.error), true)
	else:
		res = _result(str(raw), false)
	# Show Claude any errors/warnings/prints the editor produced during the call.
	if log_capture:
		var lines: PackedStringArray = []
		for l in log_capture.since(marker):
			if not l in _reported:
				lines.append(l)
		if not lines.is_empty():
			var text := "\n".join(lines)
			if text.length() > 6000:
				text = "...\n" + text.substr(text.length() - 6000)
			res.content.append({"type": "text", "text": "--- Editor output during this call ---\n" + text})
	return res


# --------------------------------------------------------------------------
# Definitions
# --------------------------------------------------------------------------

func _def(tool_name: String, description: String, properties: Dictionary = {}, required: Array = []) -> void:
	var schema := {"type": "object", "properties": properties}
	if not required.is_empty():
		schema["required"] = required
	_defs.append({"name": tool_name, "description": description, "input_schema": schema})


func _build_definitions() -> void:
	var S := func(desc: String) -> Dictionary: return {"type": "string", "description": desc}
	var I := func(desc: String) -> Dictionary: return {"type": "integer", "description": desc}
	var B := func(desc: String) -> Dictionary: return {"type": "boolean", "description": desc}
	var O := func(desc: String) -> Dictionary: return {"type": "object", "description": desc}
	var props_desc := "Property name -> value. Values are converted to the property's type: numbers, bools, strings; " \
		+ "vectors/colors as arrays ([x, y]) or Godot literals (\"Vector2(1, 2)\", \"Color(1, 0, 0)\", \"#ff0000\"); " \
		+ "resources as \"res://path\" or {\"type\": \"RectangleShape2D\", \"size\": [32, 32]} to create one inline; " \
		+ "enums by number or name. Sub-properties use a colon: \"position:x\"."

	_def("get_project_info",
		"Overview of the Godot project: name, engine version, main scene, open scenes, autoloads, input actions and the scene being edited.")
	_def("list_files", "List project files (res://). Skips .godot/, .import and .uid files.",
		{"path": S.call("Directory, default res://"), "recursive": B.call("Default true"),
		"max_entries": I.call("Default 500")})
	_def("read_file", "Read a text file from the project.",
		{"path": S.call("res:// path")}, ["path"])
	_def("write_file",
		"Create or overwrite a text file in the project (scripts, shaders, .tscn, .tres, json, ...). Directories are created. " \
		+ "GDScript files are reloaded and checked, and parse errors are returned.",
		{"path": S.call("res:// path"), "content": S.call("Full file content")}, ["path", "content"])
	_def("edit_file",
		"Replace text in a project file. old_text must occur exactly once unless replace_all is true. Prefer this over write_file for small changes.",
		{"path": S.call("res:// path"), "old_text": S.call("Exact text to replace"),
		"new_text": S.call("Replacement text"), "replace_all": B.call("Replace every occurrence")},
		["path", "old_text", "new_text"])
	_def("check_script", "Parse-check a GDScript file and return any errors.",
		{"path": S.call("res:// path of a .gd file")}, ["path"])
	_def("get_scene_tree",
		"Show the node tree of the scene open in the editor: node paths (relative to the scene root, which is '.'), types, scripts and instanced scenes.",
		{"max_depth": I.call("Default 20")})
	_def("create_scene", "Create a new scene file with a root node, save it, and open it in the editor.",
		{"path": S.call("res:// path ending in .tscn"), "root_type": S.call("Root node class, e.g. Node2D, Node3D, Control, CharacterBody2D"),
		"root_name": S.call("Root node name (default: file name)")}, ["path", "root_type"])
	_def("open_scene", "Open a scene in the editor (it becomes the scene the other tools edit).",
		{"path": S.call("res:// path of a .tscn/.scn")}, ["path"])
	_def("save_scene", "Save the scene being edited. Pass path to save it under a new name.",
		{"path": S.call("Optional res:// path to save as")})
	_def("add_node",
		"Add a new node to the edited scene. Undoable.",
		{"parent_path": S.call("Parent node path ('.' = scene root, default)"),
		"type": S.call("Built-in class (Sprite2D, CollisionShape2D, Label, ...) or a script class_name"),
		"name": S.call("Node name"), "properties": O.call(props_desc),
		"index": I.call("Optional child index")}, ["type"])
	_def("instantiate_scene", "Add an instance of a scene (.tscn) as a child node. Undoable.",
		{"parent_path": S.call("Parent node path ('.' = root, default)"), "scene_path": S.call("res:// path of the scene"),
		"name": S.call("Optional node name"), "properties": O.call(props_desc)}, ["scene_path"])
	_def("remove_node", "Delete a node (and its children) from the edited scene. Undoable.",
		{"node_path": S.call("Node path")}, ["node_path"])
	_def("move_node", "Reparent and/or reorder a node in the edited scene. Undoable.",
		{"node_path": S.call("Node path"), "new_parent_path": S.call("New parent path (default: current parent)"),
		"index": I.call("Optional child index")}, ["node_path"])
	_def("set_node_properties", "Set properties on a node in the edited scene (including 'name'). Undoable.",
		{"node_path": S.call("Node path"), "properties": O.call(props_desc)}, ["node_path", "properties"])
	_def("get_node_properties", "Read a node's editor-visible properties and their current values.",
		{"node_path": S.call("Node path"), "filter": S.call("Only properties whose name contains this text")}, ["node_path"])
	_def("attach_script",
		"Attach a script to a node. If content is given, the script file is written first. Undoable (the file write is not).",
		{"node_path": S.call("Node path"), "script_path": S.call("res:// path of the .gd file"),
		"content": S.call("Optional script source to write")}, ["node_path", "script_path"])
	_def("connect_signal", "Connect a signal between nodes in the edited scene; the connection is saved with the scene. Undoable.",
		{"source_path": S.call("Node emitting the signal"), "signal": S.call("Signal name, e.g. pressed, body_entered"),
		"target_path": S.call("Node receiving it"), "method": S.call("Method on the target's script")},
		["source_path", "signal", "target_path", "method"])
	_def("get_class_info",
		"Look up a Godot class (or script class_name): parent classes, properties, methods and signals. Use it to check APIs.",
		{"class_name": S.call("e.g. CharacterBody2D"), "include_inherited": B.call("Include members of parent classes (default false)")},
		["class_name"])
	_def("set_project_setting", "Set and save a project setting, e.g. application/run/main_scene, display/window/size/viewport_width.",
		{"name": S.call("Setting path"), "value": {"description": "New value"}}, ["name", "value"])
	_def("add_input_action",
		"Add (or replace) an input action in the project's Input Map and save. Events are strings: 'key:Space', 'key:W', 'key:Left', " \
		+ "'mouse:1' (left button), 'joy_button:0', 'joy_axis:0:-1' (axis 0, negative direction).",
		{"action": S.call("Action name, e.g. jump"), "events": {"type": "array", "items": {"type": "string"}},
		"deadzone": {"type": "number", "description": "Default 0.5"}}, ["action", "events"])
	_def("run_project", "Run the game from the editor.",
		{"scene": S.call("'main' (default), 'current' or a res:// scene path")})
	_def("stop_project", "Stop the game started from the editor.")
	_def("read_game_log",
		"Read the end of the running/last game's log file (print output and errors). Requires file logging, which is on by default on desktop.",
		{"lines": I.call("Default 100")})
	_def("get_editor_log", "Recent editor output: prints, warnings and errors from the editor itself and its tool scripts.",
		{"lines": I.call("Default 100")})
	_def("capture_viewport", "Screenshot of the editor so you can see what you built: the 2D or 3D viewport, or the whole editor window.",
		{"view": {"type": "string", "enum": ["2d", "3d", "editor"], "description": "Default: the main screen in use"},
		"max_width": I.call("Downscale to this width, default 1280")})
	_def("execute_editor_script",
		"Run GDScript inside the editor for anything the other tools don't cover. The code is the body of a function: " \
		+ "available variables are `editor` (EditorInterface), `root` (edited scene root, may be null), `undo` (EditorUndoRedoManager), " \
		+ "and `plugin`. `return` a value to see it. Changes are not undoable unless you use `undo`. Nodes you add to the scene need " \
		+ "`node.owner = root` to be saved.",
		{"code": S.call("GDScript statements, indented with tabs or spaces consistently")}, ["code"])


# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

func _result(text: String, is_error: bool = false) -> Dictionary:
	return {"content": [{"type": "text", "text": text}], "is_error": is_error}


func _err(msg: String) -> Dictionary:
	return {"error": msg}


func _root() -> Node:
	return EditorInterface.get_edited_scene_root()


func _no_scene() -> Dictionary:
	return _err("No scene is open in the editor. Use open_scene or create_scene first.")


func _find(path: Variant) -> Node:
	var root := _root()
	if root == null:
		return null
	var p := str(path if path != null else ".").strip_edges()
	if p in ["", ".", "/", root.name]:
		return root
	if p.begins_with("/root/"):
		p = p.substr(6)
	if p.begins_with(str(root.name) + "/"):
		p = p.substr(str(root.name).length() + 1)
	return root.get_node_or_null(NodePath(p))


func _rel(node: Node) -> String:
	var root := _root()
	if node == root:
		return "."
	return str(root.get_path_to(node))


func _valid_res_path(path: String) -> bool:
	return path.begins_with("res://") and not ".." in path


func _fmt(v: Variant) -> String:
	if v is Resource:
		var r: Resource = v
		return r.resource_path if not r.resource_path.is_empty() and not "::" in r.resource_path \
			else "<%s>" % r.get_class()
	if v is Object:
		return "<%s>" % (v as Object).get_class()
	var s := var_to_str(v)
	return s if s.length() <= 300 else s.substr(0, 300) + "..."


func _undo() -> EditorUndoRedoManager:
	return plugin.get_undo_redo()


## Nodes in the subtree of `node` (inclusive) owned by `root`, so ownership can be
## restored after the subtree leaves and re-enters the tree.
func _owned(node: Node, root: Node) -> Array[Node]:
	var out: Array[Node] = []
	if node.owner == root or node == root:
		out.append(node)
	for c in node.get_children(true):
		out.append_array(_owned(c, root))
	return out


func _instantiate_type(type_name: String) -> Variant:
	for g in ProjectSettings.get_global_class_list():
		if g["class"] == type_name:
			var scr: Script = load(g["path"])
			if scr == null:
				return _err("Could not load script class %s from %s" % [type_name, g["path"]])
			var obj = scr.new()
			return obj
	if not ClassDB.class_exists(type_name):
		return _err("Unknown class '%s'." % type_name)
	if not ClassDB.can_instantiate(type_name):
		return _err("Class '%s' can't be instantiated (abstract?)." % type_name)
	return ClassDB.instantiate(type_name)


func _prop_info(obj: Object, prop: String) -> Dictionary:
	for p in obj.get_property_list():
		if p.name == prop:
			return p
	return {}


## Convert a JSON value into the Variant type a property expects.
func _coerce(v: Variant, t: int, info: Dictionary = {}) -> Variant:
	if t == TYPE_NIL or typeof(v) == t:
		return v
	match t:
		TYPE_OBJECT:
			if v == null:
				return null
			if v is String:
				var s: String = v
				if s.is_empty() or s == "null":
					return null
				if s.begins_with("res://") or s.begins_with("uid://"):
					var r := load(s)
					if r == null:
						return _err("Could not load resource " + s)
					return r
				return _err("Expected a res:// path or {\"type\": ...} for a resource, got '%s'" % s)
			if v is Dictionary and v.has("type"):
				var made = _instantiate_type(str(v.type))
				if made is Dictionary:
					return made
				for key in v:
					if key == "type":
						continue
					var sub := _set_prop(made, str(key), v[key])
					if sub != "":
						return _err("%s.%s: %s" % [v.type, key, sub])
				return made
			return v
		TYPE_INT:
			if v is String and info.get("hint", 0) == PROPERTY_HINT_ENUM:
				var idx := 0
				for entry in str(info.hint_string).split(","):
					var parts := entry.split(":")
					var value := int(parts[1]) if parts.size() > 1 else idx
					if parts[0].strip_edges().to_lower() == (v as String).to_lower():
						return value
					idx = value + 1
			if v is String:
				var parsed = str_to_var(v)
				if parsed != null:
					v = parsed
			return type_convert(v, TYPE_INT)
		TYPE_FLOAT, TYPE_BOOL:
			if v is String:
				var parsed = str_to_var(v)
				if parsed != null:
					v = parsed
			return type_convert(v, t)
		TYPE_STRING, TYPE_STRING_NAME, TYPE_NODE_PATH:
			return type_convert(str(v) if not v is String else v, t)
		TYPE_COLOR:
			if v is String and not (v as String).begins_with("Color("):
				return Color.from_string(v, Color.BLACK)
			if v is Array:
				var a: Array = v
				return Color(a[0], a[1], a[2], a[3] if a.size() > 3 else 1.0)
			if v is Dictionary:
				return Color(v.get("r", 0.0), v.get("g", 0.0), v.get("b", 0.0), v.get("a", 1.0))
	if t in [TYPE_VECTOR2, TYPE_VECTOR2I, TYPE_VECTOR3, TYPE_VECTOR3I, TYPE_VECTOR4, TYPE_VECTOR4I,
			TYPE_RECT2, TYPE_RECT2I, TYPE_QUATERNION, TYPE_PLANE, TYPE_COLOR]:
		var nums: Array = []
		if v is Array:
			nums = v
		elif v is Dictionary:
			for k in ["x", "y", "z", "w"]:
				if v.has(k):
					nums.append(v[k])
		elif v is float or v is int:
			nums = [v, v, v, v].slice(0, {TYPE_VECTOR2: 2, TYPE_VECTOR2I: 2, TYPE_VECTOR3: 3, TYPE_VECTOR3I: 3}.get(t, 4))
		if not nums.is_empty():
			var txt := ", ".join(nums.map(func(n): return str(float(n)) if not t in [TYPE_VECTOR2I, TYPE_VECTOR3I, TYPE_VECTOR4I, TYPE_RECT2I] else str(int(n))))
			var built = str_to_var("%s(%s)" % [type_string(t), txt])
			if typeof(built) == t:
				return built
	if v is String:
		var parsed = str_to_var(v)
		if typeof(parsed) == t:
			return parsed
	var converted = type_convert(v, t)
	return converted


## Set one property directly (no undo). Returns "" or an error message.
func _set_prop(obj: Object, prop: String, value: Variant) -> String:
	var t := TYPE_NIL
	var info := {}
	if ":" in prop:
		t = typeof(obj.get_indexed(prop))
	else:
		info = _prop_info(obj, prop)
		if info.is_empty():
			return "no property '%s' on %s" % [prop, obj.get_class()]
		t = info.type
	var v = _coerce(value, t, info)
	if v is Dictionary and v.has("error") and t != TYPE_DICTIONARY:
		return v.error
	obj.set_indexed(prop, v)
	return ""


## Undoable property assignment on a node in the scene. Returns [ok_lines, error_lines].
func _apply_props_undoable(node: Node, props: Dictionary, action_name: String) -> Array:
	var ok: PackedStringArray = []
	var errs: PackedStringArray = []
	var ur := _undo()
	ur.create_action(action_name, UndoRedo.MERGE_DISABLE, _root())
	for key in props:
		var prop := str(key)
		var t := TYPE_NIL
		var info := {}
		if ":" in prop:
			t = typeof(node.get_indexed(prop))
		else:
			info = _prop_info(node, prop)
			if info.is_empty():
				errs.append("%s: no such property on %s" % [prop, node.get_class()])
				continue
			t = info.type
		var v = _coerce(props[key], t, info)
		if v is Dictionary and v.has("error") and t != TYPE_DICTIONARY:
			errs.append("%s: %s" % [prop, v.error])
			continue
		ur.add_do_property(node, prop, v)
		ur.add_undo_property(node, prop, node.get_indexed(prop))
		if v is Object:
			ur.add_do_reference(v)
		ok.append("%s = %s" % [prop, _fmt(v)])
	ur.commit_action()
	return [ok, errs]


func _scan_file(path: String) -> void:
	var fs := EditorInterface.get_resource_filesystem()
	if fs.get_file_type(path).is_empty():
		fs.scan()
	else:
		fs.update_file(path)


# --------------------------------------------------------------------------
# Tools: project & files
# --------------------------------------------------------------------------

func _t_get_project_info(_a: Dictionary) -> String:
	var lines: PackedStringArray = []
	lines.append("Project: %s" % ProjectSettings.get_setting("application/config/name", ""))
	lines.append("Godot: %s" % Engine.get_version_info().string)
	lines.append("Project folder: %s" % ProjectSettings.globalize_path("res://"))
	lines.append("Main scene: %s" % ProjectSettings.get_setting("application/run/main_scene", "(none)"))
	lines.append("Renderer: %s" % ProjectSettings.get_setting("rendering/renderer/rendering_method", ""))
	lines.append("Viewport: %sx%s" % [ProjectSettings.get_setting("display/window/size/viewport_width"),
		ProjectSettings.get_setting("display/window/size/viewport_height")])
	var root := _root()
	lines.append("Edited scene: %s" % (root.scene_file_path if root and not root.scene_file_path.is_empty() else ("(unsaved)" if root else "(none)")))
	lines.append("Open scenes: %s" % ", ".join(EditorInterface.get_open_scenes()))
	var autoloads: PackedStringArray = []
	var actions: PackedStringArray = []
	for p in ProjectSettings.get_property_list():
		var n: String = p.name
		if n.begins_with("autoload/"):
			autoloads.append("%s=%s" % [n.substr(9), str(ProjectSettings.get_setting(n)).trim_prefix("*")])
		elif n.begins_with("input/") and not n.begins_with("input/ui_"):
			actions.append(n.substr(6))
	lines.append("Autoloads: %s" % (", ".join(autoloads) if autoloads.size() else "(none)"))
	lines.append("Custom input actions: %s" % (", ".join(actions) if actions.size() else "(none)"))
	var classes: PackedStringArray = []
	for g in ProjectSettings.get_global_class_list():
		if not str(g.path).begins_with("res://addons/claude_assistant"):
			classes.append("%s (%s)" % [g["class"], g.path])
	lines.append("Script classes: %s" % (", ".join(classes) if classes.size() else "(none)"))
	lines.append("Game running: %s" % EditorInterface.is_playing_scene())
	return "\n".join(lines)


func _t_list_files(a: Dictionary) -> Variant:
	var path := str(a.get("path", "res://"))
	if not path.begins_with("res://"):
		return _err("path must start with res://")
	var max_entries := int(a.get("max_entries", 500))
	var out: PackedStringArray = []
	_walk(path, bool(a.get("recursive", true)), out, max_entries)
	if out.size() >= max_entries:
		out.append("... (truncated at %d entries)" % max_entries)
	return "\n".join(out) if out.size() else "(empty)"


func _walk(dir_path: String, recursive: bool, out: PackedStringArray, max_entries: int) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	var base := dir_path if dir_path.ends_with("/") else dir_path + "/"
	for d in dir.get_directories():
		if out.size() >= max_entries:
			return
		if d.begins_with("."):
			continue
		out.append(base + d + "/")
		if recursive:
			_walk(base + d, true, out, max_entries)
	for f in dir.get_files():
		if out.size() >= max_entries:
			return
		if f.ends_with(".import") or f.ends_with(".uid"):
			continue
		out.append(base + f)


func _t_read_file(a: Dictionary) -> Variant:
	var path := str(a.get("path", ""))
	if not _valid_res_path(path) and not path.begins_with("user://"):
		return _err("path must be a res:// or user:// path")
	if not FileAccess.file_exists(path):
		return _err("File not found: " + path)
	var text := FileAccess.get_file_as_string(path)
	if text.length() > 200000:
		return text.substr(0, 200000) + "\n... (truncated)"
	return text


func _t_write_file(a: Dictionary) -> Variant:
	var path := str(a.get("path", ""))
	if not _valid_res_path(path):
		return _err("path must be a res:// path without '..'")
	var content := str(a.get("content", ""))
	var existed := FileAccess.file_exists(path)
	var err := DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	if err != OK and err != ERR_ALREADY_EXISTS:
		return _err("Could not create directory %s (%s)" % [path.get_base_dir(), error_string(err)])
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return _err("Could not write %s (%s)" % [path, error_string(FileAccess.get_open_error())])
	f.store_string(content)
	f.close()
	var msg := "%s %s (%d bytes)." % ["Updated" if existed else "Created", path, content.to_utf8_buffer().size()]
	msg += _after_write(path)
	return msg


## Reload what the editor holds for a file that changed on disk. Returns a note.
func _after_write(path: String) -> String:
	var note := ""
	var ext := path.get_extension().to_lower()
	if ext == "gd":
		var errors := _parse_check(path)
		if errors.is_empty():
			note = " Script check: OK."
			if ResourceLoader.has_cached(path):
				ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)  # update scenes using it
		else:
			note = " Script check FAILED:\n" + errors
	elif ext in ["gdshader", "gdshaderinc", "tres", "tscn"] and ResourceLoader.has_cached(path):
		ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
	_scan_file(path)
	return note


## Parse/compile a GDScript file without touching the cached copy.
## Returns "" when it compiles, otherwise the error messages.
func _parse_check(path: String) -> String:
	var scr := GDScript.new()
	scr.source_code = FileAccess.get_file_as_string(path)
	var marker: int = log_capture.mark() if log_capture else 0
	var err := scr.reload()
	if err == OK:
		return ""
	var lines: PackedStringArray = log_capture.since(marker) if log_capture else PackedStringArray()
	_reported.append_array(lines)
	var re := RegEx.create_from_string("gdscript://-?\\d+\\.gd")
	var text := re.sub("\n".join(lines), path, true)
	return text if not text.is_empty() else error_string(err)


func _t_edit_file(a: Dictionary) -> Variant:
	var path := str(a.get("path", ""))
	if not _valid_res_path(path):
		return _err("path must be a res:// path without '..'")
	if not FileAccess.file_exists(path):
		return _err("File not found: " + path)
	var text := FileAccess.get_file_as_string(path)
	var old_text := str(a.get("old_text", ""))
	var new_text := str(a.get("new_text", ""))
	if old_text.is_empty():
		return _err("old_text is empty")
	var count := text.count(old_text)
	if count == 0:
		return _err("old_text was not found in %s. Read the file and copy the text exactly (tabs vs spaces matter)." % path)
	if count > 1 and not bool(a.get("replace_all", false)):
		return _err("old_text occurs %d times in %s; add surrounding lines to make it unique, or set replace_all." % [count, path])
	text = text.replace(old_text, new_text)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return _err("Could not write %s" % path)
	f.store_string(text)
	f.close()
	return "Edited %s (%d replacement%s)." % [path, count, "" if count == 1 else "s"] + _after_write(path)


func _t_check_script(a: Dictionary) -> Variant:
	var path := str(a.get("path", ""))
	if not FileAccess.file_exists(path):
		return _err("File not found: " + path)
	var errors := _parse_check(path)
	if errors.is_empty():
		return "%s parses without errors." % path
	return _err("%s has errors:\n%s" % [path, errors])


# --------------------------------------------------------------------------
# Tools: scenes & nodes
# --------------------------------------------------------------------------

func _t_get_scene_tree(a: Dictionary) -> Variant:
	var root := _root()
	if root == null:
		return _no_scene()
	var out: PackedStringArray = ["Scene: %s" % (root.scene_file_path if not root.scene_file_path.is_empty() else "(unsaved)")]
	_tree_lines(root, root, 0, int(a.get("max_depth", 20)), out)
	return "\n".join(out)


func _tree_lines(node: Node, root: Node, depth: int, max_depth: int, out: PackedStringArray) -> void:
	var line := "  ".repeat(depth) + ("." if node == root else str(root.get_path_to(node)))
	line += " (%s)" % node.get_class()
	var scr: Script = node.get_script()
	if scr:
		line += " script=" + (scr.resource_path if not scr.resource_path.is_empty() else "<built-in>")
	if node != root and not node.scene_file_path.is_empty():
		line += " instance=" + node.scene_file_path
	out.append(line)
	if depth >= max_depth:
		if node.get_child_count() > 0:
			out.append("  ".repeat(depth + 1) + "... (%d children)" % node.get_child_count())
		return
	# Only nodes saved with this scene; the insides of instanced scenes live in their own .tscn.
	for c in node.get_children():
		if c.owner == root:
			_tree_lines(c, root, depth + 1, max_depth, out)


func _t_create_scene(a: Dictionary) -> Variant:
	var path := str(a.get("path", ""))
	if not _valid_res_path(path) or not (path.ends_with(".tscn") or path.ends_with(".scn")):
		return _err("path must be a res:// path ending in .tscn")
	var made = _instantiate_type(str(a.get("root_type", "Node2D")))
	if made is Dictionary:
		return made
	if not made is Node:
		return _err("root_type must be a Node class")
	var node: Node = made
	node.name = str(a.get("root_name", path.get_file().get_basename().to_pascal_case()))
	var packed := PackedScene.new()
	var err := packed.pack(node)
	node.free()
	if err != OK:
		return _err("Could not pack scene: " + error_string(err))
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	err = ResourceSaver.save(packed, path)
	if err != OK:
		return _err("Could not save %s: %s" % [path, error_string(err)])
	EditorInterface.get_resource_filesystem().update_file(path)
	EditorInterface.open_scene_from_path(path)
	return "Created and opened %s (root: %s)." % [path, a.get("root_type", "Node2D")]


func _t_open_scene(a: Dictionary) -> Variant:
	var path := str(a.get("path", ""))
	if not ResourceLoader.exists(path):
		return _err("Scene not found: " + path)
	EditorInterface.open_scene_from_path(path)
	var root := _root()
	return "Opened %s (root: %s)." % [path, root.get_class() if root else "?"]


func _t_save_scene(a: Dictionary) -> Variant:
	var root := _root()
	if root == null:
		return _no_scene()
	var path := str(a.get("path", ""))
	if not path.is_empty():
		if not _valid_res_path(path):
			return _err("path must be a res:// path")
		DirAccess.make_dir_recursive_absolute(path.get_base_dir())
		EditorInterface.save_scene_as(path)
		return "Saved scene as %s." % path
	if root.scene_file_path.is_empty():
		return _err("This scene has never been saved; pass a path.")
	var err := EditorInterface.save_scene()
	if err != OK:
		return _err("Save failed: " + error_string(err))
	return "Saved %s." % root.scene_file_path


func _add_child_undoable(parent: Node, node: Node, index: int, action: String) -> void:
	var root := _root()
	var ur := _undo()
	ur.create_action(action, UndoRedo.MERGE_DISABLE, root)
	ur.add_do_method(parent, "add_child", node, true)
	if index >= 0:
		ur.add_do_method(parent, "move_child", node, index)
	ur.add_do_method(node, "set_owner", root)
	ur.add_do_reference(node)
	ur.add_undo_method(parent, "remove_child", node)
	ur.commit_action()


func _t_add_node(a: Dictionary) -> Variant:
	if _root() == null:
		return _no_scene()
	var parent := _find(a.get("parent_path", "."))
	if parent == null:
		return _err("Parent node not found: %s" % a.get("parent_path", "."))
	var made = _instantiate_type(str(a.get("type", "")))
	if made is Dictionary:
		return made
	if not made is Node:
		if made is Object and not made is RefCounted:
			made.free()
		return _err("%s is not a Node type." % a.get("type"))
	var node: Node = made
	if a.has("name") and str(a.name) != "":
		node.name = str(a.name)
	_add_child_undoable(parent, node, int(a.get("index", -1)), "Claude: add %s" % node.name)
	var msg := "Added %s (%s) at %s." % [node.name, node.get_class(), _rel(node)]
	return msg + _props_after(node, a.get("properties", {}))


func _props_after(node: Node, props: Variant) -> String:
	if not props is Dictionary or props.is_empty():
		return ""
	var r := _apply_props_undoable(node, props, "Claude: set properties on %s" % node.name)
	var msg := ""
	if not r[0].is_empty():
		msg += "\nSet: " + "; ".join(r[0])
	if not r[1].is_empty():
		msg += "\nProperty errors: " + "; ".join(r[1])
	return msg


func _t_instantiate_scene(a: Dictionary) -> Variant:
	if _root() == null:
		return _no_scene()
	var parent := _find(a.get("parent_path", "."))
	if parent == null:
		return _err("Parent node not found: %s" % a.get("parent_path", "."))
	var scene_path := str(a.get("scene_path", ""))
	var packed = load(scene_path) if ResourceLoader.exists(scene_path) else null
	if not packed is PackedScene:
		return _err("Not a scene: " + scene_path)
	if _root().scene_file_path == scene_path:
		return _err("A scene can't contain an instance of itself.")
	var node: Node = (packed as PackedScene).instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
	if a.has("name") and str(a.name) != "":
		node.name = str(a.name)
	_add_child_undoable(parent, node, -1, "Claude: instance %s" % scene_path.get_file())
	return "Instanced %s as %s." % [scene_path, _rel(node)] + _props_after(node, a.get("properties", {}))


func _t_remove_node(a: Dictionary) -> Variant:
	var root := _root()
	if root == null:
		return _no_scene()
	var node := _find(a.get("node_path", ""))
	if node == null:
		return _err("Node not found: %s" % a.get("node_path", ""))
	if node == root:
		return _err("Can't remove the scene root.")
	var parent := node.get_parent()
	var owned := _owned(node, root)
	var path := _rel(node)
	var ur := _undo()
	ur.create_action("Claude: remove %s" % node.name, UndoRedo.MERGE_DISABLE, root)
	ur.add_do_method(parent, "remove_child", node)
	ur.add_undo_method(parent, "add_child", node, true)
	ur.add_undo_method(parent, "move_child", node, node.get_index())
	for n in owned:
		ur.add_undo_method(n, "set_owner", root)
	ur.add_undo_reference(node)
	ur.commit_action()
	return "Removed %s." % path


func _t_move_node(a: Dictionary) -> Variant:
	var root := _root()
	if root == null:
		return _no_scene()
	var node := _find(a.get("node_path", ""))
	if node == null or node == root:
		return _err("Node not found (or is the root): %s" % a.get("node_path", ""))
	var old_parent := node.get_parent()
	var new_parent := _find(a.get("new_parent_path", _rel(old_parent)))
	if new_parent == null:
		return _err("New parent not found: %s" % a.get("new_parent_path"))
	if new_parent == node or node.is_ancestor_of(new_parent):
		return _err("Can't move a node under itself.")
	var index := int(a.get("index", -1))
	var owned := _owned(node, root)
	var ur := _undo()
	ur.create_action("Claude: move %s" % node.name, UndoRedo.MERGE_DISABLE, root)
	if new_parent == old_parent:
		ur.add_do_method(old_parent, "move_child", node, index)
		ur.add_undo_method(old_parent, "move_child", node, node.get_index())
	else:
		ur.add_do_method(old_parent, "remove_child", node)
		ur.add_do_method(new_parent, "add_child", node, true)
		if index >= 0:
			ur.add_do_method(new_parent, "move_child", node, index)
		ur.add_undo_method(new_parent, "remove_child", node)
		ur.add_undo_method(old_parent, "add_child", node, true)
		ur.add_undo_method(old_parent, "move_child", node, node.get_index())
		for n in owned:
			ur.add_do_method(n, "set_owner", root)
			ur.add_undo_method(n, "set_owner", root)
	ur.commit_action()
	return "Moved to %s." % _rel(node)


func _t_set_node_properties(a: Dictionary) -> Variant:
	if _root() == null:
		return _no_scene()
	var node := _find(a.get("node_path", ""))
	if node == null:
		return _err("Node not found: %s" % a.get("node_path", ""))
	var props = a.get("properties", {})
	if not props is Dictionary or props.is_empty():
		return _err("properties must be a non-empty object")
	var r := _apply_props_undoable(node, props, "Claude: set properties on %s" % node.name)
	var msg := "Node %s:" % _rel(node)
	if not r[0].is_empty():
		msg += "\nSet: " + "; ".join(r[0])
	if not r[1].is_empty():
		return {"content": [{"type": "text", "text": msg + "\nErrors: " + "; ".join(r[1])}], "is_error": r[0].is_empty()}
	return msg


func _t_get_node_properties(a: Dictionary) -> Variant:
	if _root() == null:
		return _no_scene()
	var node := _find(a.get("node_path", ""))
	if node == null:
		return _err("Node not found: %s" % a.get("node_path", ""))
	var filter := str(a.get("filter", "")).to_lower()
	var out: PackedStringArray = ["%s (%s)" % [_rel(node), node.get_class()]]
	var section := ""
	for p in node.get_property_list():
		var usage: int = p.usage
		if usage & PROPERTY_USAGE_CATEGORY:
			section = p.name
			continue
		if not (usage & PROPERTY_USAGE_EDITOR) or usage & (PROPERTY_USAGE_GROUP | PROPERTY_USAGE_SUBGROUP):
			continue
		if filter != "" and not filter in str(p.name).to_lower():
			continue
		var type_name := type_string(p.type) if p.type != TYPE_OBJECT else str(p.get("class_name", "Object"))
		if p.hint == PROPERTY_HINT_ENUM:
			type_name += " enum{%s}" % p.hint_string
		out.append("%s: %s = %s   [%s]" % [p.name, type_name, _fmt(node.get(p.name)), section])
	return "\n".join(out)


func _t_attach_script(a: Dictionary) -> Variant:
	if _root() == null:
		return _no_scene()
	var node := _find(a.get("node_path", ""))
	if node == null:
		return _err("Node not found: %s" % a.get("node_path", ""))
	var path := str(a.get("script_path", ""))
	var note := ""
	if a.has("content"):
		var w = _t_write_file({"path": path, "content": a.content})
		if w is Dictionary:
			return w
		note = str(w) + " "
	var scr = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REUSE) if FileAccess.file_exists(path) else null
	if not scr is Script:
		return _err(note + "Could not load script " + path)
	if scr is GDScript:
		var errors := _parse_check(path)
		if not errors.is_empty():
			return _err(note + "Script %s has errors; fix them before attaching:\n%s" % [path, errors])
	var ur := _undo()
	ur.create_action("Claude: attach script to %s" % node.name, UndoRedo.MERGE_DISABLE, _root())
	ur.add_do_method(node, "set_script", scr)
	ur.add_undo_method(node, "set_script", node.get_script())
	ur.add_do_reference(scr)
	ur.commit_action()
	return note + "Attached %s to %s." % [path, _rel(node)]


func _t_connect_signal(a: Dictionary) -> Variant:
	if _root() == null:
		return _no_scene()
	var src := _find(a.get("source_path", ""))
	var dst := _find(a.get("target_path", ""))
	if src == null:
		return _err("Source node not found: %s" % a.get("source_path"))
	if dst == null:
		return _err("Target node not found: %s" % a.get("target_path"))
	var sig := str(a.get("signal", ""))
	var method := str(a.get("method", ""))
	if not src.has_signal(sig):
		var names := src.get_signal_list().map(func(s): return s.name)
		return _err("%s has no signal '%s'. Signals: %s" % [src.get_class(), sig, ", ".join(names)])
	var callable := Callable(dst, method)
	if src.is_connected(sig, callable):
		return "Already connected."
	var ur := _undo()
	ur.create_action("Claude: connect %s" % sig, UndoRedo.MERGE_DISABLE, _root())
	ur.add_do_method(src, "connect", sig, callable, CONNECT_PERSIST)
	ur.add_undo_method(src, "disconnect", sig, callable)
	ur.commit_action()
	var msg := "Connected %s.%s -> %s.%s()." % [_rel(src), sig, _rel(dst), method]
	if not dst.has_method(method):
		msg += " Note: %s has no method '%s' yet; add it to its script." % [_rel(dst), method]
	return msg


func _t_get_class_info(a: Dictionary) -> Variant:
	var cname := str(a.get("class_name", ""))
	var inherited := bool(a.get("include_inherited", false))
	var out: PackedStringArray = []
	for g in ProjectSettings.get_global_class_list():
		if g["class"] == cname:
			var scr: Script = load(g.path)
			out.append("%s (script class, %s) extends %s" % [cname, g.path, g.base])
			if scr:
				out.append("Properties: " + ", ".join(scr.get_script_property_list().filter(func(p): return p.usage & PROPERTY_USAGE_SCRIPT_VARIABLE).map(func(p): return "%s: %s" % [p.name, type_string(p.type)])))
				out.append("Methods: " + ", ".join(scr.get_script_method_list().map(func(m): return m.name)))
				out.append("Signals: " + ", ".join(scr.get_script_signal_list().map(func(s): return s.name)))
			cname = g.base
			out.append("")
			break
	if not ClassDB.class_exists(cname):
		if out.is_empty():
			return _err("Unknown class '%s'." % cname)
		return "\n".join(out)
	var chain: PackedStringArray = [cname]
	var parent := ClassDB.get_parent_class(cname)
	while parent != "":
		chain.append(parent)
		parent = ClassDB.get_parent_class(parent)
	out.append("Inheritance: " + " < ".join(chain))
	var props: PackedStringArray = []
	for p in ClassDB.class_get_property_list(cname, not inherited):
		if p.usage & (PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_GROUP | PROPERTY_USAGE_SUBGROUP):
			continue
		var tn := type_string(p.type) if p.type != TYPE_OBJECT else str(p.class_name)
		props.append("%s: %s" % [p.name, tn])
	out.append("Properties: " + ", ".join(props))
	var methods: PackedStringArray = []
	for m in ClassDB.class_get_method_list(cname, not inherited):
		if str(m.name).begins_with("_") and not (m.flags & METHOD_FLAG_VIRTUAL):
			continue
		var args: PackedStringArray = []
		for arg in m.args:
			args.append("%s: %s" % [arg.name, type_string(arg.type) if arg.type != TYPE_OBJECT else str(arg.class_name)])
		var ret: Dictionary = m.get("return", {})
		var rt := "void" if ret.is_empty() or (ret.type == TYPE_NIL and not (ret.usage & PROPERTY_USAGE_NIL_IS_VARIANT)) else (type_string(ret.type) if ret.type != TYPE_OBJECT else str(ret.class_name))
		methods.append("%s(%s) -> %s" % [m.name, ", ".join(args), rt])
	out.append("Methods:\n  " + "\n  ".join(methods))
	var sigs: PackedStringArray = []
	for s in ClassDB.class_get_signal_list(cname, not inherited):
		sigs.append("%s(%s)" % [s.name, ", ".join(s.args.map(func(x): return x.name))])
	out.append("Signals: " + ", ".join(sigs))
	var consts := ClassDB.class_get_integer_constant_list(cname, not inherited)
	if consts.size() and consts.size() < 80:
		out.append("Constants: " + ", ".join(consts))
	return "\n".join(out)


# --------------------------------------------------------------------------
# Tools: project settings
# --------------------------------------------------------------------------

func _t_set_project_setting(a: Dictionary) -> Variant:
	var name := str(a.get("name", ""))
	if name.is_empty():
		return _err("name is required")
	var value = a.get("value")
	if ProjectSettings.has_setting(name):
		var cur = ProjectSettings.get_setting(name)
		if cur != null:
			value = _coerce(value, typeof(cur))
			if value is Dictionary and value.has("error") and typeof(cur) != TYPE_DICTIONARY:
				return _err(value.error)
	ProjectSettings.set_setting(name, value)
	var err := ProjectSettings.save()
	if err != OK:
		return _err("Could not save project.godot: " + error_string(err))
	return "%s = %s (saved)." % [name, _fmt(value)]


func _t_add_input_action(a: Dictionary) -> Variant:
	var action := str(a.get("action", ""))
	if action.is_empty():
		return _err("action is required")
	var events: Array = []
	var errors: PackedStringArray = []
	for spec in a.get("events", []):
		var ev = _parse_event(str(spec))
		if ev is String:
			errors.append(ev)
		else:
			events.append(ev)
	if events.is_empty():
		return _err("No valid events. " + "; ".join(errors))
	ProjectSettings.set_setting("input/" + action, {"deadzone": float(a.get("deadzone", 0.5)), "events": events})
	var err := ProjectSettings.save()
	if err != OK:
		return _err("Could not save project.godot: " + error_string(err))
	var msg := "Input action '%s' saved with %d event(s). Note: the editor's Input Map tab refreshes after an editor restart, but the game sees it now." % [action, events.size()]
	if errors.size():
		msg += " Skipped: " + "; ".join(errors)
	return msg


func _parse_event(spec: String) -> Variant:
	var parts := spec.split(":")
	var kind := parts[0].strip_edges().to_lower()
	match kind:
		"key":
			if parts.size() < 2:
				return "'%s': missing key name" % spec
			var code := OS.find_keycode_from_string(parts[1].strip_edges())
			if code == KEY_NONE:
				return "'%s': unknown key" % spec
			var ev := InputEventKey.new()
			ev.physical_keycode = code
			return ev
		"mouse":
			var ev := InputEventMouseButton.new()
			ev.button_index = int(parts[1]) if parts.size() > 1 else MOUSE_BUTTON_LEFT
			return ev
		"joy_button":
			var ev := InputEventJoypadButton.new()
			ev.button_index = int(parts[1]) if parts.size() > 1 else 0
			return ev
		"joy_axis":
			var ev := InputEventJoypadMotion.new()
			ev.axis = int(parts[1]) if parts.size() > 1 else 0
			ev.axis_value = float(parts[2]) if parts.size() > 2 else 1.0
			return ev
	return "'%s': unknown event kind (use key:, mouse:, joy_button:, joy_axis:)" % spec


# --------------------------------------------------------------------------
# Tools: running & observing
# --------------------------------------------------------------------------

func _t_run_project(a: Dictionary) -> Variant:
	var scene := str(a.get("scene", "main"))
	if scene == "main":
		if str(ProjectSettings.get_setting("application/run/main_scene", "")).is_empty():
			return _err("No main scene set. Use set_project_setting application/run/main_scene, or run 'current'.")
		EditorInterface.play_main_scene()
	elif scene == "current":
		if _root() == null:
			return _no_scene()
		EditorInterface.play_current_scene()
	else:
		if not ResourceLoader.exists(scene):
			return _err("Scene not found: " + scene)
		EditorInterface.play_custom_scene(scene)
	return "Started the game (%s). Use read_game_log to see its output, stop_project to stop it." % scene


func _t_stop_project(_a: Dictionary) -> String:
	if not EditorInterface.is_playing_scene():
		return "The game isn't running."
	EditorInterface.stop_playing_scene()
	return "Stopped the game."


func _t_read_game_log(a: Dictionary) -> Variant:
	var path := str(ProjectSettings.get_setting("debug/file_logging/log_path", "user://logs/godot.log"))
	if not FileAccess.file_exists(path):
		return _err("No game log at %s yet. Run the game first (file logging must be enabled: debug/file_logging/enable_file_logging)." % path)
	var lines := FileAccess.get_file_as_string(path).split("\n")
	var n := int(a.get("lines", 100))
	var tail := lines.slice(maxi(0, lines.size() - n))
	return "%s (game %s):\n%s" % [path, "running" if EditorInterface.is_playing_scene() else "not running", "\n".join(tail)]


func _t_get_editor_log(a: Dictionary) -> Variant:
	if log_capture == null:
		return _err("Log capture isn't available.")
	var lines: PackedStringArray = log_capture.tail(int(a.get("lines", 100)))
	return "\n".join(lines) if lines.size() else "(no output yet)"


func _t_capture_viewport(a: Dictionary) -> Variant:
	var view := str(a.get("view", ""))
	if view == "":
		view = "3d" if EditorInterface.get_editor_main_screen().get_child_count() > 0 and _root() is Node3D else "2d"
		if _root() == null:
			view = "editor"
	var vp: Viewport
	match view:
		"2d":
			vp = EditorInterface.get_editor_viewport_2d()
		"3d":
			vp = EditorInterface.get_editor_viewport_3d(0)
		_:
			vp = EditorInterface.get_base_control().get_viewport()
	if vp == null:
		return _err("Viewport not available.")
	var img := vp.get_texture().get_image()
	if img == null or img.is_empty():
		return _err("Could not read the viewport image (is the editor window visible?).")
	var max_w := int(a.get("max_width", 1280))
	if img.get_width() > max_w:
		img.resize(max_w, int(img.get_height() * float(max_w) / img.get_width()), Image.INTERPOLATE_BILINEAR)
	var png := img.save_png_to_buffer()
	return {"content": [
		{"type": "text", "text": "%s view, %dx%d" % [view, img.get_width(), img.get_height()]},
		{"type": "image", "data": Marshalls.raw_to_base64(png), "mime": "image/png"}], "is_error": false}


func _t_execute_editor_script(a: Dictionary) -> Variant:
	var code := str(a.get("code", ""))
	if code.strip_edges().is_empty():
		return _err("code is empty")
	var body := PackedStringArray()
	for line in code.replace("\r\n", "\n").split("\n"):
		body.append("\t" + line)
	var src := "@tool\nextends RefCounted\n\nvar editor: EditorInterface\nvar plugin: EditorPlugin\n" \
		+ "var root: Node\nvar undo: EditorUndoRedoManager\n\nfunc run():\n" + "\n".join(body) + "\n\treturn null\n"
	var scr := GDScript.new()
	scr.source_code = src
	var err := scr.reload()
	if err != OK:
		return _err("The code didn't compile. In the errors below, line 10 is the first line of your code.")
	var inst = scr.new()
	inst.editor = EditorInterface
	inst.plugin = plugin
	inst.root = _root()
	inst.undo = _undo()
	var value = inst.run()
	if value == null:
		return "Done (returned null)."
	if value is Object:
		return "Returned: " + _fmt(value)
	var s: String = value if value is String else var_to_str(value)
	if s.length() > 20000:
		s = s.substr(0, 20000) + "\n... (truncated)"
	return "Returned: " + s

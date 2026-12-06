@tool
extends RefCounted
## Turns GDScript source into BBCode for a RichTextLabel, using the colors of
## the user's script editor theme (Editor Settings → Text Editor → Theme).

const KEYWORDS := ["and", "as", "await", "breakpoint", "class", "class_name", "const", "enum", "extends",
	"func", "in", "is", "not", "or", "preload", "self", "signal", "static", "super", "trait", "var", "void",
	"true", "false", "null", "PI", "TAU", "INF", "NAN", "yield", "abstract"]
const CONTROL_FLOW := ["break", "continue", "elif", "else", "for", "if", "match", "pass", "return", "when", "while"]
const GLOBAL_FUNCTIONS := ["abs", "absf", "absi", "assert", "ceil", "char", "clamp", "clampf", "clampi", "cos",
	"deg_to_rad", "floor", "instance_from_id", "is_instance_valid", "is_zero_approx", "len", "lerp", "lerpf",
	"load", "max", "maxf", "maxi", "min", "minf", "mini", "move_toward", "pow", "print", "print_rich",
	"printerr", "prints", "push_error", "push_warning", "rad_to_deg", "randf", "randf_range", "randi",
	"randi_range", "range", "round", "sign", "sin", "snapped", "sqrt", "str", "str_to_var", "tan",
	"type_string", "typeof", "var_to_str", "weakref", "wrapf", "wrapi", "is_equal_approx", "get_stack",
	"type_exists", "convert", "dict_to_inst", "inst_to_dict", "Color8", "ord", "randomize", "seed",
	"smoothstep", "inverse_lerp", "remap", "posmod", "fmod", "exp", "log", "atan2", "atan", "asin", "acos"]

const _PATTERN := "(?<doc>##[^\\n]*)|(?<comment>#[^\\n]*)" \
	+ "|(?<string>(?<prefix>[&^r]?)(?:\"\"\"[\\s\\S]*?(?:\"\"\"|$)|'''[\\s\\S]*?(?:'''|$)|\"(?:\\\\.|[^\"\\\\\\n])*\"?|'(?:\\\\.|[^'\\\\\\n])*'?))" \
	+ "|(?<noderef>[$%](?:\"[^\"\\n]*\"|[A-Za-z_][\\w/]*))" \
	+ "|(?<annotation>@[A-Za-z_]\\w*)" \
	+ "|(?<number>\\b(?:0x[0-9a-fA-F_]+|0b[01_]+|\\d[\\d_]*(?:\\.[\\d_]*)?(?:e[+-]?\\d+)?)\\b)" \
	+ "|(?<word>[A-Za-z_]\\w*)"

static var _re: RegEx
static var _colors := {}
static var _base_types := {}
static var _user_types := {}


## Read the editor's highlighting colors. Call again after the theme changes.
static func refresh() -> void:
	var es := EditorInterface.get_editor_settings()
	var hl := "text_editor/theme/highlighting/"
	var pick := func(key: String, fallback: Color) -> String:
		var c: Variant = es.get_setting(key) if es.has_setting(key) else null
		return ((c as Color) if c is Color else fallback).to_html(true)
	_colors = {
		"text": pick.call(hl + "text_color", Color(1, 1, 1, 0.8)),
		"symbol": pick.call(hl + "symbol_color", Color(0.67, 0.79, 1)),
		"keyword": pick.call(hl + "keyword_color", Color(1, 0.44, 0.52)),
		"control": pick.call(hl + "control_flow_keyword_color", Color(1, 0.55, 0.8)),
		"base_type": pick.call(hl + "base_type_color", Color(0.26, 1, 0.76)),
		"engine_type": pick.call(hl + "engine_type_color", Color(0.56, 1, 0.86)),
		"user_type": pick.call(hl + "user_type_color", Color(0.78, 1, 0.93)),
		"comment": pick.call(hl + "comment_color", Color(1, 1, 1, 0.5)),
		"doc": pick.call(hl + "doc_comment_color", Color(0.6, 0.7, 0.8, 0.8)),
		"string": pick.call(hl + "string_color", Color(1, 0.93, 0.63)),
		"number": pick.call(hl + "number_color", Color(0.63, 1, 0.88)),
		"function": pick.call(hl + "function_color", Color(0.34, 0.7, 1)),
		"member": pick.call(hl + "member_variable_color", Color(0.74, 0.88, 1)),
		"func_def": pick.call(hl + "gdscript/function_definition_color", Color(0.4, 0.9, 1)),
		"global_func": pick.call(hl + "gdscript/global_function_color", Color(0.64, 0.64, 0.96)),
		"node_path": pick.call(hl + "gdscript/node_path_color", Color(0.72, 0.6, 0.48)),
		"node_ref": pick.call(hl + "gdscript/node_reference_color", Color(0.39, 0.76, 0.35)),
		"annotation": pick.call(hl + "gdscript/annotation_color", Color(1, 0.7, 0.45)),
		"string_name": pick.call(hl + "gdscript/string_name_color", Color(1, 0.76, 0.65)),
		"background": pick.call(hl + "background_color", Color(0.1, 0.1, 0.1)),
	}
	_base_types = {"Variant": true, "void": true}
	for t in TYPE_MAX:
		_base_types[type_string(t)] = true
	_user_types = {}
	for g in ProjectSettings.get_global_class_list():
		_user_types[str(g["class"])] = true


static func color(name: String) -> String:
	if _colors.is_empty():
		refresh()
	return _colors.get(name, "ffffffcc")


## Highlight GDScript. Returns BBCode; set a monospace font on the label.
static func highlight(code: String) -> String:
	if _colors.is_empty():
		refresh()
	if _re == null:
		_re = RegEx.create_from_string(_PATTERN)
	var out := PackedStringArray()
	var pos := 0
	var prev_word := ""
	for m in _re.search_all(code):
		if m.get_start() > pos:
			out.append(_wrap("symbol", code.substr(pos, m.get_start() - pos)))
		var text := m.get_string()
		var kind := ""
		if m.get_string("doc") != "":
			kind = "doc"
		elif m.get_string("comment") != "":
			kind = "comment"
		elif m.get_string("string") != "":
			var prefix := m.get_string("prefix")
			kind = "string_name" if prefix == "&" else ("node_path" if prefix == "^" else "string")
		elif m.get_string("noderef") != "":
			kind = "node_ref"
		elif m.get_string("annotation") != "":
			kind = "annotation"
		elif m.get_string("number") != "":
			kind = "number"
		else:
			kind = _word_kind(text, code, m.get_start(), m.get_end(), prev_word)
			prev_word = text
		if m.get_string("word") == "":
			prev_word = ""
		out.append(_wrap(kind, text))
		pos = m.get_end()
	if pos < code.length():
		out.append(_wrap("symbol", code.substr(pos)))
	return "".join(out)


static func _word_kind(word: String, code: String, start: int, end: int, prev_word: String) -> String:
	if prev_word == "func":
		return "func_def"
	if word in CONTROL_FLOW:
		return "control"
	if word in KEYWORDS:
		return "keyword"
	if _base_types.has(word):
		return "base_type"
	var after := end
	while after < code.length() and code[after] == " ":
		after += 1
	var is_call := after < code.length() and code[after] == "("
	var before := start - 1
	var after_dot := before >= 0 and code[before] == "."
	if ClassDB.class_exists(word) and not after_dot:
		return "engine_type"
	if _user_types.has(word) and not after_dot:
		return "user_type"
	if is_call:
		return "global_func" if (not after_dot and word in GLOBAL_FUNCTIONS) else "function"
	if after_dot:
		return "member"
	return "text"


static func _wrap(kind: String, text: String) -> String:
	if text.is_empty():
		return ""
	return "[color=#%s]%s[/color]" % [color(kind), text.replace("[", "[lb]")]

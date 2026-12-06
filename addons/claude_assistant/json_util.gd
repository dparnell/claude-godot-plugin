@tool
extends RefCounted
## JSON helpers.
##
## Godot parses every JSON number as a float, and JSON.stringify() then writes
## 3 back out as "3.0". Content returned by the Claude API (tool inputs,
## thinking signatures, ...) is sent back on every turn, so stringify() here
## writes whole floats as integers to keep that history exactly as received.


static func stringify(value: Variant) -> String:
	var parts := PackedStringArray()
	_write(value, parts)
	return "".join(parts)


static var _ctrl_re: RegEx


## JSON string literal. Godot's JSON.stringify leaves some control characters
## (e.g. ESC) unescaped, which strict parsers reject.
static func quote(s: String) -> String:
	var q := JSON.stringify(s)
	if _ctrl_re == null:
		_ctrl_re = RegEx.create_from_string("[\\x{00}-\\x{1f}\\x{7f}]")
	var matches := _ctrl_re.search_all(q)
	if matches.is_empty():
		return q
	var parts := PackedStringArray()
	var last := 0
	for m in matches:
		parts.append(q.substr(last, m.get_start() - last))
		parts.append("\\u%04x" % q.unicode_at(m.get_start()))
		last = m.get_end()
	parts.append(q.substr(last))
	return "".join(parts)


static func _write(value: Variant, out: PackedStringArray) -> void:
	match typeof(value):
		TYPE_NIL:
			out.append("null")
		TYPE_BOOL:
			out.append("true" if value else "false")
		TYPE_INT:
			out.append(str(value))
		TYPE_FLOAT:
			var f: float = value
			if is_nan(f) or is_inf(f):
				out.append("null")
			elif f == floorf(f) and absf(f) < 9007199254740992.0:
				out.append(str(int(f)))
			else:
				out.append(JSON.stringify(f, "", false, true))
		TYPE_STRING, TYPE_STRING_NAME, TYPE_NODE_PATH:
			out.append(quote(str(value)))
		TYPE_DICTIONARY:
			out.append("{")
			var first := true
			for key in value:
				if not first:
					out.append(",")
				first = false
				out.append(quote(str(key)))
				out.append(":")
				_write(value[key], out)
			out.append("}")
		TYPE_ARRAY, TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, \
		TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY:
			out.append("[")
			var first := true
			for item in value:
				if not first:
					out.append(",")
				first = false
				_write(item, out)
			out.append("]")
		_:
			out.append(JSON.stringify(var_to_str(value)))

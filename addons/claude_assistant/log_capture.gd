@tool
extends Logger
## Keeps a ring buffer of recent editor output and errors so tools can show
## Claude real error messages (parse errors, push_error, print output, ...).
## Loggers can be called from any thread, so access is guarded by a mutex.

const MAX_LINES := 2000

var _mutex := Mutex.new()
var _lines: PackedStringArray = []
var _serial := 0  # total number of lines ever written
var _ansi: RegEx  # strips terminal color codes (print_rich)


func _log_message(message: String, error: bool) -> void:
	_add(("[stderr] " if error else "") + message.strip_edges(false, true))


func _log_error(function: String, file: String, line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
	var kind := "ERROR"
	match error_type:
		ERROR_TYPE_WARNING:
			kind = "WARNING"
		ERROR_TYPE_SCRIPT:
			kind = "SCRIPT ERROR"
		ERROR_TYPE_SHADER:
			kind = "SHADER ERROR"
	var text := code if rationale.is_empty() else "%s (%s)" % [rationale, code]
	_add("%s: %s\n   at: %s (%s:%d)" % [kind, text, function, file, line])


func _add(text: String) -> void:
	if "\u001b" in text:
		_mutex.lock()
		if _ansi == null:
			_ansi = RegEx.create_from_string("\u001b\\[[0-9;]*[A-Za-z]")
		_mutex.unlock()
		text = _ansi.sub(text, "", true)
	# Skip blank lines and editor progress-bar lines ("[ 20% ] save | ...").
	if text.strip_edges().is_empty():
		return
	if text.begins_with("[") and ("% ]" in text.substr(0, 12) or text.begins_with("[ DONE ]")):
		return
	_mutex.lock()
	_lines.append(text)
	_serial += 1
	if _lines.size() > MAX_LINES:
		_lines = _lines.slice(_lines.size() - MAX_LINES)
	_mutex.unlock()


## Marker for since(): the number of lines written so far.
func mark() -> int:
	_mutex.lock()
	var s := _serial
	_mutex.unlock()
	return s


## Lines written after a mark() call.
func since(marker: int) -> PackedStringArray:
	_mutex.lock()
	var count := mini(_serial - marker, _lines.size())
	var out := _lines.slice(_lines.size() - count) if count > 0 else PackedStringArray()
	_mutex.unlock()
	return out


func tail(count: int) -> PackedStringArray:
	_mutex.lock()
	var out := _lines.slice(maxi(0, _lines.size() - count))
	_mutex.unlock()
	return out

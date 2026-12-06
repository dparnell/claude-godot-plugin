@tool
extends RefCounted
## Agent Client Protocol (ACP) client: runs an ACP agent (by default Claude Code
## through @agentclientprotocol/claude-agent-acp) as a child process and talks
## JSON-RPC to it over stdio, one JSON message per line.
## Call poll() every frame from the main thread.

const JsonUtil := preload("json_util.gd")

## A notification from the agent (session/update, ...).
signal notified(method: String, params: Dictionary)
## A request from the agent the owner must answer with respond()/respond_error().
signal requested(id: Variant, method: String, params: Dictionary)
## The agent process ended (or could not start).
signal exited(reason: String)
## A line the agent wrote to stderr.
signal stderr_line(text: String)

var pid := -1
var _io: FileAccess
var _err: FileAccess
var _out_buf := PackedByteArray()
var _err_buf := PackedByteArray()
var _next_id := 1
var _pending := {}  # id (int) -> Callable(result: Variant, error: Variant)


func is_running() -> bool:
	return pid > 0 and OS.is_process_running(pid)


## Start the agent. `command` is a shell command line, e.g. "npx -y @agentclientprotocol/claude-agent-acp".
func start(command: String) -> Error:
	stop()
	var info: Dictionary
	if OS.get_name() == "Windows":
		# cmd.exe resolves npx.cmd and friends from PATH.
		info = OS.execute_with_pipe("cmd.exe", ["/d", "/s", "/c", command], false)
	else:
		# A login shell picks up PATH entries from version managers (nvm, ...).
		info = OS.execute_with_pipe("/bin/sh", ["-lc", "exec " + command], false)
	if info.is_empty():
		return ERR_CANT_FORK
	pid = int(info.pid)
	_io = info.stdio
	_err = info.stderr
	_out_buf.clear()
	_err_buf.clear()
	return OK


func stop() -> void:
	var p := pid
	pid = -1
	if _io:
		_io.close()  # agents exit when stdin closes
	_io = null
	_err = null
	if p > 0 and OS.is_process_running(p):
		if OS.get_name() == "Windows":
			# Kill the whole tree: cmd.exe -> node -> claude.
			OS.execute("taskkill", ["/T", "/F", "/PID", str(p)])
		else:
			OS.kill(p)
	_fail_pending("The agent stopped.")


## Send a request. `callback` receives (result, error); error is null on success.
func request(method: String, params: Dictionary, callback: Callable) -> void:
	var id := _next_id
	_next_id += 1
	_pending[id] = callback
	if not _send({"jsonrpc": "2.0", "id": id, "method": method, "params": params}):
		_pending.erase(id)
		callback.call(null, {"code": -1, "message": "The agent isn't running."})


func notify(method: String, params: Dictionary) -> void:
	_send({"jsonrpc": "2.0", "method": method, "params": params})


func respond(id: Variant, result: Variant) -> void:
	_send({"jsonrpc": "2.0", "id": id, "result": result})


func respond_error(id: Variant, code: int, message: String) -> void:
	_send({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})


func _send(msg: Dictionary) -> bool:
	if _io == null or not is_running():
		return false
	_io.store_buffer((JsonUtil.stringify(msg) + "\n").to_utf8_buffer())
	_io.flush()
	return true


func poll() -> void:
	if pid <= 0:
		return
	if _err:
		var e := _err.get_buffer(65536)
		if e.size() > 0:
			_err_buf.append_array(e)
			for line in _take_lines("_err_buf"):
				stderr_line.emit(line)
	if _io:
		var chunk := _io.get_buffer(1 << 20)
		if chunk.size() > 0:
			_out_buf.append_array(chunk)
			for line in _take_lines("_out_buf"):
				_dispatch(line)
	if pid > 0 and not OS.is_process_running(pid):
		var code := OS.get_process_exit_code(pid)
		pid = -1
		_io = null
		_err = null
		_fail_pending("The agent exited (code %d)." % code)
		exited.emit("The agent exited (code %d)." % code)


## Remove complete lines from the named buffer member and return them.
## (Packed arrays are copied on write, so the member is reassigned by name.)
func _take_lines(member: String) -> PackedStringArray:
	var buf: PackedByteArray = get(member)
	var lines := PackedStringArray()
	var start := 0
	var i := buf.find(10)
	while i >= 0:
		var line := buf.slice(start, i).get_string_from_utf8().strip_edges()
		if not line.is_empty():
			lines.append(line)
		start = i + 1
		i = buf.find(10, start)
	if start > 0:
		set(member, buf.slice(start))
	return lines


func _dispatch(line: String) -> void:
	var msg = JSON.parse_string(line)
	if not msg is Dictionary:
		stderr_line.emit("(non-JSON output) " + line)
		return
	if msg.has("method"):
		var params: Dictionary = msg.params if msg.get("params") is Dictionary else {}
		if msg.has("id"):
			requested.emit(msg.id, str(msg.method), params)
		else:
			notified.emit(str(msg.method), params)
	elif msg.has("id"):
		var id := int(msg.id) if (msg.id is float or msg.id is int) else -1
		if _pending.has(id):
			var cb: Callable = _pending[id]
			_pending.erase(id)
			cb.call(msg.get("result"), msg.get("error"))


func _fail_pending(message: String) -> void:
	var pending := _pending
	_pending = {}
	for id in pending:
		(pending[id] as Callable).call(null, {"code": -1, "message": message})

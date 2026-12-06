@tool
extends RefCounted
## A minimal MCP server (Streamable HTTP transport, JSON responses) running inside
## the editor, so Claude Code can use the editor toolset:
##     claude mcp add --transport http godot http://127.0.0.1:6550/mcp
## Listens on 127.0.0.1 only. Requests carrying a non-local Origin header are
## refused, so web pages in a browser can't drive the editor.

const JsonUtil := preload("json_util.gd")
const PROTOCOL_VERSIONS := ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
const MAX_REQUEST_BYTES := 8 * 1024 * 1024
const REQUEST_TIMEOUT_MS := 15000

signal tool_called(tool_name: String, is_error: bool)

var tools  # tools.gd
var instructions := ""
var port := 0

var _server := TCPServer.new()
var _clients: Array[Dictionary] = []


func _init(p_tools) -> void:
	tools = p_tools


func start(p_port: int) -> Error:
	stop()
	var err := _server.listen(p_port, "127.0.0.1")
	if err == OK:
		port = p_port
	return err


func stop() -> void:
	for c in _clients:
		(c.peer as StreamPeerTCP).disconnect_from_host()
	_clients.clear()
	if _server.is_listening():
		_server.stop()
	port = 0


func is_listening() -> bool:
	return _server.is_listening()


## Call every frame from the main thread.
func poll() -> void:
	if not _server.is_listening():
		return
	while _server.is_connection_available():
		var peer := _server.take_connection()
		if peer:
			_clients.append({"peer": peer, "buf": PackedByteArray(), "t": Time.get_ticks_msec()})
	for c in _clients.duplicate():
		var peer: StreamPeerTCP = c.peer
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			_clients.erase(c)
			continue
		var avail := peer.get_available_bytes()
		if avail > 0:
			var r := peer.get_partial_data(avail)
			if r[0] == OK:
				c.buf.append_array(r[1])
		var req := _parse_request(c.buf)
		if req.is_empty():
			if Time.get_ticks_msec() - int(c.t) > REQUEST_TIMEOUT_MS:
				peer.disconnect_from_host()
				_clients.erase(c)
			continue
		_clients.erase(c)
		_handle(peer, req)
		peer.disconnect_from_host()


## Returns {} while the request is incomplete.
func _parse_request(buf: PackedByteArray) -> Dictionary:
	var size := buf.size()
	var header_end := -1
	for i in range(maxi(0, size - 3)):
		if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
			header_end = i
			break
	if header_end < 0:
		if size > 65536:
			return {"bad": "headers too large"}
		return {}
	var head := buf.slice(0, header_end).get_string_from_utf8().split("\r\n")
	var request_line := head[0].split(" ")
	if request_line.size() < 2:
		return {"bad": "malformed request line"}
	var headers := {}
	for i in range(1, head.size()):
		var colon := head[i].find(":")
		if colon > 0:
			headers[head[i].substr(0, colon).strip_edges().to_lower()] = head[i].substr(colon + 1).strip_edges()
	var length := int(headers.get("content-length", "0"))
	if length > MAX_REQUEST_BYTES:
		return {"bad": "request too large"}
	var body_start := header_end + 4
	if size < body_start + length:
		return {}
	return {
		"method": request_line[0].to_upper(),
		"path": request_line[1].split("?")[0],
		"headers": headers,
		"body": buf.slice(body_start, body_start + length).get_string_from_utf8(),
	}


func _send(peer: StreamPeerTCP, status: String, body: String = "", content_type: String = "application/json",
		extra_headers: PackedStringArray = []) -> void:
	var bytes := body.to_utf8_buffer()
	var head := "HTTP/1.1 %s\r\nContent-Length: %d\r\nConnection: close\r\n" % [status, bytes.size()]
	if not body.is_empty():
		head += "Content-Type: %s\r\n" % content_type
	for h in extra_headers:
		head += h + "\r\n"
	peer.put_data((head + "\r\n").to_utf8_buffer())
	if bytes.size() > 0:
		peer.put_data(bytes)


func _origin_allowed(origin: String) -> bool:
	if origin.is_empty() or origin == "null":
		return origin.is_empty()
	for prefix in ["http://localhost", "http://127.0.0.1", "https://localhost", "https://127.0.0.1"]:
		if origin == prefix or origin.begins_with(prefix + ":") or origin.begins_with(prefix + "/"):
			return true
	return false


func _handle(peer: StreamPeerTCP, req: Dictionary) -> void:
	if req.has("bad"):
		_send(peer, "400 Bad Request", JsonUtil.stringify({"error": req.bad}))
		return
	if not _origin_allowed(str(req.headers.get("origin", ""))):
		_send(peer, "403 Forbidden", JsonUtil.stringify({"error": "origin not allowed"}))
		return
	if req.path != "/mcp" and req.path != "/":
		_send(peer, "404 Not Found", JsonUtil.stringify({"error": "use /mcp"}))
		return
	if req.method != "POST":
		# No server-initiated SSE stream; the spec allows 405 here.
		_send(peer, "405 Method Not Allowed", "", "", ["Allow: POST"])
		return
	var parsed = JSON.parse_string(req.body)
	if parsed == null:
		_send(peer, "400 Bad Request", JsonUtil.stringify(_rpc_error(null, -32700, "Parse error")))
		return
	var responses: Array = []
	var batch: bool = parsed is Array
	for msg in (parsed if batch else [parsed]):
		var r = _rpc(msg)
		if r != null:
			responses.append(r)
	if responses.is_empty():
		_send(peer, "202 Accepted")
	else:
		_send(peer, "200 OK", JsonUtil.stringify(responses if batch else responses[0]))


func _rpc_error(id: Variant, code: int, message: String) -> Dictionary:
	return {"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}


func _rpc(msg: Variant) -> Variant:
	if not msg is Dictionary or not msg.has("method"):
		# A response from the client, or junk: nothing to answer.
		return null if msg is Dictionary else _rpc_error(null, -32600, "Invalid request")
	var has_id: bool = msg.has("id")
	var id = msg.get("id")
	var params: Dictionary = msg.get("params", {}) if msg.get("params") is Dictionary else {}
	var result: Variant = null
	match str(msg.method):
		"initialize":
			var requested := str(params.get("protocolVersion", PROTOCOL_VERSIONS[0]))
			result = {
				"protocolVersion": requested if requested in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
				"capabilities": {"tools": {"listChanged": false}},
				"serverInfo": {"name": "godot-editor", "title": "Godot Editor (Claude Assistant)", "version": "1.0.0"},
				"instructions": instructions,
			}
		"ping":
			result = {}
		"tools/list":
			var list: Array = []
			for d in tools.definitions():
				list.append({"name": d.name, "description": d.description, "inputSchema": d.input_schema})
			result = {"tools": list}
		"tools/call":
			var tool_name := str(params.get("name", ""))
			var res: Dictionary = tools.execute(tool_name, params.get("arguments", {}))
			var content: Array = []
			for block in res.content:
				if block.type == "image":
					content.append({"type": "image", "data": block.data, "mimeType": block.mime})
				else:
					content.append({"type": "text", "text": block.text})
			result = {"content": content, "isError": res.is_error}
			tool_called.emit(tool_name, res.is_error)
		_:
			if not has_id:
				return null  # notifications/initialized, notifications/cancelled, ...
			return _rpc_error(id, -32601, "Method not found: " + str(msg.method))
	if not has_id:
		return null
	return {"jsonrpc": "2.0", "id": id, "result": result}

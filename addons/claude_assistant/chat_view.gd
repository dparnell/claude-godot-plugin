@tool
extends ScrollContainer
## The conversation view in the Claude dock: message cards, live tool rows with
## spinners, a "thinking" indicator, plan checklists, and Markdown rendering with
## GDScript syntax highlighting. Styled from the editor theme.

const Highlighter := preload("gdscript_highlighter.gd")

## Emitted when what the transcript shows has changed (for saving it).
signal transcript_changed

const CLAUDE_COLOR := Color("d97757")
const STREAM_REFRESH_SEC := 0.06
const SPIN_FRAME_SEC := 0.09
const GDSCRIPT_LANGS := ["gdscript", "gd", "godot", "gdshader"]
const IMAGE_EXTS := ["png", "jpg", "jpeg", "webp", "svg", "bmp", "tga"]
const IMAGE_MAX_HEIGHT := 260.0  # display height cap, before editor scale
const IMAGE_MIN_HEIGHT := 72.0  # small images are enlarged toward this
const IMAGE_MAX_SIZE := 1024  # larger images are scaled down to this
const IMAGE_MAX_BYTES := 32 * 1024 * 1024
const LOG_MAX_OPS := 400  # transcript entries kept for saving
const LOG_IMAGE_SIZE := 512  # saved images are scaled down to this
const KIND_ICONS := {
	"read": "Load", "edit": "Edit", "delete": "Remove", "move": "MoveRight", "search": "Search",
	"execute": "Terminal", "think": "Help", "fetch": "ExternalLink", "switch_mode": "Reload", "other": "Tools",
}

var _t: Theme
var _scale := 1.0
var _accent := Color(0.34, 0.62, 1)
var _base := Color(0.16, 0.16, 0.16)
var _font_color := Color(1, 1, 1, 0.8)
var _success := Color(0.45, 0.95, 0.5)
var _error := Color(1, 0.47, 0.42)
var _warning := Color(0.83, 0.78, 0.62)
var _mono: Font
var _mono_size := 14
var _code_bg := Color(0.1, 0.1, 0.1)

var _list: VBoxContainer
var _follow := true

var _stream_box: VBoxContainer  # body of the message being streamed
var _stream_text := ""
var _stream_id: Variant = null
var _stream_dirty := false
var _stream_timer := 0.0

var _tools := {}  # toolCallId -> {row, status_icon, title, detail}
var _spinners: Array[TextureRect] = []
var _spin_frames: Array[Texture2D] = []
var _spin_index := 0
var _spin_timer := 0.0

var _thinking: Control
var _thinking_label: Label
var _thinking_tween: Tween
var _plan_box: VBoxContainer

# The transcript as a list of replayable entries ("ops"), so it can be saved
# and shown again after an editor restart.
var _log: Array = []
var _log_tools := {}  # toolCallId -> its op in _log
var _log_plan := {}  # the op of the current plan box
var _replaying := false


func _ready() -> void:
	horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	_read_theme()
	_list = VBoxContainer.new()
	_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_list.add_theme_constant_override("separation", int(8 * _scale))
	add_child(_list)
	get_v_scroll_bar().value_changed.connect(_on_scrolled)
	get_v_scroll_bar().changed.connect(_on_scroll_range_changed)


func _read_theme() -> void:
	_t = EditorInterface.get_editor_theme()
	_scale = EditorInterface.get_editor_scale()
	_accent = _t.get_color("accent_color", "Editor")
	_base = _t.get_color("base_color", "Editor")
	_font_color = _t.get_color("font_color", "Editor")
	_success = _t.get_color("success_color", "Editor")
	_error = _t.get_color("error_color", "Editor")
	_warning = _t.get_color("warning_color", "Editor")
	_mono = _t.get_font("source", "EditorFonts")
	_mono_size = _t.get_font_size("source_size", "EditorFonts")
	Highlighter.refresh()
	_code_bg = Color("#" + Highlighter.color("background"))
	_spin_frames.clear()
	for i in range(1, 9):
		_spin_frames.append(_icon("Progress%d" % i))


func _icon(icon_name: String) -> Texture2D:
	return _t.get_icon(icon_name, "EditorIcons") if _t.has_icon(icon_name, "EditorIcons") else _t.get_icon("Node", "EditorIcons")


func _process(delta: float) -> void:
	_spin_timer += delta
	if _spin_timer >= SPIN_FRAME_SEC and not _spinners.is_empty():
		_spin_timer = 0.0
		_spin_index = (_spin_index + 1) % _spin_frames.size()
		var live: Array[TextureRect] = []
		for s in _spinners:
			if is_instance_valid(s) and s.is_inside_tree():
				s.texture = _spin_frames[_spin_index]
				live.append(s)
		_spinners = live
	if _stream_dirty:
		_stream_timer += delta
		if _stream_timer >= STREAM_REFRESH_SEC:
			_render_stream(true)


func is_animating() -> bool:
	return not _spinners.is_empty() or _stream_dirty


# --------------------------------------------------------------------------
# Public API
# --------------------------------------------------------------------------

func clear() -> void:
	for c in _list.get_children():
		_list.remove_child(c)
		c.queue_free()
	_tools.clear()
	_spinners.clear()
	_stream_box = null
	_stream_text = ""
	_thinking = null
	_plan_box = null
	_follow = true
	_log.clear()
	_log_tools.clear()
	_log_plan = {}
	transcript_changed.emit()


func add_banner(title: String, body_bbcode: String) -> void:
	var box := _card(_accent, title, "GDScript", 0.06)
	box.add_child(_rtl(body_bbcode, true))
	_add(box.get_meta("card"))


func add_user(text: String, images: Array = []) -> void:
	end_stream()
	var box := _card(_accent, "You", "", 0.14)
	if not text.is_empty():
		box.add_child(_rtl(_inline_markdown(text), true))
	if not images.is_empty():
		var strip := HFlowContainer.new()
		strip.add_theme_constant_override("h_separation", int(6 * _scale))
		strip.add_theme_constant_override("v_separation", int(6 * _scale))
		for img: Image in images:
			var rect := TextureRect.new()
			rect.texture = ImageTexture.create_from_image(img)
			rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
			if maxi(img.get_width(), img.get_height()) <= 128:
				rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
			var h := minf(120.0, maxf(48.0, float(img.get_height()))) * _scale
			rect.custom_minimum_size = Vector2(h * img.get_width() / maxf(img.get_height(), 1.0), h)
			rect.custom_minimum_size.x = minf(rect.custom_minimum_size.x, 220 * _scale)
			rect.tooltip_text = "%d×%d" % [img.get_width(), img.get_height()]
			strip.add_child(rect)
		box.add_child(strip)
	_add(box.get_meta("card"))
	_follow = true
	var saved: Array = []
	for img: Image in images:
		saved.append(_encode_image(img))
	_record({"op": "user", "text": text, "images": saved})


## Append streamed text to Claude's current message.
func stream_append(text: String, message_id: Variant = null) -> void:
	if _stream_box != null and message_id != null and _stream_id != null and message_id != _stream_id:
		end_stream()
	if _stream_box == null:
		set_thinking(false)
		_stream_box = _card(CLAUDE_COLOR, "Claude", "", 0.05)
		_add(_stream_box.get_meta("card"))
		_stream_text = ""
	_stream_id = message_id
	_stream_text += text
	_stream_dirty = true


func streamed_text() -> String:
	return _stream_text


## Finish the current streamed message (renders it without the cursor).
func end_stream() -> void:
	if _stream_box == null:
		return
	_render_stream(false)
	if _stream_text.strip_edges().is_empty() and is_instance_valid(_stream_box):
		var card: Control = _stream_box.get_meta("card")
		card.queue_free()
	else:
		_record({"op": "claude", "text": _stream_text})
	_stream_box = null
	_stream_text = ""
	_stream_id = null


## Create or update a tool call row. status: pending, in_progress, completed, failed.
func tool_update(id: String, title: String, kind: String, status: String, detail: String = "") -> void:
	var t: Dictionary = _tools.get(id, {})
	if t.is_empty():
		end_stream()
		set_thinking(false)
		t = _make_tool_row(kind)
		_tools[id] = t
		_add(t.row)
	if not _replaying:
		if _log_tools.has(id):
			var op: Dictionary = _log_tools[id]
			op.merge({"title": title, "kind": kind, "status": status, "detail": detail}, true)
			transcript_changed.emit()
		else:
			_log_tools[id] = {"op": "tool", "id": id, "title": title, "kind": kind, "status": status, "detail": detail}
			_record(_log_tools[id])
	var pretty := _pretty_tool_title(title)
	(t.title as Label).text = pretty.text
	(t.title as Label).tooltip_text = title
	if pretty.icon != "":
		(t.kind_icon as TextureRect).texture = _icon(pretty.icon)
	elif kind != "":
		(t.kind_icon as TextureRect).texture = _icon(KIND_ICONS.get(kind, "Tools"))
	var icon: TextureRect = t.status_icon
	match status:
		"completed":
			_spinners.erase(icon)
			icon.texture = _icon("StatusSuccess")
			icon.modulate = _success
			(t.title as Label).modulate.a = 0.75
		"failed":
			_spinners.erase(icon)
			icon.texture = _icon("StatusError")
			icon.modulate = _error
			if not detail.is_empty():
				var d: Label = t.detail
				d.text = detail
				d.visible = true
		_:
			if not icon in _spinners:
				_spinners.append(icon)
				icon.texture = _spin_frames[_spin_index]
				icon.modulate = _font_color


## A pulsing "thinking" row at the bottom of the conversation.
func set_thinking(on: bool, text: String = "Thinking…") -> void:
	if not on:
		if _thinking:
			if _thinking_tween:
				_thinking_tween.kill()
			_thinking.queue_free()
			_thinking = null
		return
	if _thinking == null:
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", int(6 * _scale))
		var spin := _small_icon(_spin_frames[_spin_index])
		_spinners.append(spin)
		row.add_child(spin)
		_thinking_label = Label.new()
		_thinking_label.add_theme_color_override("font_color", CLAUDE_COLOR)
		row.add_child(_thinking_label)
		_thinking = _margin(row, 10, 2)
		_add(_thinking)
		_thinking_tween = _thinking_label.create_tween().set_loops()
		_thinking_tween.tween_property(_thinking_label, "modulate:a", 0.35, 0.7).set_trans(Tween.TRANS_SINE)
		_thinking_tween.tween_property(_thinking_label, "modulate:a", 1.0, 0.7).set_trans(Tween.TRANS_SINE)
	_thinking_label.text = text
	_list.move_child(_thinking, -1)


## Show (or update in place) Claude's plan as a checklist.
func show_plan(entries: Array) -> void:
	if not _replaying:
		if _plan_box == null or not is_instance_valid(_plan_box) or _log_plan.is_empty():
			_log_plan = {"op": "plan", "entries": entries.duplicate(true)}
			_record(_log_plan)
		else:
			_log_plan.entries = entries.duplicate(true)
			transcript_changed.emit()
	if _plan_box == null or not is_instance_valid(_plan_box):
		end_stream()
		_plan_box = _card(_warning, "Plan", "FileList" if _t.has_icon("FileList", "EditorIcons") else "Edit", 0.05)
		_add(_plan_box.get_meta("card"))
	for c in _plan_box.get_children():
		if c.has_meta("plan_line"):
			c.queue_free()
	var done := 0
	for e in entries:
		var status := str(e.get("status", "pending"))
		var row := HBoxContainer.new()
		row.set_meta("plan_line", true)
		var icon: TextureRect
		match status:
			"completed":
				icon = _small_icon(_icon("StatusSuccess"))
				icon.modulate = _success
				done += 1
			"in_progress":
				icon = _small_icon(_spin_frames[_spin_index])
				_spinners.append(icon)
			_:
				icon = _small_icon(_icon("GuiRadioUnchecked") if _t.has_icon("GuiRadioUnchecked", "EditorIcons") else _icon("Node"))
				icon.modulate.a = 0.5
		row.add_child(icon)
		var label := Label.new()
		label.text = str(e.get("content", ""))
		label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		if status == "completed":
			label.modulate.a = 0.6
		row.add_child(label)
		_plan_box.add_child(row)
	var header: Label = _plan_box.get_meta("title_label")
	header.text = "Plan  %d/%d" % [done, entries.size()]


## Show an image in the conversation, with a caption. path: the project file it
## came from, if any; clicking the image then selects it in the FileSystem dock.
func add_image(tex: Texture2D, caption: String, path: String = "") -> void:
	end_stream()
	_record({"op": "image", "data": _encode_image(tex.get_image()), "caption": caption, "path": path})
	var panel := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = _code_bg
	sb.set_corner_radius_all(int(4 * _scale))
	sb.set_content_margin_all(6 * _scale)
	panel.add_theme_stylebox_override("panel", sb)
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", int(4 * _scale))
	panel.add_child(v)
	var rect := TextureRect.new()
	rect.texture = tex
	rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT
	rect.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	if maxi(tex.get_width(), tex.get_height()) <= 256:
		rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST  # keep small sprites crisp
	rect.tooltip_text = "%d×%d" % [tex.get_width(), tex.get_height()]
	if not path.is_empty():
		rect.tooltip_text += "\nClick to show %s in the FileSystem dock" % path
		rect.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		rect.gui_input.connect(func(e: InputEvent) -> void:
			if e is InputEventMouseButton and e.pressed and e.button_index == MOUSE_BUTTON_LEFT:
				EditorInterface.select_file(path))
	v.add_child(rect)
	# Fit the width of the dock, and never be taller than IMAGE_MAX_HEIGHT.
	var fit := func() -> void:
		var w := maxf(v.size.x, 1.0)
		# Small images (sprites, tiles) are enlarged up to 4x so they can be seen.
		var native := tex.get_height() * _scale
		var h := minf(IMAGE_MAX_HEIGHT * _scale, maxf(native, minf(IMAGE_MIN_HEIGHT * _scale, native * 4.0)))
		h = minf(h, w * tex.get_height() / maxf(tex.get_width(), 1.0))
		if absf(rect.custom_minimum_size.y - h) > 0.5:
			rect.custom_minimum_size.y = h
	v.resized.connect(fit)
	fit.call()
	var label := Label.new()
	label.text = caption
	label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	label.clip_text = true
	label.modulate.a = 0.6
	label.add_theme_font_size_override("font_size", int(_t.get_font_size("main_size", "EditorFonts") * 0.85))
	v.add_child(label)
	_add(_margin(panel, 10, 0))


## A texture from base64 image data (PNG, JPEG, WebP, BMP or SVG), or null.
static func texture_from_base64(data: String, mime: String = "") -> Texture2D:
	return _texture(_image_from_buffer(Marshalls.base64_to_raw(data), mime))


## A texture from an image file on disk (absolute path), or null. Read directly
## rather than through the import system, so new files work before import.
static func texture_from_file(path: String) -> Texture2D:
	return _texture(image_from_file(path))


## An Image from an image file on disk (absolute path), or null.
static func image_from_file(path: String) -> Image:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null or f.get_length() > IMAGE_MAX_BYTES:
		return null
	return _image_from_buffer(f.get_buffer(f.get_length()), path.get_extension())


static func _image_from_buffer(raw: PackedByteArray, hint: String) -> Image:
	if raw.size() < 4:
		return null
	var img := Image.new()
	var err := ERR_FILE_UNRECOGNIZED
	hint = hint.to_lower()
	# Go by the file's signature where there is one, so a wrong hint can't fail.
	if raw[0] == 0x89 and raw[1] == 0x50 and raw[2] == 0x4E:
		err = img.load_png_from_buffer(raw)
	elif raw[0] == 0xFF and raw[1] == 0xD8:
		err = img.load_jpg_from_buffer(raw)
	elif raw.size() > 12 and raw.slice(0, 4).get_string_from_ascii() == "RIFF" and raw.slice(8, 12).get_string_from_ascii() == "WEBP":
		err = img.load_webp_from_buffer(raw)
	elif raw[0] == 0x42 and raw[1] == 0x4D:
		err = img.load_bmp_from_buffer(raw)
	elif "svg" in hint or (hint.is_empty() and "<svg" in raw.slice(0, 1024).get_string_from_ascii()):
		err = img.load_svg_from_buffer(raw)
	elif "tga" in hint:
		err = img.load_tga_from_buffer(raw)
	return img if err == OK and not img.is_empty() else null


static func _texture(img: Image) -> Texture2D:
	if img == null:
		return null
	var longest := maxi(img.get_width(), img.get_height())
	if longest > IMAGE_MAX_SIZE:
		var k := float(IMAGE_MAX_SIZE) / longest
		img.resize(maxi(1, int(img.get_width() * k)), maxi(1, int(img.get_height() * k)), Image.INTERPOLATE_LANCZOS)
	return ImageTexture.create_from_image(img)


## A one-line note. kind: info, warning, error.
func add_note(bbcode: String, kind: String = "info", record := true) -> void:
	end_stream()
	if record:
		_record({"op": "note", "bbcode": bbcode, "kind": kind})
	var color := _font_color
	var icon_name := "Info" if _t.has_icon("Info", "EditorIcons") else "Node"
	match kind:
		"warning":
			color = _warning
			icon_name = "StatusWarning"
		"error":
			color = _error
			icon_name = "StatusError"
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", int(6 * _scale))
	var icon := _small_icon(_icon(icon_name))
	icon.modulate = color
	icon.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	row.add_child(icon)
	var r := _rtl("[color=#%s]%s[/color]" % [color.to_html(), bbcode], true)
	row.add_child(r)
	_add(_margin(row, 6, 0))


# --------------------------------------------------------------------------
# Saving and restoring the transcript
# --------------------------------------------------------------------------

## The transcript as plain data (Arrays, Dictionaries, Strings) for saving,
## including a message that is still streaming.
func get_transcript() -> Array:
	var out := _log.duplicate(true)
	if _stream_box != null and not _stream_text.strip_edges().is_empty():
		out.append({"op": "claude", "text": _stream_text})
	return out


func has_transcript() -> bool:
	return not _log.is_empty() or (_stream_box != null and not _stream_text.strip_edges().is_empty())


## Show a saved transcript (from get_transcript) after what is already shown.
func load_transcript(ops: Array) -> void:
	_replaying = true
	for op in ops:
		if not op is Dictionary:
			continue
		match str(op.get("op", "")):
			"user":
				var images: Array = []
				for data in op.get("images", []):
					var img := _image_from_buffer(Marshalls.base64_to_raw(str(data)), "png")
					if img:
						images.append(img)
				add_user(str(op.get("text", "")), images)
			"claude":
				stream_append(str(op.get("text", "")))
				end_stream()
			"tool":
				# A tool that was still running when the editor closed didn't finish.
				var status := str(op.get("status", ""))
				var detail := str(op.get("detail", ""))
				if not status in ["completed", "failed"]:
					status = "failed"
					detail = "Interrupted"
				tool_update("restored:%d" % _tools.size(), str(op.get("title", "Tool")), str(op.get("kind", "other")), status, detail)
			"plan":
				var entries: Array = op.get("entries", []) if op.get("entries") is Array else []
				for e in entries:
					if e is Dictionary and e.get("status") == "in_progress":
						e.status = "pending"
				_plan_box = null
				show_plan(entries)
			"note":
				add_note(str(op.get("bbcode", "")), str(op.get("kind", "info")), false)
			"image":
				var tex := texture_from_base64(str(op.get("data", "")), "png")
				if tex:
					add_image(tex, str(op.get("caption", "")), str(op.get("path", "")))
	end_stream()
	_plan_box = null
	_replaying = false
	_log = ops.duplicate(true)
	_log_tools.clear()
	_log_plan = {}
	_follow = true


func _record(op: Dictionary) -> void:
	if _replaying:
		return
	_log.append(op)
	if _log.size() > LOG_MAX_OPS:
		_log = _log.slice(-LOG_MAX_OPS)
	transcript_changed.emit()


## PNG data, base64, of an image scaled down for saving.
static func _encode_image(img: Image) -> String:
	if img == null or img.is_empty():
		return ""
	img = img.duplicate()
	if img.is_compressed():
		img.decompress()
	var longest := maxi(img.get_width(), img.get_height())
	if longest > LOG_IMAGE_SIZE:
		var k := float(LOG_IMAGE_SIZE) / longest
		img.resize(maxi(1, int(img.get_width() * k)), maxi(1, int(img.get_height() * k)), Image.INTERPOLATE_LANCZOS)
	return Marshalls.raw_to_base64(img.save_png_to_buffer())


# --------------------------------------------------------------------------
# Building blocks
# --------------------------------------------------------------------------

func _add(c: Control) -> void:
	_list.add_child(c)
	if _thinking and c != _thinking:
		_list.move_child(_thinking, -1)
	c.modulate.a = 0.0
	var tw := c.create_tween()
	tw.tween_property(c, "modulate:a", 1.0, 0.22).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)


## A card with a colored edge and a header. Returns its body VBox; the card
## itself is in the body's "card" meta, the header label in "title_label".
func _card(color: Color, title: String, icon_name: String, tint: float) -> VBoxContainer:
	var panel := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = _base.lerp(color, tint)
	sb.border_color = color
	sb.border_width_left = int(3 * _scale)
	sb.set_corner_radius_all(int(6 * _scale))
	sb.content_margin_left = 10 * _scale
	sb.content_margin_right = 8 * _scale
	sb.content_margin_top = 6 * _scale
	sb.content_margin_bottom = 8 * _scale
	panel.add_theme_stylebox_override("panel", sb)
	var body := VBoxContainer.new()
	body.add_theme_constant_override("separation", int(4 * _scale))
	panel.add_child(body)
	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", int(5 * _scale))
	if icon_name != "":
		var ic := _small_icon(_icon(icon_name))
		ic.modulate = color
		header.add_child(ic)
	var label := Label.new()
	label.text = title
	label.add_theme_color_override("font_color", color)
	label.add_theme_font_override("font", _t.get_font("bold", "EditorFonts"))
	header.add_child(label)
	body.add_child(header)
	body.set_meta("card", panel)
	body.set_meta("title_label", label)
	return body


func _rtl(bbcode: String, fit := true) -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = true
	r.fit_content = fit
	r.selection_enabled = true
	r.context_menu_enabled = true
	r.focus_mode = Control.FOCUS_CLICK
	r.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	r.meta_clicked.connect(_on_meta_clicked)
	r.add_theme_stylebox_override("normal", StyleBoxEmpty.new())
	r.add_theme_stylebox_override("focus", StyleBoxEmpty.new())
	r.text = bbcode
	return r


func _small_icon(tex: Texture2D) -> TextureRect:
	var tr := TextureRect.new()
	tr.texture = tex
	tr.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	tr.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	tr.custom_minimum_size = Vector2(16, 16) * _scale
	tr.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return tr


func _margin(c: Control, left: float, vertical: float) -> MarginContainer:
	var m := MarginContainer.new()
	m.add_theme_constant_override("margin_left", int(left * _scale))
	m.add_theme_constant_override("margin_top", int(vertical * _scale))
	m.add_theme_constant_override("margin_bottom", int(vertical * _scale))
	m.add_child(c)
	return m


func _make_tool_row(_kind: String) -> Dictionary:
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 0)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", int(6 * _scale))
	var status_icon := _small_icon(_spin_frames[_spin_index])
	row.add_child(status_icon)
	var kind_icon := _small_icon(_icon("Tools"))
	kind_icon.modulate.a = 0.7
	row.add_child(kind_icon)
	var title := Label.new()
	title.clip_text = true
	title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.mouse_filter = Control.MOUSE_FILTER_PASS
	row.add_child(title)
	v.add_child(row)
	var detail := Label.new()
	detail.visible = false
	detail.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	detail.add_theme_color_override("font_color", _error.lerp(_font_color, 0.35))
	detail.add_theme_font_size_override("font_size", int(_t.get_font_size("main_size", "EditorFonts") * 0.9))
	var dm := _margin(detail, 44, 0)
	v.add_child(dm)
	_spinners.append(status_icon)
	return {"row": _margin(v, 10, 0), "status_icon": status_icon, "kind_icon": kind_icon, "title": title, "detail": detail}


## "mcp__godot__add_node" -> {text: "Godot · add node", icon: "Node"}.
func _pretty_tool_title(title: String) -> Dictionary:
	var re := RegEx.create_from_string("^mcp__godot__(\\w+)(.*)$")
	var m := re.search(title)
	if m:
		var tool := m.get_string(1)
		var icon := "Node"
		if "script" in tool or "file" in tool:
			icon = "GDScript"
		elif "scene" in tool:
			icon = "PackedScene"
		elif "signal" in tool:
			icon = "Signal"
		elif tool in ["run_project", "stop_project"]:
			icon = "Play" if tool == "run_project" else "Stop"
		elif "log" in tool:
			icon = "Debug"
		elif "viewport" in tool:
			icon = "Window"
		return {"text": "Godot · " + tool.replace("_", " ") + m.get_string(2), "icon": icon}
	return {"text": title, "icon": ""}


func _on_meta_clicked(meta: Variant) -> void:
	var url := str(meta)
	if url.begins_with("http://") or url.begins_with("https://"):
		OS.shell_open(url)


# --------------------------------------------------------------------------
# Markdown
# --------------------------------------------------------------------------

func _render_stream(with_cursor: bool) -> void:
	_stream_dirty = false
	_stream_timer = 0.0
	if _stream_box == null or not is_instance_valid(_stream_box):
		return
	for c in _stream_box.get_children():
		if c.has_meta("md"):
			_stream_box.remove_child(c)
			c.queue_free()
	for c in _markdown_nodes(_stream_text, with_cursor):
		c.set_meta("md", true)
		_stream_box.add_child(c)


## Render Markdown into controls: text paragraphs and code blocks.
func _markdown_nodes(text: String, with_cursor: bool) -> Array[Control]:
	var out: Array[Control] = []
	var parts := text.split("```")
	var cursor := "[color=#%s]▍[/color]" % CLAUDE_COLOR.to_html(false)
	for i in parts.size():
		var part := parts[i]
		var last := i == parts.size() - 1
		if i % 2 == 1:
			var nl := part.find("\n")
			var lang := part.substr(0, nl).strip_edges().to_lower() if nl >= 0 else ""
			var code := part.substr(nl + 1) if nl >= 0 else ""
			out.append(_code_block(lang, code.trim_suffix("\n")))
			if last and with_cursor:
				out.append(_rtl(cursor))
		else:
			var t := part.strip_edges(true, false)
			while t.ends_with("\n\n"):
				t = t.trim_suffix("\n")
			t = t.trim_suffix("\n")
			if t.strip_edges().is_empty() and not (last and with_cursor):
				continue
			out.append(_rtl(_inline_markdown(t) + (cursor if last and with_cursor else "")))
	return out


func _code_block(lang: String, code: String) -> Control:
	var panel := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = _code_bg
	sb.border_color = _base.lightened(0.12)
	sb.set_border_width_all(max(1, int(_scale)))
	sb.set_corner_radius_all(int(5 * _scale))
	sb.content_margin_left = 8 * _scale
	sb.content_margin_right = 6 * _scale
	sb.content_margin_top = 3 * _scale
	sb.content_margin_bottom = 6 * _scale
	panel.add_theme_stylebox_override("panel", sb)
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", int(2 * _scale))
	panel.add_child(v)
	var header := HBoxContainer.new()
	var is_gd := lang in GDSCRIPT_LANGS or (lang == "" and _looks_like_gdscript(code))
	if is_gd:
		header.add_child(_small_icon(_icon("GDScript")))
	var lang_label := Label.new()
	lang_label.text = lang if lang != "" else ("gdscript" if is_gd else "code")
	lang_label.modulate.a = 0.55
	lang_label.add_theme_font_size_override("font_size", int(_t.get_font_size("main_size", "EditorFonts") * 0.85))
	lang_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(lang_label)
	var copy := Button.new()
	copy.flat = true
	copy.icon = _icon("ActionCopy")
	copy.tooltip_text = "Copy"
	copy.focus_mode = Control.FOCUS_NONE
	copy.pressed.connect(func():
		DisplayServer.clipboard_set(code)
		copy.text = " Copied"
		copy.get_tree().create_timer(1.5).timeout.connect(func():
			if is_instance_valid(copy):
				copy.text = ""))
	header.add_child(copy)
	v.add_child(header)
	var body: String
	if is_gd:
		body = Highlighter.highlight(code)
	else:
		body = "[color=#%s]%s[/color]" % [Highlighter.color("text"), code.replace("[", "[lb]")]
	var r := _rtl(body)
	r.autowrap_mode = TextServer.AUTOWRAP_OFF
	r.size_flags_horizontal = Control.SIZE_FILL
	r.add_theme_font_override("normal_font", _mono)
	r.add_theme_font_size_override("normal_font_size", int(_mono_size * 0.9))
	var scroll := ScrollContainer.new()
	scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(r)
	v.add_child(scroll)
	return panel


func _looks_like_gdscript(code: String) -> bool:
	return code.begins_with("extends ") or "\nfunc " in code or code.begins_with("func ") \
		or "@export" in code or "@onready" in code or "\nvar " in code or code.begins_with("var ")


static var _re_heading: RegEx
static var _re_bullet: RegEx
static var _re_bold: RegEx
static var _re_italic: RegEx
static var _re_link: RegEx


## Inline Markdown on non-code text: headings, bullets, **bold**, *italic*, `code`, [links](url).
func _inline_markdown(text: String) -> String:
	if _re_heading == null:
		_re_heading = RegEx.create_from_string("^(#{1,4})\\s+(.*)$")
		_re_bullet = RegEx.create_from_string("^(\\s*)[-*+]\\s+(.*)$")
		_re_bold = RegEx.create_from_string("\\*\\*(.+?)\\*\\*")
		_re_italic = RegEx.create_from_string("(?<![\\w*])\\*([^*\\n]+)\\*(?![\\w*])")
		_re_link = RegEx.create_from_string("\\[lb\\]([^\\]]+)\\]\\((https?://[^)\\s]+)\\)")
	var code_color := Highlighter.color("symbol")
	var lines := PackedStringArray()
	for line in text.split("\n"):
		var prefix := ""
		var suffix := ""
		var hm := _re_heading.search(line)
		if hm:
			var level := hm.get_string(1).length()
			var size := int(_t.get_font_size("main_size", "EditorFonts") * (1.35 if level == 1 else (1.2 if level == 2 else 1.08)))
			prefix = "[font_size=%d][b]" % size
			suffix = "[/b][/font_size]"
			line = hm.get_string(2)
		else:
			var bm := _re_bullet.search(line)
			if bm:
				prefix = "%s[color=#%s]•[/color] " % ["    ".repeat(bm.get_string(1).length() / 2), CLAUDE_COLOR.to_html(false)]
				line = bm.get_string(2)
		var segs := line.split("`")
		var built := ""
		for j in segs.size():
			var s := segs[j].replace("[", "[lb]")
			if j % 2 == 1 and j < segs.size() - 1:
				built += "[bgcolor=#%s][code][color=#%s]%s[/color][/code][/bgcolor]" % [_code_bg.to_html(), code_color, s]
			else:
				if j % 2 == 1:
					s = "`" + s  # unmatched backtick
				s = _re_link.sub(s, "[url=$2][color=#%s]$1[/color][/url]" % _accent.to_html(false), true)
				s = _re_bold.sub(s, "[b]$1[/b]", true)
				s = _re_italic.sub(s, "[i]$1[/i]", true)
				built += s
		lines.append(prefix + built + suffix)
	return "\n".join(lines)


# --------------------------------------------------------------------------
# Scrolling: stick to the bottom unless the user scrolled up.
# --------------------------------------------------------------------------

func _on_scrolled(value: float) -> void:
	var bar := get_v_scroll_bar()
	_follow = value >= bar.max_value - bar.page - 24 * _scale


func _on_scroll_range_changed() -> void:
	if _follow:
		var bar := get_v_scroll_bar()
		scroll_vertical = int(bar.max_value)

@tool
extends EditorPlugin
## Ripwake Editor Bridge, the part that runs inside the Godot editor.
##
## It lets an assistant or a script on this PC read and change the scene that is open
## here. It listens on 127.0.0.1 only and obeys only callers that hold the key stored in
## this project's .godot folder. The key itself is never sent.
##
## A person may be working in the same editor, so it keeps these rules:
## - It does nothing while Godot saves, imports or shows its progress window.
## - It changes nothing while Godot waits for a person's decision or a mouse button is held.
## - It never touches what is selected, and never overwrites a file that has changed on the disk.
## - Every change is one step in the editor's own undo history, named "Bridge: ...".
## - "ok" means that the result was checked. Everything else is refused with a reason,
##   and then nothing has changed.
##
## Project settings: ripwake/editor_bridge/port (default 8778) and
## ripwake/editor_bridge/capture_dir (default user://editor_bridge).
## Environment overrides: RIPWAKE_EDITOR_BRIDGE_PORT, RIPWAKE_EDITOR_BRIDGE_CAPTURE_DIR.

const BIND_HOST: String = "127.0.0.1"
const DEFAULT_PORT: int = 8778
const PORT_SETTING: String = "ripwake/editor_bridge/port"
const PORT_ENV: String = "RIPWAKE_EDITOR_BRIDGE_PORT"
const DEFAULT_CAPTURE_DIR: String = "user://editor_bridge"
const CAPTURE_SETTING: String = "ripwake/editor_bridge/capture_dir"
const CAPTURE_ENV: String = "RIPWAKE_EDITOR_BRIDGE_CAPTURE_DIR"
const PROTOCOL_VERSION: String = "2.0.0"
const TOKEN_PATH: String = "res://.godot/ripwake_editor_bridge.token"

const HELLO: String = "ripwake-editor-bridge"
const HELLO_VERSION: int = 2
const MAX_LINE_BYTES: int = 1048576
const MAX_CALLERS: int = 32
## A caller that says nothing for this long is dropped, and also one that has not proved by then that it knows the key.
const SILENT_MSEC: int = 10000
## How long one frame may wait for the next lines of callers that are already talking.
const LINGER_MSEC: int = 20
const RETRY_MSEC: int = 3000
## After this time a rescan answers "still importing" instead of waiting on.
const SCAN_ANSWER_MSEC: int = 25000

const TOO_LATE: String = ("The Godot editor did not answer in time. It was busy, for example saving, importing, or "
		+ "showing a message that waits for a person. Nothing was changed, and this request will not be carried out "
		+ "later. Try again in a moment.")
const STEP: String = "Bridge: "
const RUN: StringName = &"ripwake_editor_bridge_run"
## Godot adds a letter to the step of the letters before it when it comes within 800 ms.
const MERGE_MSEC: int = 1000
## So long after a person's Ctrl+Z no new step is made, because it would delete the steps that were taken back.
const LOOK_BACK_MSEC: int = 30000
const NEW_STEPS: Array[String] = [
	"set_node_transform", "set_node_property", "instance_scene", "add_node", "delete_node", "duplicate_node",
]
const WHO_DECIDES: String = ("A person has to decide: Ctrl+S in the editor keeps the open scene, Scene > Reload Saved "
		+ "Scene takes the version from the disk.")
const SAME_ALREADY: String = "Nothing is different now, so there is no new undo step."
## Most of Godot's numbers have 32 bits. Anything larger would be stored as infinite, and the 3D view breaks on that.
const LARGEST: float = 3.4e38
## Lists inside lists. Godot loses what lies deeper than about 100 levels when it saves.
const DEEPEST: int = 40
## A slip in one number must not fill the memory of the whole PC: the most entries of a list that is made by setting its
## length, and the largest whole number where the Inspector itself has no limit.
const MOST_ENTRIES: int = 10000
const LARGEST_COUNT: int = 100000
## Numbers that Godot does not check at all, although a slip in them ends the editor or fills the memory: the parts on
## each side of the curved XR layers, and of a viewport its pixels, its layers and its shadows.
const OWN_LIMITS: Dictionary = {
	"fallback_segments": [1, 1000], "size": [2, 16384], "positional_shadow_atlas_size": [0, 16384], "view_count": [1, 2],
}
## A RootMotionView draws its floor in cells, all of them again in each frame. This many to each side take about 60 MB.
const MOST_CELLS: float = 200.0
const STUCK: String = ("Another add-on in this editor has begun an undo step and not finished it. Until it does, Godot "
		+ "carries out no other step, also none that a person makes, and does not say so. Nothing was changed. Try "
		+ "again in a moment. If it stays like this, save the scene and load the project again: Project > Reload "
		+ "Current Project.")
const SHORTENED: String = ("this value was shortened when you read it, and to send it back would lose the rest. "
		+ "A person can change it in the Inspector")
const LINK_RULE: String = "The bridge does not follow folder links, because they can lead out of the project."
## Node.duplicate() the way the editor's own Ctrl+D does it: signals 1, groups 2, scripts 4,
## placed scenes stay placed scenes 8, and 32 (used by the editor, without a public name in
## Godot 4.8), which keeps values of a placed scene from being written into the level.
const COPY_LIKE_EDITOR: int = 1 | 2 | 4 | 8 | 32

const CHANGES: Array[String] = [
	"set_node_transform", "set_node_property", "instance_scene", "delete_node", "save_scene",
	"add_node", "duplicate_node", "undo", "redo",
]

## Windows that may stay open for a long time and do not act on the open scene. Every other window of the editor that
## waits for a decision holds up changes.
const QUIET_WINDOWS: Array[String] = [
	"AcceptDialog", "ProjectSettingsEditor", "EditorSettingsDialog", "ProjectExportDialog", "ExportTemplateManager",
	"EditorFeatureProfileManager", "EditorBuildProfileManager", "EditorHelpSearch",
]
const VIEW_NAMES: Dictionary = {
	"CanvasItemEditor": "2D", "Node3DEditor": "3D", "ScriptEditor": "Script", "GameView": "Game",
}

enum Talk { HELLO_WANTED, REQUEST_WANTED, WAITING, SCANNING, ANSWERED }


## One connected program and how far the talk with it has come.
class Caller:
	extends RefCounted
	var peer: StreamPeerTCP = null
	var talk: Talk = Talk.HELLO_WANTED
	var incoming: PackedByteArray = PackedByteArray()
	var outgoing: PackedByteArray = PackedByteArray()
	var their_nonce: String = ""
	var our_nonce: String = ""
	var key: String = ""
	var request: Dictionary = {}
	## Wall-clock second after which the request must not be started any more.
	var deadline: float = 0.0
	var came_msec: int = 0
	var heard_msec: int = 0
	var scan_msec: int = 0
	var scan_mark: int = 0
	var scan_again: bool = false
	var quiet_msec: int = 0
	## Since when the request waits for a person, and for what.
	var waits_msec: int = 0
	var waits_for: String = ""
	## The newest undo step before the request ran.
	var newest_step: int = 0
	var gone: bool = false


## Collects what Godot itself reports while a file is loaded or saved.
class ErrorLog:
	extends Logger
	var _lock: Mutex = Mutex.new()
	var _lines: PackedStringArray = PackedStringArray()

	func _log_error(_function: String, _file: String, _line: int, code: String, rationale: String,
			_editor_notify: bool, error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
		if error_type == ERROR_TYPE_WARNING:
			return
		var text: String = (rationale if not rationale.is_empty() else code).strip_edges().left(300)
		if _file.begins_with("res://"):  # a script of the project; other errors come from inside Godot
			text = "%s:%d: %s" % [_file, _line, text]
		_lock.lock()
		if _lines.size() < 8 and not _lines.has(text):
			_lines.append(text)
		_lock.unlock()

	func _log_message(_message: String, _error: bool) -> void:
		pass

	func holds(words: String) -> bool:
		_lock.lock()
		var found: bool = "\n".join(_lines).to_lower().contains(words)
		_lock.unlock()
		return found

	func first() -> String:
		var lines: PackedStringArray = all()
		return lines[0] if not lines.is_empty() else ""

	func all() -> PackedStringArray:
		_lock.lock()
		var lines: PackedStringArray = _lines.duplicate()
		_lock.unlock()
		return lines


var _server: TCPServer = null
var _token: String = ""
var _callers: Array[Caller] = []
var _serving: bool = false
var _ran_this_frame: bool = false
var _crypto: Crypto = Crypto.new()
var _retry_at_msec: int = 0
var _last_problem: String = ""
var _progress: CanvasItem = null
var _progress_looked_msec: int = -1000000
var _progress_misses: int = 0
var _first_scan_done: bool = false
var _scans_done: int = 0
var _scan_errors: ErrorLog = null
var _view_in_front: String = ""
var _saved_path: String = ""
var _undo_menu: Dictionary = {}
## The latest undo steps in the open scenes, whoever made them: [number, scene, words]. An assistant is told which ones
## others have made since its last call.
var _steps: Array[Array] = []
## The number of the newest step. It begins with the time, so that it also grows when the plugin is switched off and on.
var _newest_step: int = int(Time.get_unix_time_from_system())
## When the newest step was made, in milliseconds since the start.
var _noted_msec: int = 0
## What a person has taken back with Ctrl+Z and can still bring back: when, in which scene, and how many steps.
var _back_msec: int = -1000000
var _back_scene: int = 0
var _back_steps: int = 0
var _pressing: bool = false  # the bridge itself presses Undo or Redo
## The version of each scene's undo history after its latest step.
var _versions: Dictionary = {}
## Seconds of Godot's own time in which no node may vanish, see _put_values.
var _tooltip_wait: float = 0.0
## When a key was last pressed in the main window.
var _typed_msec: int = -1000000
## What the file of each open scene looked like when Godot read or wrote it last: path -> [time, md5].
var _on_disk: Dictionary = {}
## A file with an older date cannot have changed since the editor was started.
var _start_time: int = int(Time.get_unix_time_from_system()) - 120
## Why the last lookup or conversion failed; empty when it worked.
var _why: String = ""


# --- Start and stop ---------------------------------------------------------------------

static func _read_bridge_token() -> String:
	# Keep this byte contract identical to companion/editor_bridge.py.
	var project: DirAccess = DirAccess.open("res://")
	if project == null or project.is_link(".godot"):
		return ""
	var cache: DirAccess = DirAccess.open("res://.godot")
	if cache == null or cache.is_link(TOKEN_PATH.get_file()):
		return ""
	var file: FileAccess = FileAccess.open(TOKEN_PATH, FileAccess.READ)
	if file == null:
		return ""
	var size: int = file.get_length()
	if size < 64 or size > 4096:
		return ""
	var raw: PackedByteArray = file.get_buffer(size)
	if raw.size() != size:
		return ""
	var first: int = 0
	var end: int = size
	while first < end and (raw[first] == 32 or (raw[first] >= 9 and raw[first] <= 13)):
		first += 1
	while end > first and (raw[end - 1] == 32 or (raw[end - 1] >= 9 and raw[end - 1] <= 13)):
		end -= 1
	if end - first != 64:
		return ""
	for i: int in range(first, end):
		var b: int = raw[i]
		if not ((b >= 48 and b <= 57) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)):
			return ""
	return raw.slice(first, end).get_string_from_ascii()


func _enter_tree() -> void:
	_offer_setting(PORT_SETTING, DEFAULT_PORT, TYPE_INT, PROPERTY_HINT_RANGE, "1,65535")
	_offer_setting(CAPTURE_SETTING, DEFAULT_CAPTURE_DIR, TYPE_STRING, PROPERTY_HINT_NONE, "")
	main_screen_changed.connect(_on_view_changed)
	scene_saved.connect(_on_scene_saved)
	scene_closed.connect(_on_scene_closed)
	scene_changed.connect(_on_scene_changed)
	get_undo_redo().history_changed.connect(_on_step_made)
	get_undo_redo().version_changed.connect(_on_step_moved)
	_on_scene_changed(_edited_root())
	EditorInterface.get_resource_filesystem().sources_changed.connect(_on_scan_done)
	_start_listening()


func _exit_tree() -> void:
	_token = ""
	for caller: Caller in _callers:
		caller.gone = true
		caller.peer.disconnect_from_host()
	_callers.clear()
	if _server != null:
		_server.stop()
		_server = null
	_retry_at_msec = 0
	if main_screen_changed.is_connected(_on_view_changed):
		main_screen_changed.disconnect(_on_view_changed)
	if scene_saved.is_connected(_on_scene_saved):
		scene_saved.disconnect(_on_scene_saved)
	if scene_closed.is_connected(_on_scene_closed):
		scene_closed.disconnect(_on_scene_closed)
	if scene_changed.is_connected(_on_scene_changed):
		scene_changed.disconnect(_on_scene_changed)
	var undo := get_undo_redo()
	if undo != null:
		if undo.history_changed.is_connected(_on_step_made):
			undo.history_changed.disconnect(_on_step_made)
		if undo.version_changed.is_connected(_on_step_moved):
			undo.version_changed.disconnect(_on_step_moved)
	var files: EditorFileSystem = EditorInterface.get_resource_filesystem()
	if files != null and files.sources_changed.is_connected(_on_scan_done):
		files.sources_changed.disconnect(_on_scan_done)
	_stop_listening_for_errors()
	_on_disk.clear()


## Shows the setting in Project Settings. Godot does not write it to project.godot while it
## has its default value.
func _offer_setting(setting: String, standard: Variant, type: int, hint: int, hint_text: String) -> void:
	if not ProjectSettings.has_setting(setting):
		ProjectSettings.set_setting(setting, standard)
	ProjectSettings.set_initial_value(setting, standard)
	ProjectSettings.set_as_basic(setting, true)  # shown without "Advanced Settings"
	ProjectSettings.add_property_info({"name": setting, "type": type, "hint": hint, "hint_string": hint_text})


func _on_view_changed(view: String) -> void:
	_view_in_front = view


func _on_scene_saved(path: String) -> void:
	_saved_path = path
	_on_disk[path] = _file_state(path)


## Also comes when a scene is loaded again. Then its file is looked at anew.
func _on_scene_closed(path: String) -> void:
	_on_disk.erase(path)


func _on_scene_changed(root: Node) -> void:
	if root != null and not _step_is_open():
		_versions[root.get_instance_id()] = _own_history().get_version()


## A new step in the undo history, by a person, an assistant or another add-on.
func _on_step_made() -> void:
	var root: Node = _edited_root()
	if root == null or _step_is_open():
		return
	var own: UndoRedo = _own_history()
	if not own.has_redo():
		_back_steps = 0  # the new step has deleted what could be brought back
	var last: String = "'%s'" % own.get_action_name(own.get_current_action()) if own.has_undo() else ""
	if _versions.get(root.get_instance_id()) != own.get_version():
		_versions[root.get_instance_id()] = own.get_version()
		if not last.is_empty():
			_note_step(root, last)
	elif not last.is_empty() and not last.contains(STEP) and Time.get_ticks_msec() - _noted_msec < MERGE_MSEC \
			and _steps[-1][1] == root.get_instance_id() and str(_steps[-1][2]).begins_with(last):
		# One more letter or one more bit of the same drag belongs to the same step.
		_newest_step += 1
		_steps[-1][0] = _newest_step
		_noted_msec = Time.get_ticks_msec()


## Undo or redo, by whoever.
func _on_step_moved() -> void:
	var root: Node = _edited_root()
	if root == null or _step_is_open():
		return
	var own: UndoRedo = _own_history()
	var version: int = own.get_version()
	var before: int = int(_versions.get(root.get_instance_id(), version))
	_versions[root.get_instance_id()] = version
	if version != before and not _pressing:
		_back_msec = Time.get_ticks_msec()
		_back_scene = root.get_instance_id()
		_back_steps = _steps_ahead(_own_history())
	if version < before:
		_note_step(root, "undo of '%s'" % own.get_action_name(own.get_current_action() + 1))
	elif version > before:
		_note_step(root, "redo of '%s'" % own.get_action_name(own.get_current_action()))


func _note_step(root: Node, words: String) -> void:
	var chosen: PackedStringArray = PackedStringArray()
	for node: Node in EditorInterface.get_selection().get_selected_nodes():
		if chosen.size() < 3 and not words.contains(str(node.name)):
			chosen.append(str(node.name))
	if not chosen.is_empty() and not words.contains(STEP):
		words += " (selected: %s)" % ", ".join(chosen)
	_newest_step += 1
	_noted_msec = Time.get_ticks_msec()
	_steps.append([_newest_step, root.get_instance_id(), words.left(200)])
	if _steps.size() > 60:
		_steps.pop_front()


## Adds to an answer what this assistant cannot know: what others have done in the scene since it was last told, that
## its scene was closed, and what it had to wait for.
func _add_news(caller: Caller, reply: Dictionary) -> void:
	var sent: Variant = (caller.request.get("params") as Dictionary).get("knows")
	var knows: Dictionary = sent as Dictionary if sent is Dictionary else {}
	var root: Node = _edited_root()
	if root != null and knows.get("steps") is Dictionary:
		var last: Variant = (knows["steps"] as Dictionary).get(_scene_id(root))  # null: never seen
		var news: Array[String] = []
		for step: Array in _steps:
			if (last is float or last is int) and int(step[0]) > int(last) and int(step[0]) <= caller.newest_step \
					and step[1] == root.get_instance_id():
				news.append(str(step[2]))
		if not news.is_empty():
			reply["news"] = news
	var fate: String = _fate_of(knows.get("scene"))
	if not fate.is_empty():
		reply["scene_was"] = fate
	var waited: float = (Time.get_ticks_msec() - caller.waits_msec) / 1000.0
	if caller.waits_msec > 0 and waited >= 1.0:
		reply["waited"] = "It had to wait %.1f seconds. The reason: %s" % [waited, caller.waits_for]


## A name for an open scene. After a restart Godot gives the same numbers again, often to another scene. So the name also
## says which run of the editor it comes from.
static func _scene_id(root: Node) -> String:
	if not Engine.has_meta(RUN):
		Engine.set_meta(RUN, "%s:" % Crypto.new().generate_random_bytes(6).hex_encode())
	return str(Engine.get_meta(RUN)) + str(root.get_instance_id())


## What has become of the scene an assistant worked on: "closed", "loaded again" from its file, or nothing special.
func _fate_of(scene: Variant) -> String:
	if not scene is Dictionary or not (scene as Dictionary).has("id"):
		return ""
	var id: String = str((scene as Dictionary)["id"])
	var run: String = str(Engine.get_meta(RUN, ""))
	if not run.is_empty() and id.begins_with(run) and is_instance_id_valid(int(id.trim_prefix(run))):
		return ""
	var path: String = str((scene as Dictionary).get("path", ""))
	return "loaded again" if not path.is_empty() and EditorInterface.get_open_scenes().has(path) else "closed"


func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.is_pressed():
		_typed_msec = Time.get_ticks_msec()


func _on_scan_done(_something_new: bool) -> void:
	_scans_done += 1


func _chosen_port() -> int:
	var text: String = OS.get_environment(PORT_ENV).strip_edges()
	if text.is_empty():
		text = str(ProjectSettings.get_setting(PORT_SETTING, DEFAULT_PORT)).strip_edges()
	if text.length() > 5 or not text.is_valid_int() or text.begins_with("+") or text.begins_with("-"):
		return 0
	var port: int = int(text)
	return port if port >= 1 and port <= 65535 else 0


func _start_listening() -> void:
	_retry_at_msec = Time.get_ticks_msec() + RETRY_MSEC
	var problem: String = ""
	_token = _read_bridge_token()
	var port: int = _chosen_port()
	if _token.is_empty():
		var project: DirAccess = DirAccess.open("res://")
		if project != null and project.is_link(".godot"):
			problem = ("the folder .godot of this project is a folder link, and the bridge does not keep its key behind "
					+ "a link. Make .godot an ordinary folder, then run the companion's install command again.")
		else:
			problem = ("its key file .godot/ripwake_editor_bridge.token is missing or damaged. Run the companion's "
					+ "install command for this project once on this PC.")
	elif port == 0:
		problem = ("the port must be a number from 1 to 65535. Check the project setting %s and the environment "
				+ "variable %s.") % [PORT_SETTING, PORT_ENV]
	else:
		var server: TCPServer = TCPServer.new()
		var err: Error = server.listen(port, BIND_HOST)
		if err == OK:
			_server = server
			_last_problem = ""
			print("Ripwake Editor Bridge listening on %s:%d" % [BIND_HOST, port])
			return
		problem = ("port %d cannot be used (error %d). Most likely another Godot project is open and uses it. Give "
				+ "each project its own number: Project > Project Settings > "
				+ "General, setting %s.") % [port, err, PORT_SETTING]
	if problem != _last_problem:
		_last_problem = problem
		push_warning("Ripwake Editor Bridge is not listening: %s It tries again every few seconds." % problem)


# --- Talking to callers -----------------------------------------------------------------

func _process(delta: float) -> void:
	_tooltip_wait = maxf(0.0, _tooltip_wait - delta)
	# While Godot saves or imports, it draws extra frames from inside that work and calls this
	# function again. Reading, answering or changing anything there would mix up two jobs.
	if _serving or _editor_is_occupied():
		return
	_watch_files()
	if _server == null:
		if _retry_at_msec > 0 and Time.get_ticks_msec() >= _retry_at_msec:
			_start_listening()
		return
	_serving = true
	_serve_callers()
	_serving = false


static func _file_state(path: String) -> Array:
	return [FileAccess.get_modified_time(path), FileAccess.get_md5(path)]


## Remembers what the file of each open scene looks like, from the moment in which Godot opened it.
func _watch_files() -> void:
	var paths: PackedStringArray = EditorInterface.get_open_scenes()
	for path: String in paths:
		if not path.is_empty() and not _on_disk.has(path):
			_on_disk[path] = _file_state(path)
	if _on_disk.size() > paths.size():
		for path: String in _on_disk.keys():
			if not paths.has(path):
				_on_disk.erase(path)


## True when another program has changed the file of an open scene since Godot read or wrote it.
func _changed_outside(path: String, closely: bool = false) -> bool:
	if not _on_disk.has(path) or not FileAccess.file_exists(path):
		return false
	var seen: Array = _on_disk[path]
	if not closely and FileAccess.get_modified_time(path) == int(seen[0]):
		return false
	return FileAccess.get_md5(path) != str(seen[1])


func _editor_is_occupied() -> bool:
	if not is_instance_valid(_progress):
		if Time.get_ticks_msec() - _progress_looked_msec < 1000:
			return true
		_progress_looked_msec = Time.get_ticks_msec()
		_progress = _find_progress_window(get_tree().root, 3)
		if _progress == null:
			_progress_misses += 1
			if _progress_misses == 10:
				push_warning(("Ripwake Editor Bridge stays off: it cannot see when this version of Godot (%s) is "
						+ "busy saving, and working without that could damage scene files. It was made for Godot "
						+ "4.8.") % str(Engine.get_version_info().get("string", "")))
				if _server != null:
					_server.stop()
			return true
	if _progress.visible:
		return true
	if not _first_scan_done:
		if EditorInterface.get_resource_filesystem().is_scanning():
			return true
		_first_scan_done = true
	return false


func _find_progress_window(from: Node, depth: int) -> CanvasItem:
	for child: Node in from.get_children(true):
		if child.get_class() == "ProgressDialog":
			return child as CanvasItem
		if depth > 0:
			var found: CanvasItem = _find_progress_window(child, depth - 1)
			if found != null:
				return found
	return null


func _serve_callers() -> void:
	_ran_this_frame = false
	while _server.is_connection_available():
		var peer: StreamPeerTCP = _server.take_connection()
		if peer == null:
			break
		if _callers.size() >= MAX_CALLERS and not _make_room():
			peer.disconnect_from_host()
			continue
		peer.set_no_delay(true)
		var fresh: Caller = Caller.new()
		fresh.peer = peer
		fresh.came_msec = Time.get_ticks_msec()
		fresh.heard_msec = fresh.came_msec
		_callers.append(fresh)
	var until_msec: int = Time.get_ticks_msec() + LINGER_MSEC
	for caller: Caller in _callers.duplicate():
		_talk_with(caller, until_msec)
		if _server == null:
			return  # what just ran has switched the plugin off
	var someone_waits: bool = false
	for i: int in range(_callers.size() - 1, -1, -1):
		if _callers[i].gone:
			_callers[i].peer.disconnect_from_host()
			_callers.remove_at(i)
		elif _callers[i].talk == Talk.SCANNING:
			someone_waits = true
	if not someone_waits:
		_stop_listening_for_errors()


## The one that has been here longest without proving that it knows the key makes room for a new caller. So a
## program that only holds connections open cannot lock an assistant out.
func _make_room() -> bool:
	for i: int in _callers.size():
		if _callers[i].talk in [Talk.HELLO_WANTED, Talk.REQUEST_WANTED]:
			_callers[i].peer.disconnect_from_host()
			_callers.remove_at(i)
			return true
	return false


func _talk_with(caller: Caller, until_msec: int) -> void:
	while not caller.gone:
		_send_rest(caller)
		if not _listen_to(caller):
			return
		if caller.talk == Talk.WAITING:
			_try_request(caller)
			return
		if caller.talk == Talk.SCANNING:
			_check_scan(caller)
			return
		if caller.talk != Talk.ANSWERED:
			var end: int = caller.incoming.find(10)
			if end >= 0:
				var line: String = caller.incoming.slice(0, end).get_string_from_ascii()
				caller.incoming = caller.incoming.slice(end + 1)
				if caller.talk == Talk.HELLO_WANTED:
					_greet(caller, line)
				else:
					_take_request(caller, line)
				continue
		# Someone who has been greeted answers within a millisecond. Waiting that long saves a
		# frame, and an editor in the background draws only about ten frames a second.
		var now: int = Time.get_ticks_msec()
		var expects_more: bool = caller.talk == Talk.REQUEST_WANTED or not caller.outgoing.is_empty()
		if not expects_more or now >= until_msec or now - caller.heard_msec > 2 * LINGER_MSEC:
			break
		OS.delay_usec(200)
	var proved: bool = not caller.talk in [Talk.HELLO_WANTED, Talk.REQUEST_WANTED]
	if Time.get_ticks_msec() - (caller.heard_msec if proved else caller.came_msec) > SILENT_MSEC:
		caller.gone = true


## Reads what has arrived. False when the caller has left or sends nonsense.
func _listen_to(caller: Caller) -> bool:
	caller.peer.poll()
	if caller.peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		caller.gone = true
		return false
	var count: int = caller.peer.get_available_bytes()
	if count > 0:
		var got: Array = caller.peer.get_data(count)
		if int(got[0]) != OK or caller.incoming.size() + count > MAX_LINE_BYTES:
			caller.gone = true
			return false
		caller.incoming.append_array(got[1] as PackedByteArray)
		caller.heard_msec = Time.get_ticks_msec()
	return true


func _say(caller: Caller, message: Dictionary) -> void:
	caller.outgoing.append_array((JSON.stringify(message) + "\n").to_utf8_buffer())
	_send_rest(caller)


## Sends as much as the connection takes now. The rest follows in later frames, so a caller
## that stops reading can never hold up the editor.
func _send_rest(caller: Caller) -> void:
	while not caller.outgoing.is_empty():
		var sent: Array = caller.peer.put_partial_data(caller.outgoing)
		if int(sent[0]) != OK:
			caller.gone = true
			return
		if int(sent[1]) <= 0:
			return
		caller.outgoing = caller.outgoing.slice(int(sent[1]))
		caller.heard_msec = Time.get_ticks_msec()


static func _read_json(text: String) -> Dictionary:
	var parser: JSON = JSON.new()
	if parser.parse(text) != OK or not parser.data is Dictionary:
		return {}
	return parser.data as Dictionary


func _proof(key: String, parts: Array[String]) -> String:
	var text: String = "|".join(PackedStringArray(parts))
	return _crypto.hmac_digest(HashingContext.HASH_SHA256, key.to_ascii_buffer(), text.to_utf8_buffer()).hex_encode()


func _greet(caller: Caller, line: String) -> void:
	var hello: Dictionary = _read_json(line)
	if hello.has("token") and hello.has("method"):
		var advice: String = ("This editor runs Ripwake Editor Bridge %s. The companion that called is an older "
				+ "version. Use the companion from the same package.")
		_say(caller, {"id": hello.get("id"), "ok": false, "error": advice % PROTOCOL_VERSION})
		caller.talk = Talk.ANSWERED
		return
	var nonce: String = str(hello.get("nonce", ""))
	var usable: bool = nonce.length() >= 32 and nonce.length() <= 128 and nonce.is_valid_hex_number()
	var version: Variant = hello.get("protocol")
	if str(hello.get("hello", "")) != HELLO or not usable or nonce[0] in "+-" or not (version is float or version is int):
		caller.gone = true  # not one of ours; say nothing
		return
	if int(version) != HELLO_VERSION:
		_say(caller, {"hello": HELLO, "protocol": HELLO_VERSION, "plugin": PROTOCOL_VERSION})
		caller.talk = Talk.ANSWERED
		return
	caller.key = _read_bridge_token()
	caller.their_nonce = nonce
	caller.our_nonce = _crypto.generate_random_bytes(32).hex_encode()
	var project: String = ("%s|%s" % [nonce, _canonical_project(ProjectSettings.globalize_path("res://"))]).sha256_text()
	if caller.key.is_empty():
		_say(caller, {"hello": HELLO, "protocol": HELLO_VERSION, "plugin": PROTOCOL_VERSION, "project": project})
		caller.talk = Talk.ANSWERED
		return
	_say(caller, {
		"hello": HELLO, "protocol": HELLO_VERSION, "plugin": PROTOCOL_VERSION,
		"nonce": caller.our_nonce, "project": project,
		"proof": _proof(caller.key, ["server", caller.their_nonce, caller.our_nonce, project]),
	})
	caller.talk = Talk.REQUEST_WANTED


func _take_request(caller: Caller, line: String) -> void:
	var message: Dictionary = _read_json(line)
	var text: String = str(message.get("request", ""))
	var parts: Array[String] = ["request", caller.their_nonce, caller.our_nonce, text]
	var wanted: PackedByteArray = _proof(caller.key, parts).to_ascii_buffer()
	var given: PackedByteArray = str(message.get("proof", "")).to_ascii_buffer()
	if text.is_empty() or not _crypto.constant_time_compare(wanted, given):
		caller.gone = true
		return
	caller.request = _read_json(text)
	if caller.request.is_empty():
		_answer(caller, {"ok": false, "error": "The request could not be read as JSON. Nothing was changed."})
		return
	caller.request["token"] = caller.key
	var limit: Variant = caller.request.get("deadline")
	caller.deadline = float(limit) if limit is float or limit is int else Time.get_unix_time_from_system() + 10.0
	caller.talk = Talk.WAITING
	_try_request(caller)


func _asked_method(request: Dictionary) -> String:
	var envelope: Variant = request.get("params")
	return str((envelope as Dictionary).get("method", "")) if envelope is Dictionary else ""


func _try_request(caller: Caller) -> void:
	var left: float = caller.deadline - Time.get_unix_time_from_system()
	if left <= 0.0:
		# The caller has already been told that nothing happened, or hears it now. Keep it that way.
		_answer(caller, {"id": caller.request.get("id"), "ok": false, "error": TOO_LATE})
		return
	if _ran_this_frame:
		return
	var method: String = _asked_method(caller.request)
	var obstacle: String = _obstacle(method)
	if not obstacle.is_empty():
		if caller.waits_msec == 0:
			caller.waits_msec = Time.get_ticks_msec()
			caller.waits_for = obstacle.get_slice(" Nothing was changed.", 0)
		if left > 0.7:
			return  # look again in the next frame
		_answer(caller, {"id": caller.request.get("id"), "ok": false, "error": obstacle})
		return
	_ran_this_frame = true
	caller.newest_step = _newest_step
	_say(caller, {"started": true})
	if method == "rescan_filesystem":
		var refusal: Dictionary = _refusal(caller.request)
		if refusal.is_empty():
			_begin_scan(caller)
		else:
			_answer(caller, refusal)
		return
	var reply: Dictionary = handle_request(caller.request)
	if _server != null:
		_answer(caller, reply)


## Why a command should wait a moment, or an empty text.
func _obstacle(method: String) -> String:
	const LATER: String = " Nothing was changed. Try again in a moment."
	var held: int = Input.get_mouse_button_mask()
	if method in CHANGES or method == "open_scene":
		if _tooltip_wait > 0.0:
			return "The Godot editor is still busy with the last step." + LATER
		var question: String = _open_question()
		if not question.is_empty():
			return ("%s is open in the Godot editor and waits for a person. Nothing was changed. Try again when it is "
					+ "closed.") % question
		if (held & MOUSE_BUTTON_MASK_LEFT) != 0:
			return "Someone is holding a mouse button in the Godot editor." + LATER
		for window: Window in _shown_windows():
			if window is Popup and window.popup_window:  # menus and the field for a new name; a tooltip is none
				return "A menu or an input field is open in the Godot editor." + LATER
	if method in NEW_STEPS:
		var steps: String = _taken_back()
		if not steps.is_empty():
			return ("Someone has just taken back %s in the Godot editor and may want to bring that back. A new step would "
					+ "delete it for good.") % steps + LATER
	if held != 0 and method in ["open_scene", "undo", "redo", "focus_node"]:
		return "Someone is holding a mouse button in the Godot editor." + LATER
	if method == "open_scene" and _is_typing():
		return "Someone is typing in the Godot editor." + LATER
	if method in ["open_scene", "instance_scene", "set_node_property"]:
		var files: EditorFileSystem = EditorInterface.get_resource_filesystem()
		if files.is_scanning() or files.is_importing():
			return ("Godot is still importing files. Nothing was changed. Call editor_rescan_filesystem to wait for "
					+ "the end, then try again.")
	return ""


## Names what a person has just taken back with Ctrl+Z and can still bring back, or returns an empty text. An assistant
## may have taken back more since then. Those steps lie below the person's and are not counted.
func _taken_back() -> String:
	var root: Node = _edited_root()
	if root == null or root.get_instance_id() != _back_scene or _step_is_open() \
			or Time.get_ticks_msec() - _back_msec > LOOK_BACK_MSEC:
		return ""
	var own: UndoRedo = _own_history()
	var count: int = mini(_back_steps, _steps_ahead(own))
	if count < 1:
		return ""
	return "the last %d steps" % count if count > 1 else "the step '%s'" % own.get_action_name(own.get_history_count() - 1).left(80)


## How many steps can be brought back.
static func _steps_ahead(history: UndoRedo) -> int:
	return history.get_history_count() - 1 - history.get_current_action()


func _shown_windows() -> Array[Window]:
	var top: Window = get_tree().root
	var shown: Array[Window] = top.get_embedded_subwindows()
	for id: int in DisplayServer.get_window_list():
		if id > 0:
			var window: Window = instance_from_id(DisplayServer.window_get_attached_instance_id(id)) as Window
			if window != null and window != top:
				shown.append(window)
	return shown


## Names the window that waits for a decision, or returns an empty text. "Delete this node?", "Save before closing?",
## Attach Script or Save Scene As act on what is selected, on the scene in front or on its file at the moment in
## which the person agrees. Whatever changes until then would make them agree to something else.
func _open_question() -> String:
	for window: Window in _shown_windows():
		if not window is AcceptDialog or window.get_class() in QUIET_WINDOWS:
			continue
		var said: String = (window as AcceptDialog).dialog_text
		if said.is_empty() and window.title.is_empty():
			for label: Node in window.find_children("*", "Label", true, false):
				if said.is_empty() and (label as Label).is_visible_in_tree():
					said = (label as Label).text
		if not said.is_empty():
			return "The question '%s'" % " ".join(said.split("\n", false)).left(200)
		return "The window '%s'" % (window.title if not window.title.is_empty() else window.get_class())
	return ""


## A value that is being typed belongs to the scene in front. Another scene waits until the person pauses. Then the
## field is left first, as if they had clicked somewhere else, so that the value arrives where it was meant to.
func _is_typing() -> bool:
	var field: LineEdit = get_viewport().gui_get_focus_owner() as LineEdit
	if field == null:
		return false
	if Time.get_ticks_msec() - _typed_msec > 2000:
		field.release_focus()
	return true


func _answer(caller: Caller, reply: Dictionary) -> void:
	if reply.has("scene"):
		_add_news(caller, reply)
	var text: String = JSON.stringify(reply)
	_say(caller, {"reply": text, "proof": _proof(caller.key, ["reply", caller.their_nonce, caller.our_nonce, text])})
	caller.talk = Talk.ANSWERED


## The same scan that Godot makes when a person comes back to its window. Besides finding new files it loads changed
## scripts and materials again, also in open scenes, which scan() does not do.
func _begin_scan(caller: Caller) -> void:
	var files: EditorFileSystem = EditorInterface.get_resource_filesystem()
	caller.talk = Talk.SCANNING
	caller.scan_msec = Time.get_ticks_msec()
	caller.quiet_msec = 0
	caller.scan_mark = _scans_done
	if _scan_errors == null:
		_scan_errors = ErrorLog.new()
		OS.add_logger(_scan_errors)
	# A scan that is already running may have passed the new file. Then a second one follows.
	caller.scan_again = files.is_scanning() or files.is_importing()
	if not caller.scan_again:
		files.scan_sources()


func _check_scan(caller: Caller) -> void:
	var files: EditorFileSystem = EditorInterface.get_resource_filesystem()
	var now: int = Time.get_ticks_msec()
	var waited: int = now - caller.scan_msec
	caller.heard_msec = now
	var quiet: bool = not files.is_scanning() and not files.is_importing()
	if quiet and caller.scan_again:
		caller.scan_again = false
		caller.scan_mark = _scans_done
		caller.quiet_msec = 0
		files.scan_sources()
		return
	if not quiet or (_scans_done == caller.scan_mark and waited < 3000):
		caller.quiet_msec = 0
	elif caller.quiet_msec == 0:
		caller.quiet_msec = now
	var done: bool = caller.quiet_msec > 0 and now - caller.quiet_msec >= 120
	if not done and waited < SCAN_ANSWER_MSEC:
		return
	var result: Dictionary = {"rescanned": true, "finished": done, "seconds": snappedf(waited / 1000.0, 0.1)}
	var errors: PackedStringArray = _scan_errors.all() if _scan_errors != null else PackedStringArray()
	if not errors.is_empty():
		result["errors"] = Array(errors)
	if not done:
		result["note"] = "Godot is still importing files. Call editor_rescan_filesystem again to wait for the end."
	elif DisplayServer.get_name().to_lower() == "headless":
		result["note"] = ("This editor runs without a window. There Godot finds new files and loads changed materials, but "
				+ "it does not load a changed script again. Start the editor again after you have changed one.")
	caller.newest_step = _newest_step
	_answer(caller, {"id": caller.request.get("id"), "ok": true, "result": result, "scene": _scene_note()})


func _stop_listening_for_errors() -> void:
	if _scan_errors != null:
		OS.remove_logger(_scan_errors)
		_scan_errors = null


# --- Requests ---------------------------------------------------------------------------

## Checks one request, runs it and returns an answer that can be written as JSON.
func handle_request(req: Dictionary) -> Dictionary:
	var refusal: Dictionary = _refusal(req)
	if not refusal.is_empty():
		return refusal
	var req_id: Variant = req.get("id", null)
	var envelope: Dictionary = req.get("params") as Dictionary
	var method: String = str(envelope.get("method", ""))
	var given: Variant = envelope.get("args", {})
	if not given is Dictionary:
		return {"id": req_id, "ok": false, "error": "arguments must be named values"}
	if method in CHANGES:
		var moved: String = _scene_has_changed(envelope.get("expect"))
		if not moved.is_empty():
			return {"id": req_id, "ok": false, "error": moved, "scene_changed": true}
		var front: Node = _edited_root()
		if method != "save_scene" and front != null and _changed_outside(front.scene_file_path) \
				and not EditorInterface.get_unsaved_scenes().has(front.scene_file_path):
			return {"id": req_id, "ok": false, "scene": _scene_note(), "error": ("%s has changed on the disk since Godot "
					+ "read it, and the editor still shows the older version. Nothing was changed. Call "
					+ "editor_open_scene to load the new version, and look at it again.") % front.scene_file_path}
	var out: Dictionary = _dispatch(method, given as Dictionary)
	if out.is_empty():
		return {"id": req_id, "ok": false, "error": ("The editor plugin stopped in the middle of '%s'. Look at the "
				+ "Output panel in Godot and check the scene before you go on.") % method}
	if out.has("_error"):
		return {"id": req_id, "ok": false, "error": str(out["_error"]), "scene": _scene_note()}
	return {"id": req_id, "ok": true, "result": out, "scene": _scene_note()}


## The answer to a request that must not run at all, or an empty dictionary.
func _refusal(req: Dictionary) -> Dictionary:
	var req_id: Variant = req.get("id", null)
	var key: String = _read_bridge_token()
	if key.is_empty() or not req.get("token") is String or str(req["token"]) != key:
		return {"id": req_id, "ok": false, "error": "bridge authorization failed"}
	var here: String = ProjectSettings.globalize_path("res://")
	if _canonical_project(str(req.get("project_dir", ""))) != _canonical_project(here):
		return {"id": req_id, "ok": false, "error": "editor has another project open", "project_dir": here}
	if str(req.get("method", "")) != "authorized_call" or not req.get("params") is Dictionary:
		return {"id": req_id, "ok": false, "error": "unsupported bridge protocol"}
	return {}


func _canonical_project(raw: String) -> String:
	var value: String = raw.replace("\\", "/").simplify_path().rstrip("/")
	return value.to_lower() if OS.get_name() == "Windows" else value


func _scene_note() -> Dictionary:
	var root: Node = _edited_root()
	if root == null:
		return {}
	return {"path": root.scene_file_path, "root": str(root.name), "id": _scene_id(root), "step": _newest_step}


## A caller sends along which scene it saw last. If a person or another assistant has put a
## different one in front since then, its change would land in the wrong scene.
func _scene_has_changed(expected: Variant) -> String:
	if not expected is Dictionary or (expected as Dictionary).is_empty():
		return ""
	var seen: Dictionary = expected as Dictionary
	var now: Dictionary = _scene_note()
	if not now.is_empty():
		if str(seen.get("id", "")) == str(now["id"]):
			return ""
		if not str(now["path"]).is_empty() and str(seen.get("path", "")) == str(now["path"]):
			return ""
	var in_front: String = "no scene is open" if now.is_empty() else "%s is in front" % _scene_label(now)
	var yours: String = "%s was closed, and now" if _fate_of(seen) == "closed" else "you were working on %s, but now"
	return ("The scene in front has changed: " + yours + " %s. Nothing was changed. Open the right scene with "
			+ "editor_open_scene, or look at this one with editor_get_scene_tree and go on here.") % [_scene_label(seen), in_front]


func _scene_label(note: Dictionary) -> String:
	var path: String = str(note.get("path", ""))
	return path if not path.is_empty() else "the unsaved scene '%s'" % str(note.get("root", ""))


func _dispatch(method: String, params: Dictionary) -> Dictionary:
	match method:
		"ping":
			return _cmd_ping()
		"get_open_scene_tree":
			return _cmd_get_scene_tree(params)
		"get_selection":
			return _cmd_get_selection()
		"inspect_node":
			return _cmd_inspect_node(params)
		"set_node_transform":
			return _cmd_set_transform(params)
		"set_node_property":
			return _cmd_set_property(params)
		"instance_scene":
			return _cmd_instance_scene(params)
		"delete_node":
			return _cmd_delete_node(params)
		"open_scene":
			return _cmd_open_scene(params)
		"save_scene":
			return _cmd_save_scene()
		"rescan_filesystem":
			EditorInterface.get_resource_filesystem().scan()
			return {"rescanned": true, "finished": false}
		"capture_viewport":
			return _cmd_capture_viewport(params)
		"focus_node":
			return _cmd_focus_node(params)
		"add_node":
			return _cmd_add_node(params)
		"duplicate_node":
			return _cmd_duplicate_node(params)
		"undo":
			return _cmd_step_history(false, params)
		"redo":
			return _cmd_step_history(true, params)
	return _error("unknown method: %s" % method)


static func _error(text: String) -> Dictionary:
	return {"_error": text}


## Notes why something is not possible and returns null.
func _cannot(reason: String) -> Variant:
	_why = reason
	return null


# --- Finding nodes and files ------------------------------------------------------------

func _edited_root() -> Node:
	return EditorInterface.get_edited_scene_root()


func _path_of(node: Node) -> String:
	var root: Node = _edited_root()
	return "." if node == root else str(root.get_path_to(node))


## The node at a path that starts below the scene's top node. "." is the top node itself.
func _find_node(raw: Variant) -> Node:
	_why = ""
	var root: Node = _edited_root()
	if root == null:
		return _cannot("no scene is open in the Godot editor")
	var text: String = (raw as String).strip_edges() if raw is String else ""
	if text.is_empty():
		return _cannot("node_path is required (use '.' for scene root)")
	if text == ".":
		return root
	var path: NodePath = NodePath(text)
	if path.is_absolute():
		return _cannot(("node not found: %s. Paths start below the scene's top node, for example 'Room/Crate'; '.' "
				+ "is the top node.") % text)
	var node: Node = root.get_node_or_null(path)
	# The name of the top node means the top node, unless a child has the same name.
	var top: String = str(root.name)
	if node == null and text == top:
		return root
	if node == null and text.begins_with(top + "/"):
		node = root.get_node_or_null(NodePath(text.trim_prefix(top + "/")))
	if node == null or (node != root and not root.is_ancestor_of(node)):
		return _cannot("node not found: %s%s" % [text, _same_name_hint(root, text.get_file())])
	return node


func _same_name_hint(root: Node, wanted: String) -> String:
	var found: PackedStringArray = PackedStringArray()
	for node: Node in root.find_children("*", "", true, false):
		if str(node.name).to_lower() == wanted.to_lower():
			found.append(str(root.get_path_to(node)))
			if found.size() == 3:
				break
	return "" if found.is_empty() else ". Did you mean %s?" % " or ".join(found)


## Like _find_node(), but only for nodes that are saved with the open scene itself.
func _find_own_node(raw: Variant, may_be_top: bool = true) -> Node:
	var node: Node = _find_node(raw)
	if node == null:
		return null
	var root: Node = _edited_root()
	if node == root:
		return node if may_be_top else _cannot("The scene's top node cannot be deleted or copied here.")
	if node.owner == root:
		return node
	var holder: Node = node.owner
	if holder != null and holder.scene_file_path != "":
		return _cannot("'%s' is a part of the placed scene %s. Open that scene to change it." % [
			_path_of(node), holder.scene_file_path])
	return _cannot("'%s' is not saved with this scene (a script made it), so it cannot be changed here." % _path_of(node))


## The first folder link on the way to a file, or an empty text. The file itself need not exist.
static func _link_on_the_way(parts: PackedStringArray) -> String:
	var folder: String = "res://"
	for part: String in parts:
		var dir: DirAccess = DirAccess.open(folder)
		folder = folder.path_join(part)
		if dir != null and dir.is_link(part):
			return folder
	return ""


## What a folder holds instead of the wanted name: twelve names at most, the most similar ones first.
static func _instead(names: PackedStringArray, wanted: String, folder: String) -> String:
	var likeness: Dictionary[String, float] = {}
	for entry: String in names:
		if not entry.begins_with(".") and not entry.get_extension() in ["import", "uid"]:
			likeness[entry] = entry.to_lower().similarity(wanted.to_lower())
	if likeness.is_empty():
		return ". Nothing of that kind lies in %s." % folder
	var there: Array[String] = likeness.keys()
	there.sort_custom(func(a: String, b: String) -> bool:
		return likeness[a] > likeness[b] if likeness[a] != likeness[b] else a < b)
	var more: String = " and %d more" % (there.size() - 12) if there.size() > 12 else ""
	return ". %s holds: %s%s." % [folder, ", ".join(there.slice(0, 12)), more]


## Checks a path of a file in the project and returns it as Godot spells it, or "".
func _project_file(raw: Variant, what: String) -> String:
	_why = ""
	var text: String = (raw as String).strip_edges().replace("\\", "/") if raw is String else ""
	if text.begins_with("uid://"):
		var id: int = ResourceUID.text_to_id(text)
		if id == ResourceUID.INVALID_ID or not ResourceUID.has_id(id):
			_why = "%s not found: %s" % [what, text]
			return ""
		text = ResourceUID.get_id_path(id)
	var relative: String = text.trim_prefix("res://")
	var parts: PackedStringArray = relative.split("/")
	if relative.is_empty() or relative.contains(":") or parts.has("..") or parts.has(".") or parts.has(""):
		_why = ("invalid or escaping %s path: '%s'. Use a path inside the project, for example "
				+ "res://rooms/cellar.tscn.") % [what, text]
		return ""
	var link: String = _link_on_the_way(parts)
	if not link.is_empty():
		_why = "res://%s is reached through the folder link %s. %s" % [relative, link, LINK_RULE]
		return ""
	var folder: String = "res://"
	for i: int in parts.size():
		var dir: DirAccess = DirAccess.open(folder)
		var names: PackedStringArray = PackedStringArray()
		if dir != null:
			names = dir.get_files() if i == parts.size() - 1 else dir.get_directories()
		if not names.has(parts[i]):
			_why = "%s not found: res://%s" % [what, relative]
			for entry: String in names:
				# Windows ignores capital letters. Godot does not: it would treat the same
				# file as a second scene and rename it when saving.
				if entry.to_lower() == parts[i].to_lower():
					_why += ". The name is spelled %s." % folder.path_join(entry)
					return ""
			_why += _instead(names, parts[i], folder) if dir != null else ""
			return ""
		folder = folder.path_join(parts[i])
	return folder


static func _dependency_path(row: String) -> String:
	# One section: the path. Three sections: "uid::(empty)::path".
	var sections: PackedStringArray = row.split("::")
	if sections.size() >= 3 and sections[0].begins_with("uid://"):
		var id: int = ResourceUID.text_to_id(sections[0])
		if id != ResourceUID.INVALID_ID and ResourceUID.has_id(id):
			return ResourceUID.get_id_path(id)
	return sections[sections.size() - 1] if sections.size() >= 3 else sections[0]


## Files a scene needs but that are not there. Follows scenes inside scenes.
func _missing_parts(path: String, seen: Dictionary = {}) -> PackedStringArray:
	var missing: PackedStringArray = PackedStringArray()
	seen[path] = true
	for row: String in ResourceLoader.get_dependencies(path):
		var part: String = _dependency_path(row)
		if part.is_empty() or seen.has(part):
			continue
		seen[part] = true
		if not ResourceLoader.exists(part):
			missing.append(part)
		elif part.get_extension() in ["tscn", "scn"]:
			missing.append_array(_missing_parts(part, seen))
	return missing


## True when the scene file at path contains the scene wanted, directly or further down.
func _scene_contains(path: String, wanted: String, seen: Dictionary = {}) -> bool:
	if path == wanted:
		return true
	seen[path] = true
	for row: String in ResourceLoader.get_dependencies(path):
		var part: String = _dependency_path(row)
		if part.get_extension() in ["tscn", "scn"] and not seen.has(part) and _scene_contains(part, wanted, seen):
			return true
	return false


## Loads a scene file completely before anything is done with it, so that a damaged file is
## refused instead of half used.
func _load_scene(path: String, from_disk: bool = false) -> PackedScene:
	_why = ""
	var missing: PackedStringArray = _missing_parts(path)
	if not missing.is_empty():
		return _cannot("%s needs files that are not there: %s" % [path, ", ".join(missing.slice(0, 5))])
	var mode: ResourceLoader.CacheMode = ResourceLoader.CACHE_MODE_IGNORE
	if ResourceLoader.has_cached(path) and not from_disk:
		mode = ResourceLoader.CACHE_MODE_REUSE
	var errors: ErrorLog = ErrorLog.new()
	OS.add_logger(errors)
	var found: Resource = ResourceLoader.load(path, "", mode)
	OS.remove_logger(errors)
	if found == null:
		var said: String = errors.first()
		if not said.is_empty():
			said = " Godot says: " + said
		return _cannot("%s cannot be loaded; the file is damaged or not a scene.%s" % [path, said])
	if not found is PackedScene:
		return _cannot("%s is not a scene, it is %s." % [path, _a(found.get_class())])
	if not (found as PackedScene).can_instantiate():
		return _cannot("%s is an empty scene file." % path)
	return found as PackedScene


# --- Reading ----------------------------------------------------------------------------

func _cmd_ping() -> Dictionary:
	var root: Node = _edited_root()
	var out: Dictionary = {
		"status": "ok",
		"protocol": PROTOCOL_VERSION,
		"project": str(ProjectSettings.get_setting("application/config/name", "")),
		"project_dir": ProjectSettings.globalize_path("res://"),
		"godot": str(Engine.get_version_info().get("string", "")),
		"open_scene": root.scene_file_path if root != null else "",
		"open_root": str(root.name) if root != null else "",
		"view_in_front": _front_view(),
	}
	if _step_is_open():
		out["status"] = "changes are not possible now"
		out["note"] = STUCK
	return out


## The name of the button (2D, 3D, Script, ...) that is pressed at the top of the editor.
func _front_view() -> String:
	if _view_in_front.is_empty():  # nobody has changed the view since the start
		for kind: String in VIEW_NAMES:
			for view: Node in EditorInterface.get_base_control().find_children("*", kind, true, false):
				if view is Control and (view as Control).is_visible_in_tree():
					return str(VIEW_NAMES[kind])
	return _view_in_front


func _whole(raw: Variant, fallback: int, least: int, most: int) -> int:
	return clampi(int(raw), least, most) if raw is int or raw is float else fallback


func _cmd_get_scene_tree(params: Dictionary) -> Dictionary:
	var start: Node = _find_node(params.get("node_path", "."))
	if start == null:
		return _error(_why)
	var left: Array[int] = [2000]
	var depth: int = _whole(params.get("max_depth"), 3, 1, 8)
	var most: int = _whole(params.get("max_children"), 60, 1, 1000)
	var first: int = _whole(params.get("first_child"), 0, 0, 1000000)
	var tree: Dictionary = _describe(start, 0, depth, most, first, left)
	var out: Dictionary = {"scene_path": _edited_root().scene_file_path, "tree": tree}
	if left[0] <= 0:
		out["note"] = "Only the first 2000 nodes are listed. Ask for a part of the scene with node_path."
	if _changed_outside(_edited_root().scene_file_path):
		out["file_note"] = ("%s has changed on the disk since Godot read it; listed is the older version in the editor. "
				+ "editor_open_scene loads the new one.") % _edited_root().scene_file_path
	return out


func _describe(node: Node, depth: int, max_depth: int, most: int, first: int, left: Array[int]) -> Dictionary:
	left[0] -= 1
	var info: Dictionary = {
		"name": str(node.name),
		"path": _path_of(node),
		"type": node.get_class(),
		"child_count": node.get_child_count(),
	}
	var script: Script = node.get_script() as Script
	if script != null:
		info["script"] = script.resource_path
	if node.scene_file_path != "" and node != _edited_root():
		info["instance"] = node.scene_file_path
	if node is Node3D:
		var n3: Node3D = node as Node3D
		info["pos"] = _json_safe(n3.position)
		info["rot_deg"] = _json_safe(n3.rotation_degrees)
		if not n3.scale.is_equal_approx(Vector3.ONE):
			info["scale"] = _json_safe(n3.scale)
		if not n3.visible:
			info["visible"] = false
	elif node is Node2D:
		var n2: Node2D = node as Node2D
		info["pos"] = _json_safe(n2.position)
		info["rot_deg"] = _json_safe(n2.rotation_degrees)
		if not n2.scale.is_equal_approx(Vector2.ONE):
			info["scale"] = _json_safe(n2.scale)
		if not n2.visible:
			info["visible"] = false
	elif node is Control:
		var c: Control = node as Control
		info["pos"] = _json_safe(c.position)
		info["size"] = _json_safe(c.size)
		if not is_zero_approx(c.rotation):
			info["rot_deg"] = _json_safe(c.rotation_degrees)
		if not c.scale.is_equal_approx(Vector2.ONE):
			info["scale"] = _json_safe(c.scale)
		info["visible"] = c.visible
	if depth >= max_depth or node.get_child_count() == 0:
		return info
	var kids: Array = []
	var last: int = mini(node.get_child_count(), first + most)
	for i: int in range(first, last):
		if left[0] <= 0:
			last = i
			break
		kids.append(_describe(node.get_child(i), depth + 1, max_depth, most, 0, left))
	if last < node.get_child_count():
		kids.append({"truncated": node.get_child_count() - last, "next_first_child": last})
	info["children"] = kids
	return info


func _cmd_get_selection() -> Dictionary:
	var root: Node = _edited_root()
	if root == null:
		return _error("no scene is open in the Godot editor")
	var items: Array = []
	var left: Array[int] = [2000]
	for node: Node in EditorInterface.get_selection().get_selected_nodes():
		if node == root or root.is_ancestor_of(node):
			items.append(_describe(node, 0, 0, 1, 0, left))
	return {"count": items.size(), "selected": items}


func _cmd_inspect_node(params: Dictionary) -> Dictionary:
	var node: Node = _find_node(params.get("node_path", ""))
	if node == null:
		return _error(_why)
	var info: Dictionary = _describe(node, 0, 1, 60, 0, [200])
	var groups: Array[String] = []
	for group: StringName in node.get_groups():
		if not str(group).begins_with("_"):
			groups.append(str(group))
	info["groups"] = groups
	info["exports"] = _script_values(node)
	info["changed_values"] = _changed_values(node, info["exports"] as Dictionary)
	return info


## The values a script shows in the Inspector. The script is asked, because the node itself
## does not mark them when the script has no @tool line.
func _script_values(object: Object) -> Dictionary:
	var values: Dictionary = {}
	var script: Script = object.get_script() as Script
	if script == null:
		return values
	for row: Dictionary in script.get_script_property_list():
		if (int(row.get("usage", 0)) & PROPERTY_USAGE_EDITOR) != 0 and not str(row.get("name", "")).ends_with(".gd"):
			var property: String = str(row["name"])
			values[property] = _fit(_json_safe(object.get(property)))
	return values


## Every value in the Inspector that is not the standard one of its class.
func _changed_values(object: Object, already: Dictionary = {}, depth: int = 0) -> Dictionary:
	var values: Dictionary = {}
	var headings: int = PROPERTY_USAGE_GROUP | PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_SUBGROUP
	for row: Dictionary in object.get_property_list():
		var property: String = str(row.get("name", ""))
		var usage: int = int(row.get("usage", 0))
		if (usage & PROPERTY_USAGE_EDITOR) == 0 or (usage & headings) != 0:
			continue
		if property == "script" or property.begins_with("resource_") or already.has(property):
			continue
		var value: Variant = object.get(property)
		if value == null or _same_value(value, ClassDB.class_get_property_default_value(object.get_class(), property)):
			continue
		if object.property_can_revert(property) and _same_value(value, object.property_get_revert(property)):
			continue  # the colour of a collision shape comes from the project settings
		values[property] = _fit(_json_safe(value, depth))
	return values


## Keeps one long value from filling the whole answer.
static func _fit(value: Variant) -> Variant:
	var text: String = JSON.stringify(value)
	return value if text.length() <= 5000 else _beginning(text)


static func _beginning(text: String) -> String:
	return "%s ... (the beginning; %d characters in all)" % [text.left(1000), text.length()]


# --- Changing ---------------------------------------------------------------------------

func _own_history() -> UndoRedo:
	return get_undo_redo().get_history_undo_redo(get_undo_redo().get_object_history_id(_edited_root()))


## True while an undo step is open that somebody else has begun. It would swallow the steps of the bridge and carry them
## out when it is finished, maybe much later. For an object outside the scene Godot names the history of that step.
func _step_is_open() -> bool:
	var history: EditorUndoRedoManager = get_undo_redo()
	return history.get_history_undo_redo(history.get_object_history_id(self)).get_history_count() < 0


## Begins an undo step, or returns null when Godot would not carry it out.
func _begin_step(text: String) -> EditorUndoRedoManager:
	if _step_is_open():
		_why = STUCK
		return null
	var history: EditorUndoRedoManager = get_undo_redo()
	history.create_action(STEP + text, UndoRedo.MERGE_DISABLE, _edited_root())
	return history


## Ends the step and says whether Godot has really taken it.
func _end_step(history: EditorUndoRedoManager, execute: bool = true) -> bool:
	var version: int = _own_history().get_version()
	history.commit_action(execute)
	if _own_history().get_version() != version:
		return true
	_why = STUCK
	return false


## The container that decides where this control lies, or null.
static func _placed_by(node: Node, parent: Node) -> Container:
	return parent as Container if node is Control and not (node as Control).top_level else null


## Reads position, rotation_degrees and scale for this kind of node. Returns the property
## values; _why is set when one of them does not fit.
func _placement(node: Node, params: Dictionary, parent: Node) -> Dictionary:
	_why = ""
	var rows: Dictionary = {}
	var flat: bool = node is Node2D or node is Control
	for key: StringName in [&"position", &"rotation_degrees", &"scale"]:
		if not params.has(key) or params[key] == null:
			continue
		if not flat and not node is Node3D:
			_why = "a %s has no %s; only 3D nodes, 2D nodes and screen controls have one" % [node.get_class(), key]
			return {}
		if _placed_by(node, parent) != null:
			_why = _container_rule(key, parent)
			return {}
		if flat and key == &"rotation_degrees" and (params[key] is float or params[key] is int):
			rows[key] = float(params[key])
			continue
		var numbers: PackedFloat64Array = _numbers(params[key], 0)
		if not _why.is_empty() or (numbers.size() != 3 and not (flat and numbers.size() == 2)):
			var reason: String = " (%s)" % _why if _why.ends_with("too large for Godot") else ""
			_why = "parameter '%s' must be a 3-number array [x, y, z]%s%s" % [
				key, " or [x, y] for this 2D node" if flat else "", reason]
			return {}
		if not flat:
			rows[key] = Vector3(numbers[0], numbers[1], numbers[2])
		elif key == &"rotation_degrees":
			if numbers.size() != 3 or numbers[0] != 0.0 or numbers[1] != 0.0:
				_why = "a 2D node turns only about one axis: send rotation_degrees as [0, 0, angle]"
				return {}
			rows[key] = numbers[2]
		else:
			var third: float = numbers[2] if numbers.size() == 3 else 0.0
			if third != 0.0 and not (key == &"scale" and third == 1.0):
				_why = "a 2D node has no third %s: send [x, y]" % key
				return {}
			rows[key] = Vector2(numbers[0], numbers[1])
		var tiny: bool = absf(numbers[0]) < 1.0e-30 or absf(numbers[1]) < 1.0e-30
		if key == &"scale" and (tiny or (not flat and absf(numbers[2]) < 1.0e-30)):
			_why = "a scale of 0 makes the node unusable; set visible to false to hide it"
			return {}
	return rows


static func _container_rule(property: String, container: Node) -> String:
	return ("the %s '%s' decides about the %s of what lies in it. Leave that out, change the container or the order of "
			+ "its children, or put the node somewhere else") % [container.get_class(), container.name, property]


## Everything that Godot would write into the scene file about this node.
static func _kept_values(node: Node) -> Dictionary:
	var values: Dictionary = {}
	for row: Dictionary in node.get_property_list():
		if (int(row.get("usage", 0)) & PROPERTY_USAGE_STORAGE) != 0:
			values[StringName(str(row["name"]))] = node.get(str(row["name"]))
	return values


static func _identical(a: Variant, b: Variant) -> bool:
	return is_same(a, b) or (typeof(a) == typeof(b) and a == b)


## Half a second after a change of a node's description Godot 4.8 draws a tooltip in the Scene dock without checking that
## the node still exists. A person hardly ever deletes it that fast, an assistant does, and the editor crashed. So this
## one change, and its undo, do not send the signal that starts the drawing.
static func _put_values(node: Node, values: Dictionary) -> void:
	var quietly: bool = values.has(&"editor_description")
	if quietly:
		node.set_block_signals(true)
	for property: StringName in values:
		node.set(property, values[property])
	if quietly:
		node.set_block_signals(false)


## The values of one state of a node that are different in another one, those in "first" before all others.
static func _different(here: Dictionary, there: Dictionary, first: Array) -> Dictionary:
	var values: Dictionary = {}
	for property: StringName in first + there.keys():
		if there.has(property) and not values.has(property) and not _identical(there[property], here.get(property)):
			values[property] = there[property]
	for property: StringName in here:
		if not there.has(property) and str(property).begins_with("metadata/"):
			values[property] = null
	return values


## Puts values into a node and adds to them whatever else it takes to bring the node into that state.
static func _complete(node: Node, values: Dictionary, state: Dictionary) -> void:
	for attempt: int in 4:
		_put_values(node, values)
		var missed: Dictionary = _different(_kept_values(node), state, [])
		if missed.is_empty():
			return
		for property: StringName in missed:
			values.erase(property)  # it has to come later than it did
			values[property] = missed[property]


## Puts values into a node. Answers with the two sides of an undo step, [values for redo, values for undo], or with
## nothing when the node is as it was. Godot often changes more than it was asked to: a new anchor moves the edges, a
## shorter list loses entries, and the way back does such things too. So both ways are tried here, and what they miss is
## added. First comes what was asked for: a 3D node keeps the turn that a person has typed, for example 270 degrees, only
## as long as nobody writes its whole transform. The setters of a script's own variables run only once, because they may
## do anything.
func _set_values(node: Node, asked: Dictionary) -> Array[Dictionary]:
	var own: bool = asked.keys().any(func(property: StringName) -> bool: return _is_from_script(node, str(property)))
	var before: Dictionary = _kept_values(node)
	var new: Dictionary = asked.duplicate()
	var old: Dictionary = {}
	for property: StringName in asked:
		var value: Variant = before[property] if before.has(property) else node.get(property)
		if own or not _identical(value, asked[property]):
			old[property] = value
		else:
			new.erase(property)
	_put_values(node, new)
	var after: Dictionary = _kept_values(node)
	var moved: Dictionary = _different(after, before, new.keys())
	for property: StringName in old.keys():
		if _identical(old[property], node.get(property)):
			old.erase(property)
	if moved.is_empty() and old.is_empty():
		return []
	if own:
		return [new, old if moved.is_empty() else moved]
	_complete(node, old, before)
	_complete(node, new, after)
	return [new, old]


## Makes an undo step out of a change that _set_values() has just made.
func _record(text: String, node: Node, sides: Array[Dictionary]) -> bool:
	var history: EditorUndoRedoManager = _begin_step(text)
	if history == null:
		_put_values(node, sides[1])
		return false
	var quietly: bool = sides.any(func(side: Dictionary) -> bool: return side.has(&"editor_description"))
	if quietly:
		history.add_do_method(node, &"set_block_signals", true)
		history.add_undo_method(node, &"set_block_signals", true)
	for property: StringName in sides[0]:
		history.add_do_property(node, property, sides[0][property])
	for property: StringName in sides[1]:
		history.add_undo_property(node, property, sides[1][property])
	if quietly:
		history.add_do_method(node, &"set_block_signals", false)
		history.add_undo_method(node, &"set_block_signals", false)
	if _end_step(history, false):
		return true
	_put_values(node, sides[1])
	return false


func _cmd_set_transform(params: Dictionary) -> Dictionary:
	var node: Node = _find_own_node(params.get("node_path", ""))
	if node == null:
		return _error(_why)
	var rows: Dictionary = _placement(node, params, node.get_parent() if node != _edited_root() else null)
	if not _why.is_empty():
		return _error("'%s' was not moved: %s" % [node.name, _why] if _why.begins_with("the ") else _why)
	if rows.is_empty():
		return _error("Give at least one of position, rotation_degrees and scale.")
	if rows.has(&"rotation_degrees"):
		# Godot keeps radians. Only they come back to the last digit when the change is undone.
		var turn: Variant = rows[&"rotation_degrees"]
		rows.erase(&"rotation_degrees")
		rows[&"rotation"] = Vector3(deg_to_rad(turn.x), deg_to_rad(turn.y), deg_to_rad(turn.z)) if turn is Vector3 \
				else deg_to_rad(turn)
	var sides: Array[Dictionary] = _set_values(node, rows)
	if not sides.is_empty() and not _record("set transform of %s" % node.name, node, sides):
		return _error(_why)
	var out: Dictionary = {
		"node": _path_of(node),
		"position": _json_safe(node.get("position")),
		"rotation_degrees": _json_safe(node.get("rotation_degrees")),
		"scale": _json_safe(node.get("scale")),
	}
	if sides.is_empty():
		out["note"] = SAME_ALREADY
	for key: StringName in rows:
		if not sides.is_empty() and not _decided_by(node, str(key)).is_empty():
			out["note"] = _decided_by(node, str(key))
			break
		if not _same_value(node.get(key), rows[key]):
			out["note"] = "Godot keeps another %s than the one asked for; a script of this node may decide about it." % key
	return out


## Says who puts a node back into its place, whatever is set here, or gives an empty text.
func _decided_by(node: Node, property: String) -> String:
	var part: String = "rotation" if property == "rotation_degrees" else property
	if not part in ["position", "rotation", "scale"]:
		return ""
	var again: String = " Godot will put it back, at the latest when the scene is opened again."
	var on_path: bool = node is PathFollow3D and node.get_parent() is Path3D and (part == "position"
			or part == "rotation" and (node as PathFollow3D).rotation_mode != PathFollow3D.ROTATION_NONE)
	if on_path or node is PathFollow2D and node.get_parent() is Path2D and (part == "position"
			or part == "rotation" and (node as PathFollow2D).rotates):
		return "The path '%s' decides about the %s of this node.%s Set 'progress' instead." % [node.get_parent().name, part, again]
	if node is BoneAttachment3D and not (node as BoneAttachment3D).override_pose \
			and (node.get_parent() is Skeleton3D or (node as BoneAttachment3D).use_external_skeleton):
		return "The bone '%s' decides about the %s of this node.%s" % [(node as BoneAttachment3D).bone_name, part, again]
	var kind: String = "RemoteTransform3D" if node is Node3D else "RemoteTransform2D"
	for remote: Node in _scene_nodes():
		if remote.is_class(kind) and bool(remote.get("update_" + part)) \
				and remote.get_node_or_null(remote.get("remote_path") as NodePath) == node:
			return "'%s' (%s) decides about the %s of this node.%s Move that one instead." % [_path_of(remote), kind, part, again]
		var tree: AnimationTree = remote as AnimationTree
		if tree != null and tree.active:
			for track: Array in _tracks_to(tree, node):
				if (track[0] as Animation).track_get_path(int(track[1])).get_concatenated_subnames().get_slice(":", 0) == part:
					return "The running AnimationTree '%s' moves this node, so the %s changes by itself." % [_path_of(tree), part]
	return ""


## All nodes of the scene that are saved with it.
func _scene_nodes() -> Array[Node]:
	var root: Node = _edited_root()
	var found: Array[Node] = [root]
	for node: Node in root.find_children("*", "", true, false):
		if node.owner == root or node.owner != null and root.is_editable_instance(node.owner):
			found.append(node)
	return found


static func _in_branch(node: Node, top: Node) -> bool:
	return node != null and (node == top or top.is_ancestor_of(node))


## Where the paths of an animation begin.
static func _animation_root(mixer: AnimationMixer) -> Node:
	return mixer.get_node_or_null(mixer.root_node) if not mixer.root_node.is_empty() else null


## The tracks that lead to a node or to something below it: [animation, number of the track, name of the animation].
static func _tracks_to(mixer: AnimationMixer, top: Node) -> Array[Array]:
	var found: Array[Array] = []
	var start: Node = _animation_root(mixer)
	if start == null:
		return found
	for title: StringName in mixer.get_animation_list():
		var animation: Animation = mixer.get_animation(title)
		for i: int in animation.get_track_count():
			if _in_branch(_node_at(start, animation.track_get_path(i)), top):
				found.append([animation, i, str(title)])
	return found


## The node of a path, whatever value the path names behind a colon.
static func _node_at(start: Node, path: NodePath) -> Node:
	var names: String = str(path).get_slice(":", 0)
	return start.get_node_or_null(NodePath(names)) if start != null and not names.is_empty() else null


func _property_row(object: Object, property: String) -> Dictionary:
	for row: Dictionary in object.get_property_list():
		if str(row.get("name", "")) == property and (int(row.get("usage", 0)) & PROPERTY_USAGE_EDITOR) != 0:
			return row
	return {}


## Some angles are shown in degrees in the Inspector but kept in radians in scripts and files. For these the
## largest angle that makes sense, in degrees, else 0. A wheel may turn as many degrees per second as it likes.
static func _angle_limit(row: Dictionary) -> float:
	var hint: String = str(row.get("hint_string", ""))
	if not hint.contains("radians_as_degrees"):
		return 0.0
	if hint.contains("\u00b0/s"):
		return INF
	var ends: PackedStringArray = hint.split(",")
	return maxf(360.0, maxf(absf(ends[0].to_float()), absf(ends[1].to_float()) if ends.size() > 1 else 0.0))


static func _in_degrees(radians: Variant) -> Variant:
	if radians is Vector3 or radians is Vector2:
		return radians * (180.0 / PI)
	return rad_to_deg(float(radians)) if radians is float or radians is int else null


static func _flat_numbers(value: Variant) -> PackedFloat64Array:
	if value is Vector3:
		return PackedFloat64Array([value.x, value.y, value.z])
	if value is Vector2:
		return PackedFloat64Array([value.x, value.y])
	return PackedFloat64Array([value]) if value is float else PackedFloat64Array()


func _cmd_set_property(params: Dictionary) -> Dictionary:
	var node: Node = _find_own_node(params.get("node_path", ""))
	if node == null:
		return _error(_why)
	var property: String = str(params.get("property", "")).strip_edges()
	if property.is_empty():
		return _error("property name is required")
	if not params.has("value"):
		return _error("a value is required; send null to empty a slot")
	if property == "script":
		return _error("a script cannot be attached or changed through the bridge. A person can drag it from the FileSystem "
				+ "panel onto the node; after that its values can be set here")
	if property == "name":
		return _error("a node cannot be renamed through the bridge, because other nodes may refer to it by its name. A "
				+ "person can rename it in the Scene panel (F2), and Godot then corrects those paths")
	if property in ["owner", "scene_file_path", "unique_name_in_owner"]:
		return _error("property changes to node identity or ownership are not supported")
	if property == "rotation_degrees" and (node is Node3D or node is Node2D or node is Control):
		# Scripts use this name. Godot does not list it, because the Inspector shows it as Rotation.
		var angles: Variant = [] if params["value"] == null else params["value"]
		var turned: Dictionary = _cmd_set_transform({"node_path": params["node_path"], property: angles})
		if turned.has("_error"):
			return turned
		var answer: Dictionary = {"node": turned["node"], "property": property, "value": turned[property]}
		if turned.has("note"):
			answer["note"] = turned["note"]
		return answer
	var row: Dictionary = _property_row(node, property)
	if row.is_empty():
		var hint: String = _property_hint(node, property)
		return _error("node '%s' has no property '%s' that can be edited%s" % [node.name, property, hint])
	var not_changed: String = "'%s' of '%s' was not changed: " % [property, node.name]
	if (int(row.get("usage", 0)) & PROPERTY_USAGE_READ_ONLY) != 0:
		var container: Container = _placed_by(node, node.get_parent()) if node != _edited_root() else null
		if container != null and property in ["position", "size", "rotation", "scale"]:
			return _error(not_changed + _container_rule(property, container))
		return _error(not_changed + "Godot shows it in the Inspector, but it cannot be edited there now")
	var before: Variant = node.get(property)
	var raw: Variant = _unpacked(params["value"], row, before)
	if _depth(raw, DEEPEST) > DEEPEST:
		return _error(not_changed + "a list can hold lists inside lists, but at most %d levels deep" % DEEPEST)
	var paint: BaseMaterial3D = _recoloured(node, row, raw)
	var start: Node = node  # where a node path begins
	if node is AnimationMixer and property == "root_motion_track" and _animation_root(node as AnimationMixer) != null:
		start = _animation_root(node as AnimationMixer)
		if raw is String and (raw as String).strip_edges().begins_with("."):
			var meant: Node = _node_at(node, NodePath((raw as String).strip_edges()))
			if meant != null:
				var names: PackedStringArray = (raw as String).strip_edges().split(":", true, 1)
				raw = str(start.get_path_to(meant)) + (":" + names[1] if names.size() > 1 else "")
	var wanted: Variant = paint if paint != null else _convert(raw, row, before, start)
	if not _why.is_empty():
		return _error(not_changed + _why)
	var limit: float = _angle_limit(row)
	if limit > 0.0:
		var degrees: Variant = _in_degrees(wanted)
		for turn: float in _flat_numbers(degrees):
			if absf(turn) > limit + 0.01:
				return _error(("%sthis angle is in radians, and the value would be %s degrees. A right angle is "
						+ "1.5708%s") % [not_changed, JSON.stringify(_json_safe(degrees)),
						"; or use rotation_degrees." if property == "rotation" else "."])
	var problem: String = _range_problem(node, row, wanted)
	if not problem.is_empty():
		return _error(not_changed + problem)
	var sides: Array[Dictionary] = _set_values(node, {StringName(property): wanted})
	var stored: Variant = node.get(property)
	if not _same_value(stored, wanted) and _same_value(stored, before):
		if not sides.is_empty():
			_put_values(node, sides[1])  # whatever Godot changed on the way
		return _error("Godot did not take the value for '%s' of '%s'. The old value is still there: %s" % [
			property, node.name, JSON.stringify(_fit(_json_safe(stored)))])
	if not sides.is_empty() and not _record("set %s.%s" % [node.name, property], node, sides):
		return _error(_why)
	var out: Dictionary = {"node": _path_of(node), "property": property, "value": _fit(_json_safe(stored))}
	if limit > 0.0:
		out["in_degrees"] = _json_safe(_in_degrees(stored))
	if sides.is_empty():
		out["note"] = SAME_ALREADY
	elif paint != null:
		out["note"] = "This part now has a material of its own in this colour. No file was changed."
	elif wanted == null and stored != null:
		out["note"] = "null has put the standard value back."
	elif not _decided_by(node, property).is_empty():
		out["note"] = _decided_by(node, property)
	elif not _same_value(stored, wanted):
		out["note"] = "Godot changed the value itself; asked for was %s." % JSON.stringify(_fit(_json_safe(wanted)))
	elif wanted is NodePath and not (wanted as NodePath).is_empty() and _node_at(start, wanted as NodePath) == null:
		out["note"] = "There is no node at this path now."
	return out


## A list, a table or null that was sent as text, for a property that is no text itself.
static func _unpacked(raw: Variant, row: Dictionary, current: Variant) -> Variant:
	var type: int = int(row.get("type", TYPE_NIL))
	if type == TYPE_NIL:
		type = typeof(current)
	if not raw is String or type in [TYPE_NIL, TYPE_STRING, TYPE_STRING_NAME, TYPE_NODE_PATH]:
		return raw
	var text: String = (raw as String).strip_edges()
	if text == "null" and type == TYPE_OBJECT:
		return null
	var parser: JSON = JSON.new()
	if text.left(1) in ["[", "{"] and parser.parse(text) == OK:
		return parser.data
	return raw


## Refuses numbers that the Inspector would not take either, and counts that make no sense: a slip such as 2147483647
## entries would use up the memory of the whole PC within a minute.
static func _range_problem(node: Node, row: Dictionary, value: Variant) -> String:
	var own: Array = OWN_LIMITS.get(str(row["name"]), [])
	if not own.is_empty() and (value is int or value is Vector2i) and not _is_from_script(node, str(row["name"])):
		var pair: Vector2i = value if value is Vector2i else Vector2i(value, value)
		if mini(pair.x, pair.y) < own[0] or maxi(pair.x, pair.y) > own[1]:
			return "it goes from %d to %d here; sent was %s" % [own[0], own[1],
					_shown([pair.x, pair.y] if value is Vector2i else value)]
	if not value is int and not value is float:
		return ""
	var number: float = float(value)
	var floor_view: RootMotionView = node as RootMotionView
	if floor_view != null and str(row["name"]) in ["radius", "cell_size"]:
		var cells: float = number / floor_view.cell_size if row["name"] == "radius" else floor_view.radius / number
		if cells > MOST_CELLS or not is_finite(cells):
			return ("the floor would get %s cells to each side, and that could use up the memory of the PC. The bridge allows "
					+ "%d: the radius may be up to %d times the cell size") % [_shown(ceilf(cells)), int(MOST_CELLS), int(MOST_CELLS)]
	var most_here: float = LARGEST_COUNT
	var hint: int = int(row.get("hint", PROPERTY_HINT_NONE))
	var outside: String = _outside(row, number, value)
	if not outside.is_empty():
		return outside
	var ends: PackedStringArray = str(row.get("hint_string", "")).replace(" ", "").split(",")
	if hint == PROPERTY_HINT_RANGE and ends.size() > 1 and ends[0].is_valid_float() and ends[1].is_valid_float():
		most_here = maxf(most_here, 100.0 * maxf(absf(ends[0].to_float()), absf(ends[1].to_float())))
	if not value is int or _is_from_script(node, str(row["name"])):
		return ""  # whole numbers of a script may be as large as they like
	if (int(row.get("usage", 0)) & PROPERTY_USAGE_ARRAY) != 0 and (number < 0.0 or number > MOST_ENTRIES):
		return "it is the length of a list and goes from 0 to %d here; sent was %s" % [MOST_ENTRIES, _shown(value)]
	if number < -2147483648.0 or number > 4294967295.0:
		return "the number %s is too large for Godot" % _shown(value)
	var standard: Variant = ClassDB.class_get_property_default_value(node.get_class(), str(row["name"]))
	if standard is int:
		most_here = maxf(most_here, 100.0 * absf(float(standard)))
	if hint in [PROPERTY_HINT_NONE, PROPERTY_HINT_RANGE] and absf(number) > most_here:
		return ("%s is far more than this number is made for, and could use up the memory of the PC. The bridge sets at "
				+ "most %s; a person can type more in the Inspector") % [_shown(value), _shown(most_here)]
	return ""


## Refuses a number outside the limits that the Inspector shows for it.
static func _outside(row: Dictionary, number: float, value: Variant) -> String:
	var ends: PackedStringArray = str(row.get("hint_string", "")).replace(" ", "").split(",")
	if int(row.get("hint", 0)) != PROPERTY_HINT_RANGE or ends.size() < 2 \
			or not ends[0].is_valid_float() or not ends[1].is_valid_float():
		return ""
	var least: float = ends[0].to_float()
	var most: float = ends[1].to_float()
	var shown: float = rad_to_deg(number) if ends.has("radians_as_degrees") else number
	var slack: float = 0.00001 * maxf(absf(least), absf(most))
	if (shown < least - slack and not ends.has("or_less")) or (shown > most + slack and not ends.has("or_greater")):
		return "it goes from %s to %s%s, as in the Inspector; sent was %s" % [ends[0], ends[1],
				" degrees" if ends.has("radians_as_degrees") else "", _shown(value)]
	return ""


static func _is_from_script(node: Node, property: String) -> bool:
	var script: Script = node.get_script() as Script
	if script == null:
		return false
	return script.get_script_property_list().any(func(row: Dictionary) -> bool: return str(row["name"]) == property)


func _property_hint(object: Object, wanted: String) -> String:
	if wanted in ["transform", "basis", "quaternion"] or wanted.begins_with("global_"):
		return ". Use editor_set_transform with position, rotation_degrees and scale"
	if wanted in ["groups", "group"]:
		return ". Groups cannot be changed through the bridge; a person can do it in Godot's Groups panel"
	if wanted.contains(":"):
		var slot: String = wanted.get_slice(":", 0)
		return (". Values inside a material, a mesh or a shape cannot be set through the bridge. "
				+ ("For a new colour set '%s' itself to a colour" % slot if slot.contains("material")
				else "For another size set the scale, or add the part again"))
	var best: String = ""
	var likeness: float = 0.6
	for row: Dictionary in object.get_property_list():
		if (int(row.get("usage", 0)) & PROPERTY_USAGE_EDITOR) != 0:
			var close: float = str(row["name"]).similarity(wanted)
			if close > likeness:
				likeness = close
				best = str(row["name"])
	return "" if best.is_empty() else ". Did you mean '%s'?" % best


func _parent_for_new(params: Dictionary) -> Node:
	var given: Variant = params.get("parent_path", ".")
	var parent: Node = _find_own_node("." if given == null else given)
	if parent == null and _edited_root() != null:
		_why = "editable parent node not found: %s" % _why
	return parent


## Puts a new node into the scene as one undo step. If Godot does not take the step, the node is freed again.
func _add_to_scene(text: String, parent: Node, fresh: Node, owned: Array[Node]) -> bool:
	var root: Node = _edited_root()
	var history: EditorUndoRedoManager = _begin_step(text)
	if history == null:
		fresh.free()
		return false
	history.add_do_method(parent, &"add_child", fresh, true)
	for node: Node in owned:
		history.add_do_property(node, &"owner", root)
	history.add_do_reference(fresh)
	history.add_undo_method(parent, &"remove_child", fresh)
	if _end_step(history):
		return true
	fresh.free()
	return false


func _name_new(node: Node, raw: Variant) -> void:
	var wanted: String = str(raw).strip_edges() if raw != null else ""
	if not wanted.is_empty():
		node.name = wanted.validate_node_name()


func _name_note(node: Node, raw: Variant) -> String:
	var wanted: String = str(raw).strip_edges() if raw != null else ""
	if wanted.is_empty() or wanted == str(node.name):
		return ""
	return "The node is called '%s', because '%s' is taken or not allowed as a name." % [node.name, wanted]


func _cmd_instance_scene(params: Dictionary) -> Dictionary:
	var parent: Node = _parent_for_new(params)
	if parent == null:
		return _error(_why)
	var path: String = _project_file(params.get("scene_path", ""), "scene")
	if path.is_empty():
		return _error(_why)
	var root: Node = _edited_root()
	if root.scene_file_path != "" and _scene_contains(path, root.scene_file_path):
		return _error(("%s cannot be placed here: it is the open scene %s or contains it, and a scene cannot "
				+ "contain itself.") % [path, root.scene_file_path])
	# Godot hands out the version it has in its memory, also when another program has changed the file since then.
	var known: bool = ResourceLoader.has_cached(path)
	var packed: PackedScene = _load_scene(path, FileAccess.get_modified_time(path) >= _start_time)
	if packed == null:
		return _error(_why)
	if not known:
		packed = load(path) as PackedScene
	# Placed exactly as a person would place it: the level then stores only what is changed
	# later, and everything else follows the original.
	var fresh: Node = packed.instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
	if fresh == null:
		return _error("Godot could not build the scene %s. Look at its Output panel." % path)
	var rows: Dictionary = _placement(fresh, params, parent)
	if not _why.is_empty():
		fresh.free()
		return _error(_why)
	for key: StringName in rows:
		fresh.set(key, rows[key])
	_name_new(fresh, params.get("name"))
	if not _add_to_scene("instance %s" % path.get_file(), parent, fresh, [fresh]):
		return _error(_why)
	var out: Dictionary = {"path": _path_of(fresh), "name": str(fresh.name), "scene_path": path}
	if not _name_note(fresh, params.get("name")).is_empty():
		out["note"] = _name_note(fresh, params.get("name"))
	return out


func _cmd_add_node(params: Dictionary) -> Dictionary:
	var parent: Node = _parent_for_new(params)
	if parent == null:
		return _error(_why)
	var type: String = str(params.get("type", "")).strip_edges()
	if not ClassDB.class_exists(type):
		for row: Dictionary in ProjectSettings.get_global_class_list():
			if str(row.get("class", "")) == type:
				return _error(("'%s' is a script of this project, not a built-in node type. The bridge does not "
						+ "attach scripts.") % type)
	if not ClassDB.class_exists(type) or not ClassDB.can_instantiate(type) or not ClassDB.is_parent_class(type, "Node"):
		return _error("invalid or non-instantiable Node class: %s" % type)
	var part_of_editor: bool = ClassDB.class_get_api_type(type) in [ClassDB.API_EDITOR, ClassDB.API_EDITOR_EXTENSION]
	if part_of_editor or type.begins_with("Editor") or type in ["Viewport", "Window"]:
		return _error("node type '%s' is not permitted via bridge" % type)
	var fresh: Node = ClassDB.instantiate(type) as Node
	if fresh == null:
		return _error("failed to instantiate Node class: %s" % type)
	var rows: Dictionary = _placement(fresh, params, parent)
	if _why.is_empty():
		_give_shape(fresh, params)
	if _why.is_empty():
		_give_colour(fresh, params)
	if not _why.is_empty():
		fresh.free()
		return _error(_why)
	for key: StringName in rows:
		fresh.set(key, rows[key])
	_name_new(fresh, params.get("name"))
	if not _add_to_scene("add %s (%s)" % [fresh.name, type], parent, fresh, [fresh]):
		return _error(_why)
	var out: Dictionary = {"path": _path_of(fresh), "name": str(fresh.name), "type": type}
	if not _name_note(fresh, params.get("name")).is_empty():
		out["note"] = _name_note(fresh, params.get("name"))
	elif type in ["ColorRect", "Panel", "ReferenceRect", "TextureRect", "NinePatchRect"] and not parent is Container:
		out["note"] = "Nothing of it can be seen yet, because its size is 0. Set size with editor_set_property."
	return out


func _give_shape(node: Node, params: Dictionary) -> void:
	var kind: String = ""
	if params.get("primitive") != null:
		kind = str(params["primitive"]).strip_edges().to_lower()
	if kind.is_empty():
		if params.get("primitive_size") != null:
			_why = "primitive_size needs a primitive: box, sphere, cylinder or plane"
		return
	if not kind in ["box", "sphere", "cylinder", "plane"]:
		_why = "unsupported primitive '%s'; expected box, sphere, cylinder, or plane" % kind
		return
	var size: PackedFloat64Array = PackedFloat64Array([1.0, 1.0, 1.0])
	if params.get("primitive_size") != null:
		size = _numbers(params["primitive_size"], 3)
		if not _why.is_empty():
			_why = "parameter 'primitive_size' must be a 3-number array [x, y, z]"
			return
	if size[0] <= 0.0 or size[2] <= 0.0 or (size[1] <= 0.0 and kind != "plane"):
		_why = "primitive_size must be larger than 0"
		return
	if kind == "sphere" and not is_equal_approx(size[0], size[2]):
		_why = "a sphere is as deep as it is wide: x and z of primitive_size must be equal"
		return
	if node is MeshInstance3D:
		(node as MeshInstance3D).mesh = _primitive_mesh(kind, size)
	elif node is CollisionShape3D:
		(node as CollisionShape3D).shape = _primitive_shape(kind, size)
	elif node is CollisionShape2D:
		_why = ("primitive makes 3D shapes only. For a 2D body add a CollisionPolygon2D without primitive and set its "
				+ "'polygon' to a list of points, for example [[0, 0], [80, 0], [80, 20], [0, 20]]")
	else:
		_why = ("a %s has no shape of its own. Use primitive with MeshInstance3D (what is seen) or CollisionShape3D "
				+ "(what is touched).") % node.get_class()


func _primitive_mesh(kind: String, size: PackedFloat64Array) -> Mesh:
	match kind:
		"box":
			var box: BoxMesh = BoxMesh.new()
			box.size = Vector3(size[0], size[1], size[2])
			return box
		"sphere":
			var ball: SphereMesh = SphereMesh.new()
			ball.radius = size[0] * 0.5
			ball.height = size[1]
			return ball
		"cylinder":
			var tube: CylinderMesh = CylinderMesh.new()
			tube.top_radius = size[0] * 0.5
			tube.bottom_radius = size[2] * 0.5
			tube.height = size[1]
			return tube
	var sheet: PlaneMesh = PlaneMesh.new()
	sheet.size = Vector2(size[0], size[2])
	return sheet


func _primitive_shape(kind: String, size: PackedFloat64Array) -> Shape3D:
	match kind:
		"box":
			var box: BoxShape3D = BoxShape3D.new()
			box.size = Vector3(size[0], size[1], size[2])
			return box
		"sphere":
			if is_equal_approx(size[0], size[1]):
				var ball: SphereShape3D = SphereShape3D.new()
				ball.radius = size[0] * 0.5
				return ball
			return _cannot("a collision sphere is round: all three numbers of primitive_size must be equal")
		"cylinder":
			if is_equal_approx(size[0], size[2]):
				var tube: CylinderShape3D = CylinderShape3D.new()
				tube.radius = size[0] * 0.5
				tube.height = size[1]
				return tube
			return _cannot(("a collision cylinder is as wide at the top as at the bottom: x and z of primitive_size "
					+ "must be equal"))
	return _cannot("a collision shape cannot be a plane; use a flat box")


func _give_colour(node: Node, params: Dictionary) -> void:
	if params.get("color") == null:
		return
	var colour: Variant = _convert_plain(params["color"], TYPE_COLOR, 0, "", null, node)
	if not _why.is_empty():
		return
	if node is Light3D:
		(node as Light3D).light_color = colour as Color
	elif node is Light2D or node is ColorRect or node is CanvasModulate or node is Polygon2D:
		node.set("color", colour)
	elif node is SpriteBase3D or node is Label3D or node is CanvasItem:
		node.set("modulate", colour)
	elif node is GeometryInstance3D:
		(node as GeometryInstance3D).material_override = _paint(null, colour as Color)
	else:
		_why = "a %s has no colour of its own; leave color out" % node.get_class()


## A material of its own in this colour, otherwise like the old one.
static func _paint(old: Material, colour: Color) -> BaseMaterial3D:
	var paint: BaseMaterial3D = old.duplicate() as BaseMaterial3D if old is BaseMaterial3D else null
	if paint == null:
		paint = StandardMaterial3D.new()
		paint.roughness = 0.72
	paint.albedo_color = colour
	if colour.a < 1.0 and paint.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED:
		paint.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	return paint


## The part's present material in another colour, when a colour was sent for a slot that takes a material; or null.
func _recoloured(node: Node, row: Dictionary, raw: Variant) -> BaseMaterial3D:
	if raw == null or not node is GeometryInstance3D or int(row.get("type", TYPE_NIL)) != TYPE_OBJECT \
			or not _is_one_of(StandardMaterial3D.new(), str(row.get("hint_string", "none"))):
		return null
	_why = ""
	var colour: Variant = _convert_colour(raw)
	if not _why.is_empty():
		return null
	var old: Material = node.get(str(row["name"])) as Material
	if old == null and node is MeshInstance3D and (node as MeshInstance3D).get_surface_override_material_count() > 0:
		old = (node as MeshInstance3D).get_active_material(0)
	return _paint(old, colour as Color)


## The node paths that come from the scene this one is based on (an inherited scene).
func _base_paths() -> Dictionary:
	var paths: Dictionary = {}
	var packed: PackedScene = PackedScene.new()
	if packed.pack(_edited_root()) != OK:
		return paths
	var base: PackedScene = packed.get_state().get_node_instance(0)
	while base != null:
		var state: SceneState = base.get_state()
		for i: int in state.get_node_count():
			paths[str(state.get_node_path(i)).trim_prefix("./")] = base.resource_path
		base = state.get_node_instance(0) if state.get_node_count() > 0 else null
	return paths


func _cmd_delete_node(params: Dictionary) -> Dictionary:
	var node: Node = _find_own_node(params.get("node_path", ""), false)
	if node == null:
		return _error("cannot delete a missing or root node" if _why.begins_with("The scene's top") else _why)
	var path: String = _path_of(node)
	var base: Dictionary = _base_paths()
	if base.has(path):
		return _error(("'%s' belongs to %s, the scene this one is based on, and would come back when the scene is "
				+ "opened again. Delete it there, or set visible to false here.") % [path, base[path]])
	var parent: Node = node.get_parent()
	var owners: Dictionary = {}
	_collect_owners(node, owners)
	var history: EditorUndoRedoManager = _begin_step("delete %s" % node.name)
	if history == null:
		return _error(_why)
	var out: Dictionary = {"deleted": path}
	var ties: Array[Array] = _ties_to(node)
	for tie: Array in ties:
		history.add_do_property(tie[0], tie[1], tie[3])
	history.add_do_method(parent, &"remove_child", node)
	history.add_undo_method(parent, &"add_child", node)
	history.add_undo_method(parent, &"move_child", node, node.get_index())
	for owned: Node in owners:
		history.add_undo_property(owned, &"owner", owners[owned])
	for tie: Array in ties:
		history.add_undo_property(tie[0], tie[1], tie[2])
	history.add_undo_reference(node)
	_remove_tracks(history, node, out)
	if not ties.is_empty():
		out["emptied"] = ties.map(func(tie: Array) -> String: return "%s.%s" % [_path_of(tie[0]), tie[1]])
	return out if _end_step(history) else _error(_why)


## The values of other nodes that lead into a branch: [node, property, value now, value without them]. Godot empties
## them too when a person deletes the branch. A joint would otherwise report a missing node in every frame.
func _ties_to(top: Node) -> Array[Array]:
	var found: Array[Array] = []
	for node: Node in _scene_nodes():
		if _in_branch(node, top):
			continue
		for row: Dictionary in node.get_property_list():
			var type: int = int(row["type"])
			if (int(row["usage"]) & (PROPERTY_USAGE_STORAGE | PROPERTY_USAGE_EDITOR)) == 0 \
					or not (type in [TYPE_NODE_PATH, TYPE_ARRAY, TYPE_DICTIONARY]
					or type == TYPE_OBJECT and int(row["hint"]) == PROPERTY_HINT_NODE_TYPE):
				continue
			var property: String = str(row["name"])
			var start: Node = _animation_root(node as AnimationMixer) if property == "root_motion_track" and node is AnimationMixer else node
			var value: Variant = node.get(property)
			var rest: Variant = _without(value, start, top)
			if not _identical(value, rest):
				found.append([node, StringName(property), value, rest])
	return found


static func _without(value: Variant, start: Node, top: Node, depth: int = 0) -> Variant:
	if value is NodePath:
		return NodePath() if _in_branch(_node_at(start, value as NodePath), top) else value
	if value is Object:
		return null if is_instance_valid(value) and value is Node and _in_branch(value as Node, top) else value
	if depth > 8 or not (value is Array or value is Dictionary):
		return value
	var copy: Variant = value.duplicate()
	var changed: bool = false
	for key: Variant in range((value as Array).size()) if value is Array else (value as Dictionary).keys():
		var rest: Variant = _without(value[key], start, top, depth + 1)
		if not _identical(rest, value[key]):
			copy[key] = rest
			changed = true
	return copy if changed else value


## Takes the tracks that lead into a branch out of the animations of this scene, as Godot does.
func _remove_tracks(history: EditorUndoRedoManager, top: Node, out: Dictionary) -> void:
	var by_animation: Dictionary = {}
	var names: PackedStringArray = PackedStringArray()
	var left: PackedStringArray = PackedStringArray()
	for mixer: Node in _scene_nodes():
		if not mixer is AnimationMixer or _in_branch(mixer, top):
			continue
		for track: Array in _tracks_to(mixer as AnimationMixer, top):
			var animation: Animation = track[0]
			var words: String = "%s: %s" % [track[2], animation.track_get_path(int(track[1]))]
			var home: String = animation.resource_path.get_slice("::", 0)
			if not home.is_empty() and home != _edited_root().scene_file_path or animation.track_is_imported(int(track[1])):
				if not left.has(words):
					left.append(words)
			elif not by_animation.get_or_add(animation, []).has(int(track[1])):
				by_animation[animation].append(int(track[1]))
				names.append(words)
	for animation: Animation in by_animation:
		var numbers: Array = by_animation[animation]
		var before: Animation = animation.duplicate() as Animation
		var kept: int = animation.get_track_count() - numbers.size()
		for i: int in numbers.size():
			history.add_do_method(animation, &"remove_track", numbers[numbers.size() - 1 - i])
			history.add_undo_method(before, &"copy_track", numbers[i], animation)
			history.add_undo_method(animation, &"track_move_to", kept + i, numbers[i])
	if not names.is_empty():
		out["tracks_removed"] = names
	if not left.is_empty():
		out["note"] = ("These tracks of animations in other files still lead to the deleted node, and Godot will warn about them: "
				+ ", ".join(left))


func _collect_owners(node: Node, owners: Dictionary) -> void:
	owners[node] = node.owner
	for child: Node in node.get_children(true):
		_collect_owners(child, owners)


func _cmd_duplicate_node(params: Dictionary) -> Dictionary:
	var source: Node = _find_own_node(params.get("node_path", ""), false)
	if source == null:
		return _error(_why)
	var copy: Node = source.duplicate(COPY_LIKE_EDITOR)
	if copy == null:
		return _error("failed to duplicate node: %s" % _path_of(source))
	var rows: Dictionary = _placement(copy, params, source.get_parent())
	if not _why.is_empty():
		copy.free()
		return _error(_why)
	for key: StringName in rows:
		copy.set(key, rows[key])
	_name_new(copy, params.get("name") if params.get("name") != null else str(source.name))
	# Every part that is saved with the level in the original is saved with the copy too, also
	# parts that were added below a placed scene.
	var owned: Array[Node] = []
	var opened: Array[Node] = []
	_pair_up(source, copy, owned, opened)
	var root: Node = _edited_root()
	var parent: Node = source.get_parent()
	var history: EditorUndoRedoManager = _begin_step("duplicate %s" % source.name)
	if history == null:
		copy.free()
		return _error(_why)
	history.add_do_method(source, &"add_sibling", copy, true)  # directly behind the original, like Ctrl+D
	for node: Node in owned:
		history.add_do_property(node, &"owner", root)
	for node: Node in opened:
		history.add_do_method(root, &"set_editable_instance", node, true)
	history.add_do_reference(copy)
	history.add_undo_method(parent, &"remove_child", copy)
	if not _end_step(history):
		copy.free()
		return _error(_why)
	return {"path": _path_of(copy), "name": str(copy.name), "type": copy.get_class(), "parts": owned.size()}


func _pair_up(from: Node, to: Node, owned: Array[Node], opened: Array[Node]) -> void:
	var root: Node = _edited_root()
	if from.owner == root:
		owned.append(to)
	if from.scene_file_path != "" and root.is_editable_instance(from):
		opened.append(to)
	for child: Node in from.get_children():
		var twin: Node = to.get_node_or_null(NodePath(str(child.name)))
		if twin != null:
			_pair_up(child, twin, owned, opened)


# --- Undo and redo ----------------------------------------------------------------------

func _cmd_step_history(redo: bool, params: Dictionary) -> Dictionary:
	var word: String = "redo" if redo else "undo"
	var root: Node = _edited_root()
	if root == null:
		return _error("no scene is open in the Godot editor")
	if _step_is_open():
		return _error(STUCK)
	var manager: EditorUndoRedoManager = get_undo_redo()
	var own: UndoRedo = _own_history()
	var shared: UndoRedo = manager.get_history_undo_redo(EditorUndoRedoManager.GLOBAL_HISTORY)
	var own_can: bool = own.has_redo() if redo else own.has_undo()
	var shared_can: bool = shared.has_redo() if redo else shared.has_undo()
	if not own_can and not shared_can:
		return _error("nothing to %s in the open scene" % word)
	var step: String = _step_name(own, redo) if own_can else _step_name(shared, redo)
	var any_step: bool = params.get("any_step") is bool and bool(params["any_step"])
	if own_can and not any_step and not step.begins_with(STEP):
		return _error(_foreign_step(step, word))
	var own_version: int = own.get_version()
	var shared_version: int = shared.get_version()
	if not _press_history_item(redo):
		return _error(("This version of Godot has no %s item where the bridge looks for it. Nothing was changed; "
				+ "use Ctrl+Z in the editor.") % word)
	if own.get_version() == own_version and shared.get_version() == shared_version:
		return _error("Godot did not %s anything." % word)
	if own.get_version() == own_version and not any_step:
		# The newest step was one outside the scene, for example in a shared resource file.
		var other: String = _step_name(shared, not redo)
		_press_history_item(not redo)
		return _error(_foreign_step(other, word))
	if own.get_version() == own_version:
		step = _step_name(shared, not redo)
	if step.to_lower().replace(" ", "_").contains("editor_description") and not step.begins_with(STEP):
		_tooltip_wait = 1.0
	return {
		"redone" if redo else "undone": true,
		"action": step,
		"has_undo": own.has_undo(),
		"has_redo": own.has_redo(),
	}


static func _foreign_step(step: String, word: String) -> String:
	return ("The next step to %s is '%s', and it was not made through the bridge. Nothing was changed. Ask the "
			+ "person at the editor, or call again with any_step set to true.") % [word, step]


static func _step_name(history: UndoRedo, redo: bool) -> String:
	var index: int = history.get_current_action() + (1 if redo else 0)
	return history.get_action_name(index) if index >= 0 and index < history.get_history_count() else ""


## Presses Undo or Redo in the editor's own menu. Only this way the mark for unsaved changes,
## the question before closing and the person's own Ctrl+Z stay right.
func _press_history_item(redo: bool) -> bool:
	var shortcut: Shortcut = EditorInterface.get_editor_settings().get_shortcut("ui_redo" if redo else "ui_undo")
	if shortcut == null:
		return false
	var found: Dictionary = _undo_menu.get(redo, {})
	var menu: PopupMenu = found.get("menu") as PopupMenu if is_instance_valid(found.get("menu")) else null
	var index: int = menu.get_item_index(int(found["id"])) if menu != null else -1
	if index < 0 or menu.get_item_shortcut(index) != shortcut:
		found = _find_menu_item(EditorInterface.get_base_control(), shortcut)
		if found.is_empty():
			return false
		_undo_menu[redo] = found
		menu = found["menu"] as PopupMenu
	_pressing = true
	menu.id_pressed.emit(int(found["id"]))
	_pressing = false
	return true


func _find_menu_item(from: Node, shortcut: Shortcut) -> Dictionary:
	for child: Node in from.get_children(true):
		if child is PopupMenu:
			var menu: PopupMenu = child as PopupMenu
			for i: int in menu.item_count:
				if menu.get_item_shortcut(i) == shortcut:
					return {"menu": menu, "id": menu.get_item_id(i)}
		var deeper: Dictionary = _find_menu_item(child, shortcut)
		if not deeper.is_empty():
			return deeper
	return {}


# --- Opening and saving -----------------------------------------------------------------

func _cmd_open_scene(params: Dictionary) -> Dictionary:
	var path: String = _project_file(params.get("scene_path", ""), "scene")
	if path.is_empty():
		return _error(_why)
	if FileAccess.file_exists(path + ".import"):
		return _error(("%s is an imported file, and Godot does not open those for editing. Place it in a scene with "
				+ "editor_instance_scene.") % path)
	var already: bool = EditorInterface.get_open_scenes().has(path)
	var newer: bool = already and _changed_outside(path, true)
	if (newer or not already) and _load_scene(path, newer) == null:
		return _error(_why)
	var before: Node = _edited_root()
	EditorInterface.open_scene_from_path(path)
	var root: Node = _edited_root()
	if root == null or root.scene_file_path != path:
		var still: String = "no scene" if root == null else _scene_label(_scene_note())
		return _error("Godot did not open %s. In front is still %s." % [path, still])
	var out: Dictionary = {"opened": path, "was_in_front": root == before}
	if newer and EditorInterface.get_unsaved_scenes().has(path):
		out["note"] = ("The file has changed on the disk since Godot read it. The editor still shows the older version, "
				+ "because there are unsaved changes in it. %s") % WHO_DECIDES
	elif newer:
		EditorInterface.reload_scene_from_path(path)
		if _edited_root() == null or _edited_root().scene_file_path != path:
			return _error("Godot did not load the new version of %s." % path)
		out["reloaded"] = true
	return out


func _cmd_save_scene() -> Dictionary:
	var root: Node = _edited_root()
	if root == null:
		return _error("no scene is open in the Godot editor")
	var path: String = root.scene_file_path
	if path.is_empty():
		return _error(("The scene '%s' has never been saved and has no file name yet. A person has to save it once "
				+ "in the editor (Ctrl+S).") % root.name)
	var link: String = _link_on_the_way(path.trim_prefix("res://").split("/"))
	if not link.is_empty():
		return _error("Not saved: %s is reached through the folder link %s. %s" % [path, link, LINK_RULE])
	if FileAccess.file_exists(path):
		if _project_file(path, "scene").is_empty():
			return _error("Not saved: %s" % _why)
		if _is_write_protected(path):
			return _error(("Not saved: %s is write-protected. Remove the protection (or check the file out) and "
					+ "save again.") % path)
	for node: Node in root.find_children("*", "", true, false):
		if node.scene_file_path == path:
			return _error(("Not saved: %s contains itself at '%s'. Delete that node first; Godot cannot save such a "
					+ "scene.") % [path, _path_of(node)])
	var changed: bool = EditorInterface.get_unsaved_scenes().has(path)
	if _changed_outside(path, true):
		return _error(("Not saved: %s has changed on the disk since Godot read it, and saving would overwrite that "
				+ "version. %s") % [path, WHO_DECIDES if changed else
				"Nothing is unsaved here: call editor_open_scene to load the new version."])
	var before: String = FileAccess.get_md5(path) if FileAccess.file_exists(path) else ""
	var before_time: int = FileAccess.get_modified_time(path) if FileAccess.file_exists(path) else 0
	var started: int = int(Time.get_unix_time_from_system())
	var errors: ErrorLog = ErrorLog.new()
	_saved_path = ""
	OS.add_logger(errors)
	# With its preview picture a save draws extra frames in the middle of the work, and
	# anything a person or a second assistant does there lands inside the save.
	EditorInterface.save_scene_as(path, false)
	OS.remove_logger(errors)
	var out: Dictionary = {"saved": path}
	var said: String = errors.first()
	var trouble: String = ""
	var untouched: bool = FileAccess.get_md5(path) == before and FileAccess.get_modified_time(path) == before_time
	if _saved_path != path or EditorInterface.get_unsaved_scenes().has(path):
		trouble = "Godot could not write the file"
	elif untouched and changed and not said.is_empty() and (before_time < started or errors.holds("save failed")):
		# Godot takes a scene for saved even when another program did not let go of the file.
		# Marked as unsaved again, it asks before closing, and the work is not lost.
		trouble = "The file could not be replaced; another program may be using it. The scene is still unsaved"
		EditorInterface.mark_scene_as_unsaved()
	else:
		trouble = _check_saved_file(path, out)
	if not trouble.is_empty():
		return _error("Not saved: %s. %s.%s" % [path, trouble, "" if said.is_empty() else " Godot says: %s" % said])
	if not said.is_empty() and not out.has("note"):
		out["note"] = "The scene is saved. While saving, Godot reported: %s" % said
	return out


## A save replaces the file, and on Linux and macOS that works even when nobody may write to it. The protection
## would be gone without a word.
static func _is_write_protected(path: String) -> bool:
	if FileAccess.get_read_only_attribute(path):
		return true
	if OS.get_name() == "Windows":
		return false
	var rights: int = FileAccess.get_unix_permissions(path)
	return rights != 0 and (rights & FileAccess.UNIX_WRITE_OWNER) == 0


## Reads the saved file back. Returns what is wrong with it, or an empty text.
func _check_saved_file(path: String, out: Dictionary) -> String:
	var file: FileAccess = FileAccess.open(path, FileAccess.READ)
	if file == null:
		return "The file cannot be read back"
	var size: int = file.get_length()
	file.close()
	out["bytes"] = size
	var disk: PackedScene = ResourceLoader.load(path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
	if disk == null or disk.get_state().get_node_count() == 0:
		return "The file on disk cannot be loaded"
	var there: SceneState = disk.get_state()
	if there.get_node_name(0) != _edited_root().name:
		return "The file on disk holds another scene: '%s'" % there.get_node_name(0)
	var packed: PackedScene = PackedScene.new()
	if packed.pack(_edited_root()) == OK:
		var on_disk: int = there.get_node_count()
		var on_screen: int = packed.get_state().get_node_count()
		if on_disk != on_screen:
			out["note"] = ("The file holds %d nodes, the open scene %d. A script that runs in the editor may cause "
					+ "this.") % [on_disk, on_screen]
	return ""


# --- Pictures and the camera ------------------------------------------------------------

## Saves the 3D viewport (default) or the 2D canvas as a PNG in the capture folder.
func _cmd_capture_viewport(params: Dictionary) -> Dictionary:
	var mode: String = str(params.get("mode", "3d")).strip_edges().to_lower()
	if mode != "3d" and mode != "2d":
		return _error("unsupported capture mode '%s'; expected '3d' or '2d'" % mode)
	if DisplayServer.get_name().to_lower() == "headless":
		return _error("viewport capture requires a visible Godot editor (headless renderer has no framebuffer)")
	var file_name: String = str(params.get("name", "")).strip_edges() if params.get("name") != null else ""
	if file_name.to_lower().ends_with(".png"):
		file_name = file_name.left(-4)
	if file_name.is_empty():
		file_name = "viewport_%s" % mode
	if not file_name.is_valid_filename() or file_name.begins_with(".") or file_name.ends_with("."):
		return _error("'%s' cannot be a file name. Leave out : / \\ ? * \" | %% < > and dots at the ends." % file_name)
	var view: SubViewport = EditorInterface.get_editor_viewport_2d()
	if mode == "3d":
		view = EditorInterface.get_editor_viewport_3d(_whole(params.get("viewport_index"), 0, 0, 3))
	if view == null:
		return _error("%s editor viewport unavailable" % mode)
	var flat: bool = mode == "2d"
	var picture: Image = _draw_view(view, flat)
	if picture == null or picture.is_empty() or picture.get_width() < 16 or picture.get_height() < 16:
		return _error("There is no %s picture yet. Open the %s view once in the Godot editor and try again." % [
			mode, mode.to_upper()])
	var folder: String = ProjectSettings.globalize_path(_capture_dir().replace("\\", "/"))
	folder = folder.replace("\\", "/").simplify_path()
	var made: Error = DirAccess.make_dir_recursive_absolute(folder)
	var out_path: String = folder.path_join(file_name + ".png")
	var err: Error = picture.save_png(out_path) if made == OK else made
	if err != OK or not FileAccess.file_exists(out_path):
		return _error("failed to save PNG to %s (error %d)" % [out_path, err])
	var root: Node = _edited_root()
	var out: Dictionary = {
		"path": out_path,
		"mode": mode,
		"width": picture.get_width(),
		"height": picture.get_height(),
		"open_scene": root.scene_file_path if root != null else "",
	}
	if flat and _is_behind(view):
		out["note"] = "The 2D view is not in front. The picture shows the area of the game's window."
	var marked: PackedStringArray = PackedStringArray()
	for node: Node in EditorInterface.get_selection().get_selected_nodes():
		if not flat and node is Node3D and marked.size() < 3:
			marked.append(str(node.name))
	if not marked.is_empty():
		out["note"] = "The frame and the arrows in the picture mark what is selected in the editor: %s." % ", ".join(marked)
	return out


## True when the view is hidden behind another one (3D, Script, Game).
func _is_behind(view: SubViewport) -> bool:
	var frame: Control = view.get_parent() as Control
	return frame != null and not frame.is_visible_in_tree()


## Draws the view now, also when another view (Script, Game) is in front of it. Without this
## the picture would show whatever the view held when it was last in front.
func _draw_view(view: SubViewport, flat: bool) -> Image:
	var frame: SubViewportContainer = view.get_parent() as SubViewportContainer
	var update: SubViewport.UpdateMode = view.render_target_update_mode
	var resized: bool = false
	if frame != null and (view.size.x < 64 or view.size.y < 64):
		# A view that has never been in front has no size yet.
		resized = frame.stretch
		frame.stretch = false
		view.size = Vector2i(1280, 720)
	# While the 2D view is hidden, Godot draws nothing flat in it, and it still looks at the
	# place it showed last, maybe in another scene. So switch it on for this one picture.
	var wake: bool = flat and _is_behind(view)
	var place: Transform2D = view.global_canvas_transform
	if wake:
		_switch_flat_drawing(view, true)
		view.global_canvas_transform = _place_of_game_window(Vector2(view.size))
	view.render_target_update_mode = SubViewport.UPDATE_ONCE
	RenderingServer.force_draw(false)
	var texture: ViewportTexture = view.get_texture()
	var picture: Image = texture.get_image() if texture != null else null
	view.render_target_update_mode = update
	if wake:
		view.global_canvas_transform = place
		_switch_flat_drawing(view, false)
	if resized:
		frame.stretch = true
	return picture


## The same two switches that Godot turns when the 2D view comes to the front or goes away.
func _switch_flat_drawing(view: SubViewport, on: bool) -> void:
	var rid: RID = view.get_viewport_rid()
	RenderingServer.viewport_set_disable_2d(rid, not on)
	RenderingServer.viewport_set_environment_mode(rid,
			RenderingServer.VIEWPORT_ENVIRONMENT_ENABLED if on else RenderingServer.VIEWPORT_ENVIRONMENT_DISABLED)


## Where the canvas must lie so that the game's window fills a picture of this size.
func _place_of_game_window(size: Vector2) -> Transform2D:
	var window: Vector2 = Vector2(
			float(ProjectSettings.get_setting("display/window/size/viewport_width", 1152)),
			float(ProjectSettings.get_setting("display/window/size/viewport_height", 648))).max(Vector2.ONE)
	var zoom: float = minf(size.x / window.x, size.y / window.y)
	return Transform2D(0.0, Vector2(zoom, zoom), 0.0, (size - window * zoom) * 0.5)


func _cmd_focus_node(params: Dictionary) -> Dictionary:
	var node: Node = _find_node(params.get("node_path", ""))
	if node == null:
		return _error(_why)
	if not node is Node3D:
		return _error("'%s' is %s. This command points the 3D camera, so it needs a 3D node." % [
			_path_of(node), _a(node.get_class())])
	var numbers: Dictionary = {"distance": 8.0, "yaw_deg": 35.0, "pitch_deg": 24.0, "height_offset": 1.2}
	for key: String in numbers:
		if params.get(key) != null:
			var given: Variant = _convert_plain(params[key], TYPE_FLOAT, 0, "", null, node)
			if not _why.is_empty():
				return _error("parameter '%s': %s" % [key, _why])
			numbers[key] = float(given)
	var target_node: Node3D = node as Node3D
	var view: SubViewport = EditorInterface.get_editor_viewport_3d(_whole(params.get("viewport_index"), 0, 0, 3))
	var camera: Camera3D = view.get_camera_3d() if view != null else null
	if camera == null:
		return _error("3D editor camera unavailable")
	var distance: float = clampf(float(numbers["distance"]), 0.05, 4000.0)
	var yaw: float = deg_to_rad(float(numbers["yaw_deg"]))
	var pitch: float = deg_to_rad(clampf(float(numbers["pitch_deg"]), -80.0, 80.0))
	var target: Vector3 = target_node.global_position + Vector3.UP * float(numbers["height_offset"])
	var offset: Vector3 = Vector3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)) * distance
	camera.global_position = target + offset
	camera.look_at(target, Vector3.UP)
	return {
		"focused": _path_of(target_node),
		"camera_pos": _json_safe(camera.global_position),
		"target": _json_safe(target),
	}


func _capture_dir() -> String:
	var chosen: String = OS.get_environment(CAPTURE_ENV).strip_edges()
	if chosen.is_empty():
		chosen = str(ProjectSettings.get_setting(CAPTURE_SETTING, DEFAULT_CAPTURE_DIR)).strip_edges()
	return chosen if not chosen.is_empty() else DEFAULT_CAPTURE_DIR


# --- Values -----------------------------------------------------------------------------

## Turns a value from a request into the type a property is declared with. When it does not
## fit, _why says what is needed, and nothing is changed.
func _convert(raw: Variant, row: Dictionary, current: Variant, node: Node) -> Variant:
	_why = ""
	var type: int = int(row.get("type", TYPE_NIL))
	var hint: int = int(row.get("hint", PROPERTY_HINT_NONE))
	var hint_text: String = str(row.get("hint_string", ""))
	if type == TYPE_NIL:
		type = typeof(current)  # a property that takes anything keeps the kind it has now
		if type == TYPE_NIL:
			return _keep_kind(raw, null, node)
	if type == TYPE_OBJECT:
		var classes: String = str(row.get("class_name", ""))
		if hint in [PROPERTY_HINT_RESOURCE_TYPE, PROPERTY_HINT_NODE_TYPE]:
			classes = hint_text
		return _convert_object(raw, classes, hint == PROPERTY_HINT_NODE_TYPE, node)
	if raw == null:
		if (int(row.get("usage", 0)) & PROPERTY_USAGE_CHECKABLE) != 0:
			return null  # switches an override off, as the tick box in the Inspector does
		return _cannot(_needed(type, raw))
	return _convert_plain(raw, type, hint, hint_text, current, node)


static func _needs(type: int) -> String:
	match type:
		TYPE_BOOL:
			return "true or false"
		TYPE_INT:
			return "a whole number"
		TYPE_FLOAT:
			return "a number"
		TYPE_STRING, TYPE_STRING_NAME:
			return "a text"
		TYPE_NODE_PATH:
			return "a node path"
		TYPE_VECTOR2, TYPE_VECTOR2I:
			return "a list of 2 numbers [x, y]"
		TYPE_VECTOR3, TYPE_VECTOR3I:
			return "a list of 3 numbers [x, y, z]"
		TYPE_VECTOR4, TYPE_VECTOR4I, TYPE_QUATERNION, TYPE_PLANE:
			return "a list of 4 numbers"
		TYPE_RECT2, TYPE_RECT2I:
			return "a list of 4 numbers [x, y, width, height]"
		TYPE_AABB:
			return "a list of 6 numbers [x, y, z, width, height, depth]"
		TYPE_COLOR:
			return ("a colour: [red, green, blue] or [red, green, blue, alpha] from 0 to 1, or a text such as "
					+ "'#ff8800' or 'red'")
		TYPE_TRANSFORM2D, TYPE_BASIS, TYPE_TRANSFORM3D:
			return "a list of %d numbers in the order of a scene file" % int(NUMBER_COUNT[type])
	return "a %s" % type_string(type)


static func _needed(type: int, raw: Variant) -> String:
	if _is_too_large(raw) and type in [TYPE_INT, TYPE_FLOAT]:
		return "the number %s is too large for Godot" % _shown(raw)
	return "it needs %s; sent was %s" % [_needs(type), _shown(raw)]


## What was sent, short and with whole numbers as whole numbers (JSON has only one kind).
static func _shown(raw: Variant) -> String:
	return JSON.stringify(_tidy(raw)).left(80)


static func _tidy(raw: Variant) -> Variant:
	if raw is float and is_finite(float(raw)) and absf(float(raw)) >= 1.0e15:
		return String.num_scientific(float(raw))
	if raw is float and is_finite(float(raw)) and float(raw) == floorf(float(raw)) and absf(float(raw)) < 1.0e15:
		return int(raw)
	if raw is Array:
		return (raw as Array).slice(0, 40).map(_tidy)
	return raw


static func _a(word: String) -> String:
	return ("an " if word.left(1).to_lower() in ["a", "e", "i", "o", "u"] else "a ") + word


static func _class_words(classes: String) -> String:
	var names: PackedStringArray = classes.split(",")
	if names.size() <= 4:
		return " or ".join(names)
	return "%s or another of this kind" % ", ".join(names.slice(0, 3))


func _convert_plain(raw: Variant, type: int, hint: int, hint_text: String, current: Variant, node: Node) -> Variant:
	match type:
		TYPE_BOOL:
			if raw is bool:
				return raw
			if (raw is float or raw is int) and (float(raw) == 0.0 or float(raw) == 1.0):
				return float(raw) == 1.0
			if raw is String and (raw as String).strip_edges().to_lower() in ["true", "on", "yes"]:
				return true
			if raw is String and (raw as String).strip_edges().to_lower() in ["false", "off", "no"]:
				return false
		TYPE_INT:
			if hint == PROPERTY_HINT_ENUM:
				return _convert_choice(raw, hint_text)
			if hint == PROPERTY_HINT_FLAGS and (raw is String or raw is Array) and not str(raw).is_valid_int():
				var bits: int = 0
				for entry: Variant in (raw as Array if raw is Array else [raw]):
					var bit: Variant = _convert_choice(entry, hint_text, true)
					if not _why.is_empty():
						return null
					bits |= int(bit)
				return bits
			var number: Variant = _number(raw)
			if number != null:
				if float(number) == floorf(float(number)) and absf(float(number)) < 9.2e18:
					var digits: String = (raw as String).strip_edges() if raw is String else ""
					var whole: int = digits.to_int() if digits.is_valid_int() else int(number)
					if hint == PROPERTY_HINT_FLAGS and (whole & ~_known_ticks(hint_text)
							& ~(int(current) if current is int else 0)) != 0:
						return _cannot("%d has ticks that do not exist here: %s" % [whole, hint_text])
					return whole
				return _cannot(_needed(type, raw))
		TYPE_FLOAT:
			var value: Variant = _number(raw)
			if value != null:
				return float(value)
		TYPE_STRING, TYPE_STRING_NAME:
			var text: Variant = _text(raw)
			if text != null:
				if hint == PROPERTY_HINT_ENUM and not hint_text.is_empty() and not hint_text.split(",").has(str(text)):
					return _cannot("it needs one of these: %s" % hint_text)
				if _was_shortened(raw):
					return _cannot(SHORTENED)
				return StringName(str(text)) if type == TYPE_STRING_NAME else str(text)
		TYPE_NODE_PATH:
			if raw is String:
				var path: NodePath = _convert_node_path(raw as String, node)
				var target: Node = _node_at(node, path)
				if hint == PROPERTY_HINT_NODE_PATH_VALID_TYPES and target != null and not _is_one_of(target, hint_text):
					return _cannot("'%s' is %s; it needs %s" % [raw, _a(target.get_class()), _class_words(hint_text)])
				return path
		TYPE_COLOR:
			return _convert_colour(raw)
		TYPE_ARRAY:
			return _convert_list(raw, hint, hint_text, current, node)
		TYPE_DICTIONARY:
			if raw is Dictionary and not (current is Dictionary and (current as Dictionary).is_typed()):
				return _keep_table(raw as Dictionary, current as Dictionary if current is Dictionary else {}, node)
			if raw is Dictionary:
				return _cannot("this dictionary has fixed types, and the bridge cannot fill those")
		_:
			if NUMBER_COUNT.has(type):
				return _convert_numbers(raw, type)
			if PACKED_PART.has(type):
				var list: Variant = _convert_packed(raw, type, node)
				# A script without @tool may give such a list as a plain one, [1.5]. Then Godot takes only a plain one here.
				return Array(list) if current is Array and _why.is_empty() else list
			return _cannot("values of type %s cannot be set through the bridge" % type_string(type))
	return _cannot(_needed(type, raw))


## A finite number, also when it was sent as text. Null when it is none.
static func _number(raw: Variant) -> Variant:
	if raw is int or (raw is float and absf(float(raw)) <= LARGEST):
		return raw
	if raw is String and (raw as String).strip_edges().is_valid_float():
		var value: float = (raw as String).strip_edges().to_float()
		return value if absf(value) <= LARGEST else null
	return null


static func _is_too_large(raw: Variant) -> bool:
	return (raw is float or (raw is String and (raw as String).strip_edges().is_valid_float())) and _number(raw) == null


static func _depth(raw: Variant, limit: int) -> int:
	var parts: Array = raw as Array if raw is Array else ((raw as Dictionary).values() if raw is Dictionary else [])
	var most: int = 0
	if limit > 0:
		for part: Variant in parts:
			most = maxi(most, _depth(part, limit - 1))
	return most + 1 if raw is Array or raw is Dictionary else 0


static func _text(raw: Variant) -> Variant:
	if raw is String:
		return raw
	if raw is bool:
		return "true" if bool(raw) else "false"
	if raw is int or raw is float:
		return str(int(raw)) if float(raw) == floorf(float(raw)) and absf(float(raw)) < 1.0e15 else str(raw)
	return null


## Reads a list of numbers: [1, 2, 3], {"x": 1, "y": 2}, or a text such as "Vector2(1, 2)".
## Count 0 accepts any length. Sets _why when it is no list of finite numbers.
func _numbers(raw: Variant, count: int) -> PackedFloat64Array:
	_why = ""
	var flat: Array = []
	if raw is Array:
		for entry: Variant in raw as Array:
			if entry is Array:
				flat.append_array(entry as Array)
			else:
				flat.append(entry)
	elif raw is Dictionary:
		for key: String in ["x", "y", "z", "w"].slice(0, (raw as Dictionary).size()):
			if (raw as Dictionary).has(key):
				flat.append((raw as Dictionary)[key])
		if flat.size() != (raw as Dictionary).size():
			flat.clear()
	elif raw is String and (raw as String).contains(","):
		var inner: String = (raw as String).strip_edges()
		if inner.ends_with(")") and inner.contains("("):
			inner = inner.substr(inner.find("(") + 1).left(-1)
		for part: String in inner.split(","):
			flat.append(part)
	var out: PackedFloat64Array = PackedFloat64Array()
	for entry: Variant in flat:
		var number: Variant = _number(entry)
		if number == null:
			_why = ("%s is too large for Godot" if _is_too_large(entry) else "%s is not a number") % _shown(entry).left(40)
			return PackedFloat64Array()
		out.append(float(number))
	if out.is_empty() or (count > 0 and out.size() != count):
		_why = "%d numbers are needed, not %d" % [count, out.size()]
		return PackedFloat64Array()
	return out


const NUMBER_COUNT: Dictionary = {
	TYPE_VECTOR2: 2, TYPE_VECTOR2I: 2, TYPE_VECTOR3: 3, TYPE_VECTOR3I: 3, TYPE_VECTOR4: 4, TYPE_VECTOR4I: 4,
	TYPE_RECT2: 4, TYPE_RECT2I: 4, TYPE_AABB: 6, TYPE_QUATERNION: 4, TYPE_PLANE: 4,
	TYPE_TRANSFORM2D: 6, TYPE_BASIS: 9, TYPE_TRANSFORM3D: 12,
}
## The kind of entry in Godot's packed lists.
const PACKED_PART: Dictionary = {
	TYPE_PACKED_BYTE_ARRAY: TYPE_INT, TYPE_PACKED_INT32_ARRAY: TYPE_INT, TYPE_PACKED_INT64_ARRAY: TYPE_INT,
	TYPE_PACKED_FLOAT32_ARRAY: TYPE_FLOAT, TYPE_PACKED_FLOAT64_ARRAY: TYPE_FLOAT, TYPE_PACKED_STRING_ARRAY: TYPE_STRING,
	TYPE_PACKED_VECTOR2_ARRAY: TYPE_VECTOR2, TYPE_PACKED_VECTOR3_ARRAY: TYPE_VECTOR3,
	TYPE_PACKED_VECTOR4_ARRAY: TYPE_VECTOR4, TYPE_PACKED_COLOR_ARRAY: TYPE_COLOR,
}


func _convert_numbers(raw: Variant, type: int) -> Variant:
	var n: PackedFloat64Array = _numbers(raw, int(NUMBER_COUNT[type]))
	if not _why.is_empty():
		return _cannot(_why if _why.ends_with("too large for Godot") else _needed(type, raw))
	if type in [TYPE_VECTOR2I, TYPE_VECTOR3I, TYPE_VECTOR4I, TYPE_RECT2I]:
		for value: float in n:
			if value != floorf(value):
				return _cannot("it needs whole numbers; sent was %s" % _shown(raw))
			if value > 2147483647.0 or value < -2147483648.0:
				return _cannot("%s is too large for Godot" % _shown(value))
	var parts: PackedStringArray = PackedStringArray()
	for value: float in n:
		parts.append(str(int(value)) if type in [TYPE_VECTOR2I, TYPE_VECTOR3I, TYPE_VECTOR4I, TYPE_RECT2I] else var_to_str(value))
	# The numbers are checked, so this text can hold nothing but numbers.
	return str_to_var("%s(%s)" % [type_string(type), ", ".join(parts)])


func _convert_colour(raw: Variant) -> Variant:
	if raw is String:
		var text: String = (raw as String).strip_edges()
		if not text.contains(","):
			var one: Color = Color.from_string(text, Color(0.1, 0.2, 0.3, 0.4))
			var two: Color = Color.from_string(text, Color(0.4, 0.3, 0.2, 0.1))
			return one if one == two else _cannot(_needed(TYPE_COLOR, raw))
	var n: PackedFloat64Array = _numbers(raw, 0)
	if not _why.is_empty() or n.size() < 3 or n.size() > 4:
		return _cannot(_needed(TYPE_COLOR, raw))
	if n[0] > 16.0 or n[1] > 16.0 or n[2] > 16.0:
		return _cannot("the parts of a colour go from 0 to 1; for values up to 255 send a text such as '#ff8800'")
	return Color(n[0], n[1], n[2], n[3] if n.size() == 4 else 1.0)


## A choice from a list such as "Inherit,Pausable,Always" or "Asleep:0,Awake:1", by number or
## by name. Capital letters, spaces and a prefix (PROCESS_MODE_ALWAYS) do not matter.
func _convert_choice(raw: Variant, hint_text: String, as_flags: bool = false) -> Variant:
	var names: PackedStringArray = PackedStringArray()
	var values: Array[int] = []
	var following: int = 0
	for entry: String in hint_text.split(","):
		var colon: int = entry.rfind(":")
		if colon > 0 and entry.substr(colon + 1).strip_edges().is_valid_int():
			following = int(entry.substr(colon + 1).strip_edges())
			names.append(entry.left(colon))
		else:
			names.append(entry)
			if as_flags:
				following = 1 << values.size()
		values.append(following)
		following += 1
	var number: Variant = _number(raw)
	if number != null and float(number) == floorf(float(number)) and (as_flags or values.has(int(number))):
		return int(number)
	if raw is String:
		var wanted: String = _bare(raw as String)
		for i: int in names.size():
			if _bare(names[i]) == wanted:
				return values[i]
		var hits: Array[int] = []
		for i: int in names.size():
			if not _bare(names[i]).is_empty() and wanted.ends_with(_bare(names[i])) and (raw as String).contains("_"):
				hits.append(values[i])
		if hits.size() == 1:
			return hits[0]
	var offers: PackedStringArray = PackedStringArray()
	for i: int in names.size():
		offers.append("%s (%d)" % [names[i], values[i]])
	return _cannot("%s is not one of the choices: %s" % [_shown(raw), ", ".join(offers.slice(0, 40))])


## All ticks of a list such as "Fire,Water" or "Fill:1,Expand:2" together.
static func _known_ticks(hint_text: String) -> int:
	var all: int = 0
	var place: int = 0
	for entry: String in hint_text.split(","):
		var number: String = entry.substr(entry.rfind(":") + 1).strip_edges() if entry.contains(":") else ""
		all |= number.to_int() if number.is_valid_int() else 1 << place
		place += 1
	return all


static func _bare(text: String) -> String:
	return text.to_lower().replace(" ", "").replace("_", "").replace("-", "")


## A path starts below the scene's top node, as in every other command. One that starts at the node itself begins with a
## dot, for example "../Door" or "./Hinge". What Godot keeps always starts at the node itself.
func _convert_node_path(text: String, node: Node) -> Variant:
	var clean: String = text.strip_edges()
	if clean.is_empty() or node == null or clean.begins_with(".") and clean != ".":
		return NodePath(clean)
	var tail: String = ":" + clean.get_slice(":", 1) if clean.contains(":") else ""  # a value of that node
	if clean.count(":") > 1:
		tail = clean.substr(clean.find(":"))
	var target: Node = _find_node(clean.get_slice(":", 0)) if not clean.begins_with(":") else null
	_why = ""
	if target == null or node.get_node_or_null(NodePath(clean)) != null and clean.begins_with("%"):
		return NodePath(clean)
	return NodePath(str(node.get_path_to(target)) + tail)


func _convert_object(raw: Variant, classes: String, is_node: bool, node: Node) -> Variant:
	if raw == null:
		return null
	if not raw is String or (raw as String).strip_edges().is_empty():
		var wanted: String = "a node path" if is_node else "a file path such as res://materials/blue.tres"
		return _cannot("it needs %s, or null to empty the slot; sent was %s" % [wanted, _shown(raw)])
	if is_node:
		var target: Node = _find_node(raw)
		if target == null and node != null:
			target = node.get_node_or_null(NodePath((raw as String).strip_edges()))
		if target == null:
			return null
		_why = ""
		if _is_one_of(target, classes):
			return target
		return _cannot("'%s' is %s; it needs %s" % [str(raw), _a(target.get_class()), _class_words(classes)])
	var path: String = _project_file(raw, "file")
	if path.is_empty():
		return null
	var errors: ErrorLog = ErrorLog.new()
	OS.add_logger(errors)
	var found: Resource = load(path) if ResourceLoader.exists(path) else null
	OS.remove_logger(errors)
	if found == null:
		return _cannot("%s cannot be loaded as a Godot resource. %s" % [path, errors.first()])
	if _is_one_of(found, classes):
		return found
	return _cannot("%s is %s; it needs %s" % [path, _a(found.get_class()), _class_words(classes)])


static func _is_one_of(object: Object, classes: String) -> bool:
	if classes.is_empty():
		return true
	for entry: String in classes.split(","):
		var wanted: String = entry.strip_edges()
		if wanted.is_empty() or wanted.begins_with("-"):
			continue
		if object.is_class(wanted):
			return true
		var script: Script = object.get_script() as Script
		while script != null:
			if str(script.get_global_name()) == wanted:
				return true
			script = script.get_base_script()
	return false


func _convert_packed(raw: Variant, type: int, node: Node) -> Variant:
	var part: int = int(PACKED_PART[type])
	if not raw is Array:
		return _cannot("it needs a list, and each entry must be %s; sent was %s" % [_needs(part), _shown(raw)])
	var out: Array = []
	for entry: Variant in raw as Array:
		var made: Variant = _convert_plain(entry, part, 0, "", null, node)
		var byte: bool = type == TYPE_PACKED_BYTE_ARRAY
		if made is int and (byte or type == TYPE_PACKED_INT32_ARRAY) \
				and (int(made) < (0 if byte else -2147483648) or int(made) > (255 if byte else 2147483647)):
			_why = "it goes from %s; sent was %s" % ["0 to 255" if byte else "-2147483648 to 2147483647", _shown(entry)]
		out.append(made)
		if not _why.is_empty():
			return _cannot("entry %d of the list: %s" % [out.size(), _why])
	return type_convert(out, type)


func _convert_list(raw: Variant, hint: int, hint_text: String, current: Variant, node: Node) -> Variant:
	if not raw is Array:
		return _cannot("it needs a list; sent was %s" % _shown(raw))
	# Typed lists describe their entries as "type/hint:text", for example "24/17:Texture2D".
	var part: int = TYPE_NIL
	var part_hint: int = PROPERTY_HINT_NONE
	var part_text: String = ""
	if hint == PROPERTY_HINT_TYPE_STRING and hint_text.contains(":"):
		var head: PackedStringArray = hint_text.get_slice(":", 0).split("/")
		part = int(head[0])
		part_hint = int(head[1]) if head.size() > 1 else PROPERTY_HINT_NONE
		part_text = hint_text.substr(hint_text.find(":") + 1)
	elif current is Array and (current as Array).is_typed():
		part = (current as Array).get_typed_builtin()
		part_text = str((current as Array).get_typed_class_name())
		part_hint = PROPERTY_HINT_RESOURCE_TYPE if part == TYPE_OBJECT else PROPERTY_HINT_NONE
	if part == TYPE_NIL:
		return _keep_list(raw as Array, current as Array if current is Array else [], node)
	if part in [TYPE_ARRAY, TYPE_DICTIONARY]:
		return _cannot("lists inside this list have fixed types, and the bridge cannot fill those")
	var out: Array = []
	for entry: Variant in raw as Array:
		var part_row: Dictionary = {"type": part, "hint": part_hint, "hint_string": part_text}
		var made: Variant = _convert(entry, part_row, null, node)
		if _why.is_empty() and (made is int or made is float):
			_why = _outside(part_row, float(made), made)
		out.append(made)
		if not _why.is_empty():
			return _cannot("entry %d of the list: %s" % [out.size(), _why])
	if part != TYPE_OBJECT:
		return Array(out, part, &"", null)
	if current is Array and (current as Array).is_typed():
		return Array(out, TYPE_OBJECT, (current as Array).get_typed_class_name(), (current as Array).get_typed_script())
	return Array(out, TYPE_OBJECT, StringName(part_text), null) if ClassDB.class_exists(part_text) else out


## JSON knows only texts, numbers, lists, tables, true, false and null. In a list or table without fixed kinds a place
## would otherwise come back as a list, and a game that reads it would stop. So whatever is sent for a place takes the
## kind that is there now, and what has not changed stays as it is, to the last digit.
func _keep_kind(raw: Variant, current: Variant, node: Node) -> Variant:
	_why = ""
	if raw == null:
		return null
	if current != null and _as_json(raw) == _as_json(_json_safe(current)):
		return current.duplicate(true) if current is Array or current is Dictionary else current
	if _was_shortened(raw):
		return _cannot(SHORTENED)
	var kind: int = typeof(current)
	var other: bool = kind == TYPE_ARRAY and not raw is Array or kind == TYPE_DICTIONARY and not raw is Dictionary
	if other or kind in [TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING]:
		if raw is Array:
			return _keep_list(raw as Array, [], node)
		if raw is Dictionary:
			return _keep_table(raw as Dictionary, {}, node)
		if raw is float and kind != TYPE_FLOAT and float(raw) == floorf(float(raw)) and absf(float(raw)) < 9.2e18:
			return int(raw)
		return float(raw) if raw is int and kind == TYPE_FLOAT else raw
	var made: Variant = _convert_object(raw, "", current is Node, node) if kind == TYPE_OBJECT \
			else _convert_plain(raw, kind, PROPERTY_HINT_NONE, "", current, node)
	if not _why.is_empty():
		return _cannot(_why + ". To put another kind of value there, set it to null first")
	return made


## An entry that all others are like, when JSON does not know their kind, else null.
static func _model(entries: Array) -> Variant:
	for entry: Variant in entries:
		if typeof(entry) != typeof(entries[0]):
			return null
	if entries.is_empty() or typeof(entries[0]) in [TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_STRING, TYPE_ARRAY, TYPE_DICTIONARY]:
		return null
	return entries[0]


func _keep_list(raw: Array, old: Array, node: Node) -> Variant:
	var places: Dictionary = {}  # what is there now, as JSON -> its places
	var out: Array = []
	var known: Array[bool] = []
	var taken: Dictionary = {}
	out.resize(raw.size())
	known.resize(raw.size())
	var sent: Array = raw.map(func(entry: Variant) -> String: return _as_json(entry))
	for i: int in old.size():
		var text: String = _as_json(_json_safe(old[i]))
		if i < raw.size() and sent[i] == text:
			known[i] = true
			taken[i] = true
			out[i] = _keep_kind(raw[i], old[i], node)
		else:
			places.get_or_add(text, []).append(i)
	for i: int in raw.size():
		var same: Array = places.get(sent[i], [])
		if not known[i] and not same.is_empty():  # it has another place now
			known[i] = true
			taken[same[0]] = true
			out[i] = _keep_kind(raw[i], old[same.pop_front()], node)
	var model: Variant = _model(old)
	_why = ""
	for i: int in raw.size():
		if known[i]:
			continue
		out[i] = _keep_kind(raw[i], old[i] if i < old.size() and not taken.has(i) else model, node)
		if not _why.is_empty() and model == null and not _was_shortened(raw[i]):
			out[i] = _keep_kind(raw[i], null, node)  # in a mixed list the entries may have moved
		if not _why.is_empty():
			return _cannot("entry %d of the list: %s" % [i + 1, _why])
	return out


func _keep_table(raw: Dictionary, old: Dictionary, node: Node) -> Variant:
	var keys: Dictionary = {}  # the key as a text -> the key
	for key: Variant in old:
		keys[str(key)] = key
	if keys.size() != old.size():
		return _cannot("two keys of this table look the same as text, so the bridge cannot tell them apart")
	var kind: int = typeof(old.keys()[0]) if not old.is_empty() else TYPE_STRING
	if old.keys().any(func(key: Variant) -> bool: return typeof(key) != kind):
		kind = TYPE_STRING
	var sent: Dictionary = {}
	for key: Variant in raw:
		sent[str(key)] = raw[key]
	if sent.has("...") and _was_shortened("... " + str(sent["..."])):
		return _cannot(SHORTENED)
	var model: Variant = _model(old.values())
	var out: Dictionary = {}
	_why = ""
	for text: String in keys.keys().filter(func(one: String) -> bool: return sent.has(one)):
		out[keys[text]] = _keep_kind(sent[text], old[keys[text]], node)
		if not _why.is_empty():
			return _cannot("at '%s': %s" % [text, _why])
	for text: String in sent:
		if keys.has(text):
			continue
		var key: Variant = text
		if kind == TYPE_INT and text.is_valid_int() or kind == TYPE_FLOAT and text.is_valid_float() \
				or kind in [TYPE_STRING_NAME, TYPE_NODE_PATH]:
			key = type_convert(text, kind)
		out[key] = _keep_kind(sent[text], model, node)
		if not _why.is_empty() and not _was_shortened(sent[text]):
			out[key] = _keep_kind(sent[text], null, node)
		if not _why.is_empty():
			return _cannot("at '%s': %s" % [text, _why])
	return out


static func _as_json(value: Variant) -> String:
	return JSON.stringify(JSON.parse_string(JSON.stringify(value)))


## True for the words that stand in an answer for the part of a long value that was left out.
static func _was_shortened(raw: Variant) -> bool:
	if not raw is String:
		return false
	var text: String = raw as String
	return (text.begins_with("... ") and text.ends_with(" in all") and text.get_slice(" ", 1).is_valid_int()
			or text.ends_with(" characters in all)") and text.contains(" ... (the beginning; "))


static func _same_value(a: Variant, b: Variant) -> bool:
	if a == null or b == null:
		return a == null and b == null
	if (a is int or a is float) and (b is int or b is float):
		return is_equal_approx(float(a), float(b))
	if (a is String or a is StringName or a is NodePath) and (b is String or b is StringName or b is NodePath):
		return str(a) == str(b)
	if typeof(a) != typeof(b):
		return false
	match typeof(a):
		TYPE_VECTOR2:
			return (a as Vector2).is_equal_approx(b as Vector2)
		TYPE_VECTOR3:
			return (a as Vector3).is_equal_approx(b as Vector3)
		TYPE_VECTOR4:
			return (a as Vector4).is_equal_approx(b as Vector4)
		TYPE_COLOR:
			return (a as Color).is_equal_approx(b as Color)
		TYPE_RECT2:
			return (a as Rect2).is_equal_approx(b as Rect2)
		TYPE_AABB:
			return (a as AABB).is_equal_approx(b as AABB)
		TYPE_QUATERNION:
			return (a as Quaternion).is_equal_approx(b as Quaternion)
		TYPE_PLANE:
			return (a as Plane).is_equal_approx(b as Plane)
		TYPE_BASIS:
			return (a as Basis).is_equal_approx(b as Basis)
		TYPE_TRANSFORM2D:
			return (a as Transform2D).is_equal_approx(b as Transform2D)
		TYPE_TRANSFORM3D:
			return (a as Transform3D).is_equal_approx(b as Transform3D)
	return a == b


static func _round(value: float) -> Variant:
	return snappedf(value, 0.000001) if is_finite(value) else str(value)


## A value in a form that JSON can hold. Long lists are cut and say so.
func _json_safe(val: Variant, depth: int = 0) -> Variant:
	if typeof(val) == TYPE_ARRAY or PACKED_PART.has(typeof(val)):
		var list: Array = []
		for entry: Variant in val:
			if list.size() == 100 or depth > 3:
				list.append("... %d in all" % val.size())
				break
			list.append(_json_safe(entry, depth + 1))
		return list
	match typeof(val):
		TYPE_NIL, TYPE_BOOL, TYPE_INT:
			return val
		TYPE_STRING:
			var text: String = val as String
			return text if text.length() <= 4000 else _beginning(text)
		TYPE_FLOAT:
			return _round(float(val))
		TYPE_VECTOR2, TYPE_VECTOR2I:
			return [_round(float(val.x)), _round(float(val.y))]
		TYPE_VECTOR3, TYPE_VECTOR3I:
			return [_round(float(val.x)), _round(float(val.y)), _round(float(val.z))]
		TYPE_VECTOR4, TYPE_VECTOR4I, TYPE_QUATERNION:
			return [_round(float(val.x)), _round(float(val.y)), _round(float(val.z)), _round(float(val.w))]
		TYPE_COLOR:
			var c: Color = val as Color
			return [_round(c.r), _round(c.g), _round(c.b), _round(c.a)]
		TYPE_RECT2, TYPE_RECT2I:
			return [
				_round(float(val.position.x)), _round(float(val.position.y)), _round(float(val.size.x)), _round(float(val.size.y)),
			]
		TYPE_DICTIONARY:
			var table: Dictionary = {}
			for key: Variant in val as Dictionary:
				if table.size() == 100 or depth > 3:
					table["..."] = "%d in all" % (val as Dictionary).size()
					break
				table[str(key)] = _json_safe((val as Dictionary)[key], depth + 1)
			return table
		TYPE_OBJECT:
			if not is_instance_valid(val):
				return null
			if val is Node:
				var root: Node = _edited_root()
				if root != null and (val == root or root.is_ancestor_of(val as Node)):
					return _path_of(val as Node)
				return str((val as Node).name)
			if val is Resource:
				var path: String = (val as Resource).resource_path
				if not path.is_empty() and not path.contains("::"):
					return path
				if depth > 1:
					return (val as Resource).get_class()
				return {"type": (val as Resource).get_class(), "values": _changed_values(val as Object, {}, depth + 1)}
	return str(val)

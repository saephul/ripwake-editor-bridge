@tool
extends "res://addons/ripwake_editor_bridge/editor_bridge.gd"
var tried: bool = false
func _enter_tree() -> void:
	# Only the dedicated, disposable QA project may run this mutation probe.
	if not ProjectSettings.get_setting("ripwake/editor_bridge/test_probe", false) or _read_bridge_token() != "a".repeat(64):
		tried = true
		push_error("The undo probe requires a dedicated synthetic project.")
		return
	_token = "a".repeat(64)
func _process(_delta: float) -> void:
	if tried or _edited_root() == null:
		return
	tried = true
	_run()
func _expect(value: bool, label: String) -> void:
	if value:
		print("PASS ", label)
	else:
		push_error("FAIL " + label)
func _request(method: String, args: Dictionary, token: String = "a".repeat(64), project: String = ProjectSettings.globalize_path("res://")) -> Dictionary:
	return handle_request({"id": 1, "method": "authorized_call", "project_dir": project, "token": token, "params":{"method": method, "args": args}})
func _run() -> void:
	var scene: Node = _edited_root()
	var child: Node = scene.get_node("Child")
	var grandchild: Node = child.get_node("Grandchild")
	var escaped: String = str(scene.get_parent().get_path())
	_expect(not _request("inspect_node", {"node_path": escaped}).ok, "absolute outside node refused")
	_expect(not _request("delete_node", {"node_path": ".."}).ok, "parent outside node refused")
	_expect(not _request("open_scene", {"scene_path":"res://../room.tscn"}).ok, "traversal scene path refused")
	_expect(not _request("set_node_property", {"node_path":"Child","property":"name","value":"other"}).ok, "node identity property refused")
	_expect(not _request("delete_node", {"node_path":"Child"}, "x").ok, "wrong token refused")
	_expect(not _request("delete_node", {"node_path":"Child"}, _token, "/other").ok, "wrong project refused")
	_expect(grandchild.owner == scene, "nested original owner")
	var history_id: int = get_undo_redo().get_object_history_id(scene)
	_expect(_request("delete_node", {"node_path":"Child"}).ok, "nested delete")
	_expect(scene.get_node_or_null("Child") == null, "actually removed node")
	var history: UndoRedo = get_undo_redo().get_history_undo_redo(history_id)
	_expect(history.undo(), "undo action")
	_expect(scene.get_node_or_null("Child/Grandchild") == grandchild, "undo restores subtree")
	_expect(child.owner == scene and grandchild.owner == scene, "undo restores all original owners")
	print("REVIEW_PROBE_COMPLETE")
	get_tree().quit.call_deferred()

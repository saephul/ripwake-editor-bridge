# Ripwake Editor Bridge reference

Start with the [guide](README.md). This page is for looking things up.

## Commands for the terminal

Run them in the folder in which you unzipped the package. Each line begins with `python addons/ripwake_editor_bridge/companion/editor_bridge.py`, followed by one of these:

| Command | What it does |
|---|---|
| `install --project "PATH_TO_PROJECT"` | Copies the plugin into a project, makes a key if there is none, and prints the settings for assistants. With `--force` it also replaces plugin files that differ from this package. |
| `doctor --project "PATH_TO_PROJECT"` | Checks the files, the key and the port, also while Godot is closed. It does not talk to Godot. |
| `ping --project "PATH_TO_PROJECT"` | Asks the open editor for an answer. |
| `call TOOL --project "PATH_TO_PROJECT" name=value ...` | Runs one tool. Put a value with spaces, commas or brackets in quotes together with its name: `"position=[0, 1, 0]"`. `--args` takes all values as one JSON object instead. |
| `serve --project "PATH_TO_PROJECT"` | The MCP server. Assistants start it themselves. |

`install` ends with 0 when all is well, 1 when it stopped and changed nothing, 2 when the folder is not a Godot project. The others end with 0 or 1. All commands except `install` take the current folder if `--project` is left out.

## Settings

| Setting | In Project Settings > General | Environment variable | If not set |
|---|---|---|---|
| Port | `ripwake/editor_bridge/port` | `RIPWAKE_EDITOR_BRIDGE_PORT` | 8778 |
| Folder for pictures | `ripwake/editor_bridge/capture_dir` | `RIPWAKE_EDITOR_BRIDGE_CAPTURE_DIR` | `user://editor_bridge` |

The environment variable wins over the project setting. The companion also takes `--port`. Projects that are open at the same time need different ports. After a change of the port, switch the plugin off and on.

## Tools

An assistant sees these 18 tools. Every tool that changes the scene makes one undo step named `Bridge: ...`.

| Tool | Values | What it does |
|---|---|---|
| `editor_ping` | | Names the project, the scene in front, the view in front and the Godot version. `status` is `ok` when changes are possible. |
| `editor_get_scene_tree` | `node_path`, `max_depth` 1 to 8 (3), `max_children` 1 to 1000 (60), `first_child` (0) | Lists nodes with path, type, position, rotation and, where it is not 1, scale. A long list says where to go on. A `file_note` says when another program has changed the file of this scene. |
| `editor_get_selection` | | Lists the nodes that are selected in the editor. |
| `editor_inspect_node` | `node_path` | One node with its groups, its script, the values that the script shows in the Inspector, and all other values that are not the default. |
| `editor_set_transform` | `node_path`, `position`, `rotation_degrees`, `scale` | Moves, turns or scales a node. |
| `editor_set_property` | `node_path`, `property`, `value` | Changes one value, see below. |
| `editor_add_node` | `type`, `name`, `parent_path`, `position`, `rotation_degrees`, `scale`, `primitive` (box, sphere, cylinder, plane), `primitive_size`, `color` | Adds a node of a built-in type. `primitive` gives a MeshInstance3D something to see or a CollisionShape3D something to touch. For a 2D body, add a CollisionPolygon2D and set its `polygon` to a list of points. `color` works for meshes, lights, sprites, labels and other 2D nodes. |
| `editor_instance_scene` | `scene_path`, `parent_path`, `name`, `position`, `rotation_degrees`, `scale` | Places a scene or an imported model. Later changes of the original show in all placed copies. |
| `editor_duplicate_node` | `node_path`, `name`, `position`, `rotation_degrees`, `scale` | Copies a node with everything below it. The copy comes directly behind the original. |
| `editor_delete_node` | `node_path` | Deletes a node with everything below it. The top node and parts of a base scene are refused. Paths of other nodes that lead to it are emptied and tracks of animations in this scene are removed, as when a person deletes it. `emptied` and `tracks_removed` name them, and one undo brings all of it back. |
| `editor_open_scene` | `scene_path` | Opens a scene or brings it to the front. If another program has changed the file since, it is loaded again (`"reloaded": true`). If the open scene has unsaved changes, it stays as it is, and a `note` says so. |
| `editor_save_scene` | | Saves the scene in front and reads the file back. Refused if another program has changed the file since Godot read it. |
| `editor_rescan_filesystem` | | Lets Godot look for new and changed files and waits for the import, up to 25 seconds. Changed scripts and materials are loaded again, and mistakes in scripts are listed under `errors`. In an editor without a window Godot does not load changed scripts again; the answer says so. |
| `editor_focus_node` | `node_path`, `distance` (8), `yaw_deg` (35), `pitch_deg` (24), `height_offset` (1.2) | Points the 3D view of the editor at a node. What is selected stays selected. |
| `editor_capture_viewport` | `mode` (3d or 2d), `name`, `viewport_index` 0 to 3 | Saves the 3D or 2D view as a PNG file and names its path. A picture with the same name is replaced. It always shows the scene as it is now, also when the Script or Game view is in front. A 2D picture shows the place you are looking at in the 2D view, or the area of the game's window when that view is not in front. |
| `editor_undo`, `editor_redo` | `any_step` (false) | One step back or forward. Steps that a person made are refused unless `any_step` is true. |
| `scene_read_tscn` | `scene_path`, `max_nodes` (150) | Lists the nodes of a saved `.tscn` file. For a folder, such as `res://` or `res://materials`, it lists the project's files there. Works while Godot is closed. Its list stands beside `ok`, not inside `result`. |

**Paths of nodes** start below the scene's top node: `Room/Crate`. A dot, `.`, is the top node. **Paths of files** start with `res://` and must be spelled exactly as the file is, with the same capital letters.

**Values.** The bridge looks up what kind of value a property takes and refuses anything else.

| Kind | Send |
|---|---|
| Number, true or false, text | the value; `"2.5"` and `"true"` are understood too. Limits for numbers: see below. |
| Position, size | `[x, y]` or `[x, y, z]`; whole numbers where Godot wants whole numbers. Inside a container (VBoxContainer, GridContainer and so on) the container decides about both, so they are refused there. |
| Turn of a node | `rotation_degrees`, for example `[0, 90, 0]` in 3D or `90` in 2D |
| Another angle | as in a script. Some, such as `floor_max_angle` of a CharacterBody3D, are in radians: `0.7854` is 45 degrees. The answer then names the degrees too, and more than a full turn is refused. Speeds, such as `angular_velocity`, may be larger. |
| Colour | `[red, green, blue]` or with alpha, each from 0 to 1; or a text such as `"#ff8800"` or `"red"` |
| Choice | its name or its number, for example `"Disabled"` or `4` for `process_mode` |
| Several ticks (flags) | a list of names such as `["Fire", "Air"]`, or the number |
| Material, mesh, texture, sound or another file | its path, for example `"res://materials/blue.tres"`; `null` empties the slot |
| A new colour for a 3D part | a colour for `material_override`. The part gets its own copy of the material that it has there, in this colour, or a plain one. Material files are not changed. |
| Points of a 2D shape, line or path | a list of points: `[[0, 0], [80, 0], [80, 20]]` |
| Another node | its path below the top node, for example `"Room/Door"`. A path that begins with a dot is counted from the node itself: `"../Door"`. Where Godot wants the path of a value, add it behind a colon: `"Room/Door:position"`. A node of a kind that the Inspector would not offer is refused. `root_motion_track` is kept as a path from the root node of the animations. |
| List | a list; every entry must fit. Lists inside lists may be 40 levels deep. |
| Table, or a list without a fixed kind | the whole table or list. What is there now keeps its kind: a place stays a place, a colour a colour, a whole number a whole number. To put another kind of value in its place, set the entry to `null` first. A list or table that was shortened when you read it is refused, because the rest would be lost. |

**Limits for numbers.** Where the Inspector has limits, the same limits count here, and the reason of a refusal names them. Whole numbers without an upper limit in the Inspector, for example how many particles a node makes, are refused above 100,000, or above 100 times their usual value or their range if that is more. A slip there can make Godot create so many things that the PC runs out of memory. A person can still type a larger number in the Inspector. The length of a list that is set by a number goes up to 10,000, and the size of a viewport up to 16,384. The radius of a RootMotionView goes up to 200 times its cell size, because the editor draws all its cells again in each frame. Numbers of your own scripts have no such limit. Nothing takes a number above about 3.4e38, because Godot would store it as infinite.

Name, script, owner and groups of a node, and values inside a material, a mesh or another resource, cannot be changed through the bridge. The refusal says what to do instead.

## Answers

Every answer is a JSON object.

- `"ok": true` with `result`: it was done and checked.
- `"ok": false` with `error`: nothing was changed, unless the text says otherwise.
- `open_scene`: the scene that was in front.
- `note`: something worth knowing, for example that a node got another name because the name was taken, or that another scene is in front now. It also names the steps that a person or another assistant has made in this scene since your last call, at most the last six, in the words of Godot's own History panel. It says when a scene that you worked on was closed or loaded again, and when a request had to wait for more than a second, with the reason.

Values longer than 5,000 characters are shortened, and the answer says so.

A request that the editor could not begin within 10 seconds is dropped and never carried out later. An assistant can also withdraw a request (`notifications/cancelled`) as long as the editor has not begun. Once it has begun, the companion waits up to 45 seconds for its end.

**Look first.** The first change of a conversation is refused until the assistant has opened a scene or looked at the one in front. A person may have any scene open, and an assistant that has not looked cannot know which.

**Several requests at once.** An assistant may send a group of requests before it has seen the first answer. Two rules keep such a group in the right scene. When `editor_open_scene` is refused, misspelt or withdrawn, or when the group contains a command that does not exist, every change behind it is refused as well, until the assistant has opened a scene or looked at the one in front and read the answer. When it looks and changes in one go, and the look shows another scene than before, or the first one of the conversation, the changes are refused, because they were decided before the look.

**After a person's Ctrl+Z.** In Godot a new step deletes the steps that were just taken back. So for 30 seconds after a person has gone back in the history, commands that make a new step wait, and are then refused with the reason, as long as there is something to bring back. Looking, saving, undo and redo work meanwhile. The assistant's own undo does not count.

## How the two parts talk

The companion speaks MCP (JSON-RPC, one message per line) over standard input and output with the assistant, and opens one connection to `127.0.0.1` for each request to the editor. Both sides first prove that they know the key of the project, by an HMAC-SHA256 over random numbers from both sides; the key itself is not sent. Requests and answers carry the same kind of proof. They are not encrypted, and never leave the PC.

A request may be up to 1 megabyte long. The plugin serves up to 32 connections and carries out one request at a time.

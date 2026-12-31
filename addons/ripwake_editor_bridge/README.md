# Ripwake Editor Bridge

**Version 2.0.0, for Godot 4.8.** Part of Ripwake Tools for Godot. It is free, under the MIT license in `LICENSE.txt`.

This tool lets an AI assistant, or a line that you type in a terminal, work in the scene that is open in your Godot editor. It can look at the scene, add and move nodes, change values, save, and take a picture. You see every change at once, and each change is one step in Godot's own undo list, so Ctrl+Z takes it back.

It has two parts. The **plugin** runs inside Godot. The **companion** is a small Python program that your assistant talks to. The two talk to each other on your PC only.

**What stays with you.** The tool cannot write scripts or attach them to a node, connect signals, rename a node, move it to another parent or put it in a group, change project settings, or run your game. The assistant can tell you what to do there.

You need Godot 4.8 and Python 3.10 or later. An assistant is optional.

![A small island with a lighthouse, open in the Godot editor](docs/lighthouse.png)

*A test script built this scene through the bridge, with 119 requests and no other access to the editor. The sky, the sea and the lamp use three material files that were in the project before.*

## First start

Use a project that you can afford to lose, or a copy of one.

1. **Unzip this package into a folder that can stay where it is**, outside your Godot project. Your assistant will start the companion from there.

2. **Open a terminal in that folder and install the plugin into your project.** Replace PATH_TO_PROJECT with the folder that holds `project.godot`, and keep the quotes. This line and all the others below work in PowerShell and in the Windows command prompt. On Linux and macOS the program may be called `python3`.

   ```text
   python addons/ripwake_editor_bridge/companion/editor_bridge.py install --project "PATH_TO_PROJECT"
   ```

   It prints `Ripwake Editor Bridge 2.0.0 is installed in ...` and then settings for assistants, which you need later. It copies two files into your project and makes a key. It does not change your project settings or your assistant.

3. **Open the project in Godot and switch the plugin on.** Choose Project > Project Settings > Addons > Plugins and tick **On** in the line Ripwake Editor Bridge. The Output panel at the bottom says `Ripwake Editor Bridge listening on 127.0.0.1:8778`.

   ![The list of plugins with Ripwake Editor Bridge switched on](docs/plugin_on.png)

4. **Open a 3D scene, or make one and save it once**, for example as `room.tscn`.

5. **Put a box into it from the terminal.** Run these three lines one after another and watch the Godot window.

   ```text
   python addons/ripwake_editor_bridge/companion/editor_bridge.py ping --project "PATH_TO_PROJECT"
   python addons/ripwake_editor_bridge/companion/editor_bridge.py call editor_add_node --project "PATH_TO_PROJECT" type=MeshInstance3D name=Box primitive=box
   python addons/ripwake_editor_bridge/companion/editor_bridge.py call editor_set_transform --project "PATH_TO_PROJECT" node_path=Box "position=[0, 1, 0]"
   ```

   The first line answers with `"ok": true` and the name of your project and scene. The second line puts a box in the middle of the scene. The third line lifts it by one metre. Now click in the Godot window and press Ctrl+Z twice: the box sinks back, then it is gone.

   ![The box in the scene after the third line](docs/first_box.png)

If something else happens, look at [If something does not work](#if-something-does-not-work).

## Connect an assistant

`install` prints the settings with your own paths filled in. Run the same line again whenever you want to see them; it changes nothing when the plugin is already there.

- **Claude Code.** Do one of two things in the folder in which you start Claude Code: save the first printed text as `.mcp.json`, or paste the printed line that begins with `claude mcp add`. Start Claude Code in that folder and allow the server when it asks. Type `/mcp` to see whether it is connected.
- **Codex.** Add the printed lines to `.codex/config.toml` in your user folder and start Codex again.
- **Other assistants that can start MCP servers.** Those that keep a list called `mcpServers` take the same text as `.mcp.json`. For any other, enter the command and the words after it as `install` prints them.

Then open your project in Godot and ask for something small, for example:

> Look at the scene that is open in Godot. Build a small table in the middle, with a flat box as its top and four thin cylinders as legs. Take a picture and check that it looks right. Do not save yet.

What your assistant reads from your scene, including pictures, goes to the company that runs the assistant, like everything else in your talk with it.

## Working in the same editor

You can keep working while the assistant does. These rules keep the two of you apart:

- **It works in the scene in front, and looks before it changes.** At the start of a conversation, and whenever you have brought another scene to the front, its next change is refused. It has to look at the scene in front, or open the right one, before it can go on. So nothing lands in the wrong scene.
- **It waits for you.** It changes nothing while Godot saves or shows a progress bar, while a menu or a question such as "Delete node?" is open, or while you hold a mouse button. While you type, it opens no other scene. After 10 seconds a waiting request is dropped, the assistant is told why, and nothing is carried out later.
- **Your steps are yours.** The assistant's undo takes back only steps that were made through the bridge. If you made the last step, it is refused, unless the assistant asks for it on purpose with `any_step`. Your own Ctrl+Z and Ctrl+Shift+Z work on all steps. As always in Godot, a new step clears the steps that were just taken back. So the assistant makes no new step for half a minute after your last Ctrl+Z, and you can look back and bring everything back in peace.
- **It hears what you did.** When you move, delete or undo something, the next answer names that step to the assistant and asks it to talk to you before it changes that back. The same goes for the steps of a second assistant, and for a scene that you closed or loaded again.
- **What you have selected stays selected.** The 3D view turns only when the assistant points it at something.
- **Saving is checked.** After saving, the file is read back, so "ok" means that the scene is on your disk. The whole scene is saved, with your own unsaved changes in it. The assistant can only save a scene that you have saved once yourself, because a new scene has no file name yet.
- **Files that another program has changed are not overwritten.** If Git, for example, has changed the file of the open scene, the assistant has to load the new version before it goes on. If something in the open scene is unsaved, the assistant cannot save, and you decide which version stays.
- **What does not fit is refused.** A value of the wrong kind, a number outside the limits that the Inspector shows, a damaged file, deleting a part that belongs to a base scene: the assistant gets the reason, and nothing changes.

## If something does not work

Look up how the message begins.

| Message | What to do |
|---|---|
| `No Godot editor answers on 127.0.0.1:8778` | Godot is closed or the plugin is off. Open the project and check Project > Project Settings > Addons > Plugins. |
| `The editor that answers on port 8778 has another project open` | Two projects use the same number. Give each its own: Project > Project Settings > General, setting `ripwake/editor_bridge/port`. Then switch the plugin off and on in that project. |
| `Ripwake Editor Bridge is not listening`, in Godot's Output panel | The rest of the line gives the reason: the number is in use by another project, or the key is missing. The plugin tries again every few seconds, so you do not have to restart Godot. |
| `The bridge key of this project ... is missing or damaged` | Run `install` for this project again. This is normal after the `.godot` folder was deleted. If the key file is there but damaged, close Godot and move that one file away first. |
| `The add-on that runs in the editor is an older version` | Run `install` with `--force` at the end, then switch the plugin off and on. |
| `Version ... is installed in` or `... differ from this version`, from `install` | Your project has an older or a changed copy, and it was left alone. If you changed those files yourself, copy them somewhere else. Then run the line again with `--force` at the end. |
| `The program that answers on port 8778 is not the Ripwake Editor Bridge` | Another program uses this number. It was told nothing. Choose another number as described above. |
| `The Godot editor did not answer in time` | Godot is busy, for example with an import. Nothing was changed, and the request will not be carried out later. Look at the Godot window and try again. |
| `The question '...' is open in the Godot editor`, or `The window '...' is open` | Answer the question or close the window in Godot. Then the assistant can go on. |
| `A menu or an input field is open`, `Someone is holding a mouse button`, `Someone is typing` | The assistant did not want to get in your way. It can try again in a moment. If nobody is at the editor, click once into the Godot window. |
| `Someone has just taken back ...` | You pressed Ctrl+Z less than half a minute ago. A new step now would make it impossible to bring that back. The assistant can go on when the half minute is over, or as soon as you have brought the steps back. |
| `The Godot editor closed the connection` | Godot was closed, or the plugin was switched off, at that moment. Open the project and look at the scene before you repeat the request. |
| `The Godot editor has started this but did not finish` | Look at the scene before you repeat the request, because the change may still arrive. |
| `The scene in front has changed` | You or another assistant brought another scene to the front. Nothing was changed. The assistant should look again, or open the scene that it wants. |
| `You have not seen yet which scene is in front` | Each conversation begins with a look, so that no change lands in a scene the assistant does not know. It should call `editor_get_scene_tree` or open a scene, and try again. |
| `This call came together with your first look` | The assistant sent a look and a change in one go. Nothing was changed. It should read the answer to its look and send the change again if it is still right. |
| `... was not opened, and ... is still in front`, or `There is no tool ...` | The assistant wanted another scene and did not get it, or left out a step without noticing. The answer before this one gives the reason. Nothing was changed. It should open the right scene, or look at the one in front and go on there. |
| `... has changed on the disk since Godot read it` | Another program has changed the file of the open scene. If nothing in the scene is unsaved, the assistant can load the new version by opening the scene again. If something is, decide in Godot: Ctrl+S keeps the open version, Scene > Reload Saved Scene takes the one on the disk. |
| `The next step to undo is ... not made through the bridge` | The last step is one of yours, so it was left alone. |
| `Another add-on in this editor has begun an undo step and not finished it` | An add-on has stopped in the middle of its work. Until this is over, Godot notes no steps, also none of yours, and does not say so. If the message stays, save the scene and choose Project > Reload Current Project. |
| `Not saved` | The rest of the line gives the reason, for example a write-protected file. The scene stays open with its changes. |
| `... is reached through the folder link ...` | See the next section. |

`doctor` checks the files, the key and the number of a project, also while Godot is closed, and names the next step:

```text
python addons/ripwake_editor_bridge/companion/editor_bridge.py doctor --project "PATH_TO_PROJECT"
```

## Limits

- **Godot 4.8 only.** The plugin depends on how this version saves. In a version in which it cannot tell whether Godot is saving, it switches itself off and says so.
- **Folder links are not followed.** The project folder itself may be reached through a link, but a scene, model or picture that lies behind a link inside the project is not opened, placed, read or saved, because links can lead out of the project.
- **An editor without a window** (started with `--headless`) has no picture to give, and Godot does not load a changed script again there. Start it again after you have changed one. Everything else works.
- **Scenes in text form** (`.tscn`) can be read without the editor. All other commands need the open editor.
- **Scenes built on other scenes.** When you or the assistant save a scene, Godot brings its copies in the other open tabs up to date. It leaves out one case: a scene that inherits from a scene that itself inherits from the changed one. Close such a tab and open it again before you go on. Otherwise its next save writes the old values into its file. Godot 4.8 does this without the bridge too.
- **Scene files changed by another program.** Copies of such a scene that are already placed in an open scene keep the old look until you close that scene and open it again.
- **File windows of your system.** If you have switched on Use Native File Dialogs in the Editor Settings, the bridge cannot see that such a window is open, and does not wait for it.
- **Exported games.** Godot packs the plugin's script into your exported game, where nothing uses it. To leave it out, open Project > Export, choose the tab Resources and write `addons/ripwake_editor_bridge/*` into the field for files that are excluded from the project.

[REFERENCE.md](REFERENCE.md) lists all 18 commands with their values, and the settings.

## Safety and privacy

- The plugin listens on 127.0.0.1, which only programs on your own PC can reach. It opens no connection to the internet, and it sends no usage data.
- Each project has its own key in `.godot/ripwake_editor_bridge.token`. The two parts prove to each other that they know the key, and never send it. Do not share the file, and keep `.godot` out of version control, as Godot recommends anyway.
- The key does not protect you from a harmful program that already runs under your own user name on your PC, because such a program can read your files.
- An assistant can make mistakes. Look at the result before you save, and keep a backup or version control.

## Remove it

1. In Godot, switch the plugin off under Project > Project Settings > Addons > Plugins. Close Godot.
2. In your project, delete the folder `addons/ripwake_editor_bridge`, including the file `editor_bridge.gd.uid` that Godot has added, and the file `.godot/ripwake_editor_bridge.token`. If you had chosen your own number for the port, also open `project.godot` in a text editor and delete the lines that begin with `editor_bridge/`.
3. Remove the entry from your assistant. In Claude Code: `claude mcp remove ripwake-editor-bridge`.

Your scenes stay as they are. Pictures that the assistant took are in the folder `editor_bridge` inside your project's user data folder, which you find in Godot under Project > Open User Data Folder.

## What was tested

- **The plugin** was tested in real Godot 4.8 editor windows on Windows 11 with NVIDIA graphics, with all three renderers of Godot. In these tests, scripts play one or two assistants and a person who work in the same editor at the same moment: they save, change tabs, undo, type and answer questions, and other programs change files meanwhile.
- **The companion's own tests** pass on Windows with Python 3.10, 3.13, 3.14 and 3.15, and on Linux with Python 3.12.
- **Claude Code 2.1** took the printed settings as they are and connected.

Not tested: the plugin in an editor window on Linux and macOS, AMD and Intel graphics, and a live connection with Codex or any other assistant.

You can run the companion's own tests. They need no Godot and use temporary folders:

```text
python -m unittest discover -s addons/ripwake_editor_bridge/companion -p "test_*.py"
```

If you pass the package on, keep `LICENSE.txt` and `THIRD_PARTY_NOTICES.md` with it.

Also from Ripwake Tools: Reactive World, a library for Godot 4.8 for oil, fire, water and steam that react with each other.

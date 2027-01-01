# Ripwake Editor Bridge

Let an AI assistant, or a line you type in a terminal, work in the scene that is open in your Godot 4.8 editor. It can look at the scene, add and move nodes, change values, save, and take a picture. You see every change at once, and each one is a step in Godot's own undo list, so Ctrl+Z takes it back.

Free, under the [MIT license](LICENSE). You need Godot 4.8 and Python 3.10 or later. An assistant is optional.

![A small island with a lighthouse, open in the Godot editor](addons/ripwake_editor_bridge/docs/lighthouse.png)

*A test script built this scene through the bridge with 119 requests. The sky, the sea and the lamp use three material files that were in the project before.*

## Start

1. Copy the folder `addons/ripwake_editor_bridge` into your project, or install it from the Godot Asset Store.
2. In Godot, open Project > Project Settings > Addons > Plugins and switch on **Ripwake Editor Bridge**. Until the next step is done it warns that its key is missing.
3. Open a terminal in the folder that holds `project.godot` and run:

   ```text
   python addons/ripwake_editor_bridge/companion/editor_bridge.py install --project .
   ```

   This makes a key for the project and prints the settings for Claude Code, Codex and other assistants that can start MCP servers. On Linux and macOS the program may be called `python3`.
4. Open a saved 3D scene and place a first box. Ctrl+Z in Godot takes it away again.

   ```text
   python addons/ripwake_editor_bridge/companion/editor_bridge.py ping --project .
   python addons/ripwake_editor_bridge/companion/editor_bridge.py call editor_add_node --project . type=MeshInstance3D name=Box primitive=box
   ```

If you share your project with others, you can keep the companion out of it. The [manual](addons/ripwake_editor_bridge/README.md) shows how to install from a folder outside the project.

## More

- [Manual](addons/ripwake_editor_bridge/README.md): connecting an assistant, messages and what to do, limits, safety, removal
- [Reference](addons/ripwake_editor_bridge/REFERENCE.md): all 18 commands
- [Trailer](https://www.youtube.com/watch?v=OziWyYTvQII) and [itch.io page](https://saephul.itch.io/ripwake-editor-bridge)

**Tested** with Claude Code 2.1 in Godot 4.8 editor windows on Windows 11 with NVIDIA graphics. **Not tested:** an editor window on Linux or macOS, AMD and Intel graphics, and a live connection with Codex or any other assistant.

**Your data.** The bridge listens only on your own PC and sends no usage data. If you connect an online assistant, what it reads from your scene, including pictures, goes to the company that runs it.

## Tests

The companion's own tests need no Godot:

```text
python -m unittest discover -s addons/ripwake_editor_bridge/companion -p "test_*.py"
```

## Bugs and questions

Open an issue. Please name your Godot version, your assistant and what you asked it to do. Leave out the file `.godot/ripwake_editor_bridge.token` and anything private.

## More from Ripwake Tools

On [itch.io](https://saephul.itch.io):

- [Asset Doctor Pro](https://saephul.itch.io/ripwake-asset-doctor-pro) ($9.99): offline Windows asset browser and 3D model validator with 3D fault highlighting and MCP server
- [Reactive World](https://saephul.itch.io/ripwake-reactive-world) ($6.99): oil, fire, water and steam that react with each other, for Godot 4.8
- [Writer's Desk](https://saephul.itch.io/ripwake-writers-desk) (free, Premium $3.99): AI agents bring you the scenes of your story that need a human touch
- Free: [Player Lab](https://saephul.itch.io/ripwake-player-lab), [Asset Doctor](https://saephul.itch.io/ripwake-asset-doctor), [Workshop Kit](https://saephul.itch.io/ripwake-workshop-kit)

AI coding assistants were used to write, test and document this tool. See [AI_DISCLOSURE.md](addons/ripwake_editor_bridge/AI_DISCLOSURE.md). Ripwake Tools is independent and not affiliated with the Godot Engine project.

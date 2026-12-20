# Updown

**A Wayland terminal that keeps your prompt at the top.** New commands appear just below it. Scroll down to go back in time. Each command's output still reads from top to bottom, so a stack trace starts where you expect it to.

![Updown showing a pinned zsh prompt above four commands, newest first, with the lines of each result in their original order](docs/images/history.png)

Updown is written in Zig for Linux. [Ghostty's VT library](https://lib.ghostty.org/) handles terminal emulation. Updown uses shell markers to group the output, then draws it with Vulkan. The shell and programs still see a conventional terminal grid.

## Try it

You need a Wayland session, a Vulkan 1.4 driver with the KHR maintenance extensions, zsh or fish 4.3+, and Zig **0.17.1**. Install the [Linux build dependencies](docs/building.md#before-you-build) first. This repository uses SHA-256 Git objects; use a current Git client.

```sh
git clone https://github.com/levkoldas/updown-terminal.git
cd updown-terminal
zig build --release=fast
./zig-out/bin/updown
```

Run `seq 1 100` in Updown, then `echo done`. The second command sits above the sequence, but the numbers still count up. Scroll down to read older output. **Shift+Home** brings you back to the top.

- **Ctrl+Shift+F** toggles following live output. Scroll away to read at your own pace.
- **Double-click an output line** to copy the whole result without the command. Drag to select a smaller region and press **Ctrl+Shift+C**.
- **Ctrl+Shift+N** opens a new window with its own shell.

## Full-screen apps get the whole window

When a program enters the alternate screen, Updown hides the prompt and command blocks. Quit the program and your history returns. Here's Neovim editing the included [Night configuration](docs/examples/night.conf).

![Neovim using the full terminal grid in Updown with the dark Night configuration](docs/images/editor.png)

## Make it yours

Try a different font size, start a fish session, or preview the dark theme without changing your normal configuration:

```sh
./zig-out/bin/updown --font-size=16
./zig-out/bin/updown --shell=fish
./zig-out/bin/updown --config-file=docs/examples/night.conf
```

For persistent changes, edit `~/.config/updown/config` (or `$XDG_CONFIG_HOME/updown/config`). Settings reload on save. Start with just the differences you want:

```ini
font-size = 14
show-command-separators = compact
scrollback-limit = 64MiB
```

## Documentation

- [Build, install and develop](docs/building.md) — packages, test commands and a source map
- [Use Updown](docs/usage.md) — controls, shell integration, limitations and troubleshooting
- [Configure Updown](docs/configuration.md) — settings, themes, keybindings and CLI overrides

[MIT license](LICENSE)

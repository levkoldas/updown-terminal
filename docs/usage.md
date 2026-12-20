# Using Updown

[Updown](../README.md) · [Build and install](building.md) · [Configuration](configuration.md)

## Read the screen

The highlighted area at the top is the shell's live prompt, including wrapped and multiline input. Type there as you would in a conventional terminal. Updown uses a real PTY, so editing, completion, shell history and job control still belong to your shell.

Run these as **two separate commands**:

```sh
printf 'first line\nsecond line\n'
printf 'newest command\n'
```

The second command appears above the first. Within the first command, `first line` still precedes `second line`. Compact dividers mark the boundaries without adding blank rows. The timer at the right shows command duration when there is space.

For a live example, run `for i in {1..100}; do echo "line $i"; sleep 0.1; done` in zsh. With following enabled, the newest output stays in view. Scroll away to hold a reading position while more output arrives. The footer reports the follow state. It also indicates when there is more history off screen.

## Controls

| Default input | Effect |
| --- | --- |
| Wheel down / up | Move down toward older blocks / back toward newer ones |
| Shift+Page Down / Page Up | Move a page down / up |
| Shift+Home / End | Jump to the top / bottom of the history view |
| Ctrl+Shift+F | Toggle following live output |
| Drag with the left button | Select text |
| Ctrl+Shift+C | Copy the selection; with no selection, copy the command output containing the first visible output row |
| Double-click an output row | Copy that block's output, without the prompt or command |
| Ctrl+Shift+V | Paste from the Wayland clipboard |
| Ctrl+Shift+N | Open another window with a new shell |
| Ctrl+Shift+, | Reload configuration in all windows |

The navigation shortcuts also accept Ctrl+Shift and the corresponding keypad keys. Change them with [keybind](configuration.md#keybindings). Up and Down without modifiers still go to the shell.

## Shells and full-screen programs

Use `updown --shell=zsh` or `updown --shell=fish` to choose an installed shell. Otherwise Updown uses `$SHELL` when its basename is `zsh` or `fish`, and tries `zsh` for other shells. A fish-only installation with a different login shell needs an explicit `shell = fish`.

Updown uses OSC 133 shell markers to identify prompts, commands, output and exit status. It loads zsh integration via temporary startup wrappers that source your startup files. Fish uses its own prompt markers. You do not need to edit your dotfiles. A shell theme or multiplexer that suppresses or duplicates these markers can affect the block layout. A program that moves the cursor without switching screens still runs on the primary grid; its redraws are not a chronological log.

Open `nvim --clean` or another alternate-screen program. It should occupy the entire grid with no pinned prompt, command chrome or footer. Exit it to return to the previous history. History navigation and follow shortcuts are passed through on the alternate screen or when an application requests mouse tracking. Shift normally lets you select locally while the application tracks the mouse, unless the application explicitly requests Shift events.

## Troubleshooting

- **`WaylandDisplayUnavailable` / `MissingWaylandGlobals`:** start from a Wayland session. The compositor must provide `wl_compositor` v6, xdg-shell and either cursor shapes or shared memory. Seats need v5 or later. There is no X11 backend.
- **`Vulkan14Required` / `NoVulkan14WaylandDevice` / missing extension:** check the installed Vulkan loader **and** driver. Updown requires Wayland presentation, `VK_KHR_surface_maintenance1`, `VK_KHR_swapchain_maintenance1`, buffer device addresses, timeline semaphores, synchronization2, dynamic rendering, push descriptors and maintenance5. A loader reporting 1.4 alone is not sufficient. If transparency fails, restore `background-opacity = 1`.
- **`ShellNotFound`:** confirm the selected shell is executable and on `PATH`, or configure its absolute path. For zsh, make sure the temporary directory is writable.
- **Missing characters:** check `fc-match monospace` and install a fallback font covering the missing script or icons. Updown does not bundle fonts.
- **Invalid configuration:** run `updown --check-config` from another terminal to see the file and line. A failed reload keeps the last valid settings.

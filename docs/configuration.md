# Configuring Updown

[Updown](../README.md) · [Build and install](building.md) · [Using the terminal](usage.md)

No file is required. Updown looks for `$XDG_CONFIG_HOME/updown/config` when `XDG_CONFIG_HOME` is an absolute path, otherwise `$HOME/.config/updown/config`. Create the directory and edit `config` there. To try a dark theme from the checkout without replacing your settings:

```sh
./zig-out/bin/updown --config-file=docs/examples/night.conf
```

Use `--config-file=PATH` to **replace**, not supplement, the normal file. An explicitly selected file must exist. To preview a single change, pass any setting on the command line, for example `updown --font-size=15 --follow-output=false`. Overrides are applied last, in order, on every reload.

## Start small

```ini
# Show a little more history and change the follow shortcut
font-size = 14
scrollback-limit = 64MiB
keybind = ctrl+shift+f=unbind
keybind = alt+f=toggle-follow
```

Save to apply changes to open windows. Updown watches the main file and its includes, including atomic replacements. Ctrl+Shift+, triggers a manual reload. Invalid settings abort startup or leave the previous settings active on reload. A new `shell` applies only to new windows. Lowering `scrollback-limit` can discard old output immediately; increasing it again cannot recover discarded text.

`updown --show-defaults` prints a complete, editable reference, including every built-in shortcut, without loading your files. `updown --help` also explains the CLI. `updown --check-config` parses the normal files and any overrides without opening Wayland or launching a shell. It checks explicit shell executables, not font availability or driver support. It exits with status 2 for an invalid configuration.

## Format and includes

- Use UTF-8, one `key = value` per line. Blank lines and lines starting with `#` are ignored. There are **no inline comments**; `#` is part of a color value.
- Surround a value with double quotes to preserve leading or trailing spaces. Inside quotes, only `\"` and `\\` are escapes. No shell expansion or command substitution takes place.
- Later assignments replace earlier ones. An empty assignment, such as `font-size =`, restores the default. An empty quoted string is not a reset.
- `include` reads a file at that point. Relative paths start in the including file's directory. `~/` starts at `$HOME`. A `?` prefix allows a missing file, not syntax errors. The entire configuration is limited to 1 MiB, 128 files and 32 nested levels. Cycles are rejected.

For example, copy [night.conf](examples/night.conf) next to `config` and use:

```ini
include = night.conf
font-size = 15
include = ?local.conf
```

## Settings

| Key | Default | Values and effect |
| --- | --- | --- |
| `font-family` | `monospace` | Fontconfig family name, not a file path |
| `font-size` | `12` | 6–96 logical pixels, not points |
| `font-ligatures` | `true` | Enable optional ligatures |
| `background` | `#f8fafc` | Canvas color; selects a light or dark ANSI palette |
| `foreground` | `#202937` | Default text color |
| `cursor-color` | `#154ea5` | Cursor before contrast adjustment |
| `selection-background` | `#94bcec` | Selection fill before contrast adjustment |
| `background-opacity` | `1` | 0–1; translucency needs a compatible Vulkan surface |
| `window-padding-x` | `8` | 0–256 logical pixels on each side, excluding the command gutter |
| `window-padding-y` | `6` | 0–256 logical pixels at the top and bottom |
| `scrollback-limit` | `32MiB` | Per-terminal scrollback budget, in bytes or with a size suffix, up to `4GiB`; `0` disables retained scrollback |
| `follow-output` | `true` | Follow the running command's output |
| `show-command-duration` | `true` | Show elapsed time beside the command when space permits |
| `show-command-separators` | `compact` | `compact` draws a thin line, `true` reserves a divider row, `false` hides separators |
| `shell` | unset | `zsh`, `fish` or the absolute path to either; see [shell selection](usage.md#shells-and-full-screen-programs) |
| `keybind` | [Built-in shortcuts](usage.md#controls) | Repeat once per chord |

Colors accept six hexadecimal digits, with or without `#`. Boolean settings accept `true` or `false`.

## Keybindings

Use `keybind = chord=action`. Join `ctrl`, `shift`, `alt` and `super` modifiers with `+` and finish with an XKB key name such as `comma`, `Page_Down` or `F8`. Key names are case-insensitive. A new assignment replaces only that chord. `unbind` removes a chord; `keybind =` discards all customizations and restores the built-ins.

Actions: `copy`, `paste`, `new-window`, `toggle-follow`, `page-up`, `page-down`, `home`, `end`, `reload-config`, `unbind`.

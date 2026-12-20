# Build and develop Updown

[Updown](../README.md) · [Using the terminal](usage.md) · [Configuration](configuration.md)

## Before you build

Target a recent 64-bit Linux system with glibc. Use a native build: the generated bindings describe the headers and libraries on the build machine. For development, use Linux 6.6 or later with PTYs, `/proc`, and `devpts` available. The shell tests exercise `fchmodat2` with `AT_EMPTY_PATH` as well as process and file descriptor isolation.

- **Git with SHA-256 repository support**, CA certificates, and **[Zig 0.17.1](https://ziglang.org/download/)**. Check `zig version` before building. Zig master and older releases have different build APIs.
- **Wayland client and cursor development files**, including [Wayland 1.26](https://wayland.freedesktop.org/releases.html) or newer for `wl_pointer.warp`, `wayland-scanner`, and [wayland-protocols 1.43](https://gitlab.freedesktop.org/wayland/wayland-protocols/-/blob/1.43/stable/xdg-shell/xdg-shell.xml) or newer for xdg-shell v7. These are build requirements; the compositor negotiates its own protocol versions at runtime.
- **Native dependencies:** `pkg-config`, Linux and libc headers, libxkbcommon, Fontconfig, FreeType, HarfBuzz with FreeType support, the Vulkan loader development files, and Shaderc's `glslc` with `--target-env=vulkan1.4` support.
- **Interactive use:** a Wayland session, a compatible Vulkan 1.4 driver, a monospace font and **either** zsh with `zsh/system` **or** fish 4.3+. Updown does not need the Ghostty application or an external shell plugin.
- **Tests:** install **both** shells, `sh`, `tty`, XKB keyboard layout data and at least one Unicode text font with printable ASCII. The tests run without a compositor or GPU. Use a normal unprivileged account.

### Arch Linux

```sh
sudo pacman -Syu --needed git zig pkgconf linux-api-headers wayland wayland-protocols \
  libxkbcommon xkeyboard-config fontconfig freetype2 harfbuzz ttf-dejavu \
  shaderc vulkan-icd-loader zsh fish
```

### Debian with current development packages

```sh
sudo apt install git ca-certificates pkg-config libc6-dev linux-libc-dev \
  libwayland-dev libwayland-bin wayland-protocols libxkbcommon-dev xkb-data \
  libfontconfig-dev libfreetype-dev libharfbuzz-dev fonts-dejavu-core \
  glslc libvulkan-dev zsh fish
```

Install Zig separately if the distribution does not package the required release. Check versions, not just package names: older stable distributions may lack the required Wayland headers or shader compiler. Install the Vulkan driver for your GPU separately from the loader.

```sh
zig version
pkg-config --print-errors --exists 'wayland-client >= 1.26' 'wayland-protocols >= 1.43' \
  wayland-cursor xkbcommon fontconfig freetype2 harfbuzz vulkan
```

## Build, run and install

```sh
git clone https://github.com/levkoldas/updown-terminal.git
cd updown-terminal
zig build
zig build run -- --font-size=16
```

The first build downloads the pinned libghostty-vt, vulkan-zig and Vulkan registry sources and their required dependencies. Zig checks the package hashes in [build.zig.zon](../build.zig.zon). Wayland bindings and SPIR-V shaders are generated during the build, not checked in. To fetch the dependency tree in advance, run `zig build --fetch`.

`zig build` installs a debug build to `zig-out/bin/updown`. For an optimized build with runtime safety checks use `zig build --release=safe`. For maximum throughput use `zig build --release=fast`; this disables runtime safety checks. To install the optimized executable for your own account:

```sh
zig build --release=fast --prefix "$HOME/.local"
"$HOME/.local/bin/updown" --help
```

The executable embeds its shaders and shell integration. Keep the shared libraries installed. To uninstall that local copy, remove only `$HOME/.local/bin/updown`.

## Work on the code

```sh
zig fmt --check build.zig build.zig.zon src
zig build test --summary line
zig build install test --summary line
```

For a focused iteration, use `zig build test-terminal`, `test-pty`, `test-font` or `test-wayland` as the build step. `zig build bindings` exports the generated `c.zig` and `vk.zig` to `zig-out/` for inspection. Change the inputs, not generated files.

| If you are changing… | Start here |
| --- | --- |
| Shell launch, environment or command markers | [pty.zig](../src/pty.zig), [zshenv](../src/zshenv), [zshrc](../src/zshrc) |
| Streaming, PTY backpressure or window lifetime | [session.zig](../src/session.zig), [main.zig](../src/main.zig) |
| Command order, scrollback or text selection | [terminal.zig](../src/terminal.zig), [selection.zig](../src/selection.zig) |
| Font matching, shaping, rasterization or drawing | [font.zig](../src/font.zig), [atlas.zig](../src/atlas.zig), [render.zig](../src/render.zig), [gpu.zig](../src/gpu.zig) |
| Keyboard, pointer, IME or clipboard | [wayland.zig](../src/wayland.zig), [input.zig](../src/input.zig), [bindings.zig](../src/bindings.zig) |
| Settings and live reload | [config.zig](../src/config.zig), [config_watch.zig](../src/config_watch.zig) |

Keep the VT grid in terminal order. Change the presentation of command blocks in the projection, not the byte stream. For a visual change, also run the [history and alternate-screen checks](usage.md) on a real Wayland session. When sharing a report, include relevant versions and a minimal command, not your environment dump, unedited scrollback or private config.

## Clean the checkout

Run from the repository root. `rm -rf -- .zig-cache zig-out` removes local build intermediates and installed build output. Removing `zig-pkg` as well forces a fresh dependency download. None of these commands needs to touch Zig's shared cache, your Updown config or an installation outside the checkout.

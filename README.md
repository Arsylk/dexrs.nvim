# dexrs.nvim

Pure-Lua, zero-build Neovim frontend for [`dexrs lsp`](https://github.com/Arsylk/dexrs) (v0.9.0+).

Open `.apk` and `.dex` files or unpacked APK directories directly in Neovim with zero batch export: `dexrs lsp` indexes symbols, strings, constants, xrefs, `AndroidManifest.xml`, and `resources.arsc` in milliseconds, decompiles classes on demand to Kotlin or Java, evaluates methods in the `dexrs-vm` sandbox (`dexrs/eval`) with composable presets, wildcard mocks, VFS seeding, and unified `tmpfs` VFS + `runidbg` ARM64 co-emulation, and runs single-file unified JS session scripts (`:Dexrs script`).

## Requirements

- Neovim `0.11+` (`vim.lsp.config` / `vim.lsp.enable`)
- `dexrs` `v0.9.0+` on `$PATH` (or configured via `opts.dexrs`; older `v0.6.0+` servers work for `:Dexrs eval` and `v0.2.0+` for navigation)
- Optional: [`snacks.nvim`](https://github.com/folke/snacks.nvim) for live streaming pickers (falls back cleanly to `vim.ui.select`)
- Optional: JDK 17+ (`JAVA_HOME`) for stateful JVM helper calls and `runidbg-cli` (`RUNIDBG_CLI`) for native ARM64 JNI co-emulation (shared `tmpfs` VFS) in `:Dexrs eval` / `:Dexrs script`

## Installation (`lazy.nvim`)

```lua
{
  "arsylk/dexrs.nvim",
  ft = { "java", "kotlin", "smali" },
  cmd = "Dexrs",
  opts = {
    dexrs = "dexrs",
    lsp = {
      enabled = true,
      socket = "auto", -- attaches to `$XDG_RUNTIME_DIR/dexrs/lsp.sock` if `dexrs serve` is running
      target = "kotlin",
      dexrs_reload = true,
      inlay_hints = true,
      code_lens = true,
      diagnostics = true,
    },
    prefix = "<leader>x",
    picker = "snacks",
  },
}
```

## Commands (`:Dexrs <subcommand>`)

| Command | Action |
|---|---|
| `:Dexrs open [path] [kotlin\|java]` | Open an `.apk`, `.xapk`/`.apks`/`.apkm` split bundle, `.dex`, or unpacked APK dir live in `dexrs lsp` |
| `:Dexrs xapk [path] [kotlin\|java]` | Inspect an `.xapk`/`.apks`/`.apkm` bundle and pick any split APK (or open all non-config splits side-by-side) |
| `:Dexrs projects` | Manage open projects (`<prefix>w`): `<CR>` switch active default, `<C-x>`/`d` close, `<C-r>` reload, `<C-o>` open new |
| `:Dexrs use [id\|name]` | Switch the active default project by `projectId` prefix or name (or pick interactively) |
| `:Dexrs close [id\|name\|all]` | Close an open project (active if single, picker if multiple, by id/name, or `all`) |
| `:Dexrs packages [prefix]` | Browse package tree & live include/exclude filters |
| `:Dexrs presets` | Toggle built-in package filter presets (`android_libs`, `google_gms`, `app_only`, …) |
| `:Dexrs exclude [pkg]` | Exclude a package prefix from search results |
| `:Dexrs classes / methods / fields [q]` | Search symbols via `workspace/symbol` |
| `:Dexrs strings [query]` | Search DEX & decrypted strings (`re:` / `glob:` / `exact:` prefixes supported) |
| `:Dexrs constants [query]` | Search integer/hex/range/float/byte-array constants |
| `:Dexrs calls [class] [method]` | Find call sites to defined or Android/JDK framework APIs |
| `:Dexrs path [from] [to]` | Find shortest call paths between methods/classes |
| `:Dexrs resources [query]` | Search `resources.arsc` entries (`@type/name`, hex ID, decoded value) |
| `:Dexrs manifest` | View decoded binary `AndroidManifest.xml` (launchers, deep links, exported components, permissions) |
| `:Dexrs smali` | Toggle source ↔ Smali at the exact instruction offset |
| `:Dexrs ir` | View lifted SSA IR for the method at cursor |
| `:Dexrs eval [flags] [method] [json]` | Evaluate method at cursor (or explicit descriptor) in the `dexrs-vm` sandbox (`<prefix>e`); supports `--trace`, `--program-only`, `--runidbg` (unified `tmpfs` VFS), `--device=<preset>`, `--preset=<clean-device\|root-clean\|telemetry-noop\|net-offline\|all-permissions\|dexguard>`, `--pkg=<name>`, `--mock=<member=val\|pkg.**=noop>`, `--vfs=<path=@file\|missing\|text>`, `--fuel=<N>`, `--no-jdk-helper`. In the eval scratch view, press `d` to decode & dump captured artifacts (offering `:Dexrs open` for `dynamic_dex`) and `q` to close |
| `:Dexrs unpack [out_dir] [flags]` | Run `dexrs unpack` on the active APK (`<prefix>u`) with `--runidbg` (unified `tmpfs` VFS), `--script=<hooks.js>` (auto-unpacks after hook setup or runs explicit `dex.unpack()`), `--preset=<name>`, `--run-on-create`, `--app-class=<cls>`, `--pkg=<name>`, `--mock=...`, `--vfs=...`. In the `dexrs://unpack/...` scratch split, press `o`/`<CR>` to open a recovered stage-2 `.dex` directly in `dexrs lsp`, `d` to dump artifacts, and `q` to close |
| `:Dexrs script [file.js] [flags]` | Run a unified single-file JS session script (`dexrs eval <apk> --script <file.js>`) driving shared `tmpfs` VFS + Java (`dexrs-vm`, including live `dex.reloadStage2()`) + ARM64 native (`runidbg`) together (`<prefix>J`); displays `script_stdout` + dumpable `captured_artifacts` (`d`) |
| `:Dexrs vm-classes [filter]` | Inspect all built-in classes/methods registered in `dexrs-vm`'s `ClassRegistry` (`dexrs vm classes [--filter <pat>] [--json]`) |
| `:Dexrs view [java\|kotlin\|raw\|rename-short\|compose-plain]` | Preview current class with overrides in a scratch split |
| `:Dexrs comment [text]` | Set or clear a persisted analyst comment (saved to `.dexrs-project.json`) |
| `:Dexrs import-mappings [file]` | Import ProGuard / R8 / Tiny v2 / JOBF mappings |
| `:Dexrs export-mappings [fmt] [file]` | Export analyst renames (`proguard` / `tiny2` / `jobf`) |
| `:Dexrs fallbacks [cached\|all]` | Browse fallback/hollowed methods |
| `:Dexrs reload` | Reload project and resync `.dexrs-project.json` |
| `:Dexrs status` | Show project class/method counts, edits revision, and cached units |

Standard LSP features (`gd`, `gr`, `gi`, `K`, rename, hover with `resources.arsc` resolution, inlay hints, call/type hierarchy, semantic tokens, live `dexrs/buffersReloaded` sync with `dexrs mcp`) work natively through Neovim's built-in LSP client.

## Multi-Project & Unpack Workflow

Open multiple APKs/DEXs (for example a stage-1 dropper APK alongside its recovered stage-2 DEX, or `v1.apk` and `v2.apk`) in a single `dexrs lsp` session with zero cross-contamination:

```vim
:Dexrs open /path/to/stage1.apk
:Dexrs unpack /tmp/out --preset=dexguard --runidbg --script=./hooks.js   " press `o` to open stage-2 DEX
:Dexrs eval --preset=dexguard --runidbg --trace --program-only           " press `d` to dump & open stage-2 DEX
:Dexrs script ./solve.js                                                 " unified VFS + Java + ARM64 JS session
:Dexrs vm-classes ConcurrentHashMap                                      " inspect ClassRegistry builtins
:Dexrs projects                                                          " `<CR>` switch default, `<C-x>`/`d` close, `<C-r>` reload, `<C-o>` open
:Dexrs use stage1                                                        " switch active default by projectId prefix or name
:Dexrs close all                                                         " close every open project cleanly
```

All project-scoped pickers (`:Dexrs packages`, `strings`, `constants`, `resources`, `files`, `grep`, `manifest`, `status`) automatically route to the active default project (shown in `require("dexrs").statusline()`), while cursor-scoped actions (`gd`, `K`, `:Dexrs smali`, `:Dexrs ir`, `:Dexrs eval`) always follow the current buffer.

## Tests

```bash
DEXRS_TEST_APK=/path/to/app.apk nvim --headless -u tests/minimal_init.lua -c 'lua require("dexrs.tests").run()' -c 'qa!'
```

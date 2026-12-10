# dexrs.nvim

Pure-Lua, zero-build Neovim frontend for [`dexrs lsp`](https://github.com/arsylk/dex-rs) (v0.2.0+).

Open `.apk` and `.dex` files or unpacked APK directories directly in Neovim with zero batch export: `dexrs lsp` indexes symbols, strings, constants, xrefs, `AndroidManifest.xml`, and `resources.arsc` in milliseconds and decompiles classes on demand to Kotlin or Java.

## Requirements

- Neovim `0.11+` (`vim.lsp.config` / `vim.lsp.enable`)
- `dexrs` `v0.2.0+` on `$PATH` (or configured via `opts.dexrs`)
- Optional: [`snacks.nvim`](https://github.com/folke/snacks.nvim) for live streaming pickers (falls back cleanly to `vim.ui.select`)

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
| `:Dexrs open [path] [kotlin\|java]` | Open an `.apk`, `.dex`, or unpacked APK dir live in `dexrs lsp` |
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
| `:Dexrs view [java\|kotlin\|raw\|rename-short\|compose-plain]` | Preview current class with overrides in a scratch split |
| `:Dexrs comment [text]` | Set or clear a persisted analyst comment (saved to `.dexrs-project.json`) |
| `:Dexrs import-mappings [file]` | Import ProGuard / R8 / Tiny v2 / JOBF mappings |
| `:Dexrs export-mappings [fmt] [file]` | Export analyst renames (`proguard` / `tiny2` / `jobf`) |
| `:Dexrs fallbacks [cached\|all]` | Browse fallback/hollowed methods |
| `:Dexrs reload` | Reload project and resync `.dexrs-project.json` |
| `:Dexrs status` | Show project class/method counts, edits revision, and cached units |

Standard LSP features (`gd`, `gr`, `gi`, `K`, rename, hover with `resources.arsc` resolution, inlay hints, call/type hierarchy, semantic tokens, live `dexrs/buffersReloaded` sync with `dexrs mcp`) work natively through Neovim's built-in LSP client.

## Tests

```bash
DEXRS_TEST_APK=/path/to/app.apk nvim --headless -u tests/minimal_init.lua -c 'lua require("dexrs.tests").run()' -c 'qa!'
```

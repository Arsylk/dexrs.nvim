# dexrs.nvim

Full-featured Neovim 0.13 integration and native LSP server (`dexrs-nav lsp`) for `dexrs export` source trees and unpacked APK directories. Jump across DEX files, inspect callers, call/type hierarchies, inlay hints, code lenses, fallback diagnostics, switch between generated Java/Kotlin and smali, and monitor exports on a live decompilation dashboard.

## Install

Requires Neovim 0.13, Go 1.27 to build the standard-library-only helper, and `dexrs` for export and smali. The plugin builds `bin/dexrs-nav` on its first use if it is missing. Snacks and Trouble are optional; use your existing installs.

```lua
{ dir = "/opt/github/dexrs.nvim", main = "dexrs", opts = {} },
```

To build or update the helper yourself, run this from the plugin directory:

```sh
cd indexer
go build -o ../bin/dexrs-nav ./cmd/dexrs-nav
```

## Open an export

Open any `.java` or `.kt` file with a `.map` beside it. The plugin walks up to the `report.json` dex-rs wrote and makes the buffer read-only.

- **Exports with `nav.jsonl` (`dexrs export --nav`, enabled by default in `:Dexrs export`):** exact identifier-range definitions and references (zero `[approx]` hits), full DEX descriptors in pickers, exact per-method tiers, rename provenance (`renamed from`), and string-decrypt fold details in hover work immediately—even without `:Dexrs input`. Associate the original APK or DEX with `:Dexrs input /path/to/app.apk` if you also want smali views (`dexrs disasm --offsets`), `implementations`, or `references-supers`.
- **Legacy exports without `nav.jsonl`:** run `:Dexrs input /path/to/app.apk` once (using the exact original APK or DEX) to index bytecode instructions and references via the legacy DEX fallback.

You can also `:cd` to the export to use the pickers without opening a source file first.

| `:Dexrs` subcommand | Default keys | Action |
|---|---|---|
| `definition` | `<leader>dd`, `gd` | Jump to the declaration. `CTRL-T` (tag stack) or `CTRL-O` goes back. |
| `references [picker\|quickfix\|trouble]` | `<leader>dr`, `gr` | Find static references. Defaults to Snacks, or quickfix without Snacks. |
| `references-supers [picker\|quickfix\|trouble]` | `<leader>dR` | Include calls through overridden declarations that may dispatch here. |
| `implementations [picker\|quickfix\|trouble]` | `<leader>dI` | Find overriding methods or subtypes. |
| `info` | `<leader>di`, `K` | Show descriptor, exact tier, rename provenance, string-decrypt fold records, and deobfuscation notes. |
| `smali` | `<leader>ds` | Toggle between source provenance and `dexrs disasm --offsets` smali. |
| `classes [filter]` | `<leader>dc` | Browse printed classes. |
| `methods [filter]` | `<leader>dm` | Browse printed methods. |
| `fields [filter]` | `<leader>df` | Browse printed fields. |
| `fallbacks [picker\|quickfix\|trouble]` | `<leader>dF` | Browse tier 3/4 fallback methods. |
| `dashboard` | `<leader>do` | Open the live decompilation & export dashboard. |
| `open [path]` | | Smart-open a `.apk`, `.dex`, unpacked APK directory (`classes*.dex` / `base.apk`), or existing dex-rs export. |
| `where` | `<leader>dw` | Show the unit and enclosing member. |
| `export [input [dir]] [--target java\|kotlin] [--nav\|--no-nav] [--plugins ID,...] [-P KEY=VALUE] ...` | `<leader>de` | Export an APK, DEX, or unpacked APK directory with `--nav` and `--progress=json` by default. |
| `input [path]` | | Associate the original APK, DEX, or unpacked directory. |
| `reindex` | `<leader>dx` | Force a rebuild. |
| `status` | | Show the export root, index counts, LSP state, and input. |
| *(no subcommand)* | | Open command help. |

Maps are buffer-local. Subcommands, file arguments and reference views complete with `<Tab>`. Escape spaces in Ex paths as `\ `. If an LSP server attaches later, the plugin restores `gd`, `gr`, and `K` only in export buffers; ordinary Java buffers keep their LSP mappings. For a statusline plugin, use `require("dexrs").statusline` as a component. It reads the cached outline without making a request on each redraw.

Snacks streams the cached class/member lists. With `vim.ui.select`, the plugin asks for a narrower substring above `select_limit` (default 1000). The optional command filter matches the printed name or descriptor before either picker opens.

### Open a .dex or .apk directly

`nvim app.apk`, `:e classes.dex`, or opening one from a file picker asks whether to decompile it. Choosing **Decompile with dex-rs** exports it into `app.apk.dexrs/` beside the file, indexes it, and opens the class picker. The buffer shows the export's path and state. Opening the file again reuses that export while it is newer than the file. If the file has changed since, you choose between re-exporting (the old export is deleted, only if dex-rs wrote it) and opening the old one. **Open normally** leaves the file to Neovim: the zip listing for an APK if the zip plugin is enabled, else the bytes. `open_binary = "export"` skips the question, and `"off"` disables the handler. `open_suffix` changes `.dexrs`. With lazy-loading, register the handler in the spec's `init` (see below), because the plugin is not loaded yet when the file opens.

### Export with plugins

```vim
:Dexrs export /path/to/app.apk /path/to/new-dir --plugins string-decrypt,smart-naming -P string-decrypt.min-sdk=21
```

By default every export enables every plugin the CLI was built with (`export.plugins = "all"`, read from `dexrs plugins`). When string-decrypt is on and no `string-decrypt.min-sdk` option is set, an APK's `minSdkVersion` comes from `aapt2 dump badging` (`export.min_sdk = "auto"`); a DEX has no manifest, so it uses `export.min_sdk_fallback`, or the plugin's own default when that is nil. `--plugins` and `-P` on the command line override these.

Use a new or empty output directory. The command allows only one export at a time per Neovim instance, passes `--nav` (`export.nav = true`), `--progress=json` (`export.progress_json = true`), `--target` when `export.target` is set, and `--threads` when `export.threads` is set, and opens the class picker when indexing finishes. Export progress streams real `plan`/`export` `done/total` counts and percentages from `dexrs export --progress=json`. Indexing reports `nav` and `maps` counts.

Example options for the lazy spec's `opts` or `require("dexrs").setup(...)`:

```lua
{
  dexrs = "/opt/github/dex-rs/target-user/release/dexrs", -- default
  -- nav = "/path/to/dexrs-nav", -- use a prebuilt helper
  prefix = "<leader>d",
  lsp_keys = false, -- leave gd/gr/K alone
  references_ui = "trouble", -- picker, quickfix, or trouble
  -- picker = "select", -- force vim.ui.select for declaration pickers
  open_binary = "ask", -- opening a .dex/.apk: "ask", "export" or "off"
  export = {
    target = nil, -- nil / "java" (default), or "kotlin"
    nav = true, -- pass --nav to write nav.jsonl
    progress_json = true, -- pass --progress=json for real progress bars
    plugins = "all", -- or a list such as { "string-decrypt" }; {} for none
    options = { ["string-decrypt.comments"] = false },
    min_sdk = "auto", -- APK minSdkVersion via aapt2; a number; or false
    open = "classes", -- alternatives: dir, none
  },
}
```

For a lazy-loaded spec, add the open handler in `init`:

```lua
init = function()
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = vim.api.nvim_create_augroup("dexrs_open", { clear = true }),
    pattern = { "*.dex", "*.apk" },
    callback = function(ev) require("dexrs.open").handle(ev) end,
  })
end,
```

See `:help dexrs` for all options.

## Exactness and limits

- **`nav.jsonl` v1 (primary path, `dexrs export --nav`):** when `nav.jsonl` is present beside `report.json`, definitions, references, descriptors, method tiers, rename provenance, and string-decrypt fold records come directly from dex-rs's versioned navigation export—no DEX ID mirroring and zero `[approx]` hits. Every reference span is the exact UTF-16 identifier range printed in `.java` or `.kt` (including calls, field reads/writes, `new`, casts, `instanceof`/`is`, class literals, catch types, type uses, imports, generic type arguments, and declarations). References to framework/library symbols are indexed too.
- **Smali (`dexrs disasm --offsets`):** Java/Kotlin ↔ smali jumps match exact DEX code-unit offsets from `# @0x<hex>` tags directly without relying on instruction-count ordinals (falling back to ordinal matching only for older cached/pre-N1 smali files).
- **Legacy exports (no `nav.jsonl`):** falls back seamlessly to `.map` + DEX instruction decoding via `:Dexrs input` (with `[approx]` markers where provenance was folded/hidden). Name-based fallback runs only when neither `nav.jsonl` nor `.map` identifies the cursor, and is always labelled heuristic.
- **Kotlin `.kt` exports:** `.kt` and `.kt.map` plus `nav.jsonl` (`--target kotlin --nav`) are supported and tested end to end. Generated sources and their maps must stay paired; editing them invalidates positions.

## Cache and tests

`<export>/.dexrs-nvim/` holds the input path, index metadata and Go index, streamed picker lists, and the smali of classes you opened (`smali/<key>/`, keyed by what the index was built from, so it is reused across sessions and replaced when the report or input changes). The helper checks the report's size, mtime and SHA-256 and the input's path, size and mtime. The plugin restarts the helper when it sees a report or input change. Use `:Dexrs reindex` if you replace maps or sources without updating the report. You can remove the cache while no session is using it, then reattach the input. Use files and caches you trust.

On hink (2,651 source units), the forced rebuild took about **0.32 s** and produced **10.60 MB** of cache, including a **5.54 MB** binary index. All 291,459 mapped expression code units matched instruction starts. This is a hink measurement, not a benchmark on the 112k-class export.

From the plugin directory:

```sh
(cd indexer && go test ./...)
nvim --headless -u tests/minimal_init.lua -c 'lua require("dexrs.tests").run()'
```

Set `DEXRS` for a different CLI. `DEXRS_TEST_SNACKS=1` exercises the installed Snacks launch and selection instead of the select fallback. `DEXRS_TEST_EXPORT=1` also exports the small DEX fixture under `.scratch/` and removes that output when done. No Neovim user config is loaded by these tests.

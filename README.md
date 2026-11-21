# dexrs.nvim

Navigate the output of `dexrs export` without a Java project or language server. Jump across DEX files, find callers and field accesses, browse declarations, and switch between generated source and smali.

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

Open any `.java` file with a `.java.map` beside it. The plugin walks up to the `report.json` dex-rs wrote and makes the buffer read-only. For an export made outside Neovim, run `:Dexrs input /path/to/app.apk` once. Use the **original** APK or DEX, not a different build of the same app. Without it, the plugin can list and jump to printed declarations, but it cannot read instruction operands, find bytecode references, or show smali. You can also `:cd` to the export to use the pickers without opening a source file first.

| `:Dexrs` subcommand | Default keys | Action |
|---|---|---|
| `definition` | `<leader>dd`, `gd` | Jump to the declaration. `CTRL-T` (tag stack) or `CTRL-O` goes back. |
| `references [picker\|quickfix\|trouble]` | `<leader>dr`, `gr` | Find static references. Defaults to Snacks, or quickfix without Snacks. |
| `references-supers [picker\|quickfix\|trouble]` | `<leader>dR` | Include calls through overridden declarations that may dispatch here. |
| `implementations [picker\|quickfix\|trouble]` | `<leader>dI` | Find overriding methods or subtypes. |
| `info` | `<leader>di`, `K` | Show descriptor, fallback tier and reasons when reported, and available deobfuscation notes. |
| `smali` | `<leader>ds` | Toggle between source provenance and the corresponding smali. |
| `classes [filter]` | `<leader>dc` | Browse printed classes. |
| `methods [filter]` | `<leader>dm` | Browse printed methods. |
| `fields [filter]` | `<leader>df` | Browse printed fields. |
| `where` | `<leader>dw` | Show the unit and enclosing member. |
| `export [input [dir]] [--plugins ID,...] [-P KEY=VALUE]` | `<leader>de` | Export an APK or DEX. Prompts for missing paths; options on the command line require both paths. |
| `input [path]` | | Associate the original APK or DEX. |
| `reindex` | `<leader>dx` | Force a rebuild. |
| `status` | | Show the export root, index counts and input. |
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

Use a new or empty output directory. The command allows only one export at a time per Neovim instance, passes `--threads` when `export.threads` is set, and opens the class picker when indexing finishes. Export progress shows elapsed time because this `dexrs export` does not emit intermediate counts. Indexing reports map counts.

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

- Declaration IDs and expression provenance come from the maps, not grep. The Go helper mirrors dex-rs's DEX loading and ID interning order. It converts half-open UTF-16 map offsets to Neovim byte columns. At an expression it decodes the DEX operand at `(MethodId, CodeUnit)` and resolves the static declaration in the loaded class hierarchy. It does not predict runtime dispatch. Printed names help distinguish a class qualifier from a member and identify some signature types. Name-based search runs only when the map data does not identify the name: no span covers the cursor, the expression's instruction references nothing (a local's type, for example), or the name is not one of the declaration's descriptor types. It is always labelled heuristic, says why, and prefers the file's imports, then members of the enclosing classes, then the same package.
- A reference with matching provenance points to the mapped expression range, not necessarily the identifier token. Some bytecode sites have no expression range because the printer folds, hides or falls back on a method. Those may point to a nearby expression, the constructor call, or the declaration instead, marked `[approx]`. Signature hits point to the declaration. Reflection, inlined constants, framework sources and some type uses such as imports and generic arguments are not fully indexed. Ambiguous interface lookup and hidden or synthesized member attribution are not equivalent to exact source identifier resolution.
- Smali maps decoded instruction ordinals to lines in the text from `dexrs disasm --class`. The plugin checks instruction counts and reports mismatches or missing source spans. The return jump may land at a nearby expression or a declaration. The report gives exact per-method fallback tiers when it lists them; it does not distinguish tier 1 from tier 2 for every method.
- `.kt` and `.kt.map` use the same indexing path. End-to-end navigation against the upcoming Kotlin exporter has not been tested. Generated sources and their maps must stay paired; a normal edit invalidates their positions.

The most useful dex-rs addition would be a versioned export xref file with the input digest, a member ID-to-descriptor table, and resolved targets plus exact printed identifier ranges. That would remove the need to mirror dex-rs internals, and let dex-rs associate folded or hidden references at print time. A machine-readable disassembly address map and per-method tier would also remove current approximations.

## Cache and tests

`<export>/.dexrs-nvim/` holds the input path, index metadata and Go index, streamed picker lists, and the smali of classes you opened (`smali/<key>/`, keyed by what the index was built from, so it is reused across sessions and replaced when the report or input changes). The helper checks the report's size, mtime and SHA-256 and the input's path, size and mtime. The plugin restarts the helper when it sees a report or input change. Use `:Dexrs reindex` if you replace maps or sources without updating the report. You can remove the cache while no session is using it, then reattach the input. Use files and caches you trust.

On hink (2,651 source units), the forced rebuild took about **0.32 s** and produced **10.60 MB** of cache, including a **5.54 MB** binary index. All 291,459 mapped expression code units matched instruction starts. This is a hink measurement, not a benchmark on the 112k-class export.

From the plugin directory:

```sh
(cd indexer && go test ./...)
nvim --headless -u tests/minimal_init.lua -c 'lua require("dexrs.tests").run()'
```

Set `DEXRS` for a different CLI. `DEXRS_TEST_SNACKS=1` exercises the installed Snacks launch and selection instead of the select fallback. `DEXRS_TEST_EXPORT=1` also exports the small DEX fixture under `.scratch/` and removes that output when done. No Neovim user config is loaded by these tests.

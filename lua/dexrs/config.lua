---@class dexrs.Config
local M = {}

---@class dexrs.Options
M.defaults = {
  -- The dex-rs CLI (v0.2.0+ with built-in `dexrs lsp` / `dexrs mcp` / `dexrs serve`).
  dexrs = vim.uv.fs_stat("/opt/github/.bin/dexrs") and "/opt/github/.bin/dexrs" or "dexrs",
  -- Legacy Go navigator binary (only needed for old unpaired export directories without an APK/DEX).
  nav = nil,
  -- Make decompiled source buffers read-only (nomodifiable).
  readonly = true,
  -- Native LSP server (`dexrs lsp`) configuration.
  lsp = {
    enabled = true,
    -- "auto" connects to `$XDG_RUNTIME_DIR/dexrs/lsp.sock` if `dexrs serve` is running,
    -- otherwise spawns standalone `dexrs lsp`. Set to a socket path or false to override.
    socket = "auto",
    -- Default language target when opening APKs/DEXs live in `dexrs lsp` ("kotlin" or "java").
    target = "kotlin",
    -- Enable `dexrsReload = true` for atomic disk reload + `dexrs/buffersReloaded` notifications.
    dexrs_reload = true,
    inlay_hints = true,
    code_lens = true,
    diagnostics = true,
  },
  -- Keymaps under this prefix in decompiled buffers (false to disable all of them).
  prefix = "<leader>d",
  keys = {
    definition = "d", -- go to definition
    references = "r", -- find references
    references_supers = "R", -- references including calls through overridden declarations
    implementations = "I", -- overrides / subclasses
    info = "i", -- method info float
    smali = "s", -- toggle source <-> smali
    ir = "v", -- show SSA IR for method at cursor
    view = "V", -- scratch toggle view (java/kotlin/raw/rename-short)
    classes = "c", -- class picker
    methods = "m", -- method picker
    fields = "f", -- field picker
    packages = "p", -- package tree & filter picker
    presets = "P", -- package filter presets picker
    strings = "/", -- string search picker (contains/glob/regex)
    constants = "#", -- numeric/hex constant search picker
    calls = "C", -- find call sites (defined + framework APIs)
    path = "g", -- shortest call path search
    manifest = "M", -- decoded binary AndroidManifest.xml viewer
    comment = ";", -- set/clear persisted analyst comment
    fallbacks = "F", -- fallback methods picker
    dashboard = "o", -- open export dashboard / project status
    where = "w", -- echo the unit and member at the cursor
    export = "e", -- batch export an APK, DEX, or unpacked APK dir
    reindex = "x", -- reload project / rebuild index
  },
  -- Buffer-local LSP-style keys in export buffers (false to leave them to native LSP).
  lsp_keys = { definition = "gd", references = "gr", info = "K" },
  -- Where references go: "picker" (snacks), "quickfix", or "trouble" (the quickfix list in trouble).
  references_ui = "picker",
  -- Picker backend: "snacks" or "select" (vim.ui.select). nil picks snacks when available.
  picker = nil,
  select_limit = 1000, -- ask for a filter before listing more entries in vim.ui.select
  export = {
    threads = 0, -- worker threads; 0 = the dexrs CLI default (one per core)
    -- Output target: nil / "java" (default) or "kotlin".
    target = nil,
    -- Write nav.jsonl beside report.json (`dexrs export --nav`) for exact navigation.
    nav = true,
    -- Stream NDJSON progress (`dexrs export --progress=json`) into Neovim progress UI.
    progress_json = true,
    -- Show the live decompilation dashboard buffer during exports.
    dashboard = true,
    -- "all" = every plugin `dexrs plugins` lists; or a list such as { "string-decrypt" }; {} = none.
    plugins = "all",
    -- -P options, e.g. { ["string-decrypt.comments"] = false }.
    options = {},
    -- string-decrypt.min-sdk when options does not set it: "auto" reads an APK's
    -- minSdkVersion with aapt2 / apktool.yml; a number; or false.
    min_sdk = "auto",
    min_sdk_fallback = nil, -- used for DEX input or when aapt2 cannot tell; nil = the plugin's default
    args = {}, -- extra arguments
    open = "classes", -- after an export: "classes" (picker), "dir" (:edit DIR), "dashboard", or "none"
  },
  -- Opening a .dex or .apk file: "ask" (prompt to decompile it with dex-rs), "export"
  -- (always), or "off" (leave it to Neovim: zip browsing for .apk, binary for .dex).
  open_binary = "ask",
  -- Starting Neovim inside an unpacked APK directory or existing dex-rs export:
  -- "open" (open dashboard), "ask", "notify" (show subtle hint), or "off".
  open_dir = "notify",
  -- The export of an opened file goes beside it: <file><suffix>/ (reused while it is newer
  -- than the file). For unpacked APK dirs, exports go into <dir>/.dexrs/ by default.
  open_suffix = ".dexrs",
  -- Show the index build as a progress message.
  progress = true,
}

---@type dexrs.Options
M.options = vim.deepcopy(M.defaults)

---@param opts? dexrs.Options
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

function M.plugin_root()
  local src = debug.getinfo(1, "S").source:sub(2)
  return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(src)))
end

function M.nav_bin()
  return M.options.nav or vim.fs.joinpath(M.plugin_root(), "bin", "dexrs-nav")
end

return M

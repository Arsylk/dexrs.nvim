---@class dexrs.Config
local M = {}

---@class dexrs.Options
M.defaults = {
  -- The dex-rs CLI (v0.8.1+ with built-in `dexrs lsp` / `dexrs mcp` / `dexrs serve` / `dexrs eval` / `dexrs vm`).
  dexrs = vim.uv.fs_stat("/opt/github/.bin/dexrs") and "/opt/github/.bin/dexrs" or "dexrs",
  -- Optional environment variables merged into the `dexrs lsp` subprocess environment.
  -- By default, `JAVA_HOME` and `RUNIDBG_CLI` are preserved (or auto-detected from standard
  -- local paths when executable on disk) so `dexrs/eval` has JDK helper + runidbg ready.
  env = nil,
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
    -- Eagerly export every class into `~/.cache/dexrs/v1/projects/<id>/src/` in the background
    -- as soon as a project opens, enabling direct filesystem browsing and instant picker previews.
    export_all = false,
  },
  -- Buffer-local keymaps under this prefix in decompiled/smali buffers (false to disable).
  prefix = "<leader>d",
  keys = {
    smali = "s", -- toggle source <-> smali
    ir = "v", -- show SSA IR for method at cursor
    eval = "e", -- evaluate method in sandbox (LSP dexrs/eval)
    unpack = "u", -- unpack APK stage-2 DEX/artifacts (--runidbg / --script)
    script = "J", -- run unified JS session script (VFS + DEX + runidbg)
    view = "V", -- scratch toggle view (java/kotlin/raw/rename-short/compose-plain)
    classes = "c", -- class picker
    methods = "m", -- method picker
    fields = "f", -- field picker
    packages = "p", -- package tree & filter picker
    presets = "P", -- package filter presets picker
    strings = "/", -- string search picker (contains/glob/regex)
    constants = "#", -- numeric/hex/float/byte-array constant search picker
    calls = "C", -- find call sites (defined + framework APIs)
    path = "g", -- shortest call path search
    resources = "R", -- search resources.arsc entries
    manifest = "M", -- decoded binary AndroidManifest.xml viewer
    comment = ";", -- set/clear persisted analyst comment
    fallbacks = "F", -- fallback methods picker
    projects = "w", -- manage open projects (switch active default, reload, close)
    reload = "U", -- reload project & sync .dexrs-project.json
    status = "i", -- show project status
  },
  -- Picker backend: "snacks" or "select" (vim.ui.select). nil picks snacks when available.
  picker = nil,
  -- Opening a .dex or .apk file: "ask" (open the interactive Open Project Form),
  -- "lsp" (skip the form and open immediately in dexrs lsp), or "off" (open raw file).
  open_binary = "ask",
  -- Starting Neovim inside an unpacked APK directory (`classes.dex` / `base.apk`):
  -- "open", "ask", "notify", or "off".
  open_dir = "notify",
}

---@type dexrs.Options
M.options = vim.deepcopy(M.defaults)

---@param opts? dexrs.Options
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return M

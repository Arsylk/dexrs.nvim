---@class dexrs.Config
local M = {}

---@class dexrs.Options
M.defaults = {
  -- The dex-rs CLI.
  dexrs = "/opt/github/dex-rs/target-user/release/dexrs",
  -- The navigator binary; nil = <plugin>/bin/dexrs-nav, built with `go build` when missing.
  nav = nil,
  -- Make export buffers read-only (nomodifiable).
  readonly = true,
  -- Keymaps under this prefix in export buffers (false to disable all of them).
  prefix = "<leader>d",
  keys = {
    definition = "d", -- go to definition
    references = "r", -- find references
    references_supers = "R", -- references including calls through overridden declarations
    implementations = "I", -- overrides / subclasses
    info = "i", -- method info float
    smali = "s", -- toggle Java <-> smali
    classes = "c", -- class picker
    methods = "m", -- method picker
    fields = "f", -- field picker
    where = "w", -- echo the unit and member at the cursor
    export = "e", -- export an APK
    reindex = "x", -- rebuild the index
  },
  -- Buffer-local LSP-style keys in export buffers (false to leave them alone).
  lsp_keys = { definition = "gd", references = "gr", info = "K" },
  -- Where references go: "picker" (snacks), "quickfix", or "trouble" (the quickfix list in trouble).
  references_ui = "picker",
  -- Picker backend: "snacks" or "select" (vim.ui.select). nil picks snacks when available.
  picker = nil,
  select_limit = 1000, -- ask for a filter before listing more entries in vim.ui.select
  export = {
    threads = 3, -- 0 = dex-rs default (one per core)
    nice = true, -- run the export under `nice -n 19`
    plugins = {}, -- e.g. { "string-decrypt", "smart-naming" }
    options = {}, -- e.g. { ["string-decrypt.min-sdk"] = 21 }
    args = {}, -- extra arguments
    open = "classes", -- after an export: "classes" (picker), "dir" (:edit DIR), or "none"
  },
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

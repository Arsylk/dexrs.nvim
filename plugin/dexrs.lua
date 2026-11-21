if vim.g.loaded_dexrs then return end
vim.g.loaded_dexrs = true

vim.api.nvim_create_user_command("Dexrs", function(cmd)
  local dexrs = require("dexrs")
  if not vim.g.dexrs_configured then dexrs.setup() end
  if #cmd.fargs == 0 then return vim.cmd.help("dexrs-commands") end
  dexrs.run(cmd.fargs[1], vim.list_slice(cmd.fargs, 2))
end, {
  nargs = "*",
  complete = function(...) return require("dexrs").complete(...) end,
  desc = "Navigate a dex-rs export",
})
-- Support direct runtimepath installs without overriding a plugin manager's options.
if not vim.g.dexrs_configured then require("dexrs").setup() end
-- Opening a .dex or .apk offers to decompile it (config open_binary).
require("dexrs.open").register()

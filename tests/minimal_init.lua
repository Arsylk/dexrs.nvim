local root = vim.fs.dirname(vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2))))
vim.opt.runtimepath:prepend(root)
vim.opt.swapfile = false
vim.opt.shadafile = "NONE"
vim.opt.modeline = false
vim.g.mapleader = " "
if vim.env.DEXRS_TEST_SNACKS == "1" then
  vim.opt.runtimepath:prepend(vim.fn.stdpath("data") .. "/lazy/snacks.nvim")
end
require("dexrs").setup({
  dexrs = vim.env.DEXRS or require("dexrs.config").defaults.dexrs,
  picker = vim.env.DEXRS_TEST_SNACKS ~= "1" and "select" or "snacks",
  progress = false,
  export = { open = "none" },
})

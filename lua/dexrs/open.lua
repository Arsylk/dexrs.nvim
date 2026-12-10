-- Zero-export live opening of .apk/.dex files and unpacked APK directories in `dexrs lsp`.
local config = require("dexrs.config")
local context = require("dexrs.context")
local util = require("dexrs.util")
local M = {}

local function plain(buf, file)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local filled = vim.api.nvim_buf_line_count(buf) > 1 or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= ""
  if filled and vim.b[buf].dexrs_open == nil then return end
  vim.api.nvim_buf_call(buf, function()
    vim.bo[buf].buftype = ""
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
    vim.bo[buf].binary = true
    vim.cmd("silent keepalt read ++bin " .. vim.fn.fnameescape(file))
    vim.cmd("silent 1delete _")
    vim.bo[buf].modified = false
  end)
end

local function find_apks(dir_path)
  local apks, base = {}, nil
  for name, kind in vim.fs.dir(dir_path) do
    if (kind == "file" or kind == "link") and name:match("%.apk$") then
      local p = vim.fs.joinpath(dir_path, name)
      apks[#apks + 1] = p
      if name == "base.apk" then base = p end
    end
  end
  table.sort(apks)
  return apks, base
end

local function has_dex(dir_path)
  local count = 0
  for name, kind in vim.fs.dir(dir_path) do
    if (kind == "file" or kind == "link") and name:match("%.dex$") then
      count = count + 1
    end
  end
  return count
end

--- Open `input` directly in native `dexrs lsp` (zero-export), then open the package picker.
---@param input string
---@param target? string
function M.open_live(input, target)
  local lsp = require("dexrs.lsp")
  local picker = require("dexrs.picker")
  target = target or (config.options.lsp and config.options.lsp.target) or "kotlin"
  util.notify("Indexing " .. vim.fs.basename(input) .. " in dexrs lsp (" .. target .. ")...")
  lsp.open_project(input, { target = target }, function(summary, err)
    if err then
      return util.notify("dexrs lsp failed: " .. err, vim.log.levels.ERROR)
    end
    util.notify(string.format(
      "dexrs ready: %s (%d classes, %d methods)",
      (summary and summary.name) or vim.fs.basename(input),
      (summary and summary.classCount) or 0,
      (summary and summary.methodCount) or 0
    ))
    picker.packages()
  end)
end

--- BufReadCmd handler for *.dex and *.apk.
function M.handle(ev)
  local buf, file = ev.buf, vim.fn.fnamemodify(ev.match, ":p")
  if vim.fn.filereadable(file) ~= 1 then return end
  local mode = config.options.open_binary
  if mode == "off" then return plain(buf, file) end
  if mode == "lsp" then return M.open_live(file) end
  vim.schedule(function()
    local default_target = (config.options.lsp and config.options.lsp.target) or "kotlin"
    local alt_target = default_target == "kotlin" and "java" or "kotlin"
    vim.ui.select({
      "Open live in dexrs LSP (" .. default_target .. ")",
      "Open live in dexrs LSP (" .. alt_target .. ")",
      "Open normally",
    }, {
      prompt = "Open " .. vim.fs.basename(file),
    }, function(_, idx)
      if idx == 1 then
        M.open_live(file, default_target)
      elseif idx == 2 then
        M.open_live(file, alt_target)
      else
        plain(buf, file)
      end
    end)
  end)
end

--- Smart-open an .apk, .dex, unpacked APK dir (`classes.dex`), or directory containing APKs.
---@param path? string defaults to current buffer's directory (Oil / file dir / cwd)
---@param target? string optional target ("kotlin" | "java")
function M.open_path(path, target)
  local input = (path and path ~= "") and util.absolute(path) or context.current_dir()
  local st = vim.uv.fs_stat(input)
  if not st then
    return util.notify("Path not found: " .. input, vim.log.levels.WARN)
  end
  if st.type == "file" then
    return M.open_live(input, target)
  end
  if st.type == "directory" then
    if has_dex(input) > 0 then
      return M.open_live(input, target)
    end
    local apks, base = find_apks(input)
    if base then
      return M.open_live(base, target)
    elseif #apks == 1 then
      return M.open_live(apks[1], target)
    elseif #apks > 1 then
      return vim.ui.select(apks, {
        prompt = "Select APK to open:",
        format_item = function(p) return vim.fs.basename(p) end,
      }, function(chosen)
        if chosen then M.open_live(chosen, target) end
      end)
    end
  end
  util.notify("No .apk, .dex, or unpacked APK dir found at " .. input, vim.log.levels.WARN)
end

--- Check a directory (e.g. on VimEnter) for an unpacked APK (`classes.dex` / `base.apk`).
function M.check_dir(path)
  local mode = config.options.open_dir
  if not mode or mode == "off" then return end
  local cur = util.absolute(path or vim.fn.getcwd())
  local st = vim.uv.fs_stat(cur)
  if not st or st.type ~= "directory" then return end
  local dex_n = has_dex(cur)
  local apks, base = find_apks(cur)
  if dex_n == 0 and not base and #apks == 0 then return end
  local label = dex_n > 0 and string.format("%d DEX file(s)", dex_n) or vim.fs.basename(base or apks[1])
  if mode == "open" then
    M.open_path(cur)
  elseif mode == "ask" then
    vim.ui.select({ "Open live in dexrs LSP (" .. label .. ")", "Dismiss" }, {
      prompt = "Android binary detected in " .. vim.fs.basename(cur),
    }, function(_, idx)
      if idx == 1 then M.open_path(cur) end
    end)
  elseif mode == "notify" then
    util.notify("Android binary detected (" .. label .. ") — run :Dexrs open")
  end
end

--- Registers the BufReadCmd handler (idempotent).
function M.register()
  local group = vim.api.nvim_create_augroup("dexrs_open", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = { "*.dex", "*.apk" },
    desc = "dexrs.nvim: open .dex/.apk files live in dexrs lsp",
    callback = function(ev) M.handle(ev) end,
  })
end

return M

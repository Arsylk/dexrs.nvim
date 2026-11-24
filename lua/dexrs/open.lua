-- Opening a .dex or .apk file: offer to decompile it with dex-rs into <file><suffix>/ beside it.
local config = require("dexrs.config")
local util = require("dexrs.util")
local M = {}

local function set_lines(buf, lines)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  vim.bo[buf].modifiable = false
end

-- What Neovim would show without dex-rs: the zip listing for an APK when the zip plugin
-- already filled the buffer, else the file's bytes.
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

-- An existing export beside the file is reused while it is newer than the file and dex-rs
-- wrote it (report.json's "tool").
local function existing(file, dir)
  local report = vim.fs.joinpath(dir, "report.json")
  local rst, fst = vim.uv.fs_stat(report), vim.uv.fs_stat(file)
  if not rst then return nil end
  local fd = io.open(report, "r")
  local head = fd and fd:read(4096) or ""
  if fd then fd:close() end
  local ours = head:match('"tool"%s*:%s*"dex%-rs') ~= nil
  return { ours = ours, fresh = ours and fst and rst.mtime.sec >= fst.mtime.sec }
end

local function decompile(buf, file)
  local export = require("dexrs.export")
  local dir = file .. config.options.open_suffix
  vim.b[buf].dexrs_open = dir
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.bo[buf].binary = false
  local function show(state)
    set_lines(buf, {
      "dex-rs: " .. vim.fs.basename(file),
      "",
      "export: " .. dir,
      "state:  " .. state,
      "",
      "Use the class picker (" .. (config.options.prefix or "") .. (config.options.keys.classes or "") .. ") or :Dexrs classes",
      "from any file of the export, or :e " .. vim.fn.fnamemodify(dir, ":~") .. " to browse it.",
    })
  end
  local have = existing(file, dir)
  if have and have.fresh then
    show("reusing the existing export")
    return export.open(file, dir)
  end
  local function fresh_export()
    show("exporting...")
    export.run(file, dir, {}, function(out)
      show("done")
      export.open(file, out)
    end, function(state)
      show(state)
    end)
  end
  if not have then return fresh_export() end
  if not have.ours then
    show("not exported: " .. dir .. " exists and is not a dex-rs export")
    return util.notify(dir .. " exists and is not a dex-rs export; move it away or use :Dexrs export", vim.log.levels.ERROR)
  end
  vim.ui.select({ "Re-export (replaces the old export)", "Open the old export" }, {
    prompt = vim.fs.basename(file) .. " is newer than its export",
  }, function(_, idx)
    if idx == 1 then
      vim.fn.delete(dir, "rf")
      fresh_export()
    elseif idx == 2 then
      show("reusing the existing export (older than the file)")
      export.open(file, dir)
    else
      show("cancelled")
    end
  end)
end

--- BufReadCmd handler for *.dex and *.apk.
function M.handle(ev)
  local buf, file = ev.buf, vim.fn.fnamemodify(ev.match, ":p")
  if vim.fn.filereadable(file) ~= 1 then return end
  local mode = config.options.open_binary
  if mode == "off" then return plain(buf, file) end
  if mode == "export" then return decompile(buf, file) end
  vim.schedule(function()
    vim.ui.select({ "Decompile with dex-rs", "Open normally" }, {
      prompt = "Open " .. vim.fs.basename(file),
    }, function(_, idx)
      if idx == 1 then
        decompile(buf, file)
      else
        plain(buf, file)
      end
    end)
  end)
end

--- Registers the handler (idempotent).
function M.register()
  local group = vim.api.nvim_create_augroup("dexrs_open", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = { "*.dex", "*.apk" },
    desc = "dexrs.nvim: offer to decompile .dex/.apk files",
    callback = function(ev) M.handle(ev) end,
  })
end

return M

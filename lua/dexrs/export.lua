local client = require("dexrs.client")
local config = require("dexrs.config")
local picker = require("dexrs.picker")
local util = require("dexrs.util")
local M = {}
local running = false

local function run(input, output, args)
  if running then return util.notify("An export is already running", vim.log.levels.WARN) end
  input, output = util.absolute(input), util.absolute(output)
  if vim.fn.filereadable(input) ~= 1 then return util.notify("Cannot read " .. input, vim.log.levels.ERROR) end
  local st = vim.uv.fs_stat(output)
  local dir = st and st.type == "directory" and vim.uv.fs_scandir(output)
  if st and (not dir or vim.uv.fs_scandir_next(dir)) then
    return util.notify("Choose a new or empty output directory", vim.log.levels.ERROR)
  end
  local opts = config.options.export
  local argv = { config.options.dexrs, "export", "-o", output }
  if opts.nice then argv = vim.list_extend({ "nice", "-n", "19" }, argv) end
  if opts.threads > 0 then vim.list_extend(argv, { "--threads", tostring(opts.threads) }) end
  local plugins, settings = vim.deepcopy(opts.plugins), vim.deepcopy(opts.options)
  local i = 1
  while i <= #args do
    if args[i] == "--plugins" and args[i + 1] then
      plugins = vim.split(args[i + 1], ",", { plain = true, trimempty = true })
    elseif args[i] == "-P" and args[i + 1] and args[i + 1]:match("^[^=]+=") then
      local key, value = args[i + 1]:match("^([^=]+)=(.*)$")
      settings[key] = value
    else
      return util.notify("Export options: --plugins ID,... or -P PLUGIN.KEY=VALUE", vim.log.levels.ERROR)
    end
    i = i + 2
  end
  if #plugins > 0 then vim.list_extend(argv, { "--plugins", table.concat(plugins, ",") }) end
  for key, value in vim.spairs(settings) do
    vim.list_extend(argv, { "-P", key .. "=" .. tostring(value) })
  end
  vim.list_extend(argv, opts.args)
  argv[#argv + 1] = input
  running = true
  local progress = util.progress("dexrs export")
  local started = vim.uv.hrtime()
  local timer = assert(vim.uv.new_timer())
  local function tick()
    if not timer:is_closing() then
      progress(("Exporting %s (%ds)"):format(vim.fs.basename(input), math.floor((vim.uv.hrtime() - started) / 1e9)))
    end
  end
  tick()
  timer:start(3000, 3000, vim.schedule_wrap(tick))
  util.system(argv, { text = true }, function(result)
    running = false
    timer:close()
    if result.code ~= 0 or not vim.uv.fs_stat(vim.fs.joinpath(output, "report.json")) then
      progress("Export failed", "failed")
      if vim.trim(result.stderr or "") == "" then result.stderr = result.stdout end
      return util.notify(util.error(result, "export failed"), vim.log.levels.ERROR)
    end
    progress("Export complete", "success", 100)
    client.ensure(output, function(s, err)
      if not s then return util.notify(err, vim.log.levels.ERROR) end
      if opts.open == "classes" then
        picker.members(output, "classes")
      elseif opts.open == "dir" then
        vim.cmd.edit({ args = { vim.fn.fnameescape(output) }, mods = { hide = true } })
      end
    end, { input = input })
  end)
end

function M.start(args)
  local function output(input)
    if args[2] then return run(input, args[2], vim.list_slice(args, 3)) end
    vim.ui.input({ prompt = "Export directory: ", completion = "dir", default = input .. ".dexrs" }, function(dir)
      if dir and dir ~= "" then run(input, dir, {}) end
    end)
  end
  if args[1] then return output(args[1]) end
  vim.ui.input({ prompt = "APK or DEX: ", completion = "file" }, function(input)
    if input and input ~= "" then output(input) end
  end)
end

return M

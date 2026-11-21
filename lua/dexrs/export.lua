local client = require("dexrs.client")
local config = require("dexrs.config")
local picker = require("dexrs.picker")
local util = require("dexrs.util")
local M = {}
local running = false

-- The plugins to enable: "all" asks the CLI which plugins it was built with.
local function resolve_plugins(plugins, cb)
  if plugins ~= "all" then return cb(vim.deepcopy(plugins or {})) end
  util.system({ config.options.dexrs, "plugins" }, { text = true }, function(result)
    local ids = {}
    if result.code == 0 then
      for line in (result.stdout or ""):gmatch("[^\n]+") do
        local id = line:match("^(%S+) %S+$") -- "string-decrypt 2.0.0"; option lines are indented
        if id then ids[#ids + 1] = id end
      end
    else
      util.notify(util.error(result, "`dexrs plugins` failed; exporting without plugins"), vim.log.levels.WARN)
    end
    cb(ids)
  end)
end

local function aapt2()
  local found = vim.fn.exepath("aapt2")
  if found ~= "" then return found end
  local tools = vim.fn.glob("/opt/android-sdk/build-tools/*/aapt2", false, true)
  table.sort(tools)
  return tools[#tools]
end

-- string-decrypt.min-sdk: an explicit option wins; "auto" reads an APK's minSdkVersion.
local function resolve_min_sdk(input, settings, cb)
  local opts = config.options.export
  if settings["string-decrypt.min-sdk"] ~= nil or opts.min_sdk == false then return cb(nil) end
  if type(opts.min_sdk) == "number" then return cb(opts.min_sdk) end
  local tool = aapt2()
  if not input:lower():match("%.apk$") or not tool then return cb(opts.min_sdk_fallback) end
  util.system({ tool, "dump", "badging", input }, { text = true }, function(result)
    local sdk = (result.stdout or ""):match("minSdkVersion:'(%d+)'")
      or (result.stdout or ""):match("sdkVersion:'(%d+)'")
    cb(sdk and tonumber(sdk) or opts.min_sdk_fallback)
  end)
end

local function parse_args(args, plugins, settings)
  local i = 1
  while i <= #args do
    if args[i] == "--plugins" and args[i + 1] then
      plugins = vim.split(args[i + 1], ",", { plain = true, trimempty = true })
    elseif args[i] == "-P" and args[i + 1] and args[i + 1]:match("^[^=]+=") then
      local key, value = args[i + 1]:match("^([^=]+)=(.*)$")
      settings[key] = value
    else
      return nil, "Export options: --plugins ID,... or -P PLUGIN.KEY=VALUE"
    end
    i = i + 2
  end
  return plugins
end

--- Exports `input` into the new or empty directory `output`, indexes it and opens it as
--- `export.open` says, or calls `done(output)` instead when given.
---@param input string
---@param output string
---@param args string[] --plugins / -P overrides
---@param done? fun(output: string)
function M.run(input, output, args, done)
  if running then return util.notify("An export is already running", vim.log.levels.WARN) end
  input, output = util.absolute(input), util.absolute(output)
  if vim.fn.filereadable(input) ~= 1 then return util.notify("Cannot read " .. input, vim.log.levels.ERROR) end
  local st = vim.uv.fs_stat(output)
  local dir = st and st.type == "directory" and vim.uv.fs_scandir(output)
  if st and (not dir or vim.uv.fs_scandir_next(dir)) then
    return util.notify("Choose a new or empty output directory", vim.log.levels.ERROR)
  end
  local opts = config.options.export
  local settings = vim.deepcopy(opts.options)
  local plugins, err = parse_args(args, opts.plugins, settings)
  if err then return util.notify(err, vim.log.levels.ERROR) end
  running = true
  resolve_plugins(plugins, function(ids)
    local function start(min_sdk)
      if min_sdk then settings["string-decrypt.min-sdk"] = min_sdk end
      local argv = { config.options.dexrs, "export", "-o", output }
      if opts.threads > 0 then vim.list_extend(argv, { "--threads", tostring(opts.threads) }) end
      if #ids > 0 then vim.list_extend(argv, { "--plugins", table.concat(ids, ",") }) end
      for key, value in vim.spairs(settings) do
        -- Options of a plugin that is not enabled would make the CLI refuse the export.
        if vim.tbl_contains(ids, key:match("^([^.]+)%.")) then
          vim.list_extend(argv, { "-P", key .. "=" .. tostring(value) })
        end
      end
      vim.list_extend(argv, opts.args)
      argv[#argv + 1] = input
      local progress = util.progress("dexrs export")
      local started = vim.uv.hrtime()
      local timer = assert(vim.uv.new_timer())
      local label = vim.fs.basename(input)
        .. (#ids > 0 and (" with " .. table.concat(ids, ", ")) or "")
        .. (settings["string-decrypt.min-sdk"] and vim.tbl_contains(ids, "string-decrypt")
          and (", min-sdk " .. settings["string-decrypt.min-sdk"]) or "")
      local function tick()
        if not timer:is_closing() then
          progress(("Exporting %s (%ds)"):format(label, math.floor((vim.uv.hrtime() - started) / 1e9)))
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
        if done then return done(output) end
        M.open(input, output)
      end)
    end
    if vim.tbl_contains(ids, "string-decrypt") then
      resolve_min_sdk(input, settings, start)
    else
      start(nil)
    end
  end)
end

--- Indexes an existing export and opens it as `export.open` says.
function M.open(input, output)
  local opts = config.options.export
  client.ensure(output, function(s, err)
    if not s then return util.notify(err, vim.log.levels.ERROR) end
    if opts.open == "classes" then
      picker.members(output, "classes")
    elseif opts.open == "dir" then
      vim.cmd.edit({ args = { vim.fn.fnameescape(output) }, mods = { hide = true } })
    end
  end, { input = input })
end

function M.start(args)
  local function output(input)
    if args[2] then return M.run(input, args[2], vim.list_slice(args, 3)) end
    vim.ui.input({ prompt = "Export directory: ", completion = "dir", default = input .. ".dexrs" }, function(dir)
      if dir and dir ~= "" then M.run(input, dir, {}) end
    end)
  end
  if args[1] then return output(args[1]) end
  vim.ui.input({ prompt = "APK or DEX: ", completion = "file" }, function(input)
    if input and input ~= "" then output(input) end
  end)
end

return M

local client = require("dexrs.client")
local config = require("dexrs.config")
local dir = require("dexrs.dir")
local picker = require("dexrs.picker")
local util = require("dexrs.util")
local uv = vim.uv
local M = {}

local running = false
local active_proc = nil

--- Cancel an in-flight export process if one is running.
function M.cancel()
  if not running then return false end
  running = false
  if active_proc then
    pcall(active_proc.kill, active_proc, 15)
    active_proc = nil
  end
  return true
end

function M.is_running()
  return running
end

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

-- string-decrypt.min-sdk: an explicit option wins; "auto" reads an APK's minSdkVersion
-- (or apktool.yml for an unpacked APK directory).
local function resolve_min_sdk(input, orig_dir, settings, cb)
  local opts = config.options.export
  if settings["string-decrypt.min-sdk"] ~= nil or opts.min_sdk == false then return cb(nil) end
  if type(opts.min_sdk) == "number" then return cb(opts.min_sdk) end
  if orig_dir then
    local from_yml = dir.read_apktool_min_sdk(orig_dir)
    if from_yml then return cb(from_yml) end
  end
  local tool = aapt2()
  if not input:lower():match("%.apk$") or not tool then return cb(opts.min_sdk_fallback) end
  util.system({ tool, "dump", "badging", input }, { text = true }, function(result)
    local sdk = (result.stdout or ""):match("minSdkVersion:'(%d+)'")
      or (result.stdout or ""):match("sdkVersion:'(%d+)'")
    cb(sdk and tonumber(sdk) or opts.min_sdk_fallback)
  end)
end

local function parse_args(args, plugins, settings, opts)
  local nav = opts.nav ~= false
  local target = opts.target
  local extra = {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--plugins" and args[i + 1] then
      plugins = vim.split(args[i + 1], ",", { plain = true, trimempty = true })
      i = i + 2
    elseif a == "-P" and args[i + 1] and args[i + 1]:match("^[^=]+=") then
      local key, value = args[i + 1]:match("^([^=]+)=(.*)$")
      settings[key] = value
      i = i + 2
    elseif a == "--target" and args[i + 1] then
      target = args[i + 1]
      i = i + 2
    elseif (a == "--verify" or a == "--kotlin-lib") and args[i + 1] then
      extra[#extra + 1] = a
      extra[#extra + 1] = args[i + 1]
      i = i + 2
    elseif a == "--nav" then
      nav = true
      i = i + 1
    elseif a == "--no-nav" then
      nav = false
      i = i + 1
    elseif a == "--rename-short" or a == "--compose-plain" or a == "--no-tidy" or a == "--no-jdk-helper" then
      extra[#extra + 1] = a
      i = i + 1
    else
      return nil, "Export options: --plugins ID,... | -P K=V | --target java|kotlin | --nav/--no-nav | --rename-short | --verify MODE | --compose-plain | --kotlin-lib JAR | --no-tidy"
    end
  end
  return { plugins = plugins, nav = nav, target = target, extra = extra }
end

--- Prepare the export input:
---  - regular .apk/.dex file -> used directly
---  - unpacked APK dir with classes*.dex -> packed into <output>/.dexrs-nvim/source.apk (store mode)
---  - directory with base.apk -> uses base.apk directly
local function prepare_input(input, output, emit, cb)
  local st = uv.fs_stat(input)
  if not st then
    return cb(nil, nil, "Cannot read " .. input)
  end
  if st.type == "file" then
    return cb(input, nil, nil)
  end
  if st.type ~= "directory" then
    return cb(nil, nil, "Unsupported input: " .. input)
  end
  local dex_files = dir.find_dex_files(input)
  if #dex_files > 0 then
    emit({
      phase = "pack",
      status = "running",
      badge = "PACKING",
      needs_pack = true,
      detail = ("Packing %d DEX file(s) from unpacked dir..."):format(#dex_files),
    })
    client.ensure_binary(function(bin, berr)
      if not bin then return cb(nil, nil, berr) end
      local packed = vim.fs.joinpath(output, ".dexrs-nvim", "source.apk")
      active_proc = util.system({ bin, "pack", "-dir", input, "-out", packed }, { text = true }, function(res)
        active_proc = nil
        if not running then return cb(nil, nil, "cancelled") end
        if res.code ~= 0 then
          return cb(nil, nil, util.error(res, "failed to pack unpacked APK directory"))
        end
        cb(packed, input, nil)
      end)
    end)
    return
  end
  local apks, base_apk = dir.find_apks(input)
  if base_apk or #apks == 1 then
    return cb(base_apk or apks[1], input, nil)
  end
  if #apks > 1 then
    return cb(apks[1], input, nil)
  end
  return cb(nil, nil, input .. ": directory has no classes*.dex or .apk files")
end

--- Exports `input` (a .apk, .dex, or unpacked APK dir) into the new or empty directory `output`,
--- indexes it and opens it as `export.open` says, or calls `done(output, meta)` when given.
---@param input string
---@param output string
---@param args string[] --plugins / -P / --target / --nav overrides
---@param done? fun(output: string, meta?: table)
---@param on_progress? fun(ev: table|string)
function M.run(input, output, args, done, on_progress)
  if running then return util.notify("An export is already running", vim.log.levels.WARN) end
  input, output = util.absolute(input), util.absolute(output)
  local in_st = uv.fs_stat(input)
  if not in_st or (in_st.type ~= "file" and in_st.type ~= "directory") then
    return util.notify("Cannot read " .. input, vim.log.levels.ERROR)
  end
  local st = uv.fs_stat(output)
  local scan = st and st.type == "directory" and uv.fs_scandir(output)
  if st and (not scan or uv.fs_scandir_next(scan)) then
    return util.notify("Choose a new or empty output directory", vim.log.levels.ERROR)
  end
  local opts = config.options.export
  local settings = vim.deepcopy(opts.options)
  local parsed, err = parse_args(args or {}, opts.plugins, settings, opts)
  if err then return util.notify(err, vim.log.levels.ERROR) end

  local is_unpacked = in_st.type == "directory" and #dir.find_dex_files(input) > 0

  -- Open live dashboard when running interactively without a caller-owned UI callback.
  local dash
  if not on_progress and opts.dashboard ~= false and #vim.api.nvim_list_uis() > 0 then
    dash = require("dexrs.ui").open({
      title = vim.fs.basename(input),
      input = input,
      export_dir = output,
      status = "running",
      badge = "EXPORTING",
      phase = "inspect",
      target = parsed.target or "java",
      nav = parsed.nav,
      needs_pack = is_unpacked,
      status_detail = "Inspecting artifact & plugins...",
    })
  end

  local function emit(ev)
    if dash then dash:on_export_event(ev) end
    if on_progress then on_progress(ev) end
  end

  running = true
  emit({
    phase = "inspect",
    status = "running",
    badge = "INSPECTING",
    target = parsed.target or "java",
    nav = parsed.nav,
    needs_pack = is_unpacked,
    detail = "Resolving plugins & artifact...",
  })

  prepare_input(input, output, emit, function(effective_input, orig_dir, prep_err)
    if not running then return end
    if prep_err then
      running = false
      emit({ status = "error", error = prep_err })
      return util.notify(prep_err, vim.log.levels.ERROR)
    end
    resolve_plugins(parsed.plugins, function(ids)
      if not running then return end
      local function start(min_sdk)
        if not running then return end
        if min_sdk then settings["string-decrypt.min-sdk"] = min_sdk end
        local argv = { config.options.dexrs, "export", "-o", output }
        if opts.threads > 0 then vim.list_extend(argv, { "--threads", tostring(opts.threads) }) end
        if parsed.target and parsed.target ~= "" then vim.list_extend(argv, { "--target", parsed.target }) end
        if parsed.nav then argv[#argv + 1] = "--nav" end
        local use_json_progress = opts.progress_json ~= false
        if use_json_progress then argv[#argv + 1] = "--progress=json" end
        if #ids > 0 then vim.list_extend(argv, { "--plugins", table.concat(ids, ",") }) end
        for key, value in vim.spairs(settings) do
          -- Options of a plugin that is not enabled would make the CLI refuse the export.
          if vim.tbl_contains(ids, key:match("^([^.]+)%.")) then
            vim.list_extend(argv, { "-P", key .. "=" .. tostring(value) })
          end
        end
        vim.list_extend(argv, opts.args)
        vim.list_extend(argv, parsed.extra)
        argv[#argv + 1] = effective_input

        local progress = util.progress("dexrs export")
        local started = uv.hrtime()
        local timer = assert(uv.new_timer())
        local label = vim.fs.basename(input)
          .. (parsed.target and (" [" .. parsed.target .. "]") or "")
          .. (#ids > 0 and (" with " .. table.concat(ids, ", ")) or "")
          .. (settings["string-decrypt.min-sdk"] and vim.tbl_contains(ids, "string-decrypt")
            and (", min-sdk " .. settings["string-decrypt.min-sdk"]) or "")
        local last_phase, last_done, last_total = "plan", 0, 0
        local err_lines = {}

        emit({
          phase = "plan",
          status = "running",
          badge = "PLANNING",
          plugins = ids,
          min_sdk = settings["string-decrypt.min-sdk"],
          target = parsed.target or "java",
          nav = parsed.nav,
          detail = "Planning program & deobfuscation...",
        })

        local function report_progress()
          local elapsed = math.floor((uv.hrtime() - started) / 1e9)
          local msg, pct
          if last_phase then
            if last_total and last_total > 0 then
              pct = math.min(99, (100 * last_done) / last_total)
              msg = ("Exporting %s: %s %d/%d (%ds)"):format(label, last_phase, last_done, last_total, elapsed)
            else
              msg = ("Exporting %s: %s (%ds)"):format(label, last_phase, elapsed)
            end
          else
            msg = ("Exporting %s (%ds)"):format(label, elapsed)
          end
          progress(msg, "running", pct and math.floor(pct) or nil)
          emit({
            phase = last_phase or "export",
            status = "running",
            badge = (last_phase == "plan") and "PLANNING" or "EXPORTING",
            done = last_done,
            total = last_total,
            percent = pct,
            detail = msg,
          })
        end

        local function tick()
          if not timer:is_closing() and running then report_progress() end
        end
        tick()
        timer:start(1000, 1000, vim.schedule_wrap(tick))

        local sys_opts = { text = true }
        if use_json_progress then
          sys_opts.stderr = util.lines(function(line)
            local ok, ev = pcall(vim.json.decode, line)
            if ok and type(ev) == "table" and type(ev.phase) == "string" then
              last_phase, last_done, last_total = ev.phase, tonumber(ev.done) or 0, tonumber(ev.total) or 0
              vim.schedule(function()
                if running then report_progress() end
              end)
            elseif vim.trim(line) ~= "" then
              err_lines[#err_lines + 1] = line
            end
          end)
        end

        active_proc = util.system(argv, sys_opts, function(result)
          local was_running = running
          running = false
          active_proc = nil
          if not timer:is_closing() then timer:close() end
          if not was_running then
            progress("Export cancelled", "failed")
            return
          end
          if result.code ~= 0 or not uv.fs_stat(vim.fs.joinpath(output, "report.json")) then
            progress("Export failed", "failed")
            if #err_lines > 0 then
              result.stderr = table.concat(err_lines, "\n")
            elseif vim.trim(result.stderr or "") == "" then
              result.stderr = result.stdout
            end
            local err_msg = util.error(result, "export failed")
            emit({ status = "error", error = err_msg, detail = "Export failed" })
            return util.notify(err_msg, vim.log.levels.ERROR)
          end
          dir.invalidate(output)
          progress("Export complete", "success", 100)
          local rep = require("dexrs.ui").read_report(output)
          emit({
            phase = "index",
            status = "running",
            badge = "INDEXING",
            percent = nil,
            done = 0,
            total = 0,
            report = rep,
            detail = "Building navigation & LSP index...",
          })
          -- Index immediately with the effective artifact so smali & LSP work out of the box.
          client.ensure(output, function(s, ierr)
            if not s then
              emit({ status = "error", error = ierr, detail = "Index failed" })
              return util.notify(ierr, vim.log.levels.ERROR)
            end
            emit({
              phase = "ready",
              status = "done",
              badge = "READY",
              percent = 100,
              report = rep,
              meta = s.meta,
              detail = ("Export & index ready (%d units)"):format(s.meta.files or 0),
            })
            if done then return done(output, s.meta) end
            M.open_after_index(output)
          end, {
            input = effective_input,
            on_progress = function(msg)
              emit({
                phase = "index",
                status = "running",
                badge = "INDEXING",
                done = msg.done,
                total = msg.total,
                percent = (msg.total and msg.total > 0) and math.min(99, (100 * msg.done) / msg.total) or nil,
                detail = ("Indexing %s (%d/%d)"):format(msg.phase or "", msg.done or 0, msg.total or 0),
              })
            end,
          })
        end)
      end
      if vim.tbl_contains(ids, "string-decrypt") then
        resolve_min_sdk(effective_input, orig_dir, settings, start)
      else
        start(nil)
      end
    end)
  end)
end

function M.open_after_index(output)
  local opts = config.options.export
  if opts.open == "classes" then
    picker.members(output, "classes")
  elseif opts.open == "dir" then
    vim.cmd.edit({ args = { vim.fn.fnameescape(output) }, mods = { hide = true } })
  elseif opts.open == "dashboard" then
    require("dexrs.ui").open_export(output)
  end
end

--- Indexes an existing export and opens it as `export.open` says.
function M.open(input, output, on_ready)
  client.ensure(output, function(s, err)
    if not s then return util.notify(err, vim.log.levels.ERROR) end
    if on_ready then on_ready(s) end
    M.open_after_index(output)
  end, input and { input = input } or nil)
end

function M.start(args)
  local function output(input)
    if args[2] then return M.run(input, args[2], vim.list_slice(args, 3)) end
    local abs = util.absolute(input)
    local st = uv.fs_stat(abs)
    local default_out = (st and st.type == "directory")
      and vim.fs.joinpath(abs, ".dexrs")
      or (input .. config.options.open_suffix)
    vim.ui.input({ prompt = "Export directory: ", completion = "dir", default = default_out }, function(out_dir)
      if out_dir and out_dir ~= "" then M.run(input, out_dir, {}) end
    end)
  end
  if args[1] then return output(args[1]) end
  -- Default to current directory if it is an unpacked APK dir!
  local cur = dir.current_dir()
  local info = dir.classify(cur)
  local default_in = (info and (info.kind == "unpacked_dex" or info.kind == "split_apk_dir")) and cur or ""
  vim.ui.input({ prompt = "APK, DEX, or unpacked APK dir: ", completion = "file", default = default_in }, function(input)
    if input and input ~= "" then output(input) end
  end)
end

return M

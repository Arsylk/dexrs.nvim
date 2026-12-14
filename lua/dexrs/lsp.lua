-- Native Neovim LSP integration for `dexrs lsp` (v0.2.0+).
local config = require("dexrs.config")
local context = require("dexrs.context")
local util = require("dexrs.util")
local M = {}

local configured = false
local active_project_id = nil
local active_project_summary = nil
local known_projects = {}
local known_projects_by_id = {}

---@param summary any
---@return string?
local function project_id_of(summary)
  if type(summary) ~= "table" then return nil end
  local pid = summary.projectId or summary.id
  if type(pid) == "string" and pid ~= "" then
    return pid
  end
  return nil
end

local function reset_project_state()
  active_project_id = nil
  active_project_summary = nil
  known_projects = {}
  known_projects_by_id = {}
end

---@param id string
---@param summary table
local function upsert_known_project(id, summary)
  known_projects_by_id[id] = summary
  for i, p in ipairs(known_projects) do
    if project_id_of(p) == id then
      known_projects[i] = summary
      return
    end
  end
  known_projects[#known_projects + 1] = summary
end

---@param projects table[]
local function sync_known_projects(projects)
  known_projects = {}
  known_projects_by_id = {}
  for _, p in ipairs(projects or {}) do
    if type(p) == "table" then
      local pid = project_id_of(p)
      known_projects[#known_projects + 1] = p
      if pid then
        known_projects_by_id[pid] = p
      end
    end
  end

  if active_project_id then
    local found = known_projects_by_id[active_project_id]
    if found then
      active_project_summary = found
    elseif #known_projects > 0 then
      active_project_id = project_id_of(known_projects[1])
      active_project_summary = known_projects[1]
    else
      active_project_id = nil
      active_project_summary = nil
    end
  elseif #known_projects > 0 then
    active_project_id = project_id_of(known_projects[1])
    active_project_summary = known_projects[1]
  end
end

--- Return the currently active default project (`{ id, name, summary }`) or `nil`.
---@return { id: string, name: string, summary: table? }?
function M.active_project()
  if not active_project_id then return nil end
  local summary = active_project_summary or known_projects_by_id[active_project_id]
  local name = (type(summary) == "table" and type(summary.name) == "string" and summary.name ~= "")
      and summary.name
    or (type(summary) == "table" and type(summary.inputPath) == "string" and summary.inputPath ~= "" and vim.fs.basename(summary.inputPath))
    or active_project_id
  return {
    id = active_project_id,
    name = name,
    summary = summary,
  }
end

--- Return the active default `projectId`, or `nil` if none is selected.
---@return string?
function M.active_project_id()
  return active_project_id
end

--- Return cached project summaries from the latest `list_projects` / `open_project`.
---@return table[]
function M.known_projects()
  return vim.deepcopy(known_projects)
end

--- Set (or clear when `id == nil`) the active default project for project-scoped `dexrs/*` requests.
---@param id? string
---@param summary? table
---@return { id: string, name: string, summary: table? }?
function M.set_active_project(id, summary)
  if id == nil or id == "" then
    active_project_id = nil
    active_project_summary = nil
    return nil
  end
  active_project_id = id
  if type(summary) == "table" then
    active_project_summary = summary
    upsert_known_project(id, summary)
  else
    active_project_summary = known_projects_by_id[id]
  end
  return M.active_project()
end

--- Resolve the `dexrs` executable path.
---@return string
function M.dexrs_bin()
  local configured_bin = config.options.dexrs
  if configured_bin and configured_bin ~= "" and vim.fn.executable(configured_bin) == 1 then
    return configured_bin
  end
  if vim.fn.executable("/opt/github/.bin/dexrs") == 1 then
    return "/opt/github/.bin/dexrs"
  end
  return "dexrs"
end

--- Build subprocess environment overrides for `dexrs lsp`.
--- Preserves `JAVA_HOME` & `RUNIDBG_CLI` when present in env, or auto-detects known local
--- paths when executable on disk, then merges `config.options.env` and `config.options.lsp.env`.
---@return table<string, string>?
function M.cmd_env()
  local env = {}
  local java_home = vim.env.JAVA_HOME
  if java_home and java_home ~= "" then
    env.JAVA_HOME = java_home
  elseif vim.fn.executable("/usr/lib/jvm/java-25-jbr-wayland/bin/java") == 1 then
    env.JAVA_HOME = "/usr/lib/jvm/java-25-jbr-wayland"
  end

  local runidbg = vim.env.RUNIDBG_CLI
  if runidbg and runidbg ~= "" then
    env.RUNIDBG_CLI = runidbg
  elseif vim.fn.executable("/opt/github/runidbg/target/release/runidbg-cli") == 1 then
    env.RUNIDBG_CLI = "/opt/github/runidbg/target/release/runidbg-cli"
  end

  local top_env = config.options.env
  if type(top_env) == "table" then
    for k, v in pairs(top_env) do
      if v ~= nil then env[k] = tostring(v) end
    end
  end
  local lsp_env = config.options.lsp and config.options.lsp.env
  if type(lsp_env) == "table" then
    for k, v in pairs(lsp_env) do
      if v ~= nil then env[k] = tostring(v) end
    end
  end

  return next(env) ~= nil and env or nil
end

--- Detect a running `dexrs serve` LSP Unix socket when `lsp.socket` is `"auto"` or a path.
---@return string?
function M.lsp_socket()
  local opt = config.options.lsp and config.options.lsp.socket
  if opt == false then return nil end
  local sock
  if type(opt) == "string" and opt ~= "" and opt ~= "auto" then
    sock = opt
  else
    local runtime = vim.env.XDG_RUNTIME_DIR
    if runtime and runtime ~= "" then
      sock = vim.fs.joinpath(runtime, "dexrs", "lsp.sock")
    end
  end
  if not sock then return nil end
  local st = vim.uv.fs_stat(sock)
  if st and st.type == "socket" then
    return sock
  end
  return nil
end

--- Classify a path as a dexrs on-demand cache view, export dir, or unpacked APK dir.
---@param path? string
---@return string? root, ('cache'|'export'|'unpacked')? kind
function M.find_root(path)
  if not path or path == "" then return nil, nil end
  local abs = util.absolute(path)

  local cache_proj = context.cache_project_root(abs)
  if cache_proj then
    return cache_proj, "cache"
  end

  local export_root = context.find_export_root(abs)
  if export_root then
    return export_root, "export"
  end

  local st = vim.uv.fs_stat(abs)
  local cur = (st and st.type == "directory") and abs or vim.fs.dirname(abs)
  while cur do
    if vim.uv.fs_stat(vim.fs.joinpath(cur, "classes.dex")) or vim.uv.fs_stat(vim.fs.joinpath(cur, "base.apk")) then
      return cur, "unpacked"
    end
    local parent = vim.fs.dirname(cur)
    if parent == cur then break end
    cur = parent
  end
  return nil, nil
end

--- Find an active `dexrs` LSP client serving `root` (or attached to `buf`, or any active client).
---@param root? string
---@param buf? integer
---@return vim.lsp.Client?
function M.get_client(root, buf)
  if buf then
    local attached = vim.lsp.get_clients({ bufnr = buf, name = "dexrs" })
    if #attached > 0 then return attached[1] end
  end
  local all = vim.lsp.get_clients({ name = "dexrs" })
  if #all == 0 then return nil end
  if not root then return all[1] end
  local abs = util.absolute(root)
  for _, c in ipairs(all) do
    if c.root_dir and util.absolute(c.root_dir) == abs then
      return c
    end
  end
  return all[1]
end

--- Handle `dexrs/buffersReloaded` server notifications cleanly (updating read-only buffers live
--- when renames, comments, mapping imports, or external MCP edits commit).
function M.on_buffers_reloaded(_, result)
  if type(result) ~= "table" then return end
  local files = result.files or {}
  local updated_any = false
  for _, item in ipairs(files) do
    if type(item) == "table" and type(item.uri) == "string" then
      local fname = vim.uri_to_fname(item.uri)
      local bufnr = vim.fn.bufnr(fname)
      if bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr) and not vim.bo[bufnr].modified then
        if type(item.text) == "string" then
          local was_mod = vim.bo[bufnr].modifiable
          local was_ro = vim.bo[bufnr].readonly
          vim.bo[bufnr].modifiable = true
          vim.bo[bufnr].readonly = false
          local lines = vim.split(item.text, "\n", { plain = true })
          vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
          vim.bo[bufnr].modified = false
          vim.bo[bufnr].modifiable = was_mod
          vim.bo[bufnr].readonly = was_ro
          updated_any = true
        else
          vim.api.nvim_buf_call(bufnr, function()
            vim.cmd("silent! checktime")
          end)
          updated_any = true
        end
      end
    end
  end
  if not updated_any and type(result.uris) == "table" and #result.uris > 0 then
    vim.cmd("silent! checktime")
  end
end

--- Client-side LSP commands advertised by `dexrs lsp` codeLens / codeAction.
function M.commands()
  local function jump_and_run(cmd, args)
    if args and args[1] and type(args[1]) == "string" then
      local file = args[1]
      if vim.startswith(file, "file://") then
        file = vim.uri_to_fname(file)
      end
      if vim.api.nvim_buf_get_name(0) ~= file then
        vim.cmd.edit({ args = { vim.fn.fnameescape(file) }, mods = { hide = true } })
      end
      if type(args[2]) == "number" and type(args[3]) == "number" then
        local row = math.min(args[2] + 1, vim.api.nvim_buf_line_count(0))
        vim.api.nvim_win_set_cursor(0, { row, args[3] })
      end
    end
    require("dexrs").run(cmd)
  end

  return {
    ["dexrs.smali"] = function(command) jump_and_run("smali", command.arguments) end,
    ["dexrs.ir"] = function(command) jump_and_run("ir", command.arguments) end,
    ["dexrs.eval"] = function(command) jump_and_run("eval", command.arguments) end,
    ["dexrs.references"] = function(command) jump_and_run("references", command.arguments) end,
    ["dexrs.implementations"] = function(command) jump_and_run("implementations", command.arguments) end,
    ["dexrs.info"] = function(command) jump_and_run("status", command.arguments) end,
  }
end

--- Build the native `vim.lsp.Config` table for `dexrs lsp` (Neovim 0.11+).
function M.config()
  local opts = config.options.lsp or {}
  local dexrs_reload = opts.dexrs_reload ~= false
  local cmd_env = M.cmd_env()
  return {
    cmd = function(dispatchers, cfg)
      local bin = M.dexrs_bin()
      local sock = M.lsp_socket()
      local env = (cfg and cfg.cmd_env) or M.cmd_env()
      local spawn_params = env and { env = env } or nil
      if sock then
        return vim.lsp.rpc.start({ bin, "lsp", "--connect", sock }, dispatchers, spawn_params)
      end
      local argv = { bin, "lsp" }
      if opts.export_all then
        argv[#argv + 1] = "--export-all"
      end
      if cfg and cfg.root_dir and cfg.root_dir ~= "" then
        local root, kind = M.find_root(vim.fs.joinpath(cfg.root_dir, "dummy.java"))
        if kind == "export" then
          vim.list_extend(argv, { "--export", root })
        elseif kind == "unpacked" then
          vim.list_extend(argv, { "--input", root })
          if opts.target and opts.target ~= "" then
            vim.list_extend(argv, { "--target", opts.target })
          end
        end
      end
      return vim.lsp.rpc.start(argv, dispatchers, spawn_params)
    end,
    cmd_env = cmd_env,
    filetypes = { "java", "kotlin" },
    root_dir = function(bufnr, on_dir)
      local name = vim.api.nvim_buf_get_name(bufnr)
      local root, kind = M.find_root(name)
      if not root then return end
      if kind == "cache" then
        local existing = M.get_client(nil, bufnr)
        if existing and existing.root_dir and existing.root_dir ~= "" then
          on_dir(existing.root_dir)
          return
        end
      end
      on_dir(root)
    end,
    init_options = {
      dexrsReload = dexrs_reload,
      inlayHints = opts.inlay_hints ~= false,
      codeLens = opts.code_lens ~= false,
      diagnostics = opts.diagnostics ~= false,
      exportAll = opts.export_all == true,
    },
    settings = {
      dexrs = {
        dexrsReload = dexrs_reload,
        inlayHints = opts.inlay_hints ~= false,
        codeLens = opts.code_lens ~= false,
        diagnostics = opts.diagnostics ~= false,
        exportAll = opts.export_all == true,
      },
    },
    handlers = {
      ["dexrs/buffersReloaded"] = M.on_buffers_reloaded,
    },
    commands = M.commands(),
  }
end

--- Register and enable the native `dexrs` LSP server (Neovim 0.11+).
function M.setup()
  local opts = config.options.lsp
  if not opts or opts.enabled == false then return end
  if not (vim.lsp and vim.lsp.config and vim.lsp.enable) then return end
  if not (vim.lsp.config["dexrs"] and vim.lsp.config["dexrs"].cmd) then
    vim.lsp.config("dexrs", M.config())
  end
  vim.lsp.enable("dexrs")
  configured = true
end

--- Recursively replace Neovim's `vim.NIL` userdata sentinel with plain Lua `nil`
--- so LSP JSON responses with `null` fields never crash string concatenation or arithmetic.
---@param v any
---@return any
local function strip_vim_nil(v)
  if v == vim.NIL then return nil end
  if type(v) == "table" then
    for k, val in pairs(v) do
      if val == vim.NIL then
        v[k] = nil
      elseif type(val) == "table" then
        strip_vim_nil(val)
      end
    end
  end
  return v
end

--- Send any LSP request to an active `dexrs` client.
--- Automatically injects `projectId = active_project_id` on project-scoped `dexrs/*` requests
--- unless `textDocument`, `projectId`, or `project_id` is already supplied.
---@param root? string
---@param method string
---@param params? table
---@param cb fun(result: any, err?: string)
---@param buf? integer
---@return boolean
function M.request(root, method, params, cb, buf)
  local c = M.get_client(root, buf)
  if not c then
    if cb then cb(nil, "No active dexrs LSP client (use :Dexrs open <apk>)") end
    return false
  end
  local req_params = params and vim.deepcopy(params) or {}
  if
    type(method) == "string"
    and vim.startswith(method, "dexrs/")
    and method ~= "dexrs/openProject"
    and method ~= "dexrs/listProjects"
    and req_params.textDocument == nil
    and req_params.projectId == nil
    and req_params.project_id == nil
    and active_project_id ~= nil
  then
    req_params.projectId = active_project_id
  end
  c:request(method, req_params, function(err, result)
    if err then
      if cb then cb(nil, err.message or tostring(err)) end
    else
      if cb then cb(strip_vim_nil(result), nil) end
    end
  end)
  return true
end

--- Fetch all open projects from `dexrs lsp`, refresh cached summaries, keep `active_project_id`
--- valid (auto-clearing if none remain, or auto-selecting the first open project if none is set),
--- and invoke `cb(projects, err)`.
---@param cb? fun(projects: table[]?, err?: string)
---@return boolean
function M.list_projects(cb)
  if not M.get_client(nil, nil) then
    reset_project_state()
  end
  return M.request(nil, "dexrs/listProjects", {}, function(res, err)
    if err then
      if cb then cb(nil, err) end
      return
    end
    local projects = (type(res) == "table" and type(res.projects) == "table") and res.projects or {}
    sync_known_projects(projects)
    if cb then cb(projects, nil) end
  end)
end

--- Close a single open project by `projectId` and refresh cached project state so the active
--- default smoothly switches to the next open project (or `nil` if none remain).
---@param pid string
---@param cb? fun(res: table?, err?: string)
---@return boolean
function M.close_project(pid, cb)
  if type(pid) ~= "string" or pid == "" then
    if cb then cb(nil, "projectId is required") end
    return false
  end
  return M.request(nil, "dexrs/closeProject", { projectId = pid }, function(res, err)
    if err then
      if cb then cb(nil, err) end
      return
    end
    known_projects_by_id[pid] = nil
    for i = #known_projects, 1, -1 do
      if project_id_of(known_projects[i]) == pid then
        table.remove(known_projects, i)
      end
    end
    if active_project_id == pid then
      active_project_id = nil
      active_project_summary = nil
    end
    M.list_projects(function()
      if cb then cb(res, nil) end
    end)
  end)
end

--- Close every currently open project in sequence and clear active project state.
---@param cb? fun(count: integer, err?: string)
---@return boolean
function M.close_all_projects(cb)
  return M.list_projects(function(projects, err)
    if err then
      if cb then cb(0, err) end
      return
    end
    local ids = {}
    for _, p in ipairs(projects or {}) do
      local pid = project_id_of(p)
      if pid then ids[#ids + 1] = pid end
    end
    if #ids == 0 then
      reset_project_state()
      if cb then cb(0, nil) end
      return
    end
    local closed_count = 0
    local first_err = nil
    local function step(idx)
      if idx > #ids then
        reset_project_state()
        M.list_projects(function()
          if cb then cb(closed_count, first_err) end
        end)
        return
      end
      M.request(nil, "dexrs/closeProject", { projectId = ids[idx] }, function(_, cerr)
        if cerr then
          first_err = first_err or cerr
        else
          closed_count = closed_count + 1
        end
        step(idx + 1)
      end)
    end
    step(1)
  end)
end

--- Helper: set active project and optionally run `dexrs/importMappings` after project open
--- succeeds, then invoke `cb`.
---@param client vim.lsp.Client
---@param summary table?
---@param mapping_file? string
---@param cb? fun(summary: table?, err?: string)
local function finish_open(client, summary, mapping_file, cb)
  if type(summary) == "table" then
    local pid = project_id_of(summary)
    if pid then
      M.set_active_project(pid, summary)
    end
  end
  local map_raw = type(mapping_file) == "string" and vim.trim(mapping_file) or ""
  if map_raw == "" then
    if cb then cb(summary, nil) end
    return
  end

  local map_path = util.absolute(map_raw)
  local req_params = { path = map_path }
  if type(summary) == "table" then
    local pid = summary.projectId or summary.id
    if type(pid) == "string" and pid ~= "" then
      req_params.projectId = pid
    end
  end

  client:request("dexrs/importMappings", req_params, function(merr, mres)
    if merr then
      local msg = merr.message or tostring(merr)
      if type(summary) == "table" then
        summary.mappingImportError = msg
      end
      util.notify(
        "dexrs: mapping import failed (" .. vim.fs.basename(map_path) .. "): " .. msg,
        vim.log.levels.ERROR
      )
    else
      local clean_m = strip_vim_nil(mres)
      local r = (clean_m and clean_m.report) or {}
      if type(summary) == "table" then
        summary.importedMappings = r
      end
      util.notify(string.format(
        "Imported %s mappings (%s): %d classes, %d fields, %d methods (skipped %d)",
        r.format or "auto",
        vim.fs.basename(map_path),
        r.classes_applied or 0,
        r.fields_applied or 0,
        r.methods_applied or 0,
        r.skipped_invalid or 0
      ))
    end
    if cb then cb(summary, nil) end
  end)
end

--- Open an APK/DEX/unpacked dir directly in native `dexrs lsp` (zero-export), starting a
--- client if none is running yet.
---@param path string
---@param opts? { target?: string, verify?: string, rename_short?: boolean, no_tidy?: boolean, compose_plain?: boolean, export_all?: boolean, plugins?: string[], plugin_options?: table<string, string>, project_file?: string, mapping_file?: string }
---@param cb? fun(summary: table?, err?: string)
function M.open_project(path, opts, cb)
  opts = opts or {}
  local abs = util.absolute(path)
  local target = opts.target or (config.options.lsp and config.options.lsp.target) or "kotlin"
  local verify = (type(opts.verify) == "string" and opts.verify ~= "" and opts.verify ~= "default") and opts.verify or nil
  local rename_short = opts.rename_short == true
  local no_tidy = opts.no_tidy == true
  local compose_plain = (target == "kotlin") and (opts.compose_plain == true) or false
  local export_all = opts.export_all
  if export_all == nil then
    export_all = config.options.lsp and config.options.lsp.export_all == true
  end
  local plugins = (type(opts.plugins) == "table" and #opts.plugins > 0) and opts.plugins or nil
  local plugin_options = (type(opts.plugin_options) == "table" and next(opts.plugin_options) ~= nil)
      and opts.plugin_options
    or nil
  local project_file = (type(opts.project_file) == "string" and vim.trim(opts.project_file) ~= "")
      and util.absolute(vim.trim(opts.project_file))
    or nil
  local mapping_file = (type(opts.mapping_file) == "string" and vim.trim(opts.mapping_file) ~= "")
      and vim.trim(opts.mapping_file)
    or nil

  local open_params = {
    path = abs,
    target = target,
    verify = verify,
    renameShort = rename_short or nil,
    noTidy = no_tidy or nil,
    composePlain = compose_plain or nil,
    exportAll = export_all or nil,
    plugins = plugins,
    pluginOptions = plugin_options,
    projectFile = project_file,
  }

  local existing = M.get_client(nil, 0)
  if existing then
    existing:request("dexrs/openProject", open_params, function(err, res)
      if err then
        if cb then cb(nil, err.message or tostring(err)) end
      else
        finish_open(existing, strip_vim_nil(res), mapping_file, cb)
      end
    end)
    return
  end

  local bin = M.dexrs_bin()
  local sock = M.lsp_socket()
  local lsp_opts = config.options.lsp or {}
  local cmd = sock and { bin, "lsp", "--connect", sock } or { bin, "lsp" }

  -- Keep init_options and settings.dexrs strictly to runtime LSP settings;
  -- project-open parameters are sent explicitly via `dexrs/openProject` in `on_init`.
  local runtime_settings = {
    dexrsReload = lsp_opts.dexrs_reload ~= false,
    inlayHints = lsp_opts.inlay_hints ~= false,
    codeLens = lsp_opts.code_lens ~= false,
    diagnostics = lsp_opts.diagnostics ~= false,
    exportAll = lsp_opts.export_all == true,
  }

  local settled = false
  local function done(summary, err)
    if settled then return end
    settled = true
    if cb then cb(summary, err) end
  end

  local client_id = vim.lsp.start({
    name = "dexrs",
    cmd = cmd,
    cmd_env = M.cmd_env(),
    root_dir = vim.fn.isdirectory(abs) == 1 and abs or vim.fs.dirname(abs),
    init_options = vim.deepcopy(runtime_settings),
    settings = { dexrs = vim.deepcopy(runtime_settings) },
    handlers = { ["dexrs/buffersReloaded"] = M.on_buffers_reloaded },
    commands = M.commands(),
    on_init = function(client)
      vim.schedule(function()
        if settled then return end
        local ok_req = client:request("dexrs/openProject", open_params, function(err, res)
          if settled then return end
          if err then
            done(nil, err.message or tostring(err))
          else
            finish_open(client, strip_vim_nil(res), mapping_file, done)
          end
        end)
        if not ok_req then
          done(nil, "dexrs lsp client closed before `dexrs/openProject` could be sent")
        end
      end)
    end,
    on_exit = function(code, signal)
      vim.schedule(function()
        if #vim.lsp.get_clients({ name = "dexrs" }) == 0 then
          reset_project_state()
        end
        if not settled then
          done(nil, string.format("dexrs lsp exited with code %s (signal %s)", tostring(code), tostring(signal)))
        end
      end)
    end,
  }, { attach = false })
  if not client_id then
    done(nil, "Failed to start `dexrs lsp` (" .. bin .. ")")
  end
end

--- Reload project on active client (re-checks input mtime/SHA-256 and syncs `.dexrs-project.json`).
---@param root? string
---@param cb? fun(result: any, err?: string)
---@param pid? string
function M.reload_project(root, cb, pid)
  local params = {}
  if type(pid) == "string" and pid ~= "" then
    params.projectId = pid
  end
  return M.request(root, "dexrs/reloadProject", params, function(res, err)
    if not err and type(res) == "table" then
      local rpid = project_id_of(res)
      if rpid then
        upsert_known_project(rpid, res)
        if active_project_id == rpid then
          active_project_summary = res
        end
      end
    end
    if cb then cb(res, err) end
  end)
end

function M.is_configured()
  return configured
end

return M

local config = require("dexrs.config")
local util = require("dexrs.util")
local M = {}
local sessions = {}
local build_waiters

local function executable(cb)
  local bin = config.nav_bin()
  if vim.fn.executable(bin) == 1 then
    cb(bin)
    return
  end
  if config.options.nav then
    cb(nil, "navigator is not executable: " .. bin)
    return
  end
  if build_waiters then
    table.insert(build_waiters, cb)
    return
  end
  build_waiters = { cb }
  vim.fn.mkdir(vim.fs.dirname(bin), "p")
  local progress = util.progress("dexrs-nav build")
  progress("Building the Go helper")
  local timer = assert(vim.uv.new_timer())
  local started = vim.uv.hrtime()
  timer:start(4000, 4000, vim.schedule_wrap(function()
    if not timer:is_closing() then
      progress(("Building the Go helper (%ds)"):format((vim.uv.hrtime() - started) / 1e9))
    end
  end))
  util.system({ "go", "build", "-o", bin, "./cmd/dexrs-nav" }, {
    cwd = vim.fs.joinpath(config.plugin_root(), "indexer"),
    env = vim.tbl_extend("force", vim.fn.environ(), { GOTOOLCHAIN = "local", GOPROXY = "off" }),
  }, function(result)
    timer:close()
    local ok = result.code == 0
    progress(ok and "Helper built" or "Build failed", ok and "success" or "failed", ok and 100 or nil)
    local waiters = build_waiters
    build_waiters = nil
    for _, waiter in ipairs(waiters) do
      if ok then
        waiter(bin)
      else
        waiter(nil, util.error(result, "could not build dexrs-nav"))
      end
    end
  end)
end

M.ensure_binary = executable

local function stamp(path)
  local st = vim.uv.fs_stat(path)
  return st and table.concat({ st.ino, st.size, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec }, ":") or "-"
end

local function fingerprint(root, input)
  return stamp(vim.fs.joinpath(root, "report.json")) .. "/"
    .. stamp(vim.fs.joinpath(root, "nav.jsonl")) .. "/"
    .. stamp(vim.fs.joinpath(root, ".dexrs-nvim", "input")) .. "/"
    .. (input and stamp(input) or "-")
end

local function finish(s, err)
  if sessions[s.root] ~= s then
    return
  end
  sessions[s.root] = nil
  if s.index_progress then
    s.index_progress("Index failed", "failed")
  end
  for _, cb in ipairs(s.waiters) do
    cb(nil, err)
  end
  for _, cb in pairs(s.pending) do
    cb(nil, err)
  end
end

local function receive(s, line)
  if sessions[s.root] ~= s then
    return
  end
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= "table" then
    finish(s, "invalid response from dexrs-nav; rebuild the helper")
    if s.proc then
      s.proc:kill(15)
    end
    return
  end
  if msg.event == "ready" then
    s.meta = msg.meta
    s.fingerprint = fingerprint(s.root, s.meta.input ~= "" and s.meta.input or nil)
    if s.index_progress then
      s.index_progress(("Indexed %d units"):format(s.meta.files), "success", 100)
      s.index_progress = nil
    end
    local waiters = s.waiters
    s.waiters = {}
    for _, cb in ipairs(waiters) do
      cb(s)
    end
  elseif msg.event == "progress" then
    s.index_progress = s.index_progress or util.progress("dexrs index")
    s.index_progress("Indexing: " .. msg.phase, "running",
      (msg.phase == "maps" or msg.phase == "nav") and msg.total > 0 and math.floor(100 * msg.done / msg.total) or nil)
    if s.on_progress then
      pcall(s.on_progress, msg)
    end
  elseif msg.event == "error" then
    s.error = msg.error
  elseif s.pending[msg.id] then
    local cb = s.pending[msg.id]
    s.pending[msg.id] = nil
    cb(msg.result, msg.error)
  end
end

local function retire(s)
  sessions[s.root] = nil
  if s.proc then
    s.proc:write(nil) -- finish outstanding read-only operations; exit after stdin closes
  end
  for _, cb in pairs(s.pending) do
    vim.schedule(function() cb(nil, "index changed; retry the request") end)
  end
end

function M.ensure(root, cb, opts)
  opts = opts or {}
  local s = sessions[root]
  if s then
    if not s.meta then
      if opts.force or (opts.input and opts.input ~= s.input) then
        cb(nil, "the index is starting; retry once it is ready")
      else
        table.insert(s.waiters, cb)
      end
      return
    end
    local input = s.meta.input ~= "" and s.meta.input or nil
    if not opts.force and (not opts.input or opts.input == input) and s.fingerprint == fingerprint(root, input) then
      cb(s)
      return
    end
    retire(s)
  end
  s = { root = root, input = opts.input, waiters = { cb }, pending = {}, id = 0, on_progress = opts.on_progress }
  sessions[root] = s
  executable(function(bin, err)
    if sessions[root] ~= s then
      return
    end
    if not bin then
      finish(s, err)
      return
    end
    s.bin = bin
    local args = { bin, "serve", "-export", root }
    if opts.input then
      vim.list_extend(args, { "-input", opts.input })
    end
    if opts.force then
      table.insert(args, "-force")
    end
    s.proc = util.system(args, {
      stdin = true,
      stdout = util.lines(function(line)
        vim.schedule(function() receive(s, line) end)
      end),
    }, function(result)
      finish(s, s.error or util.error(result, "dexrs-nav stopped"))
    end)
  end)
end

local lsp_methods = {
  status = "dexrs/status",
  outline = "dexrs/outline",
  info = "dexrs/info",
  smali_target = "dexrs/smaliTarget",
  smali_locate = "dexrs/smaliLocate",
  from_smali = "dexrs/fromSmali",
  fallbacks = "dexrs/fallbacks",
  report = "dexrs/report",
}

function M.request(root, req, cb, opts)
  -- Prefer the attached `dexrs` LSP client when available so one process serves everything.
  if (not opts or (not opts.force and not opts.input)) and not sessions[root] then
    local lsp_method = lsp_methods[req.op]
    if req.op == "references" and req.include_supers then
      lsp_method = "dexrs/referencesSupers"
    end
    if lsp_method then
      local ok_lsp, lsp = pcall(require, "dexrs.lsp")
      if ok_lsp and lsp.request(root, lsp_method, req, cb) then
        return
      end
    end
  end
  M.ensure(root, function(s, err)
    if not s then
      cb(nil, err)
      return
    end
    s.id = s.id + 1
    req = vim.tbl_extend("force", req, { id = s.id })
    s.pending[s.id] = cb
    local ok, write_err = pcall(s.proc.write, s.proc, vim.json.encode(req) .. "\n")
    if not ok then
      s.pending[s.id] = nil
      cb(nil, tostring(write_err))
    end
  end, opts)
end

function M.stop()
  for root, s in pairs(sessions) do
    sessions[root] = nil
    if s.proc then
      pcall(s.proc.kill, s.proc, 15)
    end
  end
end

return M

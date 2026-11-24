local config = require("dexrs.config")
local context = require("dexrs.context")
local client = require("dexrs.client")
local util = require("dexrs.util")
local uv = vim.uv
local M = {}
local views, dirs = {}, {}

function M.stop()
  dirs, views = {}, {}
end

-- The smali cache: <export>/.dexrs-nvim/smali/<key>/, where key hashes what the index was
-- built from (report.json's SHA-256 and the input's path, size and mtime). A new key
-- replaces the older directories, so the cache survives sessions but never goes stale.
local function cache_dir(root, meta)
  local key = vim.fn.sha256(table.concat({
    "offsets-v1", meta.report_sha256 or "", meta.input or "", tostring(meta.input_size), tostring(meta.input_mtime),
  }, "\0")):sub(1, 16)
  local id = root .. "\0" .. key
  if dirs[id] then return dirs[id] end
  local base = vim.fs.joinpath(root, ".dexrs-nvim", "smali")
  for name, kind in vim.fs.dir(base) do
    if kind == "directory" and name ~= key then vim.fn.delete(vim.fs.joinpath(base, name), "rf") end
  end
  local dir = vim.fs.joinpath(base, key)
  vim.fn.mkdir(dir, "p")
  dirs[id] = dir
  return dir
end

local function warn(err)
  util.notify(err, vim.log.levels.WARN)
end

local function show(ctx, path, text, class, line)
  if not context.current(ctx) then return end
  local buf = views[path]
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(false, true)
    views[path] = buf
    vim.api.nvim_buf_set_name(buf, path)
    vim.bo[buf].buftype, vim.bo[buf].bufhidden = "nofile", "hide"
    -- Lines come from stdout, not from :edit (no swap file or modelines).
    local lines = vim.split(text, "\n", { plain = true })
    if lines[#lines] == "" then lines[#lines] = nil end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable, vim.bo[buf].readonly = false, true
    vim.b[buf].dexrs_smali = { root = ctx.root, path = path, class = class }
    vim.bo[buf].filetype = "smali"
    require("dexrs").attach(buf)
  end
  context.jump({ lnum = line }, buf)
end

function M.toggle(ctx)
  local function callback(fn)
    return function(result, err)
      if not context.current(ctx) then return end
      if not result then return warn(err) end
      fn(result)
    end
  end
  if ctx.smali then
    client.request(ctx.root, { op = "from_smali", smali = ctx.smali.path, line = ctx.request.line }, callback(function(r)
      if r.note and r.note ~= "" then warn(r.note) end
      if r.locations and r.locations[1] then context.jump(r.locations[1]) end
    end))
    return
  end
  client.request(ctx.root, vim.tbl_extend("force", ctx.request, { op = "smali_target" }), callback(function(target)
    client.ensure(ctx.root, callback(function(s)
      local dir = cache_dir(ctx.root, s.meta)
      local name = (target.class:match("([^/;]+);$") or "class"):gsub("[^%w_$.-]", "_"):sub(1, 80)
      local path = vim.fs.joinpath(dir, name .. "-" .. vim.fn.sha256(target.class):sub(1, 16) .. ".smali")
      local function locate(text)
        if not context.current(ctx) then return end
        if target.method == nil then return show(ctx, path, text, target.class, 1) end
        client.request(ctx.root, { op = "smali_locate", method = target.method, cu = target.cu, smali = path }, callback(function(r)
          if r.note then warn(r.note) end
          show(ctx, path, text, target.class, r.lnum)
        end))
      end
      if views[path] and vim.api.nvim_buf_is_valid(views[path]) then return locate() end
      if uv.fs_stat(path) then
        -- Cached from an earlier session for the same index.
        return uv.fs_open(path, "r", 384, function(open_err, fd)
          if open_err then return vim.schedule(function() warn(open_err) end) end
          uv.fs_fstat(fd, function(_, st)
            uv.fs_read(fd, st and st.size or 0, 0, function(read_err, data)
              uv.fs_close(fd)
              vim.schedule(function()
                if read_err or not data then return warn(read_err or "cannot read " .. path) end
                locate(data)
              end)
            end)
          end)
        end)
      end
      util.system({ config.options.dexrs, "disasm", "--offsets", "--class", target.class, s.meta.input }, { text = true }, callback(function(r)
        if r.code ~= 0 then return warn(util.error(r, "disassembly failed")) end
        -- The Go helper reads the `# @0x<hex>` offset tags emitted by `dexrs disasm --offsets`.
        uv.fs_open(path, "w", 384, function(open_err, fd)
          if open_err then return vim.schedule(function() warn(open_err) end) end
          uv.fs_write(fd, r.stdout, 0, function(write_err, written)
            uv.fs_close(fd, function(close_err)
              vim.schedule(function()
                if write_err or close_err or written ~= #r.stdout then
                  return warn(write_err or close_err or "short write to smali cache")
                end
                locate(r.stdout)
              end)
            end)
          end)
        end)
      end))
    end))
  end))
end

return M

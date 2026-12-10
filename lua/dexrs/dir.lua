-- Directory & artifact detection for dex-rs exports and unpacked APK directories.
local config = require("dexrs.config")
local util = require("dexrs.util")
local uv = vim.uv
local M = {}

local export_cache = {} ---@type table<string, boolean>

--- Whether `dir` holds a report.json written by dex-rs ("tool": "dex-rs ...").
function M.is_export(dir)
  if not dir or dir == "" then return false end
  local known = export_cache[dir]
  if known ~= nil then return known end
  local ok = false
  local fd = uv.fs_open(vim.fs.joinpath(dir, "report.json"), "r", 420)
  if fd then
    local head = uv.fs_read(fd, 512, 0) or ""
    uv.fs_close(fd)
    ok = head:find('"tool"%s*:%s*"dex%-rs') ~= nil
  end
  if ok then export_cache[dir] = true end
  return ok
end

--- Clear cached export root detection (e.g. after deleting an old export).
function M.invalidate(dir)
  if dir then
    export_cache[dir] = nil
  else
    export_cache = {}
  end
end

--- Walk up from `path` to find the nearest ancestor holding a dex-rs report.json.
function M.find_export_root(path)
  if not path or path == "" then return nil end
  local abs = util.absolute(path)
  local st = uv.fs_stat(abs)
  local dir = (st and st.type == "directory") and abs or vim.fs.dirname(abs)
  while dir do
    if M.is_export(dir) then return dir end
    local parent = vim.fs.dirname(dir)
    if parent == dir then break end
    dir = parent
  end
end

--- Whether a filename matches Android's classes.dex / classesN.dex pattern.
local function classes_dex_number(name)
  if name == "classes.dex" then return 1 end
  local n = name:match("^classes([1-9]%d*)%.dex$")
  if n then
    local num = tonumber(n)
    if num and num >= 2 then return num end
  end
end

--- Find classes*.dex files inside `dir` in ART/dex-rs load order.
--- Top-level classes*.dex win over nested ones (mirrors dexrs-container).
function M.find_dex_files(dir)
  local top, nested = {}, {}
  local function scan(cur, depth)
    local handle = uv.fs_scandir(cur)
    if not handle then return end
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then break end
      local full = vim.fs.joinpath(cur, name)
      if kind == "directory" then
        if depth < 2 and not vim.startswith(name, ".") and not vim.endswith(name, ".dexrs") then
          scan(full, depth + 1)
        end
      elseif kind == "file" or kind == "link" then
        local num = classes_dex_number(name)
        if num then
          local entry = { dir = depth == 0 and "" or cur, num = num, path = full, name = name }
          if depth == 0 then
            top[#top + 1] = entry
          else
            nested[#nested + 1] = entry
          end
        end
      end
    end
  end
  scan(dir, 0)
  local list = #top > 0 and top or nested
  table.sort(list, function(a, b)
    if a.dir ~= b.dir then return a.dir < b.dir end
    return a.num < b.num
  end)
  return vim.tbl_map(function(e) return e.path end, list)
end

--- Find *.apk files directly inside `dir` (putting base.apk first when present).
function M.find_apks(dir)
  local apks = {}
  local base_apk
  local handle = uv.fs_scandir(dir)
  if not handle then return apks, nil end
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then break end
    if (kind == "file" or kind == "link") and name:lower():match("%.apk$") then
      local full = vim.fs.joinpath(dir, name)
      if name == "base.apk" then
        base_apk = full
      else
        apks[#apks + 1] = full
      end
    end
  end
  table.sort(apks)
  if base_apk then table.insert(apks, 1, base_apk) end
  return apks, base_apk
end

--- Read minSdkVersion from apktool.yml in an unpacked APK directory, if present.
function M.read_apktool_min_sdk(dir)
  local path = vim.fs.joinpath(dir, "apktool.yml")
  local fd = io.open(path, "r")
  if not fd then return nil end
  local text = fd:read("*a") or ""
  fd:close()
  local sdk = text:match("minSdkVersion:%s*['\"]?(%d+)['\"]?")
  return sdk and tonumber(sdk) or nil
end

--- Latest mtime across a file or a list of files.
local function latest_mtime(paths)
  local max_sec = 0
  for _, p in ipairs(paths) do
    local st = uv.fs_stat(p)
    if st and st.mtime and st.mtime.sec > max_sec then
      max_sec = st.mtime.sec
    end
  end
  return max_sec
end

--- Inspect an existing export directory relative to source files.
function M.existing_export(export_dir, source_paths)
  local report = vim.fs.joinpath(export_dir, "report.json")
  local rst = uv.fs_stat(report)
  if not rst then return nil end
  local ours = M.is_export(export_dir)
  local src_mtime = latest_mtime(source_paths or {})
  return {
    dir = export_dir,
    ours = ours,
    fresh = ours and (src_mtime == 0 or rst.mtime.sec >= src_mtime),
    mtime = rst.mtime.sec,
  }
end

--- Find an existing child export inside an unpacked directory (e.g. .dexrs/, dexrs/, *.dexrs/).
function M.find_child_export(dir)
  local candidates = {
    vim.fs.joinpath(dir, ".dexrs"),
    vim.fs.joinpath(dir, "dexrs"),
    dir .. config.options.open_suffix,
  }
  for _, c in ipairs(candidates) do
    if M.is_export(c) then return c end
  end
  local handle = uv.fs_scandir(dir)
  if handle then
    local found = {}
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then break end
      if kind == "directory" and vim.endswith(name, config.options.open_suffix) then
        local c = vim.fs.joinpath(dir, name)
        if M.is_export(c) then found[#found + 1] = c end
      end
    end
    table.sort(found)
    if found[1] then return found[1] end
  end
  return nil
end

--- Auto-discover the associated APK/DEX/unpacked-dir input for a dex-rs export root.
function M.auto_input(root)
  -- 1. Recorded input file
  local inp_file = vim.fs.joinpath(root, ".dexrs-nvim", "input")
  if vim.fn.filereadable(inp_file) == 1 then
    local lines = vim.fn.readfile(inp_file, "", 1)
    if lines[1] and vim.trim(lines[1]) ~= "" and uv.fs_stat(vim.trim(lines[1])) then
      return vim.trim(lines[1])
    end
  end
  -- 2. Packed source.apk inside .dexrs-nvim/
  local packed = vim.fs.joinpath(root, ".dexrs-nvim", "source.apk")
  if uv.fs_stat(packed) then return packed end
  -- 3. Sibling file/dir when root ends with open_suffix (.dexrs)
  local suffix = config.options.open_suffix or ".dexrs"
  if vim.endswith(root, suffix) then
    local sib = root:sub(1, #root - #suffix)
    if uv.fs_stat(sib) then return sib end
  end
  -- 4. Parent dir when root is <unpacked>/.dexrs or <unpacked>/dexrs
  local base = vim.fs.basename(root)
  if base == ".dexrs" or base == "dexrs" or base == ".dexrs-out" then
    local parent = vim.fs.dirname(root)
    local dexes = M.find_dex_files(parent)
    if #dexes > 0 then return parent end
    local _, base_apk = M.find_apks(parent)
    if base_apk then return base_apk end
  end
  return nil
end

--- Return the effective directory of buffer `buf` (handles oil://, normal files, dashboard, cwd).
function M.current_dir(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if vim.b[buf].dexrs_dashboard and vim.b[buf].dexrs_dashboard.root then
    return vim.b[buf].dexrs_dashboard.root
  end
  if vim.b[buf].dexrs_smali and vim.b[buf].dexrs_smali.root then
    return vim.b[buf].dexrs_smali.root
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.startswith(name, "oil://") then
    local ok, oil = pcall(require, "oil")
    if ok and oil.get_current_dir then
      local d = oil.get_current_dir(buf)
      if d and d ~= "" then return util.absolute(d) end
    end
    return util.absolute(name:sub(7))
  end
  if name ~= "" and vim.bo[buf].buftype == "" then
    local abs = util.absolute(name)
    local st = uv.fs_stat(abs)
    if st and st.type == "directory" then return abs end
    return vim.fs.dirname(abs)
  end
  return util.absolute(vim.fn.getcwd())
end

--- Classify a path (file or directory) for dex-rs operations.
---@param path string
---@return table? info
function M.classify(path)
  if not path or path == "" then return nil end
  local abs = util.absolute(path)
  local st = uv.fs_stat(abs)
  if not st then return nil end
  local suffix = config.options.open_suffix or ".dexrs"

  if st.type == "file" then
    local low = abs:lower()
    if low:match("%.apk$") or low:match("%.dex$") then
      local export_dir = abs .. suffix
      return {
        kind = low:match("%.apk$") and "apk" or "dex",
        path = abs,
        label = vim.fs.basename(abs),
        export_dir = export_dir,
        existing = M.existing_export(export_dir, { abs }),
      }
    end
    local root = M.find_export_root(abs)
    if root then
      return {
        kind = "export",
        root = root,
        label = vim.fs.basename(root),
        input = M.auto_input(root),
      }
    end
    return nil
  end

  if st.type == "directory" then
    -- 1. Inside or at an existing dex-rs export directory
    local root = M.find_export_root(abs)
    if root then
      return {
        kind = "export",
        root = root,
        label = vim.fs.basename(root),
        input = M.auto_input(root),
      }
    end

    -- 2. Unpacked APK directory containing classes*.dex
    local dex_files = M.find_dex_files(abs)
    if #dex_files > 0 then
      local existing_dir = M.find_child_export(abs)
      local export_dir = existing_dir or vim.fs.joinpath(abs, ".dexrs")
      return {
        kind = "unpacked_dex",
        dir = abs,
        path = abs,
        label = vim.fs.basename(abs),
        dex_files = dex_files,
        export_dir = export_dir,
        existing = M.existing_export(export_dir, dex_files),
        min_sdk = M.read_apktool_min_sdk(abs),
      }
    end

    -- 3. Directory containing base.apk or *.apk files (e.g. pulled split APKs)
    local apks, base_apk = M.find_apks(abs)
    if #apks > 0 then
      local primary = base_apk or apks[1]
      local existing_dir = M.find_child_export(abs) or (primary .. suffix)
      return {
        kind = "split_apk_dir",
        dir = abs,
        path = primary,
        label = vim.fs.basename(abs),
        apks = apks,
        base_apk = base_apk,
        export_dir = existing_dir,
        existing = M.existing_export(existing_dir, { primary }),
      }
    end

    -- 4. Directory holding a child dex-rs export (e.g. parent dir of app.apk.dexrs)
    local child = M.find_child_export(abs)
    if child then
      return {
        kind = "export",
        root = child,
        label = vim.fs.basename(child),
        input = M.auto_input(child),
      }
    end
  end

  return nil
end

return M

-- Split-APK bundle (.xapk / .apks / .apkm) inspector and cached extractor for `dexrs.nvim`.
local util = require("dexrs.util")

local M = {}

local BUNDLE_EXTS = {
  xapk = true,
  apks = true,
  apkm = true,
}

--- Return true when `path` has a split-APK bundle extension (.xapk, .apks, .apkm).
---@param path? string
---@return boolean
function M.is_bundle(path)
  if type(path) ~= "string" or path == "" then return false end
  local ext = path:match("%.([%a%d]+)$")
  return ext ~= nil and BUNDLE_EXTS[ext:lower()] == true
end

--- Validate an archive entry name (rejects absolute paths, `..`, backslashes, control chars).
---@param entry string
---@return string? safe_entry
function M.sanitize_entry(entry)
  if type(entry) ~= "string" or entry == "" then return nil end
  if entry:sub(1, 1) == "/" or entry:find("\\", 1, true) or entry:find("[%z\1-\31\127]") then
    return nil
  end
  for seg in entry:gmatch("[^/]+") do
    if seg == ".." or seg == "." then
      return nil
    end
  end
  return entry
end

--- Escape Info-ZIP `unzip` pattern characters (`[`, `?`, `*`) in an entry name.
---@param entry string
---@return string
local function escape_unzip_glob(entry)
  return (entry:gsub("([%[%*%?])", "\\%1"))
end

--- Deterministic mode-0700 cache directory for a bundle path + size + mtime.
---@param bundle_path string
---@return string? dir, string? err
function M.cache_dir(bundle_path)
  local abs = util.absolute(bundle_path)
  local st = vim.uv.fs_stat(abs)
  if not st or st.type ~= "file" then
    return nil, "Bundle not found: " .. abs
  end
  local mtime_sec = (st.mtime and st.mtime.sec) or 0
  local key = vim.fn.sha256(string.format("%s:%d:%d", abs, st.size or 0, mtime_sec)):sub(1, 16)
  local root = vim.fs.joinpath(vim.fn.stdpath("cache"), "dexrs-xapk")
  local dir = vim.fs.joinpath(root, key)
  vim.fn.mkdir(root, "p", tonumber("700", 8))
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  return dir, nil
end

--- Classify an APK entry inside a bundle as `"base"`, `"split"`, or `"config"`.
---@param entry string
---@param manifest? table
---@return "base"|"split"|"config" kind, string? split_id
local function classify_apk(entry, manifest)
  local base = vim.fs.basename(entry)
  local lower = base:lower()

  if type(manifest) == "table" and type(manifest.split_apks) == "table" then
    for _, sp in ipairs(manifest.split_apks) do
      if type(sp) == "table" and (sp.file == entry or sp.file == base) then
        local sid = type(sp.id) == "string" and sp.id or nil
        if sid == "base" then return "base", sid end
        if sid and (sid:match("^config%.") or sid:match("^split_config%.")) then
          return "config", sid
        end
        return "split", sid
      end
    end
  end

  if lower == "base.apk" or lower == "base-master.apk" or lower == "base-master_2.apk" then
    return "base", "base"
  end
  if type(manifest) == "table" and type(manifest.package_name) == "string" and manifest.package_name ~= "" then
    if base == manifest.package_name .. ".apk" then
      return "base", "base"
    end
  end
  if lower:match("^config%.") or lower:match("^split_config%.") or lower:match("^base%-") then
    return "config", nil
  end
  return "split", nil
end

--- List raw entries of a ZIP bundle using `unzip -Z1` (with `python3` fallback).
---@param abs_bundle string
---@param cb fun(entries?: string[], err?: string)
local function list_zip_entries(abs_bundle, cb)
  local has_unzip = vim.fn.executable("unzip") == 1
  local cmd = has_unzip
      and { "unzip", "-Z1", abs_bundle }
    or {
      "python3",
      "-c",
      "import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1]) as z:\n for n in z.namelist(): print(n)",
      abs_bundle,
    }
  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local detail = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
        return cb(nil, "Failed to read bundle " .. vim.fs.basename(abs_bundle) .. ": " .. detail)
      end
      local out = {}
      for line in (res.stdout or ""):gmatch("[^\r\n]+") do
        local safe = M.sanitize_entry(line)
        if safe then out[#out + 1] = safe end
      end
      cb(out, nil)
    end)
  end)
end

--- Read `manifest.json` from inside the bundle when present.
---@param abs_bundle string
---@param entry string
---@param cb fun(manifest?: table)
local function read_manifest(abs_bundle, entry, cb)
  local has_unzip = vim.fn.executable("unzip") == 1
  local cmd = has_unzip
      and { "unzip", "-p", abs_bundle, escape_unzip_glob(entry) }
    or {
      "python3",
      "-c",
      "import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1]) as z:\n sys.stdout.buffer.write(z.read(sys.argv[2]))",
      abs_bundle,
      entry,
    }
  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 or not res.stdout or res.stdout == "" then
        return cb(nil)
      end
      local ok, decoded = pcall(vim.json.decode, res.stdout)
      if ok and type(decoded) == "table" then
        return cb(decoded)
      end
      cb(nil)
    end)
  end)
end

--- Inspect an `.xapk`/`.apks`/`.apkm` bundle and classify its embedded `.apk` entries.
---@param bundle_path string
---@param cb fun(info?: { path: string, manifest?: table, apks: table[], base?: table, non_config_count: integer, config_count: integer }, err?: string)
function M.inspect(bundle_path, cb)
  local abs = util.absolute(bundle_path)
  local st = vim.uv.fs_stat(abs)
  if not st or st.type ~= "file" then
    return cb(nil, "Bundle not found: " .. abs)
  end

  list_zip_entries(abs, function(entries, err)
    if err or not entries then return cb(nil, err) end

    local manifest_entry = nil
    local raw_apks = {}
    for _, e in ipairs(entries) do
      local lower = e:lower()
      if lower == "manifest.json" then
        manifest_entry = e
      elseif lower:match("%.apk$") then
        raw_apks[#raw_apks + 1] = e
      end
    end

    if #raw_apks == 0 then
      return cb(nil, "No .apk files found inside " .. vim.fs.basename(abs))
    end

    local function finish(manifest)
      local apks = {}
      local base_item = nil
      local non_config_count = 0
      local config_count = 0

      for _, e in ipairs(raw_apks) do
        local kind, split_id = classify_apk(e, manifest)
        local item = {
          entry = e,
          name = vim.fs.basename(e),
          kind = kind,
          split_id = split_id,
        }
        if kind == "base" and not base_item then
          base_item = item
        end
        apks[#apks + 1] = item
      end

      -- If no explicit base was identified, promote the first non-config split (or first APK).
      if not base_item then
        for _, item in ipairs(apks) do
          if item.kind ~= "config" then
            item.kind = "base"
            base_item = item
            break
          end
        end
        if not base_item and apks[1] then
          apks[1].kind = "base"
          base_item = apks[1]
        end
      end

      for _, item in ipairs(apks) do
        if item.kind == "config" then
          config_count = config_count + 1
        else
          non_config_count = non_config_count + 1
        end
      end

      local rank = { base = 0, split = 1, config = 2 }
      table.sort(apks, function(a, b)
        local ra, rb = rank[a.kind] or 9, rank[b.kind] or 9
        if ra ~= rb then return ra < rb end
        return a.entry < b.entry
      end)

      cb({
        path = abs,
        manifest = manifest,
        apks = apks,
        base = base_item,
        non_config_count = non_config_count,
        config_count = config_count,
      }, nil)
    end

    if manifest_entry then
      read_manifest(abs, manifest_entry, finish)
    else
      finish(nil)
    end
  end)
end

--- Extract one validated `.apk` entry into the bundle's content-addressed cache directory.
--- Reuses the cached file immediately when already extracted.
---@param bundle_path string
---@param entry string
---@param cb fun(out_path?: string, err?: string, cached?: boolean)
function M.extract_entry(bundle_path, entry, cb)
  local safe = M.sanitize_entry(entry)
  if not safe then
    return cb(nil, "Refusing unsafe archive entry path: " .. tostring(entry))
  end
  local dir, derr = M.cache_dir(bundle_path)
  if not dir then return cb(nil, derr) end

  local abs = util.absolute(bundle_path)
  -- Preserve uniqueness if two entries in nested dirs share a basename by scoping under a short hash.
  local flat_name = safe:find("/", 1, true) and safe:gsub("/", "__") or safe
  local out_path = vim.fs.joinpath(dir, flat_name)

  local existing = vim.uv.fs_stat(out_path)
  if existing and existing.type == "file" and (existing.size or 0) > 0 then
    return cb(out_path, nil, true)
  end

  local tmp_dir = vim.fs.joinpath(dir, ".extract-" .. vim.fn.sha256(safe):sub(1, 10))
  vim.fn.mkdir(tmp_dir, "p", tonumber("700", 8))

  local has_unzip = vim.fn.executable("unzip") == 1
  local use_unzip = has_unzip and not safe:find("[%[%*%?]")
  local extracted_tmp = vim.fs.joinpath(tmp_dir, vim.fs.basename(safe))

  local cmd
  if use_unzip then
    cmd = { "unzip", "-j", "-o", "-q", abs, safe, "-d", tmp_dir }
  else
    cmd = {
      "python3",
      "-c",
      table.concat({
        "import shutil, sys, zipfile",
        "with zipfile.ZipFile(sys.argv[1]) as z, z.open(sys.argv[2]) as src, open(sys.argv[3], 'wb') as dst:",
        "    shutil.copyfileobj(src, dst, 1024 * 1024)",
      }, "\n"),
      abs,
      safe,
      extracted_tmp,
    }
  end

  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        pcall(vim.fn.delete, tmp_dir, "rf")
        local detail = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
        return cb(nil, "Failed to extract " .. safe .. ": " .. detail)
      end
      local st = vim.uv.fs_stat(extracted_tmp)
      if not st or st.type ~= "file" or (st.size or 0) == 0 then
        pcall(vim.fn.delete, tmp_dir, "rf")
        return cb(nil, "Extracted APK missing or empty: " .. safe)
      end
      local ok_mv, mv_err = vim.uv.fs_rename(extracted_tmp, out_path)
      pcall(vim.fn.delete, tmp_dir, "rf")
      if not ok_mv then
        return cb(nil, "Failed to finalize extracted APK: " .. tostring(mv_err))
      end
      cb(out_path, nil, false)
    end)
  end)
end

--- Open an `.xapk`/`.apks`/`.apkm` bundle, auto-extracting the base APK when unambiguous
--- or presenting a split-APK picker when multiple code splits exist or `opts.pick == true`.
---@param bundle_path string
---@param opts? { pick?: boolean, dispatch?: fun(apk_path: string), on_cancel?: fun(), target_or_opts?: string|table }
function M.open(bundle_path, opts)
  opts = opts or {}
  local open = require("dexrs.open")

  local function dispatch_apk(apk_path)
    if opts.dispatch then
      return opts.dispatch(apk_path)
    end
    if opts.target_or_opts ~= nil then
      return open.open_live(apk_path, opts.target_or_opts)
    end
    return open.open_form(apk_path, {
      on_cancel = opts.on_cancel,
    })
  end

  util.notify("Inspecting bundle " .. vim.fs.basename(bundle_path) .. "...")
  M.inspect(bundle_path, function(info, err)
    if err or not info then
      util.notify(err or ("Failed to inspect " .. bundle_path), vim.log.levels.ERROR)
      if opts.on_cancel then opts.on_cancel() end
      return
    end

    local function extract_and_open(item, extra_note)
      M.extract_entry(info.path, item.entry, function(apk_path, xerr, cached)
        if xerr or not apk_path then
          util.notify(xerr or ("Failed to extract " .. item.entry), vim.log.levels.ERROR)
          if opts.on_cancel then opts.on_cancel() end
          return
        end
        local src = cached and "cached" or "extracted"
        local suffix = extra_note and (" (" .. extra_note .. ")") or ""
        util.notify(string.format("XAPK: %s %s%s", src, item.name, suffix))
        dispatch_apk(apk_path)
      end)
    end

    -- Auto-open base APK when unambiguous (1 APK, or 1 base + config-only splits) unless `pick = true`.
    if not opts.pick and info.base and info.non_config_count <= 1 then
      local note = nil
      if info.config_count > 0 then
        note = string.format("+%d config splits; run :Dexrs xapk to pick another", info.config_count)
      end
      return extract_and_open(info.base, note)
    end

    local pkg_label = (info.manifest and (info.manifest.package_name or info.manifest.name))
      or vim.fs.basename(info.path)
    local choices = {}
    for _, item in ipairs(info.apks) do
      choices[#choices + 1] = {
        kind = "single",
        item = item,
        label = string.format("[%s] %s", item.kind, item.entry),
      }
    end
    if info.non_config_count > 1 then
      choices[#choices + 1] = {
        kind = "all_code",
        label = string.format("[all] Open all %d non-config APKs (multi-project)", info.non_config_count),
      }
    end

    vim.ui.select(choices, {
      prompt = string.format("XAPK splits (%s):", pkg_label),
      format_item = function(c) return c.label end,
    }, function(chosen)
      if not chosen then
        if opts.on_cancel then opts.on_cancel() end
        return
      end
      if chosen.kind == "all_code" then
        local targets = {}
        for _, item in ipairs(info.apks) do
          if item.kind ~= "config" then targets[#targets + 1] = item end
        end
        local default_target = type(opts.target_or_opts) == "string" and opts.target_or_opts
          or (type(opts.target_or_opts) == "table" and opts.target_or_opts.target)
          or (require("dexrs.config").options.lsp and require("dexrs.config").options.lsp.target)
          or "kotlin"
        local i = 1
        local function next_one()
          local it = targets[i]
          if not it then return end
          i = i + 1
          M.extract_entry(info.path, it.entry, function(apk_path, xerr)
            if xerr or not apk_path then
              util.notify(xerr or ("Failed to extract " .. it.entry), vim.log.levels.ERROR)
              return next_one()
            end
            open.open_live(apk_path, opts.target_or_opts or default_target)
            next_one()
          end)
        end
        return next_one()
      end
      extract_and_open(chosen.item)
    end)
  end)
end

return M

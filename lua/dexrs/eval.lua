-- Interactive sandbox method evaluator (`:Dexrs eval` / `:Dexrs script` / `:Dexrs vm-classes`, v0.8.1+).
local config = require("dexrs.config")
local lsp = require("dexrs.lsp")
local util = require("dexrs.util")
local M = {}

local VALID_PRESETS = {
  ["clean-device"] = true,
  ["root-clean"] = true,
  ["telemetry-noop"] = true,
  ["net-offline"] = true,
  ["all-permissions"] = true,
  ["dexguard"] = true,
}

local MAX_VFS_SEED_BYTES = 256 * 1024

local function notify_error(err)
  util.notify(err, vim.log.levels.ERROR)
end

local function warn(msg)
  util.notify(msg, vim.log.levels.WARN)
end

--- Build a concise, buffer-name-safe short label from a full DEX method descriptor.
--- Example: `"Lcom/foo/Bar;->decrypt(I)Ljava/lang/String;"` -> `"Bar.decrypt"`
---@param method string
---@return string
local function short_method_name(method)
  local raw = tostring(method or "method")
  local cls, rest = raw:match("^(.-)%->(.+)$")
  local name
  if cls and rest then
    local simple_cls = cls:gsub("^L", ""):gsub(";$", ""):match("([^/%.]+)$") or cls
    local mname = rest:match("^([^%(]+)") or rest
    name = simple_cls .. "." .. mname
  else
    name = raw
  end
  return (name:gsub("[^%w_%.%-<>]", "_"))
end

--- Return true when a DEX method descriptor declares at least one parameter.
--- Example: `"La/B;->foo()V"` -> false; `"La/B;->foo(I)V"` -> true.
---@param descriptor string
---@return boolean
function M.method_has_params(descriptor)
  if type(descriptor) ~= "string" then return false end
  local params = descriptor:match("%->[^%(]+%(([^%)]*)%)")
  if not params then
    params = descriptor:match("%(([^%)]*)%)")
  end
  return params ~= nil and params ~= ""
end

--- Parse a single scalar token from comma-separated interactive input.
---@param token string
---@return any
local function parse_scalar_token(token)
  local s = vim.trim(token)
  if s == "null" then return vim.NIL end
  if s == "true" then return true end
  if s == "false" then return false end
  -- Quoted string ("..." or '...')
  local first, last = s:sub(1, 1), s:sub(-1)
  if #s >= 2 and first == '"' and last == '"' then
    local ok, decoded = pcall(vim.json.decode, s)
    if ok then return decoded end
    return s:sub(2, -2)
  end
  if #s >= 2 and first == "'" and last == "'" then
    return s:sub(2, -2)
  end
  -- Hex integer (0x... / -0x...)
  local neg, hex = s:match("^(%-?)0[xX](%x+)$")
  if hex then
    local n = tonumber(hex, 16)
    if n then return neg == "-" and -n or n end
  end
  -- Decimal integer or float
  if s:match("^%-?%d+$") or s:match("^%-?%d+%.%d+$") or s:match("^%-?%d+[eE][%+%-]?%d+$") then
    local n = tonumber(s)
    if n ~= nil then return n end
  end
  return s
end

--- Split a comma-separated string while respecting quotes and backslash escapes.
---@param input string
---@return string[]
local function split_csv(input)
  local parts = {}
  local cur = {}
  local quote = nil
  local escape = false
  for i = 1, #input do
    local ch = input:sub(i, i)
    if escape then
      cur[#cur + 1] = ch
      escape = false
    elseif ch == "\\" and quote then
      cur[#cur + 1] = ch
      escape = true
    elseif quote then
      cur[#cur + 1] = ch
      if ch == quote then quote = nil end
    elseif ch == '"' or ch == "'" then
      quote = ch
      cur[#cur + 1] = ch
    elseif ch == "," then
      parts[#parts + 1] = table.concat(cur)
      cur = {}
    else
      cur[#cur + 1] = ch
    end
  end
  parts[#parts + 1] = table.concat(cur)
  return parts
end

--- Parse interactive argument input (empty -> `{}`, JSON array `[...]`, or comma-separated scalars).
---@param input string
---@return table? args, string? err
function M.parse_input_args(input)
  local trimmed = vim.trim(input or "")
  if trimmed == "" then return {}, nil end
  if vim.startswith(trimmed, "[") then
    local ok, decoded = pcall(vim.json.decode, trimmed)
    if not ok then
      return nil, "Invalid JSON args array: " .. tostring(decoded)
    end
    if type(decoded) ~= "table" or not vim.islist(decoded) then
      return nil, "JSON args must be an array (e.g. [1, \"hello\"])"
    end
    return decoded, nil
  end
  local tokens = split_csv(trimmed)
  local out = {}
  for _, tok in ipairs(tokens) do
    out[#out + 1] = parse_scalar_token(tok)
  end
  return out, nil
end

--- Parse a `--mock` flag value into either `{ wildcard = "..." }` or `{ mock = { class, name, descriptor, return } }`.
---@param raw string
---@return table? parsed, string? err
local function parse_mock_flag(raw)
  local eq = raw:find("=", 1, true)
  if not eq then
    return nil, "invalid --mock `" .. raw .. "`: expected `<member>=<val>` or `<pkg.**>=noop`"
  end
  local lhs = vim.trim(raw:sub(1, eq - 1))
  local rhs = vim.trim(raw:sub(eq + 1))
  if lhs == "" then
    return nil, "invalid --mock `" .. raw .. "`: empty target"
  end
  if rhs:lower() == "noop"
    and (lhs:find("*", 1, true)
      or (not lhs:find("->", 1, true) and not lhs:find("(", 1, true) and not lhs:find(":", 1, true)))
  then
    return { wildcard = lhs }, nil
  end

  local cls, rest
  if lhs:find("->", 1, true) then
    cls, rest = lhs:match("^(.-)%->(.+)$")
  else
    local p_idx = lhs:find("(", 1, true)
    local c_idx = lhs:find(":", 1, true)
    local split_idx = p_idx and c_idx and math.min(p_idx, c_idx) or p_idx or c_idx
    if split_idx then
      local prefix = lhs:sub(1, split_idx - 1)
      local suffix = lhs:sub(split_idx)
      local cls_dotted, mname = prefix:match("^(.+)%.([^%.]+)$")
      if cls_dotted and mname and cls_dotted ~= "" and mname ~= "" then
        cls = "L" .. cls_dotted:gsub("%.", "/") .. ";"
        rest = mname .. suffix
      end
    end
  end
  if not cls or not rest then
    return nil, "invalid --mock `" .. raw .. "`: expected `Lcls;->m(D)R=val`, `pkg.Cls.m(D)R=val`, or `pkg.**=noop`"
  end
  local name, desc
  if rest:find("(", 1, true) then
    name, desc = rest:match("^([^%(]+)(%(.+)$")
  elseif rest:find(":", 1, true) then
    name, desc = rest:match("^([^:]+):(.+)$")
  end
  if not name or not desc or name == "" or desc == "" then
    return nil, "invalid --mock `" .. raw .. "`: missing method/field descriptor"
  end
  return {
    mock = {
      class = cls,
      name = name,
      descriptor = desc,
      ["return"] = parse_scalar_token(rhs),
    },
  }, nil
end

--- Parse a `--vfs` flag (`<abs_path>=@<host_file>|missing|<text>`) into `(path, json_value)`.
---@param raw string
---@return string? path, any value, string? err
local function parse_vfs_flag(raw)
  local eq = raw:find("=", 1, true)
  if not eq then
    return nil, nil, "invalid --vfs `" .. raw .. "`: expected `<abs_path>=@<host_file>|missing|<text>`"
  end
  local path = vim.trim(raw:sub(1, eq - 1))
  local val = raw:sub(eq + 1)
  if path == "" or not vim.startswith(path, "/") then
    return nil, nil, "invalid --vfs `" .. raw .. "`: path must start with `/`"
  end
  if val == "missing" then
    return path, vim.NIL, nil
  end
  if vim.startswith(val, "@") then
    local host = util.absolute(vim.fn.expand(val:sub(2)))
    local st = vim.uv.fs_stat(host)
    if not st or st.type ~= "file" then
      return nil, nil, "invalid --vfs `" .. raw .. "`: host file not found: " .. host
    end
    if st.size > MAX_VFS_SEED_BYTES then
      return nil, nil, string.format("invalid --vfs `%s`: host file exceeds %d bytes", raw, MAX_VFS_SEED_BYTES)
    end
    local fd, oerr = vim.uv.fs_open(host, "r", 292)
    if not fd then
      return nil, nil, "invalid --vfs `" .. raw .. "`: cannot open " .. host .. ": " .. tostring(oerr)
    end
    local data, rerr = vim.uv.fs_read(fd, st.size, 0)
    vim.uv.fs_close(fd)
    if rerr or type(data) ~= "string" then
      return nil, nil, "invalid --vfs `" .. raw .. "`: cannot read " .. host .. ": " .. tostring(rerr)
    end
    return path, { base64 = vim.base64.encode(data) }, nil
  end
  return path, val, nil
end

--- Parse `:Dexrs eval` CLI-like arguments & flags.
--- Supported flags:
---   `--trace`, `--program-only`, `--runidbg`, `--device=<preset>`, `--fuel=<N>`, `--no-jdk-helper`,
---   `--preset=<name>` (repeatable), `--pkg=<name>`, `--mock=<spec>` (repeatable), `--vfs=<path=val>` (repeatable)
--- Positional args:
---   `[<method_descriptor>] [<json_opts_or_args_array>]`
---@param raw_args? string[]
---@return { method?: string, opts: table, args_provided: boolean }? parsed, string? err
function M.parse_args(raw_args)
  raw_args = raw_args or {}
  local opts = {}
  local positionals = {}
  local i = 1
  local function take_flag_value(tok, flag)
    local prefix = flag .. "="
    if vim.startswith(tok, prefix) then
      return tok:sub(#prefix + 1), true
    elseif tok == flag then
      i = i + 1
      return raw_args[i], true
    end
    return nil, false
  end
  while i <= #raw_args do
    local tok = raw_args[i]
    local val, matched
    if tok == "--trace" then
      opts.traceCalls = true
    elseif tok == "--program-only" or tok == "--trace-program-only" then
      opts.traceProgramOnly = true
      opts.traceCalls = true
    elseif tok == "--runidbg" then
      opts.useRunidbg = true
    elseif tok == "--no-jdk-helper" then
      opts.useJdkHelper = false
    else
      val, matched = take_flag_value(tok, "--device")
      if matched then
        if not val or val == "" then
          return nil, "--device requires a preset name (pixel8pro|pixel5|s24ultra|xiaomi14)"
        end
        opts.device = val
      else
        val, matched = take_flag_value(tok, "--fuel")
        if matched then
          local n = tonumber(val or "")
          if not n or n < 1 or math.floor(n) ~= n then
            return nil, "--fuel requires a positive integer"
          end
          opts.maxFuel = n
        else
          val, matched = take_flag_value(tok, "--preset")
          if matched then
            local p = vim.trim(val or ""):lower()
            if not VALID_PRESETS[p] then
              return nil, "--preset requires one of: clean-device, root-clean, telemetry-noop, net-offline, all-permissions, dexguard"
            end
            opts.presets = opts.presets or {}
            opts.presets[#opts.presets + 1] = p
          else
            val, matched = take_flag_value(tok, "--pkg")
            if matched then
              if not val or vim.trim(val) == "" then
                return nil, "--pkg requires an Android package name (e.g. com.example.app)"
              end
              opts.packageOverride = vim.trim(val)
            else
              val, matched = take_flag_value(tok, "--mock")
              if matched then
                if not val or val == "" then
                  return nil, "--mock requires `<member>=<val>` or `<pkg.**>=noop`"
                end
                local pm, merr = parse_mock_flag(val)
                if not pm then return nil, merr end
                if pm.wildcard then
                  opts.wildcardMocks = opts.wildcardMocks or {}
                  opts.wildcardMocks[#opts.wildcardMocks + 1] = pm.wildcard
                else
                  opts.mocks = opts.mocks or {}
                  opts.mocks[#opts.mocks + 1] = pm.mock
                end
              else
                val, matched = take_flag_value(tok, "--vfs")
                if matched then
                  if not val or val == "" then
                    return nil, "--vfs requires `<abs_path>=@<host_file>|missing|<text>`"
                  end
                  local vpath, vval, verr = parse_vfs_flag(val)
                  if not vpath then return nil, verr end
                  opts.vfsSeeds = opts.vfsSeeds or {}
                  opts.vfsSeeds[vpath] = vval
                elseif vim.startswith(tok, "--") then
                  return nil, "Unknown :Dexrs eval flag: " .. tok
                else
                  positionals[#positionals + 1] = tok
                end
              end
            end
          end
        end
      end
    end
    i = i + 1
  end

  local method = nil
  local json_raw = nil
  if #positionals > 0 then
    local first = positionals[1]
    if vim.startswith(first, "{") or vim.startswith(first, "[") then
      json_raw = table.concat(positionals, " ")
    else
      method = first
      if #positionals > 1 then
        json_raw = table.concat(positionals, " ", 2)
      end
    end
  end

  local args_provided = false
  if json_raw and vim.trim(json_raw) ~= "" then
    local trimmed = vim.trim(json_raw)
    local ok, decoded = pcall(vim.json.decode, trimmed)
    if not ok then
      return nil, "Invalid JSON in :Dexrs eval: " .. tostring(decoded)
    end
    if vim.startswith(trimmed, "[") then
      if type(decoded) ~= "table" or not vim.islist(decoded) then
        return nil, "JSON arguments must be an array"
      end
      opts.args = decoded
      args_provided = true
    elseif type(decoded) == "table" then
      -- Merge JSON options without clobbering explicit CLI flags unless omitted.
      for k, v in pairs(decoded) do
        if k == "args" then
          opts.args = v
          args_provided = true
        elseif k == "method" and not method then
          method = v
        elseif opts[k] == nil then
          opts[k] = v
        end
      end
    else
      return nil, "JSON options must be a JSON object or argument array"
    end
  end

  return {
    method = method,
    opts = opts,
    args_provided = args_provided,
  }, nil
end

--- Pretty-format a single `dexrs/eval` wire value JSON object or scalar.
---@param v any
---@param depth? integer
---@return string
function M.format_value(v, depth)
  depth = depth or 0
  if v == nil or v == vim.NIL then return "null" end
  if type(v) == "boolean" then return tostring(v) end
  if type(v) == "number" then return tostring(v) end
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) ~= "table" then return tostring(v) end
  if depth > 8 then return "<nested>" end

  local ty = v.type
  if ty == "String" then
    local s = string.format("%q", tostring(v.value or ""))
    if v.truncated then
      s = s .. string.format(" (truncated, length=%s)", tostring(v.length or "?"))
    end
    return s
  elseif ty == "byte[]" then
    local len = v.length or 0
    local hex = tostring(v.hex or "")
    local shown = #hex > 128 and (hex:sub(1, 128) .. "...") or hex
    local suffix = v.truncated and ", truncated" or ""
    return string.format("byte[%s] hex=%s%s", tostring(len), shown, suffix)
  elseif ty == "char[]" then
    local len = v.length or 0
    local s = v.value ~= nil and string.format("%q", tostring(v.value)) or "[]"
    local suffix = v.truncated and " (truncated)" or ""
    return string.format("char[%s] %s%s", tostring(len), s, suffix)
  elseif ty == "char" then
    local cu = v.codeUnit
    if cu ~= nil then
      return string.format("'%s' (0x%04x)", tostring(v.value or ""), tonumber(cu) or 0)
    end
    return string.format("'%s'", tostring(v.value or ""))
  elseif ty == "null" then
    if v.class and v.class ~= "" then
      return string.format("null (%s)", tostring(v.class))
    end
    return "null"
  elseif ty == "Class" then
    return string.format("Class<%s>", tostring(v.value or ""))
  elseif ty == "unknown" then
    return string.format("<unknown: %s>", tostring(v.class or "?"))
  elseif ty == "object" then
    return string.format("object<%s> (%s steps)", tostring(v.class or "?"), tostring(v.steps or 0))
  elseif ty and type(v.values) == "table" then
    local len = v.length or #v.values
    local elems = {}
    local cap = math.min(#v.values, 32)
    for idx = 1, cap do
      elems[idx] = M.format_value(v.values[idx], depth + 1)
    end
    if #v.values > cap or v.truncated then
      elems[#elems + 1] = "..."
    end
    return string.format("%s[%s] [%s]", tostring(ty), tostring(len), table.concat(elems, ", "))
  elseif ty and v.value ~= nil then
    return string.format("%s (%s)", tostring(v.value), tostring(ty))
  end

  return vim.json.encode(v)
end

--- Pure helper: format a `dexrs/eval` result into clean, readable scratch-buffer lines.
--- Supports both the native LSP JSON shape (`fuelUsed`, `threw = { class, message }`, `stackTrace`,
--- `mutatedStatics`, `captured_artifacts`, `missing_env`, `trace`) and snake_case field aliases.
---@param method string
---@param res table
---@return string[]
function M.format_result(method, res)
  res = res or {}
  local status = tostring(res.status or "unknown")
  local fuel = res.fuelUsed
  if fuel == nil then fuel = res.fuel_used end

  local lines = {
    "# dexrs eval",
    "",
    "Method:   " .. tostring(method or ""),
    "Status:   " .. status,
  }
  if fuel ~= nil then
    lines[#lines + 1] = "Fuel:     " .. tostring(fuel)
  end

  if status == "void" then
    lines[#lines + 1] = "Value:    (void)"
  elseif res.value ~= nil and res.value ~= vim.NIL then
    lines[#lines + 1] = "Value:    " .. M.format_value(res.value)
  elseif status == "returned" then
    lines[#lines + 1] = "Value:    null"
  end

  local threw_obj = type(res.threw) == "table" and res.threw or nil
  local threw_class = (threw_obj and threw_obj.class) or res.threw_class
  local threw_msg = (threw_obj and threw_obj.message) or res.threw_message
  if threw_class == vim.NIL then threw_class = nil end
  if threw_msg == vim.NIL then threw_msg = nil end
  if threw_class or threw_msg then
    local detail = tostring(threw_class or "Throwable")
    if threw_msg and tostring(threw_msg) ~= "" then
      detail = detail .. ": " .. tostring(threw_msg)
    end
    lines[#lines + 1] = "Threw:    " .. detail
  end

  local refusal = res.refusal
  if refusal ~= nil and refusal ~= vim.NIL and tostring(refusal) ~= "" then
    lines[#lines + 1] = "Refusal:  " .. tostring(refusal)
  end

  local script_stdout = res.script_stdout or res.scriptStdout
  if type(script_stdout) == "string" and script_stdout ~= "" then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Script Output"
    for _, ln in ipairs(vim.split(script_stdout:gsub("\n$", ""), "\n", { plain = true })) do
      lines[#lines + 1] = "  " .. ln
    end
  end

  local stack_trace = res.stackTrace or res.stack_trace
  if type(stack_trace) == "table" and #stack_trace > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Stack Trace"
    for _, frame in ipairs(stack_trace) do
      lines[#lines + 1] = "  at " .. tostring(frame)
    end
    if res.stackTraceTruncated or res.stack_trace_truncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local mutated = res.mutatedStatics or res.mutated_statics
  if type(mutated) == "table" and #mutated > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Mutated Statics (" .. #mutated .. ")"
    for _, change in ipairs(mutated) do
      lines[#lines + 1] = string.format("  %s = %s", tostring(change.field or "?"), M.format_value(change.value))
    end
    if res.mutatedStaticsTruncated or res.mutated_statics_truncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local artifacts = res.captured_artifacts or res.capturedArtifacts
  if type(artifacts) == "table" and #artifacts > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Captured Artifacts (" .. #artifacts .. ")  [press 'd' to dump]"
    for idx, art in ipairs(artifacts) do
      local kind = tostring(art.kind or "artifact")
      local path = tostring(art.path or "")
      local size = art.size or 0
      local head = tostring(art.head_hex or art.headHex or "")
      local tag = ""
      if type(art.base64) == "string" and art.base64 ~= "" then
        tag = " [inline]"
      elseif art.base64_truncated or art.base64Truncated then
        tag = " [b64 truncated]"
      end
      lines[#lines + 1] = string.format(
        "  [%d] %s %s (%s bytes, head=%s)%s",
        idx,
        kind,
        path,
        tostring(size),
        head,
        tag
      )
    end
    if res.captured_artifacts_truncated or res.capturedArtifactsTruncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local missing = res.missing_env or res.missingEnv
  if type(missing) == "table" and #missing > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Missing Environment (" .. #missing .. ")"
    for _, item in ipairs(missing) do
      local kind = tostring(item.kind or "missing")
      local cls = tostring(item.class or "")
      local name = tostring(item.name or "")
      local desc = tostring(item.descriptor or "")
      local sep = (desc ~= "" and not vim.startswith(desc, "(")) and ":" or ""
      local target = cls ~= "" and string.format("%s->%s%s%s", cls, name, sep, desc) or name
      local caller = (item.caller and item.caller ~= vim.NIL and item.caller ~= "")
        and (" (from " .. tostring(item.caller) .. ")")
        or ""
      local reason = tostring(item.reason or "")
      lines[#lines + 1] = string.format("  [%s] %s%s: %s", kind, target, caller, reason)
      local sug = item.suggested_mock or item.suggest
      if sug and sug ~= vim.NIL and tostring(sug) ~= "" then
        local sug_str = tostring(sug)
        lines[#lines + 1] = "    suggest: " .. sug_str
      end
    end
    if res.missingEnvTruncated or res.missing_env_truncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local trace = res.trace
  if type(trace) == "table" and #trace > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Trace (" .. #trace .. ")"
    for _, entry in ipairs(trace) do
      local depth = tonumber(entry.depth) or 0
      local indent = string.rep("  ", math.min(math.max(depth, 0), 16))
      lines[#lines + 1] = string.format(
        "  %s[%d] %s (%s) %s",
        indent,
        depth,
        tostring(entry.method or ""),
        tostring(entry.args or ""),
        tostring(entry.outcome or "")
      )
    end
  end

  return lines
end

--- Sanitize a captured artifact path into a flat filename safe to write into a chosen directory.
---@param art table
---@param idx integer
---@return string
local function artifact_filename(art, idx)
  local raw = tostring(art.path or "")
  local base = vim.fs.basename(raw):gsub("[^%w%.%-%_]", "_")
  base = base:gsub("^%.+", "")
  if base == "" then
    local ext = (art.kind == "dynamic_dex") and ".dex" or ".bin"
    base = string.format("artifact_%02d%s", idx, ext)
  elseif art.kind == "dynamic_dex" and not base:match("%.dex$") and not base:match("%.apk$") and not base:match("%.jar$") then
    base = base .. ".dex"
  end
  return base
end

--- Decode a single inline base64 artifact and write it to `dir/<filename>`.
---@param art table
---@param idx integer
---@param dir string
---@return string? out_path, string? err
function M.dump_artifact(art, idx, dir)
  if type(art) ~= "table" or type(art.base64) ~= "string" or art.base64 == "" then
    return nil, "Artifact has no inline base64 payload"
  end
  local ok_dec, raw = pcall(vim.base64.decode, art.base64)
  if not ok_dec or type(raw) ~= "string" then
    return nil, "Failed to decode artifact base64: " .. tostring(raw)
  end
  local abs_dir = util.absolute(vim.fn.expand(vim.trim(dir)))
  vim.fn.mkdir(abs_dir, "p")
  local out_path = vim.fs.joinpath(abs_dir, artifact_filename(art, idx))
  local fd, open_err = vim.uv.fs_open(out_path, "w", 384) -- 0600
  if not fd then
    return nil, "Failed to open " .. out_path .. ": " .. tostring(open_err)
  end
  local _, write_err = vim.uv.fs_write(fd, raw, 0)
  vim.uv.fs_close(fd)
  if write_err then
    return nil, "Failed to write " .. out_path .. ": " .. tostring(write_err)
  end
  return out_path, nil
end

--- Interactive prompt to dump one of the inline captured artifacts from an eval result.
---@param artifacts table[]
local function prompt_dump_artifacts(artifacts)
  local dumpable = {}
  for idx, art in ipairs(artifacts or {}) do
    if type(art.base64) == "string" and art.base64 ~= "" then
      dumpable[#dumpable + 1] = { idx = idx, art = art }
    end
  end
  if #dumpable == 0 then
    return warn("No inline base64 artifacts available to dump (payloads >256 KiB require `dexrs eval --dump-artifacts`)")
  end

  local function do_dump(chosen)
    if not chosen then return end
    vim.ui.input({
      prompt = "Dump artifact to directory: ",
      default = "/tmp/opencode",
      completion = "dir",
    }, function(dir)
      if not dir or vim.trim(dir) == "" then return end
      local out_path, err = M.dump_artifact(chosen.art, chosen.idx, dir)
      if err then return notify_error(err) end
      util.notify(string.format("Dumped %s -> %s (%s bytes)", chosen.art.kind or "artifact", out_path, tostring(chosen.art.size or "?")))
      if chosen.art.kind == "dynamic_dex" or (out_path and (out_path:match("%.dex$") or out_path:match("%.apk$"))) then
        vim.ui.select({ "Yes — :Dexrs open " .. vim.fs.basename(out_path), "No" }, {
          prompt = "Open dumped dynamic_dex in dexrs?",
        }, function(choice)
          if choice and vim.startswith(choice, "Yes") then
            require("dexrs.open").open_path(out_path)
          end
        end)
      end
    end)
  end

  if #dumpable == 1 then
    do_dump(dumpable[1])
  else
    vim.ui.select(dumpable, {
      prompt = "Select artifact to dump:",
      format_item = function(item)
        return string.format(
          "[%d] %s %s (%s bytes)",
          item.idx,
          tostring(item.art.kind or "artifact"),
          tostring(item.art.path or ""),
          tostring(item.art.size or 0)
        )
      end,
    }, do_dump)
  end
end

--- Render a `dexrs/eval` result in a scratch buffer (`dexrs://eval/<short_name>`).
---@param method string
---@param res table
---@return integer buf
function M.show_result(method, res)
  local title = "dexrs://eval/" .. short_method_name(method)
  local existing = vim.fn.bufnr(title)
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    pcall(vim.api.nvim_buf_delete, existing, { force = true })
  end

  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, title)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"

  local lines = M.format_result(method, res)
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true

  local artifacts = (res and (res.captured_artifacts or res.capturedArtifacts)) or {}
  vim.b[buf].dexrs_eval_artifacts = artifacts

  vim.keymap.set("n", "q", function()
    if #vim.api.nvim_tabpage_list_wins(0) > 1 then
      pcall(vim.api.nvim_win_close, 0, true)
    else
      pcall(vim.cmd, "bwipeout!")
    end
  end, { buffer = buf, silent = true, nowait = true, desc = "Close dexrs eval view" })

  vim.keymap.set("n", "d", function()
    prompt_dump_artifacts(vim.b[buf].dexrs_eval_artifacts or {})
  end, { buffer = buf, silent = true, nowait = true, desc = "Dump captured dexrs eval artifact" })

  vim.cmd("botright vsplit")
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

--- Best-effort extraction of enclosing method descriptor when cursor is in a Smali scratch buffer.
---@param ctx table
---@return string?
local function method_from_smali_buf(ctx)
  if not (ctx and ctx.smali and ctx.smali.descriptor and ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf)) then
    return nil
  end
  local row = (ctx.pos and ctx.pos[1]) or 1
  local lines = vim.api.nvim_buf_get_lines(ctx.buf, 0, row, false)
  for idx = #lines, 1, -1 do
    local line = lines[idx]
    if line:match("^%s*%.end%s+method") and idx < row then
      return nil
    end
    if line:match("^%s*%.method%s+") then
      local sig = line:match("([^%s]+%([^%)]*%)[^%s]+)%s*$")
      if sig then
        return ctx.smali.descriptor .. "->" .. sig
      end
    end
  end
  return nil
end

--- Execute `dexrs/eval` against the active LSP client and display the formatted result.
---@param ctx table?
---@param method string
---@param opts table
local function execute_eval(ctx, method, opts)
  local params = vim.deepcopy(opts or {})
  params.method = method
  -- Avoid sending empty Lua table `{}` for `args` (Neovim may encode empty tables as JSON `{}`).
  if type(params.args) == "table" and #params.args == 0 then
    params.args = nil
  end

  util.notify("Evaluating " .. short_method_name(method) .. "...")
  lsp.request(ctx and ctx.root, "dexrs/eval", params, function(res, err)
    if err then return notify_error("dexrs/eval failed: " .. tostring(err)) end
    if not res then return warn("Empty dexrs/eval response") end
    M.show_result(method, res)
  end, ctx and ctx.buf)
end

--- Run interactive sandbox evaluation (`:Dexrs eval`).
---@param ctx table?
---@param args? string[]
function M.run(ctx, args)
  local parsed, parse_err = M.parse_args(args)
  if not parsed then
    return notify_error(parse_err)
  end

  local function with_method(desc)
    if not desc or vim.trim(desc) == "" then return end
    desc = vim.trim(desc)
    if not parsed.args_provided and M.method_has_params(desc) then
      vim.ui.input({
        prompt = string.format(
          "Args for %s (JSON array or comma-separated scalars, default []): ",
          short_method_name(desc)
        ),
      }, function(input)
        if input == nil then return end
        local parsed_args, err = M.parse_input_args(input)
        if not parsed_args then return notify_error(err) end
        parsed.opts.args = parsed_args
        execute_eval(ctx, desc, parsed.opts)
      end)
    else
      execute_eval(ctx, desc, parsed.opts)
    end
  end

  local function prompt_method()
    vim.ui.input({
      prompt = "DEX method descriptor (e.g. Lpkg/Cls;->m()V): ",
    }, with_method)
  end

  if parsed.method then
    return with_method(parsed.method)
  end

  -- Try Smali buffer detection first if in a Smali scratch view
  if ctx and ctx.smali then
    local smali_desc = method_from_smali_buf(ctx)
    if smali_desc then
      return with_method(smali_desc)
    end
    return prompt_method()
  end

  -- Query `dexrs/ir` at cursor to resolve the enclosing DEX method descriptor
  if ctx and ctx.file and ctx.uri and ctx.request then
    lsp.request(ctx.root, "dexrs/ir", {
      textDocument = { uri = ctx.uri },
      position = { line = ctx.request.line, character = ctx.request.col },
    }, function(res, err)
      if not err and res and type(res.descriptor) == "string" and res.descriptor ~= "" then
        with_method(res.descriptor)
      else
        prompt_method()
      end
    end, ctx.buf)
  else
    prompt_method()
  end
end

--- Open a read-only scratch split with `q` to close.
---@param title string
---@param lines string[]
---@param ft? string
local function open_text_scratch(title, lines, ft)
  local existing = vim.fn.bufnr(title)
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    pcall(vim.api.nvim_buf_delete, existing, { force = true })
  end
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, title)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  if ft then vim.bo[buf].filetype = ft end
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.keymap.set("n", "q", function()
    if #vim.api.nvim_tabpage_list_wins(0) > 1 then
      pcall(vim.api.nvim_win_close, 0, true)
    else
      pcall(vim.cmd, "bwipeout!")
    end
  end, { buffer = buf, silent = true, nowait = true, desc = "Close dexrs scratch view" })
  vim.cmd("botright vsplit")
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

--- Resolve the active project's APK/DEX input path for CLI-backed commands (`:Dexrs script`).
---@param ctx table?
---@param cb fun(input_path: string?, err: string?)
local function resolve_active_input_path(ctx, cb)
  local ap = lsp.active_project()
  local cached = ap and ap.summary and ap.summary.inputPath
  if type(cached) == "string" and cached ~= "" then
    return cb(cached, nil)
  end
  lsp.request(ctx and ctx.root, "dexrs/status", {}, function(res, err)
    if err then return cb(nil, tostring(err)) end
    local s = (res and res.summary) or res or {}
    local p = s.inputPath or s.input_path
    if type(p) == "string" and p ~= "" then
      cb(p, nil)
    else
      cb(nil, "Active dexrs project has no inputPath; open an APK/DEX first")
    end
  end, ctx and ctx.buf)
end

--- Run a unified single-file JS session script (`dexrs eval <apk> --script <file.js> --json`).
--- Drives shared `tmpfs` VFS, Java/DEX (`dexrs-vm`), and ARM64 native (`runidbg`) together.
---@param ctx table?
---@param args? string[]
function M.run_script(ctx, args)
  args = args or {}
  local script_path = nil
  local extra_flags = {}
  for _, tok in ipairs(args) do
    if not script_path and not vim.startswith(tok, "-") then
      script_path = tok
    else
      extra_flags[#extra_flags + 1] = tok
    end
  end

  local function execute_script(chosen_path)
    if not chosen_path or vim.trim(chosen_path) == "" then return end
    local abs_script = util.absolute(vim.fn.expand(vim.trim(chosen_path)))
    if not vim.uv.fs_stat(abs_script) then
      return notify_error("Script file not found: " .. abs_script)
    end
    resolve_active_input_path(ctx, function(input_path, err)
      if not input_path then return notify_error(err or "No active project") end
      local bin = config.options.dexrs or "dexrs"
      local argv = { bin, "eval", input_path, "--script", abs_script, "--json" }
      for _, fl in ipairs(extra_flags) do
        argv[#argv + 1] = fl
      end
      util.notify("Running dexrs script " .. vim.fs.basename(abs_script) .. "...")
      vim.system(argv, { text = true, env = config.options.env }, vim.schedule_wrap(function(obj)
        local stdout = obj.stdout or ""
        local stderr = obj.stderr or ""
        local ok_dec, decoded = pcall(vim.json.decode, stdout)
        if ok_dec and type(decoded) == "table" then
          M.show_result("script:" .. vim.fs.basename(abs_script), decoded)
          if stderr ~= "" then
            util.notify("dexrs script stderr: " .. vim.trim(stderr):sub(1, 200), vim.log.levels.WARN)
          end
        else
          local lines = {
            "# dexrs script (" .. vim.fs.basename(abs_script) .. ")",
            "",
            "Exit code: " .. tostring(obj.code),
            "Command:   " .. table.concat(argv, " "),
          }
          if stdout ~= "" then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "## stdout"
            vim.list_extend(lines, vim.split(stdout:gsub("\n$", ""), "\n", { plain = true }))
          end
          if stderr ~= "" then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "## stderr"
            vim.list_extend(lines, vim.split(stderr:gsub("\n$", ""), "\n", { plain = true }))
          end
          open_text_scratch("dexrs://script/" .. vim.fs.basename(abs_script), lines, "markdown")
        end
      end))
    end)
  end

  if script_path then
    return execute_script(script_path)
  end
  local cur_name = vim.api.nvim_buf_get_name(0)
  local default_path = (cur_name ~= "" and cur_name:match("%.js$")) and cur_name or ""
  vim.ui.input({
    prompt = "Unified dexrs session script (.js): ",
    default = default_path,
    completion = "file",
  }, execute_script)
end

--- Format a `dexrs unpack --json` result into readable scratch-buffer lines.
---@param res table
---@return string[]
function M.format_unpack_result(res)
  res = res or {}
  local lines = {
    "# dexrs unpack",
    "",
    "Input:        " .. tostring(res.input or ""),
    "Output:       " .. tostring(res.output_dir or ""),
  }
  if res.package_name and res.package_name ~= vim.NIL and res.package_name ~= "" then
    lines[#lines + 1] = "Package:      " .. tostring(res.package_name)
  end
  if res.application_class and res.application_class ~= vim.NIL and res.application_class ~= "" then
    lines[#lines + 1] = "Application:  " .. tostring(res.application_class)
  end
  if res.app_component_factory and res.app_component_factory ~= vim.NIL and res.app_component_factory ~= "" then
    lines[#lines + 1] = "Factory:      " .. tostring(res.app_component_factory)
  end
  lines[#lines + 1] = "Status:       " .. tostring(res.status or "unknown")
  if res.fuel_used ~= nil then
    lines[#lines + 1] = "Fuel:         " .. tostring(res.fuel_used)
  end
  if res.threw_class and res.threw_class ~= vim.NIL then
    local msg = (res.threw_message and res.threw_message ~= vim.NIL and res.threw_message ~= "")
      and (": " .. tostring(res.threw_message)) or ""
    lines[#lines + 1] = "Threw:        " .. tostring(res.threw_class) .. msg
  end
  if res.refusal and res.refusal ~= vim.NIL and res.refusal ~= "" then
    lines[#lines + 1] = "Refusal:      " .. tostring(res.refusal)
  end
  if res.report_path and res.report_path ~= vim.NIL and res.report_path ~= "" then
    lines[#lines + 1] = "Report:       " .. tostring(res.report_path)
  end

  local phases = res.phases
  if type(phases) == "table" and #phases > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Phases (" .. #phases .. ")"
    for _, p in ipairs(phases) do
      local outcome = tostring(p.status or "?")
      if outcome == "refused" and p.refusal and p.refusal ~= vim.NIL then
        outcome = "refused: " .. tostring(p.refusal)
      elseif outcome == "threw" then
        local cls = (p.threw_class and p.threw_class ~= vim.NIL) and tostring(p.threw_class) or "<unknown>"
        local msg = (p.threw_message and p.threw_message ~= vim.NIL and p.threw_message ~= "")
          and (": " .. tostring(p.threw_message)) or ""
        outcome = "threw " .. cls .. msg
      end
      lines[#lines + 1] = string.format(
        "  %s [fuel %s]: %s",
        tostring(p.method or "?"),
        tostring(p.fuel_used or 0),
        outcome
      )
      if type(p.stack_trace) == "table" then
        for _, frame in ipairs(p.stack_trace) do
          lines[#lines + 1] = "    at " .. tostring(frame)
        end
      end
    end
  end

  local dexes = res.recovered_dexes
  if type(dexes) == "table" and #dexes > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Recovered DEXes (" .. #dexes .. ")  [press 'o' to open in dexrs]"
    for _, d in ipairs(dexes) do
      local sha = tostring(d.sha256 or "")
      lines[#lines + 1] = string.format(
        "  [%02d] %s (%s bytes, dex v%s, %s classes, %s methods, sha256=%s..)",
        tonumber(d.index) or 0,
        tostring(d.dumped_path or d.path or ""),
        tostring(d.size or 0),
        tostring(d.dex_version or "?"),
        tostring(d.class_count or 0),
        tostring(d.method_count or 0),
        sha:sub(1, 16)
      )
    end
  else
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Recovered DEXes (0)"
    lines[#lines + 1] = "  (none)"
  end

  local script_stdout = res.script_stdout
  if type(script_stdout) == "string" and script_stdout ~= "" then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Script Output"
    for _, ln in ipairs(vim.split(script_stdout:gsub("\n$", ""), "\n", { plain = true })) do
      lines[#lines + 1] = "  " .. ln
    end
  end

  local artifacts = res.captured_artifacts
  if type(artifacts) == "table" and #artifacts > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Captured Artifacts (" .. #artifacts .. ")  [press 'd' to dump]"
    for idx, art in ipairs(artifacts) do
      local kind = tostring(art.kind or "artifact")
      local path = tostring(art.path or "")
      local size = art.size or 0
      local dumped = (art.dumped_path and art.dumped_path ~= vim.NIL) and (" -> " .. tostring(art.dumped_path)) or ""
      lines[#lines + 1] = string.format("  [%d] %s %s (%s bytes)%s", idx, kind, path, tostring(size), dumped)
    end
  end

  local missing = res.missing_env
  if type(missing) == "table" and #missing > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Missing Environment (" .. #missing .. ")"
    for _, item in ipairs(missing) do
      local kind = tostring(item.kind or "missing")
      local cls = tostring(item.class or "")
      local name = tostring(item.name or "")
      local desc = tostring(item.descriptor or "")
      local sep = (desc ~= "" and not vim.startswith(desc, "(")) and ":" or ""
      local target = cls ~= "" and string.format("%s->%s%s%s", cls, name, sep, desc) or name
      lines[#lines + 1] = string.format("  [%s] %s: %s", kind, target, tostring(item.reason or ""))
      local sug = item.suggested_mock or item.suggest
      if sug and sug ~= vim.NIL and tostring(sug) ~= "" then
        lines[#lines + 1] = "    suggest: " .. tostring(sug)
      end
    end
  end

  return lines
end

--- Render a `dexrs unpack --json` result in a scratch split (`o` opens a recovered DEX, `d` dumps, `q` closes).
---@param res table
---@return integer buf
function M.show_unpack_result(res)
  local base = vim.fs.basename(tostring(res.input or "apk")):gsub("[^%w_%.%-]", "_")
  local title = "dexrs://unpack/" .. base
  local lines = M.format_unpack_result(res)
  local buf = open_text_scratch(title, lines, "markdown")
  vim.b[buf].dexrs_eval_artifacts = (type(res.captured_artifacts) == "table") and res.captured_artifacts or {}
  vim.b[buf].dexrs_unpack_dexes = (type(res.recovered_dexes) == "table") and res.recovered_dexes or {}

  vim.keymap.set("n", "d", function()
    prompt_dump_artifacts(vim.b[buf].dexrs_eval_artifacts or {})
  end, { buffer = buf, silent = true, nowait = true, desc = "Dump captured dexrs unpack artifact" })

  local function open_recovered_dex()
    local dexes = vim.b[buf].dexrs_unpack_dexes or {}
    if #dexes == 0 then
      return warn("No recovered DEX files to open")
    end
    local function do_open(chosen)
      if not chosen then return end
      local p = chosen.dumped_path
      if type(p) == "string" and p ~= "" then
        require("dexrs.open").open_path(p)
      end
    end
    if #dexes == 1 then
      do_open(dexes[1])
    else
      vim.ui.select(dexes, {
        prompt = "Open recovered stage-2 DEX in dexrs:",
        format_item = function(d)
          return string.format(
            "[%02d] %s (%s classes, %s bytes)",
            tonumber(d.index) or 0,
            vim.fs.basename(tostring(d.dumped_path or d.path or "")),
            tostring(d.class_count or 0),
            tostring(d.size or 0)
          )
        end,
      }, do_open)
    end
  end

  vim.keymap.set("n", "o", open_recovered_dex, { buffer = buf, silent = true, nowait = true, desc = "Open recovered DEX in dexrs" })
  vim.keymap.set("n", "<CR>", open_recovered_dex, { buffer = buf, silent = true, nowait = true, desc = "Open recovered DEX in dexrs" })
  return buf
end

--- Run `dexrs unpack <active_project> -o <out_dir> --json [flags]` asynchronously.
--- Supports `--runidbg`, `--runidbg-path=<path>`, `--script=<file.js>`, `--preset=<name>`,
--- `--run-on-create`, `--app-class=<cls>`, `--device=<preset>`, `--pkg=<name>`, `--mock=<spec>`,
--- `--vfs=<spec>`, `--fuel=<N>`, `--config=<toml>`, `--no-jdk-helper`, etc.
---@param ctx table?
---@param args? string[]
function M.run_unpack(ctx, args)
  args = args or {}
  local out_dir = nil
  local extra_flags = {}
  local i = 1
  while i <= #args do
    local tok = args[i]
    if tok == "-o" or tok == "--output" then
      i = i + 1
      out_dir = args[i]
    elseif vim.startswith(tok, "--output=") then
      out_dir = tok:sub(#"--output=" + 1)
    elseif tok == "--script" then
      i = i + 1
      local sp = args[i]
      if not sp or vim.trim(sp) == "" then
        return notify_error("--script requires a JS file path")
      end
      extra_flags[#extra_flags + 1] = "--script"
      extra_flags[#extra_flags + 1] = util.absolute(vim.fn.expand(vim.trim(sp)))
    elseif vim.startswith(tok, "--script=") then
      local sp = tok:sub(#"--script=" + 1)
      if vim.trim(sp) == "" then
        return notify_error("--script requires a JS file path")
      end
      extra_flags[#extra_flags + 1] = "--script=" .. util.absolute(vim.fn.expand(vim.trim(sp)))
    elseif not out_dir and not vim.startswith(tok, "-") then
      out_dir = tok
    else
      extra_flags[#extra_flags + 1] = tok
    end
    i = i + 1
  end

  resolve_active_input_path(ctx, function(input_path, err)
    if not input_path then return notify_error(err or "No active project") end

    local function execute_unpack(chosen_dir)
      if not chosen_dir or vim.trim(chosen_dir) == "" then return end
      local abs_out = util.absolute(vim.fn.expand(vim.trim(chosen_dir)))
      local bin = config.options.dexrs or "dexrs"
      local argv = { bin, "unpack", input_path, "-o", abs_out, "--json" }
      for _, fl in ipairs(extra_flags) do
        argv[#argv + 1] = fl
      end
      util.notify("Unpacking " .. vim.fs.basename(input_path) .. " -> " .. abs_out .. "...")
      vim.system(argv, { text = true, env = config.options.env }, vim.schedule_wrap(function(obj)
        local stdout = obj.stdout or ""
        local stderr = obj.stderr or ""
        local ok_dec, decoded = pcall(vim.json.decode, stdout)
        if ok_dec and type(decoded) == "table" then
          M.show_unpack_result(decoded)
          if stderr ~= "" then
            util.notify("dexrs unpack stderr: " .. vim.trim(stderr):sub(1, 200), vim.log.levels.WARN)
          end
        else
          local lines = {
            "# dexrs unpack (" .. vim.fs.basename(input_path) .. ")",
            "",
            "Exit code: " .. tostring(obj.code),
            "Command:   " .. table.concat(argv, " "),
          }
          if stdout ~= "" then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "## stdout"
            vim.list_extend(lines, vim.split(stdout:gsub("\n$", ""), "\n", { plain = true }))
          end
          if stderr ~= "" then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "## stderr"
            vim.list_extend(lines, vim.split(stderr:gsub("\n$", ""), "\n", { plain = true }))
          end
          open_text_scratch("dexrs://unpack/" .. vim.fs.basename(input_path), lines, "markdown")
        end
      end))
    end

    if out_dir and vim.trim(out_dir) ~= "" then
      return execute_unpack(out_dir)
    end
    local stem = vim.fs.basename(input_path):gsub("%.[^%.]+$", ""):gsub("[^%w_%.%-]", "_")
    vim.ui.input({
      prompt = "Unpack output directory: ",
      default = "/tmp/dexrs-unpack/" .. stem,
      completion = "dir",
    }, execute_unpack)
  end)
end

--- Display `dexrs vm classes [--filter <pat>]` (ClassRegistry introspection) in a scratch split.
---@param filter? string
function M.show_vm_classes(filter)
  local bin = config.options.dexrs or "dexrs"
  local argv = { bin, "vm", "classes" }
  local trimmed = filter and vim.trim(filter) or ""
  if trimmed ~= "" then
    argv[#argv + 1] = "--filter"
    argv[#argv + 1] = trimmed
  end
  vim.system(argv, { text = true, env = config.options.env }, vim.schedule_wrap(function(obj)
    if obj.code ~= 0 then
      return notify_error("dexrs vm classes failed: " .. vim.trim(obj.stderr or obj.stdout or ""))
    end
    local lines = vim.split((obj.stdout or ""):gsub("\n$", ""), "\n", { plain = true })
    local suffix = trimmed ~= "" and ("/" .. trimmed:gsub("[^%w_%.%-]", "_")) or ""
    open_text_scratch("dexrs://vm/classes" .. suffix, lines, "text")
  end))
end

return M

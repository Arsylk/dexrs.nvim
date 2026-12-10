-- Live, informative Decompilation & Export Dashboard for dexrs.nvim.
local config = require("dexrs.config")
local dir = require("dexrs.dir")
local util = require("dexrs.util")
local uv = vim.uv
local M = {}

local ns = vim.api.nvim_create_namespace("dexrs_dashboard")
local spinner_frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local hl_ready = false

--- Define semantic highlight groups linked to standard Neovim / theme groups.
function M.setup_highlights()
  local links = {
    DexrsBorder       = { link = "FloatBorder", default = true },
    DexrsBanner       = { link = "Title", default = true },
    DexrsSubtitle     = { link = "Comment", default = true },
    DexrsSection      = { link = "Function", default = true },
    DexrsLabel        = { link = "Comment", default = true },
    DexrsValue        = { link = "Normal", default = true },
    DexrsPath         = { link = "Directory", default = true },
    DexrsAccent       = { link = "Type", default = true },
    DexrsOk           = { link = "DiagnosticOk", default = true },
    DexrsInfo         = { link = "DiagnosticInfo", default = true },
    DexrsWarn         = { link = "DiagnosticWarn", default = true },
    DexrsErr          = { link = "DiagnosticError", default = true },
    DexrsMuted        = { link = "NonText", default = true },
    DexrsBarFill      = { link = "DiagnosticInfo", default = true },
    DexrsBarEmpty     = { link = "NonText", default = true },
    DexrsKey          = { link = "Special", default = true },
    DexrsBadgeRun     = { link = "DiagnosticInfo", default = true },
    DexrsBadgeOk      = { link = "DiagnosticOk", default = true },
    DexrsBadgeErr     = { link = "DiagnosticError", default = true },
    DexrsBadgeWarn    = { link = "DiagnosticWarn", default = true },
    DexrsTier1        = { link = "DiagnosticOk", default = true },
    DexrsTier2        = { link = "DiagnosticInfo", default = true },
    DexrsTier3        = { link = "DiagnosticWarn", default = true },
    DexrsTier4        = { link = "DiagnosticError", default = true },
  }
  for name, def in pairs(links) do
    vim.api.nvim_set_hl(0, name, def)
  end
  if not hl_ready then
    hl_ready = true
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = vim.api.nvim_create_augroup("DexrsHighlights", { clear = true }),
      callback = function() M.setup_highlights() end,
    })
  end
end

-- Formatting helpers

local function fmt_num(n)
  if type(n) ~= "number" then return tostring(n or 0) end
  local s = tostring(math.floor(n + 0.5))
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (out:gsub("^,", ""))
end

local function fmt_bytes(b)
  if not b or b <= 0 then return "0 B" end
  local units = { "B", "KB", "MB", "GB" }
  local i = 1
  local v = b
  while v >= 1024 and i < #units do
    v = v / 1024
    i = i + 1
  end
  return i == 1 and ("%d B"):format(v) or ("%.1f %s"):format(v, units[i])
end

local function fmt_duration(sec)
  if not sec or sec < 0 then return "0s" end
  if sec < 60 then return ("%ds"):format(math.floor(sec)) end
  local m = math.floor(sec / 60)
  local s = math.floor(sec % 60)
  return ("%dm %02ds"):format(m, s)
end

local function fmt_ms(ms)
  if not ms then return "-" end
  if ms < 1000 then return ("%d ms"):format(math.floor(ms + 0.5)) end
  return ("%.2fs"):format(ms / 1000)
end

local function short_path(p, max_w)
  if not p or p == "" then return "-" end
  local s = vim.fn.fnamemodify(p, ":~")
  if max_w and vim.fn.strdisplaywidth(s) > max_w then
    local keep = math.max(8, max_w - 3)
    return "..." .. s:sub(-keep)
  end
  return s
end

local function dwidth(s)
  return vim.fn.strdisplaywidth(s)
end

--- Read and decode report.json from an export directory (safely).
function M.read_report(root)
  if not root then return nil end
  local path = vim.fs.joinpath(root, "report.json")
  local fd = io.open(path, "r")
  if not fd then return nil end
  local data = fd:read("*a")
  fd:close()
  if not data or data == "" then return nil end
  local ok, decoded = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
  return ok and type(decoded) == "table" and decoded or nil
end

--- Read meta.json from .dexrs-nvim if present.
function M.read_meta(root)
  if not root then return nil end
  local path = vim.fs.joinpath(root, ".dexrs-nvim", "meta.json")
  local fd = io.open(path, "r")
  if not fd then return nil end
  local data = fd:read("*a")
  fd:close()
  if not data or data == "" then return nil end
  local ok, decoded = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
  return ok and type(decoded) == "table" and decoded or nil
end

-- Line builder with span-level highlight tracking (exact UTF-8 byte offsets).

local function new_canvas(width)
  return {
    width = math.max(66, math.min(96, width or 84)),
    lines = {},
    hls = {}, -- { row (0-based), col_start, col_end, hl }
  }
end

local function push_segments(c, segs)
  local row = #c.lines
  local parts = {}
  local col = 0
  for _, seg in ipairs(segs) do
    local txt = tostring(seg[1] or "")
    local hl = seg[2]
    parts[#parts + 1] = txt
    if hl and #txt > 0 then
      c.hls[#c.hls + 1] = { row, col, col + #txt, hl }
    end
    col = col + #txt
  end
  c.lines[row + 1] = table.concat(parts)
end

local function push_blank(c)
  c.lines[#c.lines + 1] = ""
end

local function box_top(c, title)
  local inner = c.width - 2
  if title and title ~= "" then
    local head = "─ " .. title .. " "
    local rest = math.max(1, inner - dwidth(head))
    push_segments(c, {
      { "  ╭─ ", "DexrsBorder" },
      { title, "DexrsSection" },
      { " " .. string.rep("─", rest) .. "╮", "DexrsBorder" },
    })
  else
    push_segments(c, { { "  ╭" .. string.rep("─", inner) .. "╮", "DexrsBorder" } })
  end
end

local function box_bottom(c)
  local inner = c.width - 2
  push_segments(c, { { "  ╰" .. string.rep("─", inner) .. "╯", "DexrsBorder" } })
end

local function truncate_display(s, max_w)
  if max_w <= 0 then return "" end
  if dwidth(s) <= max_w then return s end
  if max_w <= 1 then return "…" end
  local out = ""
  local chars = vim.fn.split(s, "\\zs")
  for _, ch in ipairs(chars) do
    if dwidth(out .. ch) + 1 > max_w then break end
    out = out .. ch
  end
  return out .. "…"
end

local function box_row(c, segs, right_segs)
  local inner = c.width - 2
  local avail = math.max(4, inner - 2)
  local right_w = 0
  if right_segs then
    for _, s in ipairs(right_segs) do right_w = right_w + dwidth(tostring(s[1] or "")) end
  end
  local max_left = right_w > 0 and math.max(1, avail - right_w - 1) or avail
  local clamped = {}
  local left_w = 0
  for _, s in ipairs(segs) do
    local txt = tostring(s[1] or "")
    local w = dwidth(txt)
    if left_w + w <= max_left then
      clamped[#clamped + 1] = { txt, s[2] }
      left_w = left_w + w
    else
      local rem = max_left - left_w
      if rem > 0 then
        local t = truncate_display(txt, rem)
        clamped[#clamped + 1] = { t, s[2] }
        left_w = left_w + dwidth(t)
      end
      break
    end
  end
  local out = { { "  │ ", "DexrsBorder" } }
  for _, s in ipairs(clamped) do out[#out + 1] = s end
  if right_segs and #right_segs > 0 then
    local pad = math.max(1, avail - left_w - right_w)
    out[#out + 1] = { string.rep(" ", pad), nil }
    for _, s in ipairs(right_segs) do out[#out + 1] = s end
    out[#out + 1] = { " │", "DexrsBorder" }
  else
    local trailing = math.max(0, avail - left_w)
    out[#out + 1] = { string.rep(" ", trailing) .. " │", "DexrsBorder" }
  end
  push_segments(c, out)
end

local function box_kv(c, key, val_segs)
  local label_w = 13
  local pad = math.max(1, label_w - dwidth(key))
  local segs = { { key .. string.rep(" ", pad), "DexrsLabel" } }
  for _, s in ipairs(val_segs) do segs[#segs + 1] = s end
  box_row(c, segs)
end

local function make_bar(pct, width, fill_hl, empty_hl)
  pct = math.max(0, math.min(100, pct or 0))
  local filled = math.floor((pct / 100) * width + 0.5)
  local empty = math.max(0, width - filled)
  return {
    { string.rep("█", filled), fill_hl or "DexrsBarFill" },
    { string.rep("░", empty), empty_hl or "DexrsBarEmpty" },
  }
end

local function make_tier_bar(t1, t2, t3, t4, width)
  local total = t1 + t2 + t3 + t4
  if total <= 0 then
    return { { string.rep("░", width), "DexrsBarEmpty" } }
  end
  local w1 = math.floor((t1 / total) * width + 0.5)
  local w2 = math.floor((t2 / total) * width + 0.5)
  local w3 = math.floor((t3 / total) * width + 0.5)
  local w4 = math.floor((t4 / total) * width + 0.5)
  -- Guarantee non-zero slices stay visible if space allows
  if t3 > 0 and w3 == 0 then w3 = 1 end
  if t4 > 0 and w4 == 0 then w4 = 1 end
  if t2 > 0 and w2 == 0 then w2 = 1 end
  local sum = w1 + w2 + w3 + w4
  while sum > width do
    if w1 > 1 then w1 = w1 - 1
    elseif w2 > 1 then w2 = w2 - 1
    elseif w3 > 1 then w3 = w3 - 1
    elseif w4 > 0 then w4 = w4 - 1 end
    sum = w1 + w2 + w3 + w4
  end
  if sum < width then w1 = w1 + (width - sum) end
  local segs = {}
  if w1 > 0 then segs[#segs + 1] = { string.rep("█", w1), "DexrsTier1" } end
  if w2 > 0 then segs[#segs + 1] = { string.rep("█", w2), "DexrsTier2" } end
  if w3 > 0 then segs[#segs + 1] = { string.rep("█", w3), "DexrsTier3" } end
  if w4 > 0 then segs[#segs + 1] = { string.rep("█", w4), "DexrsTier4" } end
  return segs
end

-- Dashboard controller

---@class dexrs.Dashboard
---@field buf integer
---@field state table
---@field timer any
local Dashboard = {}
Dashboard.__index = Dashboard

local active_dashboards = {} ---@type table<integer, dexrs.Dashboard>

function Dashboard:stop_timer()
  if self.timer then
    pcall(function()
      if not self.timer:is_closing() then
        self.timer:stop()
        self.timer:close()
      end
    end)
    self.timer = nil
  end
end

function Dashboard:start_timer()
  if self.timer then return end
  self.timer = uv.new_timer()
  if not self.timer then return end
  self.timer:start(100, 100, vim.schedule_wrap(function()
    if not vim.api.nvim_buf_is_valid(self.buf) then
      self:stop_timer()
      return
    end
    local st = self.state
    if st.status == "running" then
      st.spin = (st.spin or 0) + 1
      self:render()
    else
      self:stop_timer()
    end
  end))
end

function Dashboard:update(patch)
  if patch then
    for k, v in pairs(patch) do
      self.state[k] = v
    end
  end
  if self.state.export_dir then
    vim.b[self.buf].dexrs_dashboard = {
      root = self.state.export_dir,
      input = self.state.input,
    }
  end
  if self.state.status == "running" then
    self:start_timer()
  else
    self:stop_timer()
  end
  self:render()
end

function Dashboard:render()
  if not vim.api.nvim_buf_is_valid(self.buf) then return end
  M.setup_highlights()

  local st = self.state
  local win = vim.fn.bufwinid(self.buf)
  local win_w = win ~= -1 and vim.api.nvim_win_get_width(win) or vim.o.columns
  local c = new_canvas(win_w - 6)

  push_blank(c)

  -- Status badge
  local badge_text, badge_hl = " READY ", "DexrsBadgeOk"
  if st.status == "running" then
    local sp = spinner_frames[(st.spin or 0) % #spinner_frames + 1]
    badge_text, badge_hl = " " .. sp .. " " .. (st.badge or "EXPORTING") .. " ", "DexrsBadgeRun"
  elseif st.status == "error" then
    badge_text, badge_hl = " ✖ FAILED ", "DexrsBadgeErr"
  elseif st.status == "cancelled" then
    badge_text, badge_hl = " ⊘ CANCELLED ", "DexrsBadgeWarn"
  elseif st.status == "prompt" then
    badge_text, badge_hl = " ● READY TO EXPORT ", "DexrsBadgeWarn"
  elseif st.status == "reused" then
    badge_text, badge_hl = " ✓ CACHED EXPORT ", "DexrsBadgeOk"
  end

  local title = st.title or (st.input and vim.fs.basename(st.input)) or (st.export_dir and vim.fs.basename(st.export_dir)) or "dex-rs"

  -- 1. Header Banner
  box_top(c)
  box_row(c, {
    { "󰀲  ", "DexrsOk" },
    { "dex-rs", "DexrsBanner" },
    { "  ·  ", "DexrsMuted" },
    { title, "DexrsAccent" },
  }, {
    { "[" .. badge_text .. "]", badge_hl },
  })
  local subtitle = st.subtitle or "Android DEX/APK Decompiler · SSA IR · Native LSP"
  box_row(c, { { "   " .. subtitle, "DexrsSubtitle" } })
  box_bottom(c)

  -- 2. Pipeline stepper (always shown; reflects live stage or cached completion)
  push_blank(c)
  local steps = st.needs_pack
    and {
      { id = "inspect", label = "Inspect" },
      { id = "pack",    label = "Pack DEX" },
      { id = "plan",    label = "Plan" },
      { id = "export",  label = "Export" },
      { id = "index",   label = "Index" },
      { id = "ready",   label = "LSP Ready" },
    }
    or {
      { id = "inspect", label = "Inspect" },
      { id = "plan",    label = "Plan" },
      { id = "export",  label = "Export" },
      { id = "index",   label = "Index" },
      { id = "ready",   label = "LSP Ready" },
    }

  local order = {}
  for idx, s in ipairs(steps) do order[s.id] = idx end
  local cur_idx = order[st.phase or "ready"] or #steps
  local sp = spinner_frames[(st.spin or 0) % #spinner_frames + 1]

  local pipe_segs = { { "  ", nil } }
  for idx, s in ipairs(steps) do
    if idx > 1 then
      pipe_segs[#pipe_segs + 1] = { "  ──▶  ", "DexrsMuted" }
    end
    local icon, hl
    if st.status == "error" and idx == cur_idx then
      icon, hl = "✖ ", "DexrsErr"
    elseif st.status == "done" or st.status == "reused" or idx < cur_idx then
      icon, hl = "✓ ", "DexrsOk"
    elseif st.status == "running" and idx == cur_idx then
      icon, hl = sp .. " ", "DexrsInfo"
    else
      icon, hl = "○ ", "DexrsMuted"
    end
    pipe_segs[#pipe_segs + 1] = { icon .. s.label, hl }
  end
  push_segments(c, pipe_segs)

  -- Live progress bar when running
  if st.status == "running" then
    local elapsed = st.started_hr and ((uv.hrtime() - st.started_hr) / 1e9) or 0
    local pct = st.percent
    local bar_w = math.min(36, math.max(16, c.width - 46))
    local segs = { { "  ", nil } }
    if pct then
      for _, b in ipairs(make_bar(pct, bar_w)) do segs[#segs + 1] = b end
      segs[#segs + 1] = { ("  %5.1f%%"):format(pct), "DexrsInfo" }
    else
      -- Indeterminate pulse bar
      local pos = ((st.spin or 0) % bar_w)
      local pulse = math.min(6, bar_w)
      local left = math.max(0, pos - pulse)
      local mid = math.min(pulse, bar_w - left)
      local right = math.max(0, bar_w - left - mid)
      segs[#segs + 1] = { string.rep("░", left), "DexrsBarEmpty" }
      segs[#segs + 1] = { string.rep("█", mid), "DexrsBarFill" }
      segs[#segs + 1] = { string.rep("░", right), "DexrsBarEmpty" }
      segs[#segs + 1] = { "   ...", "DexrsInfo" }
    end
    if st.done and st.total and st.total > 0 then
      segs[#segs + 1] = { ("   %s / %s"):format(fmt_num(st.done), fmt_num(st.total)), "DexrsValue" }
    end
    push_segments(c, segs)

    -- Metrics line: elapsed, throughput, ETA, status text
    local meta_parts = { ("Elapsed %s"):format(fmt_duration(elapsed)) }
    if st.phase == "export" and st.done and st.done > 0 and st.export_started_hr then
      local exp_sec = math.max(0.1, (uv.hrtime() - st.export_started_hr) / 1e9)
      local rate = st.done / exp_sec
      meta_parts[#meta_parts + 1] = ("%s units/s"):format(fmt_num(rate))
      if st.total and st.total > st.done and rate > 0 then
        local eta = (st.total - st.done) / rate
        meta_parts[#meta_parts + 1] = ("ETA ~%s"):format(fmt_duration(eta))
      end
    end
    if st.status_detail and st.status_detail ~= "" then
      meta_parts[#meta_parts + 1] = st.status_detail
    end
    push_segments(c, { { "  " .. table.concat(meta_parts, "   ·   "), "DexrsMuted" } })
  elseif st.status_detail and st.status_detail ~= "" then
    push_segments(c, { { "  " .. st.status_detail, st.status == "error" and "DexrsErr" or "DexrsMuted" } })
  end

  -- 3. Error card (if failed)
  if st.error and st.error ~= "" then
    push_blank(c)
    box_top(c, "Error")
    for _, line in ipairs(vim.split(st.error, "\n", { plain = true })) do
      if vim.trim(line) ~= "" then
        box_row(c, { { line:sub(1, c.width - 6), "DexrsErr" } })
      end
    end
    box_bottom(c)
  end

  -- 4. Artifact & Configuration card
  push_blank(c)
  box_top(c, "Artifact & Configuration")
  local max_val = c.width - 20
  if st.input and st.input ~= "" then
    local extra = {}
    if st.artifact_info then
      local ai = st.artifact_info
      local kind_lbl = ({
        apk = "APK",
        dex = "DEX",
        unpacked_dir = "Unpacked APK Dir",
        split_apk_dir = "Split APK Dir",
      })[ai.kind] or ai.kind
      extra[#extra + 1] = kind_lbl
      if ai.size and ai.size > 0 then extra[#extra + 1] = fmt_bytes(ai.size) end
      if ai.dex_count and ai.dex_count > 0 then
        extra[#extra + 1] = ("%d DEX"):format(ai.dex_count)
      end
    end
    local segs = { { short_path(st.input, max_val - (#extra > 0 and 28 or 0)), "DexrsPath" } }
    if #extra > 0 then
      segs[#segs + 1] = { "  (" .. table.concat(extra, " · ") .. ")", "DexrsMuted" }
    end
    box_kv(c, "Source", segs)
  end

  if st.artifact_info and st.artifact_info.classes and st.artifact_info.classes > 0 then
    local ai = st.artifact_info
    box_kv(c, "Bytecode", {
      { fmt_num(ai.classes), "DexrsValue" }, { " classes  ·  ", "DexrsMuted" },
      { fmt_num(ai.methods), "DexrsValue" }, { " methods  ·  ", "DexrsMuted" },
      { fmt_num(ai.fields), "DexrsValue" }, { " fields", "DexrsMuted" },
    })
  end

  if st.export_dir then
    box_kv(c, "Export Dir", { { short_path(st.export_dir, max_val), "DexrsPath" } })
  end

  local target = st.target or (st.meta and st.meta.target) or (st.report and st.report.kotlin and "kotlin") or config.options.export.target or "java"
  local target_desc = target == "kotlin" and "kotlin  (Kotlin + Java fallback)" or "java"
  box_kv(c, "Target", { { target_desc, "DexrsAccent" } })

  if st.plugins then
    local pstr = #st.plugins > 0 and table.concat(st.plugins, ", ") or "none"
    local segs = { { pstr, "DexrsValue" } }
    if st.min_sdk then
      segs[#segs + 1] = { ("  (min-sdk %s)"):format(tostring(st.min_sdk)), "DexrsMuted" }
    end
    box_kv(c, "Plugins", segs)
  elseif st.report and st.report.plugins and #st.report.plugins > 0 then
    local names = {}
    for _, pl in ipairs(st.report.plugins) do
      names[#names + 1] = pl.id .. (pl.version and (" " .. pl.version) or "")
    end
    box_kv(c, "Plugins", { { table.concat(names, ", "), "DexrsValue" } })
  end

  local nav_label = "nav.jsonl v1 (exact UTF-16 spans)"
  if st.meta and st.meta.has_nav == false then
    nav_label = "legacy .map (re-export with --nav for exact spans)"
  elseif st.nav == false then
    nav_label = "disabled (--no-nav)"
  end
  box_kv(c, "Nav Index", { { nav_label, (st.meta and st.meta.has_nav == false) and "DexrsWarn" or "DexrsOk" } })
  box_bottom(c)

  -- 5. Decompilation Report card (when report.json is available)
  local rep = st.report
  if rep then
    push_blank(c)
    box_top(c, "Decompilation Report")

    local total_ms = rep.timings and rep.timings.total_ms
    local units_segs = {
      { fmt_num(rep.units or 0), "DexrsValue" }, { " units  ·  ", "DexrsMuted" },
      { fmt_num(rep.classes or 0), "DexrsValue" }, { " classes", "DexrsMuted" },
    }
    if rep.methods and rep.methods.total then
      units_segs[#units_segs + 1] = { "  ·  ", "DexrsMuted" }
      units_segs[#units_segs + 1] = { fmt_num(rep.methods.total), "DexrsValue" }
      units_segs[#units_segs + 1] = { " methods", "DexrsMuted" }
    end
    if total_ms then
      units_segs[#units_segs + 1] = { "  (" .. fmt_ms(total_ms) .. ")", "DexrsMuted" }
    end
    box_kv(c, "Output", units_segs)

    -- Tiers breakdown with proportional bar
    local tiers = rep.tiers or {}
    local t1 = tiers.expression or 0
    local t2 = tiers.statement or 0
    local t3 = tiers.listing or 0
    local t4 = tiers.bytecode or 0
    local t_sum = t1 + t2 + t3 + t4
    if t_sum > 0 then
      local t1_pct = (100.0 * t1) / t_sum
      local t2_pct = (100.0 * t2) / t_sum
      local t3_pct = (100.0 * t3) / t_sum
      local t4_pct = (100.0 * t4) / t_sum
      local bar_segs = make_tier_bar(t1, t2, t3, t4, math.min(34, math.max(18, c.width - 42)))
      bar_segs[#bar_segs + 1] = { ("  %.1f%% Tier 1"):format(t1_pct), t1_pct >= 95 and "DexrsTier1" or (t1_pct >= 80 and "DexrsTier2" or "DexrsTier3") }
      box_kv(c, "Tiers", bar_segs)
      local t1_lbl = ("T1 expr: %s (%.1f%%)"):format(fmt_num(t1), t1_pct)
      local t3_lbl = ("T3 list: %s (%.1f%%)"):format(fmt_num(t3), t3_pct)
      local col_w = math.max(26, dwidth(t1_lbl) + 3, dwidth(t3_lbl) + 3)
      box_kv(c, "", {
        { "● ", "DexrsTier1" }, { t1_lbl .. string.rep(" ", math.max(1, col_w - dwidth(t1_lbl))), "DexrsValue" },
        { "● ", "DexrsTier2" }, { ("T2 stmt: %s (%.1f%%)"):format(fmt_num(t2), t2_pct), "DexrsValue" },
      })
      box_kv(c, "", {
        { "● ", "DexrsTier3" }, { t3_lbl .. string.rep(" ", math.max(1, col_w - dwidth(t3_lbl))), t3 > 0 and "DexrsWarn" or "DexrsMuted" },
        { "● ", "DexrsTier4" }, { ("T4 smali: %s (%.1f%%)"):format(fmt_num(t4), t4_pct), t4 > 0 and "DexrsErr" or "DexrsMuted" },
      })
    end

    if rep.methods then
      local hidden = rep.methods.hidden or 0
      local bottom = rep.methods.type_bottom or 0
      local fb_count = rep.fallbacks and #rep.fallbacks or 0
      local err_count = rep.errors and #rep.errors or 0
      local detail_segs = {
        { "hidden: ", "DexrsMuted" }, { fmt_num(hidden), "DexrsValue" },
        { "  ·  type-bottom: ", "DexrsMuted" }, { fmt_num(bottom), bottom > 0 and "DexrsWarn" or "DexrsValue" },
        { "  ·  fallbacks: ", "DexrsMuted" }, { fmt_num(fb_count), fb_count > 0 and "DexrsWarn" or "DexrsOk" },
      }
      if err_count > 0 then
        detail_segs[#detail_segs + 1] = { "  ·  errors: ", "DexrsMuted" }
        detail_segs[#detail_segs + 1] = { fmt_num(err_count), "DexrsErr" }
      end
      box_kv(c, "Quality", detail_segs)
    end

    -- Kotlin recovery section
    if rep.kotlin then
      local kt = rep.kotlin
      local kt_segs = {
        { fmt_num(kt.kotlin_units or 0), "DexrsAccent" }, { " .kt  ·  ", "DexrsMuted" },
        { fmt_num(kt.java_units or 0), "DexrsValue" }, { " .java", "DexrsMuted" },
      }
      if kt.coroutines_inverted and kt.coroutines_inverted > 0 then
        kt_segs[#kt_segs + 1] = { "  ·  ", "DexrsMuted" }
        kt_segs[#kt_segs + 1] = { fmt_num(kt.coroutines_inverted), "DexrsOk" }
        kt_segs[#kt_segs + 1] = { " coroutines inverted", "DexrsMuted" }
      end
      box_kv(c, "Kotlin", kt_segs)
    end

    -- Deobfuscation stage summary
    if rep.stage and rep.stage.methods and #rep.stage.methods > 0 then
      local folds, changed = 0, 0
      for _, m in ipairs(rep.stage.methods) do
        local f = tonumber(m.folds) or 0
        folds = folds + f
        if f > 0 or m.outcome == "changed" then changed = changed + 1 end
      end
      box_kv(c, "Deobf", {
        { fmt_num(folds), "DexrsOk" }, { " folds across ", "DexrsMuted" },
        { fmt_num(changed), "DexrsValue" }, { " / " .. fmt_num(#rep.stage.methods) .. " methods", "DexrsMuted" },
      })
    end

    -- Framework class set
    if rep.framework and rep.framework.label then
      box_kv(c, "Framework", {
        { rep.framework.label, "DexrsValue" },
        { ("  (%s classes)"):format(fmt_num(rep.framework.classes or 0)), "DexrsMuted" },
      })
    end

    box_bottom(c)
  end

  -- 6. Navigation & LSP Index card (when indexed or export exists)
  local meta = st.meta
  if meta or (st.export_dir and dir.is_export(st.export_dir)) then
    push_blank(c)
    box_top(c, "Navigation & LSP")
    if meta then
      local idx_segs = {
        { meta.has_nav and "nav.jsonl v1" or "legacy .map", meta.has_nav and "DexrsOk" or "DexrsWarn" },
        { "  ·  ", "DexrsMuted" },
        { fmt_num(meta.files or 0), "DexrsValue" }, { " files  ·  ", "DexrsMuted" },
        { fmt_num(meta.decls or 0), "DexrsValue" }, { " decls", "DexrsMuted" },
      }
      if meta.refs and meta.refs > 0 then
        idx_segs[#idx_segs + 1] = { "  ·  ", "DexrsMuted" }
        idx_segs[#idx_segs + 1] = { fmt_num(meta.refs), "DexrsValue" }
        idx_segs[#idx_segs + 1] = { " refs", "DexrsMuted" }
      end
      if meta.build_ms and meta.build_ms > 0 then
        idx_segs[#idx_segs + 1] = { ("  (%s)"):format(fmt_ms(meta.build_ms)), "DexrsMuted" }
      end
      box_kv(c, "Index", idx_segs)
    else
      box_kv(c, "Index", { { "not indexed yet (builds on first query or press U)", "DexrsMuted" } })
    end

    local lsp = require("dexrs.lsp")
    local client = st.export_dir and lsp.get_client(st.export_dir) or nil
    if client then
      box_kv(c, "LSP Server", {
        { "● dexrs-nav attached ", "DexrsOk" },
        { "(utf-16 · def/ref/hover/symbols/hierarchy/hints)", "DexrsMuted" },
      })
    elseif config.options.lsp and config.options.lsp.enabled ~= false then
      box_kv(c, "LSP Server", {
        { "○ dexrs-nav ready ", "DexrsInfo" },
        { "(attaches automatically on .java / .kt files)", "DexrsMuted" },
      })
    else
      box_kv(c, "LSP Server", { { "disabled in config", "DexrsMuted" } })
    end

    local inp = (meta and meta.input and meta.input ~= "" and meta.input) or st.input
    if inp and inp ~= "" then
      box_kv(c, "Input", {
        { short_path(inp, max_val - 26), "DexrsPath" },
        { "  (smali & hierarchy ready)", "DexrsOk" },
      })
    else
      box_kv(c, "Input", {
        { "not attached  ", "DexrsWarn" },
        { "(press i for smali & implementations)", "DexrsMuted" },
      })
    end
    box_bottom(c)
  end

  -- 7. Footer Actions
  push_blank(c)
  local fb_n = rep and rep.fallbacks and #rep.fallbacks or 0
  if st.status == "running" then
    push_segments(c, {
      { "  ", nil },
      { "[x]", "DexrsErr" }, { " Cancel Export    ", "DexrsValue" },
      { "[q]", "DexrsKey" }, { " Close Buffer", "DexrsValue" },
    })
  else
    local row1 = {
      { "  ", nil },
      { "[Enter/c]", "DexrsKey" }, { " Classes   ", "DexrsValue" },
      { "[m]", "DexrsKey" }, { " Methods   ", "DexrsValue" },
      { "[f]", "DexrsKey" }, { " Fields   ", "DexrsValue" },
      { "[F]", "DexrsKey" }, { (" Fallbacks (%s)"):format(fmt_num(fb_n)), fb_n > 0 and "DexrsWarn" or "DexrsMuted" },
    }
    local next_target = target == "kotlin" and "java" or "kotlin"
    local row2 = {
      { "  ", nil },
      { "[e]", "DexrsKey" }, { " Browse Dir   ", "DexrsValue" },
      { "[t]", "DexrsKey" }, { (" Target→%s   "):format(next_target), "DexrsValue" },
      { "[R]", "DexrsKey" }, { " Re-export   ", "DexrsValue" },
      { "[U]", "DexrsKey" }, { " Reindex   ", "DexrsValue" },
      { "[i]", "DexrsKey" }, { " Input   ", "DexrsValue" },
      { "[q]", "DexrsKey" }, { " Close", "DexrsValue" },
    }
    push_segments(c, row1)
    push_segments(c, row2)
  end
  push_blank(c)

  -- Write lines + apply highlights
  vim.bo[self.buf].modifiable = true
  vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, c.lines)
  vim.bo[self.buf].modified = false
  vim.bo[self.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(self.buf, ns, 0, -1)
  for _, h in ipairs(c.hls) do
    pcall(vim.api.nvim_buf_set_extmark, self.buf, ns, h[1], h[2], {
      end_row = h[1],
      end_col = h[3],
      hl_group = h[4],
      priority = 100,
    })
  end
end

function Dashboard:bind_keys()
  local buf = self.buf
  local function bmap(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end

  local function with_export(fn)
    local root = self.state.export_dir
    if not root or not dir.is_export(root) then
      return util.notify("Export is not ready yet", vim.log.levels.WARN)
    end
    fn(root)
  end

  local open_classes = function()
    with_export(function(root) require("dexrs.picker").members(root, "classes") end)
  end
  bmap("<CR>", open_classes, "dexrs: pick classes")
  bmap("c", open_classes, "dexrs: pick classes")
  bmap("m", function()
    with_export(function(root) require("dexrs.picker").members(root, "methods") end)
  end, "dexrs: pick methods")
  bmap("f", function()
    with_export(function(root) require("dexrs.picker").members(root, "fields") end)
  end, "dexrs: pick fields")
  bmap("F", function()
    with_export(function() require("dexrs").run("fallbacks") end)
  end, "dexrs: pick fallbacks")
  bmap("e", function()
    with_export(function(root)
      vim.cmd.edit({ args = { vim.fn.fnameescape(root) }, mods = { hide = true } })
    end)
  end, "dexrs: browse export directory")
  bmap("U", function()
    with_export(function(root)
      self:update({ status = "running", badge = "REINDEXING", phase = "index", status_detail = "Rebuilding index..." })
      require("dexrs.client").ensure(root, function(s, err)
        if not s then
          self:update({ status = "error", error = err })
          return
        end
        require("dexrs.lsp").reindex(root)
        self:update({
          status = "done",
          phase = "ready",
          meta = s.meta,
          report = M.read_report(root),
          status_detail = ("Reindexed %d units in %s"):format(s.meta.files or 0, fmt_ms(s.meta.build_ms)),
        })
      end, { force = true })
    end)
  end, "dexrs: reindex export")
  bmap("i", function()
    with_export(function(root)
      vim.ui.input({ prompt = "Original APK, DEX, or unpacked dir: ", completion = "file", default = self.state.input or "" }, function(path)
        if not path or path == "" then return end
        local abs = util.absolute(path)
        self:update({ status = "running", badge = "INDEXING", phase = "index", input = abs, status_detail = "Associating input..." })
        require("dexrs.client").ensure(root, function(s, err)
          if not s then
            self:update({ status = "error", error = err })
            return
          end
          require("dexrs.lsp").set_input(root, abs)
          self:update({
            status = "done",
            phase = "ready",
            meta = s.meta,
            input = s.meta.input,
            status_detail = "Associated input: " .. short_path(s.meta.input),
          })
        end, { input = abs })
      end)
    end)
  end, "dexrs: set input artifact")

  local function trigger_reexport(new_target)
    local src = self.state.input
    local out = self.state.export_dir
    if not src or src == "" then
      return util.notify("No source APK/DEX/dir associated; press i to attach one first", vim.log.levels.WARN)
    end
    if not out or out == "" then return end
    local target = new_target or self.state.target or config.options.export.target or "java"
    vim.ui.select({
      ("Re-export as %s (replaces %s)"):format(target, vim.fs.basename(out)),
      "Cancel",
    }, { prompt = "Re-export " .. vim.fs.basename(src) .. "?" }, function(_, idx)
      if idx ~= 1 then return end
      if dir.is_export(out) then
        vim.fn.delete(out, "rf")
        dir.invalidate(out)
      end
      local args = { "--target", target }
      self:update({
        status = "running",
        badge = "EXPORTING",
        phase = "inspect",
        target = target,
        error = nil,
        report = nil,
        meta = nil,
        done = 0,
        total = 0,
        percent = nil,
        started_hr = uv.hrtime(),
        export_started_hr = nil,
        status_detail = "Starting export...",
      })
      require("dexrs.export").run(src, out, args, function(exported_dir, meta)
        self:update({
          status = "done",
          phase = "ready",
          export_dir = exported_dir,
          report = M.read_report(exported_dir),
          meta = meta or M.read_meta(exported_dir),
          status_detail = "Export & index complete",
        })
      end, function(ev)
        self:on_export_event(ev)
      end)
    end)
  end

  bmap("t", function()
    local cur = self.state.target or (self.state.report and self.state.report.kotlin and "kotlin") or config.options.export.target or "java"
    trigger_reexport(cur == "kotlin" and "java" or "kotlin")
  end, "dexrs: toggle target java/kotlin & re-export")
  bmap("R", function() trigger_reexport(nil) end, "dexrs: re-export")
  bmap("x", function()
    if self.state.status == "running" then
      if require("dexrs.export").cancel() then
        self:update({ status = "cancelled", status_detail = "Export cancelled by user" })
      end
    end
  end, "dexrs: cancel running export")
  bmap("r", function()
    if self.state.export_dir then
      self:update({
        report = M.read_report(self.state.export_dir),
        meta = M.read_meta(self.state.export_dir),
      })
    end
  end, "dexrs: refresh dashboard")
  bmap("q", function()
    self:stop_timer()
    if #vim.api.nvim_list_wins() > 1 then
      pcall(vim.api.nvim_win_close, 0, true)
    else
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end, "dexrs: close dashboard")
end

--- Handle structured progress events from `dexrs.export`.
function Dashboard:on_export_event(ev)
  if type(ev) == "string" then
    self:update({ status_detail = ev })
    return
  end
  if type(ev) ~= "table" then return end
  local patch = {}
  if ev.phase then patch.phase = ev.phase end
  if ev.status then patch.status = ev.status end
  if ev.badge then patch.badge = ev.badge end
  if ev.done ~= nil then patch.done = ev.done end
  if ev.total ~= nil then patch.total = ev.total end
  if ev.percent ~= nil then patch.percent = ev.percent end
  if ev.detail ~= nil then patch.status_detail = ev.detail end
  if ev.plugins ~= nil then patch.plugins = ev.plugins end
  if ev.min_sdk ~= nil then patch.min_sdk = ev.min_sdk end
  if ev.target ~= nil then patch.target = ev.target end
  if ev.nav ~= nil then patch.nav = ev.nav end
  if ev.needs_pack ~= nil then patch.needs_pack = ev.needs_pack end
  if ev.artifact_info ~= nil then patch.artifact_info = ev.artifact_info end
  if ev.report ~= nil then patch.report = ev.report end
  if ev.meta ~= nil then patch.meta = ev.meta end
  if ev.error ~= nil then patch.error = ev.error end
  if ev.phase == "export" and not self.state.export_started_hr then
    patch.export_started_hr = uv.hrtime()
  end
  self:update(patch)
end

--- Configure buffer & window options cleanly for a dashboard buffer.
local function configure_buf(buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].binary = false
  vim.bo[buf].filetype = "dexrs"
  vim.bo[buf].modifiable = false

  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].cursorline = false
    vim.wo[win].wrap = false
    vim.wo[win].list = false
    vim.wo[win].spell = false
  end
end

--- Create or attach a dashboard controller to `buf` (or a new buffer if nil).
---@param opts table initial state fields
---@param buf? integer existing buffer to take over (e.g. from BufReadCmd)
---@return dexrs.Dashboard
function M.open(opts, buf)
  M.setup_highlights()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_set_current_buf(buf)
  end

  local existing_dash = active_dashboards[buf]
  if existing_dash then
    existing_dash:stop_timer()
  end

  configure_buf(buf)
  local d = setmetatable({
    buf = buf,
    state = vim.tbl_extend("force", {
      status = "done",
      phase = "ready",
      spin = 0,
      started_hr = uv.hrtime(),
    }, opts or {}),
  }, Dashboard)
  active_dashboards[buf] = d

  if d.state.export_dir then
    vim.b[buf].dexrs_dashboard = {
      root = d.state.export_dir,
      input = d.state.input,
    }
    if not d.state.report and dir.is_export(d.state.export_dir) then
      d.state.report = M.read_report(d.state.export_dir)
    end
    if not d.state.meta then
      d.state.meta = M.read_meta(d.state.export_dir)
    end
  end

  d:bind_keys()
  d:render()
  if d.state.status == "running" then
    d:start_timer()
  end

  local grp = vim.api.nvim_create_augroup("DexrsDash_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("VimResized", {
    group = grp,
    callback = function()
      if vim.api.nvim_buf_is_valid(buf) then d:render() end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = grp,
    buffer = buf,
    once = true,
    callback = function()
      d:stop_timer()
      active_dashboards[buf] = nil
      pcall(vim.api.nvim_del_augroup_by_id, grp)
    end,
  })

  -- Async inspect the input artifact if not already populated (populates DEX count, class/method counts!)
  if d.state.input and not d.state.artifact_info then
    M.inspect_async(d.state.input, function(info)
      if info and active_dashboards[buf] == d and vim.api.nvim_buf_is_valid(buf) then
        d:update({ artifact_info = info })
      end
    end)
  end

  return d
end

--- Fast async metadata inspection via `dexrs-nav inspect`.
function M.inspect_async(path, cb)
  if not path or path == "" then return cb(nil) end
  local bin = config.nav_bin()
  if vim.fn.executable(bin) ~= 1 then return cb(nil) end
  util.system({ bin, "inspect", "-path", path }, { text = true }, function(res)
    if res.code ~= 0 then return cb(nil) end
    local ok, info = pcall(vim.json.decode, res.stdout or "", { luanil = { object = true, array = true } })
    cb(ok and type(info) == "table" and info or nil)
  end)
end

--- Open the dashboard for an existing dex-rs export directory.
function M.open_export(root, buf)
  root = util.absolute(root)
  local input = dir.auto_input(root)
  local rep = M.read_report(root)
  local meta = M.read_meta(root)
  local d = M.open({
    title = vim.fs.basename(root),
    input = input,
    export_dir = root,
    status = "reused",
    phase = "ready",
    report = rep,
    meta = meta,
    target = (meta and meta.target) or (rep and rep.kotlin and "kotlin") or "java",
    status_detail = "Export ready · press <CR> or c to browse classes",
  }, buf)

  -- Ensure index is fresh and refresh meta on dashboard once ready.
  require("dexrs.client").ensure(root, function(s, err)
    if not vim.api.nvim_buf_is_valid(d.buf) then return end
    if s then
      local inp = (s.meta.input ~= "" and s.meta.input) or d.state.input
      d:update({ meta = s.meta, input = inp })
      if inp and not d.state.artifact_info then
        M.inspect_async(inp, function(info)
          if info and active_dashboards[d.buf] == d and vim.api.nvim_buf_is_valid(d.buf) then
            d:update({ artifact_info = info })
          end
        end)
      end
    elseif err then
      d:update({ status = "error", error = err })
    end
  end, input and { input = input } or nil)
  return d
end

return M

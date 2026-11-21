local client = require("dexrs.client")
local config = require("dexrs.config")
local context = require("dexrs.context")
local util = require("dexrs.util")
local M = {}

local function snacks()
  if config.options.picker ~= "select" then
    local ok, picker = pcall(require, "snacks.picker")
    if ok then return picker end
  end
end

local function pick(picker, opts, tag)
  opts.format = "text"
  opts.layout = opts.layout or { preset = "ivy" }
  opts.confirm = function(p, item)
    p:close()
    if item then context.jump(item.dexrs_loc, nil, tag) end
  end
  return picker.pick(opts)
end

local function list_item(root, line)
  local kind, label, path, row, col, id, desc = line:match("^([^\t]+)\t([^\t]*)\t([^\t]+)\t(%d+)\t(%d+)\t(%d+)\t(.*)$")
  if not kind then return end
  local loc = { file = vim.fs.joinpath(root, path), lnum = tonumber(row), col = tonumber(col), exact = true }
  return {
    text = label .. (desc ~= "" and "  " .. desc or ""), file = loc.file, pos = { loc.lnum, loc.col },
    dexrs_loc = loc, kind = kind, id = tonumber(id), descriptor = desc,
  }
end

function M.members(root, kind, filter)
  local win = vim.api.nvim_get_current_win()
  client.ensure(root, function(s, err)
    if not s then return util.notify(err, vim.log.levels.ERROR) end
    if vim.api.nvim_get_current_win() ~= win then return end
    local args = { "list", "-export", root, "-kind", kind }
    if filter and filter ~= "" then vim.list_extend(args, { "-filter", filter }) end
    local title = "Dexrs " .. kind
    local picker = snacks()
    if picker then
      pick(picker, {
        title = title,
        finder = function(_, ctx)
          return require("snacks.picker.source.proc").proc({
            cmd = s.bin, args = args,
            transform = function(item) return list_item(root, item.text) or false end,
          }, ctx)
        end,
      })
      return
    end
    local limit = config.options.select_limit
    vim.list_extend(args, { "-limit", tostring(limit + 1) })
    local items = {}
    util.system(vim.list_extend({ s.bin }, args), {
      stdout = util.lines(function(line)
        local item = list_item(root, line)
        if item then items[#items + 1] = item end
      end),
    }, function(result)
      if vim.api.nvim_get_current_win() ~= win then return end
      if result.code ~= 0 then return util.notify(util.error(result, "could not list " .. kind), vim.log.levels.ERROR) end
      if #items > limit then
        vim.ui.input({ prompt = "Filter " .. kind .. ": ", default = filter }, function(query)
          if query and query ~= "" then
            if query == filter then
              util.notify("Too many matches; use a narrower filter", vim.log.levels.WARN)
            else
              M.members(root, kind, query)
            end
          end
        end)
      elseif #items == 0 then
        util.notify("No matching " .. kind)
      else
        vim.ui.select(items, { prompt = title, format_item = function(item) return item.text end }, function(item)
          if item then context.jump(item.dexrs_loc) end
        end)
      end
    end)
  end)
end

local function location_text(loc)
  local flag = loc.exact and "" or "[approx] "
  local kind = loc.kind and "[" .. loc.kind .. "] " or ""
  return flag .. kind .. (loc.text or "") .. (loc.note and "  (" .. loc.note .. ")" or "")
end

function M.locations(locs, title, ui, tag)
  local items = {}
  for _, loc in ipairs(locs) do
    if loc.lnum > 0 then
      items[#items + 1] = {
        dexrs_loc = loc, file = loc.file, pos = { loc.lnum, loc.col },
        end_pos = loc.end_lnum and { loc.end_lnum, loc.end_col } or nil,
        text = vim.fs.basename(loc.file) .. ":" .. loc.lnum .. "  " .. location_text(loc),
      }
    end
  end
  if #items == 0 then return util.notify("No locations: " .. title) end
  local picker = (not ui or ui == "picker") and snacks()
  if picker then
    return pick(picker, { title = title, items = items, layout = { preset = "telescope" } }, tag)
  end
  if not ui then
    return vim.ui.select(items, { prompt = title, format_item = function(item) return item.text end }, function(item)
      if item then context.jump(item.dexrs_loc, nil, tag) end
    end)
  end
  local qf = {}
  for i, item in ipairs(items) do
    local l = item.dexrs_loc
    qf[i] = {
      filename = l.file, lnum = l.lnum, col = l.col + 1, text = location_text(l),
      -- quickfix end columns are 1-based exclusive, like the map after conversion.
      end_lnum = l.end_lnum, end_col = l.end_col and l.end_col + 1,
      user_data = { exact = l.exact, kind = l.kind, note = l.note },
    }
  end
  vim.fn.setqflist({}, " ", { title = title, items = qf })
  if ui == "trouble" then
    local ok, trouble = pcall(require, "trouble")
    if ok then return trouble.open("quickfix") end
  end
  vim.cmd.copen()
end

return M

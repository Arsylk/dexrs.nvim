local M = {}
local api = vim.api
local function eq(expected, actual)
  assert(vim.deep_equal(expected, actual), ("expected %s, got %s"):format(vim.inspect(expected), vim.inspect(actual)))
end
local function wait(label, predicate)
  assert(vim.wait(10000, predicate, 15), "timed out: " .. label)
end

local function suite()
  local dexrs = require("dexrs")
  local config = require("dexrs.config")
  local root = config.plugin_root()
  local fx = root .. "/tests/fixture"
  local export, input = fx .. "/multidex", fx .. "/multidex.apk"
  local caller = export .. "/fixtures/multidex/Caller.java"
  local callee = export .. "/fixtures/multidex/Callee.java"
  local notices = {}
  vim.notify = function(msg, level)
    notices[#notices + 1] = msg
    if level == vim.log.levels.ERROR then io.stderr:write(msg .. "\n") end
  end
  local function edit(file)
    vim.cmd.edit(vim.fn.fnameescape(file))
  end
  edit(caller)
  eq(false, vim.bo.modifiable)
  eq(true, vim.bo.readonly)
  eq("jump to definition", vim.fn.maparg("<leader>dd", "n", false, true).desc)
  eq("jump to definition", vim.fn.maparg("gd", "n", false, true).desc)
  vim.keymap.set("n", "gd", function() end, { buffer = 0, desc = "LSP definition" })
  api.nvim_exec_autocmds("LspAttach", { buffer = 0 })
  wait("late LSP mapping", function()
    return vim.fn.maparg("gd", "n", false, true).desc == "jump to definition"
  end)
  eq({ "definition" }, vim.fn.getcompletion("Dexrs def", "cmdline"))
  local function command(args) vim.cmd("Dexrs " .. args) end
  command("input " .. vim.fn.fnameescape(input))
  local function goto_name(line, word)
    local text = api.nvim_buf_get_lines(0, line - 1, line, false)[1]
    api.nvim_win_set_cursor(0, { line, assert(text:find(word, 1, true)) - 1 })
  end
  goto_name(5, "compute")
  vim.cmd.Dexrs("definition")
  wait("cross-DEX jump", function() return api.nvim_buf_get_name(0) == callee end)
  eq(6, api.nvim_win_get_cursor(0)[1])
  wait("statusline", function() return dexrs.statusline() == "fixtures.multidex.Callee | compute" end)
  eq("compute", vim.fn.gettagstack().items[1].tagname)
  vim.cmd.pop()
  eq(caller, api.nvim_buf_get_name(0))
  eq(5, api.nvim_win_get_cursor(0)[1])
  goto_name(5, "compute")
  vim.cmd.Dexrs("definition")
  wait("second jump", function() return api.nvim_buf_get_name(0) == callee end)
  print("ok: definition, tag stack and statusline")

  command("references quickfix")
  wait("reference list", function() return #vim.fn.getqflist() == 1 end)
  local ref = vim.fn.getqflist()[1]
  eq(caller, api.nvim_buf_get_name(ref.bufnr))
  eq({ 5, 16, 5, 34 }, { ref.lnum, ref.col, ref.end_lnum, ref.end_col })
  eq(true, ref.user_data.exact)
  vim.cmd.cclose()
  print("ok: exact reference range in quickfix")

  local select_backend = vim.env.DEXRS_TEST_SNACKS ~= "1"
  for _, test in ipairs({
    { "classes", "fixtures.multidex.Callee", 3 },
    { "methods", "Callee;->compute", 6 },
    { "fields", "Callee;->NAME", 4 },
  }) do
    local command, filter, lnum = unpack(test)
    if select_backend then
      vim.ui.select = function(items, opts, done)
        eq("Dexrs " .. command, opts.prompt)
        local match
        for _, item in ipairs(items) do
          if item.dexrs_loc.file == callee and item.dexrs_loc.lnum == lnum then match = item end
        end
        done(assert(match, "picker item missing"))
      end
    end
    edit(caller)
    vim.cmd("Dexrs " .. command .. " " .. filter)
    if not select_backend then
      local picker
      wait("snacks " .. command, function()
        picker = require("snacks.picker").get()[1]
        return picker and #picker:items() > 0
      end)
      local match
      for _, item in ipairs(picker:items()) do
        if item.file == callee and item.pos[1] == lnum then match = item end
      end
      assert(match, "snacks item missing")
      picker.opts.confirm(picker, match)
    end
    wait(command .. " selection", function() return api.nvim_buf_get_name(0) == callee end)
    eq(lnum, api.nvim_win_get_cursor(0)[1])
    print("ok: " .. command .. " picker")
  end

  if vim.fn.executable(config.options.dexrs) == 1 then
    edit(caller)
    goto_name(5, "compute")
    vim.cmd.Dexrs("smali")
    wait("smali view", function() return vim.bo.filetype == "smali" end)
    assert(api.nvim_get_current_line():find("invoke%-static"), api.nvim_get_current_line())
    assert(api.nvim_get_current_line():find("# @0x", 1, true), "expected --offsets tag: " .. api.nvim_get_current_line())
    eq(false, vim.bo.modifiable)
    vim.cmd.Dexrs("smali")
    wait("back from smali", function() return api.nvim_buf_get_name(0) == caller end)
    eq({ 5, 15 }, api.nvim_win_get_cursor(0))
    local cached = vim.fs.find(function(name) return name:match("%.smali$") end,
      { path = export .. "/.dexrs-nvim/smali", type = "file", limit = math.huge })
    eq(1, #cached)
    print("ok: smali round trip with --offsets (cached in " .. vim.fs.basename(vim.fs.dirname(cached[1])) .. ")")
    if vim.env.DEXRS_TEST_EXPORT == "1" then
      vim.fn.mkdir(root .. "/.scratch", "p")
      local dir = assert(vim.uv.fs_mkdtemp(root .. "/.scratch/lua export-XXXXXX"))
      local ok, err = xpcall(function()
        command("export " .. vim.fn.fnameescape(fx .. "/indy.dex") .. " " .. vim.fn.fnameescape(dir))
        wait("export and index", function() return vim.uv.fs_stat(dir .. "/.dexrs-nvim/meta.json") end)
        eq(fx .. "/indy.dex", vim.fn.readfile(dir .. "/.dexrs-nvim/input")[1])
        assert(vim.uv.fs_stat(dir .. "/nav.jsonl"), "expected nav.jsonl from default export --nav")
        local meta = vim.json.decode(table.concat(vim.fn.readfile(dir .. "/.dexrs-nvim/meta.json"), "\n"))
        eq(true, meta.has_nav)
      end, debug.traceback)
      vim.fn.delete(dir, "rf")
      assert(ok, err)
      print("ok: export command (--nav + --progress=json)")
      -- Opening a .dex: the prompt's first choice exports it beside the file, with every plugin and nav.jsonl.
      local tmp = assert(vim.uv.fs_mkdtemp(root .. "/.scratch/lua open-XXXXXX"))
      local select = vim.ui.select
      ok, err = xpcall(function()
        local file = tmp .. "/app.dex"
        vim.uv.fs_copyfile(fx .. "/indy.dex", file)
        local prompted
        vim.ui.select = function(items, opts, cb) prompted = opts.prompt; cb(items[1], 1) end
        vim.cmd.edit(vim.fn.fnameescape(file))
        wait("open prompt", function() return prompted end)
        wait("export beside the file", function() return vim.uv.fs_stat(file .. ".dexrs/.dexrs-nvim/meta.json") end)
        assert(vim.uv.fs_stat(file .. ".dexrs/nav.jsonl"), "expected nav.jsonl beside opened .dex")
        local report = table.concat(vim.fn.readfile(file .. ".dexrs/report.json"), "\n")
        assert(report:find("string-decrypt", 1, true), "string-decrypt not enabled")
        eq("nofile", vim.bo.buftype)
        -- Reopening reuses the export without asking again for a re-export.
        vim.cmd("bwipe!")
        vim.cmd.edit(vim.fn.fnameescape(file))
        wait("reuse", function() return (vim.api.nvim_buf_get_lines(0, 3, 4, false)[1] or ""):find("reusing", 1, true) end)
        -- "Open normally" shows the bytes.
        vim.cmd("bwipe!")
        vim.ui.select = function(items, _, cb) cb(items[2], 2) end
        vim.cmd.edit(vim.fn.fnameescape(file))
        wait("plain open", function() return vim.bo.binary and (vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] or ""):sub(1, 3) == "dex" end)
        vim.cmd("bwipe!")
      end, debug.traceback)
      vim.ui.select = select
      vim.fn.delete(tmp, "rf")
      assert(ok, err)
      print("ok: opening a .dex")
    end
  else
    print("skip: smali/export (dexrs not executable)")
  end
end

function M.run()
  local ok, err = xpcall(suite, debug.traceback)
  if not ok then
    io.stderr:write(err .. "\n")
    vim.cmd.cquit()
    return
  end
  vim.cmd.qa()
end

return M

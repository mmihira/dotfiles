-- clice (https://github.com/clice-io/clice) support: the extension requests of its upstream
-- Neovim config (editors/nvim/lsp/clice.lua, v1.2.0), plus the cpplsp tools rebuilt on clice:
-- source/header switch, module dependents, buffer info, reindex and workspace symbols.
local M = {}

-- Prefer clice on PATH, else the unpacked release.
function M.executable()
  local path = vim.fn.exepath("clice")
  if path == "" then
    path = vim.fn.expand("~/c/tools/clice-1.2.0/bin/clice")
  end
  return path
end

---@param bufnr integer?
---@return vim.lsp.Client?
function M.client(bufnr)
  return vim.lsp.get_clients({ bufnr = bufnr or 0, name = "clice" })[1]
end

---@param client vim.lsp.Client
---@param bufnr integer
---@param method string
---@param params table
---@param on_result fun(result: any)
local function request(client, bufnr, method, params, on_result)
  local sent = client:request(method, params, function(err, result)
    if err then
      vim.notify(("%s: %s"):format(method, err.message), vim.log.levels.ERROR)
    else
      on_result(result)
    end
  end, bufnr)
  if not sent then
    vim.notify(("%s: clice is not running"):format(method), vim.log.levels.ERROR)
  end
end

-- Runs the clice CLI in the client's workspace and hands back its decoded JSON stdout.
---@param client vim.lsp.Client
---@param args string[]
---@param on_json fun(result: table)
local function run_cli(client, args, on_json)
  local cmd = vim.list_extend({ M.executable() }, args)
  vim.system(cmd, { cwd = client.config.root_dir, text = true }, function(out)
    vim.schedule(function()
      if out.code ~= 0 then
        local reason = vim.trim(out.stderr or ""):match("[^\n]*$")
        return vim.notify(("clice %s failed: %s"):format(args[1], reason), vim.log.levels.ERROR)
      end
      local ok, decoded = pcall(vim.json.decode, out.stdout, { luanil = { object = true, array = true } })
      if not ok then
        return vim.notify(("clice %s: unreadable output"):format(args[1]), vim.log.levels.ERROR)
      end
      on_json(decoded)
    end)
  end)
end

local function display_path(path)
  return vim.fn.fnamemodify(path, ":~:.")
end

-- Upstream: every page of the buffer's contexts, all from one listing epoch.
local function query_contexts(client, bufnr, on_contexts)
  local uri = vim.uri_from_bufnr(bufnr)
  local contexts, epoch = {}, nil
  local function fetch()
    request(client, bufnr, "clice/queryContext", { uri = uri, offset = #contexts }, function(page)
      if epoch and page.epoch ~= epoch then
        contexts, epoch = {}, nil
        return fetch()
      end
      epoch = page.epoch
      vim.list_extend(contexts, page.contexts)
      if #page.contexts > 0 and #contexts < page.total then
        fetch()
      else
        on_contexts(contexts, epoch)
      end
    end)
  end
  fetch()
end

-- One line describing the compilation context in use and where its command comes from
-- (database, host, default, borrowed or fallback).
local function describe_context(current)
  local command = current.command
  local source = ""
  if command ~= nil and command ~= vim.NIL then
    local from = command.from ~= nil
        and command.from ~= vim.NIL
        and (" from %s"):format(display_path(vim.uri_to_fname(command.from)))
      or ""
    source = ("; its command: %s%s"):format(command.source, from)
  end
  local context = current.context
  if context == nil or context == vim.NIL then
    return ("no compilation context for this file%s"):format(source)
  end
  local chosen = current.automatic and "picked automatically" or "chosen"
  return ("%s, %s (%s)%s"):format(context.label, context.description, chosen, source)
end

function M.show_context(client, bufnr)
  request(client, bufnr, "clice/currentContext", { uri = vim.uri_from_bufnr(bufnr) }, function(current)
    vim.notify("clice: " .. describe_context(current))
  end)
end

function M.reset_context(client, bufnr)
  request(client, bufnr, "clice/resetContext", { uri = vim.uri_from_bufnr(bufnr) }, function() end)
end

function M.switch_context(client, bufnr)
  local uri = vim.uri_from_bufnr(bufnr)
  query_contexts(client, bufnr, function(contexts, epoch)
    request(client, bufnr, "clice/currentContext", { uri = uri }, function(current)
      if current.epoch ~= epoch then
        return M.switch_context(client, bufnr)
      elseif #contexts == 0 then
        return vim.notify("clice: no compilation contexts for this file")
      end
      local active = current.context ~= vim.NIL and current.context or {}
      if not current.automatic then
        table.insert(contexts, 1, { automatic = true })
      end
      vim.ui.select(contexts, {
        prompt = "Compilation context",
        format_item = function(item)
          if item.automatic then
            return "Automatic"
          end
          local same = item.uri == active.uri
            and item.occurrence == active.occurrence
            and item.commandHash == active.commandHash
          return ("%s  %s%s"):format(item.label, item.description, same and " (in use)" or "")
        end,
      }, function(choice)
        if not choice then
          return
        elseif choice.automatic then
          return M.reset_context(client, bufnr)
        end
        request(client, bufnr, "clice/switchContext", {
          uri = uri,
          contextUri = choice.uri,
          occurrence = choice.occurrence,
          commandHash = choice.commandHash,
          epoch = epoch,
        }, function(result)
          if result.stale then
            vim.notify("clice: the contexts changed meanwhile, pick again", vim.log.levels.WARN)
          elseif not result.success then
            vim.notify("clice: failed to switch the compilation context", vim.log.levels.WARN)
          end
        end)
      end)
    end)
  end)
end

function M.switch_configuration(client, bufnr)
  local uri = vim.uri_from_bufnr(bufnr)
  request(client, bufnr, "clice/listConfigurations", { uri = uri }, function(list)
    if #list.configurations == 0 then
      return vim.notify("clice: the rules declare no build configurations")
    end
    local build = list.build ~= vim.NIL and list.build or nil
    vim.ui.select(list.configurations, {
      prompt = "Build configuration",
      format_item = function(name)
        local notes = {}
        if name == list.active then
          table.insert(notes, "active")
          if build then
            local directory = vim.fs.dirname(vim.uri_to_fname(build.databases[1]))
            table.insert(notes, "links to " .. display_path(directory))
          end
        elseif name == list.selected then
          table.insert(notes, "selected for the next start")
        end
        if name == list.defaultConfiguration then
          table.insert(notes, "default")
        end
        if build and name == build.configuration then
          table.insert(notes, ("the links of %s resolve here"):format(list.active))
        end
        return #notes == 0 and name or ("%s (%s)"):format(name, table.concat(notes, ", "))
      end,
    }, function(name)
      if not name then
        return
      end
      request(client, bufnr, "clice/switchConfiguration", { name = name, uri = uri }, function(result)
        if not result.success then
          vim.notify(("clice: cannot switch the build configuration: %s"):format(result.reason), vim.log.levels.WARN)
        end
      end)
    end)
  end)
end

-- Opens the file the buffer pairs with: a header's source, a source's header, a module's
-- interface (.cppm) or implementation (.cpp). Offers a choice when several qualify.
function M.switch_source_header(client, bufnr)
  request(client, bufnr, "clice/counterparts", { uri = vim.uri_from_bufnr(bufnr) }, function(result)
    local function open(uri)
      vim.cmd.edit(vim.fn.fnameescape(vim.uri_to_fname(uri)))
    end
    if result.preferred and result.preferred ~= vim.NIL then
      return open(result.preferred)
    elseif #result.candidates == 0 then
      return vim.notify("clice: no counterpart of this file found")
    end
    vim.ui.select(result.candidates, {
      prompt = "File to open",
      format_item = function(candidate)
        return ("%s  (%s)"):format(display_path(vim.uri_to_fname(candidate.uri)), table.concat(candidate.reasons, ", "))
      end,
    }, function(choice)
      if choice then
        open(choice.uri)
      end
    end)
  end)
end

-- Telescope picker over the files a change to this buffer's file reaches: its includers and
-- importers, transitively. `--fresh` first reindexes files whose content changed.
-- clice leaves directDependents empty for a module's importers, so the transitive list is the
-- one to show; direct ones are only marked.
function M.dependents(client, bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr)
  run_cli(client, { "query", "impact-analysis", file, "--fresh" }, function(answer)
    local result = answer.result or {}
    local transitive = result.transitiveDependents or {}
    if #transitive == 0 then
      return vim.notify("clice: nothing depends on " .. display_path(file))
    end
    local direct = {}
    for _, path in ipairs(result.directDependents or {}) do
      direct[path] = true
    end
    table.sort(transitive)

    local pickers = require("telescope.pickers")
    local finders = require("telescope.finders")
    local conf = require("telescope.config").values
    local entry_display = require("telescope.pickers.entry_display")
    local displayer = entry_display.create({ separator = "  ", items = { { width = 6 }, { remaining = true } } })

    pickers
      .new({}, {
        prompt_title = ("Dependents of %s (%d files, %d modules)"):format(
          vim.fn.fnamemodify(file, ":t"),
          #transitive,
          #(result.affectedModules or {})
        ),
        finder = finders.new_table({
          results = transitive,
          entry_maker = function(path)
            local relative = display_path(path)
            return {
              value = path,
              path = path,
              filename = path,
              ordinal = relative,
              display = function()
                return displayer({ { direct[path] and "direct" or "", "Identifier" }, { relative, "Normal" } })
              end,
            }
          end,
        }),
        sorter = conf.generic_sorter({}),
        previewer = conf.file_previewer({}),
      })
      :find()
  end)
end

-- Scratch tab with the buffer's compilation context, its compile command from the database and
-- what the index holds for the file. `q` closes it.
function M.buffer_info(client, bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr)
  local root = client.config.root_dir
  local function shorten(text)
    return (text:gsub(vim.pesc(root .. "/"), ""):gsub(vim.pesc(vim.env.HOME), "~"))
  end

  request(client, bufnr, "clice/currentContext", { uri = vim.uri_from_bufnr(bufnr) }, function(current)
    run_cli(client, { "command", file, "--json" }, function(commands)
      vim.system({ M.executable(), "index", "file", file }, { cwd = root, text = true }, function(index)
        vim.schedule(function()
          local lines = {
            "file       " .. shorten(file),
            "workspace  " .. root,
            "context    " .. describe_context(current),
            "",
          }
          for _, command in ipairs(commands.commands or {}) do
            table.insert(lines, "database   " .. shorten(command.database or "(none)"))
            for _, arg in ipairs(command.entry and command.entry.arguments or {}) do
              table.insert(lines, "  " .. shorten(arg))
            end
            table.insert(lines, "")
          end
          table.insert(lines, "index")
          for _, line in ipairs(vim.split(vim.trim(index.stdout ~= "" and index.stdout or index.stderr), "\n")) do
            table.insert(lines, "  " .. shorten(line))
          end

          vim.cmd("tabnew")
          local info = vim.api.nvim_get_current_buf()
          vim.bo[info].buftype = "nofile"
          vim.bo[info].bufhidden = "wipe"
          vim.bo[info].swapfile = false
          vim.api.nvim_buf_set_lines(info, 0, -1, false, lines)
          vim.bo[info].modifiable = false
          vim.api.nvim_buf_set_name(info, "clice-info://" .. shorten(file))
          vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = info, silent = true })
        end)
      end)
    end)
  end)
end

-- Regenerates the compile database (`xmake clice`, when the project defines that task) and
-- brings the index up to date through the running server. Unchanged files cost nothing: the
-- index is content-hashed, so a no-op run takes about a second.
function M.reindex(client)
  local root = client.config.root_dir
  local function index()
    local started = vim.uv.hrtime()
    vim.system({ M.executable(), "index", "--workspace", ".", "--json" }, { cwd = root, text = true }, function(out)
      vim.schedule(function()
        -- Exit 1 still carries a report when units failed. Through a running server the report
        -- holds only `failed`, and the server keeps listing units that failed in its background
        -- indexing (in ove, the hot-reload *dll.cpp units) on every run.
        local ok, report = pcall(vim.json.decode, out.stdout or "")
        if not ok or type(report) ~= "table" then
          return vim.notify("clice index failed:\n" .. vim.trim(out.stderr or ""), vim.log.levels.ERROR)
        end
        local failed = #(report.failed or {})
        local indexed = report.indexedTus and ("%d units indexed, "):format(report.indexedTus) or ""
        vim.notify(
          ("clice: index up to date (%s%.1f s)%s"):format(
            indexed,
            (vim.uv.hrtime() - started) / 1e9,
            failed > 0 and ("; %d units fail to compile"):format(failed) or ""
          ),
          failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO
        )
      end)
    end)
  end

  local xmake_file = root .. "/xmake.lua"
  local defines_task = vim.fn.filereadable(xmake_file) == 1
    and table.concat(vim.fn.readfile(xmake_file), "\n"):find('task%(%s*"clice"') ~= nil
  if not defines_task then
    return index()
  end
  vim.notify("clice: regenerating the compile database")
  vim.system({ "xmake", "clice" }, { cwd = root, text = true }, function(out)
    vim.schedule(function()
      if out.code ~= 0 then
        return vim.notify("xmake clice failed:\n" .. vim.trim(out.stdout .. out.stderr), vim.log.levels.ERROR)
      end
      index()
    end)
  end)
end

-- Restarts clice when it asks to: what it was started on changed (clice.toml, the compile
-- database). Needs `:lsp restart` (Neovim 0.12).
local restarts = vim.fn.exists(":lsp") == 2

M.capabilities = restarts and { experimental = { restartServer = true } } or {}

M.handlers = restarts
    and {
      ["clice/restartServer"] = function()
        vim.schedule(function()
          vim.cmd("lsp restart clice")
        end)
        return vim.NIL
      end,
    }
  or {}

-- Kinds the symbol picker lists: the type and function names one searches for.
local SYMBOL_KINDS = { Struct = true, Class = true, Union = true, Enum = true, Function = true, Method = true }

-- Per project root: the picker's entries, the index stamp they were read at, and whether a
-- reload is running.
local symbol_cache = {}

-- Modification time of the index database, which changes whenever clice writes to the index.
-- nil when the layout (.clice/cache/v<N>/index/<configuration>/index.mdb) is not found, which
-- disables caching.
local function index_stamp(root)
  local stamp
  for _, path in ipairs(vim.fn.glob(root .. "/.clice/cache/*/index/*/index.mdb", false, true)) do
    local stat = vim.uv.fs_stat(path)
    if stat then
      stamp = math.max(stamp or 0, stat.mtime.sec * 1e9 + stat.mtime.nsec)
    end
  end
  return stamp
end

-- Reads the project's symbols from `clice query symbol-search` (about 2 s on ove, nearly all of
-- it in the clice process; decoding takes about 0.1 s) and caches them.
local function load_symbols(client, on_entries)
  local root = client.config.root_dir
  local cache = symbol_cache[root] or {}
  symbol_cache[root] = cache
  if cache.loading then
    return
  end
  cache.loading = true
  local stamp = index_stamp(root)
  run_cli(client, { "query", "symbol-search", "--limit", "100000000" }, function(answer)
    local prefix = root .. "/"
    local entries = {}
    for _, symbol in ipairs(answer.result and answer.result.symbols or {}) do
      if SYMBOL_KINDS[symbol.kind] and vim.startswith(symbol.file, prefix) then
        entries[#entries + 1] = {
          kind = symbol.kind,
          name = symbol.name,
          container = symbol.container,
          file = symbol.file,
          relative = symbol.file:sub(#prefix + 1),
          line = symbol.line,
        }
      end
    end
    cache.entries, cache.stamp, cache.loading = entries, stamp, false
    if on_entries then
      on_entries(entries)
    end
  end)
  -- run_cli reports a failure without calling back; let the next open retry
  vim.defer_fn(function()
    cache.loading = false
  end, 30000)
end

-- Struct, class, enum and function definitions in the project, fuzzy-matched by name.
-- `workspace/symbol` can't serve a local fuzzy picker: clice answers at most 100 symbols per
-- query, so the picker lists clice's whole index instead. Symbols outside the project root
-- (libc++, packages, the SDK) are left out. Once loaded, the list opens at once; when the index
-- has changed since (clice reindexes on save) it is reloaded in the background, so a symbol
-- added since the last load shows from the next open.
function M.workspace_symbols(client)
  local root = client.config.root_dir
  local cached = symbol_cache[root]

  local function pick(entries)
    local pickers = require("telescope.pickers")
    local finders = require("telescope.finders")
    local conf = require("telescope.config").values
    local entry_display = require("telescope.pickers.entry_display")
    local displayer = entry_display.create({
      separator = "  ",
      items = { { width = 8 }, { width = 40 }, { width = 36 }, { remaining = true } },
    })
    pickers
      .new({}, {
        prompt_title = ("Symbols (%d)"):format(#entries),
        finder = finders.new_table({
          results = entries,
          entry_maker = function(symbol)
            return {
              value = symbol,
              ordinal = symbol.name,
              filename = symbol.file,
              lnum = symbol.line,
              display = function()
                return displayer({
                  { symbol.kind, "TelescopeResultsIdentifier" },
                  { symbol.name, "TelescopeResultsFunction" },
                  { symbol.container or "", "TelescopeResultsComment" },
                  { symbol.relative .. ":" .. symbol.line, "TelescopeResultsLineNr" },
                })
              end,
            }
          end,
        }),
        sorter = conf.generic_sorter({}),
        previewer = false,
      })
      :find()
  end

  if not (cached and cached.entries) then
    return load_symbols(client, pick)
  end
  pick(cached.entries)
  local stamp = index_stamp(root)
  if not stamp or stamp ~= cached.stamp then
    load_symbols(client)
  end
end

function M.on_attach(client, bufnr)
  local function command(name, fn, opts)
    vim.api.nvim_buf_create_user_command(bufnr, name, fn, vim.tbl_extend("keep", opts or {}, { desc = name }))
  end
  command("LspCliceShowContext", function()
    M.show_context(client, bufnr)
  end, { desc = "Show the compilation context in use" })
  command("LspCliceSwitchContext", function()
    M.switch_context(client, bufnr)
  end, { desc = "Switch the compilation context" })
  command("LspCliceResetContext", function()
    M.reset_context(client, bufnr)
  end, { desc = "Use the automatic compilation context" })
  command("LspCliceSwitchConfiguration", function()
    M.switch_configuration(client, bufnr)
  end, { desc = "Switch the build configuration" })
  command("LspCliceRefactor", function(opts)
    vim.lsp.buf.code_action({ context = { only = { opts.args } }, apply = true })
  end, {
    nargs = 1,
    complete = function(lead)
      return vim.tbl_filter(function(kind)
        return (vim.startswith(kind, "refactor.") or kind == "source.fixAll") and vim.startswith(kind, lead)
      end, client.server_capabilities.codeActionProvider.codeActionKinds)
    end,
    desc = "Apply the refactoring of a code action kind",
  })
  command("LspCliceSwitchSourceHeader", function()
    M.switch_source_header(client, bufnr)
  end, { desc = "Switch between source and header, or module interface and implementation" })
  command("CliceDependents", function()
    M.dependents(client, bufnr)
  end, { desc = "Telescope picker of the files a change to this file reaches" })
  command("CliceBufferInfo", function()
    M.buffer_info(client, bufnr)
  end, { desc = "Show clice's compile command and index records for this buffer" })
  command("CliceSymbols", function()
    M.workspace_symbols(client)
  end, { desc = "Fuzzy-find a struct, class, enum or function in the project" })
  command("CliceReindex", function()
    M.reindex(client)
  end, { desc = "Regenerate the compile database and bring the clice index up to date" })
end

return M

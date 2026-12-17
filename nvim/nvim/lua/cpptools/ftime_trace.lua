local M = {}

local TOP_N = 15
local ENTT_TOP_N = 5
local ROLLUP_TOP_N = 12
local ROOTS_TOP_N = 12

-- ── file discovery ────────────────────────────────────────────────────────────

local function split_path(p)
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    parts[#parts + 1] = seg
  end
  return parts
end

-- Number of trailing path components two component-lists share.
local function suffix_match_len(a, b)
  local n, ia, ib = 0, #a, #b
  while ia >= 1 and ib >= 1 and a[ia] == b[ib] do
    n, ia, ib = n + 1, ia - 1, ib - 1
  end
  return n
end

local function find_trace_file(bufpath)
  local cwd = vim.fn.getcwd()
  local objs_dir = cwd .. "/build/.objs"
  if vim.fn.isdirectory(objs_dir) == 0 then
    return nil, "build/.objs not found — has the project been built?"
  end

  local basename = vim.fn.fnamemodify(bufpath, ":t")

  local cmd = string.format(
    "find %s -name %s 2>/dev/null",
    vim.fn.shellescape(objs_dir),
    vim.fn.shellescape(basename .. ".json")
  )
  local results = vim.fn.systemlist(cmd)

  if not results or #results == 0 then
    return nil, "no trace file for " .. basename .. " (recompile with -ftime-trace)"
  end

  if #results == 1 then
    return results[1], nil
  end

  -- Multiple matches share a basename (same filename in different dirs). The
  -- trace path embeds the source's path, e.g.
  --   src/entities/fog/statetree.cpp
  -- → build/.objs/<target>/macosx/arm64/debug/src/entities/fog/statetree.cpp.json
  -- so prefer the candidate sharing the most trailing components with the
  -- buffer's path; break ties by most recently modified.
  local buf_parts = split_path(bufpath)
  local best, best_len, best_mtime = results[1], -1, -1
  for _, path in ipairs(results) do
    local stripped = path:gsub("%.json$", "")
    local len = suffix_match_len(buf_parts, split_path(stripped))
    local mtime = vim.fn.getftime(path)
    if len > best_len or (len == best_len and mtime > best_mtime) then
      best, best_len, best_mtime = path, len, mtime
    end
  end

  return best, nil
end

-- ── symbol classification ───────────────────────────────────────────────────--

local function classify_symbol_source(detail)
  if detail:find("entt::", 1, true) then return "entt" end
  if detail:find("std::", 1, true) then return "std" end
  if detail:find("boost::", 1, true) then return "boost" end
  if detail:find("llvm::", 1, true) then return "llvm" end
  if detail:find("clang::", 1, true) then return "clang" end

  local ns = detail:match("([%a_][%w_]*)::")
  if ns then
    return ns
  end

  if detail:match("^[%w_]+$") then
    return "local"
  end

  return "other"
end

-- Namespaces that belong to the toolchain / third-party libs, not the project.
-- Used to find the *innermost user type* that a std/entt template is built on.
local THIRD_PARTY = {
  std = true, __1 = true, __2 = true, entt = true, boost = true, llvm = true,
  clang = true, fmt = true, spdlog = true, glm = true, raylib = true,
  libassert = true, cpptrace = true, v1 = true, v2 = true, detail = true,
  internal = true, __detail = true, chrono = true, ranges = true,
  filesystem = true, this_thread = true,
}

-- Pull the first project-owned `ns::Type` out of a mangled-ish detail string.
-- e.g. std::vector<statetree::callBackData>::push_back -> "statetree::callBackData"
--      entt::internal::stripped_type_name<cmp::pacingstate> -> "cmp::pacingstate"
-- Returns nil when the symbol involves no user type (pure std/entt machinery).
local function extract_user_type(detail)
  for ns, ty in detail:gmatch("([%a_][%w_]*)::([%a_][%w_]*)") do
    if not THIRD_PARTY[ns] then
      return ns .. "::" .. ty
    end
  end
  return nil
end

-- ── self-time reconstruction ──────────────────────────────────────────────────
-- -ftime-trace emits strictly-nested duration events per thread, and a parent's
-- `dur` includes every child's `dur`. Summing raw `dur` therefore counts nested
-- work many times over. We rebuild the per-thread tree and compute each event's
-- self-time = dur - Σ(direct children dur), which is the real, additive cost.

local function compute_self_times(events)
  local by_tid = {}
  for _, e in ipairs(events) do
    local t = e.tid or 0
    local list = by_tid[t]
    if not list then
      list = {}
      by_tid[t] = list
    end
    list[#list + 1] = e
  end

  for _, list in pairs(by_tid) do
    -- parent before child: earlier start first, longer span first on ties
    table.sort(list, function(a, b)
      if a.ts ~= b.ts then return a.ts < b.ts end
      return a.dur > b.dur
    end)

    local stack = {}
    for _, e in ipairs(list) do
      local s = e.ts
      while #stack > 0 and (stack[#stack].ts + stack[#stack].dur) <= s do
        stack[#stack] = nil
      end
      local parent = stack[#stack]
      if parent then
        parent.__csum = (parent.__csum or 0) + e.dur
        e.__pname = parent.name
      end
      stack[#stack + 1] = e
    end
  end

  for _, e in ipairs(events) do
    local self_us = e.dur - (e.__csum or 0)
    e.__self = self_us > 0 and self_us or 0
  end
end

-- ── aggregation helpers ─────────────────────────────────────────────────────--

local function add_time(map, key, dur)
  map[key] = (map[key] or 0) + dur
end

-- accumulate {self, count} per key
local function add_sc(map, key, self_us)
  local e = map[key]
  if e then
    e.self = e.self + self_us
    e.count = e.count + 1
  else
    map[key] = { self = self_us, count = 1 }
  end
end

-- accumulate {incl, count} per key (roots: only inclusive is meaningful)
local function add_incl(map, key, incl_us)
  local e = map[key]
  if e then
    e.incl = e.incl + incl_us
    e.count = e.count + 1
  else
    map[key] = { incl = incl_us, count = 1 }
  end
end

local function make_bucket()
  return {
    self_us      = 0,   -- Σ self-time (real, additive cost)
    entt_self    = 0,
    by_detail    = {},  -- detail -> {self, count}
    entt_detail  = {},
    other_sources = {}, -- source -> self_us
    by_user_type = {},  -- "ns::Type" -> {self, count}
  }
end

local function add_detail(bucket, detail, self_us)
  local source = classify_symbol_source(detail)

  bucket.self_us = bucket.self_us + self_us
  add_sc(bucket.by_detail, detail, self_us)

  if source == "entt" then
    bucket.entt_self = bucket.entt_self + self_us
    add_sc(bucket.entt_detail, detail, self_us)
  else
    add_time(bucket.other_sources, source, self_us)
  end

  local ut = extract_user_type(detail)
  if ut then
    add_sc(bucket.by_user_type, ut, self_us)
  end
end

local function bucket_other_self(b)
  return math.max(0, b.self_us - b.entt_self)
end

-- ── JSON analysis ─────────────────────────────────────────────────────────────

local INST = { InstantiateClass = true, InstantiateFunction = true }

local function analyze(trace_path)
  local raw = vim.fn.readfile(trace_path)
  if not raw or #raw == 0 then
    return nil, "could not read trace file"
  end

  local ok, data = pcall(vim.json.decode, table.concat(raw, ""))
  if not ok then
    return nil, "JSON parse error: " .. tostring(data)
  end

  local events = {}
  for _, ev in ipairs(data.traceEvents or {}) do
    if ev.ph == "X" and ev.dur and ev.dur > 0 then
      events[#events + 1] = ev
    end
  end

  compute_self_times(events)

  local r = {
    total_us        = 0,
    frontend_us     = 0,
    backend_us      = 0,
    untagged_us     = 0,    -- Frontend scope self-time: sema/lookup, no finer timer
    debug_self_us   = 0,    -- DebugType self-time (DWARF type info, a -g cost)
    debug_n         = 0,
    extspec_self_us = 0,    -- Load External Specializations (module deserialization)
    extspec_n       = 0,
    parse_class_self_us    = 0,
    parse_class_n          = 0,
    parse_template_self_us = 0,
    parse_template_n       = 0,
    parses          = {},   -- detail -> {self, count} for ParseClass + ParseTemplate
    instantiations  = make_bucket(),
    codegen         = make_bucket(),
    opt_funcs       = {},   -- detail -> inclusive us
    sources         = {},   -- filename -> inclusive us
    module_loads    = {},
    module_compiles = {},
    inst_roots      = {},   -- detail -> {incl, count}
  }

  for _, ev in ipairs(events) do
    local name    = ev.name or ""
    local dur     = ev.dur
    local self_us = ev.__self or dur
    local detail  = ev.args and ev.args.detail or ""

    if name == "ExecuteCompiler" or name == "Total ExecuteCompiler" then
      if dur > r.total_us then r.total_us = dur end

    elseif name == "Frontend" then
      -- clang records the frontend as multiple sequential scopes (parse/sema,
      -- then AST→IR codegen); sum them for true wall-clock frontend time.
      r.frontend_us = r.frontend_us + dur
      -- self-time of the Frontend scope = frontend work not wrapped in any named
      -- child timer (name lookup, overload resolution, arg deduction, misc sema).
      r.untagged_us = r.untagged_us + self_us

    elseif name == "Backend" then
      r.backend_us = r.backend_us + dur

    elseif name == "DebugType" then
      r.debug_self_us = r.debug_self_us + self_us
      r.debug_n = r.debug_n + 1

    elseif name:find("^Load External Specializations") then
      r.extspec_self_us = r.extspec_self_us + self_us
      r.extspec_n = r.extspec_n + 1

    elseif name == "ParseClass" then
      r.parse_class_self_us = r.parse_class_self_us + self_us
      r.parse_class_n = r.parse_class_n + 1
      if detail ~= "" then add_sc(r.parses, detail, self_us) end

    elseif name == "ParseTemplate" then
      r.parse_template_self_us = r.parse_template_self_us + self_us
      r.parse_template_n = r.parse_template_n + 1
      if detail ~= "" then add_sc(r.parses, detail, self_us) end

    elseif INST[name] and detail ~= "" then
      add_detail(r.instantiations, detail, self_us)
      -- a root is the outermost instantiation of a stack: its parent (if any)
      -- is not itself an instantiation. These map back to a construct in source.
      local pname = ev.__pname
      if not pname or not INST[pname] then
        add_incl(r.inst_roots, detail, dur)
      end

    elseif name == "CodeGen Function" and detail ~= "" then
      add_detail(r.codegen, detail, self_us)

    elseif name == "OptFunction" and detail ~= "" then
      add_time(r.opt_funcs, detail, dur)  -- inclusive: total time to optimize fn

    elseif name == "Source" and detail ~= "" then
      local short = detail:match("[^/]+$") or detail
      add_time(r.sources, short, dur)     -- inclusive: cost incl transitive includes

    elseif name == "Module Load" and detail ~= "" then
      add_time(r.module_loads, detail, dur)

    elseif name == "Module Compile" and detail ~= "" then
      add_time(r.module_compiles, detail, dur)
    end
  end

  return r, nil
end

-- ── formatting ──────────────────────────────────────────────────────────────--

local function fmt_ms(us)
  local ms = us / 1000
  if ms >= 10000 then
    return string.format("%.2f s", ms / 1000)
  end
  return string.format("%.1f ms", ms)
end

local function fmt_pct(part, total)
  if not total or total == 0 then return nil end
  local value = part / total * 100
  if value >= 10 then
    return string.format("%.0f%%", value)
  end
  return string.format("%.1f%%", value)
end

local function pct(part, total)
  local s = fmt_pct(part, total)
  return s and (" (" .. s .. ")") or ""
end

local function pct_of(part, total, label)
  local s = fmt_pct(part, total)
  return s and string.format(" (%s of %s)", s, label) or ""
end

-- ── ranking ───────────────────────────────────────────────────────────────--

local function top_n_entries(map, n, value_fn)
  local list = {}
  for k, v in pairs(map) do
    local score = value_fn and value_fn(v) or v
    local inserted = false

    for i = 1, #list do
      local existing = value_fn and value_fn(list[i].val) or list[i].val
      if score > existing then
        table.insert(list, i, { key = k, val = v })
        inserted = true
        break
      end
    end

    if not inserted and #list < n then
      list[#list + 1] = { key = k, val = v }
    end

    if inserted and #list > n then
      table.remove(list)
    end
  end

  return list
end

local function by_self(v) return v.self end
local function by_incl(v) return v.incl end

-- ── rendering ─────────────────────────────────────────────────────────────--

local function render_ranked_list(ln, title, items, row_fn)
  if #items == 0 then return end
  ln("### " .. title)
  ln()
  for i, e in ipairs(items) do
    ln(string.format("%d. %s", i, row_fn(e)))
  end
  ln()
end

local function render_frontend_bucket(ln, totalUs, bucket, opts)
  if bucket.self_us == 0 then return end

  local otherSelf = bucket_other_self(bucket)

  ln("## " .. opts.section_title)
  ln()
  ln(string.format("- Total %s: self **%s**%s",
    opts.summary_label, fmt_ms(bucket.self_us),
    pct_of(bucket.self_us, totalUs, "total")))
  if bucket.entt_self > 0 then
    ln(string.format("- `entt`: self **%s**%s",
      fmt_ms(bucket.entt_self), pct_of(bucket.entt_self, bucket.self_us, opts.summary_label)))
  end
  if otherSelf > 0 then
    ln(string.format("- Other: self **%s**%s",
      fmt_ms(otherSelf), pct_of(otherSelf, bucket.self_us, opts.summary_label)))
  end
  ln()

  render_ranked_list(ln, "Slowest `entt` " .. opts.entt_items_title .. " (self)",
    top_n_entries(bucket.entt_detail, ENTT_TOP_N, by_self),
    function(e)
      return string.format("**%s** self%s · %d× — `%s`",
        fmt_ms(e.val.self), pct_of(e.val.self, bucket.entt_self, "entt self"),
        e.val.count, e.key)
    end)

  render_ranked_list(ln, "Other " .. opts.sources_title .. " (self)",
    top_n_entries(bucket.other_sources, TOP_N, nil),
    function(e)
      return string.format("**%s** self%s — `%s`",
        fmt_ms(e.val), pct_of(e.val, otherSelf, "other self"), e.key)
    end)

  render_ranked_list(ln, "Slowest " .. opts.all_items_title .. " (self)",
    top_n_entries(bucket.by_detail, TOP_N, by_self),
    function(e)
      return string.format("**%s** self%s · %d× — `%s`",
        fmt_ms(e.val.self), pct_of(e.val.self, totalUs, "total"),
        e.val.count, e.key)
    end)
end

local function merge_sc(into, from)
  for k, v in pairs(from) do
    local e = into[k]
    if e then
      e.self = e.self + v.self
      e.count = e.count + v.count
    else
      into[k] = { self = v.self, count = v.count }
    end
  end
end

local function render(r, filename, trace_path)
  local out = {}
  local function ln(s) table.insert(out, s or "") end

  local tot = r.total_us

  ln("# Compile Time Analysis — " .. filename)
  ln()
  local mtime = vim.fn.getftime(trace_path)
  local ts = mtime > 0 and os.date("%Y-%m-%d %H:%M:%S", mtime) or "unknown"
  ln("> `" .. trace_path .. "`  ")
  ln("> Built: " .. ts)
  ln()

  -- ── summary (fixed-width table: ms and % right-aligned into columns) ──
  ln("## Summary")
  ln()

  -- Everything below is self-time, a clean partition of `tot`, so % is taken
  -- against total throughout — consistent for .cpp and .cppm alike (module
  -- units do heavy codegen/debug-info *outside* the Frontend scope, so a
  -- "% of frontend" denominator would overshoot 100%).
  local OF_TOTAL = "of total"
  local srows = {}
  -- qual: percentage qualifier; note: trailing tag. hdr rows are group separators.
  local function srow(label, us, denom, qual, note)
    srows[#srows + 1] = {
      label = label,
      val   = fmt_ms(us),
      pct   = denom and fmt_pct(us, denom) or nil,
      qual  = qual,
      note  = note,
    }
  end
  local function shdr(text) srows[#srows + 1] = { hdr = text } end

  -- ── phases: partition total wall-clock (sum to ~100%) ──
  srow("Total", tot)
  srow("Frontend", r.frontend_us, tot, OF_TOTAL)
  srow("Backend", r.backend_us, tot, OF_TOTAL)
  -- whatever isn't Frontend/Backend: startup, driver, and the pre-frontend
  -- module-emission phase that dominates .cppm builds.
  local setup = math.max(0, tot - r.frontend_us - r.backend_us)
  srow("Other (setup, modules)", setup, tot, OF_TOTAL)

  -- ── self-time by work category (cross-phase slices of total) ──
  shdr("Self-time by category:")
  local function brow(label, b)
    if b.self_us == 0 then return end
    srow(label, b.self_us, tot, OF_TOTAL)
    if b.entt_self > 0 then srow("  entt", b.entt_self, b.self_us, "of self") end
    local os_ = bucket_other_self(b)
    if os_ > 0 then srow("  other", os_, b.self_us, "of self") end
  end
  brow("Template Instantiations", r.instantiations)
  brow("CodeGen", r.codegen)

  local function catrow(label, self_us, n)
    if self_us <= 0 then return end
    srow(label, self_us, tot, OF_TOTAL, n and n > 0 and (n .. "×") or nil)
  end
  catrow("Parse class", r.parse_class_self_us, r.parse_class_n)
  catrow("Parse template", r.parse_template_self_us, r.parse_template_n)
  catrow("Debug-info (DebugType)", r.debug_self_us, r.debug_n)
  catrow("External specializations", r.extspec_self_us, r.extspec_n)
  catrow("Frontend sema (untagged)", r.untagged_us)

  local lw, vw, pw = 0, 0, 0
  for _, s in ipairs(srows) do
    if not s.hdr then
      lw = math.max(lw, #s.label)
      vw = math.max(vw, #s.val)
      pw = math.max(pw, s.pct and #s.pct or 0)
    end
  end

  ln("```")
  for _, s in ipairs(srows) do
    if s.hdr then
      ln("")
      ln(s.hdr)
    else
      local line = s.label .. string.rep(" ", lw - #s.label)
        .. "   " .. string.rep(" ", vw - #s.val) .. s.val
      if s.pct then
        line = line .. "   " .. string.rep(" ", pw - #s.pct) .. s.pct
        if s.qual then line = line .. " " .. s.qual end
      end
      if s.note then line = line .. string.rep(" ", s.pct and 3 or 6) .. s.note end
      ln(line)
    end
  end
  ln("```")
  ln()

  local function list_section(title, items, row_fn)
    if #items == 0 then return end
    ln("## " .. title)
    ln()
    for i, e in ipairs(items) do
      ln(string.format("%d. %s", i, row_fn(e)))
    end
    ln()
  end

  -- ── actionable: cost attributed to the user's own types ──
  local user_types = {}
  merge_sc(user_types, r.instantiations.by_user_type)
  merge_sc(user_types, r.codegen.by_user_type)
  list_section("What to tackle — cost attributed to your types",
    top_n_entries(user_types, ROLLUP_TOP_N, by_self),
    function(e)
      return string.format("**%s** self%s · %d× — `%s`",
        fmt_ms(e.val.self), pct_of(e.val.self, tot, "total"),
        e.val.count, e.key)
    end)
  if next(user_types) ~= nil then
    ln("_Self-time of template work whose operands are your types, rolled up across std/entt wrappers. Reducing these types (size, members, header weight) is the lever you control._")
    ln()
  end

  -- ── actionable: outermost instantiation per stack (maps to a source construct) ──
  list_section("Instantiation entry points (roots)",
    top_n_entries(r.inst_roots, ROOTS_TOP_N, by_incl),
    function(e)
      return string.format("**%s** incl · %d× — `%s`",
        fmt_ms(e.val.incl), e.val.count, e.key)
    end)
  if next(r.inst_roots) ~= nil then
    ln("_Outermost instantiation of each stack — the construct your code triggered directly (an `emplace<T>`, a `push_back`, a builder call). Ranked by inclusive time (the whole subtree it pulls in)._")
    ln()
  end

  local srcs = top_n_entries(r.sources, TOP_N, nil)
  list_section("Slowest Included Files (inclusive)", srcs, function(e)
    return string.format("**%s**%s — `%s`", fmt_ms(e.val), pct(e.val, tot), e.key)
  end)

  list_section("Slowest Parses (self)",
    top_n_entries(r.parses, TOP_N, by_self),
    function(e)
      return string.format("**%s** self%s · %d× — `%s`",
        fmt_ms(e.val.self), pct_of(e.val.self, tot, "total"),
        e.val.count, e.key)
    end)

  -- ── detailed breakdowns (self-ranked) ──
  render_frontend_bucket(ln, tot, r.instantiations, {
    section_title    = "Template Instantiations",
    summary_label    = "template instantiations",
    entt_items_title = "Template Instantiations",
    sources_title    = "Template Instantiation Sources",
    all_items_title  = "Template Instantiations",
  })

  render_frontend_bucket(ln, tot, r.codegen, {
    section_title    = "CodeGen",
    summary_label    = "codegen",
    entt_items_title = "CodeGen Functions",
    sources_title    = "CodeGen Sources",
    all_items_title  = "CodeGen Functions",
  })

  local opt = top_n_entries(r.opt_funcs, TOP_N, nil)
  list_section("Slowest Optimizer Functions (inclusive)", opt, function(e)
    return string.format("**%s**%s — `%s`", fmt_ms(e.val), pct(e.val, tot), e.key)
  end)

  local ml = top_n_entries(r.module_loads, TOP_N, nil)
  list_section("Module Loads", ml, function(e)
    return string.format("**%s**%s — `%s`", fmt_ms(e.val), pct(e.val, tot), e.key)
  end)

  local mc = top_n_entries(r.module_compiles, TOP_N, nil)
  list_section("Module Compiles", mc, function(e)
    return string.format("**%s**%s — `%s`", fmt_ms(e.val), pct(e.val, tot), e.key)
  end)

  return out
end

-- ── buffer display ────────────────────────────────────────────────────────────

local function open_in_speedscope(trace_path)
  if vim.fn.executable("speedscope") == 0 then
    vim.notify("ftime-trace: `speedscope` not on PATH (install: npm i -g speedscope)",
      vim.log.levels.WARN)
    return
  end
  vim.system({ "speedscope", trace_path }, { detach = true })
  vim.notify("ftime-trace: opening trace in speedscope…", vim.log.levels.INFO)
end

local function show_in_split(lines, filename, trace_path)
  vim.cmd("vsplit")
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(0, buf)
  vim.bo[buf].buftype   = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile  = false
  vim.bo[buf].modifiable = true
  pcall(vim.api.nvim_buf_set_name, buf, "ftime-trace://" .. filename .. ".md")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype   = "markdown"
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true })
  vim.keymap.set("n", "s", function() open_in_speedscope(trace_path) end,
    { buffer = buf, nowait = true, desc = "Open trace in speedscope" })
  vim.api.nvim_buf_create_user_command(buf, "Speedscope",
    function() open_in_speedscope(trace_path) end, {})
end

-- ── entry point ───────────────────────────────────────────────────────────────

function M.open()
  local bufname = vim.api.nvim_buf_get_name(0)
  if bufname == "" then
    vim.notify("ftime-trace: no file in current buffer", vim.log.levels.WARN)
    return
  end

  local basename = vim.fn.fnamemodify(bufname, ":t")
  local trace_path, ferr = find_trace_file(bufname)
  if not trace_path then
    vim.notify("ftime-trace: " .. ferr, vim.log.levels.WARN)
    return
  end

  local result, aerr = analyze(trace_path)
  if not result then
    vim.notify("ftime-trace: " .. aerr, vim.log.levels.ERROR)
    return
  end

  show_in_split(render(result, basename, trace_path), basename, trace_path)
end

return M

local M = {}

local uv = vim.uv or vim.loop

local function get_project_root()
  local client = require("clice").client(0)
  if client and client.config.root_dir then
    return client.config.root_dir
  end

  local current = vim.api.nvim_buf_get_name(0)
  local start = current ~= "" and vim.fn.fnamemodify(current, ":p:h") or vim.fn.getcwd()
  local markers = vim.fs.find("xmake.lua", { upward = true, path = start, limit = 1 })
  if #markers > 0 then
    return vim.fn.fnamemodify(markers[1], ":p:h")
  end
  return vim.fn.getcwd()
end

local function normalize_path(path)
  return vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
end

local function is_absolute_path(path)
  return type(path) == "string" and (path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil)
end

local function absolute_path(root, path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  if is_absolute_path(path) then
    return normalize_path(path)
  end
  return normalize_path(root .. "/" .. path)
end

local function path_is_within_root(root, path)
  local normalized_root = normalize_path(root)
  local normalized_path = normalize_path(path)
  if normalized_root == normalized_path then
    return true
  end
  local prefix = normalized_root:sub(-1) == "/" and normalized_root or (normalized_root .. "/")
  return normalized_path:sub(1, #prefix) == prefix
end

local function relative_to_root(root, path)
  local normalized_root = normalize_path(root)
  local normalized_path = normalize_path(path)
  if normalized_path == normalized_root then
    return "."
  end
  local prefix = normalized_root:sub(-1) == "/" and normalized_root or (normalized_root .. "/")
  if normalized_path:sub(1, #prefix) == prefix then
    return normalized_path:sub(#prefix + 1)
  end
  return normalized_path
end

local function file_exists(path)
  return path and uv.fs_stat(path) ~= nil
end

local function scandir_dirs(path)
  local handle = uv.fs_scandir(path)
  if not handle then
    return {}
  end

  local dirs = {}
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "directory" then
      table.insert(dirs, path .. "/" .. name)
    end
  end
  table.sort(dirs)
  return dirs
end

local function find_cxxmodules_cache(project_root)
  local xmake_root = project_root .. "/.xmake"
  if not file_exists(xmake_root) then
    return nil
  end

  local best_path = nil
  local best_mtime = -1
  for _, platform_dir in ipairs(scandir_dirs(xmake_root)) do
    for _, arch_dir in ipairs(scandir_dirs(platform_dir)) do
      local candidate = arch_dir .. "/cache/cxxmodules"
      local stat = uv.fs_stat(candidate)
      if stat and stat.type == "file" then
        local mtime = (stat.mtime and stat.mtime.sec) or 0
        if not best_path or mtime > best_mtime or (mtime == best_mtime and candidate < best_path) then
          best_path = candidate
          best_mtime = mtime
        end
      end
    end
  end

  return best_path
end

-- Evaluates one xmake-serialised table. `ref(...)` marks a path into the cache root,
-- resolved later by deref.
local function eval_cache_table(text, chunkname)
  local chunk, err = loadstring("return " .. text, chunkname)
  if not chunk then
    return nil, err
  end
  setfenv(chunk, {
    ref = function(...)
      return { __xmake_ref = { ... } }
    end,
  })
  local ok, data = pcall(chunk)
  if not ok then
    return nil, data
  end
  if type(data) ~= "table" then
    return nil, "xmake cxxmodules cache root is not a table"
  end
  return data
end

-- The cache holds one entry per target (`    ["<target>/<mode>"] = {` at indent 4, closed by
-- `    },`). It is loaded one entry at a time because the whole file (80 MB on ove) exceeds
-- LuaJIT's 65536-constants limit for a single chunk.
local function load_cxxmodules_cache(cache_file)
  local lines = vim.fn.readfile(cache_file)
  if lines[1] ~= "{" then
    return eval_cache_table(table.concat(lines, "\n"), "@" .. cache_file)
  end

  local data = {}
  local entry_start
  for i = 2, #lines do
    local line = lines[i]
    if not entry_start and line:match("^    %S") then
      entry_start = i
    end
    if entry_start and (line == "    }," or line == "    }") then
      local entry, err = eval_cache_table("{" .. table.concat(lines, "\n", entry_start, i) .. "}", "@" .. cache_file .. ":" .. entry_start)
      if not entry then
        return nil, err
      end
      for key, value in pairs(entry) do
        data[key] = value
      end
      entry_start = nil
    end
  end
  return data
end

local function deref(root, value, seen)
  if type(value) ~= "table" then
    return value
  end

  local ref = rawget(value, "__xmake_ref")
  if not ref then
    return value
  end

  seen = seen or {}
  local key = table.concat(ref, "\0")
  if seen[key] then
    return nil
  end
  seen[key] = true

  local current = root
  for _, part in ipairs(ref) do
    if type(current) ~= "table" then
      return nil
    end
    current = current[part]
  end
  return deref(root, current, seen)
end

local function insert_unique(list, value)
  for _, existing in ipairs(list) do
    if existing == value then
      return
    end
  end
  table.insert(list, value)
end

local function collect_dep_names(root, deps_value)
  local deps_table = deref(root, deps_value)
  if type(deps_table) ~= "table" then
    return {}
  end

  local deps = {}
  local seen = {}
  for dep_key, dep_value in pairs(deps_table) do
    dep_value = deref(root, dep_value)
    local dep_name = nil
    if type(dep_value) == "table" and type(dep_value.name) == "string" and dep_value.name ~= "" then
      dep_name = dep_value.name
    elseif type(dep_value) == "string" and dep_value ~= "" then
      dep_name = dep_value
    elseif type(dep_key) == "string" and dep_key ~= "" then
      dep_name = dep_key
    end

    if dep_name and not seen[dep_name] then
      seen[dep_name] = true
      table.insert(deps, dep_name)
    end
  end

  table.sort(deps)
  return deps
end

local function prefer_primary_source(current, candidate)
  local current_partition = current:find(":", 1, true) ~= nil
  local candidate_partition = candidate:find(":", 1, true) ~= nil
  if current_partition ~= candidate_partition then
    return not candidate_partition
  end
  return candidate < current
end

local function collect_raw_entries(root, cache)
  local raw_entries = {}
  local seen = {}

  for target_name, target_data in pairs(cache) do
    if type(target_data) == "table" then
      local module_map = deref(cache, target_data["c++.modules"])
      if type(module_map) == "table" then
        for source_key, module_data in pairs(module_map) do
          module_data = deref(cache, module_data)
          if type(module_data) == "table" then
            local source_rel = deref(cache, module_data.sourcefile) or source_key
            local source_path = absolute_path(root, source_rel)
            if source_path and file_exists(source_path) then
              local object_path = absolute_path(root, deref(cache, module_data.objectfile) or "")
              local bmi_path = absolute_path(root, deref(cache, module_data.bmifile) or "")
              local module_name = deref(cache, module_data.name)
              local entry = {
                target_name = target_name,
                source_path = source_path,
                object_path = object_path or "",
                bmifile = bmi_path or "",
                module_name = type(module_name) == "string" and module_name or nil,
                interface = module_data.interface == true,
                deps = collect_dep_names(cache, module_data.deps),
              }

              local dedupe_key = table.concat({
                entry.target_name,
                entry.source_path,
                entry.module_name or "",
                entry.object_path,
                entry.bmifile,
              }, "|")
              if not seen[dedupe_key] then
                seen[dedupe_key] = true
                table.insert(raw_entries, entry)
              end
            end
          end
        end
      end
    end
  end

  table.sort(raw_entries, function(a, b)
    if a.source_path ~= b.source_path then
      return a.source_path < b.source_path
    end
    return (a.module_name or "") < (b.module_name or "")
  end)
  return raw_entries
end

local function detect_module_implementation_name(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end

  local stat = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil
  end

  local content = uv.fs_read(fd, math.min(stat.size, 32768), 0)
  uv.fs_close(fd)
  if not content then
    return nil
  end

  local first = content:match("^%s*module%s+([%w_%.:]+)%s*;")
  if first then
    return first
  end

  for line in content:gmatch("[^\r\n]+") do
    local name = line:match("^%s*module%s+([%w_%.:]+)%s*;")
    if name then
      return name
    end
  end
  return nil
end

local function is_cpp_implementation_candidate(path)
  return path:match("%.cpp$") or path:match("%.cc$") or path:match("%.cxx$")
end

local function build_graph(project_root, raw_entries)
  local modules = {}
  local sources = {}

  for _, raw in ipairs(raw_entries) do
    local source = sources[raw.source_path]
    if not source then
      source = {
        path = raw.source_path,
        object_path = raw.object_path,
        targets = {},
        deps = {},
        role = "unknown",
      }
      sources[raw.source_path] = source
    end

    insert_unique(source.targets, raw.target_name)
    for _, dep in ipairs(raw.deps) do
      insert_unique(source.deps, dep)
    end

    if raw.module_name then
      local module = modules[raw.module_name]
      if not module then
        module = {
          module_name = raw.module_name,
          external = not path_is_within_root(project_root, raw.source_path),
          provider_sources = {},
          implementation_units = {},
          deps = {},
          targets = {},
        }
        modules[raw.module_name] = module
      end

      insert_unique(module.provider_sources, raw.source_path)
      if raw.interface then
        insert_unique(module.targets, raw.target_name)
      end
      for _, dep in ipairs(raw.deps) do
        insert_unique(module.deps, dep)
      end

      source.provides_module = raw.module_name
      source.role = raw.module_name:find(":", 1, true) and "module_partition" or "module_interface"

      if not module.primary_source or prefer_primary_source(module.primary_source, raw.source_path) then
        module.primary_source = raw.source_path
      end
    elseif #raw.deps > 0 then
      source.role = "translation_unit"
    end
  end

  local source_paths = {}
  for path in pairs(sources) do
    table.insert(source_paths, path)
  end
  table.sort(source_paths)

  for _, path in ipairs(source_paths) do
    local source = sources[path]
    if not source.provides_module and is_cpp_implementation_candidate(path) then
      local module_name = detect_module_implementation_name(path)
      if module_name then
        source.role = "module_implementation"
        source.provides_module = module_name

        local module = modules[module_name]
        if not module then
          module = {
            module_name = module_name,
            external = false,
            provider_sources = {},
            implementation_units = {},
            deps = {},
            targets = {},
          }
          modules[module_name] = module
        end

        insert_unique(module.implementation_units, path)
        for _, target_name in ipairs(source.targets) do
          insert_unique(module.targets, target_name)
        end
      end
    end
  end

  return {
    project_root = project_root,
    modules = modules,
    sources = sources,
  }
end

local function compute_module_stages(graph)
  local indegree = {}
  local reverse_deps = {}

  for module_name, module in pairs(graph.modules) do
    if not module.external and module.primary_source and path_is_within_root(graph.project_root, module.primary_source) then
      indegree[module_name] = 0
      reverse_deps[module_name] = {}
    end
  end

  for module_name in pairs(indegree) do
    local module = graph.modules[module_name]
    for _, dep_name in ipairs(module.deps) do
      if indegree[dep_name] ~= nil and dep_name ~= module_name then
        indegree[module_name] = indegree[module_name] + 1
        table.insert(reverse_deps[dep_name], module_name)
      end
    end
  end

  local ready = {}
  for module_name, degree in pairs(indegree) do
    if degree == 0 then
      table.insert(ready, module_name)
    end
  end
  table.sort(ready)

  local stages = {}
  local module_stage = {}
  local visited = 0

  while #ready > 0 do
    local current_level = ready
    ready = {}
    table.insert(stages, current_level)

    local stage_index = #stages - 1
    for _, module_name in ipairs(current_level) do
      module_stage[module_name] = stage_index
      visited = visited + 1

      local rdeps = reverse_deps[module_name] or {}
      table.sort(rdeps)
      for _, rdep_name in ipairs(rdeps) do
        indegree[rdep_name] = indegree[rdep_name] - 1
        if indegree[rdep_name] == 0 then
          table.insert(ready, rdep_name)
        end
      end
    end

    table.sort(ready)
  end

  local total = 0
  for _ in pairs(indegree) do
    total = total + 1
  end
  if visited ~= total then
    return nil, "module dependency cycle detected in xmake cxxmodules cache"
  end

  return stages, module_stage
end

local function compute_source_stage(source, module_stage)
  local max_stage = -1
  for _, dep_name in ipairs(source.deps) do
    local dep_stage = module_stage[dep_name]
    if dep_stage and dep_stage > max_stage then
      max_stage = dep_stage
    end
  end
  return max_stage + 1
end

local function make_item(kind, module_name, source_path, stage, targets)
  local label
  if kind == "module" then
    label = "module " .. module_name
  elseif kind == "implementation" then
    label = "impl   " .. module_name
  else
    label = "tu     " .. vim.fn.fnamemodify(source_path, ":t")
  end

  return {
    kind = kind,
    module_name = module_name,
    source_path = source_path,
    stage = stage,
    targets = targets or {},
    label = label,
  }
end

local function build_items(graph, module_stage)
  local items = {}

  for module_name, module in pairs(graph.modules) do
    if not module.external and module.primary_source and path_is_within_root(graph.project_root, module.primary_source) then
      local stage = module_stage[module_name]
      if stage ~= nil then
        table.insert(items, make_item("module", module_name, module.primary_source, stage, module.targets))
      end
    end
  end

  for _, source in pairs(graph.sources) do
    if path_is_within_root(graph.project_root, source.path) then
      if source.role == "module_implementation" and source.provides_module then
        table.insert(items, make_item("implementation", source.provides_module, source.path, compute_source_stage(source, module_stage), source.targets))
      elseif source.role == "translation_unit" then
        table.insert(items, make_item("translation_unit", nil, source.path, compute_source_stage(source, module_stage), source.targets))
      end
    end
  end

  table.sort(items, function(a, b)
    if a.stage ~= b.stage then
      return a.stage < b.stage
    end
    if a.kind ~= b.kind then
      local order = { module = 1, implementation = 2, translation_unit = 3 }
      return order[a.kind] < order[b.kind]
    end
    if (a.module_name or "") ~= (b.module_name or "") then
      return (a.module_name or "") < (b.module_name or "")
    end
    return a.source_path < b.source_path
  end)

  local stage_items = {}
  for _, item in ipairs(items) do
    stage_items[item.stage] = stage_items[item.stage] or {}
    table.insert(stage_items[item.stage], item)
  end

  return items, stage_items
end

local function render(project_root, cache_file, stages, items_by_stage)
  local stage_count = #stages
  for stage in pairs(items_by_stage) do
    stage_count = math.max(stage_count, stage + 1)
  end
  local item_count = 0
  local module_count = 0
  for _, stage_items in pairs(items_by_stage) do
    for _, item in ipairs(stage_items) do
      item_count = item_count + 1
      if item.kind == "module" then
        module_count = module_count + 1
      end
    end
  end

  local max_label = 0
  for _, stage_items in pairs(items_by_stage) do
    for _, item in ipairs(stage_items) do
      max_label = math.max(max_label, #item.label)
    end
  end
  max_label = math.max(max_label, 18)

  local lines = {}
  table.insert(lines, "# Module Build Order")
  table.insert(lines, "")
  table.insert(lines, "- **Project Root**: `" .. project_root .. "`")
  table.insert(lines, "- **Cache File**: `" .. cache_file .. "`")
  table.insert(lines, "- **Barrier Stages**: `" .. tostring(stage_count) .. "`")
  table.insert(lines, "- **Workspace Modules**: `" .. tostring(module_count) .. "`")
  table.insert(lines, "- **Displayed Files**: `" .. tostring(item_count) .. "`")
  table.insert(lines, "- **Legend**: `module` = `.cppm`, `impl` = module implementation unit, `tu` = translation unit")
  table.insert(lines, "")
  table.insert(lines, "## Staircase")
  table.insert(lines, "")
  table.insert(lines, "```text")

  for stage = 0, stage_count - 1 do
    local stage_items = items_by_stage[stage] or {}
    local indent = string.rep("  ", stage)
    for _, item in ipairs(stage_items) do
      local rel = relative_to_root(project_root, item.source_path)
      local line = string.format("%s%-" .. tostring(max_label) .. "s  %s", indent, item.label, rel)
      table.insert(lines, line)
    end
  end

  table.insert(lines, "```")
  table.insert(lines, "")
  table.insert(lines, "## Stages")
  table.insert(lines, "")

  for stage = 0, stage_count - 1 do
    local stage_items = items_by_stage[stage] or {}
    table.insert(lines, "### Stage " .. stage .. " (" .. tostring(#stage_items) .. ")")
    for _, item in ipairs(stage_items) do
      local rel = relative_to_root(project_root, item.source_path)
      local target_suffix = ""
      if item.targets and #item.targets > 0 then
        local targets = vim.deepcopy(item.targets)
        table.sort(targets)
        target_suffix = "  [" .. table.concat(targets, ", ") .. "]"
      end
      table.insert(lines, "- `" .. item.label .. "` -> `" .. rel .. "`" .. target_suffix)
    end
    table.insert(lines, "")
  end

  vim.cmd("tabnew")
  local out_buf = vim.api.nvim_get_current_buf()
  vim.bo[out_buf].buftype = "nofile"
  vim.bo[out_buf].bufhidden = "wipe"
  vim.bo[out_buf].swapfile = false
  vim.bo[out_buf].filetype = "markdown"
  pcall(vim.api.nvim_buf_set_name, out_buf, "build-order://" .. vim.fn.fnamemodify(project_root, ":t"))
  vim.api.nvim_buf_set_lines(out_buf, 0, -1, false, lines)
  vim.bo[out_buf].modifiable = false
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
end

function M.show()
  local project_root = get_project_root()
  local cache_file = find_cxxmodules_cache(project_root)
  if not cache_file then
    vim.notify("build order: no xmake cxxmodules cache found under " .. project_root .. "/.xmake", vim.log.levels.ERROR)
    return
  end

  local started = uv.hrtime()
  local cache, err = load_cxxmodules_cache(cache_file)
  if not cache then
    vim.notify("build order: failed to load cxxmodules cache: " .. tostring(err), vim.log.levels.ERROR)
    return
  end

  local raw_entries = collect_raw_entries(project_root, cache)
  if #raw_entries == 0 then
    vim.notify("build order: no workspace module entries found in " .. cache_file, vim.log.levels.WARN)
    return
  end

  local graph = build_graph(project_root, raw_entries)
  local stages, module_stage_or_err = compute_module_stages(graph)
  if not stages then
    vim.notify("build order: " .. module_stage_or_err, vim.log.levels.ERROR)
    return
  end

  local _, items_by_stage = build_items(graph, module_stage_or_err)
  render(project_root, cache_file, stages, items_by_stage)

  local elapsed_ms = math.floor((uv.hrtime() - started) / 1e6)
  vim.notify("build order: module build order loaded from cxxmodules cache in " .. tostring(elapsed_ms) .. " ms", vim.log.levels.INFO)
end

return M

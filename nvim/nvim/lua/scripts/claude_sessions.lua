-- Continue Claude conversations in Sidekick sessions: a Telescope picker of this directory's
-- recent conversations, and a restart that continues a session's conversation in a new process.
-- Each resumed conversation runs as its own Sidekick tool, claude_<first 8 of its id>, so it gets
-- its own tmux session.
local M = {}

local RECENT = 15
local TAIL_BYTES = 128 * 1024
local PREVIEW_MESSAGES = 10

local function claude_dir()
	return vim.fs.normalize("~/.claude")
end

local function current_cwd()
	return (require("sidekick.cli.session").cwd():gsub("/$", ""))
end

-- Claude keeps a directory's conversations in a folder named after it, other characters as "-".
local function project_dir(cwd)
	return claude_dir() .. "/projects/" .. cwd:gsub("[^%w]", "-")
end

-- The last TAIL_BYTES of a file, as lines; a cut first line is dropped.
local function tail_lines(path)
	local file = io.open(path, "rb")
	if not file then
		return {}
	end
	local size = file:seek("end")
	file:seek("set", math.max(0, size - TAIL_BYTES))
	local data = file:read("*a")
	file:close()
	local lines = vim.split(data, "\n", { plain = true, trimempty = true })
	if size > TAIL_BYTES then
		table.remove(lines, 1)
	end
	return lines
end

local function decode(line)
	local ok, record = pcall(vim.json.decode, line)
	return ok and type(record) == "table" and record or nil
end

-- Running Claude processes by conversation id, from the record Claude keeps per process
-- (~/.claude/sessions/<pid>.json): its pid and the tmux session it runs in, if any. Where two
-- claim one tmux session, the one started last is in it.
local function running()
	local ret = {}
	local newest = {} -- tmux session -> { id, started }
	for _, path in ipairs(vim.fn.glob(claude_dir() .. "/sessions/*.json", false, true)) do
		local ok, lines = pcall(vim.fn.readfile, path)
		local record = ok and decode(table.concat(lines, "\n"))
		if record and record.sessionId and record.pid and vim.uv.kill(record.pid, 0) == 0 then
			local tmux = type(record.tmux) == "string" and record.tmux:match("^(.-):[@%%]") or nil
			local started = tonumber(record.startedAt) or 0
			ret[record.sessionId] = { pid = record.pid, tmux = tmux, title = record.name }
			if tmux then
				local other = newest[tmux]
				if other and other.started > started then
					ret[record.sessionId].tmux = nil
				else
					if other then
						ret[other.id].tmux = nil
					end
					newest[tmux] = { id = record.sessionId, started = started }
				end
			end
		end
	end
	return ret
end

-- The Sidekick tool a tmux session belongs to, if it is one of this directory's.
local function sidekick_tool(tmux, cwd)
	local name = tmux and tmux:match("^(%S+) ")
	if name and require("sidekick.cli.session").sid({ tool = name, cwd = cwd }) == tmux then
		return name
	end
end

-- Fills in a conversation's title, last prompt and branch from the end of its file.
local function describe(conversation)
	for _, line in ipairs(tail_lines(conversation.path)) do
		if line:find('"custom-title"', 1, true) or line:find('"ai-title"', 1, true) or line:find('"last-prompt"', 1, true) then
			local record = decode(line)
			if record and record.type == "custom-title" then
				conversation.custom = record.customTitle
			elseif record and record.type == "ai-title" then
				conversation.title = record.aiTitle
			elseif record and record.type == "last-prompt" then
				conversation.prompt = record.lastPrompt
			end
		end
		conversation.branch = line:match('"gitBranch":"(.-)"') or conversation.branch
	end
	conversation.title = conversation.custom or conversation.title
end

-- This directory's most recent conversations with something in them, newest first.
function M.conversations(cwd)
	local files = {}
	for _, path in ipairs(vim.fn.glob(project_dir(cwd) .. "/*.jsonl", false, true)) do
		local stat = vim.uv.fs_stat(path)
		if stat then
			files[#files + 1] = { id = vim.fn.fnamemodify(path, ":t:r"), path = path, mtime = stat.mtime.sec }
		end
	end
	table.sort(files, function(a, b)
		return a.mtime > b.mtime
	end)

	local live = running()
	M.adopt(live)
	local ret = {}
	for _, conversation in ipairs(files) do
		describe(conversation)
		if conversation.title or conversation.prompt then
			conversation.live = live[conversation.id]
			ret[#ret + 1] = conversation
			if #ret == RECENT then
				break
			end
		end
	end
	return ret
end

local CLAUDE_PROC = vim.regex("\\<claude\\>")

-- pid -> Sidekick tool, for each Claude process running in a claude_* tool's tmux session (see adopt).
local owned = {}

-- Registers the Sidekick tool name that resumes conversation id. Sidekick finds a tool's running
-- session by matching processes, and every resumed Claude is "claude ...", so the tool claims only
-- the processes adopt has found in its own tmux session.
local function register(name, id)
	local Config = require("sidekick.config")
	local config = vim.deepcopy(Config.get_tool("claude").config)
	config.cmd = { config.cmd[1], "--resume", id }
	config.is_proc = function(tool, proc)
		return owned[proc.pid] == tool.name
	end
	Config.cli.tools[name] = config
	return name
end

-- Claims the Claude processes running in claude_* tmux sessions for their Sidekick tools, registering
-- any tool this Neovim doesn't know yet, as after a restart. Unclaimed, such a process matches plain
-- claude, whose session id is not that tmux session's name, so Sidekick takes it for an external
-- session: it attaches without a terminal, and toggling it then does nothing. Run before anything
-- that lists Sidekick sessions, since a tool registered during a listing is missed by it.
function M.adopt(live)
	local Config = require("sidekick.config")
	owned = {}
	for id, process in pairs(live or running()) do
		local name = process.tmux and process.tmux:match("^(claude_%S+) ")
		if name then
			owned[process.pid] = name
			if not Config.cli.tools[name] then
				register(name, id)
			end
		end
	end
end

-- Whether a process belongs to Sidekick's plain claude tool: a Claude no claude_* tool has claimed.
function M.is_plain_claude(proc)
	return not owned[proc.pid] and CLAUDE_PROC:match_str(proc.cmd) ~= nil
end

-- This directory's claude_* tools with a Claude running, each with the name Claude gives it (/rename),
-- adopted so Sidekick can show them. Sidekick lists a tool's sessions only under its own name, so
-- choosing plain claude never offers these.
function M.running_tools()
	local cwd = current_cwd()
	local live = running()
	M.adopt(live)
	local ret = {}
	for _, process in pairs(live) do
		local name = sidekick_tool(process.tmux, cwd)
		if name and name ~= "claude" then
			ret[#ret + 1] = { tool = name, title = process.title }
		end
	end
	table.sort(ret, function(a, b)
		return a.tool < b.tool
	end)
	return ret
end

-- Shows a tool's session, attaching to it if needed. With running, the tool's session in this
-- directory, rather than Sidekick asking which directory's session of that tool to show.
local function open(name, running)
	_G._ai_tool = name
	require("sidekick.cli").show({ name = name, focus = true, filter = running and { cwd = true } or nil })
end

-- Closes Sidekick's terminal on a tmux session and kills the session, ending its Claude.
local function stop(tmux)
	local attached = {}
	for _, terminal in pairs(require("sidekick.cli.terminal").terminals) do
		if terminal.mux_session == tmux or terminal.id == tmux then
			attached[#attached + 1] = terminal
		end
	end
	for _, terminal in ipairs(attached) do
		terminal:close()
	end
	vim.system({ "tmux", "kill-session", "-t", "=" .. tmux }):wait()
end

-- Opens a conversation: where it already runs, else resumed in a session of its own. With
-- restart, a running one is stopped first and resumed in a new process.
function M.resume(conversation, restart)
	local cwd = current_cwd()
	local short = conversation.id:sub(1, 8)
	local live = conversation.live
	if live and not restart then
		local where = sidekick_tool(live.tmux, cwd)
		if where then
			return open(where, true)
		end
		vim.notify(("Claude %s is already running outside Sidekick (pid %d); <C-r> restarts it here"):format(short, live.pid), vim.log.levels.WARN)
		return
	end
	if live then
		if not live.tmux then
			vim.notify(("Claude %s runs outside tmux (pid %d); not stopping it"):format(short, live.pid), vim.log.levels.WARN)
			return
		end
		stop(live.tmux)
	end
	local name = register("claude_" .. conversation.id:sub(1, 8), conversation.id)
	vim.defer_fn(function()
		open(name)
	end, 100)
end

-- Restarts the current Sidekick session (_G._ai_tool) continuing its conversation, e.g. to pick
-- up new MCP servers or settings.
function M.restart()
	local cwd = current_cwd()
	local name = _G._ai_tool or "claude"
	local tmux = require("sidekick.cli.session").sid({ tool = name, cwd = cwd })
	for id, live in pairs(running()) do
		if live.tmux == tmux then
			return M.resume({ id = id, live = live }, true)
		end
	end
	vim.notify(("No Claude conversation is running in %s; pick one to continue"):format(name), vim.log.levels.INFO)
	M.pick()
end

local function age(mtime)
	local seconds = os.time() - mtime
	for _, unit in ipairs({ { 86400, "d" }, { 3600, "h" }, { 60, "m" } }) do
		if seconds >= unit[1] then
			return math.floor(seconds / unit[1]) .. unit[2]
		end
	end
	return "now"
end

-- A message's text, without tool calls, tool results or system reminders.
local function message_text(message)
	local content = message and message.content
	local parts = {}
	if type(content) == "string" then
		parts[1] = content
	elseif type(content) == "table" then
		for _, block in ipairs(content) do
			if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
				parts[#parts + 1] = block.text
			end
		end
	end
	local text = table.concat(parts, "\n"):gsub("<system%-reminder>.-</system%-reminder>", "")
	return vim.trim(text)
end

-- The conversation's last messages, oldest first.
local function preview_lines(path)
	local messages = {}
	for _, line in ipairs(tail_lines(path)) do
		if line:find('"type":"user"', 1, true) or line:find('"type":"assistant"', 1, true) then
			local record = decode(line)
			if record and (record.type == "user" or record.type == "assistant") and record.isMeta ~= true and record.isSidechain ~= true then
				local text = message_text(record.message)
				if text ~= "" then
					messages[#messages + 1] = { who = record.type == "user" and "You" or "Claude", text = text }
				end
			end
		end
	end
	local lines = {}
	for i = math.max(1, #messages - PREVIEW_MESSAGES + 1), #messages do
		vim.list_extend(lines, { "## " .. messages[i].who, "" })
		vim.list_extend(lines, vim.split(messages[i].text, "\n", { plain = true }))
		lines[#lines + 1] = ""
	end
	return lines
end

-- Telescope picker of this directory's recent conversations: <CR> opens one, <C-r> restarts it.
function M.pick()
	local pickers = require("telescope.pickers")
	local finders = require("telescope.finders")
	local previewers = require("telescope.previewers")
	local actions = require("telescope.actions")
	local action_state = require("telescope.actions.state")
	local conf = require("telescope.config").values

	local cwd = current_cwd()
	local conversations = M.conversations(cwd)
	if #conversations == 0 then
		vim.notify("No Claude conversations for " .. cwd, vim.log.levels.INFO)
		return
	end

	local function make_entry(conversation)
		local where = ""
		if conversation.live then
			where = "  ● " .. (sidekick_tool(conversation.live.tmux, cwd) or "running")
		end
		local summary = (conversation.title or conversation.prompt):gsub("%s+", " ")
		return {
			value = conversation,
			display = ("%s  %-4s  %-18s  %s%s"):format(conversation.id:sub(1, 8), age(conversation.mtime), conversation.branch or "", summary, where),
			ordinal = table.concat({ conversation.title or "", conversation.prompt or "", conversation.branch or "", conversation.id }, " "),
		}
	end

	local function choose(restart)
		return function(bufnr)
			local entry = action_state.get_selected_entry()
			actions.close(bufnr)
			if entry then
				M.resume(entry.value, restart)
			end
		end
	end

	pickers
		.new({}, {
			prompt_title = "Claude conversations  (<CR> open, <C-r> restart)",
			finder = finders.new_table({ results = conversations, entry_maker = make_entry }),
			sorter = conf.generic_sorter({}),
			previewer = previewers.new_buffer_previewer({
				title = "Last messages",
				define_preview = function(self, entry)
					vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, preview_lines(entry.value.path))
					vim.bo[self.state.bufnr].filetype = "markdown"
				end,
			}),
			attach_mappings = function(_, map)
				actions.select_default:replace(choose(false))
				map("i", "<C-r>", choose(true))
				map("n", "<C-r>", choose(true))
				return true
			end,
		})
		:find()
end

return M

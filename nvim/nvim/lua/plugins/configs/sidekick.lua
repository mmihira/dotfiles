local present, sidekick = pcall(require, "sidekick")
if not present then
	return
end

sidekick.setup({
	nes = {
		enabled = function(buf)
			return false
		end,
	},
	cli = {
		mux = {
			enabled = true,
			backend = "tmux",
		},
		win = {
			layout = "float",
			keys = {
				hide_t = { "<c-,>", "hide" },
				files = { "<c-f>", "files", mode = "nt", desc = "open file picker" },
				buffers = { "<c-b>", "buffers", mode = "nt", desc = "open buffer picker" },
			},
		},
		tools = {
			claude = {
				cmd = { "/Users/mihira/.local/bin/claude"},
				-- not the Claudes in a resumed conversation's own claude_* session (scripts/claude_sessions)
				is_proc = function(_, proc)
					return require("scripts/claude_sessions").is_plain_claude(proc)
				end,
				url = "https://github.com/anthropics/claude-code",
			},
			codex = {
				cmd = { "/opt/homebrew/bin/codex" },
				url = "https://github.com/openai/codex",
			},
		},
	},
})

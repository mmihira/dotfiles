local present, cmp_nvim_lsp = pcall(require, "cmp_nvim_lsp")
if not present then
	return
end

local lsplib = require("plugins/configs/lspl")

local defaultconfig = { on_attach = lsplib.mk_config().on_attach }
local goplsconfig = {
	on_attach = lsplib.mk_config().on_attach,
	settings = {
		gopls = {
			experimentalPostfixCompletions = true,
			analyses = {
				unusedparams = true,
				shadow = true,
			},
			staticcheck = true,
		},
	},
	init_options = {
		usePlaceholders = true,
	},
}

-- gls
vim.lsp.config("glsl_analyzer", defaultconfig)
vim.lsp.enable("glsl_analyzer")

-- Markdown
vim.lsp.config("marksman", {
	on_attach = lsplib.mk_config().on_attach,
	filetypes = { "markdown", "markdown.mdx" },
	root_markers = { ".marksman.toml", ".git" },
})
vim.lsp.enable("marksman")

-- Gopls
vim.lsp.config("gopls", goplsconfig)
vim.lsp.enable("gopls")

-- Lua
luaconfig = lsplib.mk_config()
luaconfig.settings = { Lua = { diagnostics = { globals = { "vim" } } } }
luaconfig = lsplib.mk_config()
vim.lsp.enable("lua_ls", luaconfig)

-- Python
vim.lsp.enable("pyright")

-- HTML
vim.lsp.enable("html")

-- HTML
vim.lsp.config("ts_ls", defaultconfig)
vim.lsp.enable("ts_ls")

-- C++ LSPs
-- A clice config opts the project into clice instead of cpplsp/clangd.
local clice_filetypes = { "c", "cpp", "cppm" }
local function clice_root(bufnr)
	if not vim.tbl_contains(clice_filetypes, vim.bo[bufnr].filetype) then
		return
	end
	return vim.fs.root(bufnr, function(name, path)
		return (name == "clice.toml" and vim.fn.filereadable(path .. "/clice.toml") == 1)
			or (name == ".clice" and vim.fn.filereadable(path .. "/.clice/config.toml") == 1)
	end)
end

local function without_clice(markers)
	return function(bufnr, on_dir)
		if not clice_root(bufnr) then
			on_dir(vim.fs.root(bufnr, markers))
		end
	end
end

-- Based on https://github.com/clice-io/clice/blob/main/editors/nvim/lsp/clice.lua; its commands
-- and restart handler live in lua/clice.
local clice = require("clice")
local cliceconfig = vim.tbl_deep_extend("force", lsplib.mk_config(), {
	cmd = { clice.executable(), "serve" },
	filetypes = clice_filetypes,
	root_dir = function(bufnr, on_dir)
		local root = clice_root(bufnr)
		if root then
			on_dir(root)
		end
	end,
	capabilities = vim.tbl_deep_extend("force", clice.capabilities, {
		offsetEncoding = { "utf-8" },
		textDocument = { completion = { editsNearCursor = true } },
	}),
	handlers = clice.handlers,
})
local base_on_attach = cliceconfig.on_attach
cliceconfig.on_attach = function(client, bufnr)
	if base_on_attach then
		base_on_attach(client, bufnr)
	end
	clice.on_attach(client, bufnr)
end
-- mk_config's `init_options = {}` is sent as the JSON array `[]`, and clice refuses to serve
-- anything unless initializationOptions is an object.
cliceconfig.init_options = vim.empty_dict()
vim.lsp.config("clice", cliceconfig)
vim.lsp.enable("clice")

local cpplspconfig = vim.tbl_deep_extend("force", lsplib.mk_config(), {
	capabilities = {
		offsetEncoding = { "utf-8", "utf-16" },
		textDocument = {
			completion = {
				editsNearCursor = true,
			},
		},
	},
	cmd = { "/Users/mihira/c/cpplsp/build/macosx/arm64/release/cpplsp", "--lsp" },
	filetypes = { "c", "cpp", "cc", "cxx", "h", "hpp", "hh", "hxx", "cppm" },
	root_dir = without_clice({ "xmake.lua", "CMakeLists.txt", ".git" }),
})
vim.lsp.config("cpplsp", cpplspconfig)
vim.lsp.enable("cpplsp")
vim.api.nvim_create_user_command("CliceLogs", function()
	require("clice.logs").open()
end, { desc = "Show clice's lines of the LSP log in a new tab" })

-- ctags
vim.lsp.config("ctags_lsp", {
	cmd = { "ctags-lsp", "--ctags-bin", "/Users/mihira/c/dotfiles/nvim/bin/ctags-cppm" },
	filetypes = { "cpp", "cppm" },
})
-- vim.lsp.enable("ctags_lsp")

-- clangd: set to "format_only" to just use clang-format, or "full" for all capabilities
local clangd_mode = "format_only"
-- local clangd_mode = "all"

local cppconfig = lsplib.mk_config()
-- default is here https://github.com/neovim/nvim-lspconfig/blob/master/lsp/clangd.lua
cppconfig = vim.tbl_deep_extend("force", cppconfig, {
	root_dir = without_clice({
		".clangd",
		".clang-tidy",
		".clang-format",
		"compile_commands.json",
		"compile_flags.txt",
		"configure.ac",
		".git",
	}),
	capabilities = {
		offsetEncoding = { "utf-8", "utf-16" },
		textDocument = {
			completion = {
				editsNearCursor = true,
			},
		},
	},
	cmd = {
		"/opt/homebrew/opt/llvm/bin/clangd",
		"--clang-tidy",
		"--experimental-modules-support",
		"--fallback-style=llvm",
	},
	-- cmd = {
	-- 	-- "/Users/mihira/.local/share/nvim/mason/bin/clangd",
	-- 	"/opt/homebrew/opt/llvm/bin/clangd",
	-- 	"--background-index",
	-- 	"--clang-tidy",
	-- 	"--header-insertion=iwyu",
	-- 	"--completion-style=detailed",
	-- 	"--experimental-modules-support",
	-- 	"--function-arg-placeholders",
	-- 	"--fallback-style=llvm",
	-- },
	filetypes = { "c", "cpp", "cppm", "h", "proto" },
	init_options = {
		usePlaceholders = true,
		completeUnimported = true,
		clangdFileStatus = true,
	},
})

if clangd_mode == "format_only" then
	local full_on_attach = cppconfig.on_attach
	cppconfig.on_attach = function(client, bufnr)
		if full_on_attach then
			full_on_attach(client, bufnr)
		end
		-- Disable everything except formatting so clangd doesn't conflict with cpplsp or clice
		client.server_capabilities.completionProvider = nil
		client.server_capabilities.hoverProvider = false
		client.server_capabilities.definitionProvider = false
		client.server_capabilities.referencesProvider = false
		client.server_capabilities.signatureHelpProvider = nil
		client.server_capabilities.diagnosticProvider = nil
		client.server_capabilities.codeActionProvider = false
		client.server_capabilities.documentHighlightProvider = false
		client.server_capabilities.renameProvider = false
		client.server_capabilities.workspaceSymbolProvider = false
		client.server_capabilities.documentSymbolProvider = false
		client.server_capabilities.semanticTokensProvider = nil
		client.server_capabilities.inlayHintProvider = nil
		-- Suppress push-based diagnostics (publishDiagnostics notifications)
		client.handlers = client.handlers or {}
		client.handlers["textDocument/publishDiagnostics"] = function() end
	end
end

vim.lsp.config("clangd", cppconfig)
vim.lsp.enable("clangd")

-- Hide the diagnostic virtual text
vim.diagnostic.config({
	virtual_text = { current_line = true },
	signs = true,
	update_in_insert = false,
	underline = false,
})

-- Show diagnostics on hover (disabled in favour of tiny-inline-diagnostic)
-- vim.api.nvim_command("autocmd CursorHold * lua vim.diagnostic.open_float(nil, {focusable = false})")

vim.o.winborder = "single"

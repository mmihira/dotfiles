-- Switch between source and header, or module interface (.cppm) and implementation (.cpp).
local function switch_source_header()
  local clice = require("clice")
  local client = clice.client(0)
  if not client then
    vim.notify("clice is not serving this buffer", vim.log.levels.WARN)
    return
  end
  clice.switch_source_header(client, vim.api.nvim_get_current_buf())
end

local opts = { buffer = true, silent = true, desc = "Switch source/header" }
vim.keymap.set("n", "<c-a>", switch_source_header, opts)
vim.keymap.set("n", "<leader>ch", switch_source_header, opts)

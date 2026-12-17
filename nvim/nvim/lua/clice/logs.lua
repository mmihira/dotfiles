local NuiLine = require("nui.line")

local M = {}

local job_id = nil
local bufnr = nil

-- Tails the LSP log in a new tab, keeping clice's lines. `q` closes it.
function M.open()
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    local win = vim.fn.bufwinid(bufnr)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
      return
    end
  end

  local log_path = vim.lsp.get_log_path()
  
  vim.cmd("tabnew")
  bufnr = vim.api.nvim_get_current_buf()
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].bufhidden = "wipe"
  vim.api.nvim_buf_set_name(bufnr, "clice-logs")
  vim.bo[bufnr].filetype = "clicelog"

  vim.api.nvim_buf_set_keymap(bufnr, "n", "q", ":tabclose<CR>", { noremap = true, silent = true })

  local function append_log(line)
    if not line:find("clice", 1, true) then
      return
    end

    local fields = vim.split(line, "\t")
    if #fields < 5 then
      return
    end

    -- Extract date from field 1: [ERROR][2026-04-06 15:13:21] ...
    local first_field = fields[1]
    local date_match = first_field:match("%[%w+%]%[(.-)%]")
    local date = date_match or "unknown"

    local msg = fields[5]
    -- Clean up msg: remove leading/trailing quotes and escaped newlines
    msg = msg:gsub('^"', ''):gsub('"$', ''):gsub('\\n$', ''):gsub('\\n"', '')

    local nui_line = NuiLine()
    nui_line:append(date, "Comment")
    nui_line:append(" | ", "FloatBorder")
    
    -- Highlight the [time] [level] [source] prefix of clice's lines
    local prefix = msg:match("^%[.-%] %[.-%] %[.-%]")
    if prefix then
      nui_line:append(prefix, "Title")
      nui_line:append(msg:sub(#prefix + 1), "Normal")
    else
      nui_line:append(msg, "Normal")
    end

    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.bo[bufnr].modifiable = true
      local line_count = vim.api.nvim_buf_line_count(bufnr)
      local last_line = vim.api.nvim_buf_get_lines(bufnr, -2, -1, false)[1]
      
      local target_line
      if line_count == 1 and (last_line == "" or last_line == nil) then
        target_line = 1
      else
        vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "" })
        target_line = line_count + 1
      end
      
      nui_line:render(bufnr, -1, target_line)
      vim.bo[bufnr].modifiable = false
      
      -- Auto-scroll if the window is visible
      local win = vim.fn.bufwinid(bufnr)
      if win ~= -1 then
        vim.api.nvim_win_set_cursor(win, { target_line, 0 })
      end
    end
  end

  local partial_line = ""
  job_id = vim.fn.jobstart({"tail", "-f", "-n", "100", log_path}, {
    on_stdout = function(_, data, _)
      if not data then return end
      data[1] = partial_line .. data[1]
      for i = 1, #data - 1 do
        local line = data[i]
        if line ~= "" then
          append_log(line)
        end
      end
      partial_line = data[#data]
    end
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = bufnr,
    callback = function()
      if job_id then
        vim.fn.jobstop(job_id)
        job_id = nil
      end
      bufnr = nil
    end
  })
end

return M

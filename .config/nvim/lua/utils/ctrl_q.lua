-- Move buffer-local normal-mode `q` mappings (set by plugins/runtime ftplugins)
-- to <C-q>, so <C-q> is the way to exit plugin windows.

local skip_filetypes = {
  -- `q` here is not a close action; keep it
  opencode_diff_messages = true,
  opencode_diff_comment = true,
}

local function termcode(s)
  return vim.api.nvim_replace_termcodes(s, true, true, true)
end

local function remap(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if skip_filetypes[vim.bo[buf].filetype] then return end

  local q_map
  local has_ctrl_q = false
  local ctrl_q = termcode("<C-q>")
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    if m.lhs == "q" then
      q_map = m
    elseif termcode(m.lhs) == ctrl_q then
      has_ctrl_q = true
    end
  end
  if not q_map then return end

  vim.api.nvim_buf_call(buf, function()
    if not has_ctrl_q then
      local copy = vim.fn.maparg("q", "n", false, true)
      if type(copy) == "table" and copy.buffer == 1 then
        copy.lhs = "<C-Q>"
        copy.lhsraw = ctrl_q
        copy.lhsrawalt = nil
        vim.fn.mapset("n", false, copy)
      end
    end
    pcall(vim.keymap.del, "n", "q", { buffer = buf })
  end)
end

local group = vim.api.nvim_create_augroup("CtrlQClose", { clear = true })
vim.api.nvim_create_autocmd({ "FileType", "BufWinEnter", "BufEnter", "WinEnter" }, {
  group = group,
  callback = function(ev)
    local buf = ev.buf
    remap(buf)
    -- Plugins often set their keymaps right after the event fires.
    vim.schedule(function() remap(buf) end)
  end,
})

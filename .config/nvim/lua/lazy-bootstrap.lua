-- [[ Install `lazy.nvim` plugin manager ]]
--    See `:help lazy.nvim.txt` or https://github.com/folke/lazy.nvim for more info
local lazypath = vim.fn.stdpath "data" .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath) then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  vim.fn.system { "git", "clone", "--filter=blob:none", lazyrepo, lazypath }
  vim.fn.system { "git", "-C", lazypath, "checkout", "306a05526ada86a7b30af95c5cc81ffba93fef97" }
end ---@diagnostic disable-next-line: undefined-field
vim.opt.rtp:prepend(lazypath)

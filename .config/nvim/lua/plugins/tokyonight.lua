return {
  "folke/tokyonight.nvim",
  commit = "d8e9ca64c0b8e574051f14bf1486ecd12b81de89",
  priority = 1000,
  config = function()
    require("tokyonight").setup({
      style = "storm",
      transparent = true,
    })

    vim.cmd.colorscheme("tokyonight")
    vim.cmd.hi("Comment gui=none")
  end
}

-- nvim v0.8.0
return {
  "kdheepak/lazygit.nvim",
  lazy = true,
  cmd = {
    "LazyGit",
    "LazyGitConfig",
    "LazyGitCurrentFile",
    "LazyGitFilter",
    "LazyGitFilterCurrentFile",
  },
  -- optional for floating window border decoration
  dependencies = {
    { "nvim-lua/plenary.nvim", commit = "74b06c6c75e4eeb3108ec01852001636d85a932b" },
    {
      "tpope/vim-fugitive",
      commit = "3b753cf8c6a4dcde6edee8827d464ba9b8c4a6f0",
      cmd = "Git",
      keys = {
        { "<leader>gB", "<cmd>Git blame<CR>", desc = "Git blame" },
        { "<leader>gp", "<cmd>Git push<CR>", desc = "Git push" },
        { "<leader>gP", "<cmd>Git push --force<CR>", desc = "Git force push" },
        { "<leader>gu", "<cmd>Git pull --rebase<CR>", desc = "Git pull with rebase" },
        { "<leader>ga", "<cmd>Git add -A<CR>", desc = "Git stage all changes" },
        { "<leader>gA", "<cmd>Git commit --amend --no-edit<CR>", desc = "Amend Git commit" },
        { "<leader>gc", ":Git commit -m \"\"<Left>", desc = "Git commit" },
        { "<leader>go", ":Git push -u origin ", desc = "Git push to origin" },
      },
    },
  },
  -- setting the keybinding for LazyGit with 'keys' is recommended in
  -- order to load the plugin when the command is run for the first time
  keys = {
    { "<leader>lg", "<cmd>LazyGit<cr>", desc = "LazyGit" },
    { "<leader>gs", "<cmd>LazyGit<cr>", desc = "LazyGit" }
  }
}

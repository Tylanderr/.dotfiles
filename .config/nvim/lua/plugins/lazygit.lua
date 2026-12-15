-- nvim v0.8.0
return {
  "kdheepak/lazygit.nvim",
  lazy = false,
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
        {
          "<leader>ga",
          function()
            local dir = vim.fn.expand("%:p:h")
            if dir == "" or vim.fn.isdirectory(dir) == 0 then
              dir = vim.fn.getcwd()
            end

            local function git(args)
              local cmd = vim.list_extend({ "git" }, args)
              return vim.system(cmd, { cwd = dir, text = true }):wait()
            end

            local status = git({ "status", "--porcelain" })
            if status.code ~= 0 then
              vim.notify(vim.trim(status.stderr or "git status failed"), vim.log.levels.ERROR, { title = "Git" })
              return
            end

            -- Count entries with unstaged or untracked changes (these are what `add -A` will stage)
            local count = 0
            for line in vim.gsplit(status.stdout or "", "\n", { plain = true, trimempty = true }) do
              local y = line:sub(2, 2)
              if line:sub(1, 2) == "??" or y ~= " " then
                count = count + 1
              end
            end

            if count == 0 then
              vim.notify("Nothing new to stage", vim.log.levels.INFO, { title = "Git" })
              return
            end

            local add = git({ "add", "-A" })
            if add.code ~= 0 then
              vim.notify(vim.trim(add.stderr or "git add failed"), vim.log.levels.ERROR, { title = "Git" })
              return
            end

            vim.api.nvim_exec_autocmds("User", { pattern = "FugitiveChanged", modeline = false })
            vim.notify(
              ("Staged %d file%s"):format(count, count == 1 and "" or "s"),
              vim.log.levels.INFO,
              { title = "Git" }
            )
          end,
          desc = "Git stage all changes",
        },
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

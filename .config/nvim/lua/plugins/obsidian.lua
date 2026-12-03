return {
  "epwalsh/obsidian.nvim",
  commit = "ae1f76a75c7ce36866e1d9342a8f6f5b9c2caf9b",
  ft = "markdown",
  dependencies = {
    { "nvim-lua/plenary.nvim", commit = "74b06c6c75e4eeb3108ec01852001636d85a932b" },
  },
  opts = {
    workspaces = {
      {
        name = "obsidian-developer-vault",
        path = "~/vault/obsidian-developer-vault",
      },
    },
    ui = {
      enable = false,
      checkboxes = {
        [" "] = { order = 1, char = " ", hl_group = "ObsidianTodo" },
        ["x"] = { order = 2, char = "x", hl_group = "ObsidianDone" },
      },
    },
  },
}

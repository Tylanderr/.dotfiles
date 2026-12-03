return {
  "folke/todo-comments.nvim",
  commit = "31e3c38ce9b29781e4422fc0322eb0a21f4e8668",
  event = "VeryLazy",
  dependencies = { { "nvim-lua/plenary.nvim", commit = "74b06c6c75e4eeb3108ec01852001636d85a932b" } },
  opts = { signs = false },
  keys = {
    {
      "<leader>td",
      function()
        require("fff").live_grep({
          query = "TODO|FIXME|NOTE|HACK|WARN",
          grep = { modes = { "regex" } },
        })
      end,
      desc = "Search TODO comments",
    },
  },
}

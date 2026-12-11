return {
  "folke/trouble.nvim",
  commit = "bd67efe408d4816e25e8491cc5ad4088e708a69a",
  cmd = "Trouble",
  keys = {
    { "<leader>tf", "<cmd>Trouble diagnostics filter.severity=vim.diagnostic.severity.ERROR<CR>", desc = "Trouble errors" },
    { "<leader>tt", "<cmd>Trouble diagnostics toggle<CR>", desc = "Toggle Trouble diagnostics" },
    { "tf", function() require("trouble").jump({ skip_groups = true }) end, desc = "Jump to Trouble item" },
    { "tn", function() require("trouble").next({ skip_groups = true, jump = true }) end, desc = "Next Trouble item" },
    { "tp", function() require("trouble").prev({ skip_groups = true, jump = true }) end, desc = "Previous Trouble item" },
  },
  opts = {
    keys = {
      q = false,
      ["<C-q>"] = "close",
    },
  },
}

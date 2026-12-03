return {
  "lukas-reineke/indent-blankline.nvim",
  commit = "241f445e6b6e71880a5c535d450e36d9e85c9f61",
  event = "VeryLazy",
  main = "ibl",
  keys = {
    { "<leader>lt", "<cmd>IBLToggle<cr>", desc = "Indent (L)ine (T)oggle" },
  },
  ---@module "ibl"
  ---@type ibl.config
  opts = {
    enabled = false,
    exclude = {
      filetypes = {
        "markdown",
        "lazy",
        "dbout",
        "mason",
        "opencode",
        "opencode_output",
      },
    },
  },
}

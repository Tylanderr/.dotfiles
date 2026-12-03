return {
  "saghen/blink.cmp",
  commit = "78336bc89ee5365633bcf754d93df01678b5c08f",
  lazy = false,
  dependencies = {
    { "rafamadriz/friendly-snippets", commit = "7a1c9f7897a4eb078b157a04c7af81e5869215b1" },
  },

  ---@module "blink.cmp"
  ---@type blink.cmp.Config
  opts = {
    keymap = {
      ["<c-g>"] = { "show_documentation", "hide_documentation", "fallback" },
      ["<space>"] = false,
    },

    completion = {
      menu = {
        border = "rounded",
      },
      documentation = {
        auto_show = false,
        window = { border = "rounded" },
      },
    },

    cmdline = {
      keymap = { preset = "inherit" },
      completion = {
        menu = { auto_show = true },
        ghost_text = { enabled = false },
      },
    },

  },
  opts_extend = { "sources.default" },
  config = function(_, opts)
    require("blink.cmp").setup(opts)

    vim.keymap.set("n", "<leader>cm", function()
      local cfg = require("blink.cmp.config").completion.menu
      cfg.auto_show = not cfg.auto_show
      local state = cfg.auto_show and "shown" or "hidden"
      vim.notify("blink.cmp menu auto_show " .. state, vim.log.levels.INFO)
    end, { desc = "Toggle blink.cmp menu auto_show" })
  end,
}

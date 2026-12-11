return {
  "stevearc/oil.nvim",
  commit = "b01b38ee78db96404c139f6c8f50a44be55fe66e",
  dependencies = {
    { "nvim-tree/nvim-web-devicons", commit = "0dc0cfb0c6858041174a53c7aa4adaf65e994b3c", enabled = vim.g.have_nerd_font },
  },
  config = function()
    require("oil").setup({
      default_file_explorer = true,
      skip_confirm_for_simple_edits = true,
      view_options = {
        show_hidden = true,
      },
      keymaps = {
        -- overwrite default keymaps with custom functions
        ["<C-s>"] = false,
        ["<C-h>"] = false,
        ["<C-j>"] = false,
        ["<C-k>"] = false,
        ["<C-l>"] = false,
        ["<C-c>"] = false,
        ["<C-t>"] = false,
        ["<C-p>"] = false,
        ["<C-v>"] = { "actions.select", opts = { vertical = true } },
        ["<C-q>"] = { "actions.close", nowait = true },
      },
      float = {
        padding = 2,
        max_width = 110,
        max_height = 35,
        border = "rounded",
        win_options = {
          winblend = 1
        },
        override = function(conf)
          local ui = vim.api.nvim_list_uis()[1]
          if not ui then
            return conf
          end

          local width = math.floor(ui.width * 0.4)
          local height = math.floor(ui.height * 0.5)

          conf.width = math.min(width, conf.max_width or width)
          conf.height = math.min(height, conf.max_height or height)

          conf.row = math.floor((ui.height - conf.height) / 2)
          conf.col = math.floor((ui.width - conf.width) / 2)

          return conf
        end
      }
    })
    local function open_oil(as_float)
      local windows = require("utils.windows")
      local current_win = vim.api.nvim_get_current_win()

      if windows.is_opencode_window(current_win) then
        local target_win = windows.leftmost_window(0)
        if target_win then
          vim.api.nvim_set_current_win(target_win)
        end
      end

      local oil = require("oil")
      if as_float then
        oil.open_float()
      else
        oil.open()
      end
    end

    vim.keymap.set("n", "-", function()
      open_oil(false)
    end, { desc = "Open Oil (float)" })

    vim.keymap.set("n", "<leader>-", function()
      open_oil(true)
    end, { desc = "Open Oil" })
  end,
}

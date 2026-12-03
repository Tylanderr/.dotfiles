return {
  "folke/noice.nvim",
  commit = "7bfd942445fb63089b59f97ca487d605e715f155",
  event = "VeryLazy",
  dependencies = {
    { "MunifTanjim/nui.nvim", commit = "10fc361835c856ba4233ef5ea135b919bf3dce97" },
    {
      "rcarriga/nvim-notify",
      commit = "8701bece920b38ea289b457f902e2ad184131a5d",
      opts = {
        stages = "static",
        render = "minimal",
        minimum_width = 10
      }
    },
  },
  opts = {
    routes = {
      {
        filter = {
          event = { "msg_show", "notify" },
          find = 'Error in decoration provider "line" %(ns=nvim%.treesitter%.highlighter%):',
          cond = function(message)
            return message:content():find("Index out of bounds", 1, true) ~= nil
          end,
        },
        opts = { skip = true },
      },
      {
        filter = {
          event = "msg_show",
          any = {
            { find = "%d+L, %d+B" },
            { find = "; after #%d+" },
            { find = "; before #%d+" },
            { find = "%d fewer lines" },
            { find = "%d more lines" },
            { find = "Type  :qa" },

            -- jdtls messages to ignore
            { find = "Publish Diagnostics" },
            { find = "Validate documents" },
            { find = "Building -" },

            -- lua_ls messages to ignore
            { find = "Diagnosing -" },
            { find = "Processing -" },

            -- treesitter error
            { find = "nvim__redraw" },
          },
        },
        opts = { skip = true },
      },
      {
        filter = {
          event = "notify",
          any = {
            { find = "is deprecated" },
            { find = "stack traceback" },
            { find = "No results found" }
          }
        },
      },
      {
        filter = { event = "notify" },
        view = "notify",
        opts = { replace = true, merge = false },
      },
    },
    messages = {
      enabled = true
    },
    notify = {
      enabled = true,
    },
    lsp = {
      override = {
        ["vim.lsp.util.convert_input_to_markdown_lines"] = true,
        ["vim.lsp.util.stylize_markdown"] = true,
      },
      progress = {
        enabled = false
      },
      hover = {
        enabled = false
      }
    },
    commands = {
      history = {
        view = "popup"
      }
    },
  },
  keys = {
    { "<leader>nd", "<cmd>NoiceDismiss<CR>", desc = "Dismiss Noice Message" },
    { "<leader>nl", "<cmd>NoiceHistory<CR>", desc = "Show recent noice messages" },
  },
}

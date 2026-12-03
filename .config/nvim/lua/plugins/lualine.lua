return {
  "nvim-lualine/lualine.nvim",
  commit = "221ce6b2d999187044529f49da6554a92f740a96",
  lazy = false,
  priority = 1000,
  config = function()
    require("lualine").setup {
      options = {
        theme = "tokyonight"
      },
      sections = {
        lualine_b = {
          "branch"
        },
        lualine_c = {
          {
            "filename",
            path = 1
          }
        },
        lualine_x = {
          {
            "encoding"
          }
        }
      }
    }
  end
}

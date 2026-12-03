return {
  "kristijanhusak/vim-dadbod-ui",
  commit = "0295f0360f9f6eace055a4897e1b288ac1a6722d",
  dependencies = {
    { "tpope/vim-dadbod", commit = "6d1d41da4873a445c5605f2005ad2c68c99d8770" },
    { "kristijanhusak/vim-dadbod-completion", commit = "8c65c6b02e8434e5360fc78097e489c05e899697", ft = { "sql", "mysql", "plsql" } },
  },
  cmd = {
    "DBUI",
    "DBUIToggle",
    "DBUIAddConnection",
    "DBUIFindBuffer",
  },
  init = function()
    vim.g.db_ui_use_nerd_fonts = 1
    vim.g.omni_sql_no_default_maps = 1
    vim.g.db_ui_save_location = "~/connections/"
    vim.keymap.set("n", "<leader>db", "<cmd>tabnew|DBUIToggle<CR>")

    vim.api.nvim_create_autocmd("FileType", {
      pattern = "dbout",
      callback = function()
        vim.cmd("resize 50")
      end
    })
  end,
}

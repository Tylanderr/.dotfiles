return {
  "neovim/nvim-lspconfig",
  commit = "06aa01dd2fbc5ae0b0da17789c04d1a2c793e731",
  lazy = false,
  dependencies = {
    { "mason-org/mason.nvim", commit = "2a6940af80375532e5e9e7c1f2fc6319a1b7a69d", opts = { ui = { border = "rounded" } } },
    { "folke/lazydev.nvim", commit = "ff2cbcba459b637ec3fd165a2be59b7bbaeedf0d", ft = "lua", opts = {} },
    { "deathbeam/lspecho.nvim", commit = "883f6c0a3f5c36047e68c989484565a4a6357ca0", opts = { echo = true } },
  },
  config = function()
    local function is_virtual_uri(filename)
      local scheme = filename:match("^([%a][%w+.-]*):")
      return scheme ~= nil and scheme ~= "file" and not filename:match("^%a:[/\\]")
    end

    local function unique_locations(items)
      local seen, unique = {}, {}

      for _, item in ipairs(items) do
        local filename = item.filename
        if not filename or filename == "" then
          filename = vim.api.nvim_buf_get_name(item.bufnr or 0)
        end
        if filename:match("^file:") then
          filename = vim.uri_to_fname(filename)
        end
        if not is_virtual_uri(filename) then
          filename = vim.fs.normalize(vim.fn.fnamemodify(filename, ":p"))
        end

        local key = table.concat({ filename, tostring(item.lnum), tostring(item.col) }, "\0")
        if not seen[key] then
          seen[key] = true
          unique[#unique + 1] = vim.tbl_extend("force", item, { filename = filename })
        end
      end

      return unique
    end

    local function picker_item(item)
      local path = item.filename
      if not is_virtual_uri(path) then
        path = vim.fn.fnamemodify(path, ":p:.")
      end
      local text = item.text or ""

      return {
        path = item.filename,
        bufnr = item.bufnr,
        lnum = item.lnum,
        col = item.col,
        text = string.format("%s│%s│%s%s", path, item.lnum or 1, item.col or 1, text == "" and "" or ("│ " .. text)),
      }
    end

    local function pick_unique_locations(list)
      local items = vim.tbl_map(picker_item, unique_locations(list.items))

      if #items == 0 then
        vim.notify("No locations found", vim.log.levels.INFO)
        return
      end

      require("mini.pick").start({
        source = { name = list.title, items = items },
      })
    end

    vim.api.nvim_create_autocmd("LspAttach", {
      group = vim.api.nvim_create_augroup("kickstart-lsp-attach", { clear = true }),
      callback = function(event)
        local map = function(keys, func, desc)
          vim.keymap.set("n", keys, func, { buffer = event.buf, desc = "LSP: " .. desc })
        end

        map("gd", function()
          local bufnr = event.buf
          local method_reference_col

          if vim.bo[bufnr].filetype == "java"
            and #vim.lsp.get_clients({ bufnr = bufnr, name = "jdtls" }) > 0 then
            local row, col = unpack(vim.api.nvim_win_get_cursor(0))
            local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, true)[1] or ""
            local preceding = line:sub(1, col)
            local method_name = line:sub(col + 1):match("^([%a_$][%w_$]*)")

            -- JDTLS can resolve the `::` boundary as the functional-interface method.
            if preceding:match("::%s*$") and method_name and #method_name > 1 then
              method_reference_col = col + 1
            end
          end

          local function handle_locations(list)
            local items = unique_locations(list.items)

            if #items == 1 then
              local item = items[1]
              local target_bufnr = item.bufnr or vim.fn.bufadd(item.filename)

              vim.fn.bufload(target_bufnr)
              vim.cmd("normal! m'")
              vim.api.nvim_win_set_buf(0, target_bufnr)
              vim.api.nvim_win_set_cursor(0, { item.lnum, item.col - 1 })
              return
            end

            if #items > 1 then
              pick_unique_locations(list)
            else
              vim.notify("No locations found", vim.log.levels.INFO)
            end
          end

          if method_reference_col then
            local row = vim.api.nvim_win_get_cursor(0)[1]
            vim.lsp.buf_request_all(bufnr, "textDocument/definition", function(client)
              local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
              params.position = vim.pos(bufnr, row - 1, method_reference_col):to_lsp(client.offset_encoding)
              return params
            end, function(results)
              local items = {}
              for client_id, response in pairs(results) do
                if response.result then
                  local client = vim.lsp.get_client_by_id(client_id)
                  if client then
                    local locations = vim.islist(response.result) and response.result or { response.result }
                    vim.list_extend(items, vim.lsp.util.locations_to_items(locations, client.offset_encoding))
                  end
                end
              end

              handle_locations({ title = "LSP definitions", items = items })
            end)
          else
            vim.lsp.buf.definition({ on_list = handle_locations })
          end
        end, "[G]oto [D]efinition")

        map("gr", function() vim.lsp.buf.references(nil, { on_list = pick_unique_locations }) end, "[G]oto [R]eferences")
        map("gi", function() vim.lsp.buf.implementation({ on_list = pick_unique_locations }) end, "[G]oto [I]mplementation")
        map("gD", function() vim.lsp.buf.declaration({ on_list = pick_unique_locations }) end, "[G]oto [D]eclaration")
        map("gy", function() vim.lsp.buf.type_definition({ on_list = pick_unique_locations }) end, "Goto T[y]pe Definition")

        map("K", function() vim.lsp.buf.hover({ border = "rounded" }) end, "Hover Documentation")
        map("<leader>rn", vim.lsp.buf.rename, "[R]e[n]ame")
        map("<leader>ca", vim.lsp.buf.code_action, "[C]ode [A]ction")
        map("<leader>vd", function() vim.diagnostic.open_float() end, "Open diagnostics float")
        map("<leader>li", "<cmd>checkhealth vim.lsp<CR>", "Open LSP health")
        map("<leader>lr", "<cmd>lsp restart<CR>", "Restart LSP")
      end,
    })

    local active = {
      "html",
      "lua_ls",
    }

    local home_servers = {
      "gopls",
      "templ",
    }

    local work_servers = {
      "angularls",
      "ansiblels",
      "ts_ls",
      "yamlls",
      "nginx_language_server",
      "pylsp",
      -- "copilot"
    }

    if vim.fn.hostname() == "tjh" then
      vim.list_extend(active, home_servers)
    else
      vim.list_extend(active, work_servers)
    end

    vim.lsp.enable(active)

    vim.diagnostic.config({
      virtual_text = false,
      underline = false,
      float = {
        border = "rounded",
      }
    })

    vim.keymap.set("n", "<leader>lx", function()
      local diagnosticVisible = vim.diagnostic.config().virtual_text
      vim.diagnostic.config({
        virtual_text = not diagnosticVisible,
      })
    end)
  end,
}

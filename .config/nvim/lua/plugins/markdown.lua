return {
  "MeanderingProgrammer/render-markdown.nvim",
  commit = "d0eec75532054052517b493f70d9e804fb40a35c",
  ft = { "markdown", "opencode_output" },
  config = function()
    local render_markdown = require("render-markdown")
    render_markdown.setup({
      render_modes = { "n", "no", "i", "c", "t", "v", "V", "\22" },
      anti_conceal = {
        enabled = false,
      },
      -- A lone "-" under a text line parses as a setext underline, which the plugin
      -- hides with conceal_lines. Disable so empty bullets stay visible.
      heading = { setext = false },
      -- The plugin owns these options and applies them on every update.
      -- Rendered: cursor line stays concealed. Not rendered: cursor line reveals raw syntax.
      win_options = {
        conceallevel = { default = 2, rendered = 3 },
        concealcursor = { default = "", rendered = "nvic" },
      },
      file_types = { "markdown", "opencode_output" },
    })

    local markdown_render_enabled = true

    local function add_missing_task_checkboxes(buf)
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local changed = false
      local added = 0

      for i, line in ipairs(lines) do
        local prefix = line:match("^(%s*%-%s+)")
          or line:match("^(%s*%*%s+)")
          or line:match("^(%s*%+%s+)")
          or line:match("^(%s*%d+[.)]%s+)")

        if prefix then
          local body = line:sub(#prefix + 1)
          local has_checkbox =
            body:match("^%[[ xX]%]%s") ~= nil
            or body:match("^%[[ xX]%]$") ~= nil

          if body:match("%S") and not has_checkbox then
            lines[i] = prefix .. "[ ] " .. body
            changed = true
            added = added + 1
          end
        end
      end

      if changed then
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.notify("Added " .. added .. " checkbox(es)", vim.log.levels.INFO)
      else
        vim.notify("No unchecked list items found", vim.log.levels.INFO)
      end
    end

    -- An empty list item directly under a paragraph/list line is not parsed as a
    -- list_item (CommonMark), so render-markdown skips it. Draw the bullet ourselves.
    local empty_ns = vim.api.nvim_create_namespace("md_empty_bullets")
    local bullet_icons = { "●", "○", "◆", "◇" }

    local function render_empty_bullets(buf)
      if not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      vim.api.nvim_buf_clear_namespace(buf, empty_ns, 0, -1)
      local ft = vim.bo[buf].filetype
      if not markdown_render_enabled or (ft ~= "markdown" and ft ~= "opencode_output") then
        return
      end

      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local in_fence = false
      local stack = {} -- indents of open list levels
      for i, line in ipairs(lines) do
        if line:match("^%s*```") or line:match("^%s*~~~") then
          in_fence = not in_fence
        elseif not in_fence then
          local indent, marker = line:match("^(%s*)([-*+])%s*$")
          local item_indent = indent or line:match("^(%s*)[-*+]%s")
          if item_indent then
            local width = #item_indent
            while #stack > 0 and stack[#stack] > width do
              table.remove(stack)
            end
            if #stack == 0 or stack[#stack] < width then
              table.insert(stack, width)
            end
          elseif line:match("%S") and not line:match("^%s") then
            stack = {}
          end

          if marker then
            local ok, node = pcall(vim.treesitter.get_node, { bufnr = buf, pos = { i - 1, #indent } })
            local ntype = ok and node and node:type() or ""
            if not ntype:match("^list_marker") then
              local icon = bullet_icons[((#stack - 1) % #bullet_icons) + 1]
              vim.api.nvim_buf_set_extmark(buf, empty_ns, i - 1, #indent, {
                virt_text = { { icon, "RenderMarkdownBullet" } },
                virt_text_pos = "overlay",
                hl_mode = "combine",
              })
            end
          end
        end
      end
    end

    local function set_markdown_render_state(buf)
      if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
        return
      end

      local ft = vim.bo[buf].filetype
      if ft ~= "markdown" and ft ~= "opencode_output" then
        return
      end

      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        vim.wo[win].wrap = true
        vim.wo[win].linebreak = true
        vim.wo[win].breakindent = true
      end

      if ft == "markdown" then
        vim.keymap.set("n", "<leader>mt", function()
          add_missing_task_checkboxes(buf)
        end, {
          buffer = buf,
          desc = "Add checkboxes to Markdown list items",
        })
      end

      vim.keymap.set("n", "j", "gj", { buffer = buf, desc = "Move down by display line" })
      vim.keymap.set("n", "k", "gk", { buffer = buf, desc = "Move up by display line" })

      local manager = require("render-markdown.core.manager")
      if not manager.attached(buf) then
        return
      end

      local desired = markdown_render_enabled
      -- Always force an update: the plugin's initial render can run before the
      -- window/parser is ready when lazy-loaded, leaving the buffer unrendered
      -- until the next cursor event.
      manager.set_buf(buf, desired)
    end

    vim.keymap.set("n", "<leader>mr", function()
      markdown_render_enabled = not markdown_render_enabled
      render_markdown.set(markdown_render_enabled)

      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "opencode_output" then
          set_markdown_render_state(buf)
        end
      end

      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        render_empty_bullets(buf)
      end

      local state = markdown_render_enabled and "enabled" or "disabled"
      vim.notify("Markdown rendering " .. state, vim.log.levels.INFO)
    end, { desc = "Toggle markdown rendering" })

    local markdown_render_group = vim.api.nvim_create_augroup("OpencodeMarkdownRender", { clear = true })
    vim.api.nvim_create_autocmd({ "BufEnter", "FileType" }, {
      group = markdown_render_group,
      callback = function(args)
        vim.schedule(function()
          set_markdown_render_state(args.buf)
        end)
      end,
    })

    vim.api.nvim_create_autocmd({ "BufEnter", "FileType", "TextChanged", "TextChangedI" }, {
      group = markdown_render_group,
      callback = function(args)
        vim.schedule(function()
          render_empty_bullets(args.buf)
        end)
      end,
    })

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      vim.schedule(function()
        render_empty_bullets(buf)
        set_markdown_render_state(buf)
      end)
    end
  end,
}

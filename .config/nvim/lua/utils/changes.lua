local M = {}

local api = vim.api
local reviews = {}
-- Where the most recently closed or left review stood; the next review of
-- the same repository reopens there.
local last_state = nil
local unit_baselines = {}
-- Absolute path -> wall-clock time (microseconds) of the agent's first edit
-- to that file in the current unit. Recorded even while no review is open.
local first_edits = {}
local namespaces = {
  diff = api.nvim_create_namespace("AgentChangesDiff"),
  syntax = api.nvim_create_namespace("AgentChangesSyntax"),
  panel = api.nvim_create_namespace("AgentChangesPanel"),
}

local panel_width = 30
local max_syntax_bytes = 1024 * 1024
local file_context = 6
local diff_options = {
  result_type = "indices",
  algorithm = "myers",
  indent_heuristic = true,
}
local review_window_settings = {
  { "foldmethod", "manual" },
  { "foldenable", true },
  { "foldlevel", 0 },
  { "foldcolumn", "1" },
  { "foldtext", "foldtext()" },
  { "number", true },
  { "relativenumber", true },
  { "wrap", false },
  { "list", false },
  { "spell", false },
  { "statuscolumn", "%!v:lua.require'utils.changes'.statuscolumn()" },
  { "winbar", "" },
}

local close_review, refresh, load_file, open_panel, close_panel

-- Highlights follow diffview.hl's links while keeping this module usable alone.
local function setup_highlights()
  local function link(name, target)
    api.nvim_set_hl(0, name, { link = target, default = true })
  end

  link("AgentChangesAdd", "DiffAdd")
  link("AgentChangesDelete", "DiffDelete")
  local title = api.nvim_get_hl(0, { name = "Label", link = false })
  title.bold, title.default = true, true
  api.nvim_set_hl(0, "AgentChangesPanelTitle", title)
  local counter = api.nvim_get_hl(0, { name = "Identifier", link = false })
  counter.bold, counter.default = true, true
  api.nvim_set_hl(0, "AgentChangesPanelCounter", counter)
  link("AgentChangesPanelRootPath", "AgentChangesPanelTitle")
  link("AgentChangesPanelPath", "Comment")
  link("AgentChangesPanelFileName", "Normal")
  link("AgentChangesPanelSelected", "Type")
  link("AgentChangesPanelInsertions", "diffAdded")
  link("AgentChangesPanelDeletions", "diffRemoved")
  link("AgentChangesPanelNonText", "NonText")
  link("AgentChangesPanelStatusAdded", "diffAdded")
  link("AgentChangesPanelStatusModified", "diffChanged")
  link("AgentChangesPanelStatusDeleted", "diffRemoved")
end

setup_highlights()
api.nvim_create_autocmd("ColorScheme", {
  group = api.nvim_create_augroup("AgentChangesHighlights", { clear = true }),
  callback = setup_highlights,
})

local status_highlights = {
  A = "AgentChangesPanelStatusAdded",
  M = "AgentChangesPanelStatusModified",
  D = "AgentChangesPanelStatusDeleted",
}

local row_highlights = {
  add = "AgentChangesAdd",
  delete = "AgentChangesDelete",
}

local function leftmost_non_opencode_window(tabpage)
  return require("utils.windows").leftmost_window(tabpage, {
    exclude = function(win)
      return vim.bo[api.nvim_win_get_buf(win)].filetype == "AgentChangesFiles"
    end,
  })
end

local function is_current_review(review)
  return reviews[review.tabpage] == review
    and api.nvim_win_is_valid(review.win)
    and api.nvim_win_get_tabpage(review.win) == review.tabpage
    and api.nvim_win_get_buf(review.win) == review.buf
end

local function without_equalalways(fn)
  local equalalways = vim.o.equalalways
  vim.o.equalalways = false
  local ok, result = pcall(fn)
  vim.o.equalalways = equalalways
  if not ok then
    error(result, 0)
  end
  return result
end

local function read_file(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local data = file:read("*a")
  file:close()
  return data
end

-- Changed files ---------------------------------------------------------------

-- Microsecond timestamps keep wall-clock times exact within a Lua double.
local function now_us()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1e6 + usec
end

local function mtime_us(path)
  local stat = vim.uv.fs_stat(path)
  if not stat then return nil end
  return stat.mtime.sec * 1e6 + math.floor(stat.mtime.nsec / 1e3)
end

local function clear_first_edits(root)
  local prefix = root .. "/"
  for path in pairs(first_edits) do
    if path:sub(1, #prefix) == prefix then
      first_edits[path] = nil
    end
  end
end

-- Files in the order the agent first edited them, oldest first.
local function build_entries(files)
  local entries, ordered = {}, {}
  table.sort(files, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    return a.path < b.path
  end)
  for _, file in ipairs(files) do
    ordered[#ordered + 1] = file
    entries[#entries + 1] = { kind = "file", index = #ordered }
  end
  return entries, ordered
end

-- Diff model ------------------------------------------------------------------

local function split_lines(text)
  if text == "" then
    return {}
  end
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

local function compute_folds(rows)
  local visible = {}
  for row, info in ipairs(rows) do
    if info.kind ~= "context" then
      for i = math.max(1, row - file_context), math.min(#rows, row + file_context) do
        visible[i] = true
      end
    end
  end
  local folds, start = {}, nil
  for row = 1, #rows + 1 do
    if row <= #rows and not visible[row] then
      start = start or row
    elseif start then
      folds[#folds + 1] = { start, row - 1 }
      start = nil
    end
  end
  return folds
end

local function diff_starts(old_start, old_count, new_start, new_count)
  return old_start + (old_count == 0 and 1 or 0), new_start + (new_count == 0 and 1 or 0)
end

local function message_model(lines)
  local rows = {}
  for i = 1, #lines do
    rows[i] = { kind = "message" }
  end
  return { lines = lines, rows = rows, folds = {} }
end

local function build_model(old_text, new_text)
  local hunks = vim.text.diff(old_text, new_text, diff_options)
  if not hunks or #hunks == 0 then
    return nil
  end

  local old_lines, new_lines = split_lines(old_text), split_lines(new_text)
  local model = {
    lines = {}, rows = {}, old_rows = {}, new_rows = {},
    old_text = old_text, new_text = new_text,
  }
  local function push(text, info)
    local row = #model.lines + 1
    model.lines[row], model.rows[row] = text or "", info
    if info.new then
      model.new_rows[info.new] = row
    end
    if info.old and info.kind ~= "context" then
      model.old_rows[info.old] = row
    end
    if info.kind ~= "context" and not model.first_change then
      model.first_change = row
    end
    return row
  end

  local old_i, new_i = 1, 1
  local function append_context_until(old_stop)
    while old_i < old_stop do
      push(new_lines[new_i], { kind = "context", old = old_i, new = new_i })
      old_i, new_i = old_i + 1, new_i + 1
    end
  end

  for hunk_index, hunk in ipairs(hunks) do
    local old_start, old_count, new_start, new_count = hunk[1], hunk[2], hunk[3], hunk[4]
    -- For a zero-count side, the start is the line before the insertion point.
    old_start, new_start = diff_starts(old_start, old_count, new_start, new_count)
    append_context_until(old_start)

    for i = 0, old_count - 1 do
      push(old_lines[old_start + i], {
        kind = "delete",
        old = old_start + i,
        hunk = hunk_index,
      })
    end
    for i = 0, new_count - 1 do
      push(new_lines[new_start + i], { kind = "add", new = new_start + i, hunk = hunk_index })
    end
    old_i, new_i = old_start + old_count, new_start + new_count
  end
  append_context_until(#old_lines + 1)

  model.folds = compute_folds(model.rows)
  return model
end

local function git_result(args, cwd)
  local command = { "git" }
  vim.list_extend(command, args)
  local result = vim.system(command, { cwd = cwd, text = false }):wait()
  return result.code == 0 and result.stdout or nil
end

-- Unit baselines ---------------------------------------------------------------
-- A baseline pins the commit plus the contents of every file that was already
-- dirty when the unit began (string = contents, false = file did not exist).
-- Files absent from `files` are unchanged since `head`, so `head` supplies them.
-- Without a captured baseline the review compares against HEAD.

local function split_nul(output)
  return vim.tbl_filter(function(path) return path ~= "" end, vim.split(output or "", "\0", { plain = true }))
end

local function changed_paths(root, head)
  local tracked
  if head then
    tracked = git_result({ "diff", "--name-only", "--no-renames", "-z", head, "--" }, root)
  else
    tracked = git_result({ "ls-files", "-z" }, root)
  end
  if not tracked then return nil, "Could not compare working tree with the unit baseline." end
  local untracked = git_result({ "ls-files", "--others", "--exclude-standard", "-z" }, root)
  if not untracked then return nil, "Could not list untracked files." end
  return split_nul(tracked .. "\0" .. untracked)
end

local function capture_unit_baseline(root)
  local head = git_result({ "rev-parse", "--verify", "-q", "HEAD" }, root)
  head = head and vim.trim(head) or false
  local paths = changed_paths(root, head)
  if not paths then return false end
  local files = {}
  for _, path in ipairs(paths) do
    files[path] = read_file(root .. "/" .. path) or false
  end
  unit_baselines[root] = { head = head, files = files }
  return true
end

local function unit_baseline(root)
  return unit_baselines[root] or { head = "HEAD", files = {} }
end

-- Contents of `path` when the current unit began, or false if it did not exist.
local function baseline_text(root, path)
  local baseline = unit_baseline(root)
  local text = baseline.files[path]
  if text ~= nil then return text end
  if not baseline.head then return false end
  return git_result({ "cat-file", "-p", baseline.head .. ":" .. path }, root) or false
end

local function looks_binary(text)
  return text and text:sub(1, 8000):find("\0", 1, true) ~= nil
end

-- Files whose contents differ from where they stood when the unit began.
-- Returns nil, message on failure.
local function collect_unit_files(root)
  local baseline = unit_baseline(root)
  local candidates = {}
  for path in pairs(baseline.files) do
    candidates[path] = true
  end
  local paths, err = changed_paths(root, baseline.head)
  if not paths then return nil, err end
  for _, path in ipairs(paths) do
    candidates[path] = true
  end

  local files = {}
  for path in pairs(candidates) do
    local before = baseline_text(root, path)
    local after = read_file(root .. "/" .. path) or false
    if before ~= after then
      local file = {
        path = path,
        status = before == false and "A" or after == false and "D" or "M",
        additions = 0,
        deletions = 0,
        old_text = before or "",
      }
      local absolute = root .. "/" .. path
      -- Agent edit time when known, else last modification; deleted files
      -- without a recorded edit go last.
      file.order = first_edits[absolute] or mtime_us(absolute) or math.huge
      if looks_binary(before) or looks_binary(after) then
        file.binary = true
      else
        local hunks = vim.text.diff(file.old_text, after or "", diff_options)
        for _, hunk in ipairs(hunks or {}) do
          file.deletions = file.deletions + hunk[2]
          file.additions = file.additions + hunk[4]
        end
      end
      files[#files + 1] = file
    end
  end
  return files
end

local function apply_syntax(buf, model, path)
  local filetype = vim.filetype.match({ filename = path })
  local lang = filetype and vim.treesitter.language.get_lang(filetype)
  if not lang then return end

  local parser_ok = pcall(vim.treesitter.language.add, lang)
  local query_ok, query = pcall(vim.treesitter.query.get, lang, "highlights")
  if not parser_ok or not query_ok or not query then return end

  local function highlight(text, row_map)
    if text == "" or #text > max_syntax_bytes then return end
    local scratch = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(scratch, 0, -1, false, split_lines(text))
    local ok, trees = pcall(function()
      return vim.treesitter.get_parser(scratch, lang):parse()
    end)
    if ok and trees and trees[1] then
      for capture_id, node, metadata in query:iter_captures(trees[1]:root(), scratch, 0, -1) do
        local capture = query.captures[capture_id]
        if capture and capture:sub(1, 1) ~= "_" and capture ~= "spell" and capture ~= "nospell" and capture ~= "conceal" then
          local start_row, start_col, end_row, end_col = node:range()
          local priority = tonumber(metadata and metadata.priority) or 110
          for source_row = start_row, end_row do
            local display_row = row_map[source_row + 1]
            if display_row then
              local line = model.lines[display_row]
              local col_start = source_row == start_row and start_col or 0
              local col_end = math.min(source_row == end_row and end_col or #line, #line)
              if col_end > col_start then
                api.nvim_buf_set_extmark(buf, namespaces.syntax, display_row - 1, col_start, {
                  end_col = col_end,
                  hl_group = "@" .. capture .. "." .. lang,
                  priority = priority,
                })
              end
            end
          end
        end
      end
    end
    api.nvim_buf_delete(scratch, { force = true })
  end

  highlight(model.new_text, model.new_rows)
  highlight(model.old_text, model.old_rows)
end

local function render_diff(review, model, file, preserve_cursor, target_row)
  if not is_current_review(review) then return end
  local buf, win = review.buf, review.win
  local cursor = preserve_cursor and api.nvim_win_get_cursor(win) or nil

  api.nvim_buf_clear_namespace(buf, namespaces.diff, 0, -1)
  api.nvim_buf_clear_namespace(buf, namespaces.syntax, 0, -1)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, model.lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  review.model = model

  for row, info in ipairs(model.rows) do
    local group = row_highlights[info.kind]
    if group then
      api.nvim_buf_set_extmark(buf, namespaces.diff, row - 1, 0, { line_hl_group = group })
    end
  end

  if file then
    apply_syntax(buf, model, file.path)
  end

  vim.wo[win][0].winbar = file and (" CURRENT UNIT - " .. file.path:gsub("%%", "%%%%")) or ""
  api.nvim_win_call(win, function()
    pcall(vim.cmd, "normal! zE")
    for _, fold in ipairs(model.folds) do
      if fold[2] > fold[1] then
        vim.cmd(("%d,%dfold"):format(fold[1], fold[2]))
      end
    end
    pcall(vim.cmd, "normal! zM")
  end)

  local row = target_row or (cursor and math.min(cursor[1], math.max(1, #model.lines))) or model.first_change or 1
  api.nvim_win_set_cursor(win, { row, 0 })
  if target_row or not cursor then
    api.nvim_win_call(win, function()
      vim.cmd("normal! zv")
      vim.cmd("normal! zz")
    end)
  end
end

local function show_message(review, lines)
  review.loaded_path = nil
  render_diff(review, message_model(lines), nil, false)
end

local function get_file_icon(path)
  local ok, devicons = pcall(require, "nvim-web-devicons")
  if not ok then return nil end
  local name = vim.fs.basename(path)
  return devicons.get_icon(name, name:match("%.([^.]+)$"), { default = true })
end

-- Panel -----------------------------------------------------------------------

local function render_panel(review)
  local panel = review.panel
  if not (panel and api.nvim_buf_is_valid(panel.buf) and api.nvim_win_is_valid(panel.win)) then return end

  local lines, marks, current = {}, {}, ""
  local function add(text, group)
    if group and text ~= "" then
      marks[#marks + 1] = { #lines, #current, #current + #text, group }
    end
    current = current .. text
  end
  local function newline()
    lines[#lines + 1] = current
    current = ""
  end

  panel.row_to_file, panel.file_to_row = {}, {}
  add(vim.fn.fnamemodify(review.root or vim.fn.getcwd(), ":~"), "AgentChangesPanelRootPath"); newline()
  add("Help: ", "AgentChangesPanelPath"); add("g?", "AgentChangesPanelCounter"); newline()
  newline()
  add("Changes ", "AgentChangesPanelTitle")
  add(("(%d)"):format(#review.files), "AgentChangesPanelCounter"); newline()

  for _, entry in ipairs(review.entries) do
    local file = review.files[entry.index]
    panel.row_to_file[#lines + 1] = entry.index
    panel.file_to_row[entry.index] = #lines + 1
    add(file.status .. "  ", status_highlights[file.status])
    local icon, icon_hl = get_file_icon(file.path)
    if icon then add(icon .. " ", icon_hl) end
    add(vim.fs.basename(file.path), entry.index == review.index and "AgentChangesPanelSelected" or "AgentChangesPanelFileName")
    if file.binary then
      add(" -", "AgentChangesPanelNonText")
    else
      add(" " .. tostring(file.additions), "AgentChangesPanelInsertions")
      add(", ")
      add(tostring(file.deletions), "AgentChangesPanelDeletions")
    end
    newline()
  end

  newline()
  add("Showing changes for:", "AgentChangesPanelTitle"); newline()
  add("Current unit", "AgentChangesPanelPath"); newline()

  vim.bo[panel.buf].modifiable = true
  api.nvim_buf_set_lines(panel.buf, 0, -1, false, lines)
  vim.bo[panel.buf].modifiable = false
  api.nvim_buf_clear_namespace(panel.buf, namespaces.panel, 0, -1)
  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(panel.buf, namespaces.panel, mark[1], mark[2], {
      end_col = mark[3], hl_group = mark[4],
    })
  end
  local row = panel.file_to_row[review.index]
  if row then api.nvim_win_set_cursor(panel.win, { row, 0 }) end
end

local function map(buf, key, callback, desc, opts)
  vim.keymap.set("n", key, callback, vim.tbl_extend("force", {
    buffer = buf,
    silent = true,
    desc = desc,
  }, opts or {}))
end

local function select_offset(review, offset)
  if #review.files == 0 then return end
  load_file(review, ((review.index or 1) - 1 + offset) % #review.files + 1)
end

local help_lines = {
  "<Tab>/<S-Tab>  next/previous file",
  "<CR>/o/l       open selected file (panel)",
  "]c / [c        next/previous hunk",
  "zo/zc/zR/zM    expand/collapse unchanged context",
  "gf             close review and edit file at cursor line",
  "<leader>b      toggle file panel",
  "<leader>e      focus file panel",
  "r              refresh changes",
  "<C-q>          close review",
}

local function set_common_keymaps(review, buf)
  map(buf, "<C-q>", function() close_review(review) end, "Close changes review", { nowait = true })
  map(buf, "r", function() refresh(review) end, "Refresh changes review")
  map(buf, "<Tab>", function() select_offset(review, 1) end, "Next changed file")
  map(buf, "<S-Tab>", function() select_offset(review, -1) end, "Previous changed file")
  map(buf, "<leader>b", function()
    if review.panel and api.nvim_win_is_valid(review.panel.win) then
      review.panel_preference = false
      close_panel(review)
      if api.nvim_win_is_valid(review.win) then api.nvim_set_current_win(review.win) end
    else
      review.panel_preference = true
      open_panel(review)
    end
  end, "Toggle changed-files panel")
  map(buf, "<leader>e", function()
    review.panel_preference = true
    open_panel(review)
    if review.panel then api.nvim_set_current_win(review.panel.win) end
  end, "Focus changed-files panel")
  map(buf, "g?", function()
    vim.notify(table.concat(help_lines, "\n"), vim.log.levels.INFO, { title = "Changes review" })
  end, "Changes review help")
end

open_panel = function(review)
  if #review.files <= 1 then return end
  if review.panel and api.nvim_win_is_valid(review.panel.win) then return end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "AgentChangesFiles"
  vim.bo[buf].modifiable = false

  local win = without_equalalways(function()
    return api.nvim_open_win(buf, false, { split = "left", win = review.win, width = panel_width })
  end)
  local wo = vim.wo[win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.statuscolumn = ""
  wo.winbar = ""
  wo.cursorline = true
  wo.wrap = false
  wo.list = false
  wo.spell = false
  wo.winfixwidth = true
  wo.winfixbuf = true
  api.nvim_win_set_width(win, panel_width)

  review.panel = { buf = buf, win = win, row_to_file = {}, file_to_row = {} }
  set_common_keymaps(review, buf)
  local function select_under_cursor()
    local index = review.panel and review.panel.row_to_file[api.nvim_win_get_cursor(0)[1]]
    if index then load_file(review, index) end
  end
  for _, key in ipairs({ "<CR>", "o", "l", "<2-LeftMouse>" }) do
    map(buf, key, select_under_cursor, "Open diff for selected file")
  end
  render_panel(review)
end

close_panel = function(review)
  local panel = review.panel
  review.panel = nil
  if panel and api.nvim_win_is_valid(panel.win) then
    without_equalalways(function()
      pcall(api.nvim_win_close, panel.win, true)
    end)
  end
end

-- Navigation and file loading -------------------------------------------------

local function jump_hunk(review, direction)
  local model = review.model
  if not model then return end
  local function is_start(row)
    local current = model.rows[row]
    local previous = model.rows[row - 1]
    return current and row_highlights[current.kind] and (not previous or not row_highlights[previous.kind])
  end
  local row = api.nvim_win_get_cursor(review.win)[1] + direction
  while row >= 1 and row <= #model.rows do
    if is_start(row) then
      api.nvim_win_set_cursor(review.win, { row, 0 })
      vim.cmd("normal! zv")
      return
    end
    row = row + direction
  end
end

-- Resolve a diff row to a line in the working-tree file. Rows without a
-- new-side line fall back to the next surviving line, then the previous one.
local function file_position(model, row)
  local info = model.rows[row]
  if not info then return nil end
  if info.new then
    return info.new, true
  end
  for r = row + 1, #model.rows do
    if model.rows[r].new then return model.rows[r].new, false end
  end
  for r = row - 1, 1, -1 do
    if model.rows[r].new then return model.rows[r].new, false end
  end
end

local function goto_file(review)
  local file = review.files[review.index or 0]
  local model = review.model
  if not (file and model and review.root) or file.status == "D" then return end
  local target_line = file_position(model, api.nvim_win_get_cursor(review.win)[1])
  local win, path = review.win, review.root .. "/" .. file.path
  close_review(review)
  if not api.nvim_win_is_valid(win) then return end
  api.nvim_set_current_win(win)
  vim.cmd.edit(vim.fn.fnameescape(path))
  if target_line then pcall(api.nvim_win_set_cursor, win, { target_line, 0 }) end
end

load_file = function(review, index)
  local file = review.files[index]
  if not file or not is_current_review(review) then return end
  local preserve_cursor = review.loaded_path == file.path
  review.index = index
  render_panel(review)

  local model
  if file.binary then
    model = message_model({ ("Binary file %s differs."):format(file.path) })
  else
    local new_text = ""
    if file.status ~= "D" then
      new_text = read_file(review.root .. "/" .. file.path) or ""
    end
    model = build_model(file.old_text, new_text)
      or message_model({ ("No textual changes in %s."):format(file.path) })
  end
  render_diff(review, model, file, preserve_cursor)
  if review.resume_bookmark and review.resume_bookmark.selected_path == file.path then
    local bm = review.resume_bookmark
    if bm.cursor then
      local row = bm.cursor[1]
      local same = model.rows[row] and model.rows[row].old == bm.old and model.rows[row].new == bm.new
      if not same then
        row = (bm.new and model.new_rows and model.new_rows[bm.new])
          or (bm.old and model.old_rows and model.old_rows[bm.old])
          or row
      end
      row = math.max(1, math.min(row, #model.lines))
      local col = math.max(0, math.min(bm.cursor[2], #(model.lines[row] or "")))
      api.nvim_win_set_cursor(review.win, { row, col })
      api.nvim_win_call(review.win, function()
        vim.cmd("normal! zv")
        if same and bm.topline then
          vim.fn.winrestview({ topline = math.max(1, math.min(bm.topline, row)) })
        end
      end)
    end
    review.resume_bookmark = nil
  end
  review.loaded_path = file.path
end

-- Review lifecycle ------------------------------------------------------------

-- Record where the review stands. Only meaningful while the review buffer is
-- still displayed, so later calls after it has been swapped out are no-ops.
local function save_state(review)
  if review.suspended or not review.root then return end
  if not (api.nvim_win_is_valid(review.win) and api.nvim_win_get_buf(review.win) == review.buf) then return end
  local file = review.files[review.index or 0]
  local model = review.model
  if not (file and model) then return end
  local cursor = api.nvim_win_get_cursor(review.win)
  local view = api.nvim_win_call(review.win, vim.fn.winsaveview)
  local info = model.rows[cursor[1]] or {}
  last_state = {
    root = review.root,
    selected_path = file.path,
    cursor = cursor,
    topline = view.topline,
    old = info.old,
    new = info.new,
    panel_preference = review.panel_preference,
  }
end

local function forget_state(root)
  if last_state and last_state.root == root then
    last_state = nil
  end
end

close_review = function(review)
  if reviews[review.tabpage] ~= review then return end
  save_state(review)
  reviews[review.tabpage] = nil
  pcall(api.nvim_del_augroup_by_id, review.augroup)
  close_panel(review)
  if api.nvim_win_is_valid(review.win) then
    if api.nvim_win_get_buf(review.win) == review.buf then
      local previous = api.nvim_buf_is_valid(review.previous_buf) and review.previous_buf
        or api.nvim_create_buf(true, false)
      api.nvim_win_set_buf(review.win, previous)
    end
    for name, value in pairs(review.saved_window_options) do
      pcall(function() vim.wo[review.win][name] = value end)
    end
  end
end

local function reset_unit_state(review)
  review.snapshots = {}
  review.resume_bookmark = nil
end

refresh = function(review)
  local resume = review.pending_resume
  review.pending_resume = nil
  local cwd = vim.fn.getcwd()
  local source = api.nvim_buf_is_valid(review.previous_buf) and api.nvim_buf_get_name(review.previous_buf) or ""
  if source ~= "" then
    local source_dir = vim.fn.fnamemodify(source, ":p:h")
    if vim.fn.isdirectory(source_dir) == 1 then cwd = source_dir end
  end

  local root = git_result({ "rev-parse", "--show-toplevel" }, cwd)
  if not root or vim.trim(root) == "" then
    return show_message(review, { "Not inside a Git repository." })
  end
  root = vim.fs.normalize(vim.trim(root))
  review.root = root

  local head = git_result({ "rev-parse", "--verify", "-q", "HEAD" }, root)
  local baseline = unit_baseline(root)
  if head and vim.trim(head) ~= "" and baseline.head ~= "HEAD" and baseline.head ~= vim.trim(head) then
    unit_baselines[root] = { head = vim.trim(head), files = {} }
    clear_first_edits(root)
    reset_unit_state(review)
    forget_state(root)
  end

  if resume and last_state and last_state.root == root then
    review.resume_bookmark = last_state
    review.panel_preference = last_state.panel_preference
  end
  local selected = review.files[review.index or 0]
  local selected_path = (review.resume_bookmark and review.resume_bookmark.selected_path)
    or (selected and selected.path)

  local files, err = collect_unit_files(root)
  if not files then
    return show_message(review, { err })
  end

  for _, file in ipairs(files) do
    if review.snapshots[file.path] == nil then
      review.snapshots[file.path] = read_file(root .. "/" .. file.path) or false
    end
  end

  review.entries, review.files = build_entries(files)
  if #review.files > 1 and review.panel_preference then
    open_panel(review)
  else
    close_panel(review)
  end
  if #review.files == 0 then
    review.index = nil
    review.resume_bookmark = nil
    return show_message(review, { "No changes in the current unit." })
  end
  local index = 1
  for i, file in ipairs(review.files) do
    if file.path == selected_path then index = i; break end
  end
  load_file(review, index)
  -- The bookmark only applies to this load; drop it if its file is gone.
  review.resume_bookmark = nil
end

local function create_review(tabpage, win)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "AgentChanges" -- don't run diff syntax over source comments
  vim.bo[buf].modifiable = false
  api.nvim_buf_set_name(buf, ("AgentChanges://%d/%d"):format(tabpage, buf))

  local review = {
    tabpage = tabpage,
    win = win,
    buf = buf,
    previous_buf = api.nvim_win_get_buf(win),
    files = {},
    entries = {},
    snapshots = {},
    augroup = api.nvim_create_augroup(("AgentChanges_%d"):format(tabpage), { clear = true }),
    saved_window_options = {},
    pending_resume = true,
    panel_preference = true,
  }
  for _, setting in ipairs(review_window_settings) do
    local name, value = setting[1], setting[2]
    review.saved_window_options[name] = vim.wo[win][name]
  end
  reviews[tabpage] = review
  api.nvim_win_set_buf(win, buf)
  for _, setting in ipairs(review_window_settings) do
    local name, value = setting[1], setting[2]
    vim.wo[win][name] = value
  end

  set_common_keymaps(review, buf)
  map(buf, "]c", function() jump_hunk(review, 1) end, "Next hunk")
  map(buf, "[c", function() jump_hunk(review, -1) end, "Previous hunk")
  map(buf, "gf", function() goto_file(review) end, "Open file at cursor line")

  local function schedule_close()
    vim.schedule(function()
      if reviews[review.tabpage] ~= review or review.suspended then return end
      if api.nvim_win_is_valid(review.win) and api.nvim_win_get_buf(review.win) == review.buf then return end
      close_review(review)
    end)
  end
  -- Both events fire while the review is still in its window, so capture the
  -- position now; by the time the scheduled close runs it is gone.
  local function on_leave()
    save_state(review)
    schedule_close()
  end
  api.nvim_create_autocmd("WinClosed", {
    group = review.augroup, pattern = tostring(win), callback = on_leave,
  })
  api.nvim_create_autocmd("BufWinLeave", {
    group = review.augroup, buffer = buf, callback = on_leave,
  })
  api.nvim_set_current_win(win)
  refresh(review)
end

function M.suspend(buf)
  for _, review in pairs(reviews) do
    if review.buf == buf then
      save_state(review)
      review.suspended = true
      if api.nvim_win_is_valid(review.win) then
        for name, value in pairs(review.saved_window_options) do
          pcall(function() vim.wo[review.win][name] = value end)
        end
      end
      return
    end
  end
end

function M.resume(buf)
  for _, review in pairs(reviews) do
    if review.buf == buf then
      review.suspended = false
      if api.nvim_win_is_valid(review.win) and api.nvim_win_get_buf(review.win) == review.buf then
        for _, setting in ipairs(review_window_settings) do
          local name, value = setting[1], setting[2]
          pcall(function() vim.wo[review.win][name] = value end)
        end
      end
      return
    end
  end
end

function M.abandon(buf)
  for _, review in pairs(reviews) do
    if review.buf == buf then
      close_review(review)
      if api.nvim_buf_is_valid(buf) then
        pcall(api.nvim_buf_delete, buf, { force = true })
      end
      return
    end
  end
end

function M.statuscolumn()
  local win = vim.g.statusline_winid
  local review = reviews[api.nvim_win_get_tabpage(win)]
  local model = review and review.win == win and review.buf == api.nvim_win_get_buf(win) and review.model
  local info = model and model.rows[vim.v.lnum]
  -- Wide enough for the cursor line's absolute row so the column never shifts.
  local width = math.max(3, #tostring(model and #model.lines or 1))
  if not info or vim.v.virtnum ~= 0 then
    return "%C" .. string.rep(" ", width + 3)
  end

  local sign, group = " ", "LineNr"
  if info.new and info.kind ~= "context" then
    sign, group = "+", "AgentChangesPanelInsertions"
  elseif info.old and info.kind ~= "context" then
    sign, group = "-", "AgentChangesPanelDeletions"
  end
  -- %l honors 'number'/'relativenumber': hybrid, like a normal buffer. The
  -- cursor line (relnum 0) is left-aligned, the rest right-aligned.
  local align = vim.v.relnum == 0 and "-" or ""
  return ("%%C%%%s%dl %%#%s#%s%%* "):format(align, width, group, sign)
end

local function update_review_for_file(review, changed_path)
  if not is_current_review(review) or not review.root then return end
  local absolute = changed_path:sub(1, 1) == "/" and changed_path
    or review.root .. "/" .. changed_path
  absolute = vim.fs.normalize(absolute)
  local root = review.root
  local prefix = root .. "/"
  if absolute:sub(1, #prefix) ~= prefix then return end

  local path = absolute:sub(#prefix + 1)
  local current_text = read_file(absolute) or false
  local previous_text = review.snapshots[path]
  if previous_text == nil then
    -- The file had no change in this unit yet; its prior state is the baseline.
    previous_text = baseline_text(root, path)
  end
  if previous_text == current_text then return end

  review.snapshots[path] = current_text
  refresh(review)
end

local function agent_file_changed(args)
  local event = args.data and args.data.event
  local properties = event and event.properties
  local changed_path = properties and properties.file
  if type(changed_path) ~= "string" or changed_path == "" then return end

  local absolute = changed_path:sub(1, 1) == "/" and changed_path
    or vim.fn.getcwd() .. "/" .. changed_path
  absolute = vim.fs.normalize(absolute)
  first_edits[absolute] = first_edits[absolute] or now_us()

  for _, review in pairs(reviews) do
    update_review_for_file(review, changed_path)
  end
end

api.nvim_create_autocmd("User", {
  pattern = { "OpencodeEvent:file.edited", "OpencodeEvent:file.watcher.updated" },
  group = api.nvim_create_augroup("AgentChangesAgentEdits", { clear = true }),
  callback = agent_file_changed,
})

-- Shell tools (e.g. `git rm`) and session completion don't always produce
-- per-file events, so also refresh once the agent's work settles.
local refresh_timer
local function schedule_refresh_all()
  if refresh_timer then refresh_timer:stop() else refresh_timer = vim.uv.new_timer() end
  refresh_timer:start(150, 0, vim.schedule_wrap(function()
    for _, review in pairs(reviews) do
      if is_current_review(review) and not review.suspended then
        refresh(review)
      end
    end
  end))
end

local refresh_group = api.nvim_create_augroup("AgentChangesSettledRefresh", { clear = true })
api.nvim_create_autocmd("User", {
  pattern = "OpencodeEvent:session.idle",
  group = refresh_group,
  callback = schedule_refresh_all,
})
api.nvim_create_autocmd("User", {
  pattern = "OpencodeEvent:message.part.updated",
  group = refresh_group,
  callback = function(args)
    local event = args.data and args.data.event
    local part = event and event.properties and event.properties.part
    if type(part) == "table" and part.type == "tool" and part.tool == "bash"
        and type(part.state) == "table" and part.state.status == "completed" then
      schedule_refresh_all()
    end
  end,
})

local function current_review_file()
  local review = reviews[api.nvim_get_current_tabpage()]
  local file = review and review.files[review.index or 0]
  if review and file and review.root and is_current_review(review) then
    return review, file
  end
end

function M.current_file_path()
  local review, file = current_review_file()
  if not review then
    return nil
  end
  return review.root .. "/" .. file.path
end

function M.start_unit()
  local root = git_result({ "rev-parse", "--show-toplevel" }, vim.fn.getcwd())
  if not root then return false end
  root = vim.fs.normalize(vim.trim(root))
  if not capture_unit_baseline(root) then return false end
  clear_first_edits(root)
  forget_state(root)
  for _, review in pairs(reviews) do
    if review.root == root then
      reset_unit_state(review)
      if is_current_review(review) then refresh(review) end
    end
  end
  return true
end

function M.toggle()
  local tabpage = api.nvim_get_current_tabpage()
  local review = reviews[tabpage]
  if review then
    if is_current_review(review) then
      refresh(review)
      api.nvim_set_current_win(review.win)
      return
    end
    close_review(review)
  end

  local win = leftmost_non_opencode_window(tabpage)
  if win then
    return create_review(tabpage, win)
  end

  vim.notify("No non-opencode window available", vim.log.levels.WARN)
end

return M

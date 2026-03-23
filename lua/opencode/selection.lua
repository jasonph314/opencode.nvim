---Visual selection capture for opencode.nvim inline edit
---@class OpenCodeSelection
local M = {}

---@class SelectionData
---@field bufnr number Buffer number
---@field start_line number 1-indexed start line
---@field start_col number 0-indexed start column
---@field end_line number 1-indexed end line
---@field end_col number 0-indexed end column
---@field text string Selected text
---@field lines string[] Selected lines (full, unmodified)
---@field mode string Visual mode: 'v', 'V', or '\22' (ctrl-v)
---@field indentation string Leading whitespace of first selected line
---@field mark_start number|nil Extmark ID for start position
---@field mark_end number|nil Extmark ID for end position
---@field ns_id number|nil Namespace for position marks

---Namespace for selection tracking marks
local ns_id = nil

local function ensure_namespace()
  if not ns_id then
    ns_id = vim.api.nvim_create_namespace("opencode_selection")
  end
end

---Capture the current visual selection
---Uses 'v' and '.' marks for live visual mode, falls back to '< '> if not in visual mode
---@return SelectionData|nil selection, string|nil error
function M.get_visual_selection()
  local bufnr = vim.api.nvim_get_current_buf()
  ensure_namespace()

  -- Try to get positions from live visual mode first (v = visual start, . = cursor)
  -- Fall back to '< '> marks (set after leaving visual mode)
  local cur_mode = vim.fn.mode()
  local start_pos, end_pos

  if cur_mode:match("[vV\22]") then
    -- Currently in visual mode — use live positions
    start_pos = vim.fn.getpos("v")  -- visual start anchor
    end_pos = vim.fn.getpos(".")    -- cursor (visual end)
  else
    -- Not in visual mode — use last visual selection marks
    start_pos = vim.fn.getpos("'<")
    end_pos = vim.fn.getpos("'>")
  end

  local start_line = start_pos[2]
  local end_line = end_pos[2]

  if start_line == 0 or end_line == 0 then
    return nil, "No visual selection"
  end

  -- Ensure start is before end
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end

  -- Get the visual mode that was used
  local mode = vim.fn.visualmode()

  -- Get full selected lines from buffer (0-indexed API)
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)

  if #lines == 0 then
    return nil, "Empty selection"
  end

  -- For line-wise mode, columns don't matter — use full lines
  local start_col, end_col
  if mode == "V" then
    start_col = 0
    end_col = #lines[#lines]
  else
    start_col = start_pos[3] - 1 -- 0-indexed
    end_col = end_pos[3] - 1     -- 0-indexed
    -- Clamp end_col to actual line length
    if end_col > #lines[#lines] then
      end_col = #lines[#lines]
    end
  end

  -- Build selected text
  local text
  if mode == "V" then
    text = table.concat(lines, "\n")
  elseif mode == "v" then
    -- Character-wise: trim to selection bounds on a copy
    local trimmed = vim.deepcopy(lines)
    if #trimmed == 1 then
      trimmed[1] = trimmed[1]:sub(start_col + 1, end_col + 1)
    else
      trimmed[1] = trimmed[1]:sub(start_col + 1)
      trimmed[#trimmed] = trimmed[#trimmed]:sub(1, end_col + 1)
    end
    text = table.concat(trimmed, "\n")
  else
    -- Block-wise
    local block = {}
    for _, line in ipairs(lines) do
      table.insert(block, line:sub(start_col + 1, end_col + 1))
    end
    text = table.concat(block, "\n")
  end

  -- Capture indentation from first selected line
  local indentation = lines[1]:match("^(%s*)") or ""

  -- Place extmarks at selection boundaries so we can find them even if buffer shifts
  local mark_start = vim.api.nvim_buf_set_extmark(bufnr, ns_id, start_line - 1, 0, {})
  local mark_end = vim.api.nvim_buf_set_extmark(bufnr, ns_id, end_line - 1, 0, {})

  return {
    bufnr = bufnr,
    start_line = start_line,
    start_col = start_col,
    end_line = end_line,
    end_col = end_col,
    text = text,
    lines = lines,
    mode = mode,
    indentation = indentation,
    mark_start = mark_start,
    mark_end = mark_end,
    ns_id = ns_id,
  }
end

---Get the current position of a selection (follows buffer edits via extmarks)
---@param sel SelectionData
---@return number start_line, number end_line 1-indexed
function M.get_current_position(sel)
  if sel.mark_start and sel.mark_end and sel.ns_id then
    local start_mark = vim.api.nvim_buf_get_extmark_by_id(sel.bufnr, sel.ns_id, sel.mark_start, {})
    local end_mark = vim.api.nvim_buf_get_extmark_by_id(sel.bufnr, sel.ns_id, sel.mark_end, {})
    if #start_mark > 0 and #end_mark > 0 then
      return start_mark[1] + 1, end_mark[1] + 1 -- convert back to 1-indexed
    end
  end
  -- Fallback to original positions
  return sel.start_line, sel.end_line
end

---Clean up extmarks for a selection
---@param sel SelectionData
function M.clear_marks(sel)
  if sel.ns_id and sel.bufnr and vim.api.nvim_buf_is_valid(sel.bufnr) then
    vim.api.nvim_buf_clear_namespace(sel.bufnr, sel.ns_id, 0, -1)
  end
end

---Apply original indentation pattern to new text
---@param original_lines string[] Original selected lines
---@param new_lines string[] New replacement lines
---@return string[] indented_lines
function M.preserve_indentation(original_lines, new_lines)
  if #original_lines == 0 or #new_lines == 0 then
    return new_lines
  end

  -- Get base indentation from first original line
  local base_indent = original_lines[1]:match("^(%s*)") or ""

  -- Get base indentation from first new line (to calculate relative indent)
  local new_base_indent = new_lines[1]:match("^(%s*)") or ""

  local result = {}
  for i, line in ipairs(new_lines) do
    if line == "" then
      table.insert(result, "")
    elseif i == 1 then
      local stripped = line:gsub("^%s*", "")
      table.insert(result, base_indent .. stripped)
    else
      local line_indent = line:match("^(%s*)") or ""
      local stripped = line:gsub("^%s*", "")

      local relative = ""
      if #line_indent > #new_base_indent then
        relative = line_indent:sub(#new_base_indent + 1)
      end

      table.insert(result, base_indent .. relative .. stripped)
    end
  end

  return result
end

return M

---Buffer manipulation for opencode.nvim inline edit
---@class OpenCodeBuffer
local M = {}

local selection_module = require("opencode.selection")

---Replace a visual selection in the buffer with new text
---Uses extmarks to track position even if user moves around
---@param sel SelectionData Original selection data
---@param new_text string Replacement text
---@return boolean success
---@return string|nil error
function M.replace_selection(sel, new_text)
  local bufnr = sel.bufnr

  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "Buffer is no longer valid"
  end

  if not vim.api.nvim_get_option_value("modifiable", { buf = bufnr }) then
    return false, "Buffer is not modifiable"
  end

  -- Get current positions from extmarks (handles buffer shifts)
  local start_line, end_line = selection_module.get_current_position(sel)

  -- Split new text into lines
  local new_lines = vim.split(new_text, "\n", { plain = true })

  -- Strip markdown code fences if present
  new_lines = M._strip_code_fences(new_lines)

  -- Get original lines at current position for indentation reference
  local original_lines = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)

  -- Preserve indentation for line-wise and char-wise
  if sel.mode == "V" or sel.mode == "v" then
    new_lines = selection_module.preserve_indentation(original_lines, new_lines)
  end

  -- Remove trailing empty lines
  while #new_lines > 0 and new_lines[#new_lines] == "" do
    table.remove(new_lines)
  end

  if #new_lines == 0 then
    return false, "Nothing to insert"
  end

  local ok, err = pcall(function()
    -- Always replace as full lines — simplest and most reliable
    vim.api.nvim_buf_set_lines(bufnr, start_line - 1, end_line, false, new_lines)
  end)

  -- Clean up tracking marks
  selection_module.clear_marks(sel)

  if not ok then
    return false, "Failed to replace: " .. tostring(err)
  end

  return true
end

---Strip markdown code fences from response lines
---@param lines string[]
---@return string[]
function M._strip_code_fences(lines)
  if #lines < 2 then
    return lines
  end

  local first = lines[1]
  local last = lines[#lines]

  if first:match("^%s*```") and last:match("^%s*```%s*$") then
    local result = {}
    for i = 2, #lines - 1 do
      table.insert(result, lines[i])
    end
    return result
  end

  return lines
end

return M

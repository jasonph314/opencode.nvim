---Inline edit orchestrator for opencode.nvim
---Provides Cursor-style visual select → prompt → AI edit → apply workflow
---@class OpenCodeInline
local M = {}

local config = require("opencode.config")
local client = require("opencode.client")
local utils = require("opencode.utils")
local selection_module = require("opencode.selection")
local buffer_module = require("opencode.buffer")
local server = require("opencode.server")

---@class InlineState
---@field active boolean Whether an inline edit is in progress
---@field selection SelectionData|nil Current selection
---@field prompt_buf number|nil Prompt buffer
---@field prompt_win number|nil Prompt window
---@field preview_buf number|nil Preview buffer
---@field preview_win number|nil Preview window
---@field pending_text string|nil Text waiting to be applied

local state = {
  active = false,
  selection = nil,
  prompt_buf = nil,
  prompt_win = nil,
  preview_buf = nil,
  preview_win = nil,
  pending_text = nil,
}

---Default prompt template
local DEFAULT_PROMPT_TEMPLATE = [[
File: {filename}
Language: {filetype}

Selected code:
```{filetype}
{text}
```

Instruction: {instruction}

Respond with ONLY the replacement code. No explanations, no markdown fences.]]

---Entry point: capture selection and show prompt
function M.edit()
  if state.active then
    utils.warn("Inline edit already in progress")
    return
  end

  -- Check server is running
  if not server.is_running() then
    utils.warn("OpenCode server is not running. Start it with :OpenCodeStart")
    return
  end

  -- Capture selection before leaving visual mode
  local sel, err = selection_module.get_visual_selection()

  -- Exit visual mode
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)

  if not sel then
    utils.warn("Failed to capture selection: " .. (err or "unknown error"))
    return
  end

  state.active = true
  state.selection = sel

  -- Show prompt window
  M._show_prompt()
end

---Show floating prompt window for user instruction
function M._show_prompt()
  local inline_config = config.get_inline()

  -- Create scratch buffer for prompt input
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("filetype", "opencode_prompt", { buf = buf })

  -- Disable completion in this buffer so auto-trigger doesn't fire
  vim.b[buf].opencode_disable = true

  -- Calculate window dimensions
  local width = inline_config.prompt_width or 60
  local height = inline_config.prompt_height or 3

  -- Open floating window relative to cursor
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " OpenCode Inline Edit ",
    title_pos = "center",
    footer = " <CR>: Submit | <Esc>: Cancel ",
    footer_pos = "center",
  })

  state.prompt_buf = buf
  state.prompt_win = win

  -- Enter insert mode
  vim.cmd("startinsert")

  -- Set up keymaps for the prompt buffer
  local keymap_opts = { buffer = buf, silent = true }

  -- Submit on Enter
  vim.keymap.set("i", "<CR>", function()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local instruction = vim.fn.trim(table.concat(lines, " "))
    -- Mark as submitted so WinClosed doesn't cleanup
    state._submitted = true
    M._close_prompt()
    if instruction ~= "" and state.selection then
      vim.notify("[OpenCode] Sending: " .. instruction, vim.log.levels.INFO)
      M._process_edit(instruction)
    else
      M._cleanup()
    end
  end, keymap_opts)

  -- Cancel on Escape
  vim.keymap.set({ "i", "n" }, "<Esc>", function()
    M._close_prompt()
    M._cleanup()
  end, keymap_opts)

  -- Track whether we submitted (so WinClosed doesn't cleanup prematurely)
  state._submitted = false

  -- Auto-cleanup if window is closed externally (not via our submit/cancel)
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      state.prompt_buf = nil
      state.prompt_win = nil
      -- Only cleanup if we didn't submit
      if not state._submitted and state.active then
        M._cleanup()
      end
    end,
  })
end

---Close the prompt window
function M._close_prompt()
  vim.cmd("stopinsert")
  if state.prompt_win and vim.api.nvim_win_is_valid(state.prompt_win) then
    vim.api.nvim_win_close(state.prompt_win, true)
  end
  state.prompt_win = nil
  state.prompt_buf = nil
end

---Make an independent HTTP request that won't be cancelled by completion requests
---@param method string HTTP method
---@param path string API path
---@param body? table Request body
---@param callback function Callback(success, result)
---@param timeout? number Timeout in seconds
function M._request(method, path, body, callback, timeout)
  timeout = timeout or 60
  local url = server.get_url()
  if not url then
    callback(false, "Server not running")
    return
  end

  local full_url = url .. path
  local cmd = { "curl", "-s", "-X", method, "--max-time", tostring(timeout) }

  table.insert(cmd, "-H")
  table.insert(cmd, "Content-Type: application/json")
  table.insert(cmd, "-H")
  table.insert(cmd, "Accept: application/json")

  if body then
    table.insert(cmd, "-d")
    table.insert(cmd, utils.encode_json(body))
  end

  table.insert(cmd, full_url)

  local stdout_data = {}
  local stderr_data = {}

  vim.fn.jobstart(cmd, {
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      if data then
        for _, line in ipairs(data) do
          if line ~= "" then
            table.insert(stdout_data, line)
          end
        end
      end
    end,
    on_stderr = function(_, data)
      if data then
        for _, line in ipairs(data) do
          if line ~= "" then
            table.insert(stderr_data, line)
          end
        end
      end
    end,
    on_exit = function(_, code)
      vim.schedule(function()
        if code ~= 0 then
          local err_msg = #stderr_data > 0 and table.concat(stderr_data, "\n")
            or ("Request failed with code " .. code)
          callback(false, err_msg)
          return
        end

        if #stdout_data == 0 then
          callback(false, "Empty response from server")
          return
        end

        local response = table.concat(stdout_data, "\n")
        local decoded = utils.decode_json(response)

        if decoded then
          callback(true, decoded)
        else
          callback(false, "Failed to parse response: " .. response:sub(1, 200))
        end
      end)
    end,
  })
end

---Process the edit: build prompt, send to API, handle response
---@param instruction string User's edit instruction
function M._process_edit(instruction)
  local sel = state.selection
  if not sel then
    M._cleanup()
    return
  end

  -- Show loading indicator on the selection
  local ui = require("opencode.ui")
  ui.show_loading(sel.bufnr, sel.start_line - 1)

  -- Build the prompt
  local prompt = M._build_prompt(sel, instruction)

  -- Dump filled prompt for inspection
  local f = io.open("/tmp/opencode_prompt.txt", "w")
  if f then
    f:write(prompt)
    f:close()
  end

  -- Build the message body
  local model_config = config.get_model()
  local body = {
    parts = {
      { type = "text", text = prompt },
    },
  }

  if model_config and model_config.provider and model_config.model_id then
    body.model = {
      providerID = model_config.provider,
      modelID = model_config.model_id,
    }
  end

  -- Create a fresh session for inline edits so we don't share with completions
  M._request("POST", "/session", {}, function(session_success, session_result)
    if not session_success then
      ui.hide_loading()
      utils.error("Failed to create session: " .. tostring(session_result))
      M._cleanup()
      return
    end

    local session_id = session_result.id or session_result.sessionID or session_result.session_id
    if not session_id then
      ui.hide_loading()
      utils.error("No session ID in response")
      M._cleanup()
      return
    end

    -- Send the edit request on our own independent channel
    M._request("POST", "/session/" .. session_id .. "/message", body, function(msg_success, result)
      ui.hide_loading()

      -- Clean up the session
      M._request("DELETE", "/session/" .. session_id, nil, function() end)

      if not msg_success then
        utils.error("Inline edit failed: " .. tostring(result))
        M._cleanup()
        return
      end

      local new_text = M._extract_response_text(result)
      if not new_text or new_text == "" then
        utils.warn("Empty response from model")
        M._cleanup()
        return
      end

      local inline_config = config.get_inline()
      if inline_config.preview then
        state.pending_text = new_text
        M._show_preview(sel, new_text)
      else
        M._apply_edit(new_text)
      end
    end)
  end)
end

---Build the prompt from template
---@param sel SelectionData
---@param instruction string
---@return string
function M._build_prompt(sel, instruction)
  local inline_config = config.get_inline()
  local template = inline_config.prompt_template or DEFAULT_PROMPT_TEMPLATE

  local filename = vim.api.nvim_buf_get_name(sel.bufnr)
  local filetype = vim.api.nvim_get_option_value("filetype", { buf = sel.bufnr })

  local prompt = template
  prompt = prompt:gsub("{filename}", filename)
  prompt = prompt:gsub("{filetype}", filetype)
  prompt = prompt:gsub("{text}", sel.text)
  prompt = prompt:gsub("{instruction}", instruction)

  return prompt
end

---Extract text from API response
---@param response table
---@return string|nil
function M._extract_response_text(response)
  if not response or not response.parts then
    return nil
  end

  local texts = {}
  for _, part in ipairs(response.parts) do
    if part.type == "text" and part.text then
      table.insert(texts, part.text)
    end
  end

  local text = table.concat(texts, "\n")

  -- Strip markdown code fences if the whole response is wrapped
  text = text:gsub("^%s*```[%w]*\n?", "")
  text = text:gsub("\n?```%s*$", "")

  return vim.fn.trim(text)
end

---Show diff preview in a floating window
---@param sel SelectionData
---@param new_text string
function M._show_preview(sel, new_text)
  local original = sel.text
  local original_lines = vim.split(original, "\n", { plain = true })
  local new_lines = vim.split(new_text, "\n", { plain = true })

  -- Build diff display
  local display_lines = {
    "--- Original",
    "+++ Modified",
    string.rep("─", 50),
  }

  for _, line in ipairs(original_lines) do
    table.insert(display_lines, "- " .. line)
  end

  table.insert(display_lines, string.rep("─", 50))

  for _, line in ipairs(new_lines) do
    table.insert(display_lines, "+ " .. line)
  end

  -- Create preview buffer
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, display_lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("filetype", "diff", { buf = buf })

  -- Calculate window size
  local max_width = math.floor(vim.o.columns * 0.8)
  local max_height = math.floor((vim.o.lines - vim.o.cmdheight) * 0.6)
  local width = math.min(max_width, 80)
  local height = math.min(max_height, #display_lines + 2)

  -- Center the window
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " Preview Changes ",
    title_pos = "center",
    footer = " <CR>: Accept | <Esc>: Reject ",
    footer_pos = "center",
  })

  state.preview_buf = buf
  state.preview_win = win

  -- Keymaps
  local keymap_opts = { buffer = buf, silent = true }

  vim.keymap.set("n", "<CR>", function()
    M._close_preview()
    M._apply_edit(new_text)
  end, keymap_opts)

  vim.keymap.set("n", "<Esc>", function()
    M._close_preview()
    M._cleanup()
  end, keymap_opts)

  -- Scroll keymaps
  vim.keymap.set("n", "<C-u>", "<C-u>", keymap_opts)
  vim.keymap.set("n", "<C-d>", "<C-d>", keymap_opts)
end

---Close preview window
function M._close_preview()
  if state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
    vim.api.nvim_win_close(state.preview_win, true)
  end
  state.preview_win = nil
  state.preview_buf = nil
  state.pending_text = nil
end

---Apply the edit to the buffer
---@param new_text string
function M._apply_edit(new_text)
  local sel = state.selection
  if not sel then
    M._cleanup()
    return
  end

  local success, err = buffer_module.replace_selection(sel, new_text)
  if not success then
    utils.error("Failed to apply edit: " .. (err or "unknown error"))
  end

  M._cleanup()
end

---Cancel the current inline edit
function M.cancel()
  M._close_prompt()
  M._close_preview()
  M._cleanup()
end

---Reset state
function M._cleanup()
  if state.selection then
    selection_module.clear_marks(state.selection)
  end
  state.active = false
  state.selection = nil
  state.pending_text = nil
  state._submitted = false
end

---Check if inline edit is currently active
---@return boolean
function M.is_active()
  return state.active
end

return M

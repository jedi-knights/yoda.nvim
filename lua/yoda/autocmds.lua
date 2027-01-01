-- lua/yoda/autocmds.lua
-- Non-plugin autocommands: line-number toggling, filetype detection, git
-- refresh, session hooks, resize debouncing.
--
-- Applying is an explicit call, not a require() side effect, so a starter can
-- opt out via opts.defaults.autocmds without forking the plugin.

local M = {}

--- Register yoda's autocommands. Safe to call more than once: every augroup
--- below is created with `{ clear = true }`, so a repeat call replaces its
--- own handlers rather than stacking duplicates.
function M.apply()
  local autocmd = vim.api.nvim_create_autocmd
  local augroup = vim.api.nvim_create_augroup

  -- Module-scope cache for hot-path callbacks. yoda.filetype.settings is a
  -- first-party module guaranteed to exist; conform is checked via package.loaded
  -- so no require() runs in the BufWritePre callback.
  local ok_fts, filetype_settings = pcall(require, "yoda.filetype.settings")
  if not ok_fts then
    vim.notify(
      "[yoda] Failed to load yoda.filetype.settings: "
        .. tostring(filetype_settings),
      vim.log.levels.WARN
    )
  end

  -- ============================================================================
  -- Editor Behavior
  -- ============================================================================

  -- Relative line numbers: show absolute numbers when a window loses focus or
  -- the cursor enters the command line — relative numbers are only meaningful
  -- when navigating in the current buffer.
  local line_numbers_group = augroup("YodaToggleLineNumbers", { clear = true })
  autocmd({ "BufEnter", "FocusGained", "CmdlineLeave", "WinEnter" }, {
    group = line_numbers_group,
    desc = "Enable relative line numbers",
    callback = function()
      if
        vim.wo.nu
        and not vim.wo.relativenumber
        and not vim.startswith(vim.api.nvim_get_mode().mode, "i")
      then
        vim.wo.relativenumber = true
      end
    end,
  })
  autocmd({ "BufLeave", "FocusLost", "CmdlineEnter", "WinLeave" }, {
    group = line_numbers_group,
    desc = "Disable relative line numbers",
    callback = function(args)
      if vim.wo.nu and vim.wo.relativenumber then
        vim.wo.relativenumber = false
      end
      if args.event == "CmdlineEnter" then
        if not vim.tbl_contains({ "@", "-" }, vim.v.event.cmdtype) then
          vim.cmd.redraw()
        end
      end
    end,
  })

  -- Auto-reload files changed outside Neovim. The getcmdwintype guard prevents
  -- checktime from firing inside the command-line window where it is a no-op
  -- and can produce spurious errors.
  -- CursorHoldI intentionally excluded: with updatetime=250 it fired every 250ms
  -- in insert mode, running checktime (file stat I/O) continuously while typing.
  -- FocusGained is intentionally excluded here: git_refresh.lua owns that event
  -- and already calls checktime before refreshing git signs, avoiding double I/O.
  autocmd({ "BufEnter", "CursorHold" }, {
    group = augroup("YodaChecktime", { clear = true }),
    desc = "Reload files changed outside Neovim",
    callback = function()
      if vim.fn.getcmdwintype() == "" then
        vim.cmd.checktime()
      end
    end,
  })

  -- Briefly highlight yanked text. Skipped for large buffers (>1000 lines)
  -- where the highlight scan would be perceptible.
  autocmd("TextYankPost", {
    group = augroup("YodaHighlightYank", { clear = true }),
    desc = "Highlight yanked text briefly",
    callback = function()
      if vim.api.nvim_buf_line_count(0) < 1000 then
        -- vim.hl.on_yank() is deprecated in Neovim 0.13 in favour of
        -- vim.hl.hl_op(), which takes the same opts table. hl_op does not
        -- exist on 0.11/0.12, both inside the supported range, so dispatch on
        -- what the running build provides rather than on a version check.
        if vim.hl.hl_op then
          vim.hl.hl_op({ timeout = 50 })
        else
          vim.hl.on_yank({ timeout = 50 })
        end
      end
    end,
  })

  -- Remove trailing whitespace on save, but only for buffers without a conform
  -- formatter — those formatters already handle whitespace and run after this
  -- autocmd would fire, making the regex redundant.
  autocmd("BufWritePre", {
    group = augroup("YodaTrimWhitespace", { clear = true }),
    pattern = "*",
    desc = "Remove trailing whitespace before saving (skipped when conform formatter present)",
    callback = function()
      if not vim.bo.modifiable then
        return
      end
      -- Direct package.loaded lookup avoids a pcall+require round-trip on every
      -- save; conform sets package.loaded.conform when its plugin loads.
      local conform = package.loaded.conform
      if conform and #conform.list_formatters(0) > 0 then
        return
      end
      -- Fast path: skip the full-buffer copy when nothing needs trimming.
      -- search() with 'cnw' does not move the cursor and returns 0 if no match.
      -- @/ is saved and restored to guarantee the user's last-search pattern
      -- (used by n/N) is not disturbed by this autocmd.
      local saved_search = vim.fn.getreg("/")
      local has_trailing = vim.fn.search([[\s\+$]], "cnw") ~= 0
      vim.fn.setreg("/", saved_search)
      if not has_trailing then
        return
      end
      local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
      local modified = false
      for i, line in ipairs(lines) do
        local trimmed = line:gsub("%s+$", "")
        if trimmed ~= line then
          lines[i] = trimmed
          modified = true
        end
      end
      if modified then
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      end
    end,
  })

  -- Re-apply the ColorColumn highlight after every colorscheme change so it
  -- survives theme switches. Scheduling defers until after other highlights
  -- settle. The ColorScheme event also fires at startup when lazy.nvim applies
  -- the initial theme, so no separate immediate call is needed.
  autocmd("ColorScheme", {
    group = augroup("ColorColumnPersistent", { clear = true }),
    pattern = "*",
    desc = "Keep ColorColumn highlight visible after theme changes",
    callback = function()
      vim.schedule(function()
        vim.api.nvim_set_hl(0, "ColorColumn", { bg = "#2a2a37" })
      end)
    end,
  })

  -- Close ephemeral buffer types with just `q` instead of `:quit`.
  autocmd("FileType", {
    group = augroup("YodaCloseWithQ", { clear = true }),
    desc = "Close ephemeral buffers with <q>",
    pattern = { "help", "man", "qf", "scratch", "git" },
    callback = function(args)
      -- For help buffers only bind q when the buffer is not modifiable
      -- (i.e. it is a rendered help page, not an editable scratch buffer)
      if args.match ~= "help" or not vim.bo[args.buf].modifiable then
        vim.keymap.set(
          "n",
          "q",
          "<cmd>quit<cr>",
          { buffer = args.buf, desc = "Close window" }
        )
      end
    end,
  })

  -- ============================================================================
  -- Module Delegations
  -- ============================================================================

  -- Modules that register their own autocmds via a setup call. Kept here so
  -- all autocmd registration is visible in one place.
  -- Loaded individually so one failure doesn't cascade to the rest.
  local ok_fd, filetype_detection = pcall(require, "yoda.filetype.detection")
  if not ok_fd then
    vim.notify(
      "[yoda] Failed to load yoda.filetype.detection: "
        .. tostring(filetype_detection),
      vim.log.levels.WARN
    )
  end

  local ok_gr, git_refresh = pcall(require, "yoda.git_refresh")
  if not ok_gr then
    vim.notify(
      "[yoda] Failed to load yoda.git_refresh: " .. tostring(git_refresh),
      vim.log.levels.WARN
    )
  end

  -- Register VimLeavePre cleanup for all tracked timers.
  -- Lives here because setup_cleanup() is just registering an autocmd.
  local ok_timer, timer_manager = pcall(require, "yoda.timer_manager")
  if ok_timer then
    if timer_manager.setup_cleanup then
      timer_manager.setup_cleanup()
    end
  else
    vim.notify(
      "[yoda] Failed to load yoda.timer_manager: " .. tostring(timer_manager),
      vim.log.levels.WARN
    )
  end

  -- Register VimLeavePre ShaDa write to prevent "file already exists" warnings.
  local ok_session, session = pcall(require, "yoda.session")
  if ok_session then
    session.setup()
  else
    vim.notify(
      "[yoda] Failed to load yoda.session: " .. tostring(session),
      vim.log.levels.WARN
    )
  end

  if ok_fd then
    filetype_detection.setup_all(autocmd, augroup)
  end
  if ok_gr then
    git_refresh.setup_autocmds(autocmd, augroup)
  end

  -- ============================================================================
  -- Buffer
  -- ============================================================================

  autocmd("BufReadPost", {
    group = augroup("YodaRestoreCursor", { clear = true }),
    desc = "Restore cursor to last position",
    callback = function()
      if vim.bo.buftype ~= "" then
        return
      end

      local mark = vim.api.nvim_buf_get_mark(0, '"')
      local line_count = vim.api.nvim_buf_line_count(0)

      if mark[1] > 0 and mark[1] <= line_count then
        pcall(vim.api.nvim_win_set_cursor, 0, mark)
      end
    end,
  })

  -- ============================================================================
  -- Window
  -- ============================================================================

  local RESIZE_DEBOUNCE_DELAY = 300

  autocmd("VimResized", {
    group = augroup("YodaResizeSplits", { clear = true }),
    desc = "Resize splits equally when Vim is resized",
    callback = function()
      if not ok_timer then
        return
      end
      local timer_id = "vim_resized"
      if timer_manager.is_vim_timer_active(timer_id) then
        timer_manager.stop_vim_timer(timer_id)
      end

      timer_manager.create_vim_timer(function()
        pcall(vim.cmd, "wincmd =")
      end, RESIZE_DEBOUNCE_DELAY, timer_id)
    end,
  })

  -- ============================================================================
  -- Filetype
  -- ============================================================================

  autocmd("FileType", {
    group = augroup("YodaFileTypes", { clear = true }),
    desc = "Apply filetype-specific settings",
    callback = function()
      if ok_fts then
        filetype_settings.apply(vim.bo.filetype)
      end
    end,
  })
end

return M

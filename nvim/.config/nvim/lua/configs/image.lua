-- Native Neovim 0.13 PNG viewer using built-in vim.ui.img (Kitty graphics protocol).
-- Hooks *.png buffers directly (CLI/:edit), provides a centered floating popup for NvimTree,
-- and provides a Telescope PNG previewer.
local M = {}

if not (vim.ui and vim.ui.img) then
  return M
end

local group = vim.api.nvim_create_augroup("UserNativeImageViewer", { clear = true })

---@type table<integer, { path: string, bytes: string, img_w: integer, img_h: integer, header: string }>
local buffers = {}
---@type table<integer, { id: integer, buf: integer, opts: vim.ui.img.Opts }>
local placements = {}
---@type table<integer, { number: boolean, relativenumber: boolean, signcolumn: string, cursorline: boolean }>
local saved_wo = {}
---@type { id: integer, win: integer }?
local preview_placement = nil
---@type { id: integer?, win: integer, buf: integer }?
local popup_state = nil

---@type boolean?
local is_supported = nil
local sync_scheduled = false

-- Query exact terminal cell pixel dimensions via TIOCGWINSZ (instant, zero escape sequences)
local get_cell_size = (function()
  local ok_ffi, ffi = pcall(require, "ffi")
  local tiocgwinsz = (vim.fn.has("mac") == 1) and 0x40087468 or 0x5413
  local cdef_ok = false
  if ok_ffi and vim.fn.has("win32") == 0 then
    cdef_ok = pcall(ffi.cdef, [[
      struct nvim_img_winsize {
        unsigned short ws_row;
        unsigned short ws_col;
        unsigned short ws_xpixel;
        unsigned short ws_ypixel;
      };
      int ioctl(int fd, unsigned long request, ...);
    ]])
  end

  local function query_fd(fd)
    local ws = ffi.new("struct nvim_img_winsize")
    if ffi.C.ioctl(fd, tiocgwinsz, ws) == 0 and ws.ws_col > 0 and ws.ws_row > 0 and ws.ws_xpixel > 0 and ws.ws_ypixel > 0 then
      return ws.ws_xpixel / ws.ws_col, ws.ws_ypixel / ws.ws_row
    end
    return nil, nil
  end

  return function()
    if ok_ffi and cdef_ok then
      local tty_fd = vim.uv.fs_open("/dev/tty", "r", 0)
      if tty_fd then
        local cw, ch = query_fd(tty_fd)
        vim.uv.fs_close(tty_fd)
        if cw and ch then
          return cw, ch
        end
      end
      for _, fd in ipairs({ 1, 0, 2 }) do
        local cw, ch = query_fd(fd)
        if cw and ch then
          return cw, ch
        end
      end
    end
    return 9, 18
  end
end)()

--- Compute exact Kitty placement size (single constrained axis so Kitty preserves pixel aspect ratio)
--- plus the exact cell bounding box (used_cols, used_rows) Kitty will paint.
---@param img_w integer
---@param img_h integer
---@param max_cols integer
---@param max_rows integer
---@return { width?: integer, height?: integer, used_cols: integer, used_rows: integer }
local function fit_image(img_w, img_h, max_cols, max_rows)
  max_cols = math.max(1, max_cols)
  max_rows = math.max(1, max_rows)

  local cell_w, cell_h = get_cell_size()
  local exact_cols = img_w / cell_w
  local exact_rows = img_h / cell_h

  local sw = max_cols / exact_cols
  local sh = max_rows / exact_rows
  local scale = math.min(1, sw, sh)

  if sw <= sh then
    local cols = math.max(1, math.floor(exact_cols * scale))
    local rows = math.max(1, math.ceil((cols * cell_w) * (img_h / img_w) / cell_h))
    if rows > max_rows then
      rows = max_rows
      cols = math.max(1, math.ceil((rows * cell_h) * (img_w / img_h) / cell_w))
      return { height = rows, used_cols = math.min(max_cols, cols), used_rows = rows }
    end
    return { width = cols, used_cols = cols, used_rows = rows }
  else
    local rows = math.max(1, math.floor(exact_rows * scale))
    local cols = math.max(1, math.ceil((rows * cell_h) * (img_w / img_h) / cell_w))
    if cols > max_cols then
      cols = max_cols
      rows = math.max(1, math.ceil((cols * cell_w) * (img_h / img_w) / cell_h))
      return { width = cols, used_cols = cols, used_rows = math.min(max_rows, rows) }
    end
    return { height = rows, used_cols = cols, used_rows = rows }
  end
end

local function format_size(bytes_len)
  if bytes_len >= 1024 * 1024 then
    return string.format("%.1f MB", bytes_len / (1024 * 1024))
  elseif bytes_len >= 1024 then
    return string.format("%.1f KB", bytes_len / 1024)
  end
  return string.format("%d B", bytes_len)
end

local function parse_png_dims(bytes)
  if #bytes < 24 or bytes:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil, nil
  end
  local b1, b2, b3, b4, b5, b6, b7, b8 = bytes:byte(17, 24)
  local w = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
  local h = ((b5 * 256 + b6) * 256 + b7) * 256 + b8
  return w, h
end

local function check_supported()
  if is_supported ~= nil then
    return is_supported
  end
  if #vim.api.nvim_list_uis() == 0 then
    return false
  end
  -- Direct Kitty/Ghostty sessions (outside tmux/screen) natively support Kitty graphics
  if (vim.env.KITTY_WINDOW_ID or vim.env.GHOSTTY_RESOURCES_DIR) and not vim.env.TMUX then
    is_supported = true
    return true
  end
  local ok, supported = pcall(vim.ui.img._supported, { timeout = 500 })
  is_supported = ok and supported == true
  return is_supported
end

local function restore_win_opts(win)
  local prev = saved_wo[win]
  if not prev then
    return
  end
  saved_wo[win] = nil
  if vim.api.nvim_win_is_valid(win) then
    vim.wo[win].number = prev.number
    vim.wo[win].relativenumber = prev.relativenumber
    vim.wo[win].signcolumn = prev.signcolumn
    vim.wo[win].cursorline = prev.cursorline
  end
end

local function apply_win_opts(win)
  if not saved_wo[win] then
    saved_wo[win] = {
      number = vim.wo[win].number,
      relativenumber = vim.wo[win].relativenumber,
      signcolumn = vim.wo[win].signcolumn,
      cursorline = vim.wo[win].cursorline,
    }
  end
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].cursorline = false
end

local function delete_placement(win)
  local p = placements[win]
  if p then
    pcall(vim.ui.img.del, p.id)
    placements[win] = nil
  end
end

function M.clear_preview()
  if preview_placement then
    pcall(vim.ui.img.del, preview_placement.id)
    preview_placement = nil
  end
end

function M.close_popup()
  if not popup_state then
    return
  end
  local st = popup_state
  popup_state = nil
  if st.id then
    pcall(vim.ui.img.del, st.id)
  end
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    pcall(vim.api.nvim_win_close, st.win, true)
  end
end

local function hide_all()
  for win in pairs(placements) do
    delete_placement(win)
  end
  M.clear_preview()
  if popup_state and popup_state.id then
    pcall(vim.ui.img.del, popup_state.id)
    popup_state.id = nil
  end
end

-- Check whether any visible floating window geometrically overlaps target_win.
-- Properly ignores hidden floats (cfg.hide) and Neovim 0.13 ui2's bottom cmdline float.
local function is_occluded_by_float(target_win)
  local tpos = vim.api.nvim_win_get_position(target_win)
  local tw = vim.api.nvim_win_get_width(target_win)
  local th = vim.api.nvim_win_get_height(target_win)
  local tr1, tc1 = tpos[1], tpos[2]
  local tr2, tc2 = tr1 + th - 1, tc1 + tw - 1

  for _, fwin in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if fwin ~= target_win and vim.api.nvim_win_is_valid(fwin) then
      local cfg = vim.api.nvim_win_get_config(fwin)
      if cfg.relative and cfg.relative ~= "" and not cfg.hide then
        local fh = vim.api.nvim_win_get_height(fwin)
        if cfg.relative == "laststatus" then
          -- ui2 cmd/msg/dialog sit on the bottom cmdline/statusline; only a tall pager overlaps the editor
          if fh > 3 then
            return true
          end
        else
          local fpos = vim.api.nvim_win_get_position(fwin)
          local fw = vim.api.nvim_win_get_width(fwin)
          local fr1, fc1 = fpos[1], fpos[2]
          local fr2, fc2 = fr1 + fh - 1, fc1 + fw - 1
          if fr1 <= tr2 and fr2 >= tr1 and fc1 <= tc2 and fc2 >= tc1 then
            return true
          end
        end
      end
    end
  end
  return false
end

local function compute_opts(win, img_w, img_h, zindex)
  local winpos = vim.api.nvim_win_get_position(win)
  local info = vim.fn.getwininfo(win)[1]
  if not info then
    return nil
  end

  local cfg = vim.api.nvim_win_get_config(win)
  local border_off = (cfg.relative and cfg.relative ~= "" and cfg.border and cfg.border ~= "none") and 1 or 0
  local wb = (vim.wo[win].winbar ~= "") and 1 or 0
  local top_pad = 2 -- row 1 = header info, row 2 = spacer
  local avail_w = math.max(1, info.width - info.textoff - 4)
  local avail_h = math.max(1, info.height - wb - top_pad - 1)

  local fit = fit_image(img_w, img_h, avail_w, avail_h)
  return {
    row = winpos[1] + 1 + border_off + wb + top_pad,
    col = winpos[2] + 1 + border_off + info.textoff + 2,
    width = fit.width,
    height = fit.height,
    zindex = zindex or 1,
  }
end

local function same_opts(a, b)
  return a
    and b
    and a.row == b.row
    and a.col == b.col
    and a.width == b.width
    and a.height == b.height
    and a.zindex == b.zindex
end

local function sync_all()
  sync_scheduled = false

  if #vim.api.nvim_list_uis() == 0 then
    return
  end

  if preview_placement and not vim.api.nvim_win_is_valid(preview_placement.win) then
    M.clear_preview()
  end
  if popup_state and not vim.api.nvim_win_is_valid(popup_state.win) then
    M.close_popup()
  end

  -- Clean up placements / restored options for closed windows or windows showing non-image buffers
  for win, p in pairs(placements) do
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= p.buf then
      delete_placement(win)
    end
  end
  for win in pairs(saved_wo) do
    if not vim.api.nvim_win_is_valid(win) or not buffers[vim.api.nvim_win_get_buf(win)] then
      restore_win_opts(win)
    end
  end

  -- Render or reposition active image windows in the current tabpage
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      local data = buffers[buf]
      if data then
        apply_win_opts(win)

        if is_occluded_by_float(win) then
          delete_placement(win)
        elseif not check_supported() then
          vim.bo[buf].modifiable = true
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
            data.header,
            "  (Terminal does not support Kitty graphics — press o or gx to open externally)",
          })
          vim.bo[buf].modifiable = false
        else
          local opts = compute_opts(win, data.img_w, data.img_h, 1)
          if opts then
            local existing = placements[win]
            local same_axis = existing and ((existing.opts.width == nil) == (opts.width == nil))
            if existing and existing.buf == buf and same_axis then
              if not same_opts(existing.opts, opts) then
                local ok = pcall(vim.ui.img.set, existing.id, opts)
                if ok then
                  existing.opts = opts
                else
                  delete_placement(win)
                end
              end
            else
              delete_placement(win)
              local ok, id = pcall(vim.ui.img.set, data.bytes, opts)
              if ok and id then
                placements[win] = { id = id, buf = buf, opts = opts }
              end
            end
          end
        end
      end
    end
  end
end

local function schedule_sync()
  if sync_scheduled then
    return
  end
  sync_scheduled = true
  vim.schedule(sync_all)
end

--- Render a PNG preview inside a floating window (used by Telescope previewer).
---@param path string
---@param bufnr integer
---@param winid integer
---@return boolean handled
function M.preview(path, bufnr, winid)
  M.clear_preview()

  if not path:lower():match("%.png$") then
    return false
  end

  local ok, bytes = pcall(vim.fn.readblob, path)
  if not ok or type(bytes) ~= "string" or #bytes == 0 then
    return false
  end

  local img_w, img_h = parse_png_dims(bytes)
  if not img_w or not img_h then
    return false
  end

  local name = vim.fn.fnamemodify(path, ":t")
  local header = string.format("  %s  •  %dx%d  •  %s", name, img_w, img_h, format_size(#bytes))

  vim.schedule(function()
    if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(winid) then
      return
    end
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { header })
    vim.bo[bufnr].modifiable = false

    if not check_supported() then
      return
    end

    local opts = compute_opts(winid, img_w, img_h, 100)
    if opts then
      M.clear_preview()
      local set_ok, id = pcall(vim.ui.img.set, bytes, opts)
      if set_ok and id then
        preview_placement = { id = id, win = winid }
      end
    end
  end)

  return true
end

--- Open a PNG in a centered floating popup (no tab / unlisted buffer).
---@param path string
function M.open_popup(path)
  M.close_popup()

  local full = vim.fn.fnamemodify(path, ":p")

  -- On terminals without Kitty graphics (e.g. Windows Terminal), fall back cleanly to the OS image viewer
  if #vim.api.nvim_list_uis() > 0 and not check_supported() then
    vim.ui.open(full)
    return
  end

  local ok, bytes = pcall(vim.fn.readblob, full)
  if not ok or type(bytes) ~= "string" or #bytes == 0 then
    vim.notify("Failed to read PNG: " .. full, vim.log.levels.ERROR)
    return
  end

  local img_w, img_h = parse_png_dims(bytes)
  if not img_w or not img_h then
    vim.notify("Not a valid PNG file: " .. full, vim.log.levels.WARN)
    return
  end

  local max_w = math.max(20, math.floor(vim.o.columns * 0.85))
  local max_h = math.max(8, math.floor(vim.o.lines * 0.85))
  local fit = fit_image(img_w, img_h, max_w, max_h)

  local win_w = fit.used_cols
  local win_h = fit.used_rows
  local win_row = math.max(0, math.floor((vim.o.lines - win_h) / 2))
  local win_col = math.max(0, math.floor((vim.o.columns - win_w) / 2))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "image"

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = win_w,
    height = win_h,
    row = win_row,
    col = win_col,
    style = "minimal",
    border = "none",
    zindex = 80,
  })
  vim.wo[win].winhl = "Normal:Normal,NormalFloat:Normal"
  vim.wo[win].cursorline = false

  popup_state = { id = nil, win = win, buf = buf }

  vim.keymap.set("n", "q", M.close_popup, { buf = buf, desc = "Close image popup", nowait = true })
  vim.keymap.set("n", "<Esc>", M.close_popup, { buf = buf, desc = "Close image popup", nowait = true })
  local open_ext = function()
    vim.ui.open(full)
  end
  vim.keymap.set("n", "o", open_ext, { buf = buf, desc = "Open image externally", nowait = true })
  vim.keymap.set("n", "gx", open_ext, { buf = buf, desc = "Open image externally", nowait = true })

  vim.schedule(function()
    if not popup_state or popup_state.win ~= win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    if not check_supported() then
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "Terminal does not support Kitty graphics (press o / gx to open externally).",
      })
      vim.bo[buf].modifiable = false
      return
    end

    local winpos = vim.api.nvim_win_get_position(win)
    local opts = {
      row = winpos[1] + 1,
      col = winpos[2] + 1,
      width = fit.width,
      height = fit.height,
      zindex = 100,
    }

    local set_ok, id = pcall(vim.ui.img.set, bytes, opts)
    if set_ok and id and popup_state and popup_state.win == win then
      popup_state.id = id
    end
  end)
end

local function load_png_buffer(buf, path)
  local ok, bytes = pcall(vim.fn.readblob, path)
  if not ok or type(bytes) ~= "string" or #bytes == 0 then
    vim.notify("Failed to read PNG: " .. path, vim.log.levels.ERROR)
    return
  end

  local img_w, img_h = parse_png_dims(bytes)
  if not img_w or not img_h then
    vim.notify("Not a valid PNG file: " .. path, vim.log.levels.WARN)
    return
  end

  local name = vim.fn.fnamemodify(path, ":t")
  local header = string.format(
    "  %s  •  %dx%d  •  %s  (q: close, o: open externally)",
    name,
    img_w,
    img_h,
    format_size(#bytes)
  )

  buffers[buf] = {
    path = path,
    bytes = bytes,
    img_w = img_w,
    img_h = img_h,
    header = header,
  }

  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = true
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].filetype = "image"

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { header })
  vim.bo[buf].modifiable = false

  vim.keymap.set("n", "q", "<cmd>bdelete<CR>", { buf = buf, desc = "Close image buffer", nowait = true })
  local open_ext = function()
    vim.ui.open(path)
  end
  vim.keymap.set("n", "o", open_ext, { buf = buf, desc = "Open image externally", nowait = true })
  vim.keymap.set("n", "gx", open_ext, { buf = buf, desc = "Open image externally", nowait = true })

  -- Force fresh placement if reloading an existing buffer
  for win, p in pairs(placements) do
    if p.buf == buf then
      delete_placement(win)
    end
  end

  schedule_sync()
end

vim.api.nvim_create_autocmd("BufReadCmd", {
  group = group,
  pattern = { "*.png", "*.PNG" },
  callback = function(args)
    load_png_buffer(args.buf, vim.fn.fnamemodify(args.match, ":p"))
  end,
})

vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter", "WinResized", "VimResized", "WinClosed", "TabEnter", "UIEnter" }, {
  group = group,
  callback = schedule_sync,
})

vim.api.nvim_create_autocmd("TabLeave", {
  group = group,
  callback = hide_all,
})

vim.api.nvim_create_autocmd("BufWinLeave", {
  group = group,
  callback = function(args)
    if buffers[args.buf] then
      schedule_sync()
    end
  end,
})

vim.api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(args)
    if buffers[args.buf] then
      for win, p in pairs(placements) do
        if p.buf == args.buf then
          delete_placement(win)
        end
      end
      buffers[args.buf] = nil
    end
  end,
})

return M

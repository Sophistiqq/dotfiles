-- [ Telescope ] --
vim.pack.add({
  { src = "https://github.com/nvim-lua/plenary.nvim" },
  { src = "https://github.com/nvim-telescope/telescope.nvim" },
})

local telescope = require("telescope")
local previewers = require("telescope.previewers")

telescope.setup({
  defaults = {
    buffer_previewer_maker = function(filepath, bufnr, opts)
      local ok, img = pcall(require, "configs.image")
      if ok and img.preview and opts and opts.winid and img.preview(filepath, bufnr, opts.winid) then
        return
      end
      if ok and img.clear_preview then
        img.clear_preview()
      end
      previewers.buffer_previewer_maker(filepath, bufnr, opts)
    end,
  },
  pickers = {
    colorscheme = {
      enable_preview = true,
    },
  },
})

-- Load fzf-native if compiled on this machine (Linux make / Windows cmake)
pcall(telescope.load_extension, "fzf")

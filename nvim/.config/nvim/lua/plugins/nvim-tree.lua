vim.pack.add({
  { src = "https://github.com/nvim-tree/nvim-tree.lua" },
  { src = "https://github.com/nvim-tree/nvim-web-devicons" },
})

require("nvim-tree").setup({
  on_attach = function(bufnr)
    local api = require("nvim-tree.api")
    api.config.mappings.default_on_attach(bufnr)

    vim.keymap.set("n", "<CR>", function()
      local node = api.tree.get_node_under_cursor()
      if node and node.type == "file" and node.absolute_path and node.absolute_path:lower():match("%.png$") then
        local ok, img = pcall(require, "configs.image")
        if ok and img.open_popup then
          img.open_popup(node.absolute_path)
          return
        end
      end
      api.node.open.edit()
    end, { buffer = bufnr, noremap = true, silent = true, nowait = true, desc = "nvim-tree: Open (PNG in popup)" })
  end,
  sort = {
    sorter = "case_sensitive",
  },
  view = {
    width = 40,
  },
  renderer = {
    group_empty = true,
    root_folder_label = false,
  },
})

-- Pull community lsp/*.lua definitions via vim.pack (no manual lsp/ folder copying needed)
vim.pack.add({
  { src = "https://github.com/neovim/nvim-lspconfig" },
})

local servers = {
  "lua_ls",
  "ts_ls",
  "svelte",
  "html",
  "cssls",
  "emmet_language_server",
  "rust_analyzer",
  "qmlls",
  "prismals",
  "roslyn",
  "copilot",
}

vim.lsp.config("rust_analyzer", {
  settings = {
    ["rust-analyzer"] = {
      lens = {
        run = { enable = false },
        debug = { enable = false },
      },
      inlayHints = {
        typeHints = { enable = true },
        parameterHints = { enable = true },
        closingBraceHints = { enable = true, minLines = 25 },
      },
    },
  },
})

local ts_inlay_hints = {
  includeInlayParameterNameHints = "all",
  includeInlayParameterNameHintsWhenArgumentMatchesName = false,
  includeInlayFunctionParameterTypeHints = true,
  includeInlayVariableTypeHints = true,
  includeInlayPropertyDeclarationTypeHints = true,
  includeInlayFunctionLikeReturnTypeHints = true,
  includeInlayEnumMemberValueHints = true,
}

vim.lsp.config("ts_ls", {
  settings = {
    typescript = { inlayHints = ts_inlay_hints },
    javascript = { inlayHints = ts_inlay_hints },
  },
})

vim.lsp.enable(servers)

-- Zero-plugin Mason v2 auto-enabler: automatically enables every Mason-installed LSP
-- at startup AND live the moment `:Mason` finishes installing a new server
local ok_mr, mr = pcall(require, "mason-registry")
if ok_mr then
  local function enable_mason_pkg(pkg, notify)
    local name = pkg and pkg.spec and pkg.spec.neovim and pkg.spec.neovim.lspconfig
    if not name or vim.lsp.is_enabled(name) then
      return
    end
    vim.lsp.enable(name)
    if notify then
      vim.notify("LSP auto-enabled: " .. name, vim.log.levels.INFO)
    end
  end

  for _, pkg in ipairs(mr.get_installed_packages()) do
    enable_mason_pkg(pkg, false)
  end

  mr:on(
    "package:install:success",
    vim.schedule_wrap(function(pkg)
      enable_mason_pkg(pkg, true)
    end)
  )
end

-- Enable native Neovim 0.12/0.13 Inlay Hints & Inline Completion globally
-- (Global scope avoids per-buffer state overriding <leader>ih and <leader>ai toggles!)
-- Built-in CodeLens is intentionally left disabled (it renders permanent virtual lines above every symbol).
-- Instead, show CodeLens counts as end-of-line text only on the cursor's current line (CursorHold).
if vim.lsp.inlay_hint and vim.lsp.inlay_hint.enable then
  vim.lsp.inlay_hint.enable(true)
end
if vim.lsp.inline_completion and vim.lsp.inline_completion.enable then
  vim.lsp.inline_completion.enable(true)
end

-- Hover-only (CursorHold) end-of-line CodeLens for the current line
do
  local codelens_ns = vim.api.nvim_create_namespace("user_cursor_codelens")
  local codelens_group = vim.api.nvim_create_augroup("UserCursorCodeLens", { clear = true })
  local seq = 0
  local pending = {}

  local function clear_cursor_codelens(bufnr)
    seq = seq + 1
    for _, req in ipairs(pending) do
      if req.client and not req.client:is_stopped() then
        pcall(req.client.cancel_request, req.client, req.id)
      end
    end
    pending = {}
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, codelens_ns, 0, -1)
    end
  end

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufLeave", "LspDetach" }, {
    group = codelens_group,
    callback = function(args)
      clear_cursor_codelens(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd("CursorHold", {
    group = codelens_group,
    callback = function(args)
      local bufnr = args.buf
      clear_cursor_codelens(bufnr)

      if vim.api.nvim_get_mode().mode ~= "n" then
        return
      end

      local clients = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/codeLens" })
      if #clients == 0 then
        return
      end

      local row = vim.api.nvim_win_get_cursor(0)[1] - 1
      local my_seq = seq
      local entries = {}
      local next_idx = 0

      local function render()
        if
          my_seq ~= seq
          or not vim.api.nvim_buf_is_valid(bufnr)
          or vim.api.nvim_get_current_buf() ~= bufnr
          or vim.api.nvim_get_mode().mode ~= "n"
          or vim.api.nvim_win_get_cursor(0)[1] - 1 ~= row
        then
          return
        end

        local resolved = {}
        for _, entry in ipairs(entries) do
          if entry.title and entry.title ~= "" then
            table.insert(resolved, entry)
          end
        end
        if #resolved == 0 then
          return
        end

        table.sort(resolved, function(a, b)
          if a.col ~= b.col then
            return a.col < b.col
          end
          return a.idx < b.idx
        end)

        local virt_text = { { "  ", "LspCodeLensSeparator" } }
        for i, entry in ipairs(resolved) do
          if i > 1 then
            table.insert(virt_text, { " | ", "LspCodeLensSeparator" })
          end
          table.insert(virt_text, { entry.title, "LspCodeLens" })
        end

        vim.api.nvim_buf_clear_namespace(bufnr, codelens_ns, 0, -1)
        vim.api.nvim_buf_set_extmark(bufnr, codelens_ns, row, 0, {
          virt_text = virt_text,
          virt_text_pos = "eol",
          hl_mode = "combine",
        })
      end

      local params = { textDocument = vim.lsp.util.make_text_document_params(bufnr) }
      for _, client in ipairs(clients) do
        local ok, req_id = client:request("textDocument/codeLens", params, function(err, result)
          if err or my_seq ~= seq or type(result) ~= "table" then
            return
          end

          local updated = false
          for _, lens in ipairs(result) do
            if lens.range and lens.range.start and lens.range.start.line == row then
              next_idx = next_idx + 1
              local entry = {
                idx = next_idx,
                col = lens.range.start.character or 0,
                title = lens.command and lens.command.title or nil,
              }
              table.insert(entries, entry)

              if entry.title and entry.title ~= "" then
                updated = true
              elseif not lens.command and client:supports_method("codeLens/resolve", bufnr) then
                local r_ok, r_id = client:request("codeLens/resolve", lens, function(r_err, resolved_lens)
                  if r_err or my_seq ~= seq or type(resolved_lens) ~= "table" then
                    return
                  end
                  if resolved_lens.command and resolved_lens.command.title then
                    entry.title = resolved_lens.command.title
                    render()
                  end
                end, bufnr)
                if r_ok and r_id then
                  table.insert(pending, { client = client, id = r_id })
                end
              end
            end
          end

          if updated then
            render()
          end
        end, bufnr)
        if ok and req_id then
          table.insert(pending, { client = client, id = req_id })
        end
      end
    end,
  })
end

-- Attach buffer-local keymaps for native 0.12/0.13 inline completions
vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("UserLspAttach", { clear = true }),
  callback = function(args)
    local client = vim.lsp.get_client_by_id(args.data.client_id)
    if not client then
      return
    end

    if client:supports_method("textDocument/inlineCompletion", args.buf) then
      vim.keymap.set("i", "<C-f>", function()
        if not vim.lsp.inline_completion.get() then
          return "<C-f>"
        end
      end, { expr = true, buf = args.buf, desc = "Accept LSP inline completion" })

      vim.keymap.set("i", "<C-g>", function()
        vim.lsp.inline_completion.select()
      end, { buf = args.buf, desc = "Next LSP inline completion" })
    end
  end,
})

vim.keymap.set("n", "<leader>ai", function()
  local next_state = not vim.lsp.inline_completion.is_enabled()
  vim.lsp.inline_completion.enable(next_state)
  vim.notify("Inline completion " .. (next_state and "enabled" or "disabled"), vim.log.levels.INFO)
end, { desc = "Toggle Native Inline Completion" })

-- Native format-on-save (replaces conform.nvim when using LSP formatting)
vim.g.autoformat_enabled = true

vim.api.nvim_create_autocmd("BufWritePre", {
  group = vim.api.nvim_create_augroup("UserLspAutoFormat", { clear = true }),
  callback = function(args)
    if not vim.g.autoformat_enabled then
      return
    end
    local clients = vim.lsp.get_clients({ bufnr = args.buf, method = "textDocument/formatting" })
    if #clients > 0 then
      vim.lsp.buf.format({ bufnr = args.buf, timeout_ms = 500 })
    end
  end,
})

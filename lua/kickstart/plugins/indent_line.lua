return {
  { -- Add indentation guides even on blank lines
    'lukas-reineke/indent-blankline.nvim',
    -- Enable `lukas-reineke/indent-blankline.nvim`
    -- See `:help ibl`
    main = 'ibl',
    event = { 'BufReadPost', 'BufNewFile' },
    opts = {},
    config = function(_, opts)
      -- No guides in big/minified files (lua/custom/bigfile.lua).
      local hooks = require 'ibl.hooks'
      hooks.register(hooks.type.ACTIVE, function(bufnr)
        return not require('custom.bigfile').is_big(bufnr)
      end)
      require('ibl').setup(opts)
    end,
  },
}

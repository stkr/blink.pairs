-- TODO: injected languages for markdown
-- TODO: many many more language definitions

local success, err = pcall(require, 'blink.lib')
if not success then
  error('blink.pairs v0.6+ requires blink.lib ("saghen/blink.lib") installed via your package manager: ' .. err)
end
if vim.fn.has('nvim-0.12') == 0 then error('blink.lib v0.6+ requires nvim 0.12+, consider pinning to v0.5') end

local logger = require('blink.pairs.logger')
local native_lib = require('blink.lib.native')
local native = require('blink.lib.native.managed').new({
  module_name = 'blink.pairs',
  library_name = 'blink_pairs_parser',
  current_file_path = debug.getinfo(1, 'S').source:sub(2),
  logger = logger,
})

local pairs = {}

local release_version = 'v0.7.1'
local checksums = {
  ['aarch64-apple-darwin.dylib'] = '446d846b228bcd8e7dc8eec611d7eb76048bc3ce94c92c09bed44a5ca2aa827d',
  ['aarch64-linux-android.so'] = 'e444e229fae778b70a8a7af7759825149139197a5070ab8dda898c159579ee75',
  ['aarch64-unknown-linux-gnu.so'] = 'f778b02138ecda4eb4d5e7ed57e4923f83c09dadfbb297f2daefe91b05845b46',
  ['aarch64-unknown-linux-musl.so'] = 'd0b966b53a53d9d090d9e90322f07b172b82f703d0925c707ab9a6be51f48036',
  ['x86_64-apple-darwin.dylib'] = '8d5893e2816b76968d665333a842f9d13fcaae35763f7a55f242b8bd0701ecf4',
  ['x86_64-pc-windows-msvc.dll'] = '16819234da34afe811b914d8ce692460332e9a6fb78b8bf7bd4b7a99382dcb96',
  ['x86_64-unknown-linux-gnu.so'] = 'da56d3a3fa244b01d835f268e76152c47cd39fdf1f25c290c18215b017d7ab31',
  ['x86_64-unknown-linux-musl.so'] = 'e6d02dcc2764d678e01553ab26d661322afaa0b72096a67d912b3d77efdc632e',
}

local function sha256_file(path)
  local file, err = io.open(path, 'rb')
  if not file then error('Failed to read downloaded binary for checksum: ' .. (err or 'unknown error')) end

  local contents, read_err = file:read('*a')
  local close_ok, close_err = file:close()
  if contents == nil then error('Failed to read downloaded binary: ' .. (read_err or 'unknown error')) end
  if not close_ok then error('Failed to close downloaded binary: ' .. (close_err or 'unknown error')) end

  return vim.fn.sha256(contents)
end

--- @param user_config blink.pairs.Config
function pairs.setup(user_config)
  local config = require('blink.pairs.config')
  config(user_config)

  if not pairs.library_available() then
    return logger:notify(vim.log.levels.ERROR, {
      { 'v0.6+ uses a new build/download system for the native library. Please add ' },
      { " build = function() require('blink.pairs').build():pwait(60000) end ", 'DiagnosticVirtualTextInfo' },
      { ' OR ' },
      { " build = function() require('blink.pairs').download():pwait(60000) end ", 'DiagnosticVirtualTextInfo' },
      { ' to your lazy.nvim config. For vim.pack, simply call either function before calling setup().' },
    })
  end

  if config.mappings.enabled then require('blink.pairs.mappings').enable() end
  if config.highlights.enabled then require('blink.pairs.highlight').register(config.highlights) end
end

function pairs.library_available() return native:library_available() end

--- Builds the precompiled library if it's not already available
--- @param opts? { force?: boolean, dev?: boolean }
--- @return blink.lib.Task
function pairs.build(opts)
  return native
    :build(
      { 'cargo', 'build', '--release' },
      function(repo_root, platform)
        return {
          repo_root .. '/target/release/libblink_pairs_parser' .. platform.lib_extension,
          repo_root .. '/target/release/blink_pairs_parser' .. platform.lib_extension,
        }
      end,
      opts
    )
end

--- Downloads the precompiled library if it's not already available
--- @param opts? { force?: boolean }
--- @return blink.lib.Task
function pairs.download(opts)
  opts = opts or {}

  local task = require('blink.lib.task')
  return task
    .resolve()
    :map(function()
      assert(native.repo_root ~= nil, 'Could not find git repo root, did you install via a package manager?')
      vim.opt.runtimepath:append(native.repo_root)

      local current_commit = native_lib.try_git_commit(native.repo_root)
      if current_commit ~= nil then native.git_commit = current_commit end
      assert(native.git_commit ~= nil, 'Could not find git commit')

      local platform = native_lib.platform()
      if platform.triple == nil then
        error(string.format('Unknown platform (os: %s, arch: %s)', platform.os, platform.arch))
      end

      local asset = platform.triple .. platform.lib_extension
      local checksum = checksums[asset]
      if not checksum then error('No SHA-256 checksum configured for blink.pairs asset ' .. asset) end

      local path = native_lib.library_path(native.repo_root, native.library_name, native.git_commit)
      if not opts.force and vim.uv.fs_stat(path) ~= nil then
        if sha256_file(path) == checksum then return end
        local removed, remove_err = vim.uv.fs_unlink(path)
        if not removed then error('Cached binary checksum mismatch; failed to remove it: ' .. remove_err) end
      end

      local url = 'https://github.com/saghen/blink.pairs/releases/download/'
        .. release_version
        .. '/'
        .. asset
      logger:notify(vim.log.levels.INFO, 'Downloading blink.pairs precompiled library ' .. release_version)

      native_lib.mkdirp(vim.fs.dirname(path))
      local existing = vim.uv.fs_stat(path)
      if existing and existing.type == 'file' then
        local removed, remove_err = vim.uv.fs_unlink(path)
        if not removed then error('Failed to remove existing binary: ' .. (remove_err or 'unknown error')) end
      end

      return task.wrap(function(callback)
        vim.net.request(url, { outpath = path }, function(request_err)
          vim.schedule(function() callback(request_err and tostring(request_err) or nil) end)
        end)
      end):map(function()
        assert(vim.uv.fs_stat(path) ~= nil, 'Failed to find downloaded library')
        local actual_checksum = sha256_file(path)
        if actual_checksum ~= checksum then
          local removed, remove_err = vim.uv.fs_unlink(path)
          local message = ('SHA-256 mismatch for %s: expected %s, got %s'):format(asset, checksum, actual_checksum)
          if not removed then message = message .. '; failed to remove invalid binary: ' .. (remove_err or 'unknown error') end
          error(message)
        end

        assert(native_lib.resolve(native.library_name, native.git_commit) ~= nil, 'Failed to load downloaded library')
        logger:notify(vim.log.levels.INFO, 'Successfully downloaded blink.pairs native library')
      end)
    end)
    :catch(function(download_err)
      logger:notify(vim.log.levels.ERROR, 'Failed to download blink.pairs native library: ' .. download_err)
      error(download_err)
    end)
end

-- Get match at a given position in a buffer
function pairs.get_match_at(bufnr, row, col)
  local ok, blink_pairs = pcall(require, 'blink_pairs')
  if not ok or not blink_pairs.get_match_at then return nil end

  return blink_pairs.get_match_at(bufnr, row, col)
end

return pairs

---@class LogOptions
---@field use_console boolean|nil
---@field highlights boolean|nil
---@field use_file boolean|nil
---@field level string|nil
---@field float_precision number|nil

---@class Options
---@field interval integer|nil Check interval in milliseconds (nil to disable polling, use fs_event only)
---@field silent boolean Suppress reload notifications (default: true)
---@field log LogOptions|nil

---@class Module
---@field options Options
---@field timer unknown
---@field watchers table<integer, unknown>
local M = {}

---@type Options
local DEFAULT_OPTIONS = {
    interval = nil,  -- Use fs_event by default, no polling
    silent = true,
}

-- Track fs_event watchers per buffer
local watchers = {}

local log = require("hotreload.log")

---@param tbl table
---@return Options
local function options_from_table(tbl)
    assert(tbl == nil or type(tbl) == "table", "options value should be nil or a table")
    local opts = vim.deepcopy(DEFAULT_OPTIONS, true)
    local function merge(lhs, rhs)
        assert(type(lhs) == "table")
        if rhs == nil then return lhs end
        for key, value in pairs(rhs) do
            if type(value) == "table" and type(lhs[key]) == "table" then
                merge(lhs[key], value)
            else
                lhs[key] = value
            end
        end
    end
    merge(opts, tbl)
    return opts
end

---@param buf integer
---@return boolean
local function does_buffer_have_backing_file(buf)
    local file = vim.api.nvim_buf_get_name(buf)
    return file ~= ''
end

---@param buf integer
---@return boolean
local function is_buffer_modified(buf)
    return vim.api.nvim_get_option_value('modified', { buf = buf })
end

---@param buf integer
---@param silent boolean
---@return nil
local function reload_buffer_if_unmodified(buf, silent)
    if not vim.api.nvim_buf_is_valid(buf) then
        log.trace("reload skip invalid buffer", buf)
        return
    end

    if not does_buffer_have_backing_file(buf) then
        log.trace("reload skip no backing file", buf)
        return
    end

    if is_buffer_modified(buf) then
        log.debug("reload skip modified buffer", buf)
        return
    end

    log.debug("reloading buffer", buf, silent and "silent" or "loud")
    if silent then
        -- Temporarily ignore FileChangedShell events to suppress messages
        local old_eventignore = vim.o.eventignore
        -- Append to existing eventignore instead of replacing
        if old_eventignore == '' then
            vim.o.eventignore = 'FileChangedShell'
        else
            vim.o.eventignore = old_eventignore .. ',FileChangedShell'
        end

        -- Restore eventignore even if the command fails.
        pcall(vim.cmd, 'silent! checktime ' .. buf)
        vim.o.eventignore = old_eventignore
    else
        vim.cmd('checktime ' .. buf)
    end
end

---Stop watching a buffer
---@param buf integer
local function stop_watching_buffer(buf)
    local w = watchers[buf]
    if w then
        log.info("stopping watcher", buf, w.file)
        pcall(function()
            w.handle:stop()
            w.timer:stop()
            w.timer:close()
        end)
        watchers[buf] = nil
    end
end

---Start watching a buffer for file system changes
---@param buf integer
---@param silent boolean
local function start_watching_buffer(buf, silent)
    log.trace("start_watching_buffer", buf)

    -- If already watching, don't create another watcher
    if watchers[buf] then
        log.trace("already watching", buf)
        return
    end

    if not vim.api.nvim_buf_is_valid(buf) then
        log.debug("buffer invalid", buf)
        return
    end

    local file = vim.api.nvim_buf_get_name(buf)
    if file == '' then
        log.trace("buffer has no name", buf)
        return
    end

    local dirname
    if vim.fs and vim.fs.dirname then
        dirname = vim.fs.dirname(file)
    else
        dirname = vim.fn.fnamemodify(file, ":h")
    end
    local basename
    if vim.fs and vim.fs.basename then
        basename = vim.fs.basename(file)
    else
        basename = vim.fn.fnamemodify(file, ":t")
    end

    if dirname == '' or dirname == nil then
        log.debug("missing dirname for", file)
        return
    end

    local w = vim.uv.new_fs_event()
    if not w then
        -- Only warn once per session to avoid spam
        if not M._fs_event_warned then
            vim.notify('hotreload.nvim: Failed to create fs_event watcher. Falling back to polling if enabled.', vim.log.levels.WARN)
            M._fs_event_warned = true
        end
        log.warn("failed to create fs_event watcher")
        return
    end
    local timer = vim.uv.new_timer()
    local generation = 0

    local function on_change(err, fname, status)
        local ignored = fname and fname ~= basename
        -- Logging and cleanup can call Neovim APIs, so defer them to the main loop.
        vim.schedule(function()
            if timer:is_closing() then return end
            log.debug("on_change err", err)
            log.debug("on_change fname", fname)
            log.debug("on_change status", status)
            if err then
                stop_watching_buffer(buf)
            elseif ignored then
                log.trace("ignored event for", fname, "expected", basename)
            end
        end)
        if err or ignored then return end

        -- Invalidate queued reloads as soon as libuv sees a new event. Stopping
        -- the timer cannot cancel a callback already queued by vim.schedule_wrap.
        generation = generation + 1
        local current_generation = generation

        -- Reload once events settle (writes and renames). `>file` truncates, then
        -- writes, usually with the same mtime: reloading in between would leave the
        -- buffer empty, and nvim's checktime, which only compares mtime, won't fix it.
        timer:stop()
        timer:start(50, 0, vim.schedule_wrap(function()
            if current_generation ~= generation or timer:is_closing() then return end
            reload_buffer_if_unmodified(buf, silent)
        end))
    end

    local ok, err = pcall(function()
        w:start(dirname, {}, on_change)
    end)

    if ok then
        watchers[buf] = {
            handle = w,
            timer = timer,
            dir = dirname,
            basename = basename,
            file = file,
        }
        log.info("watching dir", dirname, "for", basename)
    else
        timer:close()
        -- Log watcher start failure
        if not M._fs_event_start_warned then
            vim.notify('hotreload.nvim: Failed to start fs_event watcher: ' .. tostring(err), vim.log.levels.WARN)
            M._fs_event_start_warned = true
        end
        log.error("failed to start watcher", err)
    end
end

---Update watchers to match currently loaded buffers
local function update_watchers()
    log.trace("update_watchers")
    -- Get all loaded buffers with backing files
    local loaded_buffers = {}
    local loaded_count = 0
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and does_buffer_have_backing_file(buf) then
            loaded_buffers[buf] = true
            loaded_count = loaded_count + 1
        end
    end

    log.debug("loaded buffers", loaded_count)

    -- Stop watching buffers that are no longer loaded or valid
    for buf, _ in pairs(watchers) do
        if not loaded_buffers[buf] or not vim.api.nvim_buf_is_valid(buf) then
            stop_watching_buffer(buf)
        end
    end

    -- Start watching newly loaded buffers
    for buf, _ in pairs(loaded_buffers) do
        local was_not_watching = not watchers[buf]
        start_watching_buffer(buf, M.options.silent)
        -- If we just started watching this buffer, check if it was modified while not watched
        if was_not_watching then
            reload_buffer_if_unmodified(buf, M.options.silent)
        end
    end
end

---Reload all visible buffers (used for polling fallback)
---@param silent boolean
local function reload_visible_buffers(silent)
    -- Get all visible buffers by iterating through windows
    local visible_buffers = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        visible_buffers[buf] = true
    end

    log.debug("polling reload", vim.tbl_count(visible_buffers))

    -- Only reload buffers that are currently visible
    for buf, _ in pairs(visible_buffers) do
        reload_buffer_if_unmodified(buf, silent)
    end
end

---Setup the hotreload plugin
---@param opts table
---@return nil
function M.setup(opts)
    M.options = options_from_table(opts)

    if M.options.log ~= nil then
        assert(type(M.options.log) == 'table', 'hotreload.nvim: log must be a table or nil')
        log.new(M.options.log, true)
    end

    -- Validate options
    if M.options.interval ~= nil then
        assert(type(M.options.interval) == 'number', 'hotreload.nvim: interval must be a number or nil')
        assert(M.options.interval > 0, 'hotreload.nvim: interval must be positive')
    end
    assert(type(M.options.silent) == 'boolean', 'hotreload.nvim: silent must be a boolean')

    log.debug("setup options", M.options)

    -- Set up fs_event watchers for all loaded buffers
    -- BufEnter: When entering any buffer
    -- BufAdd: When a buffer is added to the buffer list
    -- FocusGained: When Neovim gains focus (e.g., switching tmux panes)
    vim.api.nvim_create_autocmd({'BufEnter', 'BufAdd', 'FocusGained'}, {
        callback = function()
            update_watchers()
        end
    })

    -- Clean up watchers when buffers are deleted
    vim.api.nvim_create_autocmd('BufDelete', {
        callback = function(args)
            stop_watching_buffer(args.buf)
        end
    })

    -- Clean up all watchers on exit
    vim.api.nvim_create_autocmd('VimLeavePre', {
        callback = function()
            for buf, _ in pairs(watchers) do
                stop_watching_buffer(buf)
            end
        end
    })

    -- Optional: Set up polling timer if interval is specified
    if M.options.interval and M.options.interval > 0 then
        local timer = vim.uv.new_timer()
        vim.uv.timer_start(timer, M.options.interval, M.options.interval, vim.schedule_wrap(function()
            reload_visible_buffers(M.options.silent)
        end))
        M.timer = timer
    end

    -- Initialize watchers for currently visible buffers
    update_watchers()
end

return M

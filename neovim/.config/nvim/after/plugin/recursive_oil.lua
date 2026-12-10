local current
local api = vim.api
local render
local redraw

local function git(root, args, callback)
    local cmd = { "git", "--no-optional-locks", "--literal-pathspecs", "-C", root }
    return vim.system(vim.list_extend(cmd, args), {}, callback and vim.schedule_wrap(callback))
end

local function git_prefix(root)
    if vim.fn.executable("git") == 1 then
        local result = git(root, { "rev-parse", "--is-inside-work-tree", "--show-prefix" }):wait()
        if result.code == 0 then
            return result.stdout:match("^true\n(.*)\n$")
        end
    end
end

local function collect(root)
    local skip = { [".git"] = true, [".cache"] = true, [".repowise"] = true, [".pytest_cache"] = true, [".venv"] = true }
    local function include(path)
        return not skip[vim.fs.basename(path)]
    end
    local paths = {}
    for path, kind in vim.fs.dir(root, { depth = math.huge, plain = true, skip = include }) do
        if (kind == "file" or kind == "link") and include(path) then
            table.insert(paths, path)
        end
    end
    return paths
end

local function resolve(root, relative)
    if vim.fn.has("win32") == 1 then
        relative = relative:gsub("\\", "/")
        if relative:match("^%a:") then
            return nil
        end
    end
    if relative == "" or relative:sub(1, 1) == "/" or relative:sub(-1) == "/" then
        return nil
    end

    local path = root
    for part, slash in relative:gmatch("([^/]+)(/?)") do
        if part == ".." or part:lower() == ".git" then
            return nil
        end
        path = vim.fs.joinpath(path, part)
        if slash == "/" then
            local stat = vim.uv.fs_lstat(path)
            if stat and stat.type ~= "directory" then
                return nil
            end
        end
    end
    return vim.fs.normalize(path, { plain = true })
end

local function notify_error(err)
    vim.notify(tostring(err), vim.log.levels.ERROR)
end

local function changed(state, callback, preferred)
    callback()
    render(state, preferred)
end

local function close(state)
    if state.win and api.nvim_win_is_valid(state.win) then
        api.nvim_win_close(state.win, true)
    end
    if state.buf and api.nvim_buf_is_valid(state.buf) then
        api.nvim_buf_delete(state.buf, { force = true })
    end
    if current == state then
        current = nil
    end
end

redraw = function(state, preferred)
    local line = api.nvim_win_get_cursor(state.win)[1]
    preferred = preferred or state.paths[line]
    local cursor = line
    local lines = {}
    state.paths = {}
    for _, path in ipairs(state.files) do
        local status = state.status[path]
        if not state.changes or (status and status ~= "!!") then
            table.insert(state.paths, path)
            local prefix = state.prefix and ((status or "  ") .. "  ") or ""
            table.insert(lines, prefix .. vim.fn.strtrans(path))
            if path == preferred then
                cursor = #lines
            end
        end
    end
    if #lines == 0 then
        lines[1] = state.changes and "No Git changes" or "No files"
    end
    state.lines = lines
    vim.bo[state.buf].modifiable = true
    api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
    vim.bo[state.buf].modifiable = false
    api.nvim_win_set_cursor(state.win, { math.min(cursor, #lines), 0 })
    local height = math.max(1, math.min(#lines, vim.o.lines - 6))
    api.nvim_win_set_config(state.win, {
        relative = "editor",
        row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
        col = api.nvim_win_get_config(state.win).col,
        height = height,
        footer = state.changes and " Changes | ? keys " or " ? keys ",
    })
end

render = function(state, preferred)
    if not state.prefix then
        state.files = collect(state.root)
        table.sort(state.files)
        redraw(state, preferred)
        return
    end
    state.generation = state.generation + 1
    local generation = state.generation
    local function accept(result)
        if current ~= state or not api.nvim_win_is_valid(state.win) or generation ~= state.generation then
            return false
        end
        if result.code ~= 0 then
            redraw(state, preferred)
            notify_error(result.stderr)
            return false
        end
        return true
    end
    git(state.root, { "ls-files", "-t", "-z", "--cached", "--", "." }, function(files)
        if not accept(files) then
            return
        end
        local args = { "status", "--porcelain=v1", "-z", "--no-renames", "-uall" }
        if state.ignored then
            table.insert(args, "--ignored=traditional")
        end
        git(state.root, vim.list_extend(args, { "--", "." }), function(result)
            if not accept(result) then
                return
            end
            local entries, status = {}, {}
            for record in files.stdout:gmatch("([^%z]+)") do
                if record:sub(1, 1) ~= "S" then
                    entries[record:sub(3)] = true
                end
            end
            for record in result.stdout:gmatch("([^%z]+)") do
                local path = record:sub(4 + #state.prefix)
                if path ~= "" and path:sub(-1) ~= "/" then
                    entries[path] = true
                    local code = record:sub(1, 2)
                    status[path] = status[path] and (status[path] .. " " .. code) or code
                end
            end
            state.status, state.files = status, vim.tbl_keys(entries)
            table.sort(state.files, function(a, b)
                local a_changed = state.status[a] and state.status[a] ~= "!!"
                local b_changed = state.status[b] and state.status[b] ~= "!!"
                if a_changed ~= b_changed then
                    return a_changed
                end
                return a < b
            end)
            redraw(state, preferred)
        end)
    end)
end

local function selected(state)
    if not state.win or not api.nvim_win_is_valid(state.win) then
        return
    end
    local line = api.nvim_win_get_cursor(state.win)[1]
    return state.paths[line]
end

local function map(state, lhs, callback, desc)
    vim.keymap.set("n", lhs, callback, { buffer = state.buf, silent = true, nowait = true, desc = desc })
end

local function map_visual(state, lhs, callback, desc)
    vim.keymap.set("x", lhs, callback, { buffer = state.buf, silent = true, nowait = true, desc = desc })
end

local function file_path(state, entry)
    local path = resolve(state.root, entry)
    local stat = path and vim.uv.fs_lstat(path)
    if not stat or (stat.type ~= "file" and stat.type ~= "link") then
        notify_error("File is missing or inaccessible: " .. vim.fn.strtrans(entry))
        return
    end
    return path
end

local function change_index(state, stage, entries)
    if state.busy then
        return
    end
    entries = entries or { selected(state) }
    local paths = {}
    for _, entry in ipairs(entries) do
        local status = entry and state.status[entry]
        if status and status ~= "!!"
            and (stage and (status == "??" or status:match(" .") ~= nil)
                or not stage and status ~= "??" and status:sub(1, 1) ~= " ")
        then
            table.insert(paths, entry)
        end
    end
    if #paths == 0 then
        vim.notify(stage and "No unstaged changes in selection" or "No staged changes in selection")
        return
    end
    state.busy = true
    local function run(args)
        git(state.root, vim.list_extend(args, paths), function(result)
            state.busy = false
            if result.code ~= 0 then
                notify_error(result.stderr)
            end
            if current == state and api.nvim_win_is_valid(state.win) then
                render(state)
            end
        end)
    end
    local args = stage and { "add", "-A", "--" } or { "reset", "-q", "HEAD", "--" }
    if stage then
        run(args)
    else
        git(state.root, { "rev-parse", "--verify", "HEAD" }, function(result)
            if result.code == 0 then
                run(args)
            else
                run({ "rm", "-r", "--cached", "-f", "--" })
            end
        end)
    end
end

local function change_all(state, stage)
    if state.busy then
        return
    end
    state.busy = true
    local function run(args)
        git(state.root, args, function(result)
            state.busy = false
            if result.code ~= 0 then
                notify_error(result.stderr)
            end
            if current == state and api.nvim_win_is_valid(state.win) then
                render(state)
            end
        end)
    end
    if stage then
        run({ "add", "-A", "--", "." })
    else
        git(state.root, { "rev-parse", "--verify", "HEAD" }, function(result)
            if result.code == 0 then
                run({ "reset", "-q", "HEAD", "--", "." })
            else
                run({ "rm", "-r", "--cached", "-f", "--", "." })
            end
        end)
    end
end

local function selected_lines(state, stage)
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    local entries = {}
    for row = math.min(first, last), math.max(first, last) do
        if state.paths[row] then
            table.insert(entries, state.paths[row])
        end
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
    change_index(state, stage, entries)
end

local function open_file(state)
    local entry = selected(state)
    if not entry then
        return
    end

    local target = state.source
    local path = file_path(state, entry)
    if not path then
        return
    end
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.bo[buf].buflisted = true
    close(state)
    if not api.nvim_win_is_valid(target) then
        target = api.nvim_get_current_win()
    end
    api.nvim_set_current_win(target)
    api.nvim_win_set_buf(target, buf)
end

local function rename_to(state, entry, relative)
    local source = file_path(state, entry)
    if not source then
        redraw(state, entry)
        return false
    end
    local old_buf = vim.fn.bufnr(source)
    if old_buf > 0 and vim.bo[old_buf].modified then
        notify_error("Write or discard the modified buffer before renaming this file")
        redraw(state, entry)
        return false
    end
    local path = resolve(state.root, relative)
    if not path or vim.uv.fs_lstat(path) then
        notify_error("Choose a new path inside the browser root")
        redraw(state, entry)
        return false
    end
    local ok, err = pcall(vim.lsp.util.rename, source, path)
    if not ok then
        notify_error(err)
        redraw(state, entry)
        return false
    end
    render(state, relative)
    return true
end

local function begin_rename(state)
    local entry = selected(state)
    if not entry then
        return
    end
    state.renaming = { entry = entry, row = api.nvim_win_get_cursor(state.win)[1] }
    vim.bo[state.buf].modifiable = true
    api.nvim_win_set_cursor(state.win, { state.renaming.row, state.prefix and 4 or 0 })
    vim.cmd("startinsert")
end

local function destination(root, relative)
    local path = resolve(root, relative)
    if not path then
        notify_error("Choose a path inside the browser root, outside .git and symlinked directories")
        return
    end
    if vim.uv.fs_lstat(path) then
        notify_error("Path already exists: " .. relative)
        return
    end
    local parent = vim.fs.dirname(path)
    local ok, err = pcall(vim.fn.mkdir, parent, "p")
    if not ok or vim.fn.isdirectory(parent) ~= 1 then
        notify_error(ok and ("Could not create directory: " .. parent) or err)
        return
    end
    return path
end

local function create_file(state)
    vim.ui.input({ prompt = "Create file: " }, function(relative)
        if not relative or relative == "" or not api.nvim_buf_is_valid(state.buf) then
            return
        end

        local path = destination(state.root, relative)
        if not path then
            return
        end
        local fd, err = vim.uv.fs_open(path, "wx", 420)
        if not fd then
            notify_error(err)
            return
        end
        vim.uv.fs_close(fd)
        local buf = vim.fn.bufadd(path)
        vim.fn.bufload(buf)
        vim.bo[buf].buflisted = true
        local source = state.source
        if not api.nvim_win_is_valid(source) then
            source = api.nvim_get_current_win()
        end
        changed(state, function()
            api.nvim_win_set_buf(source, buf)
            api.nvim_set_current_win(state.win)
        end, relative)
    end)
end

local function rename_file(state)
    local entry = selected(state)
    if not entry then
        return
    end

    vim.ui.input({ prompt = "Rename to: ", default = entry }, function(relative)
        if not relative or relative == "" or not api.nvim_buf_is_valid(state.buf) then
            return
        end
        if relative == entry then
            return
        end

        rename_to(state, entry, relative)
    end)
end

local function delete_file(state)
    local entry = selected(state)
    if not entry then
        return
    end
    local path = file_path(state, entry)
    if not path then
        return
    end
    if vim.fn.confirm("Delete " .. vim.fn.strtrans(entry) .. "?", "&Delete\n&Cancel", 2) ~= 1 then
        return
    end

    local buf = vim.fn.bufnr(path)
    if buf > 0 and vim.bo[buf].modified then
        notify_error("Write or discard the modified buffer before deleting this file")
        return
    end
    changed(state, function()
        local ok, err = pcall(vim.lsp.util.delete, {
            uri = vim.uri_from_fname(path),
            options = { ignoreIfNotExists = false, recursive = false },
        })
        if not ok then
            notify_error(err)
        end
    end)
end

local function open(directory)
    if current and current.win and api.nvim_win_is_valid(current.win) then
        close(current)
        if not directory then
            return
        end
    end

    local name = api.nvim_buf_get_name(0)
    local root = directory or (vim.bo.filetype == "oil" and require("oil").get_current_dir())
    if not root then
        root = vim.fn.isdirectory(name) == 1 and name or vim.fs.dirname(name)
        if name == "" or vim.fn.isdirectory(root) ~= 1 then
            root = vim.fn.getcwd()
        end
    end
    root = vim.fs.normalize(vim.fs.abspath(root), { plain = true })
    if vim.fn.isdirectory(root) ~= 1 then
        notify_error("Directory does not exist: " .. root)
        return
    end
    local buf = api.nvim_create_buf(false, true)
    local state = {
        buf = buf,
        root = root,
        source = api.nvim_get_current_win(),
        prefix = git_prefix(root),
        files = {},
        paths = {},
        status = {},
        generation = 0,
    }
    current = state

    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "recursive_oil"
    api.nvim_buf_set_name(buf, "recursive-oil://" .. root)
    api.nvim_buf_set_lines(buf, 0, -1, false, { "Loading files…" })
    vim.bo[buf].modifiable = false
    api.nvim_create_autocmd("BufWriteCmd", {
        buffer = buf,
        callback = function()
            local rename = state.renaming
            local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
            local prefix = state.prefix and ((state.status[rename and rename.entry] or "  ") .. "  ") or ""
            local valid = rename and #lines == #state.lines and lines[rename.row] and lines[rename.row]:sub(1, #prefix) == prefix
            if valid then
                for index, line in ipairs(lines) do
                    if index ~= rename.row and line ~= state.lines[index] then
                        valid = false
                        break
                    end
                end
            end
            local relative = valid and lines[rename.row]:sub(#prefix + 1)
            if not relative or relative == "" or vim.fn.strtrans(relative) ~= relative then
                notify_error("Edit one printable file path, then write to rename it")
                state.renaming = nil
                redraw(state, rename and rename.entry)
                vim.bo[buf].modifiable = false
                return
            end
            state.renaming = nil
            vim.bo[buf].modified = false
            vim.bo[buf].modifiable = false
            rename_to(state, rename.entry, relative)
        end,
    })

    local width = math.max(1, math.min(math.max(40, math.floor(vim.o.columns * 0.8)), vim.o.columns - 4))
    local height = 1
    state.win = api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
        col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
        style = "minimal",
        border = "rounded",
        title = " Recursive Oil: " .. vim.fn.strtrans(root) .. " ",
        title_pos = "center",
        footer = " ? keys ",
    })
    vim.wo[state.win].number = true
    vim.wo[state.win].cursorline = true
    vim.wo[state.win].wrap = false
    vim.wo[state.win].signcolumn = "no"
    render(state)

    if state.prefix then
        vim.fn.matchadd("DiagnosticOk", "^[MADT]")
        vim.fn.matchadd("DiagnosticWarn", [[^.\zs[MDT]\ze ]])
        vim.fn.matchadd("Comment", [[^??\|^!!]])
        vim.fn.matchadd("DiagnosticError", [[^\%(DD\|AU\|UD\|UA\|DU\|AA\|UU\)]], 20)
        map(state, "s", function() change_index(state, true) end, "Stage file")
        map(state, "u", function() change_index(state, false) end, "Unstage file")
        map(state, "<leader>hs", function() change_index(state, true) end, "Stage file")
        map(state, "<leader>hr", function() change_index(state, false) end, "Unstage file")
        map_visual(state, "<leader>hs", function() selected_lines(state, true) end, "Stage selected files")
        map_visual(state, "<leader>hr", function() selected_lines(state, false) end, "Unstage selected files")
        map(state, "<leader>hS", function() change_all(state, true) end, "Stage all files")
        map(state, "<leader>hR", function() change_all(state, false) end, "Unstage all files")
        map(state, "gc", function()
            state.changes = not state.changes
        redraw(state)
        end, "Toggle changed files")
        map(state, "I", function()
            state.ignored = not state.ignored
            render(state)
        end, "Toggle Git-ignored files")
        map(state, "gd", function()
            local entry = selected(state)
            if not entry or not state.status[entry] or state.status[entry] == "!!" then
                vim.notify("Select a changed file to view its diff")
                return
            end
            local root = vim.uv.fs_realpath(state.root) or state.root
            close(state)
            require("diffview").open({
                "-C" .. vim.fn.fnameescape(root),
                "--selected-file=" .. vim.fn.fnameescape(vim.fs.joinpath(root, entry)),
            })
        end, "Open Diffview at file")
        map(state, "gS", function()
            close(state)
            require("neogit").open({ cwd = state.root, no_expand = true })
        end, "Open Neogit")
    end
    map(state, "?", function()
        local help = { "Enter  open     a  create     i  rename inline, then :w     r  rename prompt     d  delete     R  refresh     q  close" }
        if state.prefix then
            table.insert(help, "<Space>hs/hr  stage/unstage file or selected lines     <Space>hS/hR  stage/unstage all")
            table.insert(help, "s/u  stage/unstage current file     gd  diff     gS  Neogit     gc  changes only     I  ignored")
            table.insert(help, "Status columns: index, working tree.   ??  untracked     !!  ignored")
        end
        api.nvim_echo({ { table.concat(help, "\n") } }, false, {})
    end, "Show browser keys")
    map(state, "<CR>", function()
        open_file(state)
    end, "Open file")
    map(state, "a", function()
        create_file(state)
    end, "Create file")
    map(state, "r", function()
        rename_file(state)
    end, "Rename file")
    map(state, "i", function()
        begin_rename(state)
    end, "Rename selected file inline")
    vim.keymap.set("i", "<Esc>", function()
        local entry = state.renaming and state.renaming.entry
        state.renaming = nil
        vim.bo[state.buf].modified = false
        vim.bo[state.buf].modifiable = false
        vim.cmd.stopinsert()
        if entry then
            redraw(state, entry)
        end
    end, { buffer = state.buf, silent = true, desc = "Cancel inline rename" })
    map(state, "d", function()
        delete_file(state)
    end, "Delete file")
    map(state, "R", function()
        render(state)
    end, "Refresh files")
    map(state, "q", function()
        close(state)
    end, "Close browser")
end

api.nvim_create_user_command("RecursiveOil", function(opts)
    open(opts.fargs[1])
end, { nargs = "?", complete = "dir", desc = "Browse files recursively" })
vim.keymap.set("n", "-", open, { desc = "Recursive file browser" })

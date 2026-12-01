-- :AsciidocPreview: open the live preview from asciidoc-lsp in the browser
-- and, from then on, tell the server where the cursor is so the page
-- follows it (`asciidoc/cursorMoved`, with the cursor's height in the
-- window as `frac`). Scrolling the page scrolls the window back
-- (`asciidoc/revealLine`): with a `place` the cursor goes to its line,
-- with `place.frac` the line to that height of the window, with
-- `place.jump` (a jump in the page, a slide change) the view follows only
-- when the line leaves the comfort band. A revealLine without `place`,
-- from an older server, puts `line` at the top, with the cursor when the
-- page asks for it (a chapter change, its start or end). A double-click in the
-- page arrives as `window/showDocument`, which Neovim's own handler opens.
--
-- Against the two sides pushing each other back and forth, a revealLine
-- does nothing when the line is already where it would put it, and no
-- cursor move after it is reported until the user types a key or clicks:
-- the moves it forces, also those an animated scroll makes step by step,
-- come without one.

local sections = require("asciidoc.sections")

local M = {}

local THROTTLE_MS = 100
-- Lines a revealLine may differ from the window's top line and still
-- count as there: the page rounds its line.
local TOLERANCE = 1
-- Screen rows a line placed at a fraction may be off its height and still
-- count as there.
local ROW_TOLERANCE = 1
-- The comfort band, as fractions of the window's screen rows: a jump to a
-- line inside it moves only the cursor. The page uses the same band.
local BAND_TOP = 0.15
local BAND_BOTTOM = 0.85

-- Ids of the clients whose preview is open; the server ignores
-- cursorMoved without one, so nothing is sent before.
local open_clients = {}
local timer = nil
local group = nil
-- The buffer a revealLine moved last, until the user types a key or
-- clicks: its cursor moves till then are the reveal's echo.
local revealed_buf = nil

--- The asciidoc client attached to `bufnr` if its preview is open.
local function following_client(bufnr)
    if vim.bo[bufnr].filetype ~= "asciidoc" then
        return nil
    end
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr, name = "asciidoc" })) do
        if open_clients[client.id] and not client:is_stopped() then
            return client
        end
    end
    return nil
end

--- Send the cursor line of the current buffer to its client, if it follows,
--- with `frac`: the cursor's screen row in the window as a fraction, 0 on
--- the top row, 1 on the bottom one, wrapped rows counted. The page shows
--- a block the cursor jumped to at that height.
local function send_cursor()
    local bufnr = vim.api.nvim_get_current_buf()
    local client = following_client(bufnr)
    -- A send still pending from before a revealLine would report the cursor
    -- it forced.
    if not client or revealed_buf == bufnr then
        return
    end
    client:notify("asciidoc/cursorMoved", {
        uri = vim.uri_from_bufnr(bufnr),
        line = vim.api.nvim_win_get_cursor(0)[1] - 1,
        frac = (vim.fn.winline() - 1) / math.max(1, vim.api.nvim_win_get_height(0) - 1),
    })
end

-- Trailing throttle: CursorMoved fires per keystroke. A running timer is
-- left alone, so continuous movement still sends once per window; the
-- position is read when the timer fires, so the last one wins. The timer
-- callback runs in a fast event context, so the work is deferred to the
-- main loop.
local function schedule_send()
    if not timer then
        timer = vim.uv.new_timer()
    end
    if timer:is_active() then
        return
    end
    timer:start(THROTTLE_MS, 0, vim.schedule_wrap(send_cursor))
end

--- The last row that fits in the window below `line` at its top, keeping
--- `scrolloff` screen lines free; counted in screen lines, as wrapped rows
--- take several.
local function last_row_in_view(line, scrolloff)
    local room = vim.api.nvim_win_get_height(0) - scrolloff
    local count = vim.api.nvim_buf_line_count(0)
    local used = 0
    local row = line
    while row <= count do
        used = used + vim.api.nvim_win_text_height(0, { start_row = row - 1, end_row = row - 1 }).all
        if used > room then
            break
        end
        row = row + 1
    end
    return math.max(line, row - 1)
end

--- Screen rows that lines `first` to `last` take in the current window;
--- 0 when `last` lies before `first`.
local function rows(first, last)
    if last < first then
        return 0
    end
    return vim.api.nvim_win_text_height(0, { start_row = first - 1, end_row = last - 1 }).all
end

--- The top line that shows `line` on the window's screen row `row`
--- (0-based), as near as whole lines allow, with at least `scrolloff` rows
--- above it unless line 1 is at the top. Never so far down that the window
--- shows past the file's last line.
local function top_for(line, row, scrolloff)
    local top = line
    local above = 0
    while top > 1 do
        local next_rows = rows(top - 1, top - 1)
        if above + next_rows > row and above >= scrolloff then
            break
        end
        above = above + next_rows
        top = top - 1
    end
    -- The top line with the file's last line on the window's bottom row.
    local height = vim.api.nvim_win_get_height(0)
    local last_top = vim.api.nvim_buf_line_count(0)
    local used = rows(last_top, last_top)
    while last_top > 1 and used + rows(last_top - 1, last_top - 1) <= height do
        used = used + rows(last_top - 1, last_top - 1)
        last_top = last_top - 1
    end
    return math.min(top, last_top)
end

--- The top line that shows `line` at `frac` of the window's screen rows,
--- kept `scrolloff` rows off both edges except at the file's start and end.
local function top_at_frac(line, frac, scrolloff)
    local height = vim.api.nvim_win_get_height(0)
    local row = math.floor(math.min(math.max(frac, 0), 1) * (height - 1) + 0.5)
    return top_for(line, math.min(math.max(row, scrolloff), height - 1 - scrolloff), scrolloff)
end

--- The line of the nearest section heading at or above `line`, or nil.
local function heading_above(bufnr, line)
    local found = nil
    for _, entry in ipairs(sections.list(bufnr)) do
        if entry.title and entry.title + 1 <= line and (not found or entry.title + 1 > found) then
            found = entry.title + 1
        end
    end
    return found
end

--- The `place` of a revealLine when it says where to put the line
--- (`{ line, frac }` or `{ line, jump = true }`), else nil.
local function place_of(params)
    local place = params.place
    if type(place) ~= "table" or type(place.line) ~= "number" then
        return nil
    end
    if type(place.frac) ~= "number" and place.jump ~= true then
        return nil
    end
    return place
end

--- Handler of `asciidoc/revealLine` ({ uri, line, cursor, place }, lines
--- 0-based): the reader scrolled the page or jumped in it. With `place`
--- the cursor goes to `place.line`: with `place.frac` the line goes to
--- that height of the window, with `place.jump` the view moves by the jump
--- rule. Without one `line` goes to the top of the window, as for an
--- editor that does not know `place`. Only for the current buffer, and
--- only while its preview is open.
function M.on_reveal_line(err, params)
    if err or type(params) ~= "table" or type(params.line) ~= "number" then
        return
    end
    local bufnr = vim.api.nvim_get_current_buf()
    if params.uri ~= vim.uri_from_bufnr(bufnr) or not following_client(bufnr) then
        return
    end
    local place = place_of(params)
    local line = math.min((place and place.line or params.line) + 1, vim.api.nvim_buf_line_count(bufnr))
    local before = vim.api.nvim_win_get_cursor(0)
    local col = before[1] == line and before[2] or 0
    local scrolloff = math.min(vim.wo.scrolloff, math.floor((vim.api.nvim_win_get_height(0) - 1) / 2))
    local top = vim.fn.line("w0")
    if place and type(place.frac) == "number" then
        -- The reader scrolls: the cursor goes to the line, the line to the
        -- page's height, without a heading snap. Rounding on the page is no
        -- reason to move a cursor that is already there.
        local new_top = top_at_frac(line, place.frac, scrolloff)
        if before[1] == line and math.abs(rows(top, line - 1) - rows(new_top, line - 1)) <= ROW_TOLERANCE then
            return
        end
        vim.fn.winrestview({ topline = new_top, lnum = line, col = col })
        revealed_buf = bufnr
        return
    end
    if place and place.jump == true then
        -- A jump in the page or a slide change: the cursor goes to the
        -- line. Inside the band, and `scrolloff` rows off both edges so
        -- that Vim does not scroll after the cursor, the view stays; else
        -- the section's heading goes to the top if the line then still
        -- lies in the band, else the line to the window's middle.
        local last_row = vim.api.nvim_win_get_height(0) - 1
        local row = rows(top, line - 1)
        local in_view = line >= top and line <= vim.fn.line("w$")
        local in_band = row >= math.max(BAND_TOP * last_row, scrolloff)
            and row <= math.min(BAND_BOTTOM * last_row, last_row - scrolloff)
        if in_view and in_band then
            vim.api.nvim_win_set_cursor(0, { line, col })
        else
            local heading = heading_above(bufnr, line)
            local new_top = top_at_frac(line, 0.5, scrolloff)
            if heading and rows(heading, line - 1) <= BAND_BOTTOM * last_row then
                new_top = top_for(line, rows(heading, line - 1), scrolloff)
            end
            vim.fn.winrestview({ topline = new_top, lnum = line, col = col })
        end
        revealed_buf = bufnr
        return
    end
    if params.cursor == true then
        -- A chapter change, the start or the end of the page: the cursor
        -- goes to the line; the view moves only if it is out of sight.
        if line >= vim.fn.line("w0") and line <= vim.fn.line("w$") then
            vim.api.nvim_win_set_cursor(0, { line, 0 })
        else
            vim.fn.winrestview({ topline = line, lnum = line, col = 0 })
        end
        revealed_buf = bufnr
        return
    end
    if math.abs(vim.fn.line("w0") - line) <= TOLERANCE then
        return
    end
    -- Vim pulls the view back to a cursor outside it, so the cursor moves
    -- first, as little as needed to stay inside the new view.
    local scrolloff = math.min(vim.wo.scrolloff, math.floor((vim.api.nvim_win_get_height(0) - 1) / 2))
    local last = last_row_in_view(line, scrolloff)
    local first = math.min(line == 1 and 1 or line + scrolloff, last)
    local row = math.min(math.max(before[1], first), last)
    vim.fn.winrestview({ topline = line, lnum = row, col = row == before[1] and before[2] or 0 })
    revealed_buf = bufnr
end

local function ensure_autocmds()
    if group then
        return
    end
    vim.lsp.handlers["asciidoc/revealLine"] = M.on_reveal_line
    -- A typed key or a click is the user's; what moves the cursor after it
    -- is reported again. Keys from mappings and animations carry no typed form.
    vim.on_key(function(_, typed)
        if typed and typed ~= "" then
            revealed_buf = nil
        end
    end, vim.api.nvim_create_namespace("AsciidocPreviewKeys"))
    group = vim.api.nvim_create_augroup("AsciidocPreview", { clear = true })
    -- LspAttach: a `root_dir` function attaches the client after BufEnter
    -- (Neovim schedules the start), so entering a new file sends from there.
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "BufEnter", "LspAttach" }, {
        group = group,
        desc = "Tell asciidoc-lsp where the cursor is while a preview is open",
        callback = function(args)
            -- A revealLine never switches the buffer: entering one is the
            -- user's, also without a key (a double-click in the page).
            -- Moves after a reveal are dropped where the send happens.
            if args.event == "BufEnter" then
                revealed_buf = nil
            end
            if following_client(args.buf) then
                schedule_send()
            end
        end,
    })
end

local MODES = { "document", "part" }
local DEBUG_ACTIONS = { "on", "off", "show" }
local TOC_MODES = { "auto", "off", "left", "right" }

local function starting_with(arg_lead, words)
    return vim.tbl_filter(function(word)
        return vim.startswith(word, arg_lead)
    end, words)
end

--- Complete the arguments of :AsciidocPreview: a mode, `debug` or `toc`,
--- and after `debug` its action, after `toc` its value.
function M.complete_args(arg_lead, cmdline)
    local words = vim.split(vim.trim(cmdline), "%s+")
    local done = #words - (arg_lead == "" and 0 or 1)
    if done == 1 then
        return starting_with(arg_lead, vim.list_extend(vim.list_slice(MODES), { "debug", "toc" }))
    end
    if done == 2 and words[2] == "debug" then
        return starting_with(arg_lead, DEBUG_ACTIONS)
    end
    if done == 2 and words[2] == "toc" then
        return starting_with(arg_lead, TOC_MODES)
    end
    return {}
end

--- Open the preview of the current buffer in the browser. `mode` is
--- "document" (default) or "part".
function M.open(mode)
    mode = mode or "document"
    if not vim.tbl_contains(MODES, mode) then
        vim.notify(
            "AsciidocPreview: unknown mode '" .. mode .. "' (expected " .. table.concat(MODES, " or ") .. ")",
            vim.log.levels.ERROR
        )
        return
    end
    local bufnr = vim.api.nvim_get_current_buf()
    local client = vim.lsp.get_clients({ bufnr = bufnr, name = "asciidoc" })[1]
    if not client then
        vim.notify("AsciidocPreview: asciidoc-lsp is not attached to this buffer", vim.log.levels.ERROR)
        return
    end
    client:request("workspace/executeCommand", {
        command = "asciidoc.preview.open",
        arguments = { vim.uri_from_bufnr(bufnr), { mode = mode } },
    }, function(err, result)
        if err then
            vim.notify("AsciidocPreview: " .. err.message, vim.log.levels.ERROR)
            return
        end
        if type(result) ~= "table" or type(result.url) ~= "string" then
            vim.notify("AsciidocPreview: asciidoc-lsp returned no preview URL", vim.log.levels.ERROR)
            return
        end
        local _, open_err = vim.ui.open(result.url)
        if open_err then
            vim.notify("AsciidocPreview: " .. open_err .. " (" .. result.url .. ")", vim.log.levels.ERROR)
            return
        end
        open_clients[client.id] = true
        ensure_autocmds()
        send_cursor()
    end, bufnr)
end

-- JSON null arrives as vim.NIL, which Lua counts as true.
local function value(field)
    if field == vim.NIL then
        return nil
    end
    return field
end

local function cell(field)
    field = value(field)
    if field == nil then
        return ""
    end
    return (tostring(field):gsub("|", "\\|"))
end

local function place(file, line)
    if value(file) == nil then
        return ""
    end
    local text = vim.fs.basename(file)
    if value(line) ~= nil then
        text = text .. ":" .. tostring(line)
    end
    return cell(text)
end

local function anchor_cell(anchor)
    anchor = value(anchor)
    if anchor == nil then
        return ""
    end
    return cell(tostring(value(anchor.line)) .. "@" .. tostring(value(anchor.y)) .. " " .. tostring(value(anchor.what)))
end

local function scroll_cell(report)
    if report.kind == "scroll" then
        return cell(report.scrollY)
    end
    if value(report.skipped) ~= nil then
        return cell(report.scrollBefore)
    end
    return cell(report.scrollBefore) .. "→" .. cell(report.scrollAfter)
end

--- A scroll report's `place` for its note: the line with its fraction
--- or as a jump; "" without one.
local function place_note(placed)
    placed = value(placed)
    if type(placed) ~= "table" then
        return ""
    end
    local how = ""
    if value(placed.jump) then
        how = " jump"
    elseif value(placed.frac) ~= nil then
        how = " frac " .. cell(placed.frac)
    end
    return ", place " .. cell(placed.line) .. how
end

local function note_cell(report)
    if report.kind == "html" then
        return value(report.following) and "following" or ("keep line " .. cell(report.keepLine))
    end
    if report.kind == "scroll" then
        return (value(report.cursor) and "to editor, with cursor" or "to editor") .. place_note(report.place)
    end
    if value(report.skipped) ~= nil then
        return "skipped: " .. cell(report.skipped)
    end
    -- The first follow after the page opened, placed like a jump.
    if report.kind == "reveal" and value(report.opening) then
        return "opening"
    end
    return ""
end

local function report_cells(report)
    local src = ""
    if report.kind == "reveal" then
        src = value(report.src) == nil and "main" or cell(report.src)
    end
    return {
        cell(report.kind),
        place(report.file, report.line),
        src,
        anchor_cell(report.prev),
        anchor_cell(report.next),
        cell(report.target),
        cell(report.action),
        scroll_cell(report),
        cell(report.viewport),
        note_cell(report),
    }
end

local function row(cells)
    local text = "| " .. table.concat(cells, " | ") .. " |"
    return (text:gsub("  +", " "))
end

--- The debug log (`{enabled, pairs}` from asciidoc.preview.debug show) as
--- a markdown table: per cursor event the line the server sent and, beside
--- it, each report of the page on it, with the file and line the page
--- worked with (`page`).
function M.debug_table(log)
    local lines = {
        "# Preview scroll debug (" .. (value(log.enabled) and "on" or "off") .. ")",
        "",
        "| seq | sent | kind | page | src | prev | next | target | action | scrollY | viewport | note |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|",
    }
    for _, pair in ipairs(value(log.pairs) or {}) do
        local sent = "(unpaired)"
        if value(pair.sent) ~= nil then
            sent = place(pair.sent.file, pair.sent.line)
        end
        if #pair.page == 0 then
            table.insert(lines, row({ cell(pair.seq), sent, "–", "", "", "", "", "", "", "", "", "no report" }))
        end
        for i, report in ipairs(pair.page) do
            local head = i == 1 and { cell(pair.seq), sent } or { "", "" }
            table.insert(lines, row(vim.list_extend(head, report_cells(report))))
        end
    end
    return lines
end

local function show_table(log)
    if type(log) ~= "table" then
        vim.notify("AsciidocPreview: asciidoc-lsp returned no debug log", vim.log.levels.ERROR)
        return
    end
    vim.cmd("botright new")
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, M.debug_table(log))
    vim.bo[buf].modifiable = false
    vim.bo[buf].filetype = "markdown"
end

--- :AsciidocPreview debug on|off|show: switch the preview's scroll-sync
--- debug log on the server, or show it in a split.
function M.debug(action)
    if not vim.tbl_contains(DEBUG_ACTIONS, action) then
        vim.notify(
            "AsciidocPreview debug: expected " .. table.concat(DEBUG_ACTIONS, ", ") .. ", got '" .. tostring(action) .. "'",
            vim.log.levels.ERROR
        )
        return
    end
    local bufnr = vim.api.nvim_get_current_buf()
    local client = vim.lsp.get_clients({ bufnr = bufnr, name = "asciidoc" })[1]
    if not client then
        vim.notify("AsciidocPreview: asciidoc-lsp is not attached to this buffer", vim.log.levels.ERROR)
        return
    end
    client:request("workspace/executeCommand", {
        command = "asciidoc.preview.debug",
        arguments = { action },
    }, function(err, result)
        if err then
            vim.notify("AsciidocPreview: " .. err.message, vim.log.levels.ERROR)
            return
        end
        if action == "show" then
            show_table(result)
        else
            vim.notify("AsciidocPreview: debug " .. action, vim.log.levels.INFO)
        end
    end, bufnr)
end

--- :AsciidocPreview toc auto|off|left|right: set the preview's TOC on the
--- server, for every page of the preview.
function M.toc(mode)
    if not vim.tbl_contains(TOC_MODES, mode) then
        vim.notify(
            "AsciidocPreview toc: expected " .. table.concat(TOC_MODES, ", ") .. ", got '" .. tostring(mode) .. "'",
            vim.log.levels.ERROR
        )
        return
    end
    local bufnr = vim.api.nvim_get_current_buf()
    local client = vim.lsp.get_clients({ bufnr = bufnr, name = "asciidoc" })[1]
    if not client then
        vim.notify("AsciidocPreview: asciidoc-lsp is not attached to this buffer", vim.log.levels.ERROR)
        return
    end
    client:request("workspace/executeCommand", {
        command = "asciidoc.preview.toc",
        arguments = { mode },
    }, function(err)
        if err then
            vim.notify("AsciidocPreview: " .. err.message, vim.log.levels.ERROR)
            return
        end
        vim.notify("AsciidocPreview: toc " .. mode, vim.log.levels.INFO)
    end, bufnr)
end

--- Stop telling the server where the cursor is. The page stays as it is.
function M.stop()
    local bufnr = vim.api.nvim_get_current_buf()
    local client = following_client(bufnr)
    if not client then
        vim.notify("AsciidocPreviewStop: no preview is following this buffer", vim.log.levels.INFO)
        return
    end
    open_clients[client.id] = nil
    -- Clients that stopped while following (e.g. after :LspRestart) no
    -- longer count, or the autocmds would never go away.
    for id in pairs(open_clients) do
        local other = vim.lsp.get_client_by_id(id)
        if not other or other:is_stopped() then
            open_clients[id] = nil
        end
    end
    if next(open_clients) then
        return
    end
    if group then
        vim.api.nvim_del_augroup_by_id(group)
        group = nil
    end
    if timer then
        timer:stop()
        timer:close()
        timer = nil
    end
end

return M

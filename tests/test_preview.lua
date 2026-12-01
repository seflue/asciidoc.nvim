local helpers = require("helpers")
local expect = MiniTest.expect

local child = helpers.new_child()

local T = MiniTest.new_set({
    hooks = {
        pre_case = child.setup,
        post_once = child.stop,
    },
})

-- Record every cursorMoved the client sends and keep the browser closed.
local function stub_client()
    child.lua([[
        _G.opened = {}
        _G.open_fails = false
        vim.ui.open = function(url)
            table.insert(_G.opened, url)
            if _G.open_fails then
                return nil, "no browser"
            end
            return {}, nil
        end
        _G.moved = {}
        _G.requests = {}
        local client = vim.lsp.get_clients({ bufnr = 0, name = "asciidoc" })[1]
        local notify = client.notify
        client.notify = function(self, method, params)
            if method == "asciidoc/cursorMoved" then
                table.insert(_G.moved, params)
            end
            return notify(self, method, params)
        end
        local request = client.request
        client.request = function(self, method, params, ...)
            if method == "workspace/executeCommand" then
                table.insert(_G.requests, params)
            end
            return request(self, method, params, ...)
        end
    ]])
end

-- Wait until the stubbed vim.ui.open has been called.
local function wait_opened()
    expect.equality(child.lua_get("vim.wait(10000, function() return #_G.opened > 0 end, 20)"), true)
end

T["sends no cursor position before the preview is open"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.api.nvim_win_set_cursor(0, { 3, 0 })
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["sends while the cursor keeps moving"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    child.lua("vim.wait(300)")
    -- Move every 30 ms for 450 ms; a debounce would send nothing until the end.
    child.lua([[
        _G.moved = {}
        _G.sent_during = 0
        for i = 1, 15 do
            vim.api.nvim_win_set_cursor(0, { (i % 3) + 1, 0 })
            vim.api.nvim_exec_autocmds("CursorMoved", {})
            vim.wait(30)
        end
        _G.sent_during = #_G.moved
    ]])
    expect.equality(child.lua_get("_G.sent_during > 0"), true)
end

T["opens the URL and then follows the cursor"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    expect.equality(child.lua_get("_G.opened[1]:match('^http://127%.0%.0%.1:%d+/') ~= nil"), true)
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    child.api.nvim_win_set_cursor(0, { 3, 0 })
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(500, function() return #_G.moved > 0 end, 20)")
    local last = child.lua_get("_G.moved[#_G.moved]")
    expect.equality(last.line, 2)
    expect.equality(last.uri, child.lua_get("vim.uri_from_bufnr(0)"))
end

T["follows a switch to another buffer"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    helpers.edit_with_lsp(child, "tests/fixtures/sections.adoc")
    local uri = child.lua_get("vim.uri_from_bufnr(0)")
    child.lua("vim.wait(500, function() return #_G.moved > 0 end, 20)")
    local last = child.lua_get("_G.moved[#_G.moved]")
    expect.equality(last ~= vim.NIL and last.uri, uri)
end

T["asks for the whole document by default"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    expect.equality(child.lua_get("_G.requests[1].arguments[2].mode"), "document")
end

T["passes the part argument as mode"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview part")
    wait_opened()
    expect.equality(child.lua_get("_G.requests[1].arguments[2].mode"), "part")
    expect.equality(child.lua_get("_G.requests[1].arguments[1]"), child.lua_get("vim.uri_from_bufnr(0)"))
end

T["rejects an unknown mode without sending"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.lua([[
        _G.notified = {}
        vim.notify = function(msg, level) table.insert(_G.notified, { msg, level }) end
    ]])
    child.cmd("AsciidocPreview bogus")
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.requests"), 0)
    expect.equality(child.lua_get("_G.notified[1][2]"), child.lua_get("vim.log.levels.ERROR"))
end

T["stops sending after AsciidocPreviewStop"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    child.api.nvim_win_set_cursor(0, { 3, 0 })
    child.cmd("doautocmd CursorMoved")
    expect.equality(child.lua_get("vim.wait(500, function() return #_G.moved > 0 end, 20)"), true)
    child.cmd("AsciidocPreviewStop")
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    child.api.nvim_win_set_cursor(0, { 1, 0 })
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["follows again when the preview is reopened after a stop"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    -- Start the throttle timer, so the stop closes one and the reopen needs a new one.
    child.api.nvim_win_set_cursor(0, { 2, 0 })
    child.cmd("doautocmd CursorMoved")
    child.cmd("AsciidocPreviewStop")
    expect.equality(child.lua_get("vim.fn.exists('#AsciidocPreview')"), 0)
    child.lua("_G.opened = {}")
    child.cmd("AsciidocPreview")
    wait_opened()
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    child.api.nvim_win_set_cursor(0, { 3, 0 })
    child.cmd("doautocmd CursorMoved")
    expect.equality(child.lua_get("vim.wait(500, function() return #_G.moved > 0 end, 20)"), true)
end

T["a stop after a client restart removes the autocmds"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    -- The first client goes away while its preview is open.
    child.lua([[
        local old = vim.lsp.get_clients({ bufnr = 0, name = "asciidoc" })[1]
        old:stop(true)
        vim.wait(5000, function() return old:is_stopped() end, 20)
    ]])
    child.cmd("bwipeout!")
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    child.cmd("AsciidocPreviewStop")
    expect.equality(child.lua_get("vim.fn.exists('#AsciidocPreview')"), 0)
end

T["does not follow when the browser fails to open"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.lua("_G.open_fails = true")
    child.cmd("AsciidocPreview")
    wait_opened()
    child.lua("vim.wait(300)")
    child.api.nvim_win_set_cursor(0, { 3, 0 })
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["AsciidocPreviewStop without a preview only informs"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    child.lua([[
        _G.notified = {}
        vim.notify = function(msg, level) table.insert(_G.notified, { msg, level }) end
    ]])
    child.cmd("AsciidocPreviewStop")
    expect.equality(child.lua_get("#_G.notified"), 1)
    expect.equality(child.lua_get("_G.notified[1][2]"), child.lua_get("vim.log.levels.INFO"))
end

-- Open the preview on a 200-line buffer, cursor and view on line 1.
local function open_long_buffer()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.lua([[
        local lines = {}
        for i = 1, 200 do lines[i] = "Line " .. i end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        vim.fn.winrestview({ topline = 1 })
    ]])
    child.cmd("AsciidocPreview")
    wait_opened()
    child.lua("vim.wait(300)")
end

-- Deliver asciidoc/revealLine with `params` from the buffer's client, as the
-- server sends it, the current buffer's URI unless `params` names one; the
-- fields named in `nulls` arrive as JSON null (vim.NIL).
local function deliver(params, nulls)
    child.lua(
        [[
        local params, nulls = ...
        params.uri = params.uri or vim.uri_from_bufnr(0)
        for _, name in ipairs(nulls) do
            params[name] = vim.NIL
        end
        local client = vim.lsp.get_clients({ bufnr = 0, name = "asciidoc" })[1]
        local handler = client.handlers["asciidoc/revealLine"] or vim.lsp.handlers["asciidoc/revealLine"]
        handler(nil, params, { client_id = client.id, method = "asciidoc/revealLine" })
    ]],
        { params, nulls or {} }
    )
end

-- Deliver asciidoc/revealLine for `uri`, as the server sends it.
local function reveal(uri, line, cursor)
    deliver({ uri = uri, line = line, cursor = cursor == true })
end

-- Deliver asciidoc/revealLine with a `place` on `line` and the `fields`
-- (frac, jump) in it; the message's own `line` is the same.
local function reveal_with(line, fields)
    deliver({ line = line, cursor = false, place = vim.tbl_extend("force", { line = line }, fields) })
end

-- Keep the preview's throttle timer as _G.send_timer when the plugin creates
-- it; call before the preview opens.
local function capture_send_timer()
    child.lua([[
        local new_timer = vim.uv.new_timer
        vim.uv.new_timer = function()
            local timer = new_timer()
            if debug.getinfo(2, "S").source:match("asciidoc/preview%.lua$") then
                _G.send_timer = timer
            end
            return timer
        end
    ]])
end

-- Wait until a pending cursor send has fired and run, without a fixed delay:
-- the timer stops, then whatever it scheduled runs before a later callback.
local function settle_send()
    child.lua([[
        vim.wait(5000, function() return _G.send_timer ~= nil and not _G.send_timer:is_active() end, 5)
        local done = false
        vim.schedule(function() done = true end)
        vim.wait(5000, function() return done end, 5)
    ]])
end

-- The window's top line and the cursor.
local function view()
    return child.lua_get("{ vim.fn.line('w0'), vim.api.nvim_win_get_cursor(0) }")
end

T["revealLine puts the line at the top of the window"] = function()
    open_long_buffer()
    -- LSP line 99 is buffer line 100.
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 99)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 100)
end

T["revealLine for another file changes nothing"] = function()
    open_long_buffer()
    reveal(vim.uri_from_fname("/elsewhere/other.adoc"), 99)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 1)
    expect.equality(child.lua_get("vim.api.nvim_win_get_cursor(0)[1]"), 1)
end

T["revealLine does not scroll when the line is already at the top"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 60, 0 }); vim.fn.winrestview({ topline = 50 })")
    local uri = child.lua_get("vim.uri_from_bufnr(0)")
    -- Buffer lines 50 and 51: the page's rounding, not a move.
    reveal(uri, 49)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 50)
    reveal(uri, 50)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 50)
end

T["revealLine is ignored while no preview follows the buffer"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    child.lua([[
        local lines = {}
        for i = 1, 200 do lines[i] = "Line " .. i end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        require("asciidoc.preview")
    ]])
    child.lua(
        "require('asciidoc.preview').on_reveal_line(nil, { uri = ..., line = 99 })",
        { child.lua_get("vim.uri_from_bufnr(0)") }
    )
    expect.equality(child.lua_get("vim.fn.line('w0')"), 1)
end

T["revealLine with cursor puts the cursor on a line that is already in view"] = function()
    open_long_buffer()
    -- The window shows line 1 on: the view has nothing to do.
    child.lua("vim.api.nvim_win_set_cursor(0, { 3, 2 })")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 9, true)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 1)
    expect.equality(child.lua_get("vim.api.nvim_win_get_cursor(0)"), { 10, 0 })
end

T["revealLine with cursor puts a line out of view at the top, with the cursor"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 150, 4 }); vim.fn.winrestview({ topline = 140 })")
    -- Let the setup's own cursor report go out first.
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 0, true)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 1)
    expect.equality(child.lua_get("vim.api.nvim_win_get_cursor(0)"), { 1, 0 })
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["revealLine with cursor past the end of the file goes to its last line"] = function()
    open_long_buffer()
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 2147483646, true)
    local last = child.lua_get("vim.api.nvim_buf_line_count(0)")
    expect.equality(child.lua_get("vim.api.nvim_win_get_cursor(0)"), { last, 0 })
end

T["revealLine without cursor leaves a cursor in the new view where it is"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 15, 2 })")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 9)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 10)
    expect.equality(child.lua_get("vim.api.nvim_win_get_cursor(0)"), { 15, 2 })
end

T["the cursor move a revealLine forces is not sent back"] = function()
    open_long_buffer()
    child.lua("_G.moved = {}")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 99)
    -- The cursor had to follow the view.
    expect.equality(child.lua_get("vim.api.nvim_win_get_cursor(0)[1] >= 100"), true)
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["the cursor steps of an animated revealLine are not sent back"] = function()
    -- Animated scrolling (mini.animate) walks the cursor from where it was
    -- to where revealLine put it, one CursorMoved per step, and takes
    -- longer than the echo window.
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 150, 0 }); vim.fn.winrestview({ topline = 140 })")
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    child.lua("_G.moved = {}")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 99)
    local target = child.lua_get("vim.api.nvim_win_get_cursor(0)[1]")
    -- Steps past the start, as overlapping animations produce them, and
    -- long after the reveal: no key was typed, so none is the user's.
    for _, row in ipairs({ 148, 160, 132, target + 2, target - 3, target }) do
        child.lua("vim.api.nvim_win_set_cursor(0, { ... , 0 })", { row })
        child.cmd("doautocmd CursorMoved")
        child.lua("vim.wait(120)")
    end
    child.lua("vim.wait(300)")
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["revealLine puts the line at the top of the window also with wrapped lines"] = function()
    open_long_buffer()
    child.lua([[
        local lines = {}
        for i = 1, 200 do lines[i] = "Line " .. i .. " " .. string.rep("word ", 60) end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.wo.wrap = true
        vim.api.nvim_win_set_cursor(0, { 150, 0 })
    ]])
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 9)
    expect.equality(child.lua_get("vim.fn.line('w0')"), 10)
end

T["a cursor move of the user right after a revealLine is sent, also on the reveal's way"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 150, 0 }); vim.fn.winrestview({ topline = 140 })")
    child.cmd("doautocmd CursorMoved")
    child.lua("vim.wait(300)")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 99)
    child.cmd("doautocmd CursorMoved")
    child.lua("_G.moved = {}")
    -- Typed at once, to a row between where the cursor was and where it went.
    child.type_keys("130G")
    expect.equality(child.lua_get("vim.wait(500, function() return #_G.moved > 0 end, 20)"), true)
    expect.equality(child.lua_get("_G.moved[#_G.moved].line"), 129)
end

T["entering another buffer after a revealLine is reported without a typed key"] = function()
    -- A double-click in the page opens a file by window/showDocument, which
    -- types nothing; going back to the revealed buffer must be reported.
    open_long_buffer()
    local uri = child.lua_get("vim.uri_from_bufnr(0)")
    reveal(uri, 99)
    child.lua("_G.revealed = vim.api.nvim_get_current_buf()")
    child.lua("vim.cmd.enew(); vim.wait(200)")
    child.lua("_G.moved = {}")
    child.lua("vim.api.nvim_set_current_buf(_G.revealed)")
    expect.equality(child.lua_get("vim.wait(500, function() return #_G.moved > 0 end, 20)"), true)
    expect.equality(child.lua_get("_G.moved[#_G.moved].uri"), uri)
end

T["a cursor report still pending when a revealLine arrives does not send the forced cursor"] = function()
    open_long_buffer()
    child.lua("_G.moved = {}")
    -- The user's G starts the send throttle; the reveal lands before it fires.
    child.type_keys("G")
    reveal(child.lua_get("vim.uri_from_bufnr(0)"), 49, true)
    child.lua("vim.wait(300)")
    local lines = child.lua_get("vim.tbl_map(function(m) return m.line end, _G.moved)")
    expect.equality(vim.tbl_contains(lines, 49), false)
end

T["revealLine with frac puts the cursor on the line at that height of the window"] = function()
    open_long_buffer()
    -- Row 10 of the rows 0 to 21: buffer line 100 with 90 at the top.
    reveal_with(99, { frac = 10 / 21 })
    expect.equality(view(), { 90, { 100, 0 } })
end

T["revealLine with frac shows the file's first line at the top near the start"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 150, 0 }); vim.fn.winrestview({ topline = 140 })")
    reveal_with(2, { frac = 0.5 })
    expect.equality(view(), { 1, { 3, 0 } })
end

T["revealLine with frac does not show past the file's end"] = function()
    open_long_buffer()
    reveal_with(199, { frac = 1 })
    expect.equality(view(), { 179, { 200, 0 } })
    reveal_with(194, { frac = 0.1 })
    expect.equality(view(), { 179, { 195, 0 } })
end

T["revealLine with frac counts wrapped rows"] = function()
    open_long_buffer()
    child.lua([[
        vim.wo.wrap = true
        local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
        -- Lines 95 to 99 take three screen rows each in 80 columns.
        for i = 95, 99 do lines[i] = string.rep("word ", 40) end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
    ]])
    reveal_with(99, { frac = 15 / 21 })
    expect.equality(view(), { 95, { 100, 0 } })
end

T["revealLine with frac keeps scrolloff away from the window's edges"] = function()
    open_long_buffer()
    child.lua("vim.wo.scrolloff = 5")
    reveal_with(99, { frac = 0 })
    expect.equality(view(), { 95, { 100, 0 } })
    reveal_with(119, { frac = 1 })
    expect.equality(view(), { 104, { 120, 0 } })
    -- At the start and the end of the file the line reaches the edge.
    reveal_with(0, { frac = 0 })
    expect.equality(view(), { 1, { 1, 0 } })
    reveal_with(199, { frac = 1 })
    expect.equality(view(), { 179, { 200, 0 } })
end

T["revealLine with frac does nothing within one row of the line's height"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 100, 3 }); vim.fn.winrestview({ topline = 90, lnum = 100, col = 3 })")
    reveal_with(99, { frac = 11 / 21 })
    expect.equality(view(), { 90, { 100, 3 } })
    reveal_with(99, { frac = 12 / 21 })
    expect.equality(view(), { 88, { 100, 3 } })
end

T["the cursor move a revealLine with frac forces is not sent back"] = function()
    capture_send_timer()
    open_long_buffer()
    child.lua("_G.moved = {}")
    reveal_with(99, { frac = 0.5 })
    child.cmd("doautocmd CursorMoved")
    settle_send()
    expect.equality(child.lua_get("#_G.moved"), 0)
end

-- Open the preview on a 200-line buffer whose `headings` (line → text)
-- start sections; every other line is a paragraph line `Line N`.
local function open_sectioned_buffer(headings)
    open_long_buffer()
    child.lua(
        [[
        local headings = ...
        local lines = {}
        for i = 1, 200 do lines[i] = "Line " .. i end
        for lnum, text in pairs(headings) do
            lines[tonumber(lnum)] = text
            if tonumber(lnum) > 1 then lines[tonumber(lnum) - 1] = "" end
        end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        -- Closed section folds would hide the lines.
        vim.wo.foldenable = false
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        vim.fn.winrestview({ topline = 1 })
    ]],
        { headings }
    )
end

local DOCUMENT = { ["1"] = "= Document", ["40"] = "== First", ["100"] = "== Second", ["150"] = "=== Deeper" }
local DECK = { ["1"] = "= Deck", ["30"] = "== Slide one", ["60"] = "== Slide two", ["120"] = "== Slide three" }

T["revealLine with jump only moves the cursor when the line is inside the band"] = function()
    open_sectioned_buffer(DOCUMENT)
    child.lua("vim.fn.winrestview({ topline = 90, lnum = 92, col = 0 })")
    -- Row 10 of the rows 0 to 21; the band holds the rows 4 to 17.
    deliver({ line = 99, cursor = true, place = { line = 99, jump = true } })
    expect.equality(view(), { 90, { 100, 0 } })
end

T["revealLine with jump puts the section's heading at the top when the line fits below it"] = function()
    open_sectioned_buffer(DOCUMENT)
    reveal_with(109, { jump = true })
    expect.equality(view(), { 100, { 110, 0 } })
    -- Row 17 below the heading is still inside the band.
    reveal_with(166, { jump = true })
    expect.equality(view(), { 150, { 167, 0 } })
end

T["revealLine with jump centres a line far below its heading"] = function()
    open_sectioned_buffer(DOCUMENT)
    reveal_with(129, { jump = true })
    expect.equality(view(), { 119, { 130, 0 } })
    -- In view but above the band: a jump all the same.
    reveal_with(119, { jump = true })
    expect.equality(view(), { 109, { 120, 0 } })
end

T["revealLine with jump moves the view when the line is inside the band but within scrolloff"] = function()
    open_sectioned_buffer(DOCUMENT)
    child.lua("vim.wo.scrolloff = 8; vim.fn.winrestview({ topline = 90, lnum = 98, col = 0 })")
    -- Row 5 is inside the band but 8 rows of scrolloff keep the rows 8 to
    -- 13 only: centred, as the heading at 40 lies too far above.
    reveal_with(94, { jump = true })
    expect.equality(view(), { 84, { 95, 0 } })
    -- Row 16 below the top line 90: the heading at 100 fits above it, kept
    -- 8 rows of scrolloff above the line.
    child.lua("vim.fn.winrestview({ topline = 90, lnum = 98, col = 0 })")
    reveal_with(105, { jump = true })
    expect.equality(view(), { 98, { 106, 0 } })
end

T["revealLine with jump does not show past the file's end"] = function()
    open_sectioned_buffer(DOCUMENT)
    reveal_with(194, { jump = true })
    expect.equality(view(), { 179, { 195, 0 } })
end

T["revealLine with jump follows a deck's slides and fragments"] = function()
    open_sectioned_buffer(DECK)
    -- A slide: its heading at the top.
    reveal_with(59, { jump = true })
    expect.equality(view(), { 60, { 60, 0 } })
    -- A fragment inside the band: the view stays.
    reveal_with(69, { jump = true })
    expect.equality(view(), { 60, { 70, 0 } })
    reveal_with(75, { jump = true })
    expect.equality(view(), { 60, { 76, 0 } })
    -- A fragment far down a long slide: centred.
    reveal_with(99, { jump = true })
    expect.equality(view(), { 89, { 100, 0 } })
end

T["the cursor move a revealLine with jump forces is not sent back"] = function()
    capture_send_timer()
    open_sectioned_buffer(DOCUMENT)
    child.lua("_G.moved = {}")
    reveal_with(129, { jump = true })
    child.cmd("doautocmd CursorMoved")
    settle_send()
    expect.equality(child.lua_get("#_G.moved"), 0)
end

T["revealLine places place's line, not the message's line"] = function()
    open_sectioned_buffer(DOCUMENT)
    -- The message's line is where an editor that puts it at the top shows it.
    deliver({ line = 9, cursor = true, place = { line = 99, frac = 10 / 21 } })
    expect.equality(view(), { 90, { 100, 0 } })
    deliver({ line = 0, cursor = true, place = { line = 109, jump = true } })
    expect.equality(view(), { 100, { 110, 0 } })
end

T["revealLine without a place keeps putting the line at the top"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 15, 2 })")
    -- JSON null arrives as vim.NIL: as good as absent.
    deliver({ line = 9, cursor = false }, { "place" })
    expect.equality(view(), { 10, { 15, 2 } })
    deliver({ line = 119, cursor = true })
    expect.equality(view(), { 120, { 120, 0 } })
end

T["revealLine ignores frac and jump beside line, and a place without its fields"] = function()
    open_long_buffer()
    child.lua("vim.api.nvim_win_set_cursor(0, { 15, 2 })")
    deliver({ line = 9, cursor = false, frac = 0.5, jump = true })
    expect.equality(view(), { 10, { 15, 2 } })
    deliver({ line = 39, cursor = false, place = { frac = 0.5 } })
    expect.equality(view(), { 40, { 40, 0 } })
    deliver({ line = 69, cursor = false, place = { line = 99 } })
    expect.equality(view(), { 70, { 70, 0 } })
end

T["cursorMoved sends the cursor's screen row as a fraction of the window"] = function()
    capture_send_timer()
    open_long_buffer()
    expect.equality(child.lua_get("vim.api.nvim_win_get_height(0)"), 22)
    local function sent_at(lnum, topline)
        child.lua("vim.api.nvim_win_set_cursor(0, { ..., 0 }); vim.fn.winrestview({ topline = select(2, ...) })", { lnum, topline })
        child.lua("_G.moved = {}")
        child.cmd("doautocmd CursorMoved")
        settle_send()
        expect.equality(child.lua_get("#_G.moved > 0"), true)
        return child.lua_get("_G.moved[#_G.moved]")
    end
    expect.equality(sent_at(50, 50).frac, 0)
    expect.equality(sent_at(71, 50).frac, 1)
    -- Row 8 of the rows 0 to 21.
    local middle = sent_at(58, 50)
    expect.equality(middle.line, 57)
    expect.equality(math.abs(middle.frac - 8 / 21) < 1e-9, true)
end

T["cursorMoved counts wrapped rows for the fraction"] = function()
    capture_send_timer()
    open_long_buffer()
    child.lua([[
        vim.wo.wrap = true
        local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
        -- Lines 1 and 2 take three screen rows each in 80 columns.
        lines[1] = string.rep("word ", 40)
        lines[2] = string.rep("word ", 40)
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.api.nvim_win_set_cursor(0, { 3, 0 })
        vim.fn.winrestview({ topline = 1 })
    ]])
    expect.equality(child.lua_get("vim.fn.winline()"), 7)
    child.lua("_G.moved = {}")
    child.cmd("doautocmd CursorMoved")
    settle_send()
    expect.equality(child.lua_get("#_G.moved > 0"), true)
    expect.equality(math.abs(child.lua_get("_G.moved[#_G.moved].frac") - 6 / 21) < 1e-9, true)
end

T["completes the modes, debug and its actions"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    expect.equality(child.fn.getcompletion("AsciidocPreview ", "cmdline"), { "document", "part", "debug", "toc" })
    expect.equality(child.fn.getcompletion("AsciidocPreview d", "cmdline"), { "document", "debug" })
    expect.equality(child.fn.getcompletion("AsciidocPreview toc ", "cmdline"), { "auto", "off", "left", "right" })
    expect.equality(child.fn.getcompletion("AsciidocPreview toc l", "cmdline"), { "left" })
    expect.equality(child.fn.getcompletion("AsciidocPreview debug ", "cmdline"), { "on", "off", "show" })
    expect.equality(child.fn.getcompletion("AsciidocPreview debug o", "cmdline"), { "on", "off" })
    expect.equality(child.fn.getcompletion("AsciidocPreview part ", "cmdline"), {})
end

-- Capture notifications instead of showing them.
local function capture_notify()
    child.lua([[
        _G.notified = {}
        vim.notify = function(msg, level) table.insert(_G.notified, { msg, level }) end
    ]])
end

-- Wait until `count` notifications have arrived.
local function wait_notified(count)
    expect.equality(
        child.lua_get("vim.wait(10000, function() return #_G.notified >= " .. count .. " end, 20)"),
        true
    )
end

T["debug on and off switch the server's debug log"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    capture_notify()
    child.cmd("AsciidocPreview debug on")
    wait_notified(1)
    expect.equality(child.lua_get("_G.requests[2]"), { command = "asciidoc.preview.debug", arguments = { "on" } })
    expect.equality(child.lua_get("_G.notified[1]"), { "AsciidocPreview: debug on", child.lua_get("vim.log.levels.INFO") })
    child.cmd("AsciidocPreview debug off")
    wait_notified(2)
    expect.equality(child.lua_get("_G.requests[3].arguments"), { "off" })
    expect.equality(child.lua_get("_G.notified[2][1]"), "AsciidocPreview: debug off")
end

T["debug without an open preview reports the server's error"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    capture_notify()
    child.cmd("AsciidocPreview debug on")
    wait_notified(1)
    expect.equality(child.lua_get("_G.notified[1][2]"), child.lua_get("vim.log.levels.ERROR"))
    expect.equality(child.lua_get("_G.notified[1][1]:find('no preview is open', 1, true) ~= nil"), true)
end

T["debug rejects an unknown action without sending"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    capture_notify()
    child.cmd("AsciidocPreview debug loud")
    child.cmd("AsciidocPreview debug")
    expect.equality(child.lua_get("#_G.requests"), 0)
    expect.equality(child.lua_get("#_G.notified"), 2)
    expect.equality(child.lua_get("_G.notified[2][2]"), child.lua_get("vim.log.levels.ERROR"))
end

T["toc sets the preview's TOC on the server"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    capture_notify()
    child.cmd("AsciidocPreview toc left")
    wait_notified(1)
    expect.equality(child.lua_get("_G.requests[2]"), { command = "asciidoc.preview.toc", arguments = { "left" } })
    expect.equality(child.lua_get("_G.notified[1]"), { "AsciidocPreview: toc left", child.lua_get("vim.log.levels.INFO") })
end

T["toc without an open preview reports the server's error"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    capture_notify()
    child.cmd("AsciidocPreview toc off")
    wait_notified(1)
    expect.equality(child.lua_get("_G.notified[1][2]"), child.lua_get("vim.log.levels.ERROR"))
    expect.equality(child.lua_get("_G.notified[1][1]:find('no preview is open', 1, true) ~= nil"), true)
end

T["toc rejects a missing or unknown value without sending"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    capture_notify()
    child.cmd("AsciidocPreview toc top")
    child.cmd("AsciidocPreview toc")
    expect.equality(child.lua_get("#_G.requests"), 0)
    expect.equality(child.lua_get("#_G.notified"), 2)
    for i = 1, 2 do
        expect.equality(child.lua_get("_G.notified[" .. i .. "][2]"), child.lua_get("vim.log.levels.ERROR"))
        expect.equality(
            child.lua_get("_G.notified[" .. i .. "][1]:find('auto, off, left, right', 1, true) ~= nil"),
            true
        )
    end
end

T["debug show opens the log as a table"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    stub_client()
    child.cmd("AsciidocPreview")
    wait_opened()
    capture_notify()
    child.cmd("AsciidocPreview debug on")
    wait_notified(1)
    child.lua("vim.api.nvim_win_set_cursor(0, { 3, 0 })")
    child.lua("vim.api.nvim_exec_autocmds('CursorMoved', {})")
    expect.equality(
        child.lua_get("vim.wait(10000, function() return #_G.moved > 0 and _G.moved[#_G.moved].line == 2 end, 20)"),
        true
    )
    child.cmd("AsciidocPreview debug show")
    expect.equality(child.lua_get("vim.wait(10000, function() return vim.bo.filetype == 'markdown' end, 20)"), true)
    local lines = child.lua_get("vim.api.nvim_buf_get_lines(0, 0, -1, false)")
    expect.equality(lines[1], "# Preview scroll debug (on)")
    expect.equality(lines[3]:match("^| seq | sent ") ~= nil, true)
    expect.equality(lines[5]:match("^| 1 | basic%.adoc:3 |") ~= nil, true)
end

-- The table rows of a debug log: one per page report, the sent cursor on
-- the first row of each pair only.
T["debug_table renders sent cursor and page reports side by side"] = function()
    local lines = child.lua_get([[require("asciidoc.preview").debug_table({
        enabled = false,
        pairs = {
            { seq = 1, sent = { file = "/b/doc.adoc", line = 1 }, page = {
                { seq = 1, kind = "reveal", file = "/b/doc.adoc", line = 1, src = vim.NIL, skipped = vim.NIL,
                  prev = { line = 1, y = 0, what = "synthetic" },
                  next = { line = 12, y = 4800, what = "paragraph data-line-12" },
                  target = 4800, action = "align", opening = true, scrollBefore = 0, scrollAfter = 4800, viewport = 900 },
                { seq = 1, kind = "html", file = "/b/doc.adoc", following = true, keepLine = vim.NIL,
                  scrollBefore = 4800, scrollAfter = 4800 },
                { seq = 1, kind = "scroll", file = "/b/ch.adoc", line = 7, cursor = false, scrollY = 5000,
                  place = { line = 9, frac = 0.5, jump = false } },
            } },
            { seq = 2, sent = { file = "/b/doc.adoc", line = 5 }, page = {} },
            { seq = 3, sent = vim.NIL, page = {
                { seq = 3, kind = "reveal", file = "/b/x.adoc", line = 2, src = "not-shown", skipped = "not-shown",
                  prev = vim.NIL, next = vim.NIL, target = vim.NIL, action = vim.NIL, opening = false,
                  scrollBefore = 10, scrollAfter = 10, viewport = 900 },
                { seq = 3, kind = "html", file = "/b/doc.adoc", following = vim.NIL, keepLine = vim.NIL,
                  scrollBefore = vim.NIL, scrollAfter = 10 },
                { seq = 3, kind = "scroll", file = "/b/a|b.adoc", line = 4, cursor = vim.NIL, scrollY = 0,
                  place = { line = 4, frac = vim.NIL, jump = true } },
                { seq = 3, kind = "scroll", file = "/b/doc.adoc", line = 1, cursor = true, scrollY = 0, place = vim.NIL },
            } },
        },
    })]])
    expect.equality(lines, {
        "# Preview scroll debug (off)",
        "",
        "| seq | sent | kind | page | src | prev | next | target | action | scrollY | viewport | note |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|",
        "| 1 | doc.adoc:1 | reveal | doc.adoc:1 | main | 1@0 synthetic | 12@4800 paragraph data-line-12 | 4800 | align | 0→4800 | 900 | opening |",
        "| | | html | doc.adoc | | | | | | 4800→4800 | | following |",
        "| | | scroll | ch.adoc:7 | | | | | | 5000 | | to editor, place 9 frac 0.5 |",
        "| 2 | doc.adoc:5 | – | | | | | | | | | no report |",
        "| 3 | (unpaired) | reveal | x.adoc:2 | not-shown | | | | | 10 | 900 | skipped: not-shown |",
        "| | | html | doc.adoc | | | | | | →10 | | keep line |",
        "| | | scroll | a\\|b.adoc:4 | | | | | | 0 | | to editor, place 4 jump |",
        "| | | scroll | doc.adoc:1 | | | | | | 0 | | to editor, with cursor |",
    })
end

T["debug show without a log from the server reports an error"] = function()
    helpers.edit_with_lsp(child, "tests/fixtures/basic.adoc")
    capture_notify()
    child.lua([[
        local client = vim.lsp.get_clients({ bufnr = 0, name = "asciidoc" })[1]
        client.request = function(_, _, _, handler) handler(nil, vim.NIL) return true, 1 end
    ]])
    child.cmd("AsciidocPreview debug show")
    expect.equality(child.lua_get("_G.notified[1][2]"), child.lua_get("vim.log.levels.ERROR"))
    expect.equality(child.lua_get("#vim.api.nvim_list_wins()"), 1)
end

return T

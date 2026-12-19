--
-- Progress formatting and the sync report.
--
-- The sync loop itself needs a device, but these two are pure and both encode
-- requirements that have already gone wrong once:
--
--   progressText must always produce the SAME NUMBER OF LINES. Trapper's
--   fast_refresh repaints only the new widget's rectangle, so a message that
--   shrinks leaves ghost pixels on e-ink. Fixed geometry is what makes the cheap
--   partial refresh safe.
--
--   showSyncReport must never claim success when something failed. Reporting
--   "Sync complete!" over dropped content is how the original bugs stayed hidden.
--

local h = require("spec.helper")
local Sync = h.load_plugin("main")

local function fake_stats(over)
    local s = {
        new = 0, updated = 0, unchanged = 0, failed = 0, truncated = 0, partial = 0,
        page_limited = 0,
        failed_titles = {}, unsupported = {}, cancelled = false,
        tree_limited = {}, duplicates = {}, clashes = {}, excluded = 0,
        moved = 0, deferred = {}, orphans = {},
    }
    for k, v in pairs(over or {}) do s[k] = v end
    return s
end

local function fake_images(over)
    local s = { downloaded = 0, failed = 0, skipped_too_large = 0, bytes = 0 }
    for k, v in pairs(over or {}) do s[k] = v end
    return { getStats = function() return s end }
end

local function report(stats, images)
    h.shown = {}
    Sync:showSyncReport(stats, images or fake_images())
    return h.shown[#h.shown].text
end

--------------------------------------------------------------------------------

-- The old default was the literal Kobo path "/mnt/onboard/notion_sync", which
-- does not exist on a Kindle. Directory creation then fell through to
-- `mkdir -p` and, on a writable rootfs, succeeded -- putting the library
-- somewhere invisible over USB and liable to be wiped by a firmware update.
describe("defaultSaveDir", function()
    local original = h.device.home_dir
    local function with_home(value, fn)
        h.device.home_dir = value
        local ok, err = pcall(fn)
        h.device.home_dir = original
        if not ok then error(err, 0) end
    end

    -- The branch every real user takes, and the reason this change exists.
    it("uses_the_kindle_home_directory", function()
        with_home("/mnt/us", function()
            assert_eq(Sync.defaultSaveDir(), "/mnt/us/notion_sync")
        end)
    end)

    it("uses_the_kobo_home_directory", function()
        with_home("/mnt/onboard", function()
            assert_eq(Sync.defaultSaveDir(), "/mnt/onboard/notion_sync")
        end)
    end)

    -- generic/device.lua sets home_dir = nil, which is what a desktop build looks
    -- like. The path must still be absolute and usable.
    it("falls_back_when_the_device_reports_no_home", function()
        with_home(nil, function()
            local dir = Sync.defaultSaveDir()
            assert_match(dir, "^/")
            assert_match(dir, "notion_sync$")
        end)
    end)

    it("falls_back_on_an_empty_home", function()
        with_home("", function()
            assert_match(Sync.defaultSaveDir(), "notion_sync$")
        end)
    end)

    -- The bug: a Kobo path baked in regardless of the device it runs on.
    it("is_not_hardcoded_to_one_platform", function()
        local kindle, kobo
        with_home("/mnt/us", function() kindle = Sync.defaultSaveDir() end)
        with_home("/mnt/onboard", function() kobo = Sync.defaultSaveDir() end)
        assert_true(kindle ~= kobo, "the default must follow the device")
    end)
end)

-- The Notion integration token is an account credential with read access to every
-- database shared with the integration. This dialog used to render it in clear on a
-- screen that gets read over people's shoulders.
describe("showTokenInput", function()
    local function open(token)
        h.shown = {}
        local s = setmetatable({ notion_token = token }, { __index = Sync })
        s:showTokenInput()
        return h.shown[#h.shown]
    end

    it("masks_the_token_field", function()
        assert_eq(open("secret_abc123").text_type, "password")
    end)

    -- Masking must not make an existing token unrecoverable: it stays pre-filled
    -- so it need not be retyped, and InputText adds its own "Show password"
    -- toggle so the value can still be checked deliberately.
    it("still_prefills_the_existing_token", function()
        assert_eq(open("secret_abc123").input, "secret_abc123")
    end)

    -- Asserts both actions are reachable, not that there are exactly two
    -- buttons: adding a third would be a valid change and must not fail here.
    it("still_offers_cancel_and_save", function()
        local labels = {}
        for _, row in ipairs(open("t").buttons or {}) do
            for _, b in ipairs(row) do labels[#labels + 1] = b.text end
        end
        local joined = table.concat(labels, ",")
        assert_contains(joined, "Save")
        assert_contains(joined, "Cancel")
    end)

    it("opens_with_no_token_set", function()
        assert_eq(open(nil).text_type, "password")
    end)
end)

describe("progressText", function()
    -- The invariant fast_refresh depends on.
    it("always_produces_three_lines", function()
        local cases = {
            { 1, 1, 1, 1, "short", "" },
            { 12, 34, 567, 890, "a much longer page title than fits", "Fetching blocks (12)" },
            { 0, 0, 0, 0, "", "" },
            { 1, 2, 3, 4, "读书笔记 with mixed CJK and latin text", "Image 3/9" },
        }
        for _, c in ipairs(cases) do
            local text = Sync:progressText(c[1], c[2], c[3], c[4], c[5], c[6])
            local _, newlines = text:gsub("\n", "")
            assert_eq(newlines, 2, "expected 3 lines for title " .. tostring(c[5]))
        end
    end)

    it("includes_the_counters", function()
        local text = Sync:progressText(2, 5, 7, 9, "Title", "detail")
        -- A source is a database or a page tree, so the label names neither.
        assert_contains(text, "Source 2/5")
        assert_contains(text, "7/9")
        assert_contains(text, "Title")
        assert_contains(text, "detail")
    end)

    -- A byte-wise :sub() would cut a multi-byte character in half, which renders
    -- as a replacement glyph and could corrupt the message width.
    it("truncates_cjk_without_splitting_a_character", function()
        local long_cjk = string.rep("读", 60)
        local text = Sync:progressText(1, 1, 1, 1, long_cjk, "")
        -- Every byte sequence in the output must still be valid UTF-8.
        local rebuilt = table.concat(h.util.splitToChars(text))
        assert_eq(rebuilt, text, "output contains an invalid UTF-8 sequence")
    end)

    it("pads_short_titles_so_the_geometry_is_stable", function()
        local short = Sync:progressText(1, 1, 1, 1, "ab", "x")
        local longer = Sync:progressText(1, 1, 1, 1, "abcdefgh", "x")
        -- Line 2 holds the title; both must be the same character length.
        local function line2(s) return (select(2, s:match("([^\n]*)\n([^\n]*)"))) end
        assert_eq(#h.util.splitToChars(line2(short)),
            #h.util.splitToChars(line2(longer)),
            "title line length must not vary with title length")
    end)
end)

describe("showSyncReport", function()
    it("says_complete_only_when_nothing_failed", function()
        local text = report(fake_stats { new = 3, unchanged = 7 })
        assert_contains(text, "Sync complete!")
        assert_contains(text, "New: 3")
        assert_contains(text, "Unchanged: 7")
    end)

    -- The regression that mattered: a summary claiming success over lost content.
    it("never_says_complete_when_a_page_failed", function()
        local text = report(fake_stats { new = 1, failed = 2,
            failed_titles = { "Page A", "Page B" } })
        assert_not_contains(text, "Sync complete!")
        assert_contains(text, "2 problem(s)")
        assert_contains(text, "Page A")
    end)

    it("reports_cancellation_distinctly_from_failure", function()
        local text = report(fake_stats { cancelled = true, new = 1 })
        assert_contains(text, "cancelled")
        assert_not_contains(text, "Sync complete!")
        assert_not_contains(text, "problem")
    end)

    it("abbreviates_a_long_failure_list", function()
        local text = report(fake_stats { failed = 5,
            failed_titles = { "A", "B", "C", "D", "E" } })
        assert_contains(text, "+2 more")
    end)

    it("reports_image_outcomes", function()
        local text = report(fake_stats { new = 1 },
            fake_images { downloaded = 4, failed = 1 })
        assert_contains(text, "4 embedded")
        assert_contains(text, "1 failed")
    end)

    it("reports_oversized_images_separately", function()
        local text = report(fake_stats { new = 1 },
            fake_images { downloaded = 1, skipped_too_large = 2 })
        assert_contains(text, "too large")
    end)

    it("omits_the_image_line_when_there_were_none", function()
        assert_not_contains(report(fake_stats { new = 1 }), "Images")
    end)

    -- Content that exists in Notion but was not retrieved must be visible in the
    -- summary, or the page looks complete when it is not.
    it("reports_pages_that_hit_the_request_limit", function()
        local text = report(fake_stats { new = 2, truncated = 1 })
        assert_contains(text, "request limit")
    end)

    it("reports_pages_with_unavailable_nested_content", function()
        local text = report(fake_stats { new = 2, partial = 3 })
        assert_contains(text, "nested content unavailable")
    end)

    it("lists_unsupported_block_types_with_counts", function()
        local text = report(fake_stats { new = 1,
            unsupported = { video = 2, template = 1 } })
        assert_contains(text, "Unsupported blocks:")
        assert_contains(text, "template (1)")
        assert_contains(text, "video (2)")
    end)

    -- A five-second timeout on bad news is the same as no message at all.
    it("stays_on_screen_when_something_went_wrong", function()
        h.shown = {}
        Sync:showSyncReport(fake_stats { failed = 1, failed_titles = { "X" } }, fake_images())
        assert_eq(h.shown[#h.shown].timeout, nil)

        h.shown = {}
        Sync:showSyncReport(fake_stats { new = 1 }, fake_images())
        assert_eq(h.shown[#h.shown].timeout, 5)
    end)
end)

describe("sync_entry", function()
    local function instance(over)
        local o = setmetatable({
            selected_databases = { { id = "db", name = "DB" } },
        }, { __index = Sync })
        for k, v in pairs(over or {}) do o[k] = v end
        return o
    end

    -- There are two entry points (the menu and the Dispatcher action) and a sync
    -- can run for minutes. A second start would reset sync_alive, silently
    -- un-cancelling the first, and both would write the same .part paths.
    it("refuses_to_start_a_second_sync", function()
        h.shown = {}
        local s = instance { sync_running = true }
        s:syncNow()
        assert_eq(#h.shown, 1)
        assert_contains(h.shown[1].text, "already running")
    end)

    it("still_refuses_with_no_databases_selected", function()
        h.shown = {}
        local s = instance { selected_databases = {} }
        s:syncNow()
        assert_contains(h.shown[1].text, "at least one database")
    end)

    -- The Dispatcher action registers event NotionSyncNow; with no handler a
    -- gesture bound to it does nothing at all.
    it("has_a_dispatcher_event_handler", function()
        assert_eq(type(Sync.onNotionSyncNow), "function")
    end)

    it("the_handler_reports_it_consumed_the_event", function()
        local s = instance { sync_running = true }
        assert_true(s:onNotionSyncNow())
    end)
end)

describe("runSync_teardown", function()
    -- Trapper:wrap logs an error and returns WITHOUT clearing its widget, so an
    -- error outside the per-page guard would leave a progress message on screen
    -- forever, produce no report, and leave sync_running stuck true -- blocking
    -- every later sync.
    local function run_with_failing_loop()
        h.shown = {}
        local s = setmetatable({
            selected_databases = {},
            runSyncLoop = function() error("boom") end,
        }, { __index = Sync })
        s:runSync {}
        return s
    end

    it("still_shows_a_report_when_the_loop_throws", function()
        run_with_failing_loop()
        assert_true(#h.shown > 0, "a report must be shown even on a fatal error")
        assert_contains(h.shown[#h.shown].text, "Stopped by an error")
    end)

    it("clears_the_running_flag_so_the_next_sync_is_not_blocked", function()
        local s = run_with_failing_loop()
        assert_false(s.sync_running)
    end)

    it("counts_the_fatal_error_as_a_failure", function()
        run_with_failing_loop()
        local text = h.shown[#h.shown].text
        assert_not_contains(text, "Sync complete!")
    end)

    it("keeps_the_report_on_screen_after_a_fatal_error", function()
        run_with_failing_loop()
        assert_eq(h.shown[#h.shown].timeout, nil)
    end)

    -- The teardown exists to run when things went wrong, so it must not itself
    -- throw. It clears api.should_abort, and a sync can die before an api exists.
    it("survives_a_teardown_with_no_api", function()
        local s = run_with_failing_loop()
        assert_eq(s.api, nil)
    end)

    -- A stale hook left on the api would see sync_alive false from the finished
    -- sync and abort the next network call -- the database picker, with no sync
    -- running at all.
    it("clears_the_retry_abort_hook_even_when_the_loop_throws", function()
        h.shown = {}
        local api = { should_abort = function() return false end }
        local s = setmetatable({
            selected_databases = {},
            api = api,
            runSyncLoop = function() error("boom") end,
        }, { __index = Sync })
        s:runSync {}
        assert_eq(api.should_abort, nil,
            "a stale abort hook would break the next non-sync request")
    end)
end)

describe("tick", function()
    local function fresh()
        h.Trapper.resetRecorder()
        local o = setmetatable({ sync_alive = true, last_tick = nil }, { __index = Sync })
        return o
    end

    it("uses_a_full_refresh_when_forced_and_fast_otherwise", function()
        local s = fresh()
        s:tick("first", true)
        assert_eq(h.Trapper.infos[1].fast, false, "forced tick must not use fast_refresh")
    end)

    -- Throttling is what keeps e-ink repaints down; without it every request
    -- would repaint the screen.
    it("throttles_unforced_ticks_within_the_same_second", function()
        local s = fresh()
        s:tick("a", true)
        local after_forced = #h.Trapper.infos
        s:tick("b", false)
        s:tick("c", false)
        assert_eq(#h.Trapper.infos, after_forced,
            "rapid unforced ticks must not each repaint")
    end)

    it("a_forced_tick_always_displays", function()
        local s = fresh()
        s:tick("a", true)
        s:tick("b", true)
        assert_eq(#h.Trapper.infos, 2)
    end)

    it("latches_cancellation_and_stays_cancelled", function()
        local s = fresh()
        h.Trapper.cancel_after = 1
        assert_false(s:tick("a", true))
        assert_false(s.sync_alive)
        -- Once cancelled it must stop reporting alive even for a forced tick.
        h.Trapper.cancel_after = nil
        assert_false(s:tick("b", true))
    end)

    it("remembers_the_last_text_so_a_retry_wait_can_repaint_it", function()
        local s = fresh()
        s:tick("three lines", true)
        assert_eq(s.last_tick_text, "three lines")
    end)
end)

--------------------------------------------------------------------------------
-- retry abort hook
--------------------------------------------------------------------------------

-- api.lua slices its backoff and calls should_abort between slices. That hook
-- has to go through tick, not read sync_alive directly: Trapper:info is BOTH the
-- repaint and the dismiss check, so a hook that only read the flag would leave
-- the sync interruptible in principle while never noticing the interruption.
describe("retry_abort_hook", function()
    local function wired()
        h.Trapper.resetRecorder()
        local api = { resetRetryBudget = function() end }
        local s = setmetatable({
            api = api,
            selected_databases = {},
        }, { __index = Sync })
        -- runSyncLoop wires the hook before touching the database list, so an
        -- empty list is enough to reach it.
        s:runSyncLoop({}, { failed = 0 }, nil)
        return s, api
    end

    it("is_installed_by_the_sync_loop", function()
        local _, api = wired()
        assert_eq(type(api.should_abort), "function")
    end)

    it("reports_no_abort_while_the_sync_is_alive", function()
        local s, api = wired()
        s.sync_alive = true
        s:tick("progress", true)
        assert_false(api.should_abort())
    end)

    it("reports_abort_once_the_sync_is_cancelled", function()
        local s, api = wired()
        s.sync_alive = false
        assert_true(api.should_abort())
    end)

    -- Before the first tick there is no text to repaint. Ticking with an empty
    -- string would change the widget's shape and ghost on e-ink, so the hook
    -- falls back to reading the flag.
    it("does_not_repaint_before_the_first_tick", function()
        local s, api = wired()
        s.sync_alive = true
        s.last_tick_text = nil
        local before = #h.Trapper.infos
        assert_false(api.should_abort())
        assert_eq(#h.Trapper.infos, before,
            "must not paint a widget with no text to paint")
    end)

    -- The hook goes through tick, so a dismiss during a retry wait is seen and
    -- latches, exactly as it does between pages.
    it("notices_a_dismiss_arriving_during_a_wait", function()
        local s, api = wired()
        s.sync_alive = true
        s:tick("progress", true)
        s.last_tick = nil            -- let the next tick through the throttle
        h.Trapper.cancel_after = 1
        assert_true(api.should_abort())
        assert_false(s.sync_alive, "the cancellation must latch")
        h.Trapper.cancel_after = nil
    end)
end)

--------------------------------------------------------------------------------
-- sources: selected databases, then selected page trees (PLAN.md Phase 3)
--------------------------------------------------------------------------------
--
-- Driven through runSync with a fake workspace, a real in-memory storage and the
-- real page-tree walker, so the paths asserted are the ones the device would
-- get. syncOnePage is replaced by a recorder: what it is handed (dir, filename,
-- root, references) is the contract under test, and building EPUBs is not.

local Storage = h.load_plugin("storage")
local NotionAPI = h.load_plugin("api")

local EDITED = "2026-01-01T00:00:00.000Z"

local function title_props(title)
    return { Name = { type = "title", title = { { plain_text = title } } } }
end

local function page_block(id, title, has_children)
    return { id = id, type = "child_page", child_page = { title = title },
        last_edited_time = EDITED, has_children = has_children }
end

local function db_block(id, title)
    return { id = id, type = "child_database", child_database = { title = title },
        last_edited_time = EDITED, has_children = false }
end

-- world = {
--   databases = { [id] = { { id, title }, ... } }   rows, for getAllPages
--   pages     = { [id] = title }                     roots, for GET /v1/pages
--   children  = { [id] = { block, ... } }            child_page / child_database
--   content   = { [id] = { block, ... } }            other blocks, after children
--   fail_children = { [id] = reason },
--   paged     = { [id] = true }                      listing takes two requests
--   on_get_page = function() end,                    hook, runs before answering
--   truncated = { [db_id] = true },                  getAllPages hit its limit
--   setup     = function(storage) end,               runs before the sync
--   ui        = { document = { file = path } },      a book open in the reader
-- }
local function world_api(world)
    return {
        resetRetryBudget = function() end,
        getPageTitle = NotionAPI.getPageTitle,
        getAllPages = function(_, db_id)
            local rows = (world.databases or {})[db_id]
            if not rows then return false, "object_not_found" end
            local out = {}
            for i, row in ipairs(rows) do
                out[i] = { id = row[1], last_edited_time = EDITED, properties = title_props(row[2]) }
            end
            return true, out, (world.truncated or {})[db_id] or false
        end,
        getPage = function(_, id)
            if world.on_get_page then world.on_get_page() end
            local title = (world.pages or {})[id]
            if not title then return false, "object_not_found" end
            -- Notion answers with its own (dashed, lower-case) form of the id.
            local canonical = (world.canonical or {})[id] or id
            return true, { id = canonical, last_edited_time = EDITED, properties = title_props(title) }
        end,
        getBlockChildren = function(_, id, cursor)
            world.listings = (world.listings or 0) + 1
            world.listed = world.listed or {}
            world.listed[#world.listed + 1] = id
            local reason = (world.fail_children or {})[id]
            if reason then return false, reason end
            -- `content`: a page's other blocks, after its children; the walk
            -- skips them and a chapter renders them.
            local results = {}
            for _, b in ipairs((world.children or {})[id] or {}) do results[#results + 1] = b end
            for _, b in ipairs((world.content or {})[id] or {}) do results[#results + 1] = b end
            -- `paged`: the listing comes in two cursor pages, the first empty.
            if (world.paged or {})[id] and cursor == nil then
                return true, { results = {}, has_more = true, next_cursor = "page2" }
            end
            return true, { results = results, has_more = false }
        end,
    }
end

-- The knowledge-base shape from PLAN.md section 2, small.
local function kb_world()
    return {
        pages = { kb = "KB" },
        children = {
            kb = {
                page_block("p1", "Start here", false),
                page_block("p2", "Foundation", true),
                db_block("db1", "Concepts"),
            },
            p2 = { page_block("p3", "Child", false) },
        },
        databases = { db1 = { { "r1", "Row one" } } },
    }
end

-- Returns the syncOnePage contexts in call order, a map of them by page id, the
-- run's stats and the report text.
local function sync(world, selection, opts)
    h.Trapper.resetRecorder()
    h.shown = {}
    local calls, by_id, stats = {}, {}, nil
    local s = setmetatable({
        api = world_api(world),
        storage = Storage:new("/tmp/notion_sync"),
        selected_databases = selection.databases or {},
        selected_pages = selection.pages or {},
        max_pages_per_database = 200,
        ui = world.ui,
        syncOnePage = function(_, ctx)
            calls[#calls + 1] = ctx
            by_id[ctx.page.id] = ctx
        end,
        showSyncReport = function(self, st, images)
            stats = st
            Sync.showSyncReport(self, st, images)
        end,
    }, { __index = Sync })
    world.syncer = s
    if world.setup then world.setup(s.storage) end
    s:runSync(opts or {})
    return calls, by_id, stats, h.shown[#h.shown].text
end

local function count(list, value)
    local n = 0
    for _, v in ipairs(list) do if v == value then n = n + 1 end end
    return n
end

describe("sync_sources", function()
    it("syncs_selected_databases_before_page_trees", function()
        local world = kb_world()
        world.databases.dbA = { { "a1", "Alpha" } }
        local calls = sync(world, {
            pages = { { id = "kb", name = "KB" } },
            databases = { { id = "dbA", name = "A" } },
        })
        assert_eq(calls[1].page.id, "a1")
        assert_eq(calls[2].page.id, "kb")
    end)

    it("counts_databases_and_trees_as_sources", function()
        local world = kb_world()
        world.databases.dbA = { { "a1", "Alpha" } }
        sync(world, {
            pages = { { id = "kb", name = "KB" } },
            databases = { { id = "dbA", name = "A" } },
        })
        local seen = {}
        for _, info in ipairs(h.Trapper.infos) do seen[#seen + 1] = info.text end
        assert_contains(table.concat(seen, "\n"), "Source 2/2")
    end)

    -- D7: nothing about a directly selected database changes.
    it("keeps_directly_selected_database_paths", function()
        local world = { databases = { dbA = { { "a1", "Alpha" } } } }
        local _, by_id = sync(world, { databases = { { id = "dbA", name = "Reading List" } } })
        assert_eq(by_id.a1.dir, "Reading_List")
        assert_eq(by_id.a1.filename, "Alpha.epub")
        assert_eq(by_id.a1.root, nil)
        assert_eq(by_id.a1.author, "Reading List")
    end)

    it("places_tree_pages_at_their_paths", function()
        local _, by_id = sync(kb_world(), { pages = { { id = "kb", name = "KB" } } })
        local expected = {
            kb = { "KB", "00_KB.epub" },
            p1 = { "KB", "01_Start_here.epub" },
            p2 = { "KB/02_Foundation", "00_Foundation.epub" },
            p3 = { "KB/02_Foundation", "01_Child.epub" },
        }
        for id, want in pairs(expected) do
            assert_true(by_id[id] ~= nil, id .. " was not synced")
            assert_eq(by_id[id].dir, want[1], id .. " dir")
            assert_eq(by_id[id].filename, want[2], id .. " filename")
            assert_eq(by_id[id].root, "kb", id .. " root")
            assert_eq(by_id[id].page.last_edited_time, EDITED, id .. " timestamp")
        end
    end)

    -- A database node goes through the database body, rooted at its folder,
    -- with rows named exactly as a directly selected database's are (D7).
    it("syncs_a_tree_database_into_its_folder", function()
        local _, by_id = sync(kb_world(), { pages = { { id = "kb", name = "KB" } } })
        assert_eq(by_id.r1.dir, "KB/03_Concepts")
        assert_eq(by_id.r1.filename, "Row_one.epub")
        assert_eq(by_id.r1.root, "kb")
        assert_eq(by_id.r1.author, "Concepts")
    end)

    it("hands_tree_pages_references_to_their_children", function()
        local _, by_id = sync(kb_world(), { pages = { { id = "kb", name = "KB" } } })
        assert_eq(by_id.kb.references.p1, "01_Start_here.epub")
        assert_eq(by_id.kb.references.p2, "02_Foundation/")
        assert_eq(by_id.kb.references.db1, "03_Concepts/")
        assert_eq(by_id.p2.references.p3, "01_Child.epub")
    end)

    -- D5: a row's subpages are not synced, so a row must keep placeholders.
    it("gives_database_rows_no_references", function()
        local _, by_id = sync(kb_world(), { pages = { { id = "kb", name = "KB" } } })
        assert_eq(by_id.r1.references, nil)
    end)

    it("tolerates_a_hand_edited_selection_without_an_id", function()
        local calls = sync(kb_world(), { pages = { { name = "broken" }, { id = "kb" } } })
        assert_eq(calls[1].page.id, "kb")
    end)

    it("debug_sync_takes_one_source_and_one_page", function()
        local world = kb_world()
        world.databases.dbA = { { "a1", "Alpha" }, { "a2", "Beta" } }
        local calls = sync(world, {
            pages = { { id = "kb", name = "KB" } },
            databases = { { id = "dbA", name = "A" } },
        }, { max_sources = 1, max_pages = 1 })
        assert_eq(#calls, 1)
        assert_eq(calls[1].page.id, "a1")
    end)
end)

describe("sync_dedupe", function()
    -- D8: the directly selected database claims its rows first and keeps its
    -- own folder (D7); the tree's copy is skipped and reported.
    it("syncs_a_database_in_a_tree_and_selected_directly_once", function()
        local calls, by_id, stats, text = sync(kb_world(), {
            databases = { { id = "db1", name = "Concepts" } },
            pages = { { id = "kb", name = "KB" } },
        })
        local rows = 0
        for _, ctx in ipairs(calls) do if ctx.page.id == "r1" then rows = rows + 1 end end
        assert_eq(rows, 1)
        assert_eq(by_id.r1.dir, "Concepts")
        assert_eq(count(stats.duplicates, "Concepts"), 1)
        assert_contains(text, "Reached twice, synced once: Concepts")
    end)

    -- The skipped copy is not on the device, so the parent must not point at it.
    it("drops_the_reference_to_a_skipped_duplicate", function()
        local _, by_id = sync(kb_world(), {
            databases = { { id = "db1", name = "Concepts" } },
            pages = { { id = "kb", name = "KB" } },
        })
        assert_eq(by_id.kb.references.db1, nil)
        assert_eq(by_id.kb.references.p1, "01_Start_here.epub")
    end)

    -- A second tree rooted inside the first. Its id is written with dashes and
    -- capitals, as a pasted link might be: ids are compared normalised.
    it("syncs_a_page_in_two_trees_once", function()
        local world = kb_world()
        world.pages["P-2"] = "Foundation"
        world.children["P-2"] = world.children.p2
        local calls, _, stats = sync(world, {
            pages = { { id = "kb", name = "KB" }, { id = "P-2", name = "Foundation" } },
        })
        local p3 = 0
        for _, ctx in ipairs(calls) do
            if ctx.page.id == "p3" then
                p3 = p3 + 1
                assert_eq(ctx.dir, "KB/02_Foundation", "first claim wins")
            end
        end
        assert_eq(p3, 1)
        assert_eq(count(stats.duplicates, "Foundation"), 1)
        assert_eq(count(stats.duplicates, "Child"), 1)
        assert_eq(stats.failed, 0, "a duplicate is reported, not a failure")
    end)
end)

describe("sync_root_folder_clash", function()
    -- The root is unprefixed at the top of save_dir, as a database folder is.
    -- FAT32 ignores case, so "kb" and "KB" are one folder.
    it("does_not_sync_a_tree_into_a_database_folder", function()
        local world = kb_world()
        world.databases.dbK = { { "k1", "Kay" } }
        local calls, _, stats, text = sync(world, {
            databases = { { id = "dbK", name = "kb" } },
            pages = { { id = "kb", name = "KB" } },
        })
        for _, ctx in ipairs(calls) do
            assert_true(ctx.root == nil, "no tree page may be synced: " .. ctx.page.id)
        end
        assert_eq(#stats.clashes, 1)
        assert_eq(stats.clashes[1].holder, "kb")
        assert_eq(stats.failed, 1)
        assert_contains(text, "Not synced: KB (folder KB is already used by kb)")
        assert_eq(h.shown[#h.shown].timeout, nil, "a tree left out must stay on screen")
    end)

    it("does_not_sync_two_trees_into_one_folder", function()
        local world = kb_world()
        world.pages.kb2 = "KB"
        local calls, _, stats = sync(world, {
            pages = { { id = "kb", name = "KB" }, { id = "kb2", name = "KB again" } },
        })
        for _, ctx in ipairs(calls) do assert_eq(ctx.root, "kb") end
        assert_eq(stats.clashes[1].name, "KB again")
    end)
end)

describe("sync_walk_reporting", function()
    it("reports_a_tree_whose_root_is_unavailable", function()
        local calls, _, stats, text = sync(kb_world(), { pages = { { id = "gone", name = "Gone" } } })
        assert_eq(#calls, 0)
        assert_eq(stats.failed, 1)
        assert_contains(text, "Failed: Gone")
    end)

    it("reports_a_failed_subtree_and_syncs_the_rest", function()
        local world = kb_world()
        world.fail_children = { p2 = "HTTP 500" }
        local _, by_id, stats, text = sync(world, { pages = { { id = "kb", name = "KB" } } })
        assert_eq(by_id.p2, nil)
        assert_eq(by_id.p3, nil)
        assert_true(by_id.p1 ~= nil, "the rest of the tree still syncs")
        assert_eq(stats.failed, 1)
        assert_contains(text, "Failed: Foundation")
    end)

    it("reports_caps_hit_by_the_walk", function()
        -- Deeper than PageTree.DEFAULT_MAX_DEPTH (4).
        local world = { pages = { kb = "KB" }, children = {} }
        local parent = "kb"
        for depth = 1, 6 do
            local id = "c" .. depth
            world.children[parent] = { page_block(id, "Level " .. depth, true) }
            parent = id
        end
        local _, _, stats, text = sync(world, { pages = { { id = "kb", name = "KB" } } })
        assert_eq(#stats.tree_limited, 1)
        assert_contains(text, "Page tree incomplete: KB (depth limit)")
    end)

    it("reports_excluded_subpages_and_skips_them", function()
        local _, by_id, stats, text = sync(kb_world(), {
            pages = { { id = "kb", name = "KB", excluded = { p1 = true } } },
        })
        assert_eq(by_id.p1, nil)
        assert_eq(by_id.kb.references.p1, nil, "an excluded page is not on the device")
        assert_eq(stats.excluded, 1)
        assert_contains(text, "1 subpage(s) excluded")
    end)

    -- The walk's abort hook goes through tick, so a dismiss arriving while the
    -- walk is running is seen between two of its requests.
    it("stops_the_walk_when_the_user_dismisses", function()
        local world = kb_world()
        world.on_get_page = function()
            world.syncer.last_tick = nil -- let the next tick through the throttle
            h.Trapper.cancel_after = #h.Trapper.infos + 1
        end
        local calls, _, stats = sync(world, { pages = { { id = "kb", name = "KB" } } })
        h.Trapper.cancel_after = nil
        assert_eq(world.listings, nil, "no listing may start after the dismiss")
        assert_eq(#calls, 0)
        assert_true(stats.cancelled)
    end)
end)

describe("sync_entry_with_pages", function()
    it("starts_with_only_page_trees_selected", function()
        h.shown = {}
        local ran = false
        local s = setmetatable({
            selected_databases = {},
            selected_pages = { { id = "kb", name = "KB" } },
            runSync = function() ran = true end,
        }, { __index = Sync })
        s:syncNow()
        assert_true(ran)
    end)
end)

--------------------------------------------------------------------------------
-- review fixes (PR #17): cancellation during a retry wait, duplicate trees
--------------------------------------------------------------------------------

-- A dismiss during an api.lua retry wait makes the waiting request fail rather
-- than abort. That must read as the user cancelling, not as a failure.
describe("sync_cancel_during_retry_wait", function()
    it("reports_a_cut_short_walk_as_cancelled", function()
        local world = kb_world()
        world.on_get_page = function() world.syncer.sync_alive = false end
        world.pages = {} -- the waiting request then fails
        local _, _, stats, text = sync(world, { pages = { { id = "kb", name = "KB" } } })
        assert_true(stats.cancelled)
        assert_eq(stats.failed, 0)
        assert_not_contains(text, "Failed")
    end)

    it("reports_a_cut_short_database_query_as_cancelled", function()
        local world = { databases = {} }
        local api = world_api(world)
        local original = api.getAllPages
        local s
        api.getAllPages = function(...)
            s.sync_alive = false
            return original(...)
        end
        h.Trapper.resetRecorder()
        h.shown = {}
        local stats
        s = setmetatable({
            api = api,
            storage = Storage:new("/tmp/notion_sync"),
            selected_databases = { { id = "gone", name = "Gone" } },
            selected_pages = {},
            max_pages_per_database = 200,
            showSyncReport = function(_, st) stats = st end,
        }, { __index = Sync })
        s:runSync {}
        assert_true(stats.cancelled)
        assert_eq(stats.failed, 0)
    end)
end)

describe("sync_duplicate_trees", function()
    -- Same root twice, as a hand edit might list it: D8, not a folder clash.
    it("treats_the_same_root_selected_twice_as_a_duplicate", function()
        local world = kb_world()
        world.pages["K-B"] = "KB"
        world.children["K-B"] = world.children.kb
        local calls, _, stats = sync(world, {
            pages = { { id = "kb", name = "KB" }, { id = "K-B", name = "KB" } },
        })
        assert_eq(#stats.clashes, 0)
        assert_eq(stats.failed, 0)
        assert_eq(count(stats.duplicates, "KB"), 1)
        local roots = 0
        for _, ctx in ipairs(calls) do if ctx.filename == "00_KB.epub" then roots = roots + 1 end end
        assert_eq(roots, 1)
    end)

    -- A tree wholly inside an earlier one writes nothing, so it must not take
    -- its folder name from a later, distinct tree.
    it("does_not_reserve_a_folder_for_a_tree_it_did_not_sync", function()
        local world = kb_world()
        world.pages.p2 = "Foundation"
        world.pages.other = "Foundation"
        world.children.other = { page_block("o1", "Other child", false) }
        local _, by_id, stats = sync(world, {
            pages = {
                { id = "kb", name = "KB" },
                { id = "p2", name = "Foundation" },
                { id = "other", name = "Another Foundation" },
            },
        })
        assert_eq(#stats.clashes, 0)
        assert_eq(by_id.other.dir, "Foundation")
        assert_eq(by_id.o1.root, "other")
    end)
end)

--------------------------------------------------------------------------------
-- syncOnePage, for real: what a tree page and a database row end up containing
--------------------------------------------------------------------------------
--
-- The recorder above stops at syncOnePage's door. These drive it through
-- blocktree, xhtml and epub (into the fake archiver) to check that what it is
-- handed actually reaches the book and the sync record.

describe("syncOnePage_output", function()
    local tmpdir = (os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"):gsub("\\", "/")
    local ImageManager = h.load_plugin("imagemanager")

    local function para(text)
        return { id = "para-" .. text, type = "paragraph", has_children = false,
            paragraph = { rich_text = { { plain_text = text } } } }
    end

    local function run_page(ctx_over, storage_setup)
        h.archives = {}
        h.Trapper.resetRecorder()
        local storage = Storage:new(tmpdir)
        storage.getOutputPath = function(_, filename)
            return tmpdir .. "/ns_phase3_" .. filename
        end
        if storage_setup then storage_setup(storage) end
        local s = setmetatable({
            api = {
                getBlockChildren = function()
                    return true, { has_more = false, results = {
                        para("Intro"),
                        page_block("p1", "Start here", false),
                        page_block("p9", "Left out", false),
                    } }
                end,
            },
            storage = storage,
            max_depth = 3,
            request_budget = 40,
            sync_alive = true,
        }, { __index = Sync })
        local stats = fake_stats()
        local ctx = {
            page = { id = "kb", last_edited_time = EDITED },
            title = "KB",
            filename = "00_KB.epub",
            dir = "KB",
            root = "kb",
            author = "KB",
            references = { p1 = "01_Start_here.epub" },
            page_index = 1,
            page_count = 1,
        }
        for k, v in pairs(ctx_over or {}) do
            if v == false then ctx[k] = nil else ctx[k] = v end
        end
        s:guardedSyncOnePage({ index = 1, count = 1, stats = stats, opts = {},
            image_manager = ImageManager:new() }, ctx)
        local writer = h.archives[#h.archives]
        local function entry(path)
            local e = writer and writer:entry(path)
            return e and e.content or ""
        end
        return stats, storage, entry("OEBPS/content.xhtml"), entry("OEBPS/content.opf")
    end

    it("a_tree_page_references_its_synced_children", function()
        local stats, _, xhtml = run_page()
        assert_eq(stats.new, 1, "page should build: " .. table.concat(stats.failed_titles, ","))
        assert_contains(xhtml, "-&gt; 01_Start_here.epub")
        assert_contains(xhtml, "sub-page: Left out")
    end)

    it("a_tree_page_is_authored_by_its_tree_and_recorded_with_its_root", function()
        local _, storage, _, opf = run_page()
        assert_contains(opf, "<dc:creator>KB</dc:creator>")
        assert_eq(storage.pages.kb.root, "kb")
        assert_eq(storage.pages.kb.path, "KB/00_KB.epub")
    end)

    it("an_adopted_record_keeps_its_root", function()
        local stats, storage = run_page(nil, function(storage)
            storage.pages.kb = { migrated = true }
            storage.outputExists = function() return true end
        end)
        assert_eq(stats.unchanged, 1)
        assert_eq(storage.pages.kb.root, "kb")
    end)

    -- D5: a row's subpages are not synced, so nothing may point at them.
    it("a_database_row_keeps_placeholders_and_has_no_root", function()
        local _, storage, xhtml, opf = run_page {
            references = false, root = false, author = "Concepts",
            dir = "Concepts", filename = "KB.epub",
        }
        assert_contains(xhtml, "sub-page: Start here")
        assert_not_contains(xhtml, "-&gt;")
        assert_contains(opf, "<dc:creator>Concepts</dc:creator>")
        assert_eq(storage.pages.kb.root, nil)
    end)

    -- Phase 5: a child renamed in Notion leaves the parent's timestamp alone,
    -- so the parent is rebuilt because what it says about its children changed.
    it("rebuilds_a_parent_whose_child_was_renamed", function()
        local stats, storage, xhtml = run_page(nil, function(storage)
            storage.pages.kb = { last_edited = EDITED, path = "KB/00_KB.epub", root = "kb",
                refs = "p1=02_Start_here.epub" }
            storage.outputExists = function() return true end
        end)
        assert_eq(stats.updated, 1)
        assert_contains(xhtml, "-&gt; 01_Start_here.epub")
        assert_eq(storage.pages.kb.refs, "p1=01_Start_here.epub")
    end)

    -- PR #19 review F3: a page moved to another tree keeps its timestamp, so
    -- it is unchanged -- but its record must follow it to its new owner.
    it("an_unchanged_page_takes_its_new_tree_as_owner", function()
        local stats, storage = run_page(nil, function(storage)
            storage.pages.kb = { last_edited = EDITED, path = "KB/00_KB.epub", root = "other",
                refs = "p1=01_Start_here.epub" }
            storage.outputExists = function() return true end
        end)
        assert_eq(stats.unchanged, 1)
        assert_eq(storage.pages.kb.root, "kb")
    end)

    it("a_page_moved_into_a_selected_database_loses_its_tree", function()
        local _, storage = run_page({ references = false, root = false, dir = "Concepts",
            filename = "KB.epub" }, function(storage)
            storage.pages.kb = { last_edited = EDITED, path = "Concepts/KB.epub", root = "kb" }
            storage.outputExists = function() return true end
        end)
        assert_eq(storage.pages.kb.root, nil)
    end)

    it("leaves_a_parent_whose_children_kept_their_names", function()
        local stats = run_page(nil, function(storage)
            storage.pages.kb = { last_edited = EDITED, path = "KB/00_KB.epub", root = "kb",
                refs = "p1=01_Start_here.epub" }
            storage.outputExists = function() return true end
        end)
        assert_eq(stats.unchanged, 1)
        assert_eq(stats.updated, 0)
    end)

    -- D22: an edit in the minute this sync read the page would go unseen.
    it("a_page_synced_in_its_edit_minute_is_rechecked_next_sync", function()
        local just_now = os.date("!%Y-%m-%dT%H:%M:00.000Z")
        local stats, storage = run_page { page = { id = "kb", last_edited_time = just_now } }
        assert_eq(stats.new, 1)
        assert_eq(storage.pages.kb.recheck, true)
    end)

    it("a_page_edited_long_before_the_sync_is_settled", function()
        local _, storage = run_page()
        assert_eq(storage.pages.kb.recheck, nil)
    end)

    it("a_rechecked_page_is_rebuilt_as_an_update_and_settles", function()
        local stats, storage = run_page(nil, function(storage)
            storage.pages.kb = { last_edited = EDITED, path = "KB/00_KB.epub", root = "kb",
                refs = "p1=01_Start_here.epub", recheck = true }
            storage.outputExists = function() return true end
        end)
        assert_eq(stats.updated, 1)
        assert_eq(stats.unchanged, 0)
        assert_eq(storage.pages.kb.recheck, nil)
    end)

    it("a_page_that_throws_costs_one_page", function()
        local s = setmetatable({
            syncOnePage = function(_, ctx)
                if ctx.title == "Bad" then error("boom") end
                ctx.stats.new = ctx.stats.new + 1
            end,
        }, { __index = Sync })
        local stats = fake_stats()
        local run = { index = 1, count = 1, stats = stats, opts = {} }
        s:guardedSyncOnePage(run, { title = "Bad" })
        s:guardedSyncOnePage(run, { title = "Good" })
        assert_eq(stats.failed, 1)
        assert_eq(stats.failed_titles[1], "Bad")
        assert_eq(stats.new, 1)
    end)
end)

-- Review Q1: records of one tree carry Notion's form of the root id, however
-- the root was typed into the selection.
describe("sync_root_id", function()
    it("records_the_canonical_root_id", function()
        local world = kb_world()
        world.pages["KB-ROOT"] = "KB"
        world.canonical = { ["KB-ROOT"] = "kb" }
        local _, by_id = sync(world, { pages = { { id = "KB-ROOT", name = "KB" } } })
        assert_true(by_id.kb ~= nil, "the root page is synced under Notion's id")
        assert_eq(by_id.kb.root, "kb")
        assert_eq(by_id.p3.root, "kb")
        assert_eq(by_id.r1.root, "kb")
    end)
end)

--------------------------------------------------------------------------------
-- pickers (PLAN.md Phase 4)
--------------------------------------------------------------------------------

describe("page_picker", function()
    local function root_page(id, title)
        return { id = id, parent = { type = "workspace", workspace = true },
            properties = title_props(title) }
    end

    -- Returns the instance and what was saved; the dialog is h.shown's last.
    local function open(search_result, selected)
        h.shown = {}
        local saved = {}
        local s = setmetatable({
            api = {
                getRootPages = function() return unpack(search_result, 1, 3) end,
                getPageTitle = NotionAPI.getPageTitle,
            },
            settings = {
                saveSetting = function(_, key, value) saved[key] = value end,
                flush = function() end,
            },
            selected_pages = selected or {},
            selected_databases = {},
        }, { __index = Sync })
        s:showPageSelector()
        return s, saved
    end

    local function dialog() return h.shown[#h.shown] end
    local function labels(d)
        local out = {}
        for _, row in ipairs(d.buttons or {}) do out[#out + 1] = row[1].text end
        return out
    end
    local function press(d, needle)
        for _, row in ipairs(d.buttons) do
            if row[1].text:find(needle, 1, true) and row[1].callback then
                return row[1].callback()
            end
        end
        error("no button matching " .. needle)
    end

    it("lists_root_pages_by_name", function()
        open({ true, { root_page("b", "Zettel"), root_page("a", "Knowledge Base") }, false })
        local l = labels(dialog())
        assert_contains(l[1], "Knowledge Base")
        assert_contains(l[2], "Zettel")
        assert_eq(dialog().title, "Select Pages")
    end)

    it("saves_ticked_pages_to_selected_pages", function()
        local s, saved = open({ true, { root_page("kb", "KB") }, false })
        press(dialog(), "KB")
        assert_contains(labels(dialog())[1], "✓")
        press(dialog(), "Save")
        assert_eq(#saved.selected_pages, 1)
        assert_eq(saved.selected_pages[1].id, "kb")
        assert_eq(saved.selected_pages[1].name, "KB")
        assert_eq(s.selected_pages, saved.selected_pages)
    end)

    -- D4: exclusions belong to the selected root and must survive a re-save.
    it("keeps_exclusions_of_a_page_left_ticked", function()
        local _, saved = open({ true, { root_page("kb", "KB"), root_page("x", "Other") }, false },
            { { id = "kb", name = "KB", excluded = { p1 = true } } })
        press(dialog(), "Other")
        press(dialog(), "Save")
        assert_eq(#saved.selected_pages, 2)
        assert_true(saved.selected_pages[1].excluded.p1)
    end)

    -- A hand-edited selection may hold the id undashed; it must still show ticked.
    it("shows_a_hand_edited_selection_as_ticked", function()
        open({ true, { root_page("ab-cd", "KB") }, false }, { { id = "ABCD", name = "KB" } })
        assert_contains(labels(dialog())[1], "✓")
    end)

    it("can_save_an_empty_selection", function()
        local _, saved = open({ true, { root_page("kb", "KB") }, false },
            { { id = "kb", name = "KB" } })
        press(dialog(), "KB")
        press(dialog(), "Save")
        assert_eq(#saved.selected_pages, 0)
    end)

    it("says_when_the_list_may_be_incomplete", function()
        open({ true, { root_page("kb", "KB") }, true })
        assert_contains(dialog().title, "incomplete")
    end)

    it("reports_a_failed_search", function()
        open({ false, "unauthorized" })
        assert_contains(dialog().text, "Failed to fetch pages: unauthorized")
    end)

    it("explains_an_empty_result", function()
        open({ true, {}, false })
        assert_contains(dialog().text, "share a page with the integration")
    end)

    -- A cut-short search is not the same as nothing shared.
    it("says_the_search_limit_was_hit_when_nothing_was_found", function()
        open({ true, {}, true })
        assert_contains(dialog().text, "search limit")
        assert_not_contains(dialog().text, "share a page")
    end)
end)

describe("database_picker", function()
    -- With page trees, selecting no databases at all is a real choice.
    it("can_save_an_empty_selection", function()
        h.shown = {}
        local saved = {}
        local s = setmetatable({
            api = {
                getAllDatabases = function()
                    return true, { { id = "db", title = { { plain_text = "Concepts" } } } }
                end,
                getDatabaseTitle = NotionAPI.getDatabaseTitle,
            },
            settings = {
                saveSetting = function(_, key, value) saved[key] = value end,
                flush = function() end,
            },
            selected_databases = { { id = "db", name = "Concepts" } },
        }, { __index = Sync })
        s:showDatabaseSelector()
        local d = h.shown[#h.shown]
        assert_contains(d.buttons[1][1].text, "✓ Concepts")
        d.buttons[1][1].callback()
        d = h.shown[#h.shown]
        d.buttons[#d.buttons][1].callback()
        assert_eq(#saved.selected_databases, 0)
    end)
end)

describe("menu_labels", function()
    local function label(over, index)
        local s = setmetatable(over, { __index = Sync })
        local items = {}
        s:addToMainMenu(items)
        for _, item in ipairs(items.notionsync.sub_item_table) do
            if item.callback and item.text_func then
                local text = item.text_func()
                if text:find(index, 1, true) then return text end
            end
        end
    end

    it("offers_page_selection", function()
        assert_eq(label({ selected_databases = {}, selected_pages = {} }, "Pages"),
            "Select Pages (None selected)")
    end)

    it("names_selected_pages", function()
        assert_eq(label({ selected_databases = {},
            selected_pages = { { id = "kb", name = "KB" } } }, "Pages"), "Pages (KB)")
    end)

    it("counts_many_selected_databases", function()
        local many = {}
        for i = 1, 4 do many[i] = { id = tostring(i), name = "D" .. i } end
        assert_eq(label({ selected_databases = many, selected_pages = {} }, "Databases"),
            "Databases (4 selected)")
    end)
end)

--------------------------------------------------------------------------------
-- review fixes (PR #18)
--------------------------------------------------------------------------------

describe("picker_review_fixes", function()
    local function picker(fetch, selected)
        h.shown = {}
        local saved = {}
        local s = setmetatable({
            api = {
                getRootPages = fetch,
                getPageTitle = NotionAPI.getPageTitle,
            },
            settings = {
                saveSetting = function(_, key, value) saved[key] = value end,
                flush = function() end,
            },
            selected_pages = selected,
            selected_databases = {},
        }, { __index = Sync })
        s:showPageSelector()
        return saved
    end
    local function rows() return h.shown[#h.shown].buttons end

    -- F1: a hand-edited entry may have no name; the menu label must not throw.
    it("labels_a_selection_with_a_nameless_entry", function()
        local s = setmetatable({ selected_databases = {},
            selected_pages = { { id = "kb" }, { id = "x", name = "Other" } } }, { __index = Sync })
        local items = {}
        s:addToMainMenu(items)
        local text
        for _, item in ipairs(items.notionsync.sub_item_table) do
            if item.text_func then
                local t = item.text_func()
                if t:find("^Pages %(") then text = t end
            end
        end
        assert_eq(text, "Pages (kb, Other)")
    end)

    -- F2: a selected page the search no longer returns can still be unticked.
    it("shows_an_unlisted_selected_page_so_it_can_be_unticked", function()
        local saved = picker(function()
            return true, { { id = "kb", parent = { type = "workspace" },
                properties = title_props("KB") } }, false
        end, { { id = "gone", name = "Gone" }, { id = "kb", name = "KB" } })
        local found
        for _, row in ipairs(rows()) do
            if row[1].text:find("Gone (not found)", 1, true) then found = row[1] end
        end
        assert_true(found ~= nil, "the unlisted page must be shown")
        assert_contains(found.text, "✓")
        found.callback()
        h.shown[#h.shown].buttons[#h.shown[#h.shown].buttons][1].callback()
        assert_eq(#saved.selected_pages, 1)
        assert_eq(saved.selected_pages[1].id, "kb")
    end)

    -- Re-ticking an unlisted page restores it whole, exclusions included.
    it("restores_an_unlisted_page_whole_when_reticked", function()
        local saved = picker(function() return true, {}, true end,
            { { id = "gone", name = "Gone", excluded = { p = true } } })
        local function row() return rows()[1][1] end
        row().callback() -- untick
        row().callback() -- tick again
        rows()[#rows()][1].callback()
        assert_eq(saved.selected_pages[1].name, "Gone")
        assert_true(saved.selected_pages[1].excluded.p)
    end)

    -- F2: with nothing listed but something selected, the list still opens.
    it("opens_the_list_to_clear_a_selection_when_nothing_is_listed", function()
        local saved = picker(function() return true, {}, false end,
            { { id = "gone", name = "Gone" } })
        assert_contains(rows()[1][1].text, "Gone (not found)")
        rows()[1][1].callback()
        rows()[#rows()][1].callback()
        assert_eq(#saved.selected_pages, 0)
    end)
end)

--------------------------------------------------------------------------------
-- renames, moves, orphans (PLAN.md Phase 5)
--------------------------------------------------------------------------------
--
-- The real walk and relocate.lua over the fake filesystem; syncOnePage is still
-- the recorder, so what is asserted is where books are before anything is built.

local NS = "/tmp/notion_sync"
local function at(rel) return NS .. "/" .. rel end

-- books = { [id] = "relative/path.epub" } recorded as tree "kb"'s unless
-- roots[id] says otherwise (false for a directly selected database). Each has
-- its book and a sidecar on the fake device.
local function sync_books(world, selection, books, opts, roots)
    local restore = h.reset_books()
    world.setup = function(storage)
        h.fake_fs[NS] = "directory"
        for id, rel in pairs(books) do
            local root = "kb"
            if roots and roots[id] ~= nil then root = roots[id] or nil end
            storage.pages[id] = { last_edited = EDITED, path = rel, root = root }
            h.fake_file(at(rel))
            local _, sidecar = h.sidecar(at(rel))
            h.fake_file(sidecar)
        end
        if world.after_setup then world.after_setup(storage) end
    end
    local result = { pcall(sync, world, selection, opts) }
    restore()
    if not result[1] then error(result[2], 0) end
    return result[2], result[3], result[4], result[5], world.syncer.storage
end

local function has(rel) return h.fake_fs[at(rel)] ~= nil end
local KB = { pages = { { id = "kb", name = "KB" } } }

describe("sync_renames", function()
    -- The on-device check of Phase 5: reorder two Foundation subpages.
    it("a_reorder_moves_both_books_before_building", function()
        local world = kb_world()
        world.children.p2 = { page_block("p4", "Other", false), page_block("p3", "Child", false) }
        local _, by_id, stats, text, storage = sync_books(world, KB, {
            p3 = "KB/02_Foundation/01_Child.epub",
            p4 = "KB/02_Foundation/02_Other.epub",
        })
        assert_eq(by_id.p3.filename, "02_Child.epub")
        assert_true(has "KB/02_Foundation/02_Child.epub")
        assert_true(has "KB/02_Foundation/02_Child.sdr/metadata.epub.lua", "sidecar followed")
        assert_true(has "KB/02_Foundation/01_Other.epub")
        assert_true(has "KB/02_Foundation/01_Other.sdr/metadata.epub.lua")
        assert_eq(storage.pages.p3.path, "KB/02_Foundation/02_Child.epub")
        assert_eq(storage.pages.p4.path, "KB/02_Foundation/01_Other.epub")
        assert_eq(stats.moved, 2)
        assert_contains(text, "2 book(s) renamed or moved")
        assert_eq(by_id.p2.references.p3, "02_Child.epub", "the parent is handed the new names")
    end)

    -- A page inserted at the top renumbers everything after it, a database
    -- folder included; its rows follow it.
    it("a_renamed_ancestor_moves_pages_and_database_rows", function()
        local world = kb_world()
        table.insert(world.children.kb, 1, page_block("p0", "Alpha", false))
        local _, _, stats, _, storage = sync_books(world, KB, {
            p1 = "KB/01_Start_here.epub",
            p2 = "KB/02_Foundation/00_Foundation.epub",
            p3 = "KB/02_Foundation/01_Child.epub",
            r1 = "KB/03_Concepts/Row_one.epub",
        })
        assert_eq(storage.pages.p1.path, "KB/02_Start_here.epub")
        assert_eq(storage.pages.p2.path, "KB/03_Foundation/00_Foundation.epub")
        assert_eq(storage.pages.p3.path, "KB/03_Foundation/01_Child.epub")
        assert_eq(storage.pages.r1.path, "KB/04_Concepts/Row_one.epub")
        assert_true(has "KB/04_Concepts/Row_one.sdr/metadata.epub.lua")
        assert_false(has "KB/02_Foundation", "emptied folder removed")
        assert_false(has "KB/03_Concepts/Row_one.epub")
        assert_eq(stats.moved, 4)
    end)

    it("a_leaf_that_gains_a_subpage_moves_into_its_folder", function()
        local world = kb_world()
        world.children.kb[1] = page_block("p1", "Start here", true)
        world.children.p1 = { page_block("p5", "Sub", false) }
        local _, by_id, _, _, storage = sync_books(world, KB, { p1 = "KB/01_Start_here.epub" })
        assert_eq(by_id.p1.dir, "KB/01_Start_here")
        assert_eq(storage.pages.p1.path, "KB/01_Start_here/00_Start_here.epub")
        assert_true(has "KB/01_Start_here/00_Start_here.sdr/metadata.epub.lua")
        assert_false(has "KB/01_Start_here.epub")
    end)

    -- Scope decision (2026-12-09): rows of directly selected databases too.
    it("a_renamed_row_of_a_selected_database_keeps_its_book", function()
        local world = { databases = { dbA = { { "a1", "New title" } } } }
        local _, _, stats, _, storage = sync_books(world,
            { databases = { { id = "dbA", name = "Reading List" } } },
            { a1 = "Reading_List/Old_title.epub" }, nil, { a1 = false })
        assert_eq(storage.pages.a1.path, "Reading_List/New_title.epub")
        assert_true(has "Reading_List/New_title.sdr/metadata.epub.lua")
        assert_eq(stats.moved, 1)
    end)

    it("defers_a_book_open_in_the_reader_and_does_not_build_it", function()
        local world = kb_world()
        world.children.p2 = { page_block("p4", "Other", false), page_block("p3", "Child", false) }
        world.ui = { document = { file = at "KB/02_Foundation/01_Child.epub" } }
        local _, by_id, stats, text, storage = sync_books(world, KB, {
            p3 = "KB/02_Foundation/01_Child.epub",
            p4 = "KB/02_Foundation/02_Other.epub",
        })
        assert_eq(by_id.p3, nil, "not built at the new path")
        assert_true(by_id.p4 ~= nil, "a sibling whose name is free still moves")
        assert_eq(storage.pages.p4.path, "KB/02_Foundation/01_Other.epub")
        assert_eq(storage.pages.p3.path, "KB/02_Foundation/01_Child.epub")
        assert_contains(text, "Renamed once closed: Child")
        assert_eq(#stats.deferred, 1)
    end)

    it("reports_a_book_that_cannot_move_as_a_problem", function()
        local world = kb_world()
        local _, by_id, stats = sync_books(world, KB, {
            p1 = "KB/09_Start_here.epub",
            -- Somebody else's file where the book should go.
            stray = "KB/01_Start_here.epub",
        }, nil, { stray = false })
        assert_eq(by_id.p1, nil)
        assert_eq(stats.failed, 1)
        assert_eq(stats.failed_titles[1], "Start here")
    end)

    -- Review F6: the root folder holds databases, so it is emptied only by the
    -- last database's batch, after the batch that moved its pages. Its
    -- shortcut must follow all the same.
    it("a_shortcut_follows_a_renamed_root_that_holds_databases", function()
        local world = kb_world()
        world.pages.kb = "Knowledge"
        world.after_setup = function()
            h.reader_settings.data.folder_shortcuts = { [at "KB"] = { text = "KB" } }
        end
        local _, _, _, _, storage = sync_books(world, KB, {
            kb = "KB/00_KB.epub",
            r1 = "KB/03_Concepts/Row_one.epub",
        })
        assert_eq(storage.pages.r1.path, "Knowledge/03_Concepts/Row_one.epub")
        assert_false(has "KB", "old root removed")
        local shortcuts = h.reader_settings.data.folder_shortcuts
        assert_eq(shortcuts[at "KB"], nil)
        assert_eq(shortcuts[at "Knowledge"].text, "KB")
    end)

    -- Review F10: the debug sync reads a slice and must not rename anything.
    it("the_debug_sync_neither_moves_nor_builds_a_moved_page", function()
        local world = { databases = { dbA = { { "a1", "New title" } } } }
        local _, by_id, stats, _, storage = sync_books(world,
            { databases = { { id = "dbA", name = "Reading List" } } },
            { a1 = "Reading_List/Old_title.epub" }, { max_pages = 1 }, { a1 = false })
        assert_eq(stats.moved, 0)
        assert_eq(by_id.a1, nil)
        assert_eq(storage.pages.a1.path, "Reading_List/Old_title.epub")
        assert_true(has "Reading_List/Old_title.epub")
    end)

    -- Legacy records hold a bare filename: not a location, so not a move.
    it("does_not_move_a_record_written_before_phase_1", function()
        local world = { databases = { dbA = { { "a1", "Alpha" } } } }
        local _, _, stats, _, storage = sync_books(world,
            { databases = { { id = "dbA", name = "A" } } },
            { a1 = "Alpha.epub" }, nil, { a1 = false })
        assert_eq(stats.moved, 0)
        assert_true(has "Alpha.epub")
        assert_eq(storage.pages.a1.path, "Alpha.epub")
    end)
end)

describe("sync_orphans", function()
    it("reports_a_page_no_longer_in_notion_and_keeps_it", function()
        local _, _, _, text, storage = sync_books(kb_world(), KB, { gone = "KB/05_Gone.epub" })
        assert_contains(text, "1 page(s) no longer in Notion, kept on device: 05_Gone.epub")
        assert_true(has "KB/05_Gone.epub", "D6: never deleted")
        assert_true(storage.pages.gone ~= nil, "still recorded, so it is reported again")
    end)

    -- Nothing left to report, and keeping it would report it forever.
    it("forgets_a_record_whose_book_was_deleted", function()
        local world = kb_world()
        world.after_setup = function() h.fake_fs[at "KB/05_Gone.epub"] = nil end
        local _, _, _, text, storage = sync_books(world, KB, { gone = "KB/05_Gone.epub" })
        assert_not_contains(text, "no longer in Notion")
        assert_eq(storage.pages.gone, nil)
    end)

    it("does_not_report_after_an_incomplete_walk", function()
        local world = kb_world()
        world.fail_children = { p2 = "boom" }
        local _, _, _, text = sync_books(world, KB, { gone = "KB/05_Gone.epub" })
        assert_not_contains(text, "no longer in Notion")
    end)

    it("does_not_report_when_a_database_in_the_tree_was_cut_short", function()
        local world = kb_world()
        world.truncated = { db1 = true }
        local _, _, _, text = sync_books(world, KB, { gone = "KB/03_Concepts/Old_row.epub" })
        assert_not_contains(text, "no longer in Notion")
    end)

    it("does_not_report_excluded_subtrees", function()
        local _, _, _, text = sync_books(kb_world(),
            { pages = { { id = "kb", name = "KB", excluded = { p2 = true } } } },
            {
                p2 = "KB/02_Foundation/00_Foundation.epub",
                p3 = "KB/02_Foundation/01_Child.epub",
            })
        assert_not_contains(text, "no longer in Notion")
    end)

    it("does_not_report_a_page_that_moved_to_another_selected_tree", function()
        local world = kb_world()
        world.pages.t2 = "Two"
        world.children.t2 = { page_block("x", "X", false) }
        local _, _, _, text, storage = sync_books(world,
            { pages = { { id = "kb", name = "KB" }, { id = "t2", name = "Two" } } },
            { x = "KB/09_X.epub" })
        assert_not_contains(text, "no longer in Notion")
        assert_eq(storage.pages.x.path, "Two/01_X.epub")
    end)

    -- PR #19 review F8: a tree database claimed first by a direct selection
    -- (D8) whose query was cut short has unread rows, not deleted ones.
    it("does_not_report_when_a_claimed_database_was_cut_short", function()
        local world = kb_world()
        world.truncated = { db1 = true }
        local _, _, _, text = sync_books(world, {
            databases = { { id = "db1", name = "Concepts" } },
            pages = { { id = "kb", name = "KB" } },
        }, { r9 = "KB/03_Concepts/Unread.epub" })
        assert_not_contains(text, "no longer in Notion")
    end)

    it("does_not_report_records_of_directly_selected_databases", function()
        local world = { databases = { dbA = { { "a1", "Alpha" } } } }
        local _, _, _, text = sync_books(world,
            { databases = { { id = "dbA", name = "A" } } },
            { gone = "A/Gone.epub" }, nil, { gone = false })
        assert_not_contains(text, "no longer in Notion")
    end)

    it("does_not_report_during_a_debug_sync", function()
        local _, _, _, text = sync_books(kb_world(), KB, { gone = "KB/05_Gone.epub" },
            { max_pages = 1 })
        assert_not_contains(text, "no longer in Notion")
    end)
end)

--------------------------------------------------------------------------------
-- excluding subpages (PLAN.md Phase 6)
--------------------------------------------------------------------------------

describe("subpage_picker", function()
    local function root_page(id, title)
        return { id = id, parent = { type = "workspace", workspace = true },
            properties = title_props(title) }
    end

    -- children = { [page_id] = { block, ... } }; fail = { [page_id] = reason }.
    -- Returns the instance, what was saved and the ids listed.
    local function open(selected, children, fail)
        h.shown = {}
        local saved, listed = {}, {}
        local s = setmetatable({
            api = {
                getRootPages = function()
                    return true, { root_page("kb", "KB"), root_page("x", "Other") }, false
                end,
                getPageTitle = NotionAPI.getPageTitle,
                getBlockChildren = function(_, id)
                    listed[#listed + 1] = id
                    if (fail or {})[id] then return false, fail[id] end
                    return true, { results = (children or {})[id] or {}, has_more = false }
                end,
            },
            settings = {
                saveSetting = function(_, key, value) saved[key] = value end,
                flush = function() end,
            },
            selected_pages = selected,
            selected_databases = {},
        }, { __index = Sync })
        s:showPageSelector()
        return s, saved, listed
    end

    local KIDS = {
        kb = {
            page_block("p1", "Start here", false),
            page_block("p2", "Foundation", true),
            db_block("db1", "Concepts"),
        },
        p2 = { page_block("p3", "Child", false) },
    }

    local function dialog() return h.shown[#h.shown] end
    local function row(needle)
        for _, r in ipairs(dialog().buttons) do
            if r[1].text:find(needle, 1, true) then return r end
        end
        error("no row matching " .. needle)
    end
    local function tap(needle) row(needle)[1].callback() end
    local function open_subpages(needle) row(needle)[2].callback() end
    local function back() tap("Back") end
    local function save() tap("Save") end

    it("offers_subpages_only_on_a_ticked_page", function()
        open({ { id = "kb", name = "KB" } }, KIDS)
        assert_eq(row("KB")[2].text, "Subpages ›")
        assert_true(row("KB")[2].width < dialog().width, "the open button is narrow")
        assert_eq(row("Other")[2], nil)
    end)

    it("lists_children_in_notion_order_with_one_request", function()
        local _, _, listed = open({ { id = "kb", name = "KB" } }, KIDS)
        open_subpages("KB")
        local d = dialog()
        assert_eq(d.title, "Subpages of KB")
        -- Phase 7 (D14): the first row is the page's own "one book" toggle.
        assert_eq(d.buttons[1][1].text, "   One book: KB and its subpages")
        assert_eq(d.buttons[2][1].text, "✓ Start here")
        assert_eq(d.buttons[3][1].text, "✓ Foundation")
        assert_eq(d.buttons[4][1].text, "✓ Concepts (database)")
        assert_eq(d.buttons[2][2], nil, "a page known to be empty has nothing to open")
        assert_eq(d.buttons[3][2].text, "Subpages ›")
        assert_eq(d.buttons[4][2], nil, "a database's rows are not offered")
        assert_eq(table.concat(listed, ","), "kb")
    end)

    it("saves_an_unticked_child_as_excluded", function()
        local s, saved = open({ { id = "kb", name = "KB" } }, KIDS)
        open_subpages("KB")
        tap("Start here")
        assert_eq(row("Start here")[1].text, "   Start here")
        back()
        assert_eq(row("KB")[2].text, "1 excluded ›")
        save()
        assert_true(saved.selected_pages[1].excluded.p1)
        assert_eq(s.selected_pages, saved.selected_pages)
    end)

    it("reticking_a_child_includes_it_again", function()
        local _, saved = open({ { id = "kb", name = "KB" } }, KIDS)
        open_subpages("KB")
        tap("Start here")
        tap("Start here")
        back()
        save()
        assert_eq(saved.selected_pages[1].excluded, nil)
    end)

    -- A hand-edited set may hold the id undashed and upper-case.
    it("handles_a_hand_edited_undashed_id", function()
        local kids = { kb = { page_block("ab-cd", "Child", false) } }
        local _, saved = open({ { id = "kb", name = "KB", excluded = { ABCD = true } } }, kids)
        assert_eq(row("KB")[2].text, "1 excluded ›")
        open_subpages("KB")
        assert_eq(row("Child")[1].text, "   Child", "shown as excluded")
        tap("Child")
        back()
        save()
        assert_eq(saved.selected_pages[1].excluded, nil, "every spelling is removed")
    end)

    it("drills_down_into_a_child_page", function()
        local _, saved, listed = open({ { id = "kb", name = "KB" } }, KIDS)
        open_subpages("KB")
        open_subpages("Foundation")
        assert_eq(dialog().title, "Subpages of Foundation")
        tap("Child")
        back()
        assert_eq(dialog().title, "Subpages of KB")
        back()
        assert_eq(row("KB")[2].text, "1 excluded ›")
        save()
        assert_true(saved.selected_pages[1].excluded.p3, "kept in the root's one set")
        assert_eq(table.concat(listed, ","), "kb,p2")
    end)

    -- PR #20 review F2: a long list scrolls, and a redraw after a toggle or a
    -- Back must not jump to the top.
    it("keeps_the_scroll_position_across_redraws", function()
        local where = { x = 0, y = 300 }
        open({ { id = "kb", name = "KB" } }, KIDS)
        dialog():setScrolledOffset(where)
        tap("Other")
        assert_eq(dialog():getScrolledOffset(), where, "root list, after a toggle")
        open_subpages("KB")
        assert_eq(dialog():getScrolledOffset(), nil, "a new list starts at the top")
        local deeper = { x = 0, y = 120 }
        dialog():setScrolledOffset(deeper)
        tap("Start here")
        assert_eq(dialog():getScrolledOffset(), deeper, "subpage list, after a toggle")
        back()
        assert_eq(dialog().title, "Select Pages")
        assert_eq(dialog():getScrolledOffset(), where, "root list, after Back")
    end)

    -- PR #20 review F1: only true excludes, in the picker as in the walk.
    it("shows_a_non_true_value_as_included", function()
        open({ { id = "kb", name = "KB", excluded = { p1 = false, p2 = "false" } } }, KIDS)
        assert_eq(row("KB")[2].text, "Subpages ›")
        open_subpages("KB")
        assert_eq(row("Start here")[1].text, "✓ Start here")
        assert_eq(row("Foundation")[1].text, "✓ Foundation")
    end)

    -- Its whole subtree is out already.
    it("an_excluded_child_cannot_be_opened", function()
        open({ { id = "kb", name = "KB", excluded = { p2 = true } } }, KIDS)
        open_subpages("KB")
        assert_eq(row("Foundation")[2], nil)
    end)

    -- Tapping outside a sub-list goes back to the list it came from.
    it("tapping_outside_goes_back", function()
        open({ { id = "kb", name = "KB" } }, KIDS)
        open_subpages("KB")
        tap("Start here")
        dialog().tap_close_callback()
        assert_eq(dialog().title, "Select Pages")
        assert_eq(row("KB")[2].text, "1 excluded ›")
    end)

    -- The selection is copied: leaving without Save changes nothing.
    it("changes_nothing_until_saved", function()
        local s = open({ { id = "kb", name = "KB", excluded = { p2 = true } } }, KIDS)
        open_subpages("KB")
        tap("Start here")
        tap("Foundation")
        assert_true(s.selected_pages[1].excluded.p2)
        assert_eq(s.selected_pages[1].excluded.p1, nil)
    end)

    -- Unticking a page and ticking it again in one visit keeps its exclusions.
    it("reticking_a_root_keeps_its_exclusions", function()
        local _, saved = open({ { id = "kb", name = "KB", excluded = { p1 = true } } }, KIDS)
        tap("KB")
        tap("KB")
        save()
        assert_true(saved.selected_pages[1].excluded.p1)
    end)

    -- PR #20 review F4: the header names the page as the row shows it now,
    -- not as it was saved; a "(not found)" row falls back to the saved name.
    it("titles_the_list_with_the_current_page_name", function()
        local kids = { kb = KIDS.kb, gone = { page_block("g1", "Still there", false) } }
        open({ { id = "kb", name = "Old name" }, { id = "gone", name = "Gone" } }, kids)
        open_subpages("KB")
        assert_eq(dialog().title, "Subpages of KB")
        back()
        open_subpages("Gone (not found)")
        assert_eq(dialog().title, "Subpages of Gone")
    end)

    it("reports_a_failed_listing", function()
        open({ { id = "kb", name = "KB" } }, KIDS, { kb = "rate_limited" })
        open_subpages("KB")
        assert_contains(dialog().text, "Failed to fetch subpages: rate_limited")
    end)

    it("says_when_a_page_has_no_subpages", function()
        open({ { id = "kb", name = "KB" } }, {})
        open_subpages("KB")
        assert_contains(dialog().text, "KB has no subpages")
    end)
end)

describe("sync_exclusions", function()
    -- The excluded book stays where it is, costs no request, and is counted
    -- as excluded rather than reported as gone (D4, D6).
    it("an_excluded_subtree_is_kept_counted_and_not_listed", function()
        local world = kb_world()
        local _, by_id, stats, text, storage = sync_books(world,
            { pages = { { id = "kb", name = "KB", excluded = { p2 = true } } } },
            {
                p1 = "KB/01_Start_here.epub",
                p2 = "KB/02_Foundation/00_Foundation.epub",
                p3 = "KB/02_Foundation/01_Child.epub",
                -- After the gap: would become 02_Concepts if excluding renumbered.
                r1 = "KB/03_Concepts/Row_one.epub",
            })
        assert_eq(count(world.listed, "p2"), 0, "no request for the excluded subtree")
        assert_eq(by_id.r1.dir, "KB/03_Concepts")
        assert_eq(storage.pages.r1.path, "KB/03_Concepts/Row_one.epub")
        assert_true(has "KB/03_Concepts/Row_one.epub")
        assert_eq(by_id.p2, nil)
        assert_eq(by_id.p3, nil)
        assert_eq(stats.excluded, 1)
        assert_contains(text, "1 subpage(s) excluded")
        assert_not_contains(text, "no longer in Notion")
        assert_true(has "KB/02_Foundation/00_Foundation.epub")
        assert_true(has "KB/02_Foundation/01_Child.epub")
        assert_true(storage.pages.p3 ~= nil, "its record is kept")
        assert_eq(stats.moved, 0)
    end)

    -- PR #20 review F1: a non-true value excludes nothing, so its subtree is
    -- walked and its books are not shielded from the orphan check.
    it("a_non_true_value_excludes_nothing", function()
        local world = kb_world()
        local _, by_id, stats = sync(world,
            { pages = { { id = "kb", name = "KB", excluded = { p2 = "false" } } } })
        assert_true(by_id.p2 ~= nil)
        assert_eq(count(world.listed, "p2"), 1)
        assert_eq(stats.excluded, 0)
    end)

    -- An id hand-edited undashed excludes in the sync too.
    it("honours_a_hand_edited_undashed_id", function()
        local world = kb_world()
        world.children.kb[2] = page_block("ab-cd", "Foundation", true)
        world.children["ab-cd"] = world.children.p2
        local _, by_id, stats = sync(world,
            { pages = { { id = "kb", name = "KB", excluded = { ABCD = true } } } })
        assert_eq(by_id["ab-cd"], nil)
        assert_eq(count(world.listed, "ab-cd"), 0)
        assert_eq(stats.excluded, 1)
    end)

    -- Excluding and then re-including, over the same books and sync state:
    -- excluding leaves a gap, so neither sync renumbers (renames) anything.
    -- p1 is the first child, so every later sibling would shift if it did.
    -- PR #20 review F3: both transitions, end to end.
    it("reincluding_restores_the_same_paths_without_renames", function()
        local books = {
            p1 = "KB/01_Start_here.epub",
            p2 = "KB/02_Foundation/00_Foundation.epub",
            p3 = "KB/02_Foundation/01_Child.epub",
            r1 = "KB/03_Concepts/Row_one.epub",
        }
        local restore = h.reset_books()
        local ok, err = pcall(function()
            h.fake_fs[NS] = "directory"
            for _, rel in pairs(books) do
                h.fake_file(at(rel))
                local _, sidecar = h.sidecar(at(rel))
                h.fake_file(sidecar)
            end
            local records = {}
            for id, rel in pairs(books) do
                records[id] = { last_edited = EDITED, path = rel, root = "kb" }
            end
            local function carry(world)
                world.setup = function(storage) storage.pages = records end
                return world
            end

            local out = carry(kb_world())
            local _, by_id, stats, text = sync(out,
                { pages = { { id = "kb", name = "KB", excluded = { p1 = true } } } })
            assert_eq(by_id.p1, nil)
            assert_eq(stats.excluded, 1)
            assert_eq(stats.moved, 0)
            assert_not_contains(text, "no longer in Notion")
            assert_eq(by_id.p2.dir .. "/" .. by_id.p2.filename, books.p2)
            assert_eq(by_id.r1.dir, "KB/03_Concepts")
            records = out.syncer.storage.pages

            _, by_id, stats, text = sync(carry(kb_world()), KB)
            assert_eq(stats.moved, 0)
            assert_not_contains(text, "renamed or moved")
            for _, id in ipairs({ "p1", "p2", "p3" }) do
                assert_eq(by_id[id].dir .. "/" .. by_id[id].filename, books[id])
            end
            assert_eq(by_id.r1.dir, "KB/03_Concepts")
            for id, rel in pairs(books) do
                assert_eq(records[id].path, rel)
                assert_true(has(rel), rel .. " still on the device")
            end
        end)
        restore()
        if not ok then error(err, 0) end
    end)
end)

--------------------------------------------------------------------------------
-- Bundle mode (PLAN.md Phase 7, D14-D21)
--------------------------------------------------------------------------------

local PageTreeSig = h.load_plugin("pagetree").signature

-- A world with Foundation holding a child page and a database, and content
-- that links between them.
local function book_world()
    local world = kb_world()
    world.children.p2 = { page_block("p3", "Child", false), db_block("db2", "Notes") }
    world.databases.db2 = { { "r2", "Row two" } }
    world.content = {
        p2 = { { type = "paragraph", id = "para", paragraph = { rich_text = {
            { type = "mention", plain_text = "Child", href = "https://www.notion.so/p3",
              mention = { type = "page", page = { id = "p3" } } },
            { type = "mention", plain_text = "Start", href = "https://www.notion.so/p1",
              mention = { type = "page", page = { id = "p1" } } },
        } } } },
        p3 = { { type = "paragraph", id = "para3", paragraph = { rich_text = { { plain_text = "child text" } } } } },
    }
    return world
end

-- Syncs with real syncBundle and a writeBook that drives the chapters'
-- callbacks instead of writing an archive; per-page pages are only recorded.
-- `storage` carries state from one sync to the next. Returns
-- { pages = { [id] = ctx }, books = { { opts, docs = { [file] = xhtml } } },
--   stats, text, storage }.
local function sync_bundle(world, selection, storage, run_opts)
    h.Trapper.resetRecorder()
    h.shown = {}
    local result = { pages = {}, books = {} }
    storage = storage or Storage:new(NS)
    -- Books live on the fake device, so a missing one is noticed.
    storage.outputExists = function(self, filename, dir)
        return h.fs_find(self:getDirectory(dir) .. "/" .. filename) ~= nil
    end
    local s = setmetatable({
        api = world_api(world),
        storage = storage,
        selected_databases = selection.databases or {},
        selected_pages = selection.pages or {},
        max_pages_per_database = 200,
        max_depth = 3,
        request_budget = 40,
        ui = world.ui,
        syncOnePage = function(self, ctx)
            if ctx.bundle then return Sync.syncOnePage(self, ctx) end
            result.pages[ctx.page.id] = ctx
        end,
        writeBook = function(self, opts)
            local book = { opts = opts, docs = {}, chapters = {} }
            result.books[#result.books + 1] = book
            for index, chapter in ipairs(opts.chapters) do
                -- The user dismisses the sync just before this chapter.
                if world.cancel_at == index then self.sync_alive = false end
                local urls, why = chapter.load()
                if not urls then return false, why end
                book.chapters[#book.chapters + 1] = chapter.title
                book.docs[chapter.file] = chapter.render({})
            end
            if world.fail_book then return false, world.fail_book end
            h.fake_file(opts.output_path)
            return true
        end,
        showSyncReport = function(self, st, images)
            result.stats = st
            Sync.showSyncReport(self, st, images)
        end,
    }, { __index = Sync })
    s:runSync(run_opts or {})
    result.text = h.shown[#h.shown].text
    result.timeout = h.shown[#h.shown].timeout
    result.storage = storage
    return result
end

local function bundled(ids, extra)
    local entry = { id = "kb", name = "KB", bundled = {} }
    for _, id in ipairs(ids) do entry.bundled[id] = true end
    for k, v in pairs(extra or {}) do entry[k] = v end
    return { pages = { entry } }
end

describe("sync_bundles", function()
    local restore
    local function fresh() restore = h.reset_books(); h.fake_fs[NS] = "directory" end
    local function done() if restore then restore() end end

    local function run(fn)
        fresh()
        local ok, err = pcall(fn)
        done()
        if not ok then error(err, 0) end
    end

    -- D7 for bundle mode: a tree with nothing bundled syncs exactly as before.
    it("leaves_a_per_page_tree_unaffected", function()
        run(function()
            local _, plain = sync(book_world(), KB)
            local r = sync_bundle(book_world(), bundled({}))
            assert_eq(#r.books, 0)
            for id, ctx in pairs(plain) do
                local got = r.pages[id]
                assert_true(got ~= nil, id .. " synced")
                assert_eq(got.dir, ctx.dir, id)
                assert_eq(got.filename, ctx.filename, id)
                assert_eq(got.bundle, nil, id)
                assert_eq(PageTreeSig(got.references), PageTreeSig(ctx.references), id)
            end
        end)
    end)

    -- D14/D15: Foundation's book takes its 00_ book's place; its child page is
    -- a chapter, not a book; its database stays a folder of rows (D16).
    it("builds_a_subtree_into_its_heads_book", function()
        run(function()
            local r = sync_bundle(book_world(), bundled({ "p2" }))
            assert_eq(#r.books, 1)
            local book = r.books[1]
            assert_eq(book.opts.output_path, NS .. "/KB/02_Foundation/00_Foundation.epub")
            assert_eq(table.concat(book.chapters, ","), "Foundation,Child")
            assert_eq(r.pages.p3, nil, "a chapter is not built as a page")
            assert_true(r.pages.kb ~= nil and r.pages.p1 ~= nil, "pages outside the book are")
            assert_eq(r.pages.r2.dir, "KB/02_Foundation/02_Notes", "the database stays a folder")
            assert_eq(r.storage.pages.p2.path, "KB/02_Foundation/00_Foundation.epub")
            assert_eq(table.concat(r.storage.pages.p2.chapters, ","), "p2,p3")
            assert_eq(r.stats.new, 1)
        end)
    end)

    it("bundles_a_whole_tree_into_the_roots_book", function()
        run(function()
            local r = sync_bundle(book_world(), bundled({ "kb" }))
            assert_eq(r.books[1].opts.output_path, NS .. "/KB/00_KB.epub")
            assert_eq(table.concat(r.books[1].chapters, ","), "KB,Start here,Foundation,Child")
            assert_eq(r.pages.r1.dir, "KB/03_Concepts")
            assert_contains(r.books[1].docs["c001.xhtml"], "-&gt; 03_Concepts/")
        end)
    end)

    -- D18: links to chapters are in-book, others are unchanged.
    it("links_chapters_and_leaves_outside_targets", function()
        run(function()
            local r = sync_bundle(book_world(), bundled({ "p2" }))
            local head = r.books[1].docs["c001.xhtml"]
            assert_contains(head, '<p><a href="c002.xhtml">-&gt; Child</a></p>')
            assert_contains(head, '<a href="c002.xhtml">Child</a>')
            assert_contains(head, 'href="https://www.notion.so/p1"', "Start here is not in the book")
            assert_contains(head, "-&gt; 02_Notes/", "a database is named by its folder")
            assert_contains(r.books[1].docs["c002.xhtml"], "child text")
        end)
    end)

    it("rebuilds_nothing_when_nothing_changed", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local second = sync_bundle(book_world(), bundled({ "p2" }), first.storage)
            assert_eq(#second.books, 0)
            assert_eq(second.stats.unchanged >= 1, true)
            assert_eq(second.stats.updated, 0)
        end)
    end)

    it("rebuilds_the_whole_book_when_a_member_changes", function()
        local changes = {
            edit = function(w) w.children.p2[1].last_edited_time = "2026-03-03T00:00:00.000Z" end,
            add = function(w) table.insert(w.children.p2, 2, page_block("p5", "New", false)) end,
            remove = function(w) table.remove(w.children.p2, 1) end,
            rename = function(w) w.children.p2[1].child_page.title = "Child renamed" end,
            reorder = function(w)
                w.children.p2 = { db_block("db2", "Notes"), page_block("p3", "Child", false) }
            end,
            head_edit = function(w) w.children.kb[2].last_edited_time = "2026-03-03T00:00:00.000Z" end,
        }
        -- Two child pages, so removing one still leaves a book.
        local function base()
            local w = book_world()
            w.children.p2[#w.children.p2 + 1] = page_block("p6", "Second", false)
            return w
        end
        for name, change in pairs(changes) do
            run(function()
                local first = sync_bundle(base(), bundled({ "p2" }))
                local world = base()
                change(world)
                local second = sync_bundle(world, bundled({ "p2" }), first.storage)
                assert_eq(#second.books, 1, name .. " rebuilds the book")
                assert_eq(second.stats.updated, 1, name)
            end)
        end
    end)

    it("rebuilds_when_a_member_is_excluded", function()
        run(function()
            local function base()
                local w = book_world()
                w.children.p2[#w.children.p2 + 1] = page_block("p6", "Second", false)
                return w
            end
            local first = sync_bundle(base(), bundled({ "p2" }))
            local second = sync_bundle(base(), bundled({ "p2" }, { excluded = { p3 = true } }), first.storage)
            assert_eq(#second.books, 1)
            assert_eq(table.concat(second.books[1].chapters, ","), "Foundation,Second")
        end)
    end)

    -- A bundled page left with no page under it is a book of one: it syncs as
    -- the page it is, at the same path.
    it("a_book_left_with_one_page_syncs_as_that_page", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local world = book_world()
            table.remove(world.children.p2, 1)
            local second = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_eq(#second.books, 0)
            assert_eq(second.pages.p2.dir, "KB/02_Foundation")
            assert_eq(second.pages.p2.filename, "00_Foundation.epub")
        end)
    end)

    -- D19: the book is built with a visible placeholder, the page is a failure
    -- in the summary, and the next sync rebuilds it.
    it("a_member_that_cannot_be_fetched_is_a_placeholder_chapter", function()
        run(function()
            local world = book_world()
            world.fail_children = { p3 = "HTTP 502" }
            local r = sync_bundle(world, bundled({ "p2" }))
            assert_eq(#r.books, 1)
            assert_contains(r.books[1].docs["c002.xhtml"], "could not be fetched (HTTP 502)")
            assert_contains(r.books[1].docs["c002.xhtml"], 'class="ns-placeholder"')
            assert_eq(r.stats.failed, 1)
            assert_contains(r.text, "Failed: Child")
            assert_true(r.storage.pages.p2 ~= nil, "the book is recorded")
            local again = sync_bundle(book_world(), bundled({ "p2" }), r.storage)
            assert_eq(#again.books, 1, "retried on the next sync")
            assert_eq(again.stats.failed, 0)
        end)
    end)

    it("a_failed_build_keeps_the_old_record", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local before = first.storage.pages.p2.refs
            local world = book_world()
            world.children.p2[1].last_edited_time = "2026-03-03T00:00:00.000Z"
            world.fail_book = "archive error"
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_eq(r.storage.pages.p2.refs, before)
            assert_contains(r.text, "Failed: Foundation")
        end)
    end)

    -- D17: the per-page books of pages now in the book stay, with their
    -- records, and are reported until deleted; never as "no longer in Notion".
    it("reports_per_page_books_replaced_by_the_book", function()
        run(function()
            local storage = Storage:new(NS)
            storage.pages.p2 = { last_edited = EDITED, path = "KB/02_Foundation/00_Foundation.epub", root = "kb" }
            storage.pages.p3 = { last_edited = EDITED, path = "KB/02_Foundation/01_Child.epub", root = "kb" }
            h.fake_file(at "KB/02_Foundation/00_Foundation.epub")
            h.fake_file(at "KB/02_Foundation/01_Child.epub")
            local r = sync_bundle(book_world(), bundled({ "p2" }), storage)
            assert_eq(#r.books, 1, "switching rebuilds the head's book as the bundle")
            assert_eq(r.stats.updated, 1)
            assert_contains(r.text, "1 per-page book(s) replaced by a book, kept on device: 01_Child.epub")
            assert_not_contains(r.text, "no longer in Notion")
            assert_true(has "KB/02_Foundation/01_Child.epub", "never deleted")
            assert_true(r.storage.pages.p3 ~= nil, "its record is kept")

            -- Deleted by the user: the line goes, and so does the record.
            h.fake_fs[at "KB/02_Foundation/01_Child.epub"] = nil
            local again = sync_bundle(book_world(), bundled({ "p2" }), r.storage)
            assert_not_contains(again.text, "replaced by a book")
            assert_eq(again.storage.pages.p3, nil)
        end)
    end)

    it("switching_back_rebuilds_pages_and_reuses_kept_books", function()
        run(function()
            local storage = Storage:new(NS)
            storage.pages.p3 = { last_edited = EDITED, path = "KB/02_Foundation/01_Child.epub", root = "kb" }
            h.fake_file(at "KB/02_Foundation/01_Child.epub")
            local first = sync_bundle(book_world(), bundled({ "p2" }), storage)
            local back = sync_bundle(book_world(), bundled({}), first.storage)
            assert_eq(#back.books, 0)
            assert_true(back.pages.p2 ~= nil and back.pages.p3 ~= nil)
            assert_eq(back.pages.p3.filename, "01_Child.epub")
        end)
    end)

    -- D20: positions follow their chapters after a rebuild.
    it("moves_saved_positions_after_a_chapter_is_inserted_before", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local book = NS .. "/KB/02_Foundation/00_Foundation.epub"
            h.sidecars[book] = { last_xpointer = "/body/DocFragment[2]/body/p[1]/text().0" }
            local world = book_world()
            table.insert(world.children.p2, 1, page_block("p5", "Inserted", false))
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_eq(table.concat(r.books[1].chapters, ","), "Foundation,Inserted,Child")
            assert_eq(h.sidecars[book].last_xpointer, "/body/DocFragment[3]/body/p[1]/text().0")
            assert_eq(table.concat(r.storage.pages.p2.chapters, ","), "p2,p5,p3")
        end)
    end)

    it("reports_positions_left_in_a_removed_chapter", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local book = NS .. "/KB/02_Foundation/00_Foundation.epub"
            h.sidecars[book] = { last_xpointer = "/body/DocFragment[2]/body/p[1]" }
            local world = book_world()
            table.remove(world.children.p2, 1)
            table.insert(world.children.p2, 1, page_block("p5", "Other", false))
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_contains(r.text, "1 saved position(s) were in a removed chapter")
        end)
    end)

    it("does_not_rebuild_a_book_open_in_the_reader", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local world = book_world()
            world.children.p2[1].last_edited_time = "2026-03-03T00:00:00.000Z"
            world.ui = { document = { file = NS .. "/KB/02_Foundation/00_Foundation.epub" } }
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_eq(#r.books, 0)
            assert_contains(r.text, "Rebuilt once closed: Foundation")
            -- Closed: rebuilt on the next sync.
            world.ui = nil
            local again = sync_bundle(world, bundled({ "p2" }), r.storage)
            assert_eq(#again.books, 1)
        end)
    end)

    -- D21: a book's own budget; chapters past it are visible placeholders.
    it("stops_fetching_at_the_books_request_budget", function()
        run(function()
            local world = { pages = { kb = "KB" }, children = { kb = {} } }
            for i = 1, 405 do
                world.children.kb[i] = page_block("q" .. i, "Leaf " .. i, false)
            end
            local r = sync_bundle(world, bundled({ "kb" }))
            assert_eq(#r.books, 1)
            assert_eq(#r.books[1].chapters, 406)
            -- The root's own fetch is chapter 1; 400 requests reach chapter 400.
            assert_eq(r.stats.book_limited, 6)
            assert_contains(r.books[1].docs["c406.xhtml"], "reached its request limit")
            assert_not_contains(r.books[1].docs["c400.xhtml"], "reached its request limit")
            assert_contains(r.text, "6 chapter(s) not fetched: book request limit")
        end)
    end)

    it("a_cancel_mid_book_keeps_the_old_record", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local before = first.storage.pages.p2.refs
            local world = book_world()
            world.children.p2[1].last_edited_time = "2026-03-03T00:00:00.000Z"
            world.cancel_at = 2
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_true(r.stats.cancelled)
            assert_contains(r.text, "Sync cancelled")
            assert_eq(r.storage.pages.p2.refs, before)
        end)
    end)
end)

describe("sync_bundles_review", function()
    local restore
    local function run(fn)
        restore = h.reset_books()
        h.fake_fs[NS] = "directory"
        local ok, err = pcall(fn)
        restore()
        if not ok then error(err, 0) end
    end
    -- Foundation with two child pages that are listed by the walk.
    local function listed_world()
        local w = book_world()
        w.children.p2 = {
            page_block("p3", "Child", true), page_block("p6", "Second", true), db_block("db2", "Notes"),
        }
        w.children.p3, w.children.p6 = {}, {}
        return w
    end

    -- F1: a walk that lost a member to a failed listing must not shrink an
    -- existing book; the member would come back next sync, and its saved
    -- positions would be remapped onto the wrong chapter.
    it("an_incomplete_walk_does_not_shrink_an_existing_book", function()
        run(function()
            local first = sync_bundle(listed_world(), bundled({ "p2" }))
            assert_eq(table.concat(first.storage.pages.p2.chapters, ","), "p2,p3,p6")
            local world = listed_world()
            world.fail_children = { p3 = "HTTP 500" }
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_eq(#r.books, 0, "the book is not rebuilt")
            assert_eq(table.concat(r.storage.pages.p2.chapters, ","), "p2,p3,p6")
            assert_contains(r.text, "Not rebuilt, page tree incomplete: Foundation")
        end)
    end)

    it("an_incomplete_walk_does_not_turn_a_book_back_into_a_page", function()
        run(function()
            local w0 = listed_world()
            table.remove(w0.children.p2, 2)
            local first = sync_bundle(w0, bundled({ "p2" }))
            local world = listed_world()
            table.remove(world.children.p2, 2)
            world.fail_children = { p3 = "HTTP 500" }
            local r = sync_bundle(world, bundled({ "p2" }), first.storage)
            assert_eq(r.pages.p2, nil, "not rebuilt as one page")
            assert_eq(#r.books, 0)
            assert_eq(table.concat(r.storage.pages.p2.chapters, ","), "p2,p3")
        end)
    end)

    it("a_depth_capped_walk_still_builds_a_new_book", function()
        run(function()
            local world = listed_world()
            world.children.p3 = { page_block("p7", "Deep", true) }
            world.children.p7 = { page_block("p8", "Deeper", true) }
            world.children.p8 = { page_block("p9", "Deepest", true) }
            world.children.p9 = { page_block("p10", "Too deep", false) }
            local r = sync_bundle(world, bundled({ "p2" }))
            assert_eq(#r.books, 1)
        end)
    end)

    -- F2: the book's budget running out inside a chapter's own pagination is
    -- the book limit (D21), not a failure: no rebuild loop.
    it("a_chapter_cut_by_the_book_budget_is_limited_not_failed", function()
        run(function()
            local world = { pages = { kb = "KB" }, children = { kb = {} }, paged = { q399 = true } }
            for i = 1, 399 do world.children.kb[i] = page_block("q" .. i, "Leaf " .. i, false) end
            local r = sync_bundle(world, bundled({ "kb" }))
            assert_eq(r.stats.failed, 0)
            assert_eq(r.stats.book_limited, 1)
            assert_contains(r.books[1].docs["c400.xhtml"], "reached its request limit")
            local again = sync_bundle(world, bundled({ "kb" }), r.storage)
            assert_eq(#again.books, 0, "an unchanged book is not rebuilt again")
        end)
    end)

    -- F3: per-page books are "replaced" only once the book holds their pages.
    local function switching_storage()
        local storage = Storage:new(NS)
        storage.pages.p2 = { last_edited = EDITED, path = "KB/02_Foundation/00_Foundation.epub", root = "kb" }
        storage.pages.p3 = { last_edited = EDITED, path = "KB/02_Foundation/01_Child.epub", root = "kb" }
        h.fake_file(at "KB/02_Foundation/00_Foundation.epub")
        h.fake_file(at "KB/02_Foundation/01_Child.epub")
        return storage
    end

    it("does_not_report_replaced_books_when_the_book_failed_to_build", function()
        run(function()
            local world = book_world()
            world.fail_book = "archive error"
            local r = sync_bundle(world, bundled({ "p2" }), switching_storage())
            assert_not_contains(r.text, "replaced by a book")
        end)
    end)

    it("does_not_report_replaced_books_while_the_book_waits_to_be_closed", function()
        run(function()
            local world = book_world()
            world.ui = { document = { file = at "KB/02_Foundation/00_Foundation.epub" } }
            local r = sync_bundle(world, bundled({ "p2" }), switching_storage())
            assert_contains(r.text, "Rebuilt once closed")
            assert_not_contains(r.text, "replaced by a book")
        end)
    end)

    it("the_debug_sync_neither_reports_nor_forgets_replaced_books", function()
        run(function()
            local storage = switching_storage()
            local first = sync_bundle(book_world(), bundled({ "p2" }), storage)
            h.fake_fs[at "KB/02_Foundation/01_Child.epub"] = nil
            local r = sync_bundle(book_world(), bundled({ "p2" }), first.storage, { max_pages = 1 })
            assert_not_contains(r.text, "replaced by a book")
            assert_true(r.storage.pages.p3 ~= nil, "a debug sync forgets nothing")
        end)
    end)

    -- F4: a failed remap is a problem the user sees, not just a log line.
    it("reports_a_failed_remap_and_keeps_the_report_on_screen", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            local world = book_world()
            table.insert(world.children.p2, 1, page_block("p5", "Inserted", false))
            local real_open = h.DocSettings.open
            h.DocSettings.open = function() error("sidecar unreadable") end
            local ok, r = pcall(sync_bundle, world, bundled({ "p2" }), first.storage)
            h.DocSettings.open = real_open
            if not ok then error(r, 0) end
            assert_contains(r.text, "Saved positions not moved: Foundation")
            assert_eq(r.timeout, nil)
            assert_true(h.logger.logged("warn", "could not move saved positions"))
        end)
    end)
end)

describe("bundle_picker", function()
    local function root_page(id, title)
        return { id = id, parent = { type = "workspace", workspace = true }, properties = title_props(title) }
    end
    local KIDS = {
        kb = { page_block("p1", "Start here", false), page_block("p2", "Foundation", true) },
        p2 = { page_block("p3", "Child", true) },
        p3 = { page_block("p4", "Deep", false) },
    }
    local function open(selected)
        h.shown = {}
        local saved = {}
        local s = setmetatable({
            api = {
                getRootPages = function() return true, { root_page("kb", "KB") }, false end,
                getPageTitle = NotionAPI.getPageTitle,
                getBlockChildren = function(_, id)
                    return true, { results = KIDS[id] or {}, has_more = false }
                end,
            },
            settings = { saveSetting = function(_, k, v) saved[k] = v end, flush = function() end },
            selected_pages = selected,
            selected_databases = {},
        }, { __index = Sync })
        s:showPageSelector()
        return s, saved
    end
    local function dialog() return h.shown[#h.shown] end
    local function row(needle)
        for _, r in ipairs(dialog().buttons) do
            if r[1].text:find(needle, 1, true) then return r end
        end
        error("no row matching " .. needle)
    end

    it("toggles_a_subtree_into_one_book_and_saves_it", function()
        local _, saved = open({ { id = "kb", name = "KB" } })
        row("KB")[2].callback()
        row("Foundation")[2].callback()
        assert_eq(dialog().buttons[1][1].text, "   One book: Foundation and its subpages")
        dialog().buttons[1][1].callback()
        assert_eq(dialog().buttons[1][1].text, "✓ One book: Foundation and its subpages")
        row("Back")[1].callback()
        row("Back")[1].callback()
        assert_eq(row("KB")[2].text, "1 book(s) ›")
        row("Save")[1].callback()
        assert_eq(saved.selected_pages[1].bundled.p2, true)
    end)

    -- D14: the outermost book wins, so a page inside one says so.
    it("shows_the_book_a_page_is_already_in", function()
        open({ { id = "kb", name = "KB", bundled = { p2 = true } } })
        row("KB")[2].callback()
        row("Foundation")[2].callback()
        row("Child")[2].callback()
        assert_eq(dialog().buttons[1][1].text, "In the book of Foundation")
        assert_eq(dialog().buttons[1][1].enabled, false)
    end)

    it("untoggling_removes_the_set", function()
        local _, saved = open({ { id = "kb", name = "KB", bundled = { p2 = true } } })
        row("KB")[2].callback()
        row("Foundation")[2].callback()
        dialog().buttons[1][1].callback()
        row("Back")[1].callback()
        row("Back")[1].callback()
        row("Save")[1].callback()
        assert_eq(saved.selected_pages[1].bundled, nil)
    end)

    -- F8: a page ticked before its ancestor can still be unticked.
    it("a_ticked_page_inside_another_book_can_be_unticked", function()
        local _, saved = open({ { id = "kb", name = "KB", bundled = { kb = true, p2 = true } } })
        row("KB")[2].callback()
        row("Foundation")[2].callback()
        assert_eq(dialog().buttons[1][1].text, "✓ One book: Foundation (inside the book of KB)")
        dialog().buttons[1][1].callback()
        assert_eq(dialog().buttons[1][1].text, "In the book of KB")
        row("Back")[1].callback()
        row("Back")[1].callback()
        row("Save")[1].callback()
        assert_eq(saved.selected_pages[1].bundled.p2, nil)
        assert_eq(saved.selected_pages[1].bundled.kb, true)
    end)
end)

--------------------------------------------------------------------------------
-- syncBundle, for real: chapters, images and progress into the fake archiver
--------------------------------------------------------------------------------

describe("syncBundle_output", function()
    local tmpdir = (os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"):gsub("\\", "/")
    local Bundle = h.load_plugin("bundle")
    local PNG = "\137PNG\13\10\26\10" .. string.rep("x", 60)

    local function image(url)
        return { id = "img-" .. url, type = "image", has_children = false,
            image = { type = "external", external = { url = url } } }
    end

    -- Foundation (p2) with one child (p3); both use "shared.png", p3 also "own.png".
    local function run_book(over)
        over = over or {}
        h.archives = {}
        local nodes = {
            { kind = "page", id = "p2", title = "Foundation", last_edited = EDITED,
              dir = "KB/02_Foundation", filename = "00_Foundation.epub", parent = "kb" },
            { kind = "page", id = "p3", title = "Child", last_edited = EDITED,
              dir = "KB/02_Foundation", filename = "01_Child.epub", parent = "p2" },
        }
        local book = Bundle.plan(nodes, { p2 = true })[1]
        local content = {
            p2 = { page_block("p3", "Child", false), image("https://x/shared.png") },
            p3 = { image("https://x/shared.png"), image("https://x/own.png") },
        }
        local storage = Storage:new(tmpdir)
        storage.getOutputPath = function(_, filename) return tmpdir .. "/ns_bundle_" .. filename end
        local fetched, ticks, dumped = {}, {}, {}
        local s
        s = setmetatable({
            api = {
                getBlockChildren = function(_, id)
                    return true, { has_more = false, results = content[id] or {} }
                end,
            },
            storage = storage,
            max_depth = 3,
            request_budget = 40,
            sync_alive = true,
            tick = function(self, text)
                ticks[#ticks + 1] = text
                return self.sync_alive
            end,
            writeDebugFile = function(_, name, text) dumped[name] = text end,
        }, { __index = Sync })
        local stats = fake_stats { book_limited = 0, unmapped = 0, rebuild_deferred = {}, remap_failed = {} }
        s:guardedSyncOnePage({
            index = 1, count = 1, stats = stats, opts = over.opts or {},
            image_manager = { fetch = function(_, url)
                fetched[#fetched + 1] = url
                if over.cancel_after_image and #fetched >= over.cancel_after_image then s.sync_alive = false end
                return PNG, "image/png"
            end },
        }, {
            page = { id = "p2", last_edited_time = EDITED },
            title = "Foundation", filename = "00_Foundation.epub", dir = "KB/02_Foundation",
            root = "kb", author = "KB", bundle = book, db_references = {},
            page_index = 1, page_count = 1,
        })
        local writer = h.archives[#h.archives]
        return { stats = stats, writer = writer, fetched = fetched, ticks = ticks, dumped = dumped,
            storage = storage }
    end

    it("writes_chapters_and_images_through_the_real_book_builder", function()
        local r = run_book()
        assert_eq(r.stats.new, 1, "built: " .. table.concat(r.stats.failed_titles, ","))
        local paths = table.concat(r.writer:entryPaths(), ",")
        for _, p in ipairs { "OEBPS/c001.xhtml", "OEBPS/c002.xhtml", "OEBPS/images/img00001.png",
            "OEBPS/images/img00002.png", "OEBPS/toc.ncx", "OEBPS/content.opf" } do
            assert_contains(paths, p)
        end
        assert_not_contains(paths, "img00003", "the shared image is embedded once")
        assert_eq(table.concat(r.fetched, ","), "https://x/shared.png,https://x/own.png")
        assert_contains(r.writer:entry("OEBPS/c002.xhtml").content, 'src="images/img00001.png"')
        assert_contains(r.writer:entry("OEBPS/c001.xhtml").content, '<a href="c002.xhtml">-&gt; Child</a>')
        assert_eq(table.concat(r.storage.pages.p2.chapters, ","), "p2,p3")
    end)

    it("reports_progress_in_the_fixed_three_line_shape", function()
        local r = run_book()
        local saw_image = false
        for _, text in ipairs(r.ticks) do
            local _, newlines = text:gsub("\n", "")
            assert_eq(newlines, 2, "three lines: " .. text)
            if text:find("Chapter 2/2, image 2", 1, true) then saw_image = true end
        end
        assert_true(saw_image, "image progress is reported per chapter")
    end)

    it("a_cancel_during_an_image_fails_the_book_cleanly", function()
        local r = run_book { cancel_after_image = 1 }
        assert_true(r.stats.cancelled)
        assert_eq(r.stats.new, 0)
        assert_eq(r.storage.pages.p2, nil, "nothing recorded")
    end)

    -- F7: the debug sync dumps the first chapter of a book it reaches.
    it("the_debug_sync_dumps_the_first_chapter", function()
        local r = run_book { opts = { dump_xhtml = true } }
        assert_contains(r.dumped["notionsync-debug.xhtml"] or "", '<h1 class="ns-title">Foundation</h1>')
        assert_contains(r.dumped["notionsync-debug-blocks.txt"] or "", "child_page")
    end)
end)

-- D22 for a book: any member edited just before the fetch rechecks it.
describe("sync_bundles_recheck", function()
    local function run(fn)
        local restore = h.reset_books()
        h.fake_fs[NS] = "directory"
        local ok, err = pcall(fn)
        restore()
        if not ok then error(err, 0) end
    end

    it("a_book_whose_chapter_was_just_edited_is_rebuilt_next_sync", function()
        run(function()
            -- Once, so both syncs see the same string (PR #22 review F3): a
            -- minute rollover between them would test "relinked" instead.
            local just_now = os.date("!%Y-%m-%dT%H:%M:00.000Z")
            local function world()
                local w = book_world()
                w.children.p2[1].last_edited_time = just_now
                return w
            end
            local first = sync_bundle(world(), bundled({ "p2" }))
            assert_eq(#first.books, 1)
            assert_eq(first.storage.pages.p2.recheck, true)
            local second = sync_bundle(world(), bundled({ "p2" }), first.storage)
            assert_eq(#second.books, 1)
            assert_eq(second.stats.updated, 1)
            assert_eq(second.storage.pages.p2.refs, first.storage.pages.p2.refs)
        end)
    end)

    it("a_book_of_old_edits_is_settled", function()
        run(function()
            local first = sync_bundle(book_world(), bundled({ "p2" }))
            assert_eq(first.storage.pages.p2.recheck, nil)
            first.storage.pages.p2.recheck = true
            local second = sync_bundle(book_world(), bundled({ "p2" }), first.storage)
            assert_eq(#second.books, 1)
            assert_eq(second.stats.updated, 1)
            assert_eq(second.storage.pages.p2.recheck, nil)
            local third = sync_bundle(book_world(), bundled({ "p2" }), first.storage)
            assert_eq(#third.books, 0)
        end)
    end)
end)

-- KOReader v2026.07.1 names a plugin after its folder and logs a warning on
-- every start when _meta.lua still sets `name`.
describe("plugin_meta", function()
    it("has_no_name_field", function()
        local meta = h.load_plugin("_meta")
        assert_eq(meta.name, nil)
        assert_true(type(meta.fullname) == "string" and meta.fullname ~= "")
    end)

    it("main_keeps_the_folder_name", function()
        assert_eq(Sync.name, "notionsync")
    end)
end)

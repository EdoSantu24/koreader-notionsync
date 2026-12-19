--
-- Page-tree discovery (PLAN.md Phase 2).
--
-- Driven by a fake api and a real in-memory storage, so the names asserted here
-- are the ones the device would get. No network, no KOReader.
--

local h = require("spec.helper")
local PageTree = h.load_plugin("pagetree")
local Storage = h.load_plugin("storage")
local NotionAPI = h.load_plugin("api")

local S = Storage:new("/tmp/notion_sync")

--------------------------------------------------------------------------------
-- fake api
--------------------------------------------------------------------------------

-- children = { [block_id] = { {results=..., has_more=..., next_cursor=...}, ... } }
-- Each entry is the list of cursor pages returned for that parent, in order.
-- pages = { [page_id] = { title = ..., edited = ... } } for GET /v1/pages.
local function fake_api(children, pages, opts)
    opts = opts or {}
    return {
        calls = {},
        cursors = {},
        page_calls = {},
        getPage = function(self, page_id)
            self.page_calls[#self.page_calls + 1] = page_id
            if opts.fail_page then return false, opts.fail_page end
            local p = (pages or {})[page_id] or { title = "Root", edited = "2026-01-01T00:00:00.000Z" }
            return true, {
                id = page_id,
                last_edited_time = p.edited,
                properties = {
                    title = { type = "title", title = { { plain_text = p.title } } },
                },
            }
        end,
        getPageTitle = NotionAPI.getPageTitle,
        getBlockChildren = function(self, block_id, start_cursor)
            self.calls[#self.calls + 1] = block_id
            -- `false` rather than nil, so a missing cursor keeps its index.
            self.cursors[#self.calls] = start_cursor or false

            if opts.fail_on and opts.fail_on[block_id] then
                return false, opts.fail_on[block_id]
            end

            local list = children[block_id]
            if not list then
                return true, { results = {}, has_more = false }
            end
            local n = 0
            for _, seen in ipairs(self.calls) do
                if seen == block_id then n = n + 1 end
            end
            return true, list[math.min(n, #list)]
        end,
    }
end

local function one(results) return { { results = results, has_more = false } } end

-- A child_page block. has_children defaults to true, as Notion reports for any
-- page with content (Phase 0).
local function cp(id, title, edited, has_children)
    if has_children == nil then has_children = true end
    return {
        id = id, type = "child_page", has_children = has_children,
        last_edited_time = edited or ("edited-" .. id),
        child_page = { title = title or id },
    }
end

local function db(id, title)
    return {
        id = id, type = "child_database", has_children = false,
        last_edited_time = "edited-" .. id,
        child_database = { title = title or id },
    }
end

local function para(id)
    return { id = id, type = "paragraph", has_children = false, paragraph = { rich_text = {} } }
end

local function ids(nodes)
    local out = {}
    for _, n in ipairs(nodes) do out[#out + 1] = n.id end
    return table.concat(out, ",")
end

local function by_id(nodes)
    local out = {}
    for _, n in ipairs(nodes) do out[n.id] = n end
    return out
end

local function count(list, id)
    local n = 0
    for _, v in ipairs(list) do if v == id then n = n + 1 end end
    return n
end

-- The knowledge-base shape from PLAN.md section 2, cut down.
local function kb_api()
    return fake_api({
        root = one {
            para("intro"),
            cp("start", "Start here", "t-start", false),
            cp("found", "Foundation", "t-found"),
            db("concepts", "Concepts"),
            cp("map", "Systems: map and reading path", "t-map"),
        },
        found = one {
            para("f-intro"),
            cp("f1", "1.1 The fleet and its people", "t-f1", false),
            cp("f2", "1.2 Anatomy of a solar plant's OT", "t-f2", false),
        },
        -- has_children is true, but there are no subpages: still a file.
        map = one { para("m1"), para("m2") },
    }, { root = { title = "Nordic Solar IT-OT Knowledge Base", edited = "t-root" } })
end

--------------------------------------------------------------------------------

describe("pagetree_layout", function()
    it("returns_nodes_in_reading_order", function()
        local nodes, meta = PageTree.walk(kb_api(), S, "root")
        assert_eq(ids(nodes), "root,start,found,f1,f2,concepts,map")
        assert_true(meta.complete)
        assert_eq(meta.nodes, 7)
    end)

    it("lays_out_the_tree_as_in_the_plan", function()
        local n = by_id((PageTree.walk(kb_api(), S, "root")))
        local R = "Nordic_Solar_IT-OT_Knowledge_Base"
        assert_eq(n.root.dir, R)
        assert_eq(n.root.filename, "00_" .. R .. ".epub")
        assert_eq(n.start.dir, R)
        assert_eq(n.start.filename, "01_Start_here.epub")
        assert_eq(n.found.dir, R .. "/02_Foundation")
        assert_eq(n.found.filename, "00_Foundation.epub")
        assert_eq(n.f1.dir, R .. "/02_Foundation")
        assert_eq(n.f1.filename, "01_1.1_The_fleet_and_its_people.epub")
        assert_eq(n.f2.filename, "02_1.2_Anatomy_of_a_solar_plant's_OT.epub")
        assert_eq(n.map.dir, R)
        assert_eq(n.map.filename, "04_Systems_map_and_reading_path.epub")
    end)

    it("records_kind_and_parent", function()
        local n = by_id((PageTree.walk(kb_api(), S, "root")))
        assert_eq(n.root.parent, nil)
        assert_eq(n.found.parent, "root")
        assert_eq(n.f1.parent, "found")
        assert_eq(n.root.kind, "page")
        assert_eq(n.concepts.kind, "database")
    end)

    -- Only the small record survives the walk, never block JSON.
    -- Same fallback as the root and database rows, so Phase 3 never builds a
    -- book with an empty title.
    it("an_untitled_child_is_named_untitled", function()
        local page = by_id((PageTree.walk(fake_api({ root = one { cp("u", "", nil, false) } }), S, "root")))
        assert_eq(page.u.title, "Untitled")
        assert_eq(page.u.filename, "01_Untitled.epub")
        local base = by_id((PageTree.walk(fake_api({ root = one { db("d", "") } }), S, "root")))
        assert_eq(base.d.title, "Untitled")
        assert_eq(base.d.dir, "Root/01_Untitled")
    end)

    it("keeps_only_the_record_fields", function()
        local nodes = PageTree.walk(kb_api(), S, "root")
        local allowed = {
            kind = true, id = true, title = true, last_edited = true,
            dir = true, filename = true, parent = true,
        }
        for _, node in ipairs(nodes) do
            for key in pairs(node) do
                assert_true(allowed[key], "unexpected field " .. tostring(key))
            end
        end
    end)

    -- The root stays a folder even with no subpages, so a first subpage added
    -- later does not move its book.
    it("a_root_without_subpages_is_still_a_folder", function()
        local api = fake_api({ root = one { para("p") } }, { root = { title = "Lone" } })
        local nodes = PageTree.walk(api, S, "root")
        assert_eq(#nodes, 1)
        assert_eq(nodes[1].dir, "Lone")
        assert_eq(nodes[1].filename, "00_Lone.epub")
    end)

    -- relativeDirectory re-sanitises every segment; a walk's dirs must come back
    -- unchanged or the book lands somewhere the record does not point.
    it("every_dir_is_unchanged_by_relativeDirectory", function()
        local api = fake_api({
            root = one { cp("a", "CON", nil, true), db("d", "  .weird:: name..  ") },
            a = one { cp("a1", "x/../y", nil, false) },
        }, { root = { title = "Root: with/slash" } })
        local nodes = PageTree.walk(api, S, "root")
        for _, node in ipairs(nodes) do
            assert_eq(S:relativeDirectory(node.dir), node.dir)
        end
        assert_eq(by_id(nodes).a.dir, "Root_with_slash/01_CON")
        assert_eq(by_id(nodes).a.filename, "00_CON.epub")
    end)
end)

describe("pagetree_timestamps", function()
    it("takes_child_timestamps_from_the_child_page_block", function()
        local api = kb_api()
        local n = by_id((PageTree.walk(api, S, "root")))
        assert_eq(n.found.last_edited, "t-found")
        assert_eq(n.f1.last_edited, "t-f1")
        assert_eq(n.found.title, "Foundation")
        assert_eq(#api.page_calls, 1, "only the root may cost a GET /v1/pages")
        assert_eq(api.page_calls[1], "root")
    end)

    it("takes_the_root_title_and_timestamp_from_getPage", function()
        local n = by_id((PageTree.walk(kb_api(), S, "root")))
        assert_eq(n.root.last_edited, "t-root")
        assert_eq(n.root.title, "Nordic Solar IT-OT Knowledge Base")
    end)

    -- A page Notion says is empty needs no request to learn that it is a file.
    it("does_not_list_a_page_without_children", function()
        local api = kb_api()
        PageTree.walk(api, S, "root")
        assert_eq(count(api.calls, "start"), 0)
        assert_eq(count(api.calls, "f1"), 0)
        -- getPage + root + found + map
        assert_eq(#api.calls + #api.page_calls, 4)
    end)
end)

describe("pagetree_pagination", function()
    it("follows_next_cursor_and_numbers_across_pages", function()
        local api = fake_api({
            root = {
                { results = { cp("a", "A", nil, false) }, has_more = true, next_cursor = "cur1" },
                { results = { cp("b", "B", nil, false) }, has_more = false },
            },
        })
        local nodes, meta = PageTree.walk(api, S, "root")
        assert_eq(ids(nodes), "root,a,b")
        assert_eq(by_id(nodes).b.filename, "02_B.epub")
        assert_eq(api.cursors[2], "cur1")
        assert_eq(meta.requests, 3)
    end)

    -- rapidjson decodes JSON null to a sentinel, not nil, so a truthiness test
    -- on next_cursor would spin until the budget ran out.
    -- has_more says "more", but the cursor is the null sentinel: only the
    -- type(cursor) guard stops the loop.
    it("stops_on_a_null_sentinel_cursor_even_when_has_more", function()
        local NULL = setmetatable({}, { __tostring = function() return "null" end })
        local api = fake_api({
            root = { { results = { cp("a", "A", nil, false) }, has_more = true, next_cursor = NULL } },
        })
        local nodes, meta = PageTree.walk(api, S, "root")
        assert_eq(#nodes, 2)
        assert_eq(meta.requests, 2, "a non-string cursor must end pagination")
        assert_true(meta.complete)
    end)

    it("stops_on_a_null_sentinel_cursor", function()
        local NULL = setmetatable({}, { __tostring = function() return "null" end })
        local api = fake_api({
            root = { { results = { cp("a", "A", nil, false) }, has_more = NULL, next_cursor = NULL } },
        })
        local nodes, meta = PageTree.walk(api, S, "root")
        assert_eq(#nodes, 2)
        assert_eq(meta.requests, 2, "a non-string cursor must end pagination")
        assert_false(meta.truncated)
        assert_true(meta.complete)
    end)
end)

describe("pagetree_databases", function()
    -- D5: a database is a folder for its rows, which this walk never reads.
    it("a_database_is_a_folder_and_is_not_walked", function()
        local api = kb_api()
        local n = by_id((PageTree.walk(api, S, "root")))
        assert_eq(n.concepts.dir, "Nordic_Solar_IT-OT_Knowledge_Base/03_Concepts")
        assert_eq(n.concepts.filename, nil)
        assert_eq(n.concepts.last_edited, "edited-concepts")
        assert_eq(count(api.calls, "concepts"), 0)
    end)
end)

describe("pagetree_exclusions", function()
    -- D4: an excluded subtree is not walked, costs nothing, and is reported.
    it("an_excluded_subtree_costs_no_requests", function()
        local api = kb_api()
        local nodes, meta = PageTree.walk(api, S, "root", { excluded = { found = true } })
        assert_eq(ids(nodes), "root,start,concepts,map")
        assert_eq(count(api.calls, "found"), 0)
        assert_eq(#meta.excluded, 1)
        assert_eq(meta.excluded[1].id, "found")
        assert_eq(meta.excluded[1].path, "Nordic_Solar_IT-OT_Knowledge_Base/02_Foundation")
        assert_true(meta.complete, "an exclusion is not an incomplete walk")
    end)

    -- Excluding a page leaves a gap rather than renumbering -- and so renaming --
    -- every later sibling.
    it("excluding_a_page_does_not_renumber_its_siblings", function()
        local n = by_id((PageTree.walk(kb_api(), S, "root", { excluded = { start = true } })))
        assert_eq(n.map.filename, "04_Systems_map_and_reading_path.epub")
        assert_eq(n.found.dir, "Nordic_Solar_IT-OT_Knowledge_Base/02_Foundation")
    end)

    -- Phases 5-6 match records against the excluded path, so a database
    -- shortened to leave room for its rows must report the shortened name.
    it("an_excluded_shortened_database_reports_its_real_path", function()
        local function api()
            return fake_api({
                root = one { db("d", string.rep("Database title words ", 5)) },
            }, { root = { title = string.rep("r", 70) } })
        end
        local synced = by_id((PageTree.walk(api(), S, "root"))).d.dir
        assert_true(#synced < #(string.rep("r", 70) .. "/01_") + 80, "fixture must force shortening")
        local _, meta = PageTree.walk(api(), S, "root", { excluded = { d = true } })
        assert_eq(meta.excluded[1].path, synced)
    end)

    -- Shortening must keep collision id suffixes, or two same-titled databases
    -- that swap places would each be renamed onto the other's old folder.
    it("a_shortened_database_keeps_its_collision_suffix", function()
        local title = string.rep("Database title words ", 5)
        local a = db("aaaaaaaa1111", title)
        local b = db("bbbbbbbb2222", title)
        local root = { root = { title = string.rep("r", 70) } }
        local before = by_id((PageTree.walk(fake_api({ root = one { a, b } }, root), S, "root")))
        local after = by_id((PageTree.walk(fake_api({ root = one { b, a } }, root), S, "root")))
        assert_match(before.aaaaaaaa1111.dir, "_aaaaaaaa$")
        assert_match(before.bbbbbbbb2222.dir, "_bbbbbbbb$")
        assert_true(after.aaaaaaaa1111.dir ~= before.bbbbbbbb2222.dir, "a swap must not rename onto a sibling's old name")
        local room = PageTree.MAX_PATH_BYTES - #before.aaaaaaaa1111.dir - 1
        assert_true(room >= Storage.MAX_NAME_BYTES + #".epub", "rows must still fit")
    end)

    it("an_excluded_database_is_dropped", function()
        local nodes = PageTree.walk(kb_api(), S, "root", { excluded = { concepts = true } })
        assert_eq(by_id(nodes).concepts, nil)
    end)

    -- Phase 6: an id hand-edited into the settings file undashed or in upper
    -- case must still exclude the dashed id on the child_page block.
    it("matches_an_excluded_id_written_without_dashes", function()
        local api = fake_api({ root = one { cp("ab-cd", "Kept out", nil, true), cp("x", "Kept", nil, false) } })
        local nodes, meta = PageTree.walk(api, S, "root", { excluded = { ABCD = true } })
        assert_eq(ids(nodes), "root,x")
        assert_eq(count(api.calls, "ab-cd"), 0)
        assert_eq(meta.excluded[1].id, "ab-cd")
    end)

    -- Only true excludes: a hand edit to false means "included".
    it("does_not_exclude_an_id_set_to_false", function()
        local nodes = PageTree.walk(kb_api(), S, "root", { excluded = { start = false } })
        assert_true(by_id(nodes).start ~= nil)
    end)

    -- PR #20 review F1: nor does any other truthy value, as in the picker,
    -- which would otherwise show the page ticked while the sync left it out.
    it("does_not_exclude_a_non_boolean_value", function()
        local nodes, meta = PageTree.walk(kb_api(), S, "root",
            { excluded = { start = "false", concepts = 1 } })
        assert_true(by_id(nodes).start ~= nil)
        assert_true(by_id(nodes).concepts ~= nil)
        assert_eq(#meta.excluded, 0)
    end)
end)

describe("pagetree_list_children", function()
    -- The Phase 6 picker's listing: one page's children, not a walk.
    it("lists_pages_and_databases_in_order_across_cursors", function()
        local api = fake_api({
            p = {
                { results = { cp("a", "A"), para("x") }, has_more = true, next_cursor = "c1" },
                { results = { db("d", "D"), cp("b", "B", nil, false) }, has_more = false },
            },
        })
        local kids = PageTree.listChildren(api, "p")
        assert_eq(ids(kids), "a,d,b")
        assert_eq(kids[2].kind, "database")
        assert_eq(kids[3].has_children, false)
        assert_eq(#api.calls, 2)
        assert_eq(count(api.calls, "a"), 0, "children of children are not listed")
    end)

    it("reports_a_failed_listing", function()
        local kids, reason, failed = PageTree.listChildren(fake_api({}, nil, { fail_on = { p = "rate_limited" } }), "p")
        assert_eq(kids, nil)
        assert_eq(reason, "rate_limited")
        assert_true(failed)
    end)

    -- A server that kept returning has_more with a fresh cursor would
    -- otherwise list forever on the picker.
    it("stops_after_the_request_cap", function()
        local api = {
            n = 0,
            getBlockChildren = function(self)
                self.n = self.n + 1
                return true, { results = {}, has_more = true, next_cursor = "c" .. self.n }
            end,
        }
        h.logger.reset()
        local kids, reason = PageTree.listChildren(api, "p")
        assert_eq(kids, nil)
        assert_contains(reason, "too many")
        assert_eq(api.n, PageTree.LIST_REQUEST_CAP)
        -- PR #20 review F5: the picker shows only the reason; crash.log says which page.
        assert_true(h.logger.logged("warn", "listing stopped at"), "the cap is logged")
        assert_true(h.logger.logged("warn", "for p"), "with the page id")
    end)
end)

describe("pagetree_width", function()
    local function wide_api(n_root, n_folder)
        local kids = { cp("folder", "Folder") }
        for i = 2, n_root do kids[#kids + 1] = cp("r" .. i, "Root kid " .. i, nil, false) end
        local fkids = {}
        for i = 1, n_folder do fkids[#fkids + 1] = cp("f" .. i, "Kid " .. i, nil, false) end
        return fake_api({ root = one(kids), folder = one(fkids) }, { root = { title = "Big" } })
    end

    -- With 100+ children "00_X" would sort AFTER "001_A" ("_" > any digit), so
    -- a parent's own file takes its children's width.
    it("the_00_file_takes_the_width_of_100_plus_children", function()
        local nodes = PageTree.walk(wide_api(120, 100), S, "root")
        local n = by_id(nodes)
        assert_eq(n.root.filename, "000_Big.epub")
        assert_eq(n.folder.dir, "Big/001_Folder")
        assert_eq(n.folder.filename, "000_Folder.epub")
        assert_eq(n.f1.filename, "001_Kid_1.epub")
        assert_eq(n.f100.filename, "100_Kid_100.epub")
        assert_eq(n.r120.filename, "120_Root_kid_120.epub")
        assert_true(n.folder.filename < n.f1.filename, "00_ must sort first")
    end)

    -- Each folder takes its OWN children's width, not its siblings'.
    it("a_small_folder_inside_a_wide_one_keeps_width_two", function()
        local n = by_id((PageTree.walk(wide_api(120, 3), S, "root")))
        assert_eq(n.folder.filename, "00_Folder.epub")
        assert_eq(n.f1.filename, "01_Kid_1.epub")
    end)
end)

describe("pagetree_caps", function()
    local function chain_api()
        return fake_api({
            root = one { cp("a", "A") },
            a = one { cp("b", "B") },
            b = one { cp("c", "C") },
            c = one { cp("d", "D", nil, false) },
        })
    end

    -- A page at max_depth is still listed, so it is laid out as the folder it
    -- is; only its children are dropped, and that is reported.
    it("caps_depth_and_reports_it", function()
        local nodes, meta = PageTree.walk(chain_api(), S, "root", { max_depth = 2 })
        assert_eq(ids(nodes), "root,a,b")
        local b = by_id(nodes).b
        assert_eq(b.dir, "Root/01_A/01_B")
        assert_eq(b.filename, "00_B.epub")
        assert_true(meta.depth_capped)
        assert_false(meta.complete)
    end)

    it("caps_nodes_and_reports_it", function()
        local kids = {}
        for i = 1, 10 do kids[#kids + 1] = cp("p" .. i, "P" .. i, nil, false) end
        local api = fake_api({ root = one(kids) })
        local nodes, meta = PageTree.walk(api, S, "root", { max_nodes = 4 })
        assert_eq(ids(nodes), "root,p1,p2,p3")
        assert_true(meta.node_capped)
        assert_false(meta.complete)
        -- Names come from the full sibling list, so they do not shift.
        assert_eq(by_id(nodes).p3.filename, "03_P3.epub")
    end)

    -- A page whose listing did not happen is dropped, not guessed to be a file:
    -- a wrong guess would move its book on the next, complete, walk.
    it("respects_the_request_budget_and_drops_unlisted_pages", function()
        local api = fake_api({
            root = one { cp("a", "A"), cp("b", "B"), cp("leaf", "Leaf", nil, false) },
            a = one { cp("a1", "A1", nil, false) },
            b = one { cp("b1", "B1", nil, false) },
        })
        local nodes, meta = PageTree.walk(api, S, "root", { request_budget = 3 })
        assert_eq(meta.requests, 3)
        assert_true(meta.truncated)
        assert_false(meta.complete)
        assert_eq(ids(nodes), "root,a,a1,leaf")
        assert_eq(#meta.errors, 0, "running out of budget is not an API error")
    end)

    it("the_budget_counts_the_root_get", function()
        local nodes, meta = PageTree.walk(kb_api(), S, "root", { request_budget = 1 })
        assert_eq(nodes, nil)
        assert_true(meta.truncated)
        assert_contains(meta.fatal, "budget")
    end)
end)

describe("pagetree_path_length", function()
    local LONG = string.rep("Long title words ", 6) -- sanitises past 80 bytes

    local function deep_api(levels, root_title)
        local children = {}
        local parent = "root"
        for i = 1, levels do
            local id = "n" .. i
            children[parent] = one { cp(id, LONG .. i), db("db" .. i, "Database " .. i .. " " .. LONG) }
            parent = id
        end
        return fake_api(children, { root = { title = root_title or LONG } })
    end

    -- Windows refuses paths over MAX_PATH when the library is copied off over
    -- USB, so deep names are shortened to keep every path within the budget.
    it("every_path_fits_the_budget", function()
        local nodes, meta = PageTree.walk(deep_api(4), S, "root")
        assert_true(#nodes >= 4)
        for _, node in ipairs(nodes) do
            if node.filename then
                local path = node.dir .. "/" .. node.filename
                assert_true(#path <= PageTree.MAX_PATH_BYTES, "too long: " .. #path .. " " .. path)
            else
                -- A database must leave room for a full-length row name (D7).
                local room = PageTree.MAX_PATH_BYTES - #node.dir - 1
                assert_true(room >= Storage.MAX_NAME_BYTES + #".epub", "no room for rows in " .. node.dir)
            end
        end
        assert_true(meta.path_capped, "a chain this deep must hit the path cap")
        assert_false(meta.complete)
    end)

    it("shortens_deep_names_but_keeps_shallow_ones", function()
        local n = by_id((PageTree.walk(deep_api(4, "Root"), S, "root")))
        local shallow = n.n1.dir:match("([^/]+)$")
        local deeper = n.n2.dir:match("([^/]+)$")
        assert_eq(#shallow, 80, "a shallow name keeps the full 80 bytes")
        assert_true(#deeper < #shallow, "a deeper name must be shortened")
        assert_match(deeper, "^01_Long_title")
        -- The 00_ file inside a shortened folder still fits.
        assert_true(#(n.n2.dir .. "/" .. n.n2.filename) <= PageTree.MAX_PATH_BYTES)
    end)

    -- Short titles are never touched, however deep, within the depth cap.
    it("short_names_are_not_shortened", function()
        local nodes, meta = PageTree.walk(fake_api({
            root = one { cp("a", "A") }, a = one { cp("b", "B") },
            b = one { cp("c", "C") }, c = one { cp("d", "D", nil, false) },
        }), S, "root")
        assert_eq(by_id(nodes).d.dir, "Root/01_A/01_B/01_C")
        assert_eq(by_id(nodes).d.filename, "01_D.epub")
        assert_true(meta.complete)
    end)
end)

describe("pagetree_abort", function()
    it("aborts_mid_walk", function()
        local api = kb_api()
        local requests = 0
        local nodes, meta = PageTree.walk(api, S, "root", {
            -- getPage and the root listing run; the next request is refused.
            should_abort = function()
                requests = requests + 1
                return requests > 2
            end,
        })
        assert_true(meta.aborted)
        assert_false(meta.complete)
        assert_eq(meta.requests, 2)
        -- Unlisted pages are dropped; known files and databases are kept.
        assert_eq(ids(nodes), "root,start,concepts")
    end)

    it("aborts_between_cursor_pages", function()
        local api = fake_api({
            root = one { cp("a", "A") },
            a = {
                { results = { cp("a1", "A1", nil, false) }, has_more = true, next_cursor = "c" },
                { results = { cp("a2", "A2", nil, false) }, has_more = false },
            },
        })
        local requests = 0
        local nodes, meta = PageTree.walk(api, S, "root", {
            should_abort = function() requests = requests + 1; return requests > 3 end,
        })
        assert_true(meta.aborted)
        assert_eq(meta.requests, 3)
        -- A half-listed page cannot be numbered correctly, so it is dropped.
        assert_eq(ids(nodes), "root")
    end)

    it("an_abort_before_the_root_is_fatal", function()
        local nodes, meta = PageTree.walk(kb_api(), S, "root", {
            should_abort = function() return true end,
        })
        assert_eq(nodes, nil)
        assert_true(meta.aborted)
        assert_eq(meta.requests, 0)
    end)
end)

describe("pagetree_failures", function()
    -- One failed listing costs that page and its subtree, not the tree, and the
    -- walk says it is incomplete so Phase 5 does not read it as deletions.
    it("a_failed_subtree_is_isolated", function()
        local fail = fake_api({
            root = one { cp("found", "Foundation"), cp("map", "Map") },
            found = one { cp("f1", "F1", nil, false) },
            map = one { cp("m1", "M1", nil, false) },
        }, nil, { fail_on = { found = "HTTP 500" } })
        local nodes, meta = PageTree.walk(fail, S, "root")
        assert_eq(ids(nodes), "root,map,m1")
        assert_eq(#meta.errors, 1)
        assert_eq(meta.errors[1].id, "found")
        assert_contains(meta.errors[1].reason, "500")
        assert_false(meta.complete)
    end)

    it("a_root_get_failure_is_fatal", function()
        local nodes, meta = PageTree.walk(fake_api({}, nil, { fail_page = "unauthorized" }), S, "root")
        assert_eq(nodes, nil)
        assert_contains(meta.fatal, "unauthorized")
    end)

    it("a_root_listing_failure_is_fatal", function()
        local api = fake_api({}, nil, { fail_on = { root = "HTTP 404" } })
        local nodes, meta = PageTree.walk(api, S, "root")
        assert_eq(nodes, nil)
        assert_contains(meta.fatal, "404")
    end)

    -- Impossible by construction (only child_page/child_database are followed),
    -- so the visited set is a backstop: the first claim wins and it is reported.
    it("a_page_reached_twice_is_kept_once", function()
        local api = fake_api({
            root = one { cp("a", "A"), cp("b", "B") },
            a = one { cp("x", "X", nil, false) },
            b = one { cp("x", "X", nil, false) },
        })
        local nodes, meta = PageTree.walk(api, S, "root")
        assert_eq(ids(nodes), "root,a,x,b")
        assert_eq(meta.duplicates[1], "x")
    end)

    it("reports_progress", function()
        local seen = 0
        PageTree.walk(kb_api(), S, "root", { progress = function() seen = seen + 1 end })
        assert_true(seen > 0)
    end)
end)

-- What each page's EPUB calls its children (PLAN.md section 2: "-> 02_Foundation/").
describe("pagetree_references", function()
    it("names_each_child_as_the_file_browser_shows_it", function()
        local refs = PageTree.references((PageTree.walk(kb_api(), S, "root")))
        assert_eq(refs.root.start, "01_Start_here.epub")
        assert_eq(refs.root.found, "02_Foundation/")
        assert_eq(refs.root.concepts, "03_Concepts/")
        assert_eq(refs.root.map, "04_Systems_map_and_reading_path.epub")
        assert_eq(refs.found.f1, "01_1.1_The_fleet_and_its_people.epub")
    end)

    it("gives_leaves_and_databases_no_references", function()
        local refs = PageTree.references((PageTree.walk(kb_api(), S, "root")))
        assert_eq(refs.start, nil)
        assert_eq(refs.concepts, nil)
    end)

    -- The caller passes only the nodes it will sync; a child left out of them
    -- must not be referenced, or the parent would point at a missing file.
    it("references_only_the_nodes_it_is_given", function()
        local kept = {}
        for _, node in ipairs((PageTree.walk(kb_api(), S, "root"))) do
            if node.id ~= "found" then kept[#kept + 1] = node end
        end
        local refs = PageTree.references(kept)
        assert_eq(refs.root.found, nil)
        assert_eq(refs.root.start, "01_Start_here.epub")
    end)
end)

-- Phase 5: stored in a parent's sync record, so it must not depend on pairs()
-- order, and it must change whenever a child's on-device name does.
describe("pagetree_signature", function()
    it("is_independent_of_table_order", function()
        local a = PageTree.signature({ x = "01_X.epub", y = "02_Y/" })
        local b = PageTree.signature({ y = "02_Y/", x = "01_X.epub" })
        assert_eq(a, b)
        assert_eq(a, "x=01_X.epub\ny=02_Y/")
    end)

    it("changes_when_a_child_is_renumbered", function()
        local before = PageTree.signature({ x = "01_X.epub", y = "02_Y.epub" })
        local after = PageTree.signature({ x = "02_X.epub", y = "01_Y.epub" })
        assert_true(before ~= after)
    end)

    it("is_nil_without_references", function()
        assert_eq(PageTree.signature(nil), nil)
        assert_eq(PageTree.signature({}), nil)
    end)
end)

describe("pagetree_root_id", function()
    -- Sync records are keyed by id, so the root must carry Notion's form of it,
    -- not whatever the selection said.
    it("takes_the_root_id_from_notion", function()
        local api = kb_api()
        local get = api.getPage
        api.getPage = function(self, page_id)
            local ok, page = get(self, "root")
            if ok and page_id == "ROOT-TYPED" then page.id = "root" end
            return ok, page
        end
        local nodes = PageTree.walk(api, S, "ROOT-TYPED")
        assert_eq(nodes[1].id, "root")
        assert_eq(nodes[2].parent, "root")
    end)
end)

--
-- Bundle mode (PLAN.md Phase 7, D14-D21): planning a book from the walk's
-- nodes, its signature, and moving KOReader's saved positions after a
-- rebuild. Pure functions over node records and a DocSettings stub; the sync
-- itself is in main_spec's sync_bundles.
--

local h = require("spec.helper")
local Bundle = h.load_plugin("bundle")

local E = "2026-01-01T00:00:00.000Z"

-- The knowledge-base shape, as PageTree.walk emits it (pre-order).
local function kb_nodes()
    return {
        { kind = "page", id = "kb", title = "KB", last_edited = E, dir = "KB", filename = "00_KB.epub" },
        { kind = "page", id = "p1", title = "Start here", last_edited = E, dir = "KB",
          filename = "01_Start_here.epub", parent = "kb" },
        { kind = "page", id = "p2", title = "Foundation", last_edited = E, dir = "KB/02_Foundation",
          filename = "00_Foundation.epub", parent = "kb" },
        { kind = "page", id = "p3", title = "1.1", last_edited = E, dir = "KB/02_Foundation",
          filename = "01_1.1.epub", parent = "p2" },
        { kind = "page", id = "p4", title = "1.2", last_edited = E, dir = "KB/02_Foundation/02_1.2",
          filename = "00_1.2.epub", parent = "p2" },
        { kind = "database", id = "db2", title = "Notes", last_edited = E,
          dir = "KB/02_Foundation/02_1.2/01_Notes", parent = "p4" },
        { kind = "database", id = "db1", title = "Concepts", last_edited = E, dir = "KB/03_Concepts", parent = "kb" },
    }
end

local function ids(bundle)
    return table.concat(Bundle.chapterIds(bundle), ",")
end

describe("bundle_plan", function()
    it("makes_no_bundle_without_a_bundled_page", function()
        local bundles, member_of = Bundle.plan(kb_nodes(), nil)
        assert_eq(#bundles, 0)
        assert_eq(next(member_of), nil)
    end)

    -- Spine order is the walk's pre-order: a page, its subtree, its sibling.
    it("orders_chapters_as_the_tree_reads", function()
        local bundles, member_of = Bundle.plan(kb_nodes(), { kb = true })
        assert_eq(#bundles, 1)
        assert_eq(ids(bundles[1]), "kb,p1,p2,p3,p4")
        assert_eq(member_of.p3, bundles[1])
        assert_eq(member_of.db1, nil, "a database is not a chapter")
    end)

    it("nests_levels_as_the_tree_does", function()
        local b = Bundle.plan(kb_nodes(), { kb = true })[1]
        local levels = {}
        for i, c in ipairs(b.chapters) do levels[i] = c.level end
        assert_eq(table.concat(levels, ","), "1,2,2,3,3")
    end)

    it("names_chapter_files_by_position", function()
        local b = Bundle.plan(kb_nodes(), { kb = true })[1]
        assert_eq(b.chapters[1].file, "c001.xhtml")
        assert_eq(b.chapters[5].file, "c005.xhtml")
    end)

    -- D16: databases stay folders, and the book knows which ones are inside.
    it("keeps_databases_inside_as_folders", function()
        local b = Bundle.plan(kb_nodes(), { kb = true })[1]
        assert_eq(#b.databases, 2)
    end)

    it("bundles_just_a_subtree", function()
        local bundles, member_of = Bundle.plan(kb_nodes(), { p2 = true })
        assert_eq(#bundles, 1)
        assert_eq(bundles[1].head.id, "p2")
        assert_eq(ids(bundles[1]), "p2,p3,p4")
        assert_eq(member_of.p1, nil)
        assert_eq(member_of.kb, nil)
    end)

    -- D14: the outermost bundled page wins.
    it("the_outermost_bundle_wins", function()
        local bundles = Bundle.plan(kb_nodes(), { kb = true, p2 = true })
        assert_eq(#bundles, 1)
        assert_eq(bundles[1].head.id, "kb")
    end)

    it("a_bundled_leaf_is_no_bundle", function()
        local bundles, member_of = Bundle.plan(kb_nodes(), { p3 = true })
        assert_eq(#bundles, 0)
        assert_eq(member_of.p3, nil)
    end)

    it("honours_only_true_and_undashed_ids", function()
        local nodes = kb_nodes()
        nodes[3].id = "1a2b3c4d-0000-0000-0000-000000000002"
        nodes[4].parent, nodes[5].parent = nodes[3].id, nodes[3].id
        assert_eq(#Bundle.plan(nodes, { ["1A2B3C4D000000000000000000000002"] = true }), 1)
        assert_eq(#Bundle.plan(nodes, { ["1a2b3c4d-0000-0000-0000-000000000002"] = "true" }), 0)
    end)
end)

describe("bundle_links", function()
    it("maps_every_chapter_by_normalised_id", function()
        local nodes = kb_nodes()
        nodes[2].id = "AB-CD"
        nodes[2].parent = "kb"
        local links = Bundle.links(Bundle.plan(nodes, { kb = true })[1])
        assert_eq(links.abcd.href, "c002.xhtml")
        assert_eq(links.abcd.title, "Start here")
        assert_eq(links.kb.href, "c001.xhtml")
    end)

    -- D16: named relative to the book's folder, not the chapter's.
    it("names_databases_relative_to_the_book", function()
        local b = Bundle.plan(kb_nodes(), { kb = true })[1]
        local refs = Bundle.databaseReferences(b, {
            kb = { p1 = "01_Start_here.epub", db1 = "03_Concepts/" },
            p4 = { db2 = "01_Notes/" },
        })
        assert_eq(refs.kb.db1, "03_Concepts/")
        assert_eq(refs.kb.p1, nil, "pages are links, not references")
        assert_eq(refs.p4.db2, "02_Foundation/02_1.2/01_Notes/")
    end)
end)

describe("bundle_signature", function()
    local function sig(nodes, bundled)
        local b = Bundle.plan(nodes, bundled or { p2 = true })[1]
        return Bundle.signature(b, {})
    end

    it("is_stable_for_an_unchanged_tree", function()
        assert_eq(sig(kb_nodes()), sig(kb_nodes()))
    end)

    it("changes_when_a_member_is_edited", function()
        local nodes = kb_nodes()
        nodes[4].last_edited = "2026-02-02T00:00:00.000Z"
        assert_true(sig(nodes) ~= sig(kb_nodes()))
    end)

    it("changes_when_a_member_is_renamed", function()
        local nodes = kb_nodes()
        nodes[4].title = "1.1 renamed"
        assert_true(sig(nodes) ~= sig(kb_nodes()))
    end)

    it("changes_when_members_are_reordered", function()
        local nodes = kb_nodes()
        nodes[4], nodes[5] = nodes[5], nodes[4]
        nodes[6] = nil -- the database moved with 1.2; not part of this point
        local base = kb_nodes()
        base[6] = nil
        assert_true(sig(nodes) ~= sig(base))
    end)

    it("changes_when_a_member_is_added_or_removed", function()
        local nodes = kb_nodes()
        table.remove(nodes, 4)
        assert_true(sig(nodes) ~= sig(kb_nodes()))
    end)

    it("never_equals_a_per_page_references_signature", function()
        assert_eq(sig(kb_nodes()):match("^bundle\n") ~= nil, true)
    end)

    it("marks_failed_chapters_so_the_next_sync_differs", function()
        local s = sig(kb_nodes())
        assert_eq(Bundle.markFailed(s, {}), s)
        assert_true(Bundle.markFailed(s, { "p3" }) ~= s)
    end)
end)

describe("bundle_remap", function()
    local BOOK = "/mnt/us/notion/KB/00_KB.epub"

    local function settings(data)
        h.sidecars[BOOK] = data
        h.sidecar_flushes = {}
    end

    it("moves_the_position_to_its_chapters_new_index", function()
        settings { last_xpointer = "/body/DocFragment[2]/body/p[5]/text().3" }
        local changed, unmapped = Bundle.remapSidecar(BOOK, { "a", "b", "c" }, { "a", "new", "b", "c" })
        assert_true(changed)
        assert_eq(unmapped, 0)
        assert_eq(h.sidecars[BOOK].last_xpointer, "/body/DocFragment[3]/body/p[5]/text().3")
    end)

    -- A one-page book writes no index: its xpointers are chapter 1.
    it("reads_an_unindexed_xpointer_as_chapter_one", function()
        settings { last_xpointer = "/body/DocFragment/body/p[2]/text().0" }
        Bundle.remapSidecar(BOOK, { "a" }, { "x", "a" })
        assert_eq(h.sidecars[BOOK].last_xpointer, "/body/DocFragment[2]/body/p[2]/text().0")
    end)

    it("moves_every_annotation_end_and_flags_the_change", function()
        settings { annotations = {
            { page = "/body/DocFragment[1]/body/p[1]/text().0",
              pos0 = "/body/DocFragment[1]/body/p[1]/text().0",
              pos1 = "/body/DocFragment[1]/body/p[1]/text().9", text = "kept" },
            { page = "/body/DocFragment[3]/body/p[4]", pos0 = "/body/DocFragment[3]/body/p[4]/text().1",
              pos1 = "/body/DocFragment[3]/body/p[4]/text().8" },
        } }
        Bundle.remapSidecar(BOOK, { "a", "b", "c" }, { "c", "a", "b" })
        local a = h.sidecars[BOOK].annotations
        assert_eq(a[1].pos1, "/body/DocFragment[2]/body/p[1]/text().9")
        assert_eq(a[1].text, "kept")
        assert_eq(a[2].page, "/body/DocFragment[1]/body/p[4]")
        assert_eq(a[2].pos0, "/body/DocFragment[1]/body/p[4]/text().1")
        assert_eq(h.sidecars[BOOK].annotations_externally_modified, true)
    end)

    it("moves_handmade_toc_and_flow_points", function()
        settings {
            handmade_toc = { { title = "x", xpointer = "/body/DocFragment[2]/body/h1" } },
            handmade_flow_points = { { xpointer = "/body/DocFragment[2]/body/p[3]" } },
        }
        Bundle.remapSidecar(BOOK, { "a", "b" }, { "b", "a" })
        assert_eq(h.sidecars[BOOK].handmade_toc[1].xpointer, "/body/DocFragment[1]/body/h1")
        assert_eq(h.sidecars[BOOK].handmade_flow_points[1].xpointer, "/body/DocFragment[1]/body/p[3]")
    end)

    -- Nothing a reader made is dropped: left as it was, and counted.
    it("leaves_positions_in_a_removed_chapter_and_counts_them", function()
        settings {
            last_xpointer = "/body/DocFragment[2]/body/p[1]",
            annotations = { { page = "/body/DocFragment[2]/body/p[1]", pos0 = "/body/DocFragment[2]/body/p[1]/text().0",
                pos1 = "/body/DocFragment[2]/body/p[1]/text().4" } },
        }
        local _, unmapped = Bundle.remapSidecar(BOOK, { "a", "gone", "c" }, { "a", "c" })
        assert_eq(unmapped, 2)
        assert_eq(h.sidecars[BOOK].annotations[1].page, "/body/DocFragment[2]/body/p[1]")
        assert_eq(h.sidecars[BOOK].last_xpointer, "/body/DocFragment[2]/body/p[1]")
    end)

    it("does_not_touch_the_sidecar_when_nothing_moved", function()
        settings { last_xpointer = "/body/DocFragment[2]/body/p[1]" }
        local changed = Bundle.remapSidecar(BOOK, { "a", "b" }, { "a", "b", "appended" })
        assert_false(changed)
        assert_eq(#h.sidecar_flushes, 0)
    end)

    -- Opening a book with no sidecar must not create one.
    it("creates_no_sidecar_for_a_book_without_one", function()
        h.sidecars = {}
        h.sidecar_flushes = {}
        Bundle.remapSidecar(BOOK, { "a", "b" }, { "b", "a" })
        assert_eq(#h.sidecar_flushes, 0)
        assert_eq(h.sidecars[BOOK], nil)
    end)

    it("leaves_a_paging_documents_page_numbers_alone", function()
        settings { annotations = { { page = 12, pos0 = { x = 1 }, pos1 = { x = 2 } } } }
        Bundle.remapSidecar(BOOK, { "a", "b" }, { "b", "a" })
        assert_eq(h.sidecars[BOOK].annotations[1].page, 12)
    end)
end)

describe("bundle_remap_review", function()
    local BOOK = "/mnt/us/notion/KB/00_KB.epub"

    -- F6: an annotation with one end in a removed chapter is left whole.
    it("leaves_an_annotation_spanning_a_removed_chapter_untouched", function()
        h.sidecars[BOOK] = { annotations = { {
            page = "/body/DocFragment[2]/body/p[9]", pos0 = "/body/DocFragment[2]/body/p[9]/text().0",
            pos1 = "/body/DocFragment[3]/body/p[1]/text().4" } } }
        h.sidecar_flushes = {}
        local _, unmapped = Bundle.remapSidecar(BOOK, { "a", "b", "gone" }, { "x", "a", "b" })
        assert_eq(unmapped, 1)
        local a = h.sidecars[BOOK].annotations[1]
        assert_eq(a.page, "/body/DocFragment[2]/body/p[9]")
        assert_eq(a.pos1, "/body/DocFragment[3]/body/p[1]/text().4")
    end)

    it("counts_handmade_entries_in_a_removed_chapter", function()
        local settings = { data = {
            handmade_toc = { { xpointer = "/body/DocFragment[2]/body/h1" } },
            handmade_flow_points = { { xpointer = "/body/DocFragment[2]/body/p[1]" } },
        } }
        function settings:readSetting(k) return self.data[k] end
        function settings:saveSetting(k, v) self.data[k] = v end
        local _, unmapped = Bundle.remapSettings(settings, { "a", "gone" }, { "a" })
        assert_eq(unmapped, 2)
    end)
end)

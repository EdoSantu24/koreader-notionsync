--
-- Moving books to their page's new path (PLAN.md Phase 5).
--
-- Driven against the fake filesystem and the KOReader metadata stubs in
-- spec/helper.lua, which follow v2026.07.1's behaviour and are no more
-- forgiving than it: os.rename replaces an existing file, ReadCollection
-- throws if the destination is not there yet, DocSettings.updateLocation is
-- dot-called.
--

local h = require("spec.helper")
local Relocate = h.load_plugin("relocate")
local Storage = h.load_plugin("storage")

local ROOT = "/mnt/us/notion"

-- Runs fn(storage, abs) on a fresh fake library, restoring os.rename however
-- fn ends.
local function with_books(books, fn)
    local restore = h.reset_books()
    local ok, err = pcall(function()
        local storage = Storage:new(ROOT)
        h.fake_fs[ROOT] = "directory"
        local function abs(rel) return ROOT .. "/" .. rel end
        for id, rel in pairs(books) do
            storage.pages[id] = { last_edited = "t", path = rel, root = "kb" }
            h.fake_file(abs(rel))
            local _, sidecar = h.sidecar(abs(rel))
            h.fake_file(sidecar)
            -- Whose highlights these are, so a test can follow them.
            h.fake_content[sidecar] = id
        end
        fn(storage, abs)
    end)
    restore()
    if not ok then error(err, 0) end
end

local function has(path) return h.fake_fs[path] ~= nil end

describe("relocate_moves", function()
    it("renames_a_book_with_its_sidecar_and_record", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            local result = Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            assert_eq(result.moved, 1)
            assert_true(has(abs "KB/02_A.epub"), "book at the new path")
            assert_false(has(abs "KB/01_A.epub"), "nothing left at the old path")
            assert_true(has(abs "KB/02_A.sdr/metadata.epub.lua"), "sidecar followed")
            assert_false(has(abs "KB/01_A.sdr"), "old sidecar purged")
            assert_eq(storage.pages.p1.path, "KB/02_A.epub")
            assert_eq(storage.pages.p1.last_edited, "t", "a move keeps the timestamp")
        end)
    end)

    it("carries_history_and_collections_across", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            h.ReadHistory.hist = { { file = abs "KB/01_A.epub", text = "01_A.epub" } }
            h.ReadCollection.coll.favorites[abs "KB/01_A.epub"] = { file = abs "KB/01_A.epub" }
            Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            assert_eq(h.ReadHistory.hist[1].file, abs "KB/02_A.epub")
            assert_eq(h.ReadHistory.hist[1].text, "02_A.epub")
            assert_true(h.ReadCollection.coll.favorites[abs "KB/02_A.epub"] ~= nil, "collection entry moved")
            assert_eq(h.ReadCollection.coll.favorites[abs "KB/01_A.epub"], nil)
        end)
    end)

    it("calls_updateLocation_with_the_old_and_new_paths", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            local call = h.DocSettings.calls[#h.DocSettings.calls]
            assert_eq(call[1], abs "KB/01_A.epub")
            assert_eq(call[2], abs "KB/02_A.epub")
            assert_eq(call[3], nil, "a move, not a copy")
        end)
    end)

    -- A reorder that is a cycle: each book's destination is the other's path.
    it("swaps_two_books_through_a_temporary_name", function()
        with_books({ p1 = "KB/01_Intro.epub", p2 = "KB/02_Intro.epub" }, function(storage, abs)
            h.ReadHistory.hist = {
                { file = abs "KB/01_Intro.epub", owner = "p1" },
                { file = abs "KB/02_Intro.epub", owner = "p2" },
            }
            local result = Relocate.apply(storage, {
                { id = "p1", title = "Intro", to = "KB/02_Intro.epub" },
                { id = "p2", title = "Intro", to = "KB/01_Intro.epub" },
            })
            assert_eq(result.moved, 2)
            assert_eq(#result.blocked, 0)
            assert_eq(storage.pages.p1.path, "KB/02_Intro.epub")
            assert_eq(storage.pages.p2.path, "KB/01_Intro.epub")
            -- Each book's history went with it, not with its name.
            for _, item in ipairs(h.ReadHistory.hist) do
                local want = item.owner == "p1" and "KB/02_Intro.epub" or "KB/01_Intro.epub"
                assert_eq(item.file, abs(want), item.owner)
            end
            -- And each book's sidecar went with it (review F7).
            assert_eq(h.fake_content[abs "KB/02_Intro.sdr/metadata.epub.lua"], "p1")
            assert_eq(h.fake_content[abs "KB/01_Intro.sdr/metadata.epub.lua"], "p2")
            for path in pairs(h.fake_fs) do
                assert_false(path:find(".notionsync-move", 1, true) ~= nil, "temporary left: " .. path)
            end
        end)
    end)

    -- FAT32 cannot tell the two names apart, so the rename goes the long way:
    -- moved directly, DocSettings would write the new sidecar and then purge
    -- the "old" one, which is the same file (the fake is case-insensitive
    -- like FAT32, and does the same). Keys are compared raw here.
    it("renames_a_change_of_case_only", function()
        with_books({ p1 = "KB/01_foundation.epub" }, function(storage, abs)
            local result = Relocate.apply(storage, { { id = "p1", title = "Foundation", to = "KB/01_Foundation.epub" } })
            assert_eq(result.moved, 1)
            assert_true(has(abs "KB/01_Foundation.epub"))
            assert_false(has(abs "KB/01_foundation.epub"))
            assert_eq(h.fake_content[abs "KB/01_Foundation.sdr/metadata.epub.lua"], "p1",
                "the sidecar survived")
        end)
    end)

    it("a_file_differing_only_in_case_is_in_the_way", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            h.fake_file(abs "KB/02_b.epub")
            local result = Relocate.apply(storage, { { id = "p1", title = "B", to = "KB/02_B.epub" } })
            assert_eq(result.blocked[1].reason, "occupied")
            assert_true(has(abs "KB/02_b.epub"), "not overwritten")
            assert_true(has(abs "KB/01_A.epub"))
        end)
    end)

    it("moves_a_leaf_into_the_folder_it_became", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/01_A/00_A.epub" } })
            assert_eq(h.fake_fs[abs "KB/01_A"], "directory")
            assert_true(has(abs "KB/01_A/00_A.epub"))
            assert_true(has(abs "KB/01_A/00_A.sdr/metadata.epub.lua"))
            assert_false(has(abs "KB/01_A.epub"))
        end)
    end)

    it("moves_a_folder_back_to_a_file_and_removes_the_empty_folder", function()
        with_books({ p1 = "KB/01_A/00_A.epub" }, function(storage, abs)
            Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/01_A.epub" } })
            assert_true(has(abs "KB/01_A.epub"))
            assert_false(has(abs "KB/01_A"), "emptied folder removed")
            assert_eq(h.fake_fs[abs "KB"], "directory", "its parent stays")
        end)
    end)

    it("moves_everything_under_a_renamed_ancestor", function()
        with_books({
            p2 = "KB/02_Foundation/00_Foundation.epub",
            p3 = "KB/02_Foundation/01_Child.epub",
            r1 = "KB/02_Foundation/03_Concepts/Row.epub",
        }, function(storage, abs)
            local result = Relocate.apply(storage, {
                { id = "p2", title = "Foundation", to = "KB/03_Foundation/00_Foundation.epub" },
                { id = "p3", title = "Child", to = "KB/03_Foundation/01_Child.epub" },
                { id = "r1", title = "Row", to = "KB/03_Foundation/03_Concepts/Row.epub" },
            })
            assert_eq(result.moved, 3)
            assert_true(has(abs "KB/03_Foundation/03_Concepts/Row.sdr/metadata.epub.lua"))
            assert_false(has(abs "KB/02_Foundation/03_Concepts"), "nested empty folder removed")
            assert_false(has(abs "KB/02_Foundation"), "old folder removed")
        end)
    end)

    it("never_removes_save_dir", function()
        with_books({ p1 = "KB/00_KB.epub" }, function(storage, abs)
            Relocate.apply(storage, { { id = "p1", title = "KB", to = "KB2/00_KB.epub" } })
            assert_false(has(abs "KB"))
            assert_eq(h.fake_fs[ROOT], "directory")
        end)
    end)

    it("keeps_a_folder_that_still_holds_something", function()
        with_books({ p1 = "KB/01_A/00_A.epub" }, function(storage, abs)
            h.fake_file(abs "KB/01_A/my_notes.txt")
            Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/01_A.epub" } })
            assert_true(has(abs "KB/01_A/my_notes.txt"))
        end)
    end)
end)

-- PR #19 review F1, F2, F5.
describe("relocate_review_fixes", function()
    -- F1: not a cycle, a chain. A waits for B's path, which B vacates by a
    -- straight move -- in whichever order the two were listed.
    it("follows_a_chain_listed_in_either_order", function()
        for _, order in ipairs({ { 1, 2 }, { 2, 1 } }) do
            with_books({ p1 = "DB/Draft.epub", p2 = "DB/Report.epub" }, function(storage, abs)
                local moves = {
                    { id = "p1", title = "Report", to = "DB/Report.epub" },
                    { id = "p2", title = "Report (old)", to = "DB/Report_old.epub" },
                }
                local result = Relocate.apply(storage, { moves[order[1]], moves[order[2]] })
                assert_eq(result.moved, 2, "order " .. order[1])
                assert_eq(#result.blocked, 0)
                assert_eq(storage.pages.p1.path, "DB/Report.epub")
                assert_eq(storage.pages.p2.path, "DB/Report_old.epub")
                assert_true(has(abs "DB/Report_old.sdr/metadata.epub.lua"))
                for path in pairs(h.fake_fs) do
                    assert_false(path:find(".notionsync-move", 1, true) ~= nil, "stranded: " .. path)
                end
            end)
        end
    end)

    -- F2: a temporary name already taken is never overwritten.
    it("never_overwrites_a_file_at_the_temporary_name", function()
        with_books({ p1 = "KB/01_A.epub", p2 = "KB/02_B.epub" }, function(storage, abs)
            h.fake_file(abs "KB/.notionsync-move-p1.epub")
            local result = Relocate.apply(storage, {
                { id = "p1", title = "B", to = "KB/02_B.epub" },
                { id = "p2", title = "A", to = "KB/01_A.epub" },
            })
            local reasons = {}
            for _, b in ipairs(result.blocked) do reasons[b.id] = b.reason end
            assert_eq(reasons.p1, "occupied")
            assert_true(has(abs "KB/01_A.epub"), "p1 left in place")
            assert_true(has(abs "KB/.notionsync-move-p1.epub"), "the stray file survives")
        end)
    end)

    -- F2: a book left aside by a sync that died mid-move finishes its move
    -- with its sidecar, instead of being moved onto itself and purged.
    it("finishes_a_move_left_at_the_temporary_name", function()
        with_books({
            p1 = "KB/.notionsync-move-p1.epub",
            p2 = "KB/01_A.epub",
        }, function(storage, abs)
            local result = Relocate.apply(storage, {
                { id = "p1", title = "A", to = "KB/01_A.epub" },
                { id = "p2", title = "B", to = "KB/02_B.epub" },
            })
            assert_eq(result.moved, 2)
            assert_eq(storage.pages.p1.path, "KB/01_A.epub")
            assert_true(has(abs "KB/01_A.sdr/metadata.epub.lua"), "p1's sidecar kept")
            assert_true(has(abs "KB/02_B.sdr/metadata.epub.lua"))
            for _, call in ipairs(h.DocSettings.calls) do
                assert_true(call[1] ~= call[2], "updateLocation onto itself: " .. call[1])
            end
        end)
    end)

    -- F5: the same id twice is one book, not a collision with itself.
    it("treats_an_id_listed_twice_as_one_book", function()
        with_books({ p1 = "DB/Old.epub" }, function(storage)
            local result = Relocate.apply(storage, {
                { id = "p1", title = "New", to = "DB/New.epub" },
                { id = "p1", title = "New", to = "DB/New.epub" },
            })
            assert_eq(result.moved, 1)
            assert_eq(#result.blocked, 0)
        end)
    end)
end)

describe("relocate_guards", function()
    -- Records written before Phase 1 hold a bare filename: not a location.
    it("does_not_read_a_bare_filename_record_as_a_move", function()
        with_books({}, function(storage, abs)
            storage.pages.p1 = { last_edited = "t", path = "A.epub" }
            h.fake_file(abs "A.epub")
            local result = Relocate.apply(storage, { { id = "p1", title = "A", to = "DB/A.epub" } })
            assert_eq(result.moved, 0)
            assert_true(has(abs "A.epub"))
            assert_eq(storage.pages.p1.path, "A.epub")
        end)
    end)

    it("ignores_migrated_records_and_unknown_pages", function()
        with_books({}, function(storage)
            storage.pages.p1 = { migrated = true }
            local result = Relocate.apply(storage, {
                { id = "p1", title = "A", to = "DB/A.epub" },
                { id = "p9", title = "New", to = "DB/New.epub" },
            })
            assert_eq(result.moved, 0)
            assert_eq(#result.blocked, 0)
        end)
    end)

    -- Deleted on the device: shouldSync rebuilds it at the new path.
    it("leaves_a_record_whose_book_is_gone", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            h.fake_fs[abs "KB/01_A.epub"] = nil
            local result = Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            assert_eq(result.moved, 0)
            assert_eq(#result.blocked, 0)
            assert_eq(storage.pages.p1.path, "KB/01_A.epub")
        end)
    end)

    it("never_overwrites_a_file_it_does_not_own", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            h.fake_file(abs "KB/02_A.epub")
            local result = Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            assert_eq(result.moved, 0)
            assert_eq(result.blocked[1].reason, "occupied")
            assert_true(has(abs "KB/01_A.epub"), "book left where it was")
            assert_eq(storage.pages.p1.path, "KB/01_A.epub")
        end)
    end)

    it("blocks_a_chain_behind_a_book_that_cannot_move", function()
        with_books({ p1 = "KB/01_A.epub", p2 = "KB/02_B.epub" }, function(storage, abs)
            h.fake_file(abs "KB/03_B.epub")
            local result = Relocate.apply(storage, {
                { id = "p1", title = "A", to = "KB/02_B.epub" },
                { id = "p2", title = "B", to = "KB/03_B.epub" },
            })
            assert_eq(result.moved, 0)
            assert_eq(#result.blocked, 2)
            assert_true(has(abs "KB/01_A.epub"))
            assert_true(has(abs "KB/02_B.epub"))
        end)
    end)

    -- The reader would write its position back to the old path on closing.
    it("defers_the_book_open_in_the_reader", function()
        with_books({ p1 = "KB/01_A.epub", p2 = "KB/02_B.epub" }, function(storage, abs)
            local result = Relocate.apply(storage, {
                { id = "p1", title = "A", to = "KB/02_A.epub" },
                { id = "p2", title = "B", to = "KB/01_A.epub" },
            }, { open_file = abs "KB/01_A.epub" })
            local reasons = {}
            for _, b in ipairs(result.blocked) do reasons[b.id] = b.reason end
            assert_eq(reasons.p1, "open")
            assert_eq(reasons.p2, "occupied", "its destination is the open book")
            assert_true(has(abs "KB/01_A.epub"))
        end)
    end)

    -- Review F9: opened through another spelling of the same path.
    it("recognises_the_open_book_through_a_link", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage)
            local real = h.ffiutil.realpath
            h.ffiutil.realpath = function(path)
                return real((path:gsub("^/mnt/base%-us/", "/mnt/us/")))
            end
            local result = Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } },
                { open_file = "/mnt/base-us/notion/KB/01_A.epub" })
            h.ffiutil.realpath = real
            assert_eq(result.moved, 0)
            assert_eq(result.blocked[1].reason, "open")
        end)
    end)

    -- The book has moved by then; its record must follow regardless.
    it("a_metadata_failure_does_not_lose_the_record", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            local real = h.ReadHistory.updateItem
            h.ReadHistory.updateItem = function() error("history broke") end
            local ok, result = pcall(Relocate.apply, storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            h.ReadHistory.updateItem = real
            assert_true(ok, tostring(result))
            assert_eq(result.moved, 1)
            assert_eq(storage.pages.p1.path, "KB/02_A.epub")
            assert_true(has(abs "KB/02_A.epub"))
            assert_true(h.logger.logged("warn", "history broke"))
        end)
    end)
end)

describe("relocate_shortcuts", function()
    it("a_shortcut_follows_its_renamed_folder", function()
        with_books({ p2 = "KB/02_Set-up/00_Set-up.epub" }, function(storage, abs)
            local shortcut = { text = "Setup", time = 1 }
            h.reader_settings.data.folder_shortcuts = {
                [abs "KB/02_Set-up"] = shortcut,
                -- Matched exactly, not as a pattern or a prefix.
                [abs "KB/02_Set-up-old"] = { text = "Other" },
            }
            Relocate.apply(storage, { { id = "p2", title = "Set-up", to = "KB/03_Set-up/00_Set-up.epub" } })
            local shortcuts = h.reader_settings.data.folder_shortcuts
            assert_eq(shortcuts[abs "KB/03_Set-up"], shortcut)
            assert_eq(shortcuts[abs "KB/02_Set-up"], nil)
            assert_eq(shortcuts[abs "KB/02_Set-up-old"].text, "Other")
        end)
    end)

    it("leaves_shortcuts_alone_when_the_folder_stays", function()
        with_books({ p1 = "KB/01_A.epub" }, function(storage, abs)
            h.reader_settings.data.folder_shortcuts = { [abs "KB"] = { text = "KB" } }
            Relocate.apply(storage, { { id = "p1", title = "A", to = "KB/02_A.epub" } })
            assert_eq(h.reader_settings.data.folder_shortcuts[abs "KB"].text, "KB")
        end)
    end)
end)

--
-- Filename sanitisation and sync history.
--
-- The filename tests used to pin real data loss: the old pattern kept only
-- `[%w%s-_]` and, because Lua patterns are byte-oriented and `%w` is ASCII-only,
-- DELETED every byte >= 0x80. A page titled 读书笔记 became `untitled.epub`, and a
-- second such page silently overwrote the first while both were recorded as
-- synced. Those assertions now describe the fixed behaviour.
--

local h = require("spec.helper")
local Storage = h.load_plugin("storage")
local S = Storage:new("/tmp/notion_sync")

describe("sanitizeFilename", function()
    it("keeps_ascii_words", function()
        assert_eq(S:sanitizeFilename("Hello World", ".epub"), "Hello_World.epub")
    end)

    -- EPUB is the only output format, so an omitted extension must not produce a
    -- filename that outputExists() could never match against what is written.
    it("defaults_extension_to_epub", function()
        assert_eq(S:sanitizeFilename("Notes"), "Notes.epub")
    end)

    it("collapses_whitespace_runs", function()
        assert_eq(S:sanitizeFilename("a   b", ".epub"), "a_b.epub")
    end)

    it("strips_path_separators", function()
        assert_not_contains(S:sanitizeFilename("a/b", ".epub"), "/")
        assert_not_contains(S:sanitizeFilename("a\\b", ".epub"), "\\")
    end)

    it("preserves_cjk_titles", function()
        assert_eq(S:sanitizeFilename("读书笔记", ".epub"), "读书笔记.epub")
    end)

    it("preserves_cyrillic_titles", function()
        assert_eq(S:sanitizeFilename("Проект", ".epub"), "Проект.epub")
    end)

    it("preserves_accented_latin", function()
        assert_eq(S:sanitizeFilename("Café", ".epub"), "Café.epub")
    end)

    it("preserves_mixed_scripts", function()
        assert_eq(S:sanitizeFilename("読書 notes", ".epub"), "読書_notes.epub")
    end)

    it("falls_back_only_when_nothing_usable_remains", function()
        assert_eq(S:sanitizeFilename("", ".epub"), "untitled.epub")
        assert_eq(S:sanitizeFilename("///", ".epub"), "untitled.epub")
        assert_eq(S:sanitizeFilename(nil, ".epub"), "untitled.epub")
    end)

    -- The device partition is FAT32 and files get copied off it over USB, so
    -- Windows' rules apply even though the plugin runs on Linux.
    it("strips_trailing_dots_and_spaces", function()
        assert_eq(S:sanitizeFilename("Notes.", ".epub"), "Notes.epub")
        assert_eq(S:sanitizeFilename("Notes ", ".epub"), "Notes.epub")
    end)

    it("escapes_reserved_windows_names", function()
        assert_eq(S:sanitizeFilename("CON", ".epub"), "_CON.epub")
        assert_eq(S:sanitizeFilename("com1", ".epub"), "_com1.epub")
    end)

    it("removes_control_characters", function()
        assert_eq(S:sanitizeFilename("a\1b", ".epub"), "a_b.epub")
    end)

    it("truncates_long_names_by_bytes", function()
        local out = S:sanitizeFilename(string.rep("a", 300), ".epub")
        assert_true(#out <= 90, "name should be bounded, got " .. #out)
    end)

    -- A blind :sub() would cut a 3-byte character in half, which is invalid on
    -- some filesystems and renders as a replacement glyph.
    it("truncation_never_splits_a_utf8_character", function()
        local out = S:sanitizeFilename(string.rep("图", 100), ".epub")
        local stem = out:gsub("%.epub$", "")
        assert_eq(table.concat(h.util.splitToChars(stem)), stem,
            "truncated name contains an invalid UTF-8 sequence")
        assert_true(#out <= 90)
    end)
end)

-- Collisions are resolved across the whole database at once, so the outcome does
-- not depend on the order Notion happens to return pages in.
describe("resolveFilenames", function()
    it("leaves_unique_names_alone", function()
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111", title = "Alpha" },
            { id = "bbbbbbbb2222", title = "Beta" },
        }, ".epub")
        assert_eq(names["aaaaaaaa1111"], "Alpha.epub")
        assert_eq(names["bbbbbbbb2222"], "Beta.epub")
    end)

    -- Previously both became Report_Q1.epub and the second silently overwrote the
    -- first, with both recorded as synced.
    it("suffixes_both_sides_of_a_collision", function()
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111", title = "Report: Q1" },
            { id = "bbbbbbbb2222", title = "Report Q1" },
        }, ".epub")
        assert_true(names["aaaaaaaa1111"] ~= names["bbbbbbbb2222"],
            "colliding pages must get distinct filenames")
        assert_contains(names["aaaaaaaa1111"], "aaaaaaaa")
        assert_contains(names["bbbbbbbb2222"], "bbbbbbbb")
    end)

    it("distinguishes_cjk_pages_that_both_used_to_be_untitled", function()
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111", title = "读书笔记" },
            { id = "bbbbbbbb2222", title = "日記" },
        }, ".epub")
        assert_eq(names["aaaaaaaa1111"], "读书笔记.epub")
        assert_eq(names["bbbbbbbb2222"], "日記.epub")
    end)

    -- Order independence is the whole reason names are resolved as a set.
    it("is_independent_of_input_order", function()
        local a = { id = "aaaaaaaa1111", title = "Same" }
        local b = { id = "bbbbbbbb2222", title = "Same" }
        local forward = S:resolveFilenames({ a, b }, ".epub")
        local backward = S:resolveFilenames({ b, a }, ".epub")
        assert_eq(forward["aaaaaaaa1111"], backward["aaaaaaaa1111"])
        assert_eq(forward["bbbbbbbb2222"], backward["bbbbbbbb2222"])
    end)

    it("is_stable_across_runs", function()
        local entries = {
            { id = "aaaaaaaa1111", title = "Same" },
            { id = "bbbbbbbb2222", title = "Same" },
        }
        local first = S:resolveFilenames(entries, ".epub")
        local second = S:resolveFilenames(entries, ".epub")
        assert_eq(first["aaaaaaaa1111"], second["aaaaaaaa1111"])
    end)

    it("keeps_suffixed_names_within_the_byte_budget", function()
        local long = string.rep("x", 200)
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111", title = long },
            { id = "bbbbbbbb2222", title = long },
        }, ".epub")
        assert_true(#names["aaaaaaaa1111"] <= 90, tostring(#names["aaaaaaaa1111"]))
        assert_true(names["aaaaaaaa1111"] ~= names["bbbbbbbb2222"])
    end)

    it("handles_three_way_collisions", function()
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111", title = "X!" },
            { id = "bbbbbbbb2222", title = "X?" },
            { id = "cccccccc3333", title = "X*" },
        }, ".epub")
        local seen = {}
        local count = 0
        for _, name in pairs(names) do
            assert_eq(seen[name], nil, "duplicate filename: " .. name)
            seen[name] = true
            count = count + 1
        end
        assert_eq(count, 3)
    end)

    it("handles_an_empty_list", function()
        assert_eq(next(S:resolveFilenames({}, ".epub")), nil)
    end)

    -- Eight hex digits is almost always enough to tell pages apart, but "almost"
    -- would silently reintroduce the overwrite this function exists to prevent.
    it("extends_the_suffix_when_ids_share_a_prefix", function()
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111bbbb", title = "Same" },
            { id = "aaaaaaaa2222cccc", title = "Same" },
        }, ".epub")
        assert_true(names["aaaaaaaa1111bbbb"] ~= names["aaaaaaaa2222cccc"],
            "pages sharing the first 8 hex digits must still get distinct names")
    end)

    it("stays_within_budget_even_with_an_extended_suffix", function()
        local long = string.rep("y", 200)
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111bbbb", title = long },
            { id = "aaaaaaaa2222cccc", title = long },
        }, ".epub")
        for _, name in pairs(names) do
            assert_true(#name <= 95, "name too long: " .. #name)
        end
    end)

    it("skips_entries_with_no_id_instead_of_erroring", function()
        h.logger.reset()
        local names = S:resolveFilenames({
            { id = "aaaaaaaa1111", title = "Good" },
            { title = "No id at all" },
        }, ".epub")
        assert_eq(names["aaaaaaaa1111"], "Good.epub")
        assert_true(h.logger.logged("warn", "no id"))
    end)
end)

describe("sanitizeDatabaseName", function()
    it("keeps_ascii_words", function()
        assert_eq(S:sanitizeDatabaseName("Reading List"), "Reading_List")
    end)

    it("preserves_cjk_database_names", function()
        assert_eq(S:sanitizeDatabaseName("书库"), "书库")
    end)

    it("falls_back_when_empty", function()
        assert_eq(S:sanitizeDatabaseName(""), "untitled_database")
    end)
end)

-- Sync state: the point of this is that editing a page in Notion actually
-- re-downloads it, which it never used to.
describe("syncState", function()
    local tmpdir = (os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"):gsub("\\", "/")

    -- No state_path, so state is in memory: these tests are about the decision
    -- logic, not the file format.
    --
    -- The legacy file is removed first because it lives at a path derived from
    -- sync_dir, which is shared with the migration tests below AND persists in the
    -- system temp directory between runs. Without this, a leftover file from an
    -- earlier run gets migrated here and a "new" page reports as already synced --
    -- an intermittent failure that depends on what ran previously.
    local function fresh(existing_files)
        local s = Storage:new(tmpdir)
        os.remove(s.synced_ids_file)
        s:loadState()
        -- outputExists hits the real filesystem; stub it for predictability.
        s.outputExists = function(_, filename)
            return (existing_files or {})[filename] == true
        end
        return s
    end

    it("a_page_never_seen_is_new", function()
        local s = fresh()
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "new")
    end)

    it("an_unchanged_page_is_skipped", function()
        local s = fresh { ["a.epub"] = true }
        s:recordSynced("p1", "T1", "a.epub")
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_false(should)
        assert_eq(reason, "unchanged")
    end)

    -- The headline behaviour: a Notion edit changes last_edited_time.
    it("an_edited_page_is_resynced", function()
        local s = fresh { ["a.epub"] = true }
        s:recordSynced("p1", "2026-01-01T00:00:00.000Z", "a.epub")
        local should, reason = s:shouldSync("p1", "2026-02-02T00:00:00.000Z", "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "edited")
    end)

    -- Checked before the timestamp: a deleted book must come back even if Notion
    -- says nothing changed.
    it("a_deleted_file_is_resynced_even_when_unchanged", function()
        local s = fresh {}
        s:recordSynced("p1", "T1", "a.epub")
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "missing")
    end)

    it("comparison_is_exact_string_equality", function()
        local s = fresh { ["a.epub"] = true }
        s:recordSynced("p1", "2026-01-01T00:00:00.000Z", "a.epub")
        -- Same instant, different serialisation: treated as changed rather than
        -- parsed, which is the deliberate trade for having no date handling.
        local should = s:shouldSync("p1", "2026-01-01T00:00:00Z", "a.epub", "DB")
        assert_true(should)
    end)

    it("counts_recorded_pages", function()
        local s = fresh()
        assert_eq(s:countSyncedPages(), 0)
        s:recordSynced("p1", "T1", "a.epub")
        s:recordSynced("p2", "T2", "b.epub")
        assert_eq(s:countSyncedPages(), 2)
    end)

    -- `nil` must not mean two things. If a recorded page has no timestamp -- the
    -- last sync could not determine one -- adopting it would freeze that page
    -- forever, because every later comparison would take the same branch and
    -- never notice an edit.
    it("a_recorded_page_with_no_timestamp_resyncs_rather_than_freezing", function()
        local s = fresh { ["a.epub"] = true }
        s:recordSynced("p1", nil, "a.epub")
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_true(should, "an unknown timestamp must not be treated as up to date")
        assert_eq(reason, "edited")
    end)

    it("only_a_migrated_record_is_adopted", function()
        local s = fresh { ["a.epub"] = true }
        -- Explicit flag, not an absent timestamp.
        s.pages["p1"] = { migrated = true }
        local _, migrated_reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_eq(migrated_reason, "adopted")

        s.pages["p2"] = { last_edited = nil }
        local _, unknown_reason = s:shouldSync("p2", "T1", "a.epub", "DB")
        assert_eq(unknown_reason, "edited")
    end)

    it("clearing_forgets_everything", function()
        local s = fresh { ["a.epub"] = true }
        s:recordSynced("p1", "T1", "a.epub")
        assert_true(s:clearSyncHistory())
        assert_eq(s:countSyncedPages(), 0)
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "new")
    end)
end)

-- Upgrading must not re-download the whole library. The old file had no
-- timestamps, so "unknown" is adopted rather than treated as stale.
describe("legacyMigration", function()
    local tmpdir = (os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"):gsub("\\", "/")

    -- Takes a LIST of legacy keys and joins them with newlines here, rather than
    -- embedding escape sequences in each test.
    local function with_legacy(keys, existing_files)
        local s = Storage:new(tmpdir)
        local f = assert(io.open(s.synced_ids_file, "w"))
        for _, key in ipairs(keys) do
            f:write(key)
            f:write(string.char(10))
        end
        f:close()
        s:loadState()
        s.outputExists = function(_, filename)
            return (existing_files or {})[filename] == true
        end
        return s
    end

    it("imports_legacy_ids", function()
        local s = with_legacy { "p1:epub", "p2:epub" }
        assert_eq(s:countSyncedPages(), 2)
    end)

    it("strips_the_format_suffix", function()
        local s = with_legacy({ "p1:epub" }, { ["a.epub"] = true })
        local should = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_false(should, "the legacy record for p1 should be recognised")
    end)

    it("deduplicates_the_append_only_file", function()
        local s = with_legacy { "p1:epub", "p1:epub", "p1:epub" }
        assert_eq(s:countSyncedPages(), 1)
    end)

    -- The whole point of adoption: an existing book is left alone on upgrade.
    it("adopts_an_existing_file_instead_of_redownloading", function()
        local s = with_legacy({ "p1:epub" }, { ["a.epub"] = true })
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_false(should)
        assert_eq(reason, "adopted")
    end)

    -- ...but a legacy record whose file is gone must still be fetched.
    it("does_not_adopt_when_the_file_is_missing", function()
        local s = with_legacy({ "p1:epub" }, {})
        local should, reason = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "missing")
    end)

    -- An old Markdown record maps to the same id, but the .epub is absent so it
    -- re-syncs anyway.
    it("a_legacy_markdown_record_still_fetches_the_epub", function()
        local s = with_legacy({ "p1:md" }, {})
        local should = s:shouldSync("p1", "T1", "a.epub", "DB")
        assert_true(should)
    end)

    it("once_adopted_and_stamped_an_edit_is_detected", function()
        local s = with_legacy({ "p1:epub" }, { ["a.epub"] = true })
        -- The sync loop stamps the current time on adoption.
        s:recordSynced("p1", "T1", "a.epub")
        local should, reason = s:shouldSync("p1", "T2", "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "edited")
    end)

    it("tolerates_no_legacy_file", function()
        local s = Storage:new(tmpdir .. "/nope_" .. tostring(os.time()))
        s:loadState()
        assert_eq(s:countSyncedPages(), 0)
    end)
end)

describe("paths", function()
    it("database_directory_is_under_sync_dir", function()
        assert_eq(S:getDatabaseDirectory("Reading List"),
            "/tmp/notion_sync/Reading_List")
    end)

    -- getOutputPath takes an already-resolved filename, not a title: collision
    -- handling needs the whole database in view and cannot happen here.
    it("output_path_joins_the_database_dir_and_the_given_filename", function()
        assert_eq(S:getOutputPath("My_Page.epub", "Reading List"),
            "/tmp/notion_sync/Reading_List/My_Page.epub")
    end)

    it("output_path_preserves_a_non_ascii_filename", function()
        assert_eq(S:getOutputPath("读书笔记.epub", "书库"),
            "/tmp/notion_sync/书库/读书笔记.epub")
    end)

    -- Images now stream straight into the archive from memory, so there is no
    -- temp image directory -- which is what made every EPUB contain every image
    -- downloaded so far in the sync.
    it("no_temp_image_directory_exists", function()
        assert_eq(S.getTempImageDir, nil)
        assert_eq(S.cleanupTempImages, nil)
    end)

    -- saveEpub used to dofile epub.lua on every save, which also reloaded the
    -- 1212-line Markdown parser each time. Writing is the builder's job now.
    it("storage_no_longer_writes_epubs_itself", function()
        assert_eq(S.saveEpub, nil)
        assert_eq(S.saveMarkdown, nil)
    end)
end)

-- Page trees name siblings by position so KOReader's alphabetical listing shows
-- Notion's reading order (D2).
describe("resolveOrderedFilenames", function()
    it("prefixes_siblings_in_notion_order", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Start here" },
            { id = "bbbbbbbb2222", title = "Foundation" },
            { id = "cccccccc3333", title = "Concepts" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_Start_here")
        assert_eq(names["bbbbbbbb2222"], "02_Foundation")
        assert_eq(names["cccccccc3333"], "03_Concepts")
    end)

    -- Order is the input's, not the titles': the point is reading order.
    it("follows_input_order_not_alphabetical_order", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Zebra" },
            { id = "bbbbbbbb2222", title = "Apple" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_Zebra")
        assert_eq(names["bbbbbbbb2222"], "02_Apple")
    end)

    it("appends_an_extension_when_given", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Start here" },
        }, ".epub")
        assert_eq(names["aaaaaaaa1111"], "01_Start_here.epub")
    end)

    it("width_is_at_least_two", function()
        local names, width = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Only" },
        })
        assert_eq(width, 2)
        assert_eq(names["aaaaaaaa1111"], "01_Only")
    end)

    it("width_stays_two_for_ninety_nine_siblings", function()
        local siblings = {}
        for i = 1, 99 do siblings[i] = { id = string.format("%012x", i), title = "P" .. i } end
        local names, width = S:resolveOrderedFilenames(siblings)
        assert_eq(width, 2)
        assert_eq(names[string.format("%012x", 99)], "99_P99")
    end)

    -- With 100 siblings two digits would not sort: "100_" < "11_".
    it("widens_when_there_are_a_hundred_siblings", function()
        local siblings = {}
        for i = 1, 100 do siblings[i] = { id = string.format("%012x", i), title = "P" .. i } end
        local names, width = S:resolveOrderedFilenames(siblings)
        assert_eq(width, 3)
        assert_eq(names[string.format("%012x", 1)], "001_P1")
        assert_eq(names[string.format("%012x", 100)], "100_P100")
    end)

    it("sorted_names_reproduce_notion_order", function()
        local siblings, ids = {}, {}
        for i = 1, 120 do
            ids[i] = string.format("%012x", i)
            -- Titles chosen so that alphabetical title order is the reverse.
            siblings[i] = { id = ids[i], title = string.char(90 - (i % 26)) .. i }
        end
        local names = S:resolveOrderedFilenames(siblings)
        local sorted = {}
        for i = 1, 120 do sorted[i] = names[ids[i]] end
        table.sort(sorted)
        for i = 1, 120 do assert_eq(sorted[i], names[ids[i]]) end
    end)

    -- The prefix alone would make these distinct, but the id suffix keeps a
    -- name tied to its page, so a reorder can never rename one page onto another.
    it("suffixes_colliding_titles_as_well_as_prefixing", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Notes" },
            { id = "bbbbbbbb2222", title = "Notes?" },
            { id = "cccccccc3333", title = "Other" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_Notes_aaaaaaaa")
        assert_eq(names["bbbbbbbb2222"], "02_Notes_bbbbbbbb")
        assert_eq(names["cccccccc3333"], "03_Other")
    end)

    it("a_page_keeps_its_suffix_when_siblings_are_reordered", function()
        local a = { id = "aaaaaaaa1111", title = "Notes" }
        local b = { id = "bbbbbbbb2222", title = "Notes" }
        local before = S:resolveOrderedFilenames({ a, b })
        local after = S:resolveOrderedFilenames({ b, a })
        assert_eq(before["aaaaaaaa1111"], "01_Notes_aaaaaaaa")
        assert_eq(after["aaaaaaaa1111"], "02_Notes_aaaaaaaa")
        assert_true(after["aaaaaaaa1111"] ~= before["bbbbbbbb2222"])
    end)

    it("keeps_prefixed_names_within_the_byte_budget", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = string.rep("x", 200) },
        })
        assert_eq(#names["aaaaaaaa1111"], 80)
        assert_match(names["aaaaaaaa1111"], "^01_x+$")
    end)

    it("keeps_prefixed_and_suffixed_names_within_the_byte_budget", function()
        local long = string.rep("x", 200)
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = long },
            { id = "bbbbbbbb2222", title = long },
        })
        for _, name in pairs(names) do
            assert_true(#name <= 80, "name too long: " .. #name)
        end
        assert_match(names["aaaaaaaa1111"], "^01_x+_aaaaaaaa$")
    end)

    -- Two titles that differ only beyond the shortened budget would otherwise
    -- get the same stem with nothing to tell them apart but the prefix.
    it("detects_collisions_created_by_the_shorter_budget", function()
        local base = string.rep("x", 78)
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = base .. "A" },
            { id = "bbbbbbbb2222", title = base .. "B" },
        })
        assert_contains(names["aaaaaaaa1111"], "aaaaaaaa")
        assert_contains(names["bbbbbbbb2222"], "bbbbbbbb")
    end)

    it("preserves_utf8_titles", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "读书笔记" },
            { id = "bbbbbbbb2222", title = "Café notes" },
            { id = "cccccccc3333", title = "Проект" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_读书笔记")
        assert_eq(names["bbbbbbbb2222"], "02_Café_notes")
        assert_eq(names["cccccccc3333"], "03_Проект")
    end)

    it("truncates_utf8_titles_on_a_character_boundary", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = string.rep("图", 100) },
            { id = "bbbbbbbb2222", title = string.rep("图", 100) },
        })
        for _, name in pairs(names) do
            assert_true(#name <= 80, "name too long: " .. #name)
            assert_eq(table.concat(h.util.splitToChars(name)), name,
                "truncated name contains an invalid UTF-8 sequence")
        end
    end)

    -- Behind a prefix a reserved name is harmless, and the "_" escape would
    -- give "01__CON", which relativeDirectory collapses to a different name.
    it("does_not_double_the_separator_for_reserved_names", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "CON" },
            { id = "bbbbbbbb2222", title = "lpt1" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_CON")
        assert_eq(names["bbbbbbbb2222"], "02_lpt1")
    end)

    -- A sibling may become a folder, and every folder passes through
    -- relativeDirectory: a name it would rewrite is a folder on disk that does
    -- not match the name the walker recorded.
    it("every_name_is_a_fixed_point_of_relative_directory", function()
        local long = string.rep("图", 100)
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "CON" },
            { id = "bbbbbbbb2222", title = "  Notes. " },
            { id = "cccccccc3333", title = "a / b ? c" },
            { id = "dddddddd4444", title = long },
            { id = "eeeeeeee5555", title = long },
            { id = "ffffffff6666", title = "" },
            { id = "abababab7777", title = "_x_" },
        })
        for _, name in pairs(names) do
            assert_eq(S:relativeDirectory(name), name)
        end
    end)

    it("gives_untitled_pages_a_name", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_untitled")
    end)

    it("skips_entries_with_no_id_without_leaving_a_gap", function()
        h.logger.reset()
        local names = S:resolveOrderedFilenames({
            { title = "No id at all" },
            { id = "aaaaaaaa1111", title = "Good" },
        })
        assert_eq(names["aaaaaaaa1111"], "01_Good")
        assert_true(h.logger.logged("warn", "no id"))
    end)

    it("handles_an_empty_list", function()
        local names, width = S:resolveOrderedFilenames({})
        assert_eq(next(names), nil)
        assert_eq(width, 2)
    end)
end)

-- Storage takes a directory relative to save_dir rather than a database name.
describe("relativeDirectories", function()
    -- D7: a directly selected database passes its sanitised name and must get
    -- exactly the path it always had, or every existing book is orphaned.
    it("database_paths_are_unchanged", function()
        local cases = {
            { "Reading List", "/tmp/notion_sync/Reading_List/a.epub" },
            { "书库", "/tmp/notion_sync/书库/a.epub" },
            { "CON", "/tmp/notion_sync/_CON/a.epub" },
            { "", "/tmp/notion_sync/untitled_database/a.epub" },
            { "  .Notes. ", "/tmp/notion_sync/Notes/a.epub" },
            { "a/b", "/tmp/notion_sync/a_b/a.epub" },
            { string.rep("d", 300), "/tmp/notion_sync/" .. string.rep("d", 80) .. "/a.epub" },
        }
        for _, case in ipairs(cases) do
            local dir = S:sanitizeDatabaseName(case[1])
            assert_eq(S:getOutputPath("a.epub", dir), case[2], case[1])
        end
    end)

    it("nested_directories_are_joined", function()
        assert_eq(S:getOutputPath("01_1.1_Fleet.epub", "KB/02_Foundation"),
            "/tmp/notion_sync/KB/02_Foundation/01_1.1_Fleet.epub")
    end)

    it("an_empty_directory_is_save_dir_itself", function()
        assert_eq(S:getOutputPath("a.epub", ""), "/tmp/notion_sync/a.epub")
        assert_eq(S:getOutputPath("a.epub", nil), "/tmp/notion_sync/a.epub")
    end)

    -- Directory names come from Notion titles; nothing may escape save_dir.
    it("cannot_escape_save_dir", function()
        assert_eq(S:getOutputPath("a.epub", "../x"), "/tmp/notion_sync/untitled/x/a.epub")
        assert_eq(S:getOutputPath("a.epub", "/etc"), "/tmp/notion_sync/etc/a.epub")
        assert_eq(S:getOutputPath("a.epub", "a//b/"), "/tmp/notion_sync/a/b/a.epub")
    end)

    it("output_exists_looks_in_the_relative_directory", function()
        local tmpdir = (os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"):gsub("\\", "/")
        local s = Storage:new(tmpdir)
        local path = tmpdir .. "/notionsync_exists_probe.epub"
        local f = assert(io.open(path, "w"))
        f:close()
        -- Removed before any assertion can throw, so a failure leaks nothing.
        local at_root = s:outputExists("notionsync_exists_probe.epub", "")
        local elsewhere = s:outputExists("notionsync_exists_probe.epub", "elsewhere")
        os.remove(path)
        assert_true(at_root)
        assert_false(elsewhere)
    end)

    -- A real file one level down: the runner works from the repository root.
    it("output_exists_finds_a_file_in_a_nested_directory", function()
        local s = Storage:new(".")
        assert_true(s:outputExists("storage.lua", "notionsync.koplugin"))
        assert_false(s:outputExists("storage.lua", "spec"))
    end)

    it("should_sync_checks_the_given_directory", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        local asked
        s.outputExists = function(_, filename, dir)
            asked = dir .. "/" .. filename
            return true
        end
        s:recordSynced("p1", "T1", "a.epub", "KB/02_Foundation", "root1")
        assert_false(s:shouldSync("p1", "T1", "a.epub", "KB/02_Foundation"))
        assert_eq(asked, "KB/02_Foundation/a.epub")
    end)
end)

describe("syncRecords", function()
    -- A move keeps a page's last_edited_time, so only the path can reveal it.
    it("record_path_is_relative_to_save_dir", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s:recordSynced("p1", "T1", "01_Start_here.epub", "KB")
        assert_eq(s.pages["p1"].path, "KB/01_Start_here.epub")
        s:recordSynced("p2", "T1", "a.epub", "Reading_List")
        assert_eq(s.pages["p2"].path, "Reading_List/a.epub")
    end)

    it("record_carries_the_owning_tree", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s:recordSynced("p1", "T1", "a.epub", "KB", "root-id")
        assert_eq(s.pages["p1"].root, "root-id")
    end)

    it("a_database_record_has_no_root", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s:recordSynced("p1", "T1", "a.epub", "Reading_List")
        assert_eq(s.pages["p1"].root, nil)
    end)

    -- Phase 5: relocate.lua points a record at its book's new path; the rest
    -- of the record stands, because a move changes neither content nor time.
    it("updatePath_moves_only_the_path", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s:recordSynced("p1", "T1", "01_A.epub", "KB", "kb", "sig")
        s.state_dirty = false
        s:updatePath("p1", "KB/02_A.epub")
        assert_eq(s.pages.p1.path, "KB/02_A.epub")
        assert_eq(s.pages.p1.last_edited, "T1")
        assert_eq(s.pages.p1.root, "kb")
        assert_eq(s.pages.p1.refs, "sig")
        assert_true(s.state_dirty)
        s:updatePath("nope", "x")
        assert_eq(s.pages.nope, nil, "no record is invented")
    end)

    it("forget_drops_only_the_record", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s:recordSynced("p1", "T1", "a.epub", "KB", "kb")
        s.state_dirty = false
        s:forget("p1")
        assert_eq(s.pages.p1, nil)
        assert_true(s.state_dirty)
    end)
end)

-- Phase 5: a parent's "-> child" lines go stale when a child is renamed,
-- reordered, moved in or deleted, none of which moves the parent's own
-- timestamp (notion-api-facts.md). The signature of its references does.
describe("relinked_parents", function()
    local function storage_with(record)
        local s = Storage:new("/tmp/notion_sync")
        s.pages = { p = record }
        s.outputExists = function() return true end
        return s
    end

    it("rebuilds_a_parent_whose_references_changed", function()
        local s = storage_with({ last_edited = "T1", path = "KB/00_KB.epub", refs = "c=01_A.epub" })
        local should, reason = s:shouldSync("p", "T1", "00_KB.epub", "KB", "c=02_A.epub")
        assert_true(should)
        assert_eq(reason, "relinked")
    end)

    it("leaves_a_parent_whose_references_are_the_same", function()
        local s = storage_with({ last_edited = "T1", path = "KB/00_KB.epub", refs = "c=01_A.epub" })
        local should, reason = s:shouldSync("p", "T1", "00_KB.epub", "KB", "c=01_A.epub")
        assert_false(should)
        assert_eq(reason, "unchanged")
    end)

    -- Written by Phases 3-4, before signatures existed: rebuilt once.
    it("rebuilds_a_parent_recorded_without_a_signature", function()
        local s = storage_with({ last_edited = "T1", path = "KB/00_KB.epub" })
        local _, reason = s:shouldSync("p", "T1", "00_KB.epub", "KB", "c=01_A.epub")
        assert_eq(reason, "relinked")
    end)

    it("a_leaf_or_row_has_no_signature_and_stays_unchanged", function()
        local s = storage_with({ last_edited = "T1", path = "DB/a.epub" })
        local should = s:shouldSync("p", "T1", "a.epub", "DB", nil)
        assert_false(should)
    end)

    it("an_edit_still_reads_as_edited", function()
        local s = storage_with({ last_edited = "T1", path = "KB/00_KB.epub", refs = "x" })
        local _, reason = s:shouldSync("p", "T2", "00_KB.epub", "KB", "y")
        assert_eq(reason, "edited")
    end)

    it("records_the_signature", function()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s:recordSynced("p", "T1", "00_KB.epub", "KB", "kb", "c=01_A.epub")
        assert_eq(s.pages.p.refs, "c=01_A.epub")
    end)
end)

-- The sync loop derives each database's folder once and hands the same value
-- to every storage call. Only the paths that need no network are exercised
-- here: unchanged and adopted pages.
describe("database_dir_wiring", function()
    local Sync = h.load_plugin("main")

    local function run_with(db_name, record)
        h.Trapper.resetRecorder()
        local storage = Storage:new("/tmp/notion_sync")
        storage.pages = { p1 = record }
        local asked = {}
        storage.outputExists = function(_, _filename, dir)
            asked[#asked + 1] = dir
            return true
        end
        local api = {
            resetRetryBudget = function() end,
            getAllPages = function()
                return true, { { id = "p1", last_edited_time = "T1" } }, false
            end,
            getPageTitle = function() return "Page" end,
        }
        local s = setmetatable({
            api = api,
            storage = storage,
            selected_databases = { { id = "db1", name = db_name } },
        }, { __index = Sync })
        local stats = {
            new = 0, updated = 0, unchanged = 0, failed = 0, truncated = 0,
            partial = 0, page_limited = 0, failed_titles = {}, unsupported = {},
            cancelled = false, moved = 0, deferred = {}, orphans = {},
        }
        s:runSyncLoop({}, stats, nil)
        return storage, asked, stats
    end

    it("checks_the_sanitised_database_folder", function()
        local _, asked, stats = run_with("Q1/Q2", { last_edited = "T1", path = "x" })
        assert_eq(stats.unchanged, 1)
        assert_eq(asked[1], "Q1_Q2")
    end)

    it("an_empty_database_name_keeps_its_fallback_folder", function()
        local _, asked = run_with("", { last_edited = "T1", path = "x" })
        assert_eq(asked[1], "untitled_database")
    end)

    it("an_adopted_record_is_stamped_with_its_relative_path", function()
        local storage = run_with("Q1/Q2", { migrated = true })
        assert_eq(storage.pages["p1"].path, "Q1_Q2/Page.epub")
        assert_eq(storage.pages["p1"].last_edited, "T1")
        assert_eq(storage.pages["p1"].root, nil)
    end)
end)

-- Page trees shorten deep names to keep whole paths within a budget
-- (pagetree.lua). The default must stay MAX_NAME_BYTES so database names do not
-- change (D7).
describe("name_budgets", function()
    it("sanitizeName_truncates_to_max_bytes_on_a_character_boundary", function()
        -- 读 is three bytes: a budget of 7 fits "ab" plus one character.
        assert_eq(S:sanitizeName("ab读书笔记", "x", 7), "ab读")
    end)

    it("sanitizeName_never_exceeds_the_default_limit", function()
        local long = string.rep("a", 200)
        assert_eq(#S:sanitizeName(long, "x", 500), Storage.MAX_NAME_BYTES)
        assert_eq(#S:sanitizeName(long, "x"), Storage.MAX_NAME_BYTES)
    end)

    it("resolveOrderedFilenames_bounds_names_including_the_prefix", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = string.rep("word ", 20) },
        }, "", 20)
        assert_eq(names["aaaaaaaa1111"], "01_word_word_word_wo")
    end)

    -- Two titles that only differ past a shortened budget still collide, and
    -- are told apart by id rather than left identical after the prefix.
    it("resolveOrderedFilenames_detects_collisions_within_the_budget", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Same long beginning here one" },
            { id = "bbbbbbbb2222", title = "Same long beginning here two" },
        }, "", 24)
        assert_eq(names["aaaaaaaa1111"], "01_Same_long_be_aaaaaaaa")
        assert_eq(names["bbbbbbbb2222"], "02_Same_long_be_bbbbbbbb")
    end)

    -- No room for any of the title next to the id: the id stands alone rather
    -- than leaving "01__<id>", which relativeDirectory would collapse.
    it("resolveOrderedFilenames_drops_the_separator_when_no_title_fits", function()
        local names = S:resolveOrderedFilenames({
            { id = "aaaaaaaa1111", title = "Same long one" },
            { id = "bbbbbbbb2222", title = "Same long two" },
        }, "", 12)
        assert_eq(names["aaaaaaaa1111"], "01_aaaaaaaa")
        assert_eq(names["bbbbbbbb2222"], "02_bbbbbbbb")
        for _, name in pairs(names) do
            assert_eq(S:relativeDirectory(name), name)
        end
    end)
end)

-- D22: Notion rounds last_edited_time down to the minute, so an edit made in
-- the minute a sync read the page leaves the timestamp as it was recorded.
describe("recheck_rounded_minutes", function()
    local EDIT = "2026-12-08T10:15:00.000Z"
    local AT = 1796724900 -- EDIT, by Python's calendar.timegm

    it("reads_notions_timestamps_as_utc", function()
        assert_eq(Storage.editTime(EDIT), AT)
        assert_eq(Storage.editTime("1970-01-01T00:00:00.000Z"), 0)
        assert_eq(Storage.editTime("2024-02-29T23:59:00.000Z"), 1709251140)
        assert_eq(Storage.editTime("2100-03-01T00:00:00Z"), 4107542400)
        assert_eq(Storage.editTime("2026-12-08T11:15:00.000+01:00"), AT)
        assert_eq(Storage.editTime("2026-12-08T09:45:00.000-00:30"), AT)
    end)

    it("round_trips_every_month_for_a_century", function()
        for t = 0, 4107542400, 2629743 do
            local iso = os.date("!%Y-%m-%dT%H:%M:%S.000Z", t)
            assert_eq(Storage.editTime(iso), t, iso)
        end
    end)

    it("an_unreadable_timestamp_has_no_time", function()
        assert_eq(Storage.editTime("T1"), nil)
        assert_eq(Storage.editTime(nil), nil)
        assert_eq(Storage.editTime("2026-12-08 10:15:00"), nil)
    end)

    it("rechecks_a_page_fetched_within_two_minutes_after_its_edit", function()
        assert_true(Storage.needsRecheck(EDIT, AT))
        assert_true(Storage.needsRecheck(EDIT, AT + 59))
        assert_true(Storage.needsRecheck(EDIT, AT + 119))
        assert_false(Storage.needsRecheck(EDIT, AT + 120))
        assert_false(Storage.needsRecheck(EDIT, AT + 86400))
    end)

    -- A clock a little behind Notion's still rechecks; one far behind (an
    -- unset clock) must not rebuild every page on every sync.
    it("a_device_clock_far_behind_never_rechecks", function()
        assert_true(Storage.needsRecheck(EDIT, AT - 60))
        assert_false(Storage.needsRecheck(EDIT, AT - 61))
        assert_false(Storage.needsRecheck(EDIT, 0))
    end)

    it("an_unreadable_timestamp_or_time_never_rechecks", function()
        assert_false(Storage.needsRecheck("T1", AT))
        assert_false(Storage.needsRecheck(nil, AT))
        assert_false(Storage.needsRecheck(EDIT, nil))
    end)

    -- A bundle: any member edited just before the fetch.
    -- PR #22 review F1: a member with no timestamp must not hide later ones.
    it("a_list_with_a_missing_timestamp_still_checks_the_rest", function()
        assert_true(Storage.needsRecheck({ nil, EDIT }, AT + 10))
        assert_true(Storage.needsRecheck({ [1] = "T1", [3] = EDIT }, AT + 10))
    end)

    -- PR #22 review F5: the parser says nil for anything that is not one.
    it("a_malformed_timestamp_has_no_time", function()
        assert_eq(Storage.editTime("2026-12-08T10:15:00123Z"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:15:00.Z"), nil)
        assert_eq(Storage.editTime("2026-13-08T10:15:00.000Z"), nil)
        assert_eq(Storage.editTime("2026-12-32T10:15:00.000Z"), nil)
        assert_eq(Storage.editTime("2026-12-00T10:15:00.000Z"), nil)
        assert_eq(Storage.editTime("2026-12-08T24:15:00.000Z"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:60:00.000Z"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:15:61.000Z"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:15:00.000+24:00"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:15:00.000+01:60"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:15:00.000Zjunk"), nil)
        assert_eq(Storage.editTime("2026-12-08T10:15:00.5Z"), AT)
        assert_eq(Storage.editTime("2026-12-08T10:15:00Z"), AT)
    end)

    it("a_list_rechecks_if_any_member_is_recent", function()
        assert_true(Storage.needsRecheck({ "2026-01-01T00:00:00.000Z", EDIT, "T1" }, AT + 10))
        assert_false(Storage.needsRecheck({ "2026-01-01T00:00:00.000Z", "T1" }, AT + 10))
        assert_false(Storage.needsRecheck({}, AT))
    end)

    local function storage()
        local s = Storage:new("/tmp/notion_sync")
        s.pages = {}
        s.outputExists = function() return true end
        return s
    end

    it("a_recheck_record_is_rebuilt_once_then_settles", function()
        local s = storage()
        s:recordSynced("p", EDIT, "a.epub", "DB", nil, nil, nil, true)
        assert_eq(s.pages.p.recheck, true)
        local should, reason = s:shouldSync("p", EDIT, "a.epub", "DB")
        assert_true(should)
        assert_eq(reason, "recheck")
        s:recordSynced("p", EDIT, "a.epub", "DB", nil, nil, nil, false)
        assert_eq(s.pages.p.recheck, nil)
        local again, why = s:shouldSync("p", EDIT, "a.epub", "DB")
        assert_false(again)
        assert_eq(why, "unchanged")
    end)

    it("an_edit_or_a_relink_is_still_reported_as_such", function()
        local s = storage()
        s:recordSynced("p", EDIT, "a.epub", "DB", nil, "x", nil, true)
        local _, edited = s:shouldSync("p", "2026-12-08T10:16:00.000Z", "a.epub", "DB", "x")
        assert_eq(edited, "edited")
        local _, relinked = s:shouldSync("p", EDIT, "a.epub", "DB", "y")
        assert_eq(relinked, "relinked")
    end)

    it("a_missing_book_is_still_missing", function()
        local s = storage()
        s:recordSynced("p", EDIT, "a.epub", "DB", nil, nil, nil, true)
        s.outputExists = function() return false end
        local _, reason = s:shouldSync("p", EDIT, "a.epub", "DB")
        assert_eq(reason, "missing")
    end)
end)

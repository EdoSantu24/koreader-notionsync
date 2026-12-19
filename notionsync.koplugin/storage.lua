local ffiUtil = require("ffi/util")
local util = require("util")
local LuaSettings = require("luasettings")
local logger = require("logger")

local NotionStorage = {}

--------------------------------------------------------------------------------
-- Filenames
--------------------------------------------------------------------------------

-- Characters that genuinely cannot appear in a filename, plus control bytes.
--
-- The previous pattern was the inverse of this -- it kept only `[%w%s-_]` and
-- DELETED everything else. Because Lua patterns are byte-oriented and `%w` is
-- ASCII-only, that deleted every byte >= 0x80: a page titled 读书笔记 became
-- `untitled.epub`, and a second such page overwrote the first while both were
-- recorded as synced. Silent, unrecoverable data loss.
--
-- Bytes >= 0x80 are now never touched, which makes this UTF-8 safe by
-- construction without needing a utf8 library (LuaJIT has none).
local UNSAFE_CHARS = '[/\\:%*%?"<>|%c]'

-- The device's user partition is FAT32 and files get copied off it over USB, so
-- Windows' rules apply even though the plugin runs on Linux.
local RESERVED_NAMES = {
    CON = true, PRN = true, AUX = true, NUL = true,
    COM1 = true, COM2 = true, COM3 = true, COM4 = true, COM5 = true,
    COM6 = true, COM7 = true, COM8 = true, COM9 = true,
    LPT1 = true, LPT2 = true, LPT3 = true, LPT4 = true, LPT5 = true,
    LPT6 = true, LPT7 = true, LPT8 = true, LPT9 = true,
}

-- Byte budget, not a character count: FAT32 limits the name in bytes, and one
-- CJK character costs three. Leaves room for the extension and a collision
-- suffix.
local MAX_NAME_BYTES = 80
-- Exposed so pagetree.lua can reserve room for a database's row names, which
-- are always MAX_NAME_BYTES plus ".epub" at most (D7).
NotionStorage.MAX_NAME_BYTES = MAX_NAME_BYTES

-- Truncates to at most `budget` BYTES without splitting a UTF-8 sequence. A
-- blind :sub() can leave half a multi-byte character behind, which is invalid on
-- some filesystems and renders as a replacement glyph.
local function truncate_utf8(text, budget)
    if #text <= budget then return text end
    local kept, used = {}, 0
    for _, char in ipairs(util.splitToChars(text)) do
        if used + #char > budget then break end
        kept[#kept + 1] = char
        used = used + #char
    end
    return table.concat(kept)
end

-- Short, stable discriminator for a page. Derived from the Notion id so the same
-- collision always resolves to the same filename, unlike a counter, which would
-- depend on processing order and rename files between runs.
local function id_suffix(page_id, length)
    local hex = tostring(page_id or ""):lower():gsub("[^0-9a-f]", "")
    if hex == "" then return "0" end
    return hex:sub(1, length or 8)
end

-- Suffix length just long enough to tell every page in a colliding group apart.
--
-- Eight hex digits is 32 bits and almost always enough, but "almost always" is
-- not a guarantee -- and two pages sharing a suffix would silently reintroduce
-- the overwrite this whole mechanism exists to prevent. So it is verified rather
-- than assumed, growing the discriminator until the group is distinguishable.
local function unique_suffixes(group)
    for length = 8, 32, 8 do
        local seen, unique = {}, true
        for _, entry in ipairs(group) do
            local suffix = id_suffix(entry.id, length)
            if seen[suffix] then
                unique = false
                break
            end
            seen[suffix] = true
        end
        if unique then
            local out = {}
            for _, entry in ipairs(group) do
                out[entry.id] = id_suffix(entry.id, length)
            end
            return out, length
        end
    end
    -- Two pages with identical ids should be impossible; if it happens, fall back
    -- to the index so the names are at least distinct.
    logger.warn("NotionStorage: page ids are not distinguishable, using positions")
    local out = {}
    for index, entry in ipairs(group) do
        out[entry.id] = tostring(index)
    end
    return out, 8
end

-- state_path is optional; without it sync state is held in memory only, which is
-- what the tests do.
function NotionStorage:new(sync_dir, state_path)
    local o = {
        sync_dir = sync_dir,
        -- The pre-timestamp history file, read once for migration.
        synced_ids_file = ffiUtil.joinPath(sync_dir, ".synced_ids"),
        state_path = state_path,
        pages = {},
        state_dirty = false,
    }
    setmetatable(o, self)
    self.__index = self
    return o
end

--------------------------------------------------------------------------------
-- Sync state
--------------------------------------------------------------------------------
--
-- Keyed by Notion page id, holding the page's last_edited_time so an edit in
-- Notion actually triggers a re-sync. Previously only the id was recorded, so a
-- page fixed in Notion kept its stale copy forever and "Clear sync history" --
-- which re-downloads everything -- was the only lever.
--
-- Lives in KOReader's settings directory rather than in save_dir, so changing the
-- save directory does not throw the history away. A missing output file is still
-- detected separately, so deleting a book always re-syncs it.

-- Reads the state file, migrating the old format on first run.
function NotionStorage:loadState()
    -- Whether a state file already had records is tracked explicitly rather than
    -- inferred from self.pages being nil: new() initialises it to an empty table
    -- so every other method is safe before loadState, which made the nil test
    -- silently never fire and skipped migration entirely.
    local stored = nil
    if self.state_path then
        self.state = LuaSettings:open(self.state_path)
        stored = self.state:readSetting("pages")
    end

    if stored then
        self.pages = stored
    else
        -- No state file yet, so import the pre-timestamp history if one exists.
        self.pages = self:migrateLegacyIds()
        self.state_dirty = true
        self:flushState()
    end
    return self.pages
end

-- The old format was one "<page_id>:<format>" per line, append-only, with no
-- timestamps at all.
--
-- last_edited is deliberately left nil rather than guessed. Treating "unknown" as
-- stale would re-download the entire library on upgrade; instead the first sync
-- ADOPTS whatever Notion currently reports for any page whose file is already
-- present. The cost is that an edit made before upgrading is missed exactly once,
-- which is a far better trade than re-fetching everything.
function NotionStorage:migrateLegacyIds()
    local pages = {}
    local file = io.open(self.synced_ids_file, "r")
    if not file then return pages end

    local count = 0
    for line in file:lines() do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed and trimmed ~= "" then
            -- Legacy keys were "<id>:<format>"; the format is dropped because
            -- EPUB is the only output now. An old ":md" record maps to the same
            -- id, and the missing .epub file makes it re-sync anyway.
            local id = trimmed:match("^([^:]+)")
            if id and id ~= "" and not pages[id] then
                -- Flagged explicitly rather than represented by a missing
                -- last_edited. A bare nil would be indistinguishable from "we
                -- recorded this page but learned no timestamp", and that case
                -- must re-sync, not be adopted forever.
                pages[id] = { migrated = true }
                count = count + 1
            end
        end
    end
    file:close()

    if count > 0 then
        logger.info("NotionStorage: migrated", count,
            "sync record(s) with no known edit time; they will be adopted on this sync")
    end
    return pages
end

-- D22: Notion rounds last_edited_time down to the minute
-- (notion-api-facts.md). A page whose content was fetched less than a minute
-- after that rounded time can be edited again within the same minute without
-- the timestamp moving, and the edit would never be noticed. Its record gets
-- `recheck`, and the next sync fetches it again. The window is that minute
-- plus a minute of slack for the device's clock.
NotionStorage.RECHECK_WINDOW = 120
-- A device clock further behind Notion's than this is taken as wrong (an
-- unset clock) rather than as a fetch made before the edit: rechecking on
-- it would rebuild every recently edited page on every sync.
NotionStorage.CLOCK_SLACK = 60

-- Days from 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's
-- days_from_civil). os.time would read the fields as local time.
local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * ((m + 9) % 12) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

-- Seconds since the epoch for an ISO 8601 timestamp as Notion writes it
-- (`2026-12-08T10:15:00.000Z`, or with a `+hh:mm` offset), nil for anything
-- else. Only for D22's window: change detection compares the strings.
function NotionStorage.editTime(iso)
    if type(iso) ~= "string" then return nil end
    local y, mo, d, hh, mi, ss, rest =
        iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
    if not y then return nil end
    -- Fractional seconds: a dot, then at least one digit.
    if rest:sub(1, 1) == "." then
        rest = rest:match("^%.%d+(.*)$")
        if not rest then return nil end
    end
    local offset
    if rest == "Z" then
        offset = 0
    else
        local sign, oh, om = rest:match("^([%+%-])(%d%d):(%d%d)$")
        if not sign then return nil end
        oh, om = tonumber(oh), tonumber(om)
        if oh > 23 or om > 59 then return nil end
        offset = (oh * 3600 + om * 60) * (sign == "-" and -1 or 1)
    end
    y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
    hh, mi, ss = tonumber(hh), tonumber(mi), tonumber(ss)
    if mo < 1 or mo > 12 or d < 1 or d > 31 or hh > 23 or mi > 59 or ss > 60 then
        return nil
    end
    return days_from_civil(y, mo, d) * 86400 + hh * 3600 + mi * 60 + ss - offset
end

-- Whether a fetch that started at `fetch_started` (os.time, taken before the
-- first request) may have missed an edit made in the same minute as
-- `edited`. `edited` is a timestamp, or for a bundle the list of its
-- members' timestamps.
function NotionStorage.needsRecheck(edited, fetch_started)
    if type(fetch_started) ~= "number" then return false end
    local list = type(edited) == "table" and edited or { edited }
    -- pairs, not ipairs: a member with no timestamp leaves a hole, and
    -- ipairs would stop there and never see the members after it.
    for _, iso in pairs(list) do
        local at = NotionStorage.editTime(iso)
        if at and fetch_started >= at - NotionStorage.CLOCK_SLACK
            and fetch_started < at + NotionStorage.RECHECK_WINDOW then
            return true
        end
    end
    return false
end

-- Returns should_sync, reason -- one of new, missing, edited, relinked,
-- recheck, unchanged, adopted.
--
-- The timestamp comparison is exact string equality, deliberately: Notion returns
-- a canonical ISO 8601 form, so there is nothing to gain from parsing it and no
-- timezone handling to get wrong. The trade is that the same instant serialised
-- differently reads as changed, costing one re-download.
--
-- `dir` is relative to save_dir, as for getOutputPath.
--
-- `refs` (page trees only) is PageTree.signature of the page's "-> child"
-- references. A child renamed, reordered, moved in or deleted changes what
-- the parent must say about it without changing the parent's own timestamp
-- (notion-api-facts.md), so a differing signature rebuilds the parent:
-- reason "relinked".
function NotionStorage:shouldSync(page_id, last_edited, filename, dir, refs)
    local record = self.pages[page_id]
    if not record then return true, "new" end

    -- Checked before the timestamp: a deleted book must come back even if Notion
    -- says nothing changed.
    if not self:outputExists(filename, dir) then
        return true, "missing"
    end

    -- Imported from the pre-timestamp format: the file is here, so take Notion's
    -- current timestamp as the baseline instead of re-downloading the library.
    if record.migrated then
        return false, "adopted"
    end

    -- A record with no timestamp that was NOT migrated means the last sync could
    -- not determine one. Re-syncing is the safe reading: adopting it would freeze
    -- the page permanently, since every later comparison would take this same
    -- branch and never notice an edit.
    if record.last_edited == nil then
        return true, "edited"
    end

    if record.last_edited ~= last_edited then
        return true, "edited"
    end
    -- A parent recorded before Phase 5 has no signature and is rebuilt once.
    if record.refs ~= refs then
        return true, "relinked"
    end
    -- D22: fetched within 2 minutes after its edit time. Fetched again; a
    -- fetch that starts after that window settles it.
    if record.recheck then
        return true, "recheck"
    end
    return false, "unchanged"
end

-- `path` is stored relative to save_dir, so a moved page is detectable by path
-- (a move does not change its last_edited_time). Records written before page
-- trees hold a bare filename. `root` is the id of the page tree that owns the
-- page, nil for a directly selected database; it scopes the orphan check to
-- one tree. `refs` is the signature shouldSync compares. `chapters` (bundle
-- mode only) is the book's chapter ids in spine order, which the next rebuild
-- needs to move KOReader's saved positions to their chapters (D20).
-- `recheck` (needsRecheck, D22) makes the next sync fetch the page again.
function NotionStorage:recordSynced(page_id, last_edited, filename, dir, root, refs, chapters,
                                    recheck)
    self.pages[page_id] = {
        last_edited = last_edited,
        path = self:relativePath(filename, dir),
        root = root,
        refs = refs,
        chapters = chapters,
        recheck = recheck or nil,
        synced_at = os.time(),
    }
    self.state_dirty = true
end

-- Points a record at the path its book was moved to (relocate.lua). The rest
-- of the record stands: a move changes neither content nor timestamp.
function NotionStorage:updatePath(page_id, path)
    local record = self.pages[page_id]
    if not record then return end
    record.path = path
    self.state_dirty = true
end

-- Drops a record whose book is gone from both Notion and the device. Only the
-- record: nothing on the device is ever deleted (D6).
function NotionStorage:forget(page_id)
    if self.pages[page_id] == nil then return end
    self.pages[page_id] = nil
    self.state_dirty = true
end

function NotionStorage:flushState()
    if not self.state_dirty then return false end
    if not self.state then
        self.state_dirty = false
        return false
    end
    self.state:saveSetting("pages", self.pages)
    self.state:flush()
    self.state_dirty = false
    return true
end

function NotionStorage:countSyncedPages()
    local count = 0
    for _ in pairs(self.pages) do count = count + 1 end
    return count
end

-- Creates a directory and any missing parents. Returns ok, err.
--
-- This used to try lfs.mkdir (not recursive, so it failed whenever a parent was
-- missing) and then fall back to os.execute("mkdir -p " .. path). That shell call
-- was unquoted, so any save directory containing a space created two wrong
-- directories instead of one -- and its result was discarded, so the failure was
-- invisible. util.makePath is recursive, involves no shell, and reports failure.
function NotionStorage:ensureDirectory(path)
    if util.pathExists(path) then return true end

    local ok, err = util.makePath(path)
    if not ok then
        -- Logged with the reason, because everything downstream of this writes
        -- files and "could not create the directory" is the most useful thing to
        -- know when nothing appears on the device. The user still sees a failure:
        -- the EPUB build then cannot open its output and reports that page.
        logger.warn("NotionStorage: could not create directory", path, tostring(err))
        return false, err
    end
    return true
end

function NotionStorage:initialize()
    self:ensureDirectory(self.sync_dir)
end

-- Forgets every record, so the next sync re-downloads everything. The output
-- files themselves are left alone and will simply be overwritten.
function NotionStorage:clearSyncHistory()
    self.pages = {}
    self.state_dirty = true

    if not self.state then return true end

    local ok, err = pcall(function() self:flushState() end)
    if not ok then
        -- Surfaced to the user, so it must also be diagnosable: on-device there is
        -- no way to inspect state interactively, only crash.log after the fact.
        logger.warn("NotionStorage: could not clear sync history:", tostring(err))
        return false, err
    end
    logger.info("NotionStorage: cleared sync history")
    return true
end

-- Turns arbitrary text into a safe filename stem.
--
-- Whitespace and unsafe characters both collapse to a single "_", which keeps
-- existing ASCII filenames byte-identical to what the old sanitiser produced --
-- important, because a changed name means the next sync writes a new file and
-- orphans the old one.
--
-- max_bytes (optional, capped at MAX_NAME_BYTES) is for page trees, whose deep
-- names are shortened to keep the whole path within a budget.
function NotionStorage:sanitizeName(text, fallback, max_bytes)
    local safe = tostring(text or "")
    safe = safe:gsub("%s+", "_")
    safe = safe:gsub(UNSAFE_CHARS, "_")
    safe = safe:gsub("_+", "_")
    -- Leading/trailing dots and underscores are stripped; a trailing dot or space
    -- in particular is invalid on Windows, which matters for USB copies.
    safe = safe:gsub("^[_%.]+", ""):gsub("[_%.%s]+$", "")

    safe = truncate_utf8(safe, math.min(max_bytes or MAX_NAME_BYTES, MAX_NAME_BYTES))
    -- Truncation can expose a new trailing separator.
    safe = safe:gsub("[_%.%s]+$", "")

    if safe == "" then return fallback end
    if RESERVED_NAMES[safe:upper()] then return "_" .. safe end
    return safe
end

function NotionStorage:sanitizeDatabaseName(database_name)
    return self:sanitizeName(database_name, "untitled_database")
end

-- Normalises a directory relative to save_dir: "" is save_dir itself, and
-- segments are "/"-separated.
--
-- Every segment is sanitised. Segments come from Notion titles, so this keeps
-- every output under save_dir whatever a caller passes ("..", "a/../b", a
-- leading "/"), and it is free for names that are already sanitised because
-- sanitizeName is idempotent -- which is what keeps database paths unchanged
-- (D7): the database case passes sanitizeDatabaseName(name) and gets it back.
function NotionStorage:relativeDirectory(dir)
    local segments = {}
    for segment in tostring(dir or ""):gmatch("[^/]+") do
        segments[#segments + 1] = self:sanitizeName(segment, "untitled")
    end
    return table.concat(segments, "/")
end

-- Absolute path of a directory relative to save_dir.
function NotionStorage:getDirectory(dir)
    local relative = self:relativeDirectory(dir)
    if relative == "" then return self.sync_dir end
    return ffiUtil.joinPath(self.sync_dir, relative)
end

function NotionStorage:getDatabaseDirectory(database_name)
    return self:getDirectory(self:sanitizeDatabaseName(database_name))
end

-- A page's path relative to save_dir, as stored in its sync record.
function NotionStorage:relativePath(filename, dir)
    local relative = self:relativeDirectory(dir)
    if relative == "" then return filename end
    return relative .. "/" .. filename
end

-- Absolute path of a record's `path`, which is relative to save_dir.
function NotionStorage:absolutePath(relative)
    return ffiUtil.joinPath(self.sync_dir, relative)
end

-- Single-name convenience. Prefer resolveFilenames when a whole database is in
-- view, because only that can see -- and resolve -- a collision between two pages.
function NotionStorage:sanitizeFilename(title, extension)
    -- EPUB is the only output format, so an omitted extension must not produce a
    -- name that outputExists() could never match against what the builder writes.
    extension = extension or ".epub"
    return self:sanitizeName(title, "untitled") .. extension
end

-- Entries that can be keyed by id, in their original order. An entry with no id
-- cannot be keyed in the result, and indexing a table with nil would abort the
-- whole sync.
local function keyed_entries(entries)
    local kept = {}
    for _, entry in ipairs(entries or {}) do
        if type(entry) ~= "table" or entry.id == nil then
            logger.warn("NotionStorage: skipping filename for an entry with no id")
        else
            kept[#kept + 1] = entry
        end
    end
    return kept
end

-- Assigns a collision-free stem to every entry, each at most `budget` bytes.
-- Returns a map of id -> stem.
--
-- Titles are grouped by the stem they produce AFTER truncation to the budget,
-- so two titles that only differ beyond it are recognised as a collision.
--
-- `prefixed` drops the "_" that sanitizeName puts before a reserved name: behind
-- a position prefix "CON" is no longer reserved, and keeping it would produce
-- "01__CON", which relativeDirectory collapses to "01_CON" -- a folder name that
-- no longer matches the one it was given. Unprefixed names keep it (D7).
local function resolve_stems(self, entries, budget, prefixed)
    local by_stem = {}
    for _, entry in ipairs(entries) do
        local stem = self:sanitizeName(entry.title, "untitled")
        stem = truncate_utf8(stem, budget):gsub("[_%.%s]+$", "")
        if prefixed then stem = stem:gsub("^_+", "") end
        if stem == "" then stem = "untitled" end
        by_stem[stem] = by_stem[stem] or {}
        local group = by_stem[stem]
        group[#group + 1] = entry
    end

    local stems = {}
    for stem, group in pairs(by_stem) do
        if #group == 1 then
            stems[group[1].id] = stem
        else
            local suffixes, length = unique_suffixes(group)
            logger.info("NotionStorage:", #group, "pages share the name", stem,
                "-- adding", length, "char id suffixes")
            for _, entry in ipairs(group) do
                -- Re-truncate: the suffix must not push the name over the budget.
                local base = truncate_utf8(stem, budget - (length + 1))
                base = base:gsub("[_%.%s]+$", "")
                -- A budget too tight for any of the title leaves the id alone:
                -- "_<id>" would become "01__<id>", which relativeDirectory
                -- collapses to a different folder name.
                if base == "" then
                    stems[entry.id] = suffixes[entry.id]
                else
                    stems[entry.id] = base .. "_" .. suffixes[entry.id]
                end
            end
        end
    end
    return stems
end

-- Assigns a filename to every page in a database, resolving collisions.
--
-- Done for the whole set at once, rather than one page at a time, so the result
-- does not depend on processing order: if two titles sanitise to the same stem,
-- BOTH get an id suffix. Deciding per-page would suffix only whichever happened
-- to come second, so the two files would swap names whenever Notion returned the
-- pages in a different order.
--
-- entries: array of { id = <notion page id>, title = <raw title> }
-- Returns a map of page id -> filename.
--
-- Caveat worth knowing: a name is suffixed only while the collision exists, so
-- removing one of two clashing pages from the database lets the survivor revert
-- to the unsuffixed name on the next sync, orphaning its old file.
function NotionStorage:resolveFilenames(entries, extension)
    extension = extension or ".epub"

    local names = {}
    -- MAX_NAME_BYTES is sanitizeName's own limit, so the budget truncation in
    -- resolve_stems is a no-op here and database names are unchanged (D7).
    for id, stem in pairs(resolve_stems(self, keyed_entries(entries), MAX_NAME_BYTES)) do
        names[id] = stem .. extension
    end
    return names
end

-- Assigns a filename to every child of one page tree node, prefixed with its
-- position so KOReader's alphabetical listing shows Notion's reading order (D2):
-- "01_Start_here", "02_Foundation", ...
--
-- siblings: array of { id = <notion id>, title = <raw title> } in Notion order.
-- Returns a map of id -> name, and the prefix width.
--
-- Numbering starts at 1 because 0 is reserved for a parent's own content inside
-- its folder (D3). The width is at least 2 and grows with the sibling count, and
-- the parent's "00_" file must use the same width: with 100 children, "00_X"
-- would sort AFTER "001_A", because "_" is a higher byte than any digit.
--
-- The prefix alone already makes every name distinct, but colliding titles are
-- still id-suffixed as in resolveFilenames. That keeps each name tied to its
-- page as well as its position, so a pure reorder can never rename one sibling
-- onto another's old name -- even when two siblings share a title. A title
-- change combined with a reorder can still form a rename cycle, so renames
-- must still be prepared to go through a temporary name.
--
-- extension defaults to "" because a sibling may become a folder rather than a
-- file; the caller appends ".epub" to the ones that are files.
--
-- max_bytes (optional, capped at MAX_NAME_BYTES) bounds each name, prefix
-- included and extension excluded. pagetree.lua lowers it for deep folders.
function NotionStorage:resolveOrderedFilenames(siblings, extension, max_bytes)
    extension = extension or ""
    max_bytes = math.min(max_bytes or MAX_NAME_BYTES, MAX_NAME_BYTES)

    local kept = keyed_entries(siblings)
    local width = math.max(2, #tostring(#kept))
    -- The whole name, prefix included, stays within the byte budget.
    local stems = resolve_stems(self, kept, max_bytes - (width + 1), true)

    local names = {}
    for position, entry in ipairs(kept) do
        names[entry.id] = string.format("%0" .. width .. "d_%s%s",
            position, stems[entry.id], extension)
    end
    return names, width
end


-- Full path a page's EPUB should be written to, creating its directory (and any
-- missing parents) if needed. `dir` is relative to save_dir; a database passes
-- sanitizeDatabaseName(name), a page tree node its folder path.
--
-- Writing is the EPUB builder's job, not this module's. It used to `dofile`
-- epub.lua on every single save -- which also re-loaded the 1212-line Markdown
-- parser each time, around 120 compiles for a 60-page sync -- and kept a second,
-- divergent module instance alive alongside the caller's.
-- `filename` is the already-resolved name from resolveFilenames or
-- resolveOrderedFilenames. It is passed in rather than derived here so that
-- collision handling has every sibling in view; deriving it per call could not
-- see the clash.
function NotionStorage:getOutputPath(filename, dir)
    local out_dir = self:getDirectory(dir)
    self:ensureDirectory(out_dir)
    return ffiUtil.joinPath(out_dir, filename)
end

-- Whether a resolved filename already exists in a directory relative to save_dir.
function NotionStorage:outputExists(filename, dir)
    local file = io.open(ffiUtil.joinPath(self:getDirectory(dir), filename), "r")
    if file then
        file:close()
        return true
    end
    return false
end

return NotionStorage

--
-- Moves books whose page now lives at a different path, keeping KOReader's
-- reading position, highlights, history and collections (PLAN.md Phase 5).
--
-- Number prefixes (D2) mean a reorder in Notion renames files, and a page
-- tree turns renames, moves, a leaf gaining its first subpage and a renamed
-- ancestor into the same event: one page id, a new path. A moved page keeps
-- its last_edited_time (notion-api-facts.md), so it is found by comparing its
-- sync record's path with where the sync now puts it, never by timestamp.
--
-- Every book moves on its own, as a file, never as a whole folder: a folder's
-- contents can change in the same sync (a child added, another reordered), so
-- "the folder moved" is rarely the whole truth. Folders a move empties are
-- removed afterwards, and a folder shortcut to one follows it.
--
-- Takes `storage` as a parameter, like the other modules, so it runs off-device
-- against the fake filesystem in spec/helper.lua.
--
local DocSettings = require "docsettings"
local ReadCollection = require "readcollection"
local ReadHistory = require "readhistory"
local ffiUtil = require "ffi/util"
local lfs = require "libs/libkoreader-lfs"
local logger = require "logger"

local Relocate = {}

local function exists(path)
  return lfs.attributes(path, "mode") ~= nil
end

local function dirname(path)
  return path:match "^(.*)/[^/]*$" or ""
end

-- The user partition is FAT32, where "A.epub" and "a.epub" are one file. Paths
-- are compared folded so a case-only rename is seen as the file it is.
local function fold(path)
  return path:lower()
end

-- Moves one book and carries its metadata across, in the order KOReader's file
-- manager uses (filemanager.lua, renameFile / pasteFileFromClipboard at
-- v2026.07.1): the file, then DocSettings.updateLocation for the .sdr sidecar,
-- then the history and collection entries, which need the file already in place
-- (ReadCollection resolves the new path with realpath).
--
-- History and collections are keyed by realpath, so the old one is taken before
-- the file goes. Each metadata step is guarded on its own: the book has already
-- moved by then, and a KOReader-internal error must not stop the record from
-- following it.
local function move_one(storage, from, to)
  local ok_dir = storage:ensureDirectory(dirname(to))
  if not ok_dir then return false, "could not create " .. dirname(to) end
  local real_from = ffiUtil.realpath(from) or from
  local ok, err = os.rename(from, to)
  if not ok then return false, tostring(err) end
  local real_to = ffiUtil.realpath(to) or to

  local steps = {
    { "sidecar", function() DocSettings.updateLocation(from, to) end },
    { "history", function() ReadHistory:updateItem(real_from, real_to) end },
    { "collections", function() ReadCollection:updateItem(real_from, real_to) end },
  }
  for _, step in ipairs(steps) do
    local ok_step, step_err = pcall(step[2])
    if not ok_step then
      logger.warn("NotionRelocate: could not carry", step[1], "from", from, "to", to, "--", tostring(step_err))
    end
  end
  return true
end

-- Removes folders a move emptied, deepest first, never save_dir itself or
-- anything outside it. lfs.rmdir refuses a folder that is not empty, which is
-- what keeps a user's own files (and a book that failed to move) safe.
local function remove_empty(storage, dirs)
  local root = storage.sync_dir
  local candidates, seen = {}, {}
  for dir in pairs(dirs) do
    local current = dir
    while #current > #root + 1 and current:sub(1, #root + 1) == root .. "/" and not seen[current] do
      seen[current] = true
      candidates[#candidates + 1] = current
      current = dirname(current)
    end
  end
  table.sort(candidates, function(a, b) return #a > #b end)

  local removed = {}
  for _, dir in ipairs(candidates) do
    if lfs.rmdir(dir) then removed[#removed + 1] = dir end
  end
  return removed
end

-- A folder shortcut to a removed folder follows it when every book left that
-- folder for the same new one.
--
-- Done here rather than through FileManagerShortcuts:updateItemsByPath, which
-- uses the old path as a Lua *pattern* (unanchored gsub): a "-" or "." in a
-- Notion title would make it match the wrong folders or none. Its table is the
-- same one G_reader_settings holds ("folder_shortcuts"), so an open file
-- manager sees the change. Like the file manager, this does not flush settings.
local function follow_shortcuts(removed, moved_to)
  local shortcuts = G_reader_settings:readSetting "folder_shortcuts"
  if type(shortcuts) ~= "table" then return end
  local changed = false
  for _, dir in ipairs(removed) do
    local targets, target, count = moved_to[dir] or {}, nil, 0
    for t in pairs(targets) do
      target, count = t, count + 1
    end
    if count == 1 and shortcuts[dir] ~= nil and shortcuts[target] == nil then
      shortcuts[target] = shortcuts[dir]
      shortcuts[dir] = nil
      changed = true
    end
  end
  if changed then G_reader_settings:saveSetting("folder_shortcuts", shortcuts) end
end

-- apply(storage, wanted, opts) -> result
--
-- wanted = { { id, title, to }, ... }  where each page belongs this sync; `to`
--   is relative to save_dir, as stored in sync records
-- opts.open_file = absolute path of the book open in the reader, if any
-- opts.moved_to  = the run's { [old folder] = { [new folder] = true } }, shared
--   by every batch: a parent folder can be emptied only by a later batch (its
--   database's rows move after its pages), which must still know where the
--   folder went for its shortcut to follow
--
-- Only a record with a real relative path is moved. Records written before
-- Phase 1 hold a bare filename (no "/"), which says nothing about where the
-- book was, and migrated ones hold no path at all: neither is a move. A record
-- whose book is no longer on the device is left for shouldSync to rebuild.
--
-- result = {
--   moved   = number of books now at their new path,
--   blocked = { { id, title, reason }, ... } with reason
--     "open"     the book is open in the reader, which would write its
--                position back to the old path on closing; it moves next sync
--     "occupied" another file holds the destination and is not moving
--     "failed"   the filesystem refused
-- }
-- A blocked page must not be built this sync: its book is still at the old
-- path, and building at the new one would split it in two.
function Relocate.apply(storage, wanted, opts)
  opts = opts or {}
  local result = { moved = 0, blocked = {} }

  local moves, sources, listed = {}, {}, {}
  for _, want in ipairs(wanted or {}) do
    local record = want.id ~= nil and not listed[want.id] and storage.pages[want.id]
    local from = record and record.path
    -- An id listed twice (an unsorted query can return a page on two cursor
    -- pages) is one book: a second move would find the first one's result in
    -- its way and block the page.
    if want.id ~= nil then listed[want.id] = true end
    if type(from) == "string" and from:find("/", 1, true) and from ~= want.to
      and exists(storage:absolutePath(from)) then
      local move = {
        id = want.id,
        title = want.title,
        from = from,
        to = want.to,
        from_abs = storage:absolutePath(from),
        to_abs = storage:absolutePath(want.to),
      }
      moves[#moves + 1] = move
      sources[fold(move.from_abs)] = move
    end
  end
  if #moves == 0 then return result end

  local blocked = {}
  -- Both sides resolved: the reader may have opened the book through a
  -- different spelling of the same path than save_dir uses.
  local open, open_real
  if opts.open_file then
    open = fold(opts.open_file)
    open_real = fold(ffiUtil.realpath(opts.open_file) or opts.open_file)
  end
  for _, move in ipairs(moves) do
    local real = fold(ffiUtil.realpath(move.from_abs) or move.from_abs)
    if open and (fold(move.from_abs) == open or real == open or real == open_real) then
      blocked[move] = "open"
    elseif exists(move.to_abs) and not sources[fold(move.to_abs)] then
      blocked[move] = "occupied"
    end
  end
  -- A book that stays put keeps its path taken, so whatever was to move onto
  -- it stays put too, and so on down the chain.
  local changed = true
  while changed do
    changed = false
    for _, move in ipairs(moves) do
      local holder = sources[fold(move.to_abs)]
      if not blocked[move] and holder and holder ~= move and blocked[holder] then
        blocked[move] = "occupied"
        changed = true
      end
    end
  end

  -- Renames can form cycles (two siblings swapping places), and a case-only
  -- rename is its own cycle on FAT32. So a book whose destination is still
  -- some book's current path goes through a temporary name first. Hidden, so
  -- a sync that dies here does not show a stray book; its record follows it
  -- at every step, so the next sync finishes the move.
  for _, move in ipairs(moves) do
    if not blocked[move] and sources[fold(move.to_abs)] then
      local key = tostring(move.id):gsub("[^%w]", "")
      local temp = dirname(move.from) .. "/.notionsync-move-" .. key .. ".epub"
      if temp == move.from then
        -- Left aside by a sync that died mid-move: already where this step
        -- would put it. Moving it onto itself would have DocSettings purge
        -- the sidecar it just wrote.
        move.via = temp
      elseif exists(storage:absolutePath(temp)) then
        -- Somebody's file, or another sync's leftover: never overwritten.
        blocked[move] = "occupied"
      else
        local ok, err = move_one(storage, move.from_abs, storage:absolutePath(temp))
        if ok then
          storage:updatePath(move.id, temp)
          move.via = temp
        else
          blocked[move] = "failed"
          logger.warn("NotionRelocate: could not move", move.from, "aside --", err)
        end
      end
    end
  end

  -- Straight moves first: each one vacates a path that a book set aside above
  -- may be waiting for (A -> B while B -> C). Their own destinations are no
  -- book's current path, so they never wait on anything.
  local ordered = {}
  for _, move in ipairs(moves) do
    if not move.via then ordered[#ordered + 1] = move end
  end
  for _, move in ipairs(moves) do
    if move.via then ordered[#ordered + 1] = move end
  end

  local moved_to = opts.moved_to or {} -- old folder -> { [new folder] = true }
  local emptied = {}                    -- this batch's old folders
  for _, move in ipairs(ordered) do
    if not blocked[move] then
      local from_abs = move.via and storage:absolutePath(move.via) or move.from_abs
      -- Checked again: a step above that failed may have left it taken. A
      -- move never overwrites anything.
      if exists(move.to_abs) then
        blocked[move] = "occupied"
      else
        local ok, err = move_one(storage, from_abs, move.to_abs)
        if ok then
          storage:updatePath(move.id, move.to)
          result.moved = result.moved + 1
          local old_dir = dirname(move.from_abs)
          moved_to[old_dir] = moved_to[old_dir] or {}
          moved_to[old_dir][dirname(move.to_abs)] = true
          emptied[old_dir] = true
          logger.info("NotionRelocate: moved", move.from, "->", move.to)
        else
          blocked[move] = "failed"
          logger.warn("NotionRelocate: could not move", move.from, "->", move.to, "--", err)
        end
      end
    end
  end

  for _, move in ipairs(moves) do
    if blocked[move] then
      result.blocked[#result.blocked + 1] = { id = move.id, title = move.title, reason = blocked[move] }
      if blocked[move] ~= "failed" then
        logger.warn("NotionRelocate: not moving", move.from, "->", move.to, "--", blocked[move])
      end
    end
  end

  follow_shortcuts(remove_empty(storage, emptied), moved_to)
  return result
end

return Relocate

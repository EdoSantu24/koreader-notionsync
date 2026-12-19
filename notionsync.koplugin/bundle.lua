--
-- Bundle mode (PLAN.md Phase 7, D14-D21): one EPUB for a page and the pages
-- under it, one chapter per page, in place of the page's own 00_ book.
--
-- This module only plans and describes a bundle. It never fetches anything
-- and never writes a book: main.lua drives the fetches and epub.lua the
-- archive. The one exception is remapSidecar, which rewrites KOReader's saved
-- positions after a rebuild (D20).
--
-- Like pagetree.lua, it works on the walk's small node records
-- ({ kind, id, title, last_edited, dir, filename, parent }), so everything here
-- runs off-device with no fakes beyond DocSettings.
--
local DocSettings = require "docsettings"
local logger = require "logger"

local Bundle = {}

-- D21: requests one book may spend on top of each chapter's own budget.
-- Foundation needs ~75 and the KB's pages ~85 (PLAN.md Phase 7).
Bundle.REQUEST_BUDGET = 400

-- Ids compared without dashes and case, as NotionAPI.idKey: a hand-edited
-- `bundled` set may hold an id in either form.
local function id_key(id)
  return (tostring(id or ""):gsub("-", ""):lower())
end

-- plan(nodes, bundled) -> bundles, member_of
--
-- nodes   the walk's nodes this tree syncs (after D8 claims), in pre-order: a
--         page, then its subtree, then its next sibling. A parent always comes
--         before its children.
-- bundled the selection's `bundled` set (D14); only `true` counts.
--
-- bundles is an ordered list of
--   { head = node, chapters = { chapter, ... }, databases = { node, ... } }
-- where a chapter is { id, title, last_edited, parent, level, file, node }:
-- every page under the head, the head first, in pre-order. level is 1 for the
-- head. databases are the database nodes inside the subtree; they stay folders
-- (D16), so they are not chapters.
--
-- member_of maps every chapter's node id (the head's included) to its bundle.
--
-- The outermost bundled page wins: a bundled page inside another bundle is an
-- ordinary chapter of it. A bundled page with no pages under it is no bundle
-- at all and syncs as the one page it is.
function Bundle.plan(nodes, bundled)
  local bundles, member_of = {}, {}
  local wanted = {}
  for id, on in pairs(type(bundled) == "table" and bundled or {}) do
    if on == true then wanted[id_key(id)] = true end
  end
  if next(wanted) == nil then return bundles, member_of end

  local owner, level = {}, {} -- node id -> bundle, node id -> chapter level
  for _, node in ipairs(nodes) do
    local inside = node.parent ~= nil and owner[node.parent] or nil
    if inside then
      owner[node.id] = inside
      if node.kind == "page" then
        level[node.id] = level[node.parent] + 1
        inside.chapters[#inside.chapters + 1] = {
          id = node.id,
          title = node.title,
          last_edited = node.last_edited,
          parent = node.parent,
          level = level[node.id],
          node = node,
        }
      else
        inside.databases[#inside.databases + 1] = node
      end
    elseif node.kind == "page" and wanted[id_key(node.id)] then
      local bundle = {
        head = node,
        chapters = {
          { id = node.id, title = node.title, last_edited = node.last_edited, level = 1, node = node },
        },
        databases = {},
      }
      owner[node.id] = bundle
      level[node.id] = 1
      bundles[#bundles + 1] = bundle
    end
  end

  local kept = {}
  for _, bundle in ipairs(bundles) do
    if #bundle.chapters > 1 then
      kept[#kept + 1] = bundle
      for index, chapter in ipairs(bundle.chapters) do
        chapter.file = string.format("c%03d.xhtml", index)
        member_of[chapter.id] = bundle
      end
    end
  end
  return kept, member_of
end

-- The chapter ids in spine order, as stored in the bundle's sync record so the
-- next rebuild can map old positions to new ones (D20).
function Bundle.chapterIds(bundle)
  local ids = {}
  for i, chapter in ipairs(bundle.chapters) do ids[i] = chapter.id end
  return ids
end

-- links(bundle) -> { [normalised id] = { href, title } }
--
-- D18: what a chapter may link to inside the book. Every other target keeps
-- the behaviour a per-page book has.
function Bundle.links(bundle)
  local links = {}
  for _, chapter in ipairs(bundle.chapters) do
    links[id_key(chapter.id)] = { href = chapter.file, title = chapter.title }
  end
  return links
end

-- databaseReferences(bundle, references) -> { [chapter id] = { [db id] = name } }
--
-- D16: a chapter refers to a database inside the subtree by its folder,
-- relative to the book's own folder (the head's), because the book is not
-- in the chapter's folder. `references` is PageTree.references of the nodes
-- the tree syncs, which is where the parent/child pairs come from.
function Bundle.databaseReferences(bundle, references)
  local is_db = {}
  for _, db in ipairs(bundle.databases) do is_db[db.id] = db end
  local base = bundle.head.dir .. "/"
  local out = {}
  for _, chapter in ipairs(bundle.chapters) do
    for child_id in pairs((references or {})[chapter.id] or {}) do
      local db = is_db[child_id]
      if db then
        local rel = db.dir:sub(1, #base) == base and db.dir:sub(#base + 1) or db.dir:match("[^/]+$")
        out[chapter.id] = out[chapter.id] or {}
        out[chapter.id][child_id] = rel .. "/"
      end
    end
  end
  return out
end

-- signature(bundle, db_references) -> string
--
-- Everything the book depends on that the walk already knows: each chapter in
-- spine order (position, id, parent, level, timestamp, title) and the database
-- folders it names. An edit, an added, removed, renamed or reordered page, or a
-- changed exclusion changes it and rebuilds the whole book (the D1 cost); an
-- unchanged bundle costs nothing beyond the walk.
--
-- Stored in the record's `refs`, where shouldSync already compares D11's
-- references signature. The "bundle" first line keeps the two kinds apart, so
-- switching a page in or out of bundle mode always rebuilds its book.
function Bundle.signature(bundle, db_references)
  local lines = { "bundle" }
  for index, chapter in ipairs(bundle.chapters) do
    lines[#lines + 1] = table.concat({
      index, tostring(chapter.id), tostring(chapter.parent or ""), chapter.level,
      tostring(chapter.last_edited or ""), tostring(chapter.title or ""),
    }, "|")
  end
  local refs = {}
  for chapter_id, names in pairs(db_references or {}) do
    for db_id, name in pairs(names) do
      refs[#refs + 1] = "db " .. tostring(chapter_id) .. ">" .. tostring(db_id) .. "=" .. tostring(name)
    end
  end
  table.sort(refs)
  for _, line in ipairs(refs) do lines[#lines + 1] = line end
  return table.concat(lines, "\n")
end

-- D19: a book built with a placeholder for a page that could not be fetched
-- is recorded under a signature no walk produces, so the next sync rebuilds it.
function Bundle.markFailed(signature, failed_ids)
  if #failed_ids == 0 then return signature end
  return signature .. "\n!failed " .. table.concat(failed_ids, " ")
end

--------------------------------------------------------------------------------
-- D20: KOReader's saved positions follow their chapter
--------------------------------------------------------------------------------
--
-- KOReader saves positions as crengine xpointers, /body/DocFragment[N]/...,
-- where N is the chapter's 1-based place in the spine, and nothing notices a
-- rebuilt file (notion-api-facts.md, KOReader section). A chapter added before
-- the reader's place would silently put them in another chapter, so after a
-- rebuild every saved xpointer is moved to its chapter's new index.
--
-- A book with one spine item writes no [N], and a step without an index
-- resolves to the first match: such an xpointer is chapter 1.

-- old_ids/new_ids -> { [old index] = new index }, identical
local function index_map(old_ids, new_ids)
  local new_index = {}
  for i, id in ipairs(new_ids) do new_index[id_key(id)] = i end
  local map, identical = {}, true
  for i, id in ipairs(old_ids) do
    local j = new_index[id_key(id)]
    map[i] = j
    if j ~= i then identical = false end
  end
  return map, identical
end

-- remapped xpointer, or nil when its chapter is gone; the input unchanged when
-- it is not a chapter xpointer at all (a paging document's page number, say).
local function remap(xp, map)
  if type(xp) ~= "string" then return xp end
  local n, rest = xp:match("^/body/DocFragment%[(%d+)%](.*)$")
  if not n then
    rest = xp:match("^/body/DocFragment(/.*)$")
    if not rest then return xp end
    n = "1"
  end
  local new = map[tonumber(n)]
  if not new then return nil end
  if new == tonumber(n) then return xp end
  return "/body/DocFragment[" .. new .. "]" .. rest
end

-- Rewrites one settings object in place. Returns changed, unmapped, where
-- unmapped counts saved positions whose chapter is no longer in the book:
-- left exactly as they were (nothing a reader made is ever dropped) and
-- reported.
function Bundle.remapSettings(settings, old_ids, new_ids)
  local map, identical = index_map(old_ids, new_ids)
  if identical then return false, 0 end
  local changed, unmapped = false, 0

  local function moved(xp)
    local out = remap(xp, map)
    if out == nil then return xp, true end
    return out, false
  end

  local last = settings:readSetting "last_xpointer"
  if type(last) == "string" then
    local out, lost = moved(last)
    if lost then
      unmapped = unmapped + 1
    elseif out ~= last then
      settings:saveSetting("last_xpointer", out)
      changed = true
    end
  end

  local annotations = settings:readSetting "annotations"
  if type(annotations) == "table" then
    local touched = false
    for _, item in ipairs(annotations) do
      if type(item) == "table" then
        -- All or nothing: a highlight with one end in a removed chapter is
        -- left whole, never half moved.
        local next_values, lost_here, differs = {}, false, false
        for _, field in ipairs { "page", "pos0", "pos1" } do
          local out, lost = moved(item[field])
          if lost then
            lost_here = true
          elseif out ~= item[field] then
            next_values[field], differs = out, true
          end
        end
        if lost_here then
          unmapped = unmapped + 1
        elseif differs then
          for field, value in pairs(next_values) do item[field] = value end
          touched = true
        end
      end
    end
    if touched then
      settings:saveSetting("annotations", annotations)
      -- KOReader then recomputes each annotation's page number and order
      -- (readerannotation.lua at v2026.07.1), which the move made stale.
      settings:saveSetting("annotations_externally_modified", true)
      changed = true
    end
  end

  for _, key in ipairs { "handmade_toc", "handmade_flow_points" } do
    local list = settings:readSetting(key)
    if type(list) == "table" then
      local touched = false
      for _, item in ipairs(list) do
        if type(item) == "table" then
          local out, lost = moved(item.xpointer)
          if lost then
            unmapped = unmapped + 1
          elseif out ~= item.xpointer then
            item.xpointer = out
            touched = true
          end
        end
      end
      if touched then
        settings:saveSetting(key, list)
        changed = true
      end
    end
  end

  return changed, unmapped
end

-- remapSidecar(doc_path, old_ids, new_ids) -> changed, unmapped
--
-- The book's sidecar through DocSettings, as KOReader itself opens it, so
-- every sidecar location mode is honoured. Flushed only when something moved:
-- opening a book with no sidecar must not create one. The caller makes sure
-- the book is not open in the reader, which would write its in-memory copy
-- back over this on closing.
function Bundle.remapSidecar(doc_path, old_ids, new_ids)
  local _, identical = index_map(old_ids, new_ids)
  if identical then return false, 0 end
  local settings = DocSettings:open(doc_path)
  local changed, unmapped = Bundle.remapSettings(settings, old_ids, new_ids)
  if changed then
    settings:flush()
    logger.info("NotionBundle: moved saved positions to their chapters in", doc_path)
  end
  if unmapped > 0 then
    logger.warn("NotionBundle:", unmapped, "saved position(s) were in a removed chapter of", doc_path)
  end
  return changed, unmapped
end

return Bundle

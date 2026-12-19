--
-- Discovers a page tree: which pages and databases sit under a root page, in
-- Notion's order, and where each one lands on the device (PLAN.md section 4).
--
-- This is the first of two passes. It lists each page's top-level children and
-- keeps only `child_page` and `child_database` blocks, as small records; no
-- block JSON survives the walk, because holding every page's blocks for a
-- 200-page tree would be tens of MB of Lua tables on a Kindle. Syncing the
-- pages it finds is the caller's job.
--
-- Only the root costs a GET /v1/pages/{id}. Every other page's title and
-- last_edited_time come free on its `child_page` block (docs/notion-api-facts.md).
--
-- Layout (D1-D3, D5):
--   <Root>/00_<Root>.epub      the root is always a folder holding its content
--   <Root>/01_Leaf.epub        a page with no subpages is a file
--   <Root>/02_Parent/          a page with subpages is a folder...
--   <Root>/02_Parent/00_Parent.epub    ...holding its own content as 00_
--   <Root>/03_Database/        a database is a folder; its rows are not walked
--
-- Takes `api` and `storage` as parameters, like blocktree.lua, so the whole
-- walk runs against fakes in tests with no network.
--
local logger = require "logger"

local PageTree = {}

-- Root is depth 0. Pages at max_depth are still listed, so their shape (file or
-- folder) is right, but their children are not kept.
PageTree.DEFAULT_MAX_DEPTH = 4
-- Every node kept counts, the root included.
PageTree.DEFAULT_MAX_NODES = 500
-- Every request counts, the root's GET included. The real knowledge base
-- needs 14 (notion-api-facts.md), so this bounds a runaway tree, not a normal one.
PageTree.DEFAULT_REQUEST_BUDGET = 200

-- Longest path a walk may produce, in bytes, relative to save_dir.
--
-- FAT32 itself only limits each name, and the device's Linux allows 4096 bytes
-- per path. The binding limit is Windows: files on the device are copied off
-- over USB, and Explorer refuses paths over MAX_PATH (260 UTF-16 units,
-- including "E:\" and the save_dir). 200 leaves 56 for those. UTF-8 bytes never
-- undercount UTF-16 units, so a byte budget is the conservative one.
PageTree.MAX_PATH_BYTES = 200

local EXT = ".epub"

-- A shortened stem below this is no longer a readable name, so a folder that
-- would force one keeps its own content but drops its children (path_capped).
-- Also keeps an id suffix (9 bytes) from swallowing a colliding stem whole.
local MIN_STEM_BYTES = 16

local KINDS = {
  child_page = "page",
  child_database = "database",
}

-- Bytes a database folder must leave for its rows, which keep their database
-- names exactly (D7): "/" plus a name of up to MAX_NAME_BYTES plus ".epub".
local function db_row_reserve(storage)
  return 1 + storage.MAX_NAME_BYTES + #EXT
end

-- Largest name every child of folder `dir` may have, prefix included and
-- extension excluded.
--
-- Halved because any child may turn out to be a folder, and a folder's 00_ file
-- repeats its stem one level down: <dir>/<name>/00_<stem>.epub must fit too.
-- Depends only on the parent's own path, so a sibling group is named with one
-- budget and stays collision-free.
local function child_budget(storage, dir, max_path)
  local room = math.floor((max_path - #dir - 1 - 1 - #EXT) / 2)
  return math.min(storage.MAX_NAME_BYTES, room)
end

-- The parent's own content inside its folder, at the SAME width as its
-- children (D3): with 100 children "00_X" would sort after "001_A", because
-- "_" is a higher byte than any digit.
local function content_filename(storage, stem, width, dir, max_path)
  local budget = math.min(storage.MAX_NAME_BYTES, max_path - #dir - 1 - #EXT) - (width + 1)
  -- sanitizeName escapes a reserved name ("CON" -> "_CON"); behind a prefix it
  -- is no longer reserved, as in resolveOrderedFilenames.
  local safe = storage:sanitizeName(stem, "untitled", budget):gsub("^_+", "")
  if safe == "" then safe = "untitled" end
  return string.format("%0" .. width .. "d_%s%s", 0, safe, EXT)
end

local function title_of(block)
  local body = block[block.type]
  if type(body) == "table" and type(body.title) == "string" and body.title ~= "" then
    return body.title
  end
  -- As api:getPageTitle / getDatabaseTitle do for the root and database rows.
  return "Untitled"
end

-- As NotionAPI.idKey: ids compared without dashes and case. A hand-edited
-- `excluded` set may hold an id in either form.
local function id_key(id)
  return (tostring(id or ""):gsub("-", ""):lower())
end

-- Requests one listing may make on its own (the picker's): 100 children per
-- request. Bounds a server that kept returning has_more with a fresh cursor.
PageTree.LIST_REQUEST_CAP = 20

-- listChildren(api, block_id, request) -> kids or nil, reason, failed
--
-- Every child_page / child_database under block_id, in Notion's order, across
-- all cursor pages, as { kind, id, title, last_edited, has_children }. All or
-- nothing: a partial list would number siblings with the wrong width.
--
-- `request(fn)` runs one API call and returns its result, or nil plus a reason
-- and whether it was an API failure (rather than a stop). The walk passes its
-- own, which counts the budget and checks for abort; without one, a listing
-- stops after LIST_REQUEST_CAP requests.
--
-- The cursor check is `type(cursor) == "string"`, not a truthiness test:
-- KOReader's rapidjson decodes JSON null to a lightuserdata sentinel, so
-- `if res.next_cursor then` is TRUE on the last page (see blocktree.lua).
function PageTree.listChildren(api, block_id, request)
  if not request then
    local made = 0
    request = function(fn)
      -- Every block on the page is paginated, not only subpages, so a very
      -- long page hits this with few subpages: logged, as collectAll's cap is.
      if made >= PageTree.LIST_REQUEST_CAP then
        logger.warn("NotionPageTree: listing stopped at", PageTree.LIST_REQUEST_CAP,
          "requests for", tostring(block_id))
        return nil, "too many blocks to list"
      end
      made = made + 1
      local ok, res = fn()
      if not ok then return nil, tostring(res), true end
      return res
    end
  end

  local kids, cursor = {}, nil
  while true do
    local res, reason, failed = request(function()
      return api:getBlockChildren(block_id, cursor)
    end)
    if not res then return nil, reason, failed end

    for _, block in ipairs(type(res.results) == "table" and res.results or {}) do
      local kind = type(block) == "table" and KINDS[block.type]
      if kind and block.id ~= nil then
        kids[#kids + 1] = {
          kind = kind,
          id = block.id,
          title = title_of(block),
          last_edited = block.last_edited_time,
          has_children = block.has_children,
        }
      end
    end

    cursor = res.next_cursor
    if type(cursor) ~= "string" or cursor == "" then cursor = nil end
    if res.has_more ~= true or not cursor then break end
  end
  return kids
end

-- walk(api, storage, root_id, opts) -> nodes, meta
--
-- opts = {
--   max_depth       = 4,
--   max_nodes       = 500,
--   request_budget  = 200,
--   max_path_bytes  = PageTree.MAX_PATH_BYTES,
--   excluded        = { [id] = true },  D4: not walked, costs no requests
--   progress        = function(requests, nodes) end,
--   should_abort    = function() return bool end,
-- }
--
-- nodes is a flat array in reading order (pre-order: a page, then its subtree,
-- then its next sibling), each
--   { kind = "page" | "database", id, title, last_edited, dir, filename, parent }
-- where dir is relative to save_dir and parent is the parent's id (nil for the
-- root). A page's EPUB is dir/filename. A database has no filename: dir is the
-- folder its rows go in.
--
-- A page is kept only once its shape is known: either its children were listed
-- in full, or its block said has_children = false. A page whose listing failed,
-- ran out of budget or was aborted is left out with its whole subtree, rather
-- than guessed to be a file -- a wrong guess would move its book next run. Such
-- a page could not be built anyway: its listing is the first request
-- blocktree.fetchPage makes.
--
-- meta.complete is false whenever anything was left out except by exclusion.
-- Phase 5's orphan check must not run on an incomplete walk, or every cap hit
-- would look like pages deleted in Notion.
--
-- On a root failure nodes is nil and meta.fatal says why.
function PageTree.walk(api, storage, root_id, opts)
  opts = opts or {}
  local max_depth = opts.max_depth or PageTree.DEFAULT_MAX_DEPTH
  local max_nodes = opts.max_nodes or PageTree.DEFAULT_MAX_NODES
  local budget = opts.request_budget or PageTree.DEFAULT_REQUEST_BUDGET
  local max_path = opts.max_path_bytes or PageTree.MAX_PATH_BYTES
  -- Keyed normalised, so an id hand-edited into the settings file undashed or
  -- in upper case still matches the dashed id on the child_page block. Only
  -- `true` excludes, as in the picker: a hand-edited "false" or 1 must not
  -- leave out a page the picker shows as ticked.
  local excluded = {}
  for id, on in pairs(type(opts.excluded) == "table" and opts.excluded or {}) do
    if on == true then excluded[id_key(id)] = true end
  end

  local meta = {
    requests = 0,
    nodes = 0,
    truncated = false,     -- request budget ran out
    node_capped = false,   -- max_nodes reached; later nodes dropped
    depth_capped = false,  -- subpages below max_depth dropped
    path_capped = false,   -- subtree too deep for MAX_PATH_BYTES dropped
    aborted = false,
    errors = {},           -- { id, title, reason } per failed listing
    excluded = {},         -- { id, title, path }; path has no extension
    duplicates = {},       -- ids seen twice; impossible by construction
    complete = false,
    fatal = nil,
  }

  -- One request, after the abort and budget checks. Returns res, or nil plus a
  -- reason and whether it was an API failure (rather than a stop).
  local function request(fn)
    if opts.should_abort and opts.should_abort() then
      meta.aborted = true
      return nil, "aborted"
    end
    if meta.requests >= budget then
      meta.truncated = true
      return nil, "request budget exhausted"
    end
    meta.requests = meta.requests + 1
    local ok, res = fn()
    if not ok then return nil, tostring(res), true end
    return res
  end

  local function list_children(block_id)
    return PageTree.listChildren(api, block_id, request)
  end

  -- Root: its own title and timestamp need the one GET /v1/pages request.
  local page, reason = request(function() return api:getPage(root_id) end)
  if not page then
    meta.fatal = reason
    return nil, meta
  end
  -- Notion's own form of the id, not the caller's: a hand-edited or pasted id
  -- may be undashed or upper-case, and sync records are keyed by it, so the
  -- root must be recorded the same way however it was selected.
  if type(page.id) == "string" and page.id ~= "" then root_id = page.id end
  local root = {
    kind = "page",
    id = root_id,
    title = api:getPageTitle(page),
    last_edited = page.last_edited_time,
    depth = 0,
    children = {},
  }
  -- Unprefixed: the root sits beside directly selected databases in save_dir.
  root.name = storage:sanitizeName(root.title, "untitled")

  local visited = { [root_id] = true }
  local kept = 1

  -- Lays out a listed page: file or folder, its 00_ file, and its children.
  -- Returns the pages among those children that still need listing.
  local function place(node, kids, parent_dir)
    local is_folder = node.depth == 0 or #kids > 0
    if not is_folder then
      node.dir, node.filename = parent_dir, node.name .. EXT
      node.known = true
      return {}
    end

    local dir = node.depth == 0 and node.name or (parent_dir .. "/" .. node.name)
    local name_budget = child_budget(storage, dir, max_path)
    -- Named over every child, excluded ones included, so excluding a page
    -- never renumbers (and so renames) its siblings; it leaves a gap.
    local names, width = storage:resolveOrderedFilenames(kids, "", name_budget)
    local stem = node.depth == 0 and node.name or (node.name:match("^%d+_(.*)$") or node.name)
    node.dir = dir
    node.filename = content_filename(storage, stem, width, dir, max_path)
    node.known = true

    local fits = name_budget >= width + 1 + MIN_STEM_BYTES
    -- A database also keeps room for full-length row names (D7).
    local db_budget = math.min(name_budget, max_path - #dir - 1 - db_row_reserve(storage))
    local db_fits = db_budget >= width + 1 + MIN_STEM_BYTES
    local short_names -- the group named at db_budget, only if a database needs it
    local pending = {}
    for _, kid in ipairs(kids) do
      local name = names[kid.id]
      -- Shortened before anything records the name, so an excluded database
      -- reports the same path it would sync to. The whole group is renamed at
      -- the shorter budget rather than this one name cut down, which would drop
      -- a collision id suffix: two same-titled databases that swapped places
      -- would then each take the other's old folder name.
      if kid.kind == "database" and db_fits and #name > db_budget then
        short_names = short_names or storage:resolveOrderedFilenames(kids, "", db_budget)
        name = short_names[kid.id]
      end
      if excluded[id_key(kid.id)] then
        meta.excluded[#meta.excluded + 1] = { id = kid.id, title = kid.title, path = dir .. "/" .. name }
      elseif visited[kid.id] then
        meta.duplicates[#meta.duplicates + 1] = kid.id
        logger.warn("NotionPageTree: page reached twice, keeping the first:", tostring(kid.id))
      elseif node.depth + 1 > max_depth then
        meta.depth_capped = true
      elseif not fits then
        meta.path_capped = true
      elseif kept >= max_nodes then
        meta.node_capped = true
      else
        local rec = {
          kind = kid.kind,
          id = kid.id,
          title = kid.title,
          last_edited = kid.last_edited,
          name = name,
          depth = node.depth + 1,
          children = {},
        }
        if kid.kind == "database" and not db_fits then
          meta.path_capped = true
        else
          visited[kid.id] = true
          kept = kept + 1
          node.children[#node.children + 1] = rec
          if kid.kind == "database" then
            rec.dir = dir .. "/" .. name
            rec.known = true
          elseif kid.has_children == false then
            -- Known empty: a file, and no request needed to find that out.
            rec.dir, rec.filename = dir, name .. EXT
            rec.known = true
          else
            pending[#pending + 1] = rec
          end
        end
      end
    end
    return pending
  end

  local root_kids, root_err = list_children(root_id)
  if not root_kids then
    meta.fatal = root_err
    return nil, meta
  end

  -- Breadth-first, like blocktree: when the budget runs out it loses the
  -- deepest pages rather than everything after some point in the tree.
  local queue = {}
  for _, rec in ipairs(place(root, root_kids)) do
    queue[#queue + 1] = { node = rec, parent_dir = root.dir }
  end
  if opts.progress then opts.progress(meta.requests, kept) end

  local index = 1
  while index <= #queue and not meta.aborted and not meta.truncated do
    local item = queue[index]
    index = index + 1

    local kids, err, failed = list_children(item.node.id)
    if kids then
      for _, rec in ipairs(place(item.node, kids, item.parent_dir)) do
        queue[#queue + 1] = { node = rec, parent_dir = item.node.dir }
      end
    elseif failed then
      -- One failed listing costs that page and its subtree, not the tree.
      meta.errors[#meta.errors + 1] = { id = item.node.id, title = item.node.title, reason = err }
      logger.warn("NotionPageTree: children unavailable for", tostring(item.node.id), "--", tostring(err))
    end

    if opts.progress then opts.progress(meta.requests, kept) end
  end

  local nodes = {}
  local function emit(rec, parent_id)
    if not rec.known then return end
    nodes[#nodes + 1] = {
      kind = rec.kind,
      id = rec.id,
      title = rec.title,
      last_edited = rec.last_edited,
      dir = rec.dir,
      filename = rec.filename,
      parent = parent_id,
    }
    for _, child in ipairs(rec.children) do emit(child, rec.id) end
  end
  emit(root, nil)

  meta.nodes = #nodes
  meta.complete = not (meta.truncated or meta.node_capped or meta.depth_capped
    or meta.path_capped or meta.aborted or #meta.errors > 0)

  logger.info(string.format(
    "NotionPageTree: %d node(s), %d request(s)%s%s%s%s%s%s",
    meta.nodes, meta.requests,
    meta.truncated and ", BUDGET EXHAUSTED" or "",
    meta.node_capped and ", node cap hit" or "",
    meta.depth_capped and ", depth capped" or "",
    meta.path_capped and ", path length capped" or "",
    meta.aborted and ", aborted" or "",
    #meta.errors > 0 and (", " .. #meta.errors .. " failed") or ""))

  return nodes, meta
end

-- references(nodes) -> { [parent_id] = { [child_id] = name } }
--
-- How each page's EPUB should refer to its children: by the name the file
-- browser shows inside the parent's folder. A child that is a file is its
-- filename ("01_Start_here.epub"); a folder (a page with subpages, or a
-- database) is its folder name with a trailing slash ("02_Foundation/").
--
-- Built from the nodes the caller is actually going to sync, so a child left
-- out of them (D8: claimed by an earlier source) gets no reference and renders
-- as a placeholder instead of pointing at nothing.
function PageTree.references(nodes)
  local by_id = {}
  for _, node in ipairs(nodes) do by_id[node.id] = node end

  local refs = {}
  for _, node in ipairs(nodes) do
    local parent = node.parent ~= nil and by_id[node.parent]
    if parent then
      -- A parent is always a folder, and a file child sits directly in it.
      local name
      if node.kind == "page" and node.dir == parent.dir then
        name = node.filename
      else
        name = node.dir:match("[^/]+$") .. "/"
      end
      refs[parent.id] = refs[parent.id] or {}
      refs[parent.id][node.id] = name
    end
  end
  return refs
end

-- signature(refs) -> string or nil
--
-- A page's references as one comparable string, stored in its sync record so
-- a parent is rebuilt when what it says about its children changes (Phase 5).
-- Sorted by id because pairs() order is not stable between runs. nil for a
-- page with no references, which is what a leaf or a database row records.
function PageTree.signature(refs)
  if type(refs) ~= "table" then return nil end
  local lines = {}
  for id, name in pairs(refs) do
    lines[#lines + 1] = tostring(id) .. "=" .. tostring(name)
  end
  if #lines == 0 then return nil end
  table.sort(lines)
  return table.concat(lines, "\n")
end

return PageTree

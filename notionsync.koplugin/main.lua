local Dispatcher = require "dispatcher"
local InfoMessage = require "ui/widget/infomessage"
local InputDialog = require "ui/widget/inputdialog"
local ButtonDialog = require "ui/widget/buttondialog"
local ConfirmBox = require "ui/widget/confirmbox"
local PathChooser = require "ui/widget/pathchooser"
local UIManager = require "ui/uimanager"
local WidgetContainer = require "ui/widget/container/widgetcontainer"
local NetworkMgr = require "ui/network/manager"
local Trapper = require "ui/trapper"
local DataStorage = require "datastorage"
local Device = require "device"
local LuaSettings = require "luasettings"
local logger = require "logger"
local util = require "util"
local _ = require "gettext"
local ffiUtil = require "ffi/util"
local T = ffiUtil.template

-- Load plugin modules using dofile for local plugin files
local plugin_dir = debug.getinfo(1).source:match "@?(.*/)" or ""
local NotionAPI = dofile(plugin_dir .. "api.lua")
local NotionStorage = dofile(plugin_dir .. "storage.lua")
local NotionEpub = dofile(plugin_dir .. "epub.lua")
local NotionXhtml = dofile(plugin_dir .. "xhtml.lua")
local NotionBlockTree = dofile(plugin_dir .. "blocktree.lua")
local NotionPageTree = dofile(plugin_dir .. "pagetree.lua")
local NotionRelocate = dofile(plugin_dir .. "relocate.lua")
local NotionBundle = dofile(plugin_dir .. "bundle.lua")
local ImageManager = dofile(plugin_dir .. "imagemanager.lua")

-- Notion ids compared without dashes or case: the API returns them dashed, but
-- a hand-edited selection or a pasted link may not be.
local id_key = NotionAPI.idKey

local NotionSync = WidgetContainer:extend {
  name = "notionsync",
  is_doc_only = false,
}

-- Where books land on a fresh install.
--
-- This used to be the literal Kobo path "/mnt/onboard/notion_sync", which on a
-- Kindle does not exist. The directory creation would then fall through to
-- `mkdir -p` and, on a device with a writable rootfs, succeed -- putting the
-- library somewhere invisible over USB, on a tiny partition, liable to be wiped by
-- a firmware update.
--
-- Device.home_dir is the portable answer: /mnt/us on Kindle, /mnt/onboard on Kobo,
-- and nil on desktop builds -- hence the fall back to KOReader's own data
-- directory, which is what the bundled newsdownloader plugin does.
function NotionSync.defaultSaveDir()
  if type(Device.home_dir) == "string" and Device.home_dir ~= "" then
    return Device.home_dir .. "/notion_sync"
  end
  return DataStorage:getFullDataDir() .. "/notion_sync"
end

function NotionSync:init()
  self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/notionsync.lua")
  self.notion_token = self.settings:readSetting "notion_token"

  self.selected_databases = self.settings:readSetting "selected_databases" or {}
  -- Page trees, synced after the databases (PLAN.md section 4):
  -- { { id, name, excluded = { [id] = true }, bundled = { [id] = true } }, ... },
  -- written by showPageSelector. `bundled` pages become one book each (D14).
  self.selected_pages = self.settings:readSetting "selected_pages" or {}
  -- A default only: an explicitly chosen save directory is never overridden, so
  -- upgrading cannot move anyone's library out from under them.
  self.save_dir = self.settings:readSetting "save_dir" or NotionSync.defaultSaveDir()
  -- Nested-block fetching costs one API request per parent, so these bound how
  -- long a single page can take. Raising the budget fetches more of a deeply
  -- nested page at the cost of sync time and battery.
  self.max_depth = self.settings:readSetting "max_depth"
    or NotionBlockTree.DEFAULT_MAX_DEPTH
  self.request_budget = self.settings:readSetting "request_budget"
    or NotionBlockTree.DEFAULT_REQUEST_BUDGET
  -- Every cursor page is now followed, so a large database is no longer silently
  -- capped at 20 pages. This bounds how long one database can take; 0 means no
  -- limit beyond the API request backstop.
  self.max_pages_per_database = self.settings:readSetting "max_pages_per_database"
    or 200

  self.api = NotionAPI:new(self.notion_token)
  -- Sync state lives in the settings directory, not save_dir, so changing the
  -- save directory does not throw the history away.
  self.storage = NotionStorage:new(self.save_dir,
    DataStorage:getSettingsDir() .. "/notionsync_state.lua")
  self.storage:initialize()
  self.storage:loadState()
  self.ui.menu:registerToMainMenu(self)
  self:onDispatcherRegisterActions()
end

-- Menu label for a selection: the names while they fit, else a count.
--
-- Every name falls back to the id: a hand-edited entry may have no name, and a
-- nil in `names` would make table.concat throw inside the menu.
local function selection_label(list, none, some, many)
  list = list or {}
  if #list == 0 then return none end
  if #list <= 3 then
    local names = {}
    for i, item in ipairs(list) do
      local name = type(item) == "table" and item.name
      if type(name) ~= "string" or name == "" then
        name = type(item) == "table" and tostring(item.id) or "?"
      end
      names[i] = name
    end
    return T(some, table.concat(names, ", "))
  end
  return T(many, #list)
end

function NotionSync:onDispatcherRegisterActions()
  Dispatcher:registerAction("notion_sync_now", {
    category = "none",
    event = "NotionSyncNow",
    title = _ "Notion Sync Now",
    general = true,
  })
end

function NotionSync:addToMainMenu(menu_items)
  menu_items.notionsync = {
    text = _ "Notion Sync",
    sorting_hint = "tools",
    sub_item_table = {
      {
        text = _ "Sync Now",
        callback = function() self:syncNow() end,
      },
      {
        -- On-device iteration is the only way to verify rendering, and a full
        -- sync takes minutes. This does one page so that loop takes seconds, and
        -- dumps the generated markup so a rendering problem can be inspected
        -- rather than guessed at.
        text = _ "Sync one page (debug)",
        callback = function()
          self:syncNow { max_sources = 1, max_pages = 1, dump_xhtml = true }
        end,
      },
      {
        text_func = function()
          return selection_label(self.selected_databases,
            _ "Select Databases (None selected)",
            _ "Databases (%1)", _ "Databases (%1 selected)")
        end,
        callback = function() self:showDatabaseSelector() end,
      },
      {
        -- A page and everything under it, laid out as folders (PLAN.md section 2).
        text_func = function()
          return selection_label(self.selected_pages,
            _ "Select Pages (None selected)",
            _ "Pages (%1)", _ "Pages (%1 selected)")
        end,
        callback = function() self:showPageSelector() end,
      },
      {
        -- Edits in Notion are picked up automatically now, so this is for
        -- forcing a full rebuild -- after changing something about how pages are
        -- rendered, or to recover from a bad sync.
        text = _ "Clear sync history",
        callback = function() self:confirmClearSyncHistory() end,
        separator = true,
      },
      {
        text_func = function()
          return T(_ "Nested content limit (%1 requests/page)", self.request_budget)
        end,
        sub_item_table = {
          {
            text = _ "Nested content limit",
            enabled = false,
          },
          {
            text = _ "20 - fastest, least nesting",
            checked_func = function() return self.request_budget == 20 end,
            callback = function() self:setRequestBudget(20) end,
          },
          {
            text = _ "40 - balanced (default)",
            checked_func = function() return self.request_budget == 40 end,
            callback = function() self:setRequestBudget(40) end,
          },
          {
            text = _ "100 - most complete, slowest",
            checked_func = function() return self.request_budget == 100 end,
            callback = function() self:setRequestBudget(100) end,
          },
        },
      },
      {
        text_func = function()
          if self.max_pages_per_database == 0 then
            return _ "Pages per database (no limit)"
          end
          return T(_ "Pages per database (%1)", self.max_pages_per_database)
        end,
        sub_item_table = {
          {
            text = _ "Maximum pages fetched per database",
            enabled = false,
          },
          {
            text = _ "100",
            checked_func = function() return self.max_pages_per_database == 100 end,
            callback = function() self:setMaxPages(100) end,
          },
          {
            text = _ "200 (default)",
            checked_func = function() return self.max_pages_per_database == 200 end,
            callback = function() self:setMaxPages(200) end,
          },
          {
            text = _ "1000",
            checked_func = function() return self.max_pages_per_database == 1000 end,
            callback = function() self:setMaxPages(1000) end,
          },
          {
            text = _ "No limit",
            checked_func = function() return self.max_pages_per_database == 0 end,
            callback = function() self:setMaxPages(0) end,
          },
        },
        separator = true,
      },
      {
        text_func = function() return T(_ "Save Directory (%1)", self.save_dir) end,
        callback = function() self:showSaveDirPicker() end,
      },
      {
        text = _ "Set Notion Token",
        callback = function() self:showTokenInput() end,
      },
    },
  }
end

function NotionSync:updateToken(token)
  self.notion_token = token
  self.api = NotionAPI:new(token)
end

function NotionSync:showTokenInput()
  local input_dialog
  input_dialog = InputDialog:new {
    title = _ "Enter Notion Integration Token",
    input = self.notion_token,
    input_type = "string",
    -- The token is an account credential with read access to every database
    -- shared with the integration, and this dialog used to render it in clear on
    -- a screen that gets read over people's shoulders. Masking costs nothing in
    -- verifiability: InputText adds a "Show password" toggle to password fields
    -- automatically, so the value can still be checked deliberately.
    text_type = "password",
    buttons = {
      {
        {
          text = _ "Cancel",
          callback = function() UIManager:close(input_dialog) end,
        },
        {
          text = _ "Save",
          is_enter_default = true,
          callback = function()
            local token = input_dialog:getInputText()
            if token and token ~= "" then
              self:updateToken(token)
              self.settings:saveSetting("notion_token", token)
              self.settings:flush()
              UIManager:show(InfoMessage:new {
                text = _ "Token saved successfully",
                timeout = 2,
              })
            end
            UIManager:close(input_dialog)
          end,
        },
      },
    },
  }
  UIManager:show(input_dialog)
  input_dialog:onShowKeyboard()
end

-- Writes a diagnostic file next to the synced books, where it can be copied off
-- the device over USB.
function NotionSync:writeDebugFile(name, content)
  local path = self.save_dir .. "/" .. name
  local file = io.open(path, "w")
  if not file then
    logger.warn("NotionSync: could not write debug file", path)
    return false
  end
  file:write(content)
  file:close()
  logger.info("NotionSync: wrote debug file", path)
  return true
end

-- A flat outline of what the API actually returned, so a rendering problem can be
-- traced back to the block structure that produced it.
function NotionSync:describeBlocks(blocks, image_map)
  local lines = {}
  local function walk(list, indent)
    for _, block in ipairs(list or {}) do
      local note = ""
      if block.has_children then
        local fetched = type(block.children) == "table" and #block.children or 0
        note = string.format("  has_children=true fetched=%d", fetched)
      end
      lines[#lines + 1] = string.format("%s%s%s", indent, tostring(block.type), note)
      if type(block.children) == "table" then
        walk(block.children, indent .. "  ")
      end
    end
  end
  walk(blocks, "")

  lines[#lines + 1] = ""
  lines[#lines + 1] = "image map:"
  local any = false
  for url, href in pairs(image_map or {}) do
    any = true
    lines[#lines + 1] = "  " .. href .. "  <-  " .. url:sub(1, 120)
  end
  if not any then lines[#lines + 1] = "  (empty: no image was embedded)" end
  return table.concat(lines, "\n") .. "\n"
end

function NotionSync:setRequestBudget(value)
  self.request_budget = value
  self.settings:saveSetting("request_budget", value)
  self.settings:flush()
  UIManager:show(InfoMessage:new {
    text = T(_ "Nested content limit set to %1 requests per page.", value),
    timeout = 2,
  })
end

function NotionSync:setMaxPages(value)
  self.max_pages_per_database = value
  self.settings:saveSetting("max_pages_per_database", value)
  self.settings:flush()
  UIManager:show(InfoMessage:new {
    text = value == 0
      and _ "No page limit per database."
      or T(_ "Fetching at most %1 pages per database.", value),
    timeout = 2,
  })
end

function NotionSync:confirmClearSyncHistory()
  local count = self.storage:countSyncedPages()
  if count == 0 then
    UIManager:show(InfoMessage:new {
      text = _ "Sync history is already empty.",
      timeout = 2,
    })
    return
  end

  UIManager:show(ConfirmBox:new {
    text = T(
      _ "Forget %1 synced page(s)?\n\nThe next sync will download them all again. Files already on the device are not deleted.",
      count
    ),
    ok_text = _ "Clear",
    ok_callback = function()
      local cleared, err = self.storage:clearSyncHistory()
      if cleared then
        UIManager:show(InfoMessage:new {
          text = _ "Sync history cleared.",
          timeout = 2,
        })
      else
        -- Include the reason: "could not" alone gives the user nothing to act on,
        -- and the usual causes (read-only mount, missing save directory) are fixable.
        UIManager:show(InfoMessage:new {
          text = T(_ "Could not clear sync history: %1", tostring(err)),
          timeout = 5,
        })
      end
    end,
  })
end

function NotionSync:showSaveDirPicker()
  local path_chooser = PathChooser:new {
    title = _ "Select Save Directory",
    path = self.save_dir,
    show_files = false,
    onConfirm = function(path)
      -- Validate path exists or can be created
      if not util.pathExists(path) then
        local ok, err = util.makePath(path)
        if not ok then
          UIManager:show(InfoMessage:new {
            text = T(_ "Failed to create directory: %1", err),
            timeout = 3,
          })
          return
        end
      end

      -- Update settings
      self.save_dir = path
      self.settings:saveSetting("save_dir", path)
      self.settings:flush()

      -- Reinitialize storage with the new path, keeping the same state file.
      self.storage = NotionStorage:new(self.save_dir,
        DataStorage:getSettingsDir() .. "/notionsync_state.lua")
      self.storage:initialize()
      self.storage:loadState()

      UIManager:show(InfoMessage:new {
        text = T(_ "Save directory set to: %1", path),
        timeout = 2,
      })
    end,
  }
  UIManager:show(path_chooser)
end

-- Width of a picker dialog and of the narrow "Subpages" button beside a row.
-- ButtonDialog's own default (0.9 of the shorter screen side), set explicitly
-- because a button's width is in pixels and the narrow one needs a share of it.
local function picker_widths()
  local screen = Device.screen
  local width = math.floor(math.min(screen:getWidth(), screen:getHeight()) * 0.9)
  return width, math.floor(width * 0.3)
end

-- Rebuilds a picker dialog after a toggle, where the old one was scrolled to:
-- a list taller than the screen scrolls (ButtonDialog wraps it in a
-- ScrollableContainer), and starting over at the top after every tap would
-- make a long list unusable.
local function replace_dialog(old, new)
  local offset = old and old:getScrolledOffset()
  if old then UIManager:close(old) end
  new:setScrolledOffset(offset)
  UIManager:show(new)
  return new
end

-- D4 `excluded` and D14 `bundled` sets, compared normalised: one edited by
-- hand may hold an id undashed or in upper case. Only `true` counts, as in
-- PageTree.walk and syncTree: a hand-edited false, "false" or 1 does nothing.
local function in_set(set, id)
  local key = id_key(id)
  for k, on in pairs(type(set) == "table" and set or {}) do
    if on == true and id_key(k) == key then return true end
  end
  return false
end

local function count_set(set)
  local n = 0
  for _, on in pairs(type(set) == "table" and set or {}) do
    if on == true then n = n + 1 end
  end
  return n
end

-- Every spelling of the id is removed first, so re-ticking a page excluded by
-- hand under an undashed id really includes it again. `field` is "excluded"
-- or "bundled"; an emptied set is removed from the entry.
local function set_in(entry, field, id, on)
  local set = type(entry[field]) == "table" and entry[field] or {}
  local key = id_key(id)
  for k in pairs(set) do
    if id_key(k) == key then set[k] = nil end
  end
  if on then set[id] = true end
  entry[field] = next(set) ~= nil and set or nil
end

-- A list of toggles in a ButtonDialog, shared by the database and page pickers.
--
-- spec = {
--   title,
--   items    = { { id, name }, ... }  what can be ticked; sorted here by name,
--   selected = the current selection; entries are copied whole, so a page
--              keeps its `excluded` and `bundled` sets across a re-save,
--   on_save  = function(selection) end,
--   open     = function(entry, back, title) end, optional: a ticked row gets
--              a button that calls it with its selection entry and current
--              title (nil for a "not found" row); `back` redraws this list,
--   open_label = function(entry) -> text, for that button,
-- }
--
-- The selection is copied, `excluded` and `bundled` sets included, so nothing
-- a sub-list changes reaches the settings until Save; leaving without saving
-- drops it.
--
-- Sorted here rather than by the API: /v1/search's sort options are narrow and
-- a wrong key is a 400 that would break the picker outright. Sorting by name
-- costs nothing and is more useful for choosing from a list anyway.
--
-- An empty selection can be saved: with page trees, "no databases" is a real
-- choice, and syncNow refuses to start only when nothing at all is selected.
--
-- A selected entry the API no longer lists (unshared, trashed, moved under
-- another page, or missed by a cut-short search) is still shown, marked "not
-- found", so it can be unticked. It is never dropped silently: a search that
-- stopped early may simply not have reached it.
function NotionSync:showToggleList(spec)
  table.sort(spec.items, function(a, b) return a.name < b.name end)

  local chosen, rows, listed = {}, {}, {}
  for i, item in ipairs(spec.items) do
    rows[i] = item
    listed[NotionAPI.idKey(item.id)] = true
  end
  for i, entry in ipairs(spec.selected or {}) do
    local copy = {}
    for k, v in pairs(entry) do
      if type(v) == "table" then
        local inner = {}
        for ik, iv in pairs(v) do inner[ik] = iv end
        v = inner
      end
      copy[k] = v
    end
    chosen[i] = copy
    if not listed[NotionAPI.idKey(entry.id)] then
      local name = type(entry.name) == "string" and entry.name ~= "" and entry.name
        or tostring(entry.id)
      -- `entry` keeps the original, so re-ticking restores it whole.
      rows[#rows + 1] = { id = entry.id, entry = copy, label = T(_ "%1 (not found)", name) }
    end
  end

  -- Compared normalised: a hand-edited selection may hold an undashed id.
  local function position(id)
    local key = NotionAPI.idKey(id)
    for i, entry in ipairs(chosen) do
      if NotionAPI.idKey(entry.id) == key then return i end
    end
  end

  -- An entry unticked in this list, kept so ticking it again restores it whole
  -- (its `excluded` and `bundled` sets included) rather than as a bare
  -- { id, name }.
  local dropped = {}

  local width, open_width = picker_widths()
  local dialog
  local function show()
    -- ButtonDialog takes a 2D array: each button is a row of its own.
    local buttons = {}
    for _, item in ipairs(rows) do
      local index = position(item.id)
      local row = {
        {
          text = (index and "✓ " or "   ") .. (item.label or item.name),
          callback = function()
            local at = position(item.id)
            if at then
              dropped[NotionAPI.idKey(item.id)] = table.remove(chosen, at)
            else
              chosen[#chosen + 1] = dropped[NotionAPI.idKey(item.id)] or item.entry
                or { id = item.id, name = item.name }
            end
            show()
          end,
        },
      }
      if index and spec.open then
        local entry = chosen[index]
        row[2] = {
          text = spec.open_label(entry),
          width = open_width,
          -- The row's current title, not the one saved with the selection:
          -- the page may have been renamed in Notion since.
          callback = function() spec.open(entry, show, item.name) end,
        }
      end
      buttons[#buttons + 1] = row
    end
    buttons[#buttons + 1] = { { text = "──────────", enabled = false } }
    buttons[#buttons + 1] = {
      {
        text = T(_ "Save (%1 selected)", #chosen),
        callback = function()
          UIManager:close(dialog)
          spec.on_save(chosen)
        end,
      },
    }

    dialog = replace_dialog(dialog, ButtonDialog:new {
      title = spec.title,
      width = width,
      buttons = buttons,
    })
  end

  show()
end

-- D4: the children of one page in a selected tree, to untick the ones left out.
--
-- One listing (every cursor page), not a walk: a level costs one request, and
-- a ticked child page with subpages can be opened in turn. Every level edits
-- the same `entry.excluded`, the root's, because that is the one set the walk
-- reads. Listed in Notion's order, which is the order the books are numbered.
--
-- An excluded child offers no "Subpages" button: its whole subtree is left
-- out already. `back` redraws the list this one was opened from, so its
-- excluded count is current; tapping outside goes back the same way.
--
-- Online-checked again: the picker may have been open long enough for Wi-Fi
-- to go off.
--
-- D14: the first row makes the page and everything under it one book
-- (`entry.bundled`). `book_of` is the title of a bundled ancestor, if any:
-- the outermost book wins, so the row is then shown disabled.
function NotionSync:showSubpages(entry, page_id, title, back, book_of)
  NetworkMgr:runWhenOnline(function()
    self:listSubpages(entry, page_id, title, back, book_of)
  end)
end

function NotionSync:listSubpages(entry, page_id, title, back, book_of)
  UIManager:show(InfoMessage:new {
    text = _ "Fetching subpages...",
    timeout = 2,
  })
  local kids, reason = NotionPageTree.listChildren(self.api, page_id)
  if not kids then
    UIManager:show(InfoMessage:new {
      text = T(_ "Failed to fetch subpages: %1", reason),
      timeout = 3,
    })
    return
  end
  if #kids == 0 then
    UIManager:show(InfoMessage:new {
      text = T(_ "%1 has no subpages.", title),
      timeout = 3,
    })
    return
  end

  local width, open_width = picker_widths()
  local dialog
  local function show()
    local buttons = {}
    local bundled = in_set(entry.bundled, page_id)
    if book_of and bundled then
      -- Ticked before an ancestor was: it has no effect while that book
      -- exists, but must stay possible to untick.
      buttons[1] = {
        {
          text = "✓ " .. T(_ "One book: %1 (inside the book of %2)", title, book_of),
          callback = function()
            set_in(entry, "bundled", page_id, false)
            show()
          end,
        },
      }
    elseif book_of then
      buttons[1] = { { text = T(_ "In the book of %1", book_of), enabled = false } }
    else
      buttons[1] = {
        {
          text = (bundled and "✓ " or "   ") .. T(_ "One book: %1 and its subpages", title),
          callback = function()
            set_in(entry, "bundled", page_id, not bundled)
            show()
          end,
        },
      }
    end
    -- Not `for _, kid`: that would shadow gettext inside the loop.
    for i = 1, #kids do
      local kid = kids[i]
      local out = in_set(entry.excluded, kid.id)
      local name = kid.kind == "database" and T(_ "%1 (database)", kid.title) or kid.title
      local row = {
        {
          text = (out and "   " or "✓ ") .. name,
          callback = function()
            set_in(entry, "excluded", kid.id, not in_set(entry.excluded, kid.id))
            show()
          end,
        },
      }
      -- has_children is true for any page with content (notion-api-facts.md),
      -- so only a page known to be empty goes without the button.
      if not out and kid.kind == "page" and kid.has_children ~= false then
        row[2] = {
          text = _ "Subpages ›",
          width = open_width,
          callback = function()
            self:showSubpages(entry, kid.id, kid.title, show, book_of or (bundled and title) or nil)
          end,
        }
      end
      buttons[#buttons + 1] = row
    end
    buttons[#buttons + 1] = { { text = "──────────", enabled = false } }
    buttons[#buttons + 1] = {
      {
        text = _ "‹ Back",
        callback = function()
          UIManager:close(dialog)
          back()
        end,
      },
    }

    dialog = replace_dialog(dialog, ButtonDialog:new {
      title = T(_ "Subpages of %1", title),
      width = width,
      buttons = buttons,
      tap_close_callback = back,
    })
  end

  show()
end

function NotionSync:showDatabaseSelector()
  NetworkMgr:runWhenOnline(function()
    UIManager:show(InfoMessage:new {
      text = _ "Fetching databases...",
      timeout = 2,
    })

    local success, databases = self.api:getAllDatabases()
    if not success then
      UIManager:show(InfoMessage:new {
        text = T(_ "Failed to fetch databases: %1", databases),
        timeout = 3,
      })
      return
    end
    -- With nothing listed but something selected, the list still opens: it is
    -- the only way to untick a database that is no longer shared.
    if #databases == 0 and #self.selected_databases == 0 then
      UIManager:show(InfoMessage:new {
        text = _ "No databases found",
        timeout = 3,
      })
      return
    end

    local items = {}
    for i, db in ipairs(databases) do
      items[i] = { id = db.id, name = self.api:getDatabaseTitle(db) }
    end

    self:showToggleList {
      title = _ "Select Databases",
      items = items,
      selected = self.selected_databases,
      on_save = function(selection)
        self.selected_databases = selection
        self.settings:saveSetting("selected_databases", selection)
        self.settings:flush()
        UIManager:show(InfoMessage:new {
          text = T(_ "Saved %1 database(s)", #selection),
          timeout = 2,
        })
      end,
    }
  end)
end

-- Lists only the pages a tree can start from (NotionAPI.rootPages), not the
-- hundreds of database rows and subpages /v1/search returns with them.
function NotionSync:showPageSelector()
  NetworkMgr:runWhenOnline(function()
    UIManager:show(InfoMessage:new {
      text = _ "Fetching pages...",
      timeout = 2,
    })

    local success, pages, truncated = self.api:getRootPages()
    if not success then
      UIManager:show(InfoMessage:new {
        text = T(_ "Failed to fetch pages: %1", pages),
        timeout = 3,
      })
      return
    end
    if #pages == 0 and #self.selected_pages == 0 then
      -- A search cut short before it reached any top-level page is not the
      -- same as nothing being shared, and must not be reported as that.
      local text = _ "No pages found. In Notion, share a page with the integration first."
      if truncated then
        text = _ "No top-level page found before the search limit was reached."
      end
      UIManager:show(InfoMessage:new {
        text = text,
        timeout = 5,
      })
      return
    end

    local items = {}
    for i, page in ipairs(pages) do
      items[i] = { id = page.id, name = self.api:getPageTitle(page) }
    end

    self:showToggleList {
      -- A cut-short search can list a subpage whose parent was never fetched,
      -- so the user is told the list may be wrong, not only short.
      title = truncated and _ "Select Pages (list incomplete)" or _ "Select Pages",
      items = items,
      selected = self.selected_pages,
      -- D4: a ticked page's subpages can be left out; Save stores them as its
      -- `excluded` set.
      -- `title` is nil for a "(not found)" row, which has only the saved name.
      open = function(entry, back, title)
        local name = type(title) == "string" and title ~= "" and title
          or type(entry.name) == "string" and entry.name ~= "" and entry.name
          or tostring(entry.id)
        self:showSubpages(entry, entry.id, name, back)
      end,
      open_label = function(entry)
        local n, b = count_set(entry.excluded), count_set(entry.bundled)
        if b > 0 and n > 0 then return T(_ "%1 book(s), %2 excl. ›", b, n) end
        if b > 0 then return T(_ "%1 book(s) ›", b) end
        return n > 0 and T(_ "%1 excluded ›", n) or _ "Subpages ›"
      end,
      on_save = function(selection)
        self.selected_pages = selection
        self.settings:saveSetting("selected_pages", selection)
        self.settings:flush()
        UIManager:show(InfoMessage:new {
          text = T(_ "Saved %1 page(s)", #selection),
          timeout = 2,
        })
      end,
    }
  end)
end

-- opts.max_pages / opts.max_sources cap the run, which is what the debug
-- single-page sync uses to make on-device iteration take seconds instead of
-- minutes.
--------------------------------------------------------------------------------
-- Sync
--------------------------------------------------------------------------------

-- Progress messages are kept to a FIXED shape so Trapper's fast_refresh can reuse
-- the widget. Trapper repaints only the new widget's own rectangle, so a message
-- that shrinks leaves ghost pixels behind on e-ink. A constant line count plus a
-- padded, fixed-width title keeps the geometry stable.
local PROGRESS_TITLE_WIDTH = 22
local PROGRESS_DETAIL_WIDTH = 26

-- Truncate to `width` characters and pad to exactly that, without splitting a
-- UTF-8 sequence. A byte-wise :sub() would cut a multi-byte character in half.
local function fixed_width(text, width)
  text = tostring(text or ""):gsub("%s+", " ")
  local chars = util.splitToChars(text)
  if #chars > width then
    local kept = {}
    for i = 1, width - 1 do
      kept[i] = chars[i]
    end
    return table.concat(kept) .. "\226\128\166" -- U+2026 ellipsis
  end
  return text .. string.rep(" ", width - #chars)
end

-- A source is a selected database or a selected page tree.
function NotionSync:progressText(source, sources, page, pages, title, detail)
  return table.concat({
    T(_ "Source %1/%2", source, sources),
    T(_ "Page %1/%2  %3", page, pages, fixed_width(title, PROGRESS_TITLE_WIDTH)),
    fixed_width(detail, PROGRESS_DETAIL_WIDTH),
  }, "\n")
end

-- The single chokepoint for progress display AND cancellation.
--
-- Throttled by TIME, not by page count: an unchanged page produces no repaint at
-- all, while a slow page still shows movement. The cost is that cancellation
-- latency is bounded by the throttle interval plus the in-flight network timeout
-- -- the right trade against repainting e-ink on every request.
function NotionSync:tick(text, force)
  if not self.sync_alive then return false end
  -- Remembered so a retry wait can repaint the *same* three lines. Progress text
  -- must keep a fixed shape -- fast_refresh repaints only the new widget's
  -- rectangle, so a shorter message leaves ghost pixels -- and re-rendering what
  -- is already on screen is the one update guaranteed not to change shape.
  self.last_tick_text = text
  local now = os.time()
  if force or not self.last_tick or now - self.last_tick >= 1 then
    self.last_tick = now
    -- fast_refresh everywhere except forced boundaries, where the layout can
    -- change shape and a full widget replace is safer.
    if Trapper:info(text, not force) == false then
      self.sync_alive = false
      logger.info "NotionSync: cancelled by user"
    end
  end
  return self.sync_alive
end

-- The Dispatcher action registered in onDispatcherRegisterActions dispatches this
-- event. Without a handler the registered action silently does nothing, so a
-- gesture or profile bound to "Notion Sync Now" appears broken.
function NotionSync:onNotionSyncNow()
  self:syncNow()
  return true
end

function NotionSync:syncNow(opts)
  opts = opts or {}

  -- There are two entry points (the menu and the Dispatcher action), and a sync
  -- can take minutes. Without this guard a second sync would reset sync_alive,
  -- silently un-cancelling the first, and both would write the same .part paths.
  if self.sync_running then
    UIManager:show(InfoMessage:new {
      text = _ "A sync is already running.",
      timeout = 2,
    })
    return
  end

  if #self.selected_databases == 0 and #(self.selected_pages or {}) == 0 then
    UIManager:show(InfoMessage:new {
      text = _ "Please select at least one database or page in Settings",
      timeout = 3,
    })
    return
  end

  NetworkMgr:runWhenOnline(function()
    -- Trapper:wrap must be the LAST thing in the handler: it returns as soon as
    -- the coroutine first yields, so anything after it would run while the sync
    -- is only partway through. The nextTick lets runWhenOnline's own dialogs
    -- settle before Trapper takes over the screen.
    UIManager:nextTick(function()
      Trapper:wrap(function() self:runSync(opts) end)
    end)
  end)
end

-- Plain nested loops.
--
-- This replaces a chain of mutually recursive UIManager:nextTick continuations.
-- Besides being hard to follow, that structure caused a real bug: the pcall
-- wrapped only the first page, because every later page ran in a fresh closure
-- outside it. Here the pcall sits INSIDE the page loop, so a page that throws
-- costs one page -- and there are no escaping closures for the problem to return
-- through.
function NotionSync:runSync(opts)
  local stats = {
    new = 0,
    updated = 0,
    unchanged = 0,
    failed = 0,
    truncated = 0,
    partial = 0,
    page_limited = 0,
    failed_titles = {},
    unsupported = {},
    cancelled = false,
    -- Page trees, for the summary.
    tree_limited = {},  -- { "<tree> (<caps hit>)", ... }
    duplicates = {},    -- D8: { title, ... } reached twice, synced once
    clashes = {},       -- { { name, dir, holder }, ... } trees not synced: root folder in use
    excluded = 0,       -- D4: count of subpages left out on purpose
    -- Phase 5.
    moved = 0,          -- books renamed or moved to their page's new path
    deferred = {},      -- { title, ... } not moved: open in the reader
    orphans = {},       -- { filename, ... } no longer in Notion, kept (D6)
    -- Phase 7, bundle mode.
    superseded = {},    -- D17: { filename, ... } per-page books now in a book
    rebuild_deferred = {}, -- D20: { title, ... } books open in the reader
    book_limited = 0,   -- D21: chapters not fetched, book over its budget
    unmapped = 0,       -- D20: saved positions in a removed chapter
    remap_failed = {},  -- D20: { title, ... } books whose positions could not move
    book_kept = {},     -- { title, ... } books not rebuilt: page tree incomplete
  }

  local image_manager = ImageManager:new()
  self.sync_running = true

  -- Teardown must happen even if the loop throws. The per-page pcall covers page
  -- errors, but anything outside it -- a failed query, a formatting slip -- would
  -- otherwise escape to Trapper:wrap, which logs the error and returns WITHOUT
  -- clearing its widget. The result would be a progress message stuck on screen
  -- forever, no report, and a sync_running flag that blocks every later sync.
  local ok, err = pcall(function()
    self:runSyncLoop(opts, stats, image_manager)
  end)

  self.sync_running = false
  Trapper:reset()
  -- Cleared here rather than at the end of runSyncLoop, because this teardown is
  -- the one that runs even when the loop throws. Left set, the stale closure
  -- would see sync_alive false from the finished sync and abort the *next*
  -- network call the plugin made -- the database picker, with no sync running.
  --
  -- Guarded because this block has to survive a sync that died before the api
  -- existed. The whole point of the teardown is to run when things went wrong,
  -- so it must not be the thing that throws.
  if self.api then self.api.should_abort = nil end

  if not ok then
    logger.err("NotionSync: sync aborted by error:", tostring(err))
    stats.failed = stats.failed + 1
    stats.fatal = tostring(err)
  end

  self:showSyncReport(stats, image_manager)
end

-- Whether the user has dismissed the sync, for code that waits or loops between
-- requests: api.lua between the slices of a retry backoff, pagetree.lua between
-- the walk's listings.
--
-- Goes through tick rather than reading sync_alive directly because Trapper:info
-- is BOTH the repaint and the dismiss check -- reading the flag alone would keep
-- the sync interruptible in principle while never noticing the interruption.
-- Before the first tick there is no text to repaint, so fall back to the flag.
function NotionSync:abortRequested()
  if not self.last_tick_text then return not self.sync_alive end
  return not self:tick(self.last_tick_text, false)
end

-- Selected databases first, then selected page trees: databases keep exactly
-- what they had (D7), and running them first means a database that is also
-- inside a tree stays where it always was (D8, first claim wins).
--
-- selected_pages is a settings file and can be edited by hand (or damaged), so
-- an entry without an id is skipped rather than allowed to throw.
function NotionSync:collectSources(opts)
  local sources = {}
  for _, db in ipairs(self.selected_databases or {}) do
    sources[#sources + 1] = { kind = "database", id = db.id, name = db.name }
  end
  for index, page in ipairs(self.selected_pages or {}) do
    if type(page) == "table" and type(page.id) == "string" and page.id ~= "" then
      sources[#sources + 1] = {
        kind = "tree",
        id = page.id,
        name = type(page.name) == "string" and page.name ~= "" and page.name or page.id,
        excluded = type(page.excluded) == "table" and page.excluded or nil,
        bundled = type(page.bundled) == "table" and page.bundled or nil,
      }
    else
      logger.warn("NotionSync: ignoring selected_pages entry", index, "with no id:",
        type(page) == "table" and tostring(page.name) or type(page))
    end
  end
  if opts.max_sources then
    for i = #sources, opts.max_sources + 1, -1 do sources[i] = nil end
  end
  return sources
end

-- D8: the first source to reach a page or database in a run syncs it; any later
-- one is skipped and reported. State is keyed by page id with a single path, so
-- syncing both would flip the record between two paths every run.
--
-- Ids are compared without dashes (id_key, at the top of the file): the API
-- returns them dashed, but a hand-edited selection or a pasted link may not be.
function NotionSync:claim(run, id, title)
  local key = id_key(id)
  if run.claimed[key] then
    logger.info("NotionSync: already synced this run, skipping:", tostring(title))
    run.stats.duplicates[#run.stats.duplicates + 1] = title
    return false
  end
  run.claimed[key] = true
  return true
end

function NotionSync:runSyncLoop(opts, stats, image_manager)
  self.api:resetRetryBudget()

  self.sync_alive = true
  self.last_tick = nil
  self.last_tick_text = nil

  -- A blocking backoff froze the progress widget and swallowed the dismiss tap,
  -- so api.lua slices its sleep and asks this between slices. Cleared in
  -- runSync's teardown.
  self.api.should_abort = function() return self:abortRequested() end

  local sources = self:collectSources(opts)
  local run = {
    opts = opts,
    stats = stats,
    image_manager = image_manager,
    count = #sources,
    index = 0,
    claimed = {},   -- D8: normalised id -> true
    -- Top-level folders taken so far, lowercased: the user partition is FAT32,
    -- which does not tell "Notes" from "notes".
    top_dirs = {},
    -- Phase 5. Every id a source listed this run, synced or not; the orphan
    -- check reads it only after every source has run, so a page that moved
    -- from one selected tree to another is not mistaken for a deleted one.
    seen = {},      -- normalised id -> true
    trees = {},     -- normalised root id -> { complete, excluded, excluded_ids }
    blocked = {},   -- normalised id -> true: book could not move, do not build
    partial = {},   -- normalised database id -> true: not every row was read
    moved_to = {},  -- old folder -> { [new folder] = true }, see relocate.lua
  }

  self:tick(self:progressText(0, run.count, 0, 0, "", _ "Starting..."), true)

  for index, source in ipairs(sources) do
    run.index = index
    local starting = source.kind == "database"
      and _ "Querying database..." or _ "Discovering pages..."
    if not self:tick(self:progressText(index, run.count, 0, 0,
      source.name, starting), true) then
      stats.cancelled = true
      break
    end

    if source.kind == "database" then
      -- A directly selected database keeps exactly the folder it always had (D7).
      local dir = self.storage:sanitizeDatabaseName(source.name)
      run.top_dirs[dir:lower()] = run.top_dirs[dir:lower()] or source.name
      if self:claim(run, source.id, source.name) then
        self:syncDatabase(run, { id = source.id, name = source.name }, dir, nil)
      end
    else
      self:syncTree(run, source)
    end

    -- Flushed per source as well as per database: a sync that dies mid-run
    -- then loses at most one database's or one tree's records instead of all of
    -- them, without writing to flash on every single page.
    self.storage:flushState()

    if stats.cancelled then break end
  end

  -- Only after a run that went all the way: a cancelled one has not seen
  -- everything, and the debug sync deliberately looks at almost nothing.
  if not stats.cancelled and not opts.max_pages and not opts.max_sources
    and next(run.trees) ~= nil then
    self:findOrphans(run)
    self.storage:flushState()
  end
end

-- The book open in the reader, if any. The plugin is loaded in both the file
-- manager and the reader; only the reader has a document.
function NotionSync:openDocument()
  local document = self.ui and self.ui.document
  return type(document) == "table" and document.file or nil
end

-- Moves the books of `wanted` ({ id, title, to }) whose page now lives
-- elsewhere, before any of them is built, so shouldSync finds each one where
-- it belongs (relocate.lua). Pages already claimed by an earlier source are
-- the caller's to leave out.
function NotionSync:relocate(run, wanted)
  -- The debug sync reads only a slice of a database, so its names can differ
  -- from a full sync's (a collision suffix drops when the twin is not
  -- fetched). Moving there would be undone by the next full sync, and building
  -- at the slice's name would leave the real book behind, so a page whose
  -- book is elsewhere is neither moved nor built.
  if run.opts.max_pages then
    for _, want in ipairs(wanted) do
      local record = self.storage.pages[want.id]
      local path = record and record.path
      if type(path) == "string" and path:find("/", 1, true) and path ~= want.to then
        logger.info("NotionSync: debug sync, not moving", path, "->", want.to)
        run.blocked[id_key(want.id)] = true
      end
    end
    return
  end

  local result = NotionRelocate.apply(self.storage, wanted, {
    open_file = self:openDocument(),
    moved_to = run.moved_to,
  })
  run.stats.moved = run.stats.moved + result.moved
  for _, item in ipairs(result.blocked) do
    run.blocked[id_key(item.id)] = true
    if item.reason == "open" then
      run.stats.deferred[#run.stats.deferred + 1] = item.title
    else
      -- The page is not synced this time, so it is a problem, not a note.
      run.stats.failed = run.stats.failed + 1
      run.stats.failed_titles[#run.stats.failed_titles + 1] = item.title
    end
  end
  -- Unconditionally (a no-op when nothing changed): a book set aside under a
  -- temporary name has a record pointing there even when no move finished,
  -- and losing that record would strand the book where no sync looks.
  self.storage:flushState()
end

-- D6: records of a tree that its complete walk no longer reached are reported,
-- never deleted.
--
-- Only trees whose walk AND every database query inside them were complete:
-- a cap, a failed listing or a page-limited database would otherwise look like
-- pages deleted in Notion. Excluded subtrees (D4) are not walked, so their
-- records are matched by id and by the excluded path prefixes the walk reports.
--
-- A record whose book is no longer on the device is dropped instead: there is
-- nothing left to report, and keeping it would report it forever.
function NotionSync:findOrphans(run)
  local orphans = {}
  for page_id, record in pairs(self.storage.pages) do
    local tree = record.root ~= nil and run.trees[id_key(record.root)]
    if tree and tree.complete and not run.seen[id_key(page_id)]
      and not tree.excluded_ids[id_key(page_id)] then
      local path = type(record.path) == "string" and record.path or ""
      local excluded = false
      for _, ex in ipairs(tree.excluded) do
        if path == ex.path .. ".epub" or path:sub(1, #ex.path + 1) == ex.path .. "/" then
          excluded = true
          break
        end
      end
      if not excluded then
        if path ~= "" and util.pathExists(self.storage:absolutePath(path)) then
          orphans[#orphans + 1] = path
        else
          self.storage:forget(page_id)
        end
      end
    end
  end
  table.sort(orphans)
  for _, path in ipairs(orphans) do
    logger.info("NotionSync: no longer in Notion, kept on device:", path)
    run.stats.orphans[#run.stats.orphans + 1] = path:match "[^/]+$"
  end
end

-- The body every database goes through, whether selected directly or found in a
-- page tree. `dir` is its folder relative to save_dir. Rows are named exactly as
-- they always were (D7), and their own subpages are not followed (D5).
-- `root` is the owning tree's id, nil for a directly selected database.
function NotionSync:syncDatabase(run, database, dir, root)
  local opts, stats = run.opts, run.stats

  if not self:tick(self:progressText(run.index, run.count, 0, 0,
    database.name, _ "Querying database..."), false) then
    stats.cancelled = true
    return
  end

  -- Follows every cursor page. Previously only the first 20 pages of a
  -- database existed as far as the plugin was concerned, with no indication
  -- that anything had been left behind.
  -- opts.max_pages (the debug single-page sync) must also bound the FETCH, not
  -- just trim afterwards: paging through 200 pages to then use one defeats the
  -- point of a debug path that is supposed to take seconds.
  local fetch_limit = opts.max_pages or self.max_pages_per_database
  local ok_query, pages, query_truncated =
    self.api:getAllPages(database.id, fetch_limit)

  if not ok_query and not self.sync_alive then
    -- A dismiss during a retry wait makes the query fail: the user cancelled,
    -- the database did not fail.
    stats.cancelled = true
    return
  end
  -- A tree is checked for orphans only if every database in it was read in
  -- full; a missing row would otherwise be reported as deleted.
  local tree = root ~= nil and run.trees[id_key(root)]
  if not ok_query then
    -- A whole database dropping out is counted, not merely logged.
    logger.warn("NotionSync: query failed for", database.name, tostring(pages))
    stats.failed = stats.failed + 1
    stats.failed_titles[#stats.failed_titles + 1] = database.name
    run.partial[id_key(database.id)] = true
    if tree then tree.complete = false end
    return
  end
  if query_truncated then
    stats.page_limited = stats.page_limited + 1
    run.partial[id_key(database.id)] = true
    if tree then tree.complete = false end
  end
  for _, page in ipairs(pages) do
    if page.id ~= nil then run.seen[id_key(page.id)] = true end
  end

  local page_count = #pages
  if opts.max_pages and opts.max_pages < page_count then
    page_count = opts.max_pages
  end

  -- Filenames are resolved for the whole database up front so that two pages
  -- whose titles sanitise to the same stem both get an id suffix, rather than
  -- whichever happened to be processed second silently overwriting the first.
  local titles = {}
  for i = 1, page_count do
    titles[i] = self.api:getPageTitle(pages[i])
  end
  local entries = {}
  for i = 1, page_count do
    entries[i] = { id = pages[i].id, title = titles[i] }
  end
  local filenames = self.storage:resolveFilenames(entries, ".epub")

  -- A row renamed in Notion, or a tree database whose folder moved, takes its
  -- book along (Phase 5). Rows an earlier source claimed are not this
  -- database's to move (D8).
  local wanted = {}
  for i = 1, page_count do
    local id = pages[i].id
    if id ~= nil and filenames[id] and not run.claimed[id_key(id)] then
      wanted[#wanted + 1] = {
        id = id,
        title = titles[i],
        to = self.storage:relativePath(filenames[id], dir),
      }
    end
  end
  self:relocate(run, wanted)

  for page_index = 1, page_count do
    local page = pages[page_index]
    local title = titles[page_index]
    -- Fallback covers a page with no id, which resolveFilenames cannot key.
    local filename = filenames[page.id]
      or self.storage:sanitizeFilename(title, ".epub")

    if not self:tick(self:progressText(run.index, run.count,
      page_index, page_count, title, ""), false) then
      stats.cancelled = true
      break
    end

    if page.id ~= nil and run.blocked[id_key(page.id)] then
      logger.info("NotionSync: not building, its book could not move:", tostring(title))
      self:claim(run, page.id, title)
    elseif page.id == nil or self:claim(run, page.id, title) then
      self:guardedSyncOnePage(run, {
        page = page,
        title = title,
        filename = filename,
        dir = dir,
        root = root,
        author = database.name,
        page_index = page_index,
        page_count = page_count,
      })
    end
  end

  -- Flushed per database rather than per page or only at the end: a sync that
  -- dies mid-run then loses at most one database's records instead of all of
  -- them, without writing to flash on every single page.
  self.storage:flushState()
end

-- The pcall sits INSIDE the page loop, so a page that throws costs one page.
function NotionSync:guardedSyncOnePage(run, ctx)
  ctx.image_manager = run.image_manager
  ctx.stats = run.stats
  ctx.opts = run.opts
  ctx.source_index = run.index
  ctx.source_count = run.count

  local ok_page, err = pcall(function() self:syncOnePage(ctx) end)
  if not ok_page then
    logger.err("NotionSync: error syncing", ctx.title, err)
    run.stats.failed = run.stats.failed + 1
    run.stats.failed_titles[#run.stats.failed_titles + 1] = ctx.title
  end
end

-- Everything a walk left out goes in the summary: never silent.
local function note_walk(stats, source, meta)
  local limits = {}
  if meta.truncated then limits[#limits + 1] = _ "request limit" end
  if meta.node_capped then limits[#limits + 1] = _ "page limit" end
  if meta.depth_capped then limits[#limits + 1] = _ "depth limit" end
  if meta.path_capped then limits[#limits + 1] = _ "path length limit" end
  if #limits > 0 then
    stats.tree_limited[#stats.tree_limited + 1] =
      T(_ "%1 (%2)", source.name, table.concat(limits, ", "))
  end

  -- A failed listing costs that page and its subtree: content that exists in
  -- Notion and is not on the device, so a failure rather than a note.
  for i = 1, #meta.errors do
    stats.failed = stats.failed + 1
    stats.failed_titles[#stats.failed_titles + 1] = meta.errors[i].title
  end

  stats.excluded = stats.excluded + #meta.excluded
end

-- One selected page tree: walk it, then sync what the walk found (PLAN.md
-- section 4). Walking first gives the progress text a real total.
function NotionSync:syncTree(run, source)
  local stats, opts = run.stats, run.opts

  local nodes, meta = NotionPageTree.walk(self.api, self.storage, source.id, {
    excluded = source.excluded,
    should_abort = function() return self:abortRequested() end,
    progress = function(requests)
      self:tick(self:progressText(run.index, run.count, 0, 0, source.name,
        T(_ "Discovering pages (%1)", requests)), false)
    end,
  })

  -- The walk checks should_abort only between requests, so a dismiss during a
  -- retry wait inside one shows up as a failed request instead. Either way the
  -- user cancelled; nothing here failed.
  if meta.aborted or not self.sync_alive then
    stats.cancelled = true
    return
  end
  if not nodes then
    logger.warn("NotionSync: page tree unavailable:", source.name, tostring(meta.fatal))
    stats.failed = stats.failed + 1
    stats.failed_titles[#stats.failed_titles + 1] = source.name
    return
  end

  -- A tree reached entirely by earlier sources (the same root selected twice,
  -- or a root inside an earlier tree) writes nothing. That is a D8 duplicate,
  -- not a folder clash, and it must not take a top-level folder name either.
  local fresh = false
  for _, node in ipairs(nodes) do
    if not run.claimed[id_key(node.id)] then
      fresh = true
      break
    end
  end
  if not fresh then
    for _, node in ipairs(nodes) do self:claim(run, node.id, node.title) end
    return
  end

  -- The root folder is unprefixed at the top of save_dir, beside the folders of
  -- directly selected databases (and other trees' roots). Sharing one would mix
  -- two sources' books in one folder, and the first sync of the second would
  -- adopt or overwrite the first's files, so the later source is not synced.
  local root_dir = nodes[1].dir
  local holder = run.top_dirs[root_dir:lower()]
  if holder then
    logger.warn("NotionSync: folder", root_dir, "already used by", holder,
      "-- not syncing", source.name)
    stats.failed = stats.failed + 1
    stats.clashes[#stats.clashes + 1] = { name = source.name, dir = root_dir, holder = holder }
    return
  end
  run.top_dirs[root_dir:lower()] = source.name

  note_walk(stats, source, meta)

  -- Notion's form of the root id (see PageTree.walk), not the setting's, so the
  -- records of one tree carry one root however it was selected.
  local root_id = nodes[1].id

  -- The orphan check's view of this tree. A capped, failed or aborted walk
  -- must not report anything (meta.complete); syncDatabase clears `complete`
  -- if a database inside was not read in full.
  local excluded_ids = {}
  for id, on in pairs(source.excluded or {}) do
    if on == true then excluded_ids[id_key(id)] = true end
  end
  run.trees[id_key(root_id)] = {
    complete = meta.complete,
    excluded = meta.excluded,
    excluded_ids = excluded_ids,
  }
  for _, node in ipairs(nodes) do
    run.seen[id_key(node.id)] = true
    -- A database in this tree that an earlier source claimed (D8) and could
    -- not read in full leaves its missing rows unseen, which is not deletion.
    if node.kind == "database" and run.partial[id_key(node.id)] then
      run.trees[id_key(root_id)].complete = false
    end
  end

  -- Claimed up front, so references are built only to children this tree will
  -- actually sync. A child claimed earlier (D8) renders as a placeholder.
  local kept = {}
  for _, node in ipairs(nodes) do
    if self:claim(run, node.id, node.title) then kept[#kept + 1] = node end
  end
  local references = NotionPageTree.references(kept)
  local author = nodes[1].title

  -- D14: the pages under a bundled page are chapters of its book, built with
  -- it; databases among them stay folders (D16).
  local bundles, member_of = NotionBundle.plan(kept, source.bundled)
  local function is_chapter(node)
    return member_of[node.id] ~= nil and member_of[node.id].head ~= node
  end

  -- Every page whose book is elsewhere moves before anything is built, as one
  -- batch, because a reorder is a set of renames that only make sense together
  -- (two siblings swapping names). Database rows move with their database.
  -- A chapter has no book of its own, so its old one stays where it is (D17).
  local wanted = {}
  for _, node in ipairs(kept) do
    if node.kind == "page" and not is_chapter(node) then
      wanted[#wanted + 1] = {
        id = node.id,
        title = node.title,
        to = self.storage:relativePath(node.filename, node.dir),
      }
    end
  end
  self:relocate(run, wanted)

  local node_count = #kept
  if opts.max_pages and opts.max_pages < node_count then
    node_count = opts.max_pages
  end

  for node_index = 1, node_count do
    local node = kept[node_index]
    -- A chapter is built with its book, when the loop reaches the head.
    if not is_chapter(node) then
      if not self:tick(self:progressText(run.index, run.count,
        node_index, node_count, node.title, ""), false) then
        stats.cancelled = true
        break
      end

      local book = member_of[node.id]
      if run.blocked[id_key(node.id)] then
        logger.info("NotionSync: not building, its book could not move:", tostring(node.title))
      elseif node.kind == "page" and self:bookAtRisk(node, book, meta, source.bundled) then
        logger.warn("NotionSync: page tree incomplete, not rebuilding the book of", tostring(node.title))
        stats.book_kept[#stats.book_kept + 1] = node.title
      elseif node.kind == "database" then
        self:syncDatabase(run, { id = node.id, name = node.title }, node.dir, root_id)
      else
        self:guardedSyncOnePage(run, {
          -- The walk keeps only what change detection needs, not the page JSON.
          page = { id = node.id, last_edited_time = node.last_edited },
          title = node.title,
          filename = node.filename,
          dir = node.dir,
          root = root_id,
          author = author,
          references = not book and references[node.id] or nil,
          bundle = book,
          db_references = book and NotionBundle.databaseReferences(book, references) or nil,
          page_index = node_index,
          page_count = node_count,
        })
      end

      if stats.cancelled then break end
    end
  end

  -- Not for the debug sync, which looks at one page (as findOrphans).
  if not stats.cancelled and not opts.max_pages then self:noteSuperseded(stats, bundles) end
end

-- Whether building this page now could take chapters out of an existing book
-- only because the walk did not see them. A walk drops a page whose listing
-- failed, with its subtree (pagetree.lua), so after a transient error a book
-- would be rebuilt without that chapter -- and D20 would then map the saved
-- positions of the chapter after it onto the gap, and back onto the wrong
-- chapter when the missing one returned. The book on the device is kept as it
-- is until a complete walk.
--
-- Only an existing book (its record has `chapters`) is protected, and only
-- when the walk was incomplete: after a failed listing, a request budget run
-- out or an abort, always; after a cap (depth, nodes, path length), which is
-- the same every sync, only if a chapter it has would go missing. A page whose
-- book was turned off in the picker is the user's choice and is not held back.
function NotionSync:bookAtRisk(node, book, meta, bundled)
  if meta.complete then return false end
  local record = self.storage.pages[node.id]
  if not (record and type(record.chapters) == "table") then return false end
  if #meta.errors > 0 or meta.truncated or meta.aborted then return true end
  if not book then return in_set(bundled, node.id) end
  local planned = {}
  for _, chapter in ipairs(book.chapters) do planned[id_key(chapter.id)] = true end
  for _, id in ipairs(record.chapters) do
    if not planned[id_key(id)] then return true end
  end
  return false
end

-- D17: a bundled page's own per-page book, from before it was bundled, stays
-- where it is and keeps its record, so turning bundle mode off reuses it. It
-- is no longer updated, so it is reported each sync while it is there (the
-- D12 pattern), and its record goes once the book itself has gone.
--
-- Only once the book on the device holds the page: a book whose first build
-- failed, or that waits for the reader to close it, replaces nothing yet.
function NotionSync:noteSuperseded(stats, bundles)
  for _, bundle in ipairs(bundles) do
    local book = self.storage:relativePath(bundle.head.filename, bundle.head.dir)
    local head = self.storage.pages[bundle.head.id]
    local in_book = {}
    if head and type(head.chapters) == "table" and head.path == book
      and util.pathExists(self.storage:absolutePath(book)) then
      for _, id in ipairs(head.chapters) do in_book[id_key(id)] = true end
    end
    for index = 2, #bundle.chapters do
      local id = bundle.chapters[index].id
      local record = in_book[id_key(id)] and self.storage.pages[id]
      local path = record and record.path
      if type(path) == "string" and path:find("/", 1, true) and path ~= book then
        if util.pathExists(self.storage:absolutePath(path)) then
          logger.info("NotionSync: per-page book now in", book, "-- kept on device:", path)
          stats.superseded[#stats.superseded + 1] = path:match "[^/]+$"
        else
          self.storage:forget(id)
        end
      end
    end
  end
end

-- ctx: page ({ id, last_edited_time, url }), title, filename, dir (relative to
-- save_dir), root (owning tree id or nil), author, references (page trees
-- only, see xhtml.newContext), plus progress counters and the run's stats.
-- A bundled page (ctx.bundle) builds its whole book instead: syncBundle.
function NotionSync:syncOnePage(ctx)
  if ctx.bundle then return self:syncBundle(ctx) end
  local page, title = ctx.page, ctx.title
  local stats = ctx.stats

  local last_edited = page.last_edited_time
  -- What this page says about its children, so a parent whose children were
  -- renamed or reordered is rebuilt even though its own timestamp is not.
  local refs = NotionPageTree.signature(ctx.references)
  local should_sync, reason = self.storage:shouldSync(
    page.id, last_edited, ctx.filename, ctx.dir, refs)

  if not should_sync then
    stats.unchanged = stats.unchanged + 1
    local record = self.storage.pages[page.id]
    -- A record migrated from the old format has no known edit time. Stamp the
    -- current one now, or it would stay unknown forever and an edit would never
    -- be detected.
    --
    -- A page moved to another tree (or between a tree and a selected database)
    -- keeps its timestamp, so it reads as unchanged; its owner must still be
    -- updated, or the orphan check would judge it by the tree it left.
    if reason == "adopted" or (record and record.root ~= ctx.root) then
      self.storage:recordSynced(page.id, last_edited, ctx.filename, ctx.dir, ctx.root, refs)
    end
    return
  end

  local is_update = reason == "edited" or reason == "relinked" or reason == "recheck"
  -- D22: taken before the first request, so a slow fetch cannot hide an edit
  -- made in the page's edit minute.
  local fetch_started = os.time()

  local function detail(text)
    return self:progressText(ctx.source_index, ctx.source_count,
      ctx.page_index, ctx.page_count, title, text)
  end

  -- Cancellation is checked inside the fetch too: a single page can make dozens
  -- of requests and would otherwise be uninterruptible for its whole duration.
  local blocks, tree_meta = NotionBlockTree.fetchPage(self.api, page.id, {
    max_depth = self.max_depth,
    request_budget = self.request_budget,
    should_abort = function() return not self.sync_alive end,
    progress = function(requests)
      self:tick(detail(T(_ "Fetching blocks (%1)", requests)), false)
    end,
  })

  -- A dismiss during a retry wait fails the request that was waiting; that is a
  -- cancellation, not a page failure.
  if not blocks and not self.sync_alive then
    stats.cancelled = true
    return
  end
  if not blocks then
    -- A failed root fetch means the page's content is unavailable. Writing a
    -- title-only EPUB and recording it as synced would freeze that emptiness in
    -- place permanently, so this is a failure and will be retried next sync.
    logger.warn("NotionSync: no blocks for", page.id, tostring(tree_meta.fatal))
    stats.failed = stats.failed + 1
    stats.failed_titles[#stats.failed_titles + 1] = title
    return
  end

  if tree_meta.aborted then
    stats.cancelled = true
    return
  end
  if tree_meta.truncated then stats.truncated = stats.truncated + 1 end
  if #tree_meta.errors > 0 then stats.partial = stats.partial + 1 end

  local image_urls = NotionXhtml.collectImageURLs(blocks)
  local image_index = 0

  local build_ok, build_err, build_info = NotionEpub:build {
    title = title,
    author = ctx.author,
    date = page.last_edited_time,
    page_id = page.id,
    source = page.url,
    output_path = self.storage:getOutputPath(ctx.filename, ctx.dir),
    image_urls = image_urls,
    fetch_image = function(url) return ctx.image_manager:fetch(url) end,
    on_progress = function()
      image_index = image_index + 1
      return self:tick(detail(T(_ "Image %1/%2", image_index, #image_urls)), false)
    end,
    render = function(image_map)
      local doc, render_ctx = NotionXhtml.renderPage {
        title = title,
        blocks = blocks,
        image_map = image_map,
        references = ctx.references,
      }
      if ctx.opts.dump_xhtml then
        self:writeDebugFile("notionsync-debug.xhtml", doc)
        self:writeDebugFile("notionsync-debug-blocks.txt",
          self:describeBlocks(blocks, image_map))
      end
      return doc, render_ctx
    end,
  }

  if build_info and build_info.render_ctx then
    for btype, count in pairs(build_info.render_ctx.unsupported or {}) do
      stats.unsupported[btype] = (stats.unsupported[btype] or 0) + count
    end
  end

  if build_ok then
    -- Recorded only after the archive was written AND verified.
    self.storage:recordSynced(page.id, last_edited, ctx.filename, ctx.dir, ctx.root, refs, nil,
      self.storage.needsRecheck(last_edited, fetch_started))
    if is_update then
      stats.updated = stats.updated + 1
    else
      stats.new = stats.new + 1
    end
  elseif build_err == "cancelled" then
    stats.cancelled = true
  else
    logger.warn("NotionSync: build failed for", title, tostring(build_err))
    stats.failed = stats.failed + 1
    stats.failed_titles[#stats.failed_titles + 1] = title
  end
end

-- The EPUB writer for a bundle: a seam, so the sync's handling of a book can be
-- tested by driving the chapters' callbacks without writing an archive.
function NotionSync:writeBook(opts)
  return NotionEpub:buildBook(opts)
end

-- Whether two paths name the same file, as relocate.lua decides it: resolved,
-- and folded for FAT32.
local function same_file(a, b)
  local function canonical(path) return (ffiUtil.realpath(path) or path):lower() end
  return a:lower() == b:lower() or canonical(a) == canonical(b)
end

-- One book for a bundled page and every page under it (Phase 7, D14-D21).
--
-- ctx is syncOnePage's, for the head page, plus ctx.bundle (NotionBundle.plan)
-- and ctx.db_references (its chapters' references to databases, D16).
--
-- The book's record is the head's own: same id, same path (D15), and in
-- `refs` the bundle's signature instead of D11's, so shouldSync decides as it
-- does for a page. Any member edited, added, removed, renamed or reordered
-- rebuilds the whole book; nothing changed costs nothing beyond the walk.
function NotionSync:syncBundle(ctx)
  local bundle, stats = ctx.bundle, ctx.stats
  local head = bundle.head
  local signature = NotionBundle.signature(bundle, ctx.db_references)
  local ids = NotionBundle.chapterIds(bundle)

  local record = self.storage.pages[head.id]
  local should_sync, reason = self.storage:shouldSync(
    head.id, head.last_edited, ctx.filename, ctx.dir, signature)
  if not should_sync then
    stats.unchanged = stats.unchanged + 1
    if reason == "adopted" or (record and record.root ~= ctx.root) then
      self.storage:recordSynced(head.id, head.last_edited, ctx.filename, ctx.dir, ctx.root,
        signature, ids)
    end
    return
  end

  local output_path = self.storage:getOutputPath(ctx.filename, ctx.dir)
  -- D20: the reader holds an open book's settings in memory and writes them
  -- back on closing, which would undo the positions moved below. Rebuilt
  -- once it is closed.
  local open = self:openDocument()
  if open and same_file(open, output_path) then
    logger.info("NotionSync: book open in the reader, not rebuilding:", output_path)
    stats.rebuild_deferred[#stats.rebuild_deferred + 1] = ctx.title
    return
  end

  -- The chapters the book on the device has now, for D20. A book written as
  -- one page is chapter 1 of its own (its xpointers carry no index).
  local old_ids
  if record and (reason == "edited" or reason == "relinked") then
    old_ids = type(record.chapters) == "table" and record.chapters or { head.id }
  end

  local links = NotionBundle.links(bundle)
  local count = #bundle.chapters
  -- D22: before the first chapter's request, so every chapter is fetched
  -- after it.
  local fetch_started = os.time()
  local remaining = NotionBundle.REQUEST_BUDGET
  local failed_ids = {}
  local chapter_index, image_index = 0, 0

  local function detail(text)
    return self:progressText(ctx.source_index, ctx.source_count,
      ctx.page_index, ctx.page_count, ctx.title, text)
  end

  local chapters = {}
  for index, chapter in ipairs(bundle.chapters) do
    -- Per chapter, and dropped once the chapter is written: peak memory is
    -- one chapter's blocks.
    local loaded = {}
    chapters[index] = {
      id = chapter.file:gsub("%.xhtml$", ""),
      file = chapter.file,
      title = chapter.title,
      level = chapter.level,
      load = function()
        chapter_index = index
        if not self:tick(detail(T(_ "Chapter %1/%2", index, count)), false) then
          return nil, "cancelled"
        end
        -- D21: the book's own budget, on top of each chapter's.
        if remaining <= 0 then
          stats.book_limited = stats.book_limited + 1
          loaded.notice = _ "Not fetched: this book reached its request limit."
          return {}
        end
        local blocks, meta = NotionBlockTree.fetchPage(self.api, chapter.id, {
          max_depth = self.max_depth,
          request_budget = math.min(self.request_budget, remaining),
          should_abort = function() return not self.sync_alive end,
          progress = function(requests)
            self:tick(detail(T(_ "Chapter %1/%2 (%3)", chapter_index, count, requests)), false)
          end,
        })
        remaining = remaining - (meta.requests or 0)
        if meta.aborted or (not blocks and not self.sync_alive) then
          return nil, "cancelled"
        end
        if not blocks then
          -- D21: the book's budget ran out inside this chapter's own listing.
          -- That is the book limit, recorded as built, not a failure: a
          -- failure would rebuild the book every sync and run out again.
          if meta.truncated and remaining <= 0 then
            stats.book_limited = stats.book_limited + 1
            loaded.notice = _ "Not fetched: this book reached its request limit."
            return {}
          end
          -- D19: a visible placeholder, a failure in the summary, and a
          -- record the next sync will not match, so the book is rebuilt.
          logger.warn("NotionSync: no blocks for chapter", tostring(chapter.id), tostring(meta.fatal))
          failed_ids[#failed_ids + 1] = chapter.id
          stats.failed = stats.failed + 1
          stats.failed_titles[#stats.failed_titles + 1] = chapter.title
          loaded.notice = T(_ "This page could not be fetched (%1). It will be retried on the next sync.",
            tostring(meta.fatal))
          return {}
        end
        if meta.truncated then stats.truncated = stats.truncated + 1 end
        if #meta.errors > 0 then stats.partial = stats.partial + 1 end
        loaded.blocks = blocks
        return NotionXhtml.collectImageURLs(blocks)
      end,
      render = function(image_map)
        local doc, render_ctx = NotionXhtml.renderPage {
          title = chapter.title,
          blocks = loaded.blocks or {},
          image_map = image_map,
          references = (ctx.db_references or {})[chapter.id],
          links = links,
          notice = loaded.notice,
        }
        -- The debug sync dumps what it builds; for a book, its first chapter.
        if index == 1 and ctx.opts and ctx.opts.dump_xhtml then
          self:writeDebugFile("notionsync-debug.xhtml", doc)
          self:writeDebugFile("notionsync-debug-blocks.txt",
            self:describeBlocks(loaded.blocks or {}, image_map))
        end
        loaded.blocks = nil
        for btype, n in pairs(render_ctx.unsupported or {}) do
          stats.unsupported[btype] = (stats.unsupported[btype] or 0) + n
        end
        return doc, render_ctx
      end,
    }
  end

  local ok, err = self:writeBook {
    title = ctx.title,
    author = ctx.author,
    date = head.last_edited,
    page_id = head.id,
    output_path = output_path,
    chapters = chapters,
    fetch_image = function(url) return ctx.image_manager:fetch(url) end,
    on_progress = function()
      image_index = image_index + 1
      return self:tick(detail(T(_ "Chapter %1/%2, image %3", chapter_index, count, image_index)), false)
    end,
  }

  if ok then
    -- Recorded only after the archive was written AND verified.
    local edits = {}
    for _, chapter in ipairs(bundle.chapters) do
      if chapter.last_edited ~= nil then edits[#edits + 1] = chapter.last_edited end
    end
    self.storage:recordSynced(head.id, head.last_edited, ctx.filename, ctx.dir, ctx.root,
      NotionBundle.markFailed(signature, failed_ids), ids,
      self.storage.needsRecheck(edits, fetch_started))
    if reason == "edited" or reason == "relinked" or reason == "recheck" then
      stats.updated = stats.updated + 1
    else
      stats.new = stats.new + 1
    end
    if old_ids then
      -- KOReader's own data: a failure here must not cost the sync.
      local remapped, changed_or_err, unmapped = pcall(NotionBundle.remapSidecar,
        output_path, old_ids, ids)
      if remapped then
        stats.unmapped = stats.unmapped + (unmapped or 0)
      else
        -- The record already holds the new chapter order, so no later sync
        -- can retry this: the user must hear about it.
        logger.warn("NotionSync: could not move saved positions for", output_path, tostring(changed_or_err))
        stats.remap_failed[#stats.remap_failed + 1] = ctx.title
      end
    end
  elseif err == "cancelled" then
    stats.cancelled = true
  else
    logger.warn("NotionSync: book build failed for", ctx.title, tostring(err))
    stats.failed = stats.failed + 1
    stats.failed_titles[#stats.failed_titles + 1] = ctx.title
  end
end

-- At most three names, then a count, so one bad run cannot push the rest of
-- the report off the screen.
local function abbreviated(names)
  local shown = {}
  for i = 1, math.min(3, #names) do
    shown[i] = names[i]
  end
  local suffix = #names > 3 and T(_ ", +%1 more", #names - 3) or ""
  return table.concat(shown, ", ") .. suffix
end

function NotionSync:showSyncReport(stats, image_manager)
  local lines = {}

  -- The headline must reflect reality: reporting "complete" while pages failed is
  -- how content loss went unnoticed before.
  if stats.cancelled then
    lines[#lines + 1] = _ "Sync cancelled"
  elseif stats.failed > 0 then
    lines[#lines + 1] = T(_ "Sync finished with %1 problem(s)", stats.failed)
  else
    lines[#lines + 1] = _ "Sync complete!"
  end

  lines[#lines + 1] = T(_ "New: %1   Updated: %2   Unchanged: %3",
    stats.new, stats.updated, stats.unchanged)

  -- An error that escaped the per-page guard aborted the run; say so rather than
  -- letting the counts imply the sync simply finished early.
  if stats.fatal then
    lines[#lines + 1] = T(_ "Stopped by an error: %1", stats.fatal)
  end

  if stats.failed > 0 and #stats.failed_titles > 0 then
    lines[#lines + 1] = T(_ "Failed: %1", abbreviated(stats.failed_titles))
  end
  -- Counted in stats.failed: a whole tree that did not sync.
  for i = 1, #stats.clashes do
    local clash = stats.clashes[i]
    lines[#lines + 1] = T(_ "Not synced: %1 (folder %2 is already used by %3)",
      clash.name, clash.dir, clash.holder)
  end

  local img = image_manager:getStats()
  if img.downloaded > 0 or img.failed > 0 or img.skipped_too_large > 0 then
    lines[#lines + 1] = T(_ "Images: %1 embedded, %2 failed", img.downloaded, img.failed)
    if img.skipped_too_large > 0 then
      lines[#lines + 1] = T(_ "%1 image(s) too large, skipped", img.skipped_too_large)
    end
  end

  -- Content that exists in Notion but was not retrieved must be reported: the
  -- page would otherwise look complete.
  if stats.truncated > 0 then
    lines[#lines + 1] = T(_ "%1 page(s) hit the request limit", stats.truncated)
  end
  if stats.partial > 0 then
    lines[#lines + 1] = T(_ "%1 page(s) had nested content unavailable", stats.partial)
  end
  if stats.page_limited > 0 then
    lines[#lines + 1] = T(_ "%1 database(s) hit the page limit", stats.page_limited)
  end
  if #stats.tree_limited > 0 then
    lines[#lines + 1] = T(_ "Page tree incomplete: %1", abbreviated(stats.tree_limited))
  end
  if #stats.duplicates > 0 then
    lines[#lines + 1] = T(_ "Reached twice, synced once: %1", abbreviated(stats.duplicates))
  end
  if stats.excluded > 0 then
    lines[#lines + 1] = T(_ "%1 subpage(s) excluded", stats.excluded)
  end
  -- Phase 5. Reading progress went with every moved book, so this is a note.
  if stats.moved > 0 then
    lines[#lines + 1] = T(_ "%1 book(s) renamed or moved", stats.moved)
  end
  if #stats.deferred > 0 then
    lines[#lines + 1] = T(_ "Renamed once closed: %1", abbreviated(stats.deferred))
  end
  -- D6: reported, never deleted. Deleting the file makes the line go away.
  if #stats.orphans > 0 then
    lines[#lines + 1] = T(_ "%1 page(s) no longer in Notion, kept on device: %2",
      #stats.orphans, abbreviated(stats.orphans))
  end
  -- Phase 7. Read with `or`: a stats table built elsewhere may predate them.
  local superseded = stats.superseded or {}
  if #superseded > 0 then
    lines[#lines + 1] = T(_ "%1 per-page book(s) replaced by a book, kept on device: %2",
      #superseded, abbreviated(superseded))
  end
  local deferred_builds = stats.rebuild_deferred or {}
  if #deferred_builds > 0 then
    lines[#lines + 1] = T(_ "Rebuilt once closed: %1", abbreviated(deferred_builds))
  end
  if (stats.book_limited or 0) > 0 then
    lines[#lines + 1] = T(_ "%1 chapter(s) not fetched: book request limit", stats.book_limited)
  end
  if (stats.unmapped or 0) > 0 then
    lines[#lines + 1] = T(_ "%1 saved position(s) were in a removed chapter, left as they are",
      stats.unmapped)
  end
  local remap_failed = stats.remap_failed or {}
  if #remap_failed > 0 then
    lines[#lines + 1] = T(_ "Saved positions not moved: %1 (see crash.log)", abbreviated(remap_failed))
  end
  local book_kept = stats.book_kept or {}
  if #book_kept > 0 then
    lines[#lines + 1] = T(_ "Not rebuilt, page tree incomplete: %1", abbreviated(book_kept))
  end

  local unsupported = {}
  for btype, count in pairs(stats.unsupported) do
    unsupported[#unsupported + 1] = string.format("%s (%d)", btype, count)
  end
  if #unsupported > 0 then
    table.sort(unsupported)
    lines[#lines + 1] = _ "Unsupported blocks: " .. table.concat(unsupported, ", ")
  end

  -- Bad news must not disappear before it can be read.
  --
  -- Written as a statement, NOT as `cond and nil or 5`: that idiom always yields
  -- 5, because `and nil` is falsy and falls through to the `or`. This shipped
  -- broken twice, so the timeout now has a test.
  local timeout = 5
  if stats.failed > 0 or stats.cancelled or #remap_failed > 0 then
    timeout = nil
  end

  UIManager:show(InfoMessage:new {
    text = table.concat(lines, "\n"),
    timeout = timeout,
  })
end

return NotionSync

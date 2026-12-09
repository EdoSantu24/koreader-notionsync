# Notion API and KOReader facts (verified)

Measured, not assumed. Each entry says how and when it was established, so a
later change in Notion's behaviour can be re-checked the same way. Notion-Version
`2022-06-28` unless stated.

## Timestamps (2026-12-08, throwaway pages under a shared page, edits 70 s apart)

`last_edited_time` is **rounded down to the minute**.

| Action | Child page's own `last_edited_time` | `child_page` block in parent | Parent page's `last_edited_time` |
| --- | --- | --- | --- |
| Append content to child | moves | **moves, same value** | unchanged |
| Rename child | moves | moves, new title | **unchanged** |
| Create a child under parent | - | new block | **moves** |
| Move an existing page into parent (`POST /v1/pages/{id}/move`, 2025-09-03) | **unchanged** | new block, old timestamp | **unchanged** (source parent unchanged too) |
| Trash a child | - | block disappears | **unchanged** |

A **drag-reorder in Notion's editor** (2026-12-09, Foundation's subpages 1.1
and 1.2 dragged to the end) behaves differently from the API move above: the
dragged pages' own `last_edited_time` moved, and so did the parent's; the
siblings that only shifted position kept theirs. So a reorder can rename *and*
rebuild a dragged page, which is why `relocate.lua` moves books before
`shouldSync` runs: the rebuild then lands on the moved file and its sidecar.

Consequences:

- **A child's timestamp comes free with its parent's children listing.** The
  `child_page` block carries the page's own `last_edited_time`, so change
  detection needs no `GET /v1/pages/{id}`.
- **A parent's timestamp does not reflect its child list.** Renames, moves and
  deletions leave it untouched, so a tree must be walked every sync; the walk
  cannot be skipped for an "unchanged" parent.
- **A moved page keeps its timestamp.** A move is detectable only by the page
  appearing at a different path, never by `last_edited_time`.
- **Minute rounding** means an edit made in the same minute as a sync's
  snapshot is not detected until the page is edited again. This applies to the
  existing database sync as well.

## Search (2026-12-08)

`POST /v1/search` with `filter: { property: "object", value: "page" }`: 107
pages in 2 requests (85 database rows, 20 with a page parent, 2 with a
workspace parent). Descendants of a shared page are returned. Keeping pages whose
parent is neither a database nor another returned page leaves exactly the 2
workspace-level roots. No `block_id` parents occurred in this workspace.

## Tree walk cost (2026-12-08, real knowledge base)

Walking via top-level `GET /v1/blocks/{id}/children`, following only
`child_page` and `child_database`: 10 pages, 8 databases, depth 2, **14
requests** (long pages paginate). Every page with any content reports
`has_children = true`, so skipping "childless" pages saves nothing in practice.

## Child databases (2026-12-08)

All 8 `child_database` block ids in the knowledge base are queryable with
`POST /v1/databases/{id}/query` under `2022-06-28`. No multi-source or linked
databases among them.

## KOReader v2026.07.1 (source at tag, 2026-12-08)

`DocSettings.updateLocation(doc_path, new_doc_path, copy)`,
`ReadHistory:updateItem(file, new_filepath)` /
`updateItemsByPath(old, new)` and `ReadCollection:updateItem` /
`updateItemsByPath` all exist. The file manager's own rename/move
(`frontend/apps/filemanager/filemanager.lua:950-959`) calls `updateLocation`,
then `updateItem` for a file or `updateItemsByPath` for a folder, and also
`folder_shortcuts:updateItemsByPath` for folders.

Details relied on by `relocate.lua` (read at the tag, 2026-12-09):

- `DocSettings.updateLocation` is dot-called and file-only (no folder branch);
  it returns early without a sidecar, creates the destination sidecar folder,
  replaces an existing one (keeping `.old`), and skips a real move in `hash`
  mode (the hash is of the content, so it still matches).
- History and collections are keyed by **realpath**. `ReadHistory:updateItem`
  matches exactly and flushes itself. `ReadCollection:updateItem` realpaths the
  new path and throws if it does not exist yet, so it must run after the move.
- `FileManagerShortcuts:updateItemsByPath` gsubs with the old path as an
  unanchored Lua pattern. Its table is `G_reader_settings`'
  `folder_shortcuts` (read with a default, so shared), and it does not flush.
- The file manager moves with `/bin/mv`; KOReader removes empty folders with
  `lfs.rmdir` (`util.removePath`) or `os.remove`.

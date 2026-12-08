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

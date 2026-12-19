# Decisions

Append-only. Never edit or delete an entry: supersede it with a new one that
names what it replaces.

---

## 2026-12-08: Page-tree sync design (D1-D8)

Context: sync Notion page trees, not only databases. Full design in
`docs/PLAN.md`. Accepted as proposed.

- **D1. One EPUB per page, laid out as folders.** A page with children is a
  folder; a child database is a folder of its rows.
  Rejected: one book per tree with chapters (one edit rebuilds the whole tree;
  a large wiki becomes one unwieldy book). Kept as deferred "bundle mode".
  Reversal trigger: reading ordered sections across files proves painful, or
  working internal links become a requirement.
- **D2. Number prefixes from Notion's block order** (`01_`, width >= 2).
  Rejected: alphabetical (loses reading order). Cost: reordering renames files,
  so rename handling must ship before release.
  Reversal trigger: renames cause loss of reading progress that cannot be fixed.
- **D3. A parent's own content is `00_<Title>.epub` inside its folder.**
  Rejected: a sibling file beside the folder.
- **D4. Selection stores ticked roots plus *excluded* ids.**
  Rejected: storing included ids (later-added subpages would never sync).
- **D5. Database rows with child pages stay one EPUB per row.**
  Rejected: recursing into rows (unbounded; changes existing output).
- **D6. Pages deleted in Notion are reported, never deleted on device.**
  Rejected: auto-delete (destroys highlights and notes).
- **D7. Directly selected databases keep byte-identical paths.**
  Rejected: unified layout (would orphan every existing book).
- **D8. A page reachable twice in one run is synced once; first claim wins and
  the duplicate is reported.** Rejected: sync both (state is keyed by page id
  with one path; the record would flip between paths every run).

---

## 2026-12-09: Renames, moves and orphans (Phase 5, D9-D12)

Context: D2's cost (a reorder renames files) paid before release. Detail in
`docs/PLAN.md` Phase 5 and `notionsync.koplugin/relocate.lua`.

- **D9. Rename handling covers rows of directly selected databases too; the
  orphan report is tree-only.** Chosen by the maintainer. A renamed row used to
  leave its old book and `.sdr` behind; the same `syncDatabase` code now moves
  it. D7 is untouched: the paths produced are the same, the old book is carried
  to them instead of abandoned.
  Rejected: tree-only (leaves the same bug in databases); a database orphan
  report (records written before Phase 1 hold a bare filename and cannot be
  attributed to a database).
  Reversal trigger: a reason to report deleted rows of selected databases.
- **D10. Books move one file at a time, before anything is built; a cycle goes
  through a hidden temporary name; nothing is ever overwritten.** Each move is
  the file manager's sequence: rename, `DocSettings.updateLocation`, then
  `ReadHistory` / `ReadCollection:updateItem` by realpath. Folders a move
  empties are removed (`lfs.rmdir`, empty only), and a folder shortcut follows
  by exact match. A book open in the reader, or whose destination holds a file
  that is not moving, is not moved and not built that sync.
  Rejected: renaming whole folders (a folder's contents change in the same
  sync; the file manager's own folder move does not carry `dir`-location
  sidecars); `FileManagerShortcuts:updateItemsByPath` (treats the path as a Lua
  pattern, so `-` in a title breaks it).
  Reversal trigger: per-file moves prove too slow for a large tree.
- **D11. A page's sync record stores a signature of its `-> child`
  references; a change rebuilds it ("relinked").** Covers renamed, reordered,
  added, moved-in and deleted children, none of which moves the parent's
  timestamp. Records from before Phase 5 have none, so each parent is rebuilt
  once on upgrade.
  Rejected: rebuild only when a child moved (misses deletions and moves in);
  rebuild every parent every sync (wasteful).
- **D12. Orphans are found once per run, after every source, only for trees
  whose walk and every database query inside were complete.** Excluded
  subtrees match by id and by `meta.excluded` path prefix. A record whose book
  is already gone from the device is forgotten instead of reported.
  Rejected: per-tree checks during the run (a page moved to a later tree would
  be reported as deleted first).
  Known limit: an excluded subtree is not walked, so if an ancestor of it is
  renamed its old records no longer match the new prefix and are reported.

---

## 2026-12-19: Excluding subpages (Phase 6, D13)

Context: D4 stores ticked roots plus *excluded* ids; Phase 6 adds the picker
for them. Detail in `docs/PLAN.md` Phase 6.

- **D13. Exclusion drills down to any depth, opened by a narrow "Subpages ›"
  button on each ticked row; every level edits the root's one `excluded`
  set.** Chosen by the maintainer. Each level is one listing of the page's
  `child_page` / `child_database` blocks, in Notion's order; an excluded child
  and a database offer nothing to open. Ids are compared normalised
  everywhere, and the selection is copied until Save.
  Rejected: one level only (a deep subpage could be left out only with its
  whole branch); long-press to open (KOReader supports `hold_callback`, but
  nothing on screen would show the action exists).
  Reversal trigger: the button's share of the row truncates too many page
  names to be usable.

---

## 2026-12-19: Bundle mode (Phase 7, D14-D21)

Context: the deferred Phase 7 is revived by the maintainer. Design and
measurements are in `docs/PLAN.md` Phase 7, and KOReader facts in
`docs/notion-api-facts.md`. All eight proposals were accepted as made.

- **D14. Extends D1: any subtree can be opted in to one book.** It is stored
  as a `bundled` set (`{ [page id] = true }`) on the `selected_pages` entry
  beside `excluded`, and compared with `idKey`. It is toggled by a "One book"
  row at the top of each Subpages list. The outermost bundled page wins. D1
  still holds for everything not opted in, and such a tree syncs byte for
  byte as before.
  Rejected: whole root only (no way to bundle just Foundation); a global
  setting (every tree pays the rebuild cost).
  Reversal trigger: bundles prove confusing enough that per-root is all
  anyone uses.
- **D15. A bundle replaces its head page's own `00_` book, at the same
  path.** The head page is chapter 1, rendered as its per-page book is, so
  its position and highlights stay valid. Toggling never moves a book.
  Rejected: a file beside the folder (moves the head's book on every toggle,
  and shows two entries with one name).
  Reversal trigger: the book inside its folder proves hard to find.
- **D16. Databases inside a bundled subtree stay folders of per-row books
  (D5, D7).** A chapter refers to one by its path relative to the book's
  folder.
  Rejected: rows as chapters (the KB becomes a ~10.8 MB book rebuilt in
  ~4-5 min on any edit to any of 61 pages).
  Reversal trigger: a database small and static enough to read as chapters
  is wanted.
- **D17. Per-page books of bundled pages are left in place, their records
  kept, and reported each sync until deleted.** This is the D12 pattern:
  deleting them drops the line and their records. They are never reported as
  "no longer in Notion". Their reading position does not carry into the book.
  Rejected: left silently (stale books look live); moved aside to a hidden
  folder (hides books that hold highlights).
  Reversal trigger: the report line proves to be noise.
- **D18. In-book links, inside a bundle only, for targets that are chapters
  of the same book.** These are `child_page` references, `link_to_page`,
  page mentions, and inline links whose URL ends in a chapter's id. Other
  targets, and every per-page book, render as before.
  Rejected: without inline URLs; `child_page` only.
- **D19. A chapter whose page cannot be fetched becomes a visible
  placeholder.** The page counts as failed, and the record is marked so that
  the next sync rebuilds the book. A cancel or an archive error still fails
  the whole book and keeps the old one.
  Rejected: failing the whole book (one persistently failing page would block
  it forever).
- **D20. After a rebuild, the sidecar's xpointers are remapped by chapter
  id.** This covers `last_xpointer`, `annotations` (`page`, `pos0`, `pos1`),
  `handmade_toc` and `handmade_flow_points`, from `DocFragment[old]` to
  `DocFragment[new]`. Annotations in a removed chapter are left as they are
  and reported. A bundle open in the reader is not rebuilt that sync. KOReader
  keys positions by spine index and never notices a rebuilt file, so without
  this a chapter added earlier silently moves the reader into another chapter.
  Rejected: accept and document.
  Cost: the plugin depends on those KOReader sidecar fields (checked at
  v2026.07.1). In `hash` sidecar mode a rebuild orphans the sidecar anyway.
  Reversal trigger: KOReader changes those fields, or starts validating
  positions itself.
- **D21. A bundle has a budget of 400 requests on top of each chapter's own
  (`request_budget`).** Once it is spent, the remaining chapters are visible
  "not fetched" placeholders and the summary reports it. The book is recorded
  as built, as an over-budget page is today. The chapter count is bounded by
  the walk's 500-node cap.
  Rejected: no per-book budget.
  Reversal trigger: a real book needs more than 400 requests.
- **D22. A page fetched within 2 minutes after its edit time is fetched again
  on the next sync, once.** Notion rounds `last_edited_time` down to the
  minute (notion-api-facts.md), so an edit made after a sync read the page,
  in the same minute, leaves the timestamp unchanged and was never noticed.
  The record of a page (or bundle) whose content was fetched before
  `newest edit + 120 s` gets `recheck = true`, and `shouldSync` returns
  `true, "recheck"` for it. The rebuild records a fresh time, which settles
  it. The 120 s are the minute of rounding plus a minute of slack for the
  device clock. The time compared is taken before the fetch starts, so a
  slow fetch cannot hide the risk; a bundle rechecks if any member's edit
  time is in the window. A device clock more than 60 s behind the edit time
  is taken as wrong (an unset clock) and does not recheck, or every recent
  page would be rebuilt on every sync. Exact string comparison of timestamps
  (CLAUDE.md) is unchanged.
  Cost: a page synced right after editing it is rebuilt once more on the
  next sync, counted as updated (a bundle like Foundation: ~40 s once).
  Rejected: comparing a content hash to skip the second write (same
  requests, more code, one more record field).
  Reversal trigger: Notion returns timestamps with seconds.
- **D23. Mermaid diagrams stay code, labelled as a diagram.** Notion's API
  returns a Mermaid diagram only as a `code` block with language `mermaid`,
  and KOReader runs no JavaScript to draw it. The block renders as before,
  under a "Mermaid diagram (shown as code)" label.
  Rejected: rendering to a PNG during sync through an online renderer
  (mermaid.ink), opt-in or always on: it sends the diagram's text to a third
  party.
  Reversal trigger: a renderer that runs on the device, or the user opts in
  to an online one.

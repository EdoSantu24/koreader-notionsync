# Plan: sync page trees, not just databases

Status: **Phases 0-6 done.** **Phase 7 (bundle mode) done 2026-12-19** (D14-D21, PR #21). Pre-release fixes (D22-D23) done in code 2026-12-19, device check pending. D1-D8 accepted 2026-12-08 and recorded in `docs/DECISIONS.md`. Phase 0 results are in
`docs/notion-api-facts.md`.

## 1. Problem

The plugin syncs only database rows. The picker searches `/v1/search` with
`object = database` (`api.lua:190`), and every child page inside a synced page
renders as a `[sub-page: ...]` placeholder (`xhtml.lua:531`) because
`blocktree.lua` never recurses into `child_page` / `child_database`.

A wiki-shaped workspace is therefore unreachable. The motivating case is a
knowledge base whose root is a plain page holding 3 standalone pages ("Start
here", "Foundation" with its own ordered subpages, "Systems: map and reading
path") and 8 databases (Concepts, Systems, Questions, Sites, How-to, Work log,
Sources, Glossary). Today only the 8 databases could be synced, each as an
unrelated top-level folder, and the standalone pages not at all.

**Goal:** select a page and get its whole subtree on the device, with the
Notion hierarchy and reading order visible in KOReader's file browser, and
optionally leave parts of the subtree out.

## 2. Target result

```
notion_sync/
  Nordic_Solar_IT-OT_Knowledge_Base/          <- selected root page
    00_Nordic_Solar_IT-OT_Knowledge_Base.epub <- the root page's own content
    01_Start_here.epub                        <- leaf page: a file
    02_Foundation/                            <- page with children: a folder
      00_Foundation.epub
      01_1.1_The_fleet_and_its_people.epub
      02_1.2_Anatomy_of_a_solar_plant_s_OT.epub
    03_Concepts/                              <- child database: a folder of rows
      <row>.epub ...                          <- named exactly as today
    ...
    11_Systems_map_and_reading_path.epub
```

Inside a page's EPUB, each child becomes a readable line ("-> 02_Foundation/")
instead of the current placeholder.

## 3. Proposed decisions (need your yes/no)

| # | Question | Proposal | Main alternative and why not |
| - | --- | --- | --- |
| D1 | Shape on device | **Folder tree, one EPUB per page** | One book per tree with chapters: better reading and working internal links, but one edit rebuilds the whole tree and the KB would be a huge book. Kept as deferred Phase 7. |
| D2 | Order | **Number prefixes from Notion's block order** (`01_`, width >= 2) | Alphabetical: no renames when you reorder, but Foundation is meant to be read in order. Cost of prefixes: reordering renames files, which Phase 5 must handle. |
| D3 | Where a parent's own content goes | **`00_<Title>.epub` inside its folder** | Sibling file next to the folder: separates a page from its children in the listing. |
| D4 | Selection | **Store ticked roots + *excluded* ids** | Store included ids: subpages added later would never sync. |
| D5 | Database rows that have child pages of their own | **Stay one EPUB per row, as today** | Recursing into rows: unbounded and changes existing database output. |
| D6 | Page deleted in Notion | **Report in the sync summary, never delete** | Auto-delete: destroys highlights and notes; consistent with `-Prune` being opt-in. |
| D7 | Existing database-only libraries | **Byte-identical paths for selected databases** (no prefixes, same folders) | Unifying layouts would orphan every existing book. |
| D8 | Same page reachable twice (DB selected directly *and* inside a selected tree) | **First claim in a run wins, duplicate reported** | Sync both: state is keyed by page id with one path, so the record would flip between paths every run. |

## 4. How it works

**Discovery, then sync (two passes per tree).**

1. *Walk.* Starting at the root, fetch each page's top-level children
   (`getBlockChildren`, paginated) and keep only `child_page` / `child_database`
   blocks, in order. Each `child_page` block carries the child's current title
   and its own `last_edited_time` (Phase 0A), so change detection costs no
   extra request; only the root needs a `GET /v1/pages/{id}`. The result is a
   flat, ordered list of nodes
   `{ kind, id, title, last_edited, dir, filename, parent }`. Only these small
   records are kept, not block JSON: holding every page's blocks for a 200-page
   tree would be tens of MB of Lua tables on a Kindle.
2. *Sync.* Page nodes go through the existing `syncOnePage` (shouldSync ->
   blocktree -> epub) with a directory instead of a database name. Database
   nodes go through the existing database path, rooted at their folder.

Walking first gives the progress text a real total, and tells the orphan check
(Phase 5) whether the walk was complete. The cost is one duplicate request per
*changed* page (its top level is fetched in both passes), and the walk runs on
every sync even when nothing changed: a parent's timestamp does not move when a
child is renamed, moved in or deleted (Phase 0B), so there is no safe shortcut.
Measured on the real knowledge base: 10 pages, 8 databases, 14 requests.

**Safety limits** in a new `pagetree.lua` (same pattern as `blocktree.lua`: `api`
injected, testable with a fake, `type(cursor) == "string"` guard): a tree depth
cap, a node cap per tree, a request budget per tree, a visited-id set, and
`should_abort` between requests. Only `child_page` and `child_database` are
followed; `link_to_page` and mentions are not, so a cycle is impossible by
construction and the visited set is a backstop. Hitting a cap is reported in the
summary, never silent.

**Storage.** `getOutputPath(filename, database_name)` becomes a relative directory
path; the database case passes its sanitised name, so D7 holds by construction
and a test asserts the old paths are unchanged. Records gain `root` (owning tree
id) and `path` becomes relative to `save_dir`.

**Settings.** A new `selected_pages` key next to `selected_databases`:
`{ id, name, excluded = { <id> = true } }`. No migration of existing settings is
needed.

**Picker.** `/v1/search` with `object = page` returns *every* accessible page,
database rows included. The list shows only roots: pages whose parent is not a
database and not itself in the results. Phase 6 adds drilling into a ticked page
to untick children.

## 5. Phases

Each phase is one PR, tests green, linted. The feature is usable after Phase 4
but should not be **released** before Phase 5, or the first reorder in Notion
silently loses reading progress.

### Phase 0: Verify API and KOReader assumptions -- DONE 2026-12-08
Evidence and method in `docs/notion-api-facts.md`.
- **A. Yes:** a `child_page` block carries the child's own `last_edited_time`,
  so the walk yields every child's timestamp with no per-page request.
- **B. No:** a parent's timestamp moves when a child is *created*, but not when
  one is renamed, moved in or trashed. The walk runs every sync (section 4).
  A moved page also keeps its own timestamp, so moves are found by path only.
- **C. Yes:** search returns descendants of a shared page; the root filter
  leaves exactly the workspace-level pages.
- **D. Yes:** all 8 child databases query fine under `2022-06-28`.
- **E. Yes:** v2026.07.1 has the rename APIs; the file manager's sequence is
  the one to copy (Phase 5).
- Also found: every page with content has `has_children = true`, so the planned
  "skip childless pages" shortcut was dropped; and `last_edited_time` is rounded
  to the minute (see Risks).

### Phase 1: Storage takes a directory, not a database name -- DONE 2026-12-08
- `getOutputPath` / `outputExists` / `shouldSync` take a relative directory.
- `resolveOrderedFilenames(siblings)`: prefix + existing collision handling.
- *Done when:* existing storage specs pass unchanged (D7), new specs cover
  prefixes, width, collisions with prefixes, and UTF-8 titles.
- Notes for later phases: every directory segment is re-sanitised (idempotent,
  keeps output under `save_dir`). `resolveOrderedFilenames` returns
  `names, width` with no extension by default; Phase 2 builds D3's parent file
  as `00_` at that **same width** (else `00_X` sorts after `001_A`). Records
  written before Phase 1 hold a bare filename in `path`; Phase 5 must not read
  that as a move.

### Phase 2: `pagetree.lua` walker -- DONE 2026-12-08
- Walk as in section 4, with caps, visited set, abort, per-node error isolation
  (one failed subtree does not cost the tree).
- *Done when:* fake-API specs cover order, timestamps taken from the
  `child_page` block, caps, abort mid-walk, failed subtree, cursor `null`
  sentinel, database nodes, exclusions.
- Notes for later phases:
  - `PageTree.walk(api, storage, root_id, opts) -> nodes, meta`. A page node's
    EPUB is `dir/filename`; a database node has only `dir`, the folder for its
    rows. Needs `api:getPage` (added) for the root.
  - The root is always a folder (`<Root>/00_<Root>.epub`), so a first subpage
    does not move its book. It is unprefixed at the top of `save_dir`, so it
    can share a name with a directly selected database's folder: Phase 3 must
    detect that.
  - A page is emitted only once its shape is known (listed in full, or
    `has_children = false`). A failed, over-budget or aborted listing drops the
    page and its subtree rather than guessing "file", which would move its book
    next run. `meta.complete` is false after any cap, error or abort; Phase 5's
    orphan check must require it.
  - Pages at `max_depth` are still listed (one request each) so they are laid
    out as the folders they are; only their children are dropped.
  - Excluded children keep their number, leaving a gap, so toggling an
    exclusion never renames siblings. The walk never sees an excluded subtree's
    ids: `meta.excluded[i].path` (no extension) is the prefix Phases 5-6 must
    match records against so they are not reported as orphans.
  - Path length: see Risks. Shortening depends on ancestors' name lengths, so
    renaming a long ancestor can also rename shortened descendants; Phase 5
    sees that as part of the same move.

### Phase 3: Sync loop runs page trees -- DONE 2026-12-09
- `runSyncLoop` iterates sources (databases, then trees). Page nodes reuse
  `syncOnePage`; database nodes reuse the database body. D8 dedupe.
- `xhtml` renders `child_page` / `child_database` as a reference to the
  on-device name.
- Progress text generalised (`Source 2/3`), still exactly three lines.
- *Done when:* specs pass; on device, the KB syncs to the layout in section 2
  and `crash.log` is clean.
- Verified on the Kindle Colorsoft (KB selected by hand-editing
  `selected_pages` over MTP): walk 18 nodes in 15 requests, no caps; 61 KB
  books in the section 2 layout under `Nordic_Solar_IT_OT_Knowledge_Base/`
  (the title has "IT/OT"); the root and Foundation books list their children
  as `-> ...` references and rows keep placeholders; 61 records carry the
  canonical root id, the 34 database records none; `crash.log` has no errors.
- Notes for later phases:
  - A tree's root folder that matches a folder already used in the run
    (database or tree, case-insensitive) is skipped and reported. A tree
    reached entirely by earlier sources is a D8 duplicate, not a clash.
  - Records carry Notion's form of the root id (from `getPage`), not the
    setting's, so the Phase 4 picker may store ids in any form.
  - A parent's `-> child` lines are written when the parent is built. A child
    renamed or reordered in Notion does not change the parent's timestamp
    (Phase 0B), so the parent's references go stale until it is rebuilt.
    Phase 5 must rebuild a parent whose children's names changed.

### Phase 4: Picker selects pages -- DONE 2026-12-09
- "Select pages" menu entry, `selected_pages` setting, root filter from Phase 0C.
- *Done when:* on device, the KB is listed, ticking it and syncing works.
- Verified on the Kindle Colorsoft: Select Pages listed only top-level pages,
  the KB shown ticked (from the Phase 3 hand edit), Save wrote it back; the
  next sync walked 18 nodes in 15 requests and rebuilt nothing; `crash.log`
  clean. ButtonDialog scrolling with a long list (PR #18 review Q1) is still
  untested: only a few roots exist.
- Notes for later phases:
  - Both pickers share `showToggleList`; a page's `excluded` set survives a
    re-save, which Phase 6 relies on.
  - Pages with a `block_id` parent (inside a column or toggle) are never
    offered as roots (`shortcut:` in `api.lua`). The walker likewise follows
    only a page's top-level `child_page` blocks, so a subpage placed inside a
    column is not synced either. Revive both if one turns up in a real tree.
  - An empty database selection is now allowed (pages-only setups).

### Phase 5: Renames, moves, orphans -- DONE 2026-12-09
- Same page id at a new path: rename the file and carry KOReader's metadata
  across the way the file manager does (`DocSettings.updateLocation`, then
  `ReadHistory` / `ReadCollection` `updateItem`; the `...ByPath` variants and
  folder shortcuts for a renamed folder). Detection is by **path, never by
  timestamp**: a moved page keeps its `last_edited_time` (Phase 0B). A leaf
  gaining its first child (file -> folder) is the same case.
- After a complete walk, records of this tree not seen are reported as "N pages
  no longer in Notion" (D6). Skipped if the walk was truncated or failed, or
  every cap hit would look like mass deletion.
- *Done when:* specs cover rename, reorder, file->folder, incomplete-walk guard;
  on device, reordering two pages keeps reading progress.
- Built as D9-D12 (`docs/DECISIONS.md`): `relocate.lua` moves books per file
  before anything is built (temporary name for cycles, never overwrites,
  defers the book open in the reader); a parent's record carries a signature
  of its references and is rebuilt when it changes; orphans are checked once
  per run. Specs: `spec/relocate_spec.lua`, `sync_renames` and `sync_orphans`
  in `spec/main_spec.lua`.
- Verified on the Kindle Colorsoft: read 1.2 and highlighted it, then dragged
  1.1 and 1.2 to the end of Foundation in Notion. The sync moved all six
  Foundation books (a shift chain, 03..06 -> 01..04, 01/02 -> 05/06) before
  building anything; both `.sdr` folders followed (1.2 kept its highlight and
  11% position, 1.1 its 75%; `doc_path` updated), history points at the new
  paths, no temporary or stale files remain, and `crash.log` has no warnings
  or errors for the run. The two dragged pages were also rebuilt in place,
  because an editor drag moves their timestamps (notion-api-facts.md).
  Reviewed in Antigravity (PR #19): 11 findings, all fixed.
- Not exercised on device: folder shortcuts (none set up), the `dir` / `hash`
  sidecar locations (the device uses `doc`), and a book open during the sync.
- Notes for later phases:
  - Phase 6 must keep `meta.excluded` paths and the selection's `excluded`
    ids flowing into `run.trees`: that is what keeps excluded subtrees out of
    the orphan report. An excluded subtree whose ancestor is renamed is still
    reported (D12, known limit).
  - The first sync after upgrading rebuilds every tree parent once (no stored
    signature yet).

### Phase 6: Exclude subpages -- DONE 2026-12-19
- In the picker, a ticked page opens its children with toggles (one
  `getBlockChildren`, not a full walk); stored as `excluded`.
- *Done when:* an excluded subtree is not walked (no requests) and is reported
  as excluded, not orphaned.
- Built as D13: a ticked page gets a narrow "Subpages ›" button; each level is
  one `PageTree.listChildren` (shared with the walk) in Notion's order, and an
  included child page can be opened in turn. Every level edits the root's one
  `excluded` set, compared normalised (`idKey`) in the picker and in
  `PageTree.walk`, so a hand-edited undashed id works. The selection is copied
  until Save. Specs: `subpage_picker`, `sync_exclusions` in
  `spec/main_spec.lua`; `pagetree_list_children` and the undashed-id cases in
  `spec/pagetree_spec.lua`.
- Verified on the Kindle Colorsoft: unticked Start here (leaf) and Concepts
  (database) under the KB. Settings stored both dashed ids; the walk took 14
  requests for 16 nodes (full tree: 15 for 18); the summary counted them as
  excluded with no "no longer in Notion" line; both books stayed untouched;
  only the root was rebuilt (its references changed). Re-ticked: 18 nodes in
  15 requests, `excluded` dropped from the settings, only the root rebuilt,
  nothing moved or re-downloaded. `crash.log` clean for both runs.
  Reviewed in Antigravity (PR #20): 5 findings, all fixed after the device
  test (`== true` everywhere, stricter widget stubs, a two-step re-include
  spec, the current page name in the header, the listing cap logged).
- ButtonDialog scrolling (PR #18 Q1): v2026.07.1 wraps a dialog taller than the
  screen in a ScrollableContainer, and the pickers now keep the scroll offset
  across a redraw. Still not exercised on device with a list that long.
- Not done: excluded ids are never cleaned up; an id whose page was deleted
  stays in the set, harmlessly. D12's known limit (an excluded subtree under a
  renamed ancestor is reported) is unchanged.

### Phase 7: Bundle mode -- DONE 2026-12-19
Revives the deferred entry. It partly reverses D1 for the subtrees the user
opts in, and only for them: a tree, or part of a tree, not in bundle mode syncs
exactly as Phases 1-6 left it (D7 and every path unchanged). Every proposal
marked *(Q)* below was accepted as written: Q1-Q8 are D14-D21.

**What a bundle is.** One EPUB for a page and the pages under it. Each page is
one chapter (its own XHTML file in the spine), in the walk's pre-order (a page,
then its subtree, then its next sibling), which is Notion's reading order. The
NCX nests chapters as the tree does, and each chapter keeps today's h1/h2
entries under it. Every chapter is rendered exactly as its per-page book is
today (same `<h1 class="ns-title">`, same body), except that references and
links to other chapters become in-book links.

**Unit and opt-in *(Q1)*.** Proposed: per subtree. The selection entry gains a
`bundled` set beside `excluded` (`{ [page id] = true }`, compared with `idKey`
like `excluded`, copied by `showToggleList` the same way). In the Subpages list
of page P, a first row "One book: P and its subpages" toggles P; the root's
own list toggles the whole tree. A bundled page's descendants show the row
disabled ("in the book of P"): the outermost bundled page wins. Alternatives:
per selected root only (no way to bundle just Foundation); a global setting
(bundles every tree, KB included, at the cost below).

**Where the book goes *(Q2)*.** Proposed: in place of the bundled page's own
`00_` book (`02_Foundation/00_Foundation.epub`; `<Root>/00_<Root>.epub` for a
whole tree). The path is the same in both modes, so toggling never moves a
book, and the head chapter is the first spine item in both, so the head
page's own position and highlights stay where they were (see KOReader below).
The folder stays: it still holds any database inside the subtree, and the old
per-page books until they are dealt with *(Q4)*. Alternative: a file beside
the folder (`02_Foundation.epub`), more visible, but it moves the head's book
on every toggle and leaves two "Foundation" entries side by side.

**Databases inside a bundled subtree *(Q3)*.** Proposed: they stay folders of
per-row books (D5, D7), synced by `syncDatabase` at the folder the walk gives
them, and a chapter refers to one by its path relative to the book's folder
("-> 03_Concepts/"). Alternative: rows as chapters. Measured below: that turns
the KB into a ~10.8 MB book rebuilt on every edit to any of 61 pages.

**Switching an existing tree to bundle mode *(Q4)*.** The per-page books of
the members stay on the device (D6: nothing is deleted). Their records are
kept, untouched, so switching back reuses whatever is still there. Proposed:
reported each sync while they exist ("N per-page book(s) replaced by a book,
kept on device: ...", the D12 pattern: deleting them makes the line go away
and drops their records). They are seen by the walk, so they are never in the
"no longer in Notion" line. Alternatives: left silently; moved aside into a
hidden folder (hides books that still hold highlights). **Reading position
does not carry from a page's book to its chapter**: the per-page book's
sidecar belongs to that file, and nothing moves it into the bundle's. The one
exception is the head page, whose book *is* the bundle (Q2).

**Internal links *(Q5)*.** Proposed in scope, inside a bundle only: a
`child_page` reference, a `link_to_page` block and a page mention whose target
is a chapter of the same book become `<a href="cNNN.xhtml">`; so does an
inline link whose URL ends in a member's id (Notion writes internal links as
`/<id>` or a notion.so URL). Every other target keeps today's behaviour
(mention: its notion.so link; `link_to_page`: the placeholder; `child_page`:
the `->` line or placeholder). Per-page books are not touched. Alternative:
`child_page` references only.

**Change detection.** One record per bundle: the head's own record (keyed by
its id, `path` the book's), whose `refs` holds a bundle signature instead of
D11's references signature: one line per chapter in spine order (index, id,
parent, `last_edited`, title), plus D11-style `id=name` lines for databases it
refers to, plus a marker for a chapter that failed. Everything in it comes from
the walk, so an unchanged bundle costs no request beyond the walk and is not
rebuilt; an edit, an added, removed, renamed or reordered member, or a changed
exclusion changes it and rebuilds the whole book (reason `relinked`, counted
as updated). `shouldSync` is unchanged. `relocate` gets the book's path only;
members' old books are not moved while bundled (they are moved by the next
per-page sync if bundle mode is turned off). `findOrphans` is unchanged:
members are seen by the walk, and a member deleted in Notion is reported as
today if its old book is still there. D8: members are claimed like any node; a
member an earlier source claimed is left out of the book and reported as a
duplicate, and links to it count as outside.

**Cost and caps.** Measured from `crash.log` (2026-12-09 and 2026-12-19 runs)
and the book sizes over MTP:

| Bundle | Pages | Requests (est.) | Time on the Kindle | Book |
| --- | --- | --- | --- | --- |
| Foundation | 7 | ~75 (00: 1, 1.1: 15, 1.2: 9, 1.3-1.6 ~12 each) | ~50 s | ~130 KB, no images |
| KB, databases as folders | 10 | ~85 | ~1 min | ~150 KB |
| KB, rows as chapters (Q3 alternative) | 61 | ~290 | ~4-5 min | ~10.8 MB, ~30 images (DE-Tiste 5.3 MB, Borup 2.9 MB) |

Observed throughput is ~1.5 requests/s (1.1's 15 requests took 8-11 s), and
DE-Tiste's 15 images alone took 35 s. The walk (15 requests) runs every sync
regardless. Each chapter keeps its own per-page budget (`request_budget`, 40),
and a bundle adds a budget of its own (400 requests, ~5x Foundation): once
spent, the remaining chapters render a visible "not fetched" placeholder and
the summary reports it, as a page over its own budget does today *(Q8)*. The chapter
count is bounded by the walk's node cap (500).

**Memory and robustness.** `epub.lua` gains a multi-chapter build; the
one-page `build` becomes a one-chapter book with unchanged output. Per chapter,
in order: fetch its blocks, stream its images (one in memory at a time, shared
`images/imgNNNNN` numbering, a URL seen in an earlier chapter reused), render
its XHTML, write it, drop the blocks. The OPF and NCX are written last, so the
manifest lists only what is in the archive. Peak memory is one chapter's
blocks plus one image; no temp directory; built at `.part`, verified, renamed.
A member whose fetch fails *(Q6)*: proposed, the chapter is a visible
placeholder ("could not be fetched, retried next sync"), the page is counted
as failed in the summary, and the signature marks it so the next sync rebuilds
the book. Alternative: the whole book fails and the previous one stays. A
cancel or an archive error always fails the whole book and keeps the old one.

**KOReader reading position *(Q7)*.** Read at v2026.07.1 (koreader-base
6e4bc81a, crengine b32a88ff); citations in `docs/notion-api-facts.md`.
- The position is `last_xpointer`, of the form
  `/body/DocFragment[N]/body/...`, where N is the 1-based spine index. A book
  with one spine item writes no `[N]`, and a step without an index resolves to
  the first match, so a per-page book's xpointers resolve into **chapter 1**
  of a bundle. That is why the head page goes first and is rendered
  unchanged.
- Nothing notices that the file was replaced. `partial_md5_checksum` is never
  compared, and the cr3 cache just reparses. A valid xpointer is followed
  blindly into whatever is now at index N. One that no longer resolves opens
  the book at its start. `last_percent` is deleted on every save, so there is
  no percent fallback.
- Annotations (`annotations[].page/pos0/pos1`) load unvalidated. A shifted one
  silently highlights the new text at the same index, and one that no longer
  resolves is simply not drawn. `handmade_toc` and `handmade_flow_points` hold
  xpointers too.
- Ids do not help: crengine prefixes every id in an EPUB with
  `_doc_fragment_<i>`, the spine index again.
- Consequence: when a rebuild adds, removes or reorders a chapter *before*
  the reader's position, the position and highlights after that point land
  in a different chapter, silently. An edit inside a chapter shifts positions
  within that chapter only, exactly as a per-page book's rebuild does today.
- In `hash` sidecar mode every rebuild, per-page or bundle, orphans the
  sidecar, because the hash is of the content. That is a pre-existing limit;
  the Kindle uses `doc`.
- What can be done: the plugin knows each chapter's old and new index (the
  record keeps the chapter id list). After a rebuild it could rewrite the
  sidecar through `DocSettings:open(path)`: `last_xpointer`, each
  annotation's `page`/`pos0`/`pos1`, and the handmade TOC and flow points,
  mapping `DocFragment[old]` to `DocFragment[new]` by chapter id. Two limits
  remain. A chapter that was removed has nowhere to map to, so its
  annotations are left as they are and reported. And a book open in the
  reader would overwrite the sidecar from memory on close, so an open bundle
  is not rebuilt that sync ("rebuilt once closed", the D10 pattern).
  Proposed: do it. Alternative: accept and document the shift.

**Built and verified (2026-12-19).** New module `bundle.lua`,
`epub.buildBook`, `syncBundle` in `main.lua`, links in `xhtml.lua`. Specs:
`spec/bundle_spec.lua`, `build_book` in `spec/epub_spec.lua`, `book_links` in
`spec/xhtml_spec.lua`, `sync_bundles` and `bundle_picker` in
`spec/main_spec.lua`. 54 of the 64 new tests fail on the code before the
feature. The other 10 pin behaviour that must not change.
Verified on the Kindle Colorsoft, with Foundation bundled from the picker:
- The first sync built `02_Foundation/00_Foundation.epub`: 7 chapters in
  Notion's order, 71 requests in ~42 s, 110 KB.
- The table of contents nests the 7 chapters with their headings (74
  entries).
- Every `->` line and every mention between chapters opened the right
  chapter. Mentions of pages outside the book kept their Notion link.
- The 6 per-page books were reported as replaced and kept, sidecars
  included, with no "no longer in Notion" line.
- An unchanged second sync ran the walk only (15 requests) and rebuilt
  nothing.
- After editing 1.1 in Notion, only Foundation was rebuilt. The record
  changed only in 1.1's timestamp. With no chapter moved, the sidecar was not
  touched, and the book reopened where it had been left (chapter 3).
- `crash.log` has no errors.
- Found on the device: Notion's page links are now
  `https://app.notion.com/p/<id>`. Mentions were linked by id already; inline
  URL links of that form now match too.

Not exercised on the device:
- The remap after a chapter is inserted before the reader's place (covered
  by specs).
- A whole-tree bundle.
- The "rebuilt once closed" deferral.
- A failed chapter.

Known limits:
- Turning bundle mode off rebuilds the head as one page, and positions saved
  in its later chapters then open at the start of the book (no remap back).
- The picker's "N book(s)" counts ticked pages, including one ticked inside
  another book (where it has no effect). Such a page shows "(inside the book
  of ...)" and can be unticked there. Ids ticked under a page that is later
  excluded are never cleaned up, like stale `excluded` ids.

Reviewed in Antigravity (PR #21): 9 findings, all fixed.
- An incomplete walk no longer rebuilds an existing book with fewer chapters,
  or turns it back into a page. It is kept, and the summary reports "Not
  rebuilt, page tree incomplete". That case would have corrupted remapped
  positions.
- The book budget running out inside a chapter's listing counts as the book
  limit, not a failure, so there is no rebuild loop.
- Replaced per-page books are reported only once the book holds their pages,
  and never in the debug sync.
- A failed remap is shown in the summary, which then stays on screen.
- An annotation spanning a removed chapter is left whole.
- The debug sync dumps a book's first chapter.
- New `syncBundle_output` specs drive the real `buildBook` with images and
  progress.

### Pre-release fixes -- DONE 2026-12-19 (code; device check pending)

Before tagging the release that carries Phases 1-7:
- A Notion `table_of_contents` block lists the page's headings as in-page
  links (was a `[table_of_contents]` placeholder). `xhtml.lua` emits a marker
  that `renderPage` replaces once all headings are known.
- Minute rounding (D22): `recheck` in the record, reason `recheck`.
- `_meta.lua` no longer sets `name`: KOReader v2026.07.1 names a plugin after
  its folder and warned about it on every start (PluginLoader, commit
  eb6fb1d). v2024.11 falls back to `main.lua`'s `name`, the same value.
- Mermaid stays code, labelled (D23).
Acceptance on the device: a page with a table of contents shows the links
and they jump. Editing a page and syncing right away marks it for a recheck;
a sync started at least 2 minutes after the edit minute rebuilds it and
settles it, and a sync after that rebuilds nothing. (Syncs started within
those 2 minutes keep rebuilding it, by design.) `crash.log` has no
`_meta.lua` warning after a restart.

### Deferred
- **Multi-source databases** (needs Notion-Version 2025-09-03). Revive when one
  appears in a synced tree.

## 6. Risks

- **Request volume.** An unchanged tree costs about one request per page plus
  pagination of long pages (measured: 14 for the 10-page knowledge base, ~5 s
  at Notion's ~3 req/s). No shortcut is safe (Phase 0B); acceptable at this
  size, and the per-tree budget bounds the worst case.
- **Minute-rounded timestamps.** Fixed by D22 (pre-release fixes): a page
  fetched within 2 minutes after its edit time is fetched again next sync.
- **Reading progress.** Every path change is a potential loss of highlights and
  position. This is why D2's cost is paid in Phase 5 before release.
- **FAT32 path length.** Handled in Phase 2. FAT32 limits only each name; the
  binding limit is Windows MAX_PATH (260) when the library is copied off over
  USB. Every path the walk produces is at most `PageTree.MAX_PATH_BYTES` (200)
  relative to `save_dir`: a folder's children get
  `min(80, (200 - #dir - 7) / 2)` bytes (halved because a child folder repeats
  its stem in its `00_` file), a database also keeps 86 bytes free for
  full-length row names (D7), and a subtree that would need a stem under 16
  bytes is dropped and reported (`path_capped`). A `save_dir` longer than ~50
  bytes on the Windows side can still exceed MAX_PATH.

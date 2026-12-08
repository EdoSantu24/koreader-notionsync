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

--
-- Tests for the direct Notion-blocks -> XHTML renderer.
--
-- The two tests that matter most are at the bottom:
--
--   completeness.* -- every plain_text in the input must appear in the output.
--     This is the executable form of "all text must reach the EPUB", and it is
--     what would have caught the vanishing tables, callouts and toggles.
--
--   wellformed.*   -- the output must parse as XML. crengine silently truncates
--     a malformed document, which presents as "content randomly missing".
--

local h = require("spec.helper")
local X = h.load_plugin("xhtml")

--------------------------------------------------------------------------------
-- helpers
--------------------------------------------------------------------------------

local function rt(text, annotations, href)
    return { { plain_text = text, annotations = annotations, href = href } }
end

local function block(btype, payload, extra)
    local b = { type = btype, id = btype .. "-id" }
    b[btype] = payload
    if extra then
        for k, v in pairs(extra) do b[k] = v end
    end
    return b
end

local function render(blocks, image_map)
    local ctx = X.newContext(image_map)
    return X.renderBlocks(blocks, ctx, 0), ctx
end

--------------------------------------------------------------------------------
-- escaping
--------------------------------------------------------------------------------

describe("escape", function()
    it("ampersand_first_no_double_escape", function()
        assert_eq(X.escapeText("a & b < c"), "a &amp; b &lt; c")
        assert_not_contains(X.escapeText("<"), "&amp;lt;")
    end)

    it("text_leaves_quotes_alone", function()
        assert_eq(X.escapeText('say "hi"'), 'say "hi"')
    end)

    it("attr_escapes_both_quote_kinds", function()
        assert_eq(X.escapeAttr([[a"b'c]]), "a&quot;b&#39;c")
    end)

    it("strips_xml_illegal_control_bytes", function()
        local out = X.escapeText("a\0b\12c")
        assert_eq(out, "abc")
    end)

    it("keeps_tab_and_newline", function()
        assert_eq(X.escapeText("a\tb\nc"), "a\tb\nc")
    end)

    it("passes_utf8_through_untouched", function()
        assert_eq(X.escapeText("读书笔记 Café"), "读书笔记 Café")
    end)

    it("handles_nil", function()
        assert_eq(X.escapeText(nil), "")
        assert_eq(X.escapeAttr(nil), "")
    end)

    -- The exact failure that made images never embed: a Notion pre-signed URL
    -- must survive into an attribute with its ampersands escaped ONCE.
    it("presigned_url_survives_as_attribute", function()
        local url = "https://s3/x.png?X-Amz-Algorithm=AWS4&X-Amz-Signature=abc%2Fdef"
        local out = X.escapeAttr(url)
        assert_contains(out, "&amp;X-Amz-Signature")
        assert_not_contains(out, "&amp;amp;")
        assert_contains(out, "%2Fdef", "percent-encoding must not be mangled")
    end)
end)

--------------------------------------------------------------------------------
-- rich text
--------------------------------------------------------------------------------

describe("richtext", function()
    it("plain", function()
        assert_eq(X.renderRichText(rt("hello")), "hello")
    end)

    it("bold_italic_nest_bold_outermost", function()
        local out = X.renderRichText(rt("x", { bold = true, italic = true }))
        assert_eq(out, "<strong><em>x</em></strong>")
    end)

    it("strikethrough_is_real_markup", function()
        assert_eq(X.renderRichText(rt("gone", { strikethrough = true })), "<del>gone</del>")
    end)

    it("underline_uses_a_class", function()
        assert_contains(X.renderRichText(rt("u", { underline = true })), 'class="ns-u"')
    end)

    it("code_hugs_the_text_inside_a_link", function()
        local out = X.renderRichText(rt("f()", { code = true }, "https://e.com"))
        assert_eq(out, '<a href="https://e.com"><code>f()</code></a>')
    end)

    it("escapes_text_content", function()
        assert_eq(X.renderRichText(rt("a < b & c")), "a &lt; b &amp; c")
    end)

    it("escapes_href", function()
        local out = X.renderRichText(rt("x", nil, 'https://e.com/?a=1&b="2"'))
        assert_contains(out, "a=1&amp;b=&quot;2&quot;")
    end)

    it("concatenates_all_segments", function()
        local out = X.renderRichText({
            { plain_text = "Chapter " },
            { plain_text = "One", annotations = { bold = true } },
        })
        assert_eq(out, "Chapter <strong>One</strong>")
    end)

    it("falls_back_to_text_content", function()
        assert_eq(X.renderRichText({ { text = { content = "inner" } } }), "inner")
    end)

    it("unreadable_segment_becomes_visible_not_dropped", function()
        local ctx = X.newContext()
        local out = X.renderRichText({ { type = "mystery" } }, ctx)
        assert_contains(out, "[?]")
    end)

    it("plainText_strips_markup", function()
        assert_eq(X.plainText(rt("a", { bold = true })), "a")
    end)
end)

--------------------------------------------------------------------------------
-- blocks
--------------------------------------------------------------------------------

describe("blocks", function()
    it("paragraph", function()
        local out = render({ block("paragraph", { rich_text = rt("text") }) })
        assert_eq(out, "<p>text</p>\n")
    end)

    it("empty_paragraph_is_the_one_intentional_drop", function()
        local out = render({ block("paragraph", { rich_text = {} }) })
        assert_eq(out, "")
    end)

    it("headings_get_toc_anchors", function()
        local out, ctx = render({
            block("heading_1", { rich_text = rt("One") }),
            block("heading_2", { rich_text = rt("Two") }),
        })
        assert_contains(out, '<h1 id="h1">One</h1>')
        assert_contains(out, '<h2 id="h2">Two</h2>')
        assert_eq(#ctx.toc, 2)
        assert_eq(ctx.toc[1].text, "One")
        assert_eq(ctx.toc[2].level, 2)
        assert_eq(ctx.toc[2].anchor, "h2")
    end)

    it("code_becomes_pre_code_with_language", function()
        local out = render({
            block("code", { rich_text = rt("print(1)"), language = "lua" }),
        })
        assert_contains(out, '<pre><code class="language-lua">print(1)</code></pre>')
    end)

    it("code_escapes_its_body", function()
        local out = render({ block("code", { rich_text = rt("a < b && c") }) })
        assert_contains(out, "a &lt; b &amp;&amp; c")
    end)

    it("divider", function()
        assert_eq(render({ { type = "divider", divider = {} } }), "<hr/>\n")
    end)

    it("quote", function()
        local out = render({ block("quote", { rich_text = rt("said") }) })
        assert_contains(out, "<blockquote>\n<p>said</p>")
    end)

    it("callout_keeps_emoji_icon", function()
        local out = render({
            block("callout", { rich_text = rt("note"), icon = { type = "emoji", emoji = "!" } }),
        })
        assert_contains(out, 'class="ns-callout"')
        assert_contains(out, "! note")
    end)

    it("equation_shows_its_source", function()
        local out = render({ block("equation", { expression = "x^2 < y" }) })
        assert_contains(out, "x^2 &lt; y")
    end)
end)

--------------------------------------------------------------------------------
-- lists
--------------------------------------------------------------------------------

describe("lists", function()
    it("consecutive_items_share_one_ul", function()
        local out = render({
            block("bulleted_list_item", { rich_text = rt("a") }),
            block("bulleted_list_item", { rich_text = rt("b") }),
        })
        assert_eq(out, "<ul>\n<li>a</li>\n<li>b</li>\n</ul>\n")
    end)

    it("numbered_items_use_ol", function()
        local out = render({ block("numbered_list_item", { rich_text = rt("a") }) })
        assert_contains(out, "<ol>\n<li>a</li>")
    end)

    it("a_non_list_block_breaks_the_run", function()
        local out = render({
            block("numbered_list_item", { rich_text = rt("a") }),
            block("paragraph", { rich_text = rt("break") }),
            block("numbered_list_item", { rich_text = rt("b") }),
        })
        -- Two separate <ol>s, so the second list restarts at 1.
        local _, count = out:gsub("<ol>", "")
        assert_eq(count, 2)
    end)

    it("todo_renders_a_checkbox_marker", function()
        local out = render({
            block("to_do", { rich_text = rt("done"), checked = true }),
            block("to_do", { rich_text = rt("open"), checked = false }),
        })
        assert_contains(out, 'class="ns-todo"')
        assert_contains(out, "[x]")
        assert_contains(out, "[ ]")
    end)

    it("nested_children_render_inside_the_li", function()
        local parent = block("bulleted_list_item", { rich_text = rt("outer") }, {
            has_children = true,
            children = { block("bulleted_list_item", { rich_text = rt("inner") }) },
        })
        local out = render({ parent })
        -- The nested <ul> must appear before the parent's </li>.
        local li_close = out:find("</li>", 1, true)
        local nested = out:find("inner", 1, true)
        assert_true(nested < li_close, "nested list must be inside the parent <li>")
    end)

    it("unfetched_children_are_visible_not_silent", function()
        local parent = block("bulleted_list_item", { rich_text = rt("outer") },
            { has_children = true })
        local out, ctx = render({ parent })
        assert_contains(out, "nested content not fetched")
        assert_true(ctx.placeholders > 0)
    end)

    -- Regression: on-device, list items rendered at heading size or escaped their
    -- list. Cause was mixed content -- inline text directly beside a block sibling
    -- inside one <li> -- which crengine resolves by restructuring. Items with
    -- children must wrap their own text so the <li> holds only blocks.
    it("an_li_with_block_children_has_no_mixed_content", function()
        local parent = block("bulleted_list_item", { rich_text = rt("outer") }, {
            has_children = true,
            children = { block("paragraph", { rich_text = rt("child") }) },
        })
        local out = render({ parent })
        assert_contains(out, '<li><p class="ns-li-text">outer</p>')
        assert_not_contains(out, "<li>outer")
    end)

    it("the_placeholder_case_is_wrapped_too", function()
        -- This is the common one: in Notion the last item of a list is often the
        -- one with sub-items, which is why the symptom looked intermittent.
        local parent = block("bulleted_list_item", { rich_text = rt("last") },
            { has_children = true })
        local out = render({ parent })
        assert_contains(out, '<li><p class="ns-li-text">last</p>')
    end)

    it("a_plain_item_is_not_needlessly_wrapped", function()
        local out = render({ block("bulleted_list_item", { rich_text = rt("plain") }) })
        assert_eq(out, "<ul>\n<li>plain</li>\n</ul>\n")
    end)

    it("mixed_and_plain_items_in_one_list_stay_well_formed", function()
        local out = render({
            block("bulleted_list_item", { rich_text = rt("a") }),
            block("bulleted_list_item", { rich_text = rt("b") }, { has_children = true }),
            block("bulleted_list_item", { rich_text = rt("c") }),
        })
        local ok, err = h.check_xml("<body>" .. out .. "</body>")
        assert_true(ok, tostring(err))
        local _, uls = out:gsub("<ul>", "")
        assert_eq(uls, 1, "all three items belong to a single list")
    end)
end)

--------------------------------------------------------------------------------
-- images
--------------------------------------------------------------------------------

describe("images", function()
    local URL = "https://s3/x.png?X-Amz-Algorithm=AWS4&X-Amz-Signature=abc"

    it("mapped_image_uses_the_local_path", function()
        local out = render(
            { block("image", { type = "file", file = { url = URL } }) },
            { [URL] = "images/img00001.png" }
        )
        assert_contains(out, 'src="images/img00001.png"')
    end)

    -- The whole point of the rewrite: a real Notion URL must never survive into
    -- the EPUB, because it is pre-signed and expires.
    it("never_leaves_a_remote_url_in_the_document", function()
        local out = render(
            { block("image", { type = "file", file = { url = URL } }) },
            { [URL] = "images/img00001.png" }
        )
        assert_not_contains(out, "X-Amz-Signature")
        assert_not_contains(out, "s3/x.png")
    end)

    it("failed_download_becomes_a_visible_placeholder", function()
        local out, ctx = render({ block("image", { type = "file", file = { url = URL } }) }, {})
        assert_contains(out, "image failed to download")
        assert_not_contains(out, "X-Amz-Signature")
        assert_eq(ctx.missing_images, 1)
    end)

    it("external_images_are_mapped_too", function()
        local u = "https://e.com/a.png"
        local out = render(
            { block("image", { type = "external", external = { url = u } }) },
            { [u] = "images/img00002.png" }
        )
        assert_contains(out, 'src="images/img00002.png"')
    end)

    it("caption_is_rendered_and_escaped", function()
        local u = "https://e.com/a.png"
        local out = render(
            { block("image", {
                type = "external", external = { url = u },
                caption = rt("a & b"),
            }) },
            { [u] = "images/i.png" }
        )
        assert_contains(out, "a &amp; b")
    end)
end)

--------------------------------------------------------------------------------
-- tables
--------------------------------------------------------------------------------

describe("tables", function()
    local function table_block(rows, opts)
        opts = opts or {}
        local children = {}
        for _, cells in ipairs(rows) do
            local converted = {}
            for _, cell in ipairs(cells) do converted[#converted + 1] = rt(cell) end
            children[#children + 1] = {
                type = "table_row",
                table_row = { cells = converted },
            }
        end
        return {
            type = "table",
            id = "t1",
            has_children = true,
            children = children,
            table = {
                table_width = opts.width or #(rows[1] or {}),
                has_column_header = opts.column_header,
                has_row_header = opts.row_header,
            },
        }
    end

    it("renders_rows_and_cells", function()
        local out = render({ table_block({ { "a", "b" }, { "c", "d" } }) })
        assert_contains(out, "<table>")
        assert_contains(out, "<td>a</td><td>b</td>")
        assert_contains(out, "<td>c</td><td>d</td>")
    end)

    it("column_header_uses_thead_and_th", function()
        local out = render({
            table_block({ { "H1", "H2" }, { "v1", "v2" } }, { column_header = true }),
        })
        assert_contains(out, "<thead>")
        assert_contains(out, "<th>H1</th>")
        assert_contains(out, "<td>v1</td>")
    end)

    it("row_header_marks_first_cell_with_scope", function()
        local out = render({
            table_block({ { "name", "value" } }, { row_header = true }),
        })
        assert_contains(out, '<th scope="row">name</th>')
    end)

    -- Column alignment depends on this: omitting an empty cell shifts the rest.
    it("empty_cells_still_emit_a_tag", function()
        local out = render({ table_block({ { "a", "" }, { "", "d" } }) })
        assert_contains(out, "<td>a</td><td></td>")
        assert_contains(out, "<td></td><td>d</td>")
    end)

    it("short_rows_are_padded_to_table_width", function()
        local out = render({ table_block({ { "a" } }, { width = 3 }) })
        assert_contains(out, "<td>a</td><td></td><td></td>")
    end)

    it("unfetched_rows_are_reported_not_treated_as_empty", function()
        local out, ctx = render({
            { type = "table", id = "t", has_children = true, table = { table_width = 2 } },
        })
        assert_contains(out, "table rows not fetched")
        assert_true(ctx.placeholders > 0)
    end)

    it("cell_content_is_escaped", function()
        local out = render({ table_block({ { "a < b" } }) })
        assert_contains(out, "a &lt; b")
    end)

    -- A bare <tr> directly under <table> is invalid in XHTML 1.1, and crengine
    -- recovers from an invalid content model by restructuring the document.
    it("rows_are_wrapped_in_thead_and_tbody", function()
        local out = render({
            table_block({ { "H" }, { "v1" }, { "v2" } }, { column_header = true }),
        })
        assert_contains(out, "<thead>\n<tr><th>H</th></tr>\n</thead>")
        assert_contains(out, "<tbody>")
        assert_contains(out, "</tbody>")
        -- No row may sit outside a section.
        assert_not_contains(out, "</thead>\n<tr>")
    end)

    it("a_headerless_table_still_uses_tbody", function()
        local out = render({ table_block({ { "a" }, { "b" } }) })
        assert_contains(out, "<tbody>")
        assert_not_contains(out, "<thead>")
        assert_not_contains(out, "<table>\n<tr>")
    end)

    it("a_header_only_table_emits_no_empty_tbody", function()
        local out = render({ table_block({ { "H" } }, { column_header = true }) })
        assert_contains(out, "<thead>")
        assert_not_contains(out, "<tbody>")
    end)
end)

--------------------------------------------------------------------------------
-- containers and references
--------------------------------------------------------------------------------

describe("containers", function()
    it("columns_are_flattened_into_block_flow", function()
        local col = function(text)
            return { type = "column", id = "c", has_children = true,
                     column = {}, children = { block("paragraph", { rich_text = rt(text) }) } }
        end
        local out = render({
            { type = "column_list", id = "cl", has_children = true, column_list = {},
              children = { col("left"), col("right") } },
        })
        assert_contains(out, "left")
        assert_contains(out, "right")
    end)

    it("toggle_body_is_expanded", function()
        local out = render({
            block("toggle", { rich_text = rt("summary") }, {
                has_children = true,
                children = { block("paragraph", { rich_text = rt("hidden body") }) },
            }),
        })
        assert_contains(out, "summary")
        assert_contains(out, "hidden body")
    end)

    it("synced_block_renders_its_children", function()
        local out = render({
            { type = "synced_block", id = "s", has_children = true, synced_block = {},
              children = { block("paragraph", { rich_text = rt("shared") }) } },
        })
        assert_contains(out, "shared")
    end)

    it("child_page_is_referenced_not_inlined", function()
        local out = render({ block("child_page", { title = "Other Page" }) })
        assert_contains(out, "sub-page: Other Page")
    end)

    -- Page trees (PLAN.md Phase 3): inside a synced tree page the child is on
    -- the device too, so it is named as the file browser shows it.
    it("child_page_in_a_tree_names_its_folder", function()
        local ctx = X.newContext(nil, { ["child_page-id"] = "02_Foundation/" })
        local out = X.renderBlocks({ block("child_page", { title = "Foundation" }) }, ctx, 0)
        assert_contains(out, "-&gt; 02_Foundation/")
        assert_not_contains(out, "sub-page")
        assert_eq(ctx.placeholders, 0, "a reference is not a placeholder")
    end)

    it("child_database_in_a_tree_names_its_folder", function()
        local ctx = X.newContext(nil, { ["child_database-id"] = "03_Concepts/" })
        local out = X.renderBlocks({ block("child_database", { title = "Concepts" }) }, ctx, 0)
        assert_contains(out, "-&gt; 03_Concepts/")
        assert_not_contains(out, "sub-database")
    end)

    -- A child the walk left out (excluded, capped, failed, claimed by another
    -- source) has no reference and is not on the device: keep the placeholder.
    it("child_page_without_a_reference_stays_a_placeholder", function()
        local ctx = X.newContext(nil, { ["other-id"] = "01_Other.epub" })
        local out = X.renderBlocks({ block("child_page", { title = "Left out" }) }, ctx, 0)
        assert_contains(out, "sub-page: Left out")
    end)

    -- D5: database rows get no references, so their subpages stay placeholders.
    it("render_page_without_references_keeps_placeholders", function()
        local doc = X.renderPage {
            title = "Row",
            blocks = { block("child_page", { title = "Row child" }) },
        }
        assert_contains(doc, "sub-page: Row child")
    end)

    it("render_page_passes_references_through", function()
        local doc = X.renderPage {
            title = "Root",
            blocks = { block("child_page", { title = "Start" }) },
            references = { ["child_page-id"] = "01_Start & go.epub" },
        }
        assert_contains(doc, "-&gt; 01_Start &amp; go.epub")
        local ok, err = h.check_xml(doc)
        assert_true(ok, tostring(err))
    end)

    it("bookmark_becomes_a_link", function()
        local out = render({ block("bookmark", { url = "https://e.com?a=1&b=2" }) })
        assert_contains(out, 'href="https://e.com?a=1&amp;b=2"')
    end)

    it("video_is_referenced_never_downloaded", function()
        local out = render({
            block("video", { type = "external", external = { url = "https://e.com/v.mp4" } }),
        })
        assert_contains(out, "video")
        assert_contains(out, "https://e.com/v.mp4")
    end)
end)

--------------------------------------------------------------------------------
-- image discovery
--------------------------------------------------------------------------------

describe("collectImageURLs", function()
    local function img(url, kind)
        kind = kind or "file"
        local payload = { type = kind }
        payload[kind] = { url = url }
        return block("image", payload)
    end

    it("collects_in_document_order", function()
        local urls = X.collectImageURLs {
            img("https://a/1.png"),
            block("paragraph", { rich_text = rt("x") }),
            img("https://b/2.png"),
        }
        assert_eq(#urls, 2)
        assert_eq(urls[1], "https://a/1.png")
        assert_eq(urls[2], "https://b/2.png")
    end)

    it("deduplicates_repeats", function()
        local urls = X.collectImageURLs { img("https://a/1.png"), img("https://a/1.png") }
        assert_eq(#urls, 1)
    end)

    it("finds_both_external_and_file_images", function()
        local urls = X.collectImageURLs {
            img("https://a/1.png", "file"),
            img("https://b/2.png", "external"),
        }
        assert_eq(#urls, 2)
    end)

    -- The previous top-level-only scan never found these, so an image inside a
    -- toggle, column or table cell was invisible to the downloader.
    it("recurses_into_children", function()
        local urls = X.collectImageURLs {
            block("toggle", { rich_text = rt("t") }, {
                has_children = true,
                children = {
                    img("https://nested/1.png"),
                    block("column", {}, {
                        has_children = true,
                        children = { img("https://deep/2.png") },
                    }),
                },
            }),
        }
        assert_eq(#urls, 2)
        assert_eq(urls[1], "https://nested/1.png")
        assert_eq(urls[2], "https://deep/2.png")
    end)

    it("ignores_images_with_no_url", function()
        assert_eq(#X.collectImageURLs { block("image", { type = "file", file = {} }) }, 0)
        assert_eq(#X.collectImageURLs { block("image", {}) }, 0)
    end)

    it("handles_empty_and_bad_input", function()
        assert_eq(#X.collectImageURLs {}, 0)
        assert_eq(#X.collectImageURLs(nil), 0)
    end)
end)

--------------------------------------------------------------------------------
-- the mandatory fallback
--------------------------------------------------------------------------------

describe("unknown_blocks", function()
    it("salvages_rich_text_from_an_unrecognised_type", function()
        h.logger.reset()
        local out, ctx = render({
            block("some_future_notion_block", { rich_text = rt("important text") }),
        })
        assert_contains(out, "important text")
        assert_eq(ctx.unsupported["some_future_notion_block"], 1)
        assert_eq(ctx.unsupported_total, 1)
        assert_true(h.logger.logged("warn", "some_future_notion_block"),
            "an unhandled type must be logged")
    end)

    it("emits_a_visible_placeholder_when_there_is_no_text", function()
        local out, ctx = render({ block("weird_thing", {}) })
        assert_contains(out, "unsupported Notion block: weird_thing")
        assert_true(ctx.placeholders > 0)
    end)

    it("still_renders_children_of_an_unknown_block", function()
        local out = render({
            block("weird_container", {}, {
                has_children = true,
                children = { block("paragraph", { rich_text = rt("nested survives") }) },
            }),
        })
        assert_contains(out, "nested survives")
    end)

    it("nothing_returns_empty_string_silently", function()
        local out = render({ block("mystery", {}) })
        assert_true(#out > 0, "an unknown block must never render as nothing")
    end)
end)

--------------------------------------------------------------------------------
-- document
--------------------------------------------------------------------------------

describe("renderPage", function()
    it("xml_declaration_is_the_very_first_byte", function()
        local doc = X.renderPage { title = "T", blocks = {} }
        assert_eq(doc:sub(1, 5), "<?xml", "a leading newline breaks XML parsing")
    end)

    it("uses_xhtml_doctype_and_namespace", function()
        local doc = X.renderPage { title = "T", blocks = {} }
        assert_contains(doc, "XHTML 1.1")
        assert_contains(doc, 'xmlns="http://www.w3.org/1999/xhtml"')
    end)

    it("escapes_the_title_in_both_places", function()
        local doc = X.renderPage { title = "A & B", blocks = {} }
        assert_contains(doc, "<title>A &amp; B</title>")
        assert_contains(doc, "A &amp; B</h1>")
        assert_not_contains(doc, "A & B")
    end)

    it("links_the_external_stylesheet", function()
        local doc = X.renderPage { title = "T", blocks = {} }
        assert_contains(doc, 'href="style.css"')
    end)

    it("returns_context_with_toc", function()
        local _, ctx = X.renderPage {
            title = "T",
            blocks = { block("heading_1", { rich_text = rt("Chapter") }) },
        }
        assert_eq(#ctx.toc, 1)
        assert_eq(ctx.toc[1].text, "Chapter")
    end)
end)

--------------------------------------------------------------------------------
-- the two load-bearing property tests
--------------------------------------------------------------------------------

-- A representative page exercising every block category at once.
local function kitchen_sink()
    return {
        block("heading_1", { rich_text = rt("Heading text") }),
        block("paragraph", { rich_text = rt("Paragraph text") }),
        block("bulleted_list_item", { rich_text = rt("Bullet text") }),
        block("numbered_list_item", { rich_text = rt("Numbered text") }),
        block("to_do", { rich_text = rt("Todo text"), checked = true }),
        block("quote", { rich_text = rt("Quote text") }),
        block("callout", { rich_text = rt("Callout text") }),
        block("code", { rich_text = rt("Code text"), language = "lua" }),
        block("equation", { expression = "Equation text" }),
        { type = "divider", divider = {} },
        block("toggle", { rich_text = rt("Toggle text") }, {
            has_children = true,
            children = { block("paragraph", { rich_text = rt("Toggle body text") }) },
        }),
        {
            type = "table", id = "t", has_children = true,
            table = { table_width = 2, has_column_header = true },
            children = {
                { type = "table_row", table_row = { cells = { rt("Header A"), rt("Header B") } } },
                { type = "table_row", table_row = { cells = { rt("Cell C"), rt("Cell D") } } },
            },
        },
        block("some_unknown_type", { rich_text = rt("Unknown block text") }),
        block("child_page", { title = "Child page text" }),
    }
end

-- Walks the input collecting every plain_text value, then asserts each one
-- survives into the output. This is the direct executable form of the project's
-- hard requirement, and the test that would have caught the vanishing tables.
local function collect_plain_text(node, found)
    found = found or {}
    if type(node) ~= "table" then return found end
    for key, value in pairs(node) do
        if key == "plain_text" and type(value) == "string" and value ~= "" then
            found[#found + 1] = value
        elseif key == "title" and type(value) == "string" and value ~= "" then
            found[#found + 1] = value
        elseif key == "expression" and type(value) == "string" and value ~= "" then
            found[#found + 1] = value
        elseif type(value) == "table" then
            collect_plain_text(value, found)
        end
    end
    return found
end

describe("completeness", function()
    it("every_plain_text_reaches_the_output", function()
        local blocks = kitchen_sink()
        local out = render(blocks)
        local expected = collect_plain_text(blocks)
        assert_true(#expected >= 15, "fixture should be substantial, got " .. #expected)
        for _, text in ipairs(expected) do
            assert_contains(out, text, "text vanished from the rendered output")
        end
    end)

    it("holds_for_the_full_page_document_too", function()
        local blocks = kitchen_sink()
        local doc = X.renderPage { title = "Doc title text", blocks = blocks }
        for _, text in ipairs(collect_plain_text(blocks)) do
            assert_contains(doc, text)
        end
        assert_contains(doc, "Doc title text")
    end)
end)

describe("wellformed", function()
    it("kitchen_sink_page_parses_as_xml", function()
        local doc = X.renderPage { title = "T", blocks = kitchen_sink() }
        local ok, err = h.check_xml(doc)
        assert_true(ok, "generated XHTML is malformed: " .. tostring(err))
    end)

    it("hostile_text_does_not_break_the_document", function()
        local nasty = [[<script>alert("x")</script> & ' " ]] .. "\12 \0"
        local doc = X.renderPage {
            title = nasty,
            blocks = {
                block("paragraph", { rich_text = rt(nasty) }),
                block("code", { rich_text = rt(nasty) }),
                block("bookmark", { url = "https://e.com/?a=1&b=2<x>", caption = rt(nasty) }),
            },
        }
        local ok, err = h.check_xml(doc)
        assert_true(ok, "hostile input produced malformed XHTML: " .. tostring(err))
        assert_not_contains(doc, "<script>")
    end)

    it("unmapped_image_page_parses", function()
        local doc = X.renderPage {
            title = "T",
            blocks = { block("image", { type = "file", file = { url = "https://s3/a.png?x=1&y=2" } }) },
        }
        local ok, err = h.check_xml(doc)
        assert_true(ok, tostring(err))
    end)

    it("checker_itself_rejects_known_bad_input", function()
        -- Guards against the well-formedness test passing because the checker is broken.
        assert_false((h.check_xml("<p>unclosed")))
        assert_false((h.check_xml("<p></div>")))
        assert_false((h.check_xml("<p>a & b</p>")))
        assert_false((h.check_xml('<img src=unquoted/>')))
        assert_true((h.check_xml("<p>a &amp; b</p>")))
    end)
end)

--------------------------------------------------------------------------------
-- in-book links (bundle mode, D18)
--------------------------------------------------------------------------------

describe("book_links", function()
    local FOUND = "1a2b3c4d-0000-0000-0000-00000000f00d"
    local FOUND_KEY = "1a2b3c4d00000000000000000000f00d"
    local OTHER = "99999999000000000000000000000000"

    local function links()
        return { [FOUND_KEY] = { href = "c003.xhtml", title = "Foundation & co" } }
    end

    local function in_book(blocks)
        local ctx = X.newContext(nil, nil, links())
        return X.renderBlocks(blocks, ctx, 0), ctx
    end

    local function mention(id, text)
        return { { type = "mention", plain_text = text, href = "https://www.notion.so/" .. id:gsub("-", ""),
            mention = { type = "page", page = { id = id } } } }
    end

    it("a_child_page_in_the_book_is_a_link_to_its_chapter", function()
        local b = block("child_page", { title = "Foundation" })
        b.id = FOUND
        local out = in_book({ b })
        assert_contains(out, '<p><a href="c003.xhtml">-&gt; Foundation &amp; co</a></p>')
    end)

    it("a_child_page_outside_the_book_keeps_its_placeholder", function()
        local out = in_book({ block("child_page", { title = "Left out" }) })
        assert_contains(out, "[sub-page: Left out]")
    end)

    it("link_to_page_in_the_book_is_a_link", function()
        local out = in_book({ block("link_to_page", { type = "page_id", page_id = FOUND }) })
        assert_contains(out, '<a href="c003.xhtml">-&gt; Foundation &amp; co</a>')
    end)

    it("link_to_page_outside_the_book_stays_a_placeholder", function()
        local out = in_book({ block("link_to_page", { type = "page_id", page_id = OTHER }) })
        assert_contains(out, "[link_to_page]")
        assert_not_contains(out, "<a ")
    end)

    it("a_page_mention_in_the_book_links_to_its_chapter", function()
        local out = in_book({ block("paragraph", { rich_text = mention(FOUND, "Foundation") }) })
        assert_contains(out, '<a href="c003.xhtml">Foundation</a>')
        assert_not_contains(out, "notion.so")
    end)

    it("a_page_mention_outside_the_book_keeps_its_notion_link", function()
        local out = in_book({ block("paragraph", { rich_text = mention(OTHER, "Elsewhere") }) })
        assert_contains(out, 'href="https://www.notion.so/' .. OTHER .. '"')
    end)

    it("an_inline_link_to_a_chapter_by_url_becomes_in_book", function()
        for _, href in ipairs {
            "/" .. FOUND_KEY,
            "/" .. FOUND_KEY .. "#abc123",
            "https://www.notion.so/Foundation-" .. FOUND_KEY,
            "https://www.notion.so/workspace/Foundation-" .. FOUND_KEY .. "?pvs=4",
            "https://team.notion.site/Foundation-" .. FOUND_KEY,
            -- What the API returned on the device (2026-12-19).
            "https://app.notion.com/p/" .. FOUND_KEY,
        } do
            local out = in_book({ block("paragraph", { rich_text = rt("see", nil, href) }) })
            assert_contains(out, '<a href="c003.xhtml">see</a>', href)
        end
    end)

    it("an_outside_or_external_link_is_untouched", function()
        for _, href in ipairs {
            "https://example.com/" .. FOUND_KEY,
            "/" .. OTHER,
            "https://www.notion.so/Other-" .. OTHER,
        } do
            local out = in_book({ block("paragraph", { rich_text = rt("x", nil, href) }) })
            assert_contains(out, 'href="' .. X.escapeAttr(href) .. '"', href)
        end
    end)

    -- A one-page book has no links table, so nothing about it changes.
    it("a_one_page_book_renders_exactly_as_before", function()
        local b = block("child_page", { title = "Foundation" })
        b.id = FOUND
        local blocks = {
            b,
            block("link_to_page", { type = "page_id", page_id = FOUND }),
            block("paragraph", { rich_text = mention(FOUND, "Foundation") }),
        }
        local out = render(blocks)
        assert_contains(out, "[sub-page: Foundation]")
        assert_contains(out, "[link_to_page]")
        assert_contains(out, 'href="https://www.notion.so/' .. FOUND_KEY .. '"')
        assert_not_contains(out, "c003.xhtml")
    end)

    it("a_notice_renders_as_a_visible_placeholder", function()
        local doc, ctx = X.renderPage { title = "T", blocks = {}, notice = "could not be fetched" }
        assert_contains(doc, '<p class="ns-placeholder">[could not be fetched]</p>')
        assert_eq(ctx.placeholders, 1)
        local ok, why = h.check_xml(doc)
        assert_true(ok, why)
    end)

    it("linked_output_is_well_formed", function()
        local b = block("child_page", { title = "Foundation" })
        b.id = FOUND
        local doc = X.renderPage {
            title = "T", links = links(),
            blocks = { b, block("paragraph", { rich_text = mention(FOUND, "F <&>") }) },
        }
        local ok, why = h.check_xml(doc)
        assert_true(ok, why)
    end)
end)

--------------------------------------------------------------------------------
-- table of contents, Mermaid (pre-release fixes)
--------------------------------------------------------------------------------

describe("table_of_contents", function()
    local function page(blocks)
        return X.renderPage { title = "T", blocks = blocks }
    end

    -- It used to be a bare "[table_of_contents]" placeholder.
    it("lists_the_pages_headings_as_links", function()
        local doc, ctx = page {
            block("table_of_contents", { color = "default" }),
            block("heading_1", { rich_text = rt("One") }),
            block("paragraph", { rich_text = rt("text") }),
            block("heading_2", { rich_text = rt("Two & more") }),
            block("heading_3", { rich_text = rt("Three") }),
        }
        assert_not_contains(doc, "[table_of_contents]")
        assert_eq(ctx.placeholders, 0)
        assert_contains(doc, '<div class="ns-toc">')
        assert_contains(doc, '<p class="ns-toc-1"><a href="#h1">One</a></p>')
        assert_contains(doc, '<p class="ns-toc-2"><a href="#h2">Two &amp; more</a></p>')
        assert_contains(doc, '<p class="ns-toc-3"><a href="#h3">Three</a></p>')
        -- Where the block was, before the headings.
        assert_true(doc:find("ns-toc", 1, true) < doc:find('<h1 id="h1">', 1, true))
        local ok, err = h.check_xml(doc)
        assert_true(ok, tostring(err))
    end)

    it("finds_headings_nested_in_other_blocks", function()
        local doc = page {
            block("table_of_contents", {}),
            block("toggle", { rich_text = rt("Fold") }, { has_children = true, children = {
                block("heading_2", { rich_text = rt("Inside") }),
            } }),
        }
        assert_contains(doc, '<a href="#h1">Inside</a>')
    end)

    it("a_page_without_headings_shows_nothing", function()
        local doc, ctx = page {
            block("table_of_contents", {}),
            block("paragraph", { rich_text = rt("text") }),
        }
        assert_not_contains(doc, "ns-toc")
        assert_not_contains(doc, "<!--")
        assert_eq(ctx.placeholders, 0)
    end)

    -- PR #22 review F4: a heading of spaces only has nothing to link.
    it("a_blank_heading_is_left_out", function()
        local doc = page {
            block("table_of_contents", {}),
            block("heading_1", { rich_text = rt("   ") }),
            block("heading_1", { rich_text = rt("Real") }),
        }
        assert_not_contains(doc, '<a href="#h1">')
        assert_contains(doc, '<a href="#h2">Real</a>')
    end)

    -- PR #22 review F2.
    it("a_percent_sign_in_a_heading_and_two_toc_blocks", function()
        local doc = page {
            block("table_of_contents", {}),
            block("heading_1", { rich_text = rt("50% done (%1)") }),
            block("table_of_contents", {}),
        }
        local _, count = doc:gsub('<div class="ns%-toc">', "")
        assert_eq(count, 2)
        assert_contains(doc, '<a href="#h1">50% done (%1)</a>')
        local ok, err = h.check_xml(doc)
        assert_true(ok, tostring(err))
    end)

    it("a_toc_inside_containers_stays_well_formed", function()
        for _, with_heading in ipairs({ true, false }) do
            local blocks = {
                block("column_list", {}, { has_children = true, children = {
                    block("column", {}, { has_children = true, children = {
                        block("table_of_contents", {}),
                    } }),
                } }),
                block("bulleted_list_item", { rich_text = rt("item") }, { has_children = true,
                    children = { block("table_of_contents", {}) } }),
                block("toggle", { rich_text = rt("Fold") }, { has_children = true,
                    children = { block("table_of_contents", {}) } }),
            }
            if with_heading then blocks[#blocks + 1] = block("heading_2", { rich_text = rt("H") }) end
            local doc = page(blocks)
            local ok, err = h.check_xml(doc)
            assert_true(ok, tostring(err))
            assert_not_contains(doc, "<!--")
            local _, count = doc:gsub('<a href="#h1">H</a>', "")
            assert_eq(count, with_heading and 3 or 0)
        end
    end)

    -- A bundle renders each chapter on its own: its contents are its own.
    it("each_page_lists_only_its_own_headings", function()
        local one = page { block("table_of_contents", {}), block("heading_1", { rich_text = rt("Alpha") }) }
        local two = page { block("table_of_contents", {}), block("heading_1", { rich_text = rt("Beta") }) }
        assert_contains(one, '<a href="#h1">Alpha</a>')
        assert_not_contains(one, "Beta")
        assert_contains(two, '<a href="#h1">Beta</a>')
        assert_not_contains(two, "Alpha")
    end)

    it("an_empty_heading_is_left_out", function()
        local doc = page {
            block("table_of_contents", {}),
            block("heading_1", { rich_text = {} }),
            block("heading_1", { rich_text = rt("Real") }),
        }
        assert_not_contains(doc, '<a href="#h1">')
        assert_contains(doc, '<a href="#h2">Real</a>')
    end)

    -- Page text can never become the marker: "<" is always escaped.
    it("text_that_looks_like_the_marker_stays_text", function()
        local doc = page {
            block("paragraph", { rich_text = rt("<!--ns-toc-->") }),
            block("heading_1", { rich_text = rt("One") }),
        }
        assert_contains(doc, "&lt;!--ns-toc--&gt;")
        assert_not_contains(doc, "ns-toc\">")
    end)

    it("the_stylesheet_indents_the_levels", function()
        assert_contains(X.STYLESHEET, ".ns-toc-2")
        assert_contains(X.STYLESHEET, ".ns-toc-3")
    end)
end)

-- D23: no renderer on the device, so the code stays, labelled.
describe("mermaid", function()
    it("labels_a_mermaid_block_as_a_diagram_shown_as_code", function()
        local out = render({
            block("code", { rich_text = rt("graph TD; A-->B"), language = "mermaid" }),
        })
        assert_contains(out, "Mermaid diagram (shown as code)")
        assert_contains(out, '<pre><code class="language-mermaid">graph TD; A--&gt;B</code></pre>')
        assert_true(out:find("Mermaid diagram", 1, true) < out:find("<pre>", 1, true))
    end)

    it("other_code_has_no_label", function()
        local out = render({ block("code", { rich_text = rt("x"), language = "lua" }) })
        assert_not_contains(out, "diagram")
    end)
end)

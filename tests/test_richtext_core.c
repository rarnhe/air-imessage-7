#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "../src/richtext/air_markdown_core.h"
#include "../src/richtext/air_math_layout_core.h"

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

static bool block_has_style(const air_md_block_t *blk, unsigned int flag, const char *substr) {
    if (!blk || !blk->text) return false;
    size_t slen = substr ? strlen(substr) : 0;
    for (size_t i = 0; i < blk->span_count; i++) {
        const air_md_span_t *sp = &blk->spans[i];
        if (!substr) {
            if ((sp->style & flag) == flag) return true;
            continue;
        }
        if (sp->length == slen && sp->offset + slen <= blk->text_len &&
            memcmp(blk->text + sp->offset, substr, slen) == 0) {
            unsigned int combined = 0;
            for (size_t j = 0; j < blk->span_count; j++) {
                const air_md_span_t *other = &blk->spans[j];
                if (other->offset <= sp->offset &&
                    other->offset + other->length >= sp->offset + sp->length) {
                    combined |= other->style;
                }
            }
            if ((combined & flag) == flag) {
                return true;
            }
        }
    }
    return false;
}

static bool doc_has_math_latex(const air_md_doc_t *doc, bool is_display, const char *expected_latex) {
    unsigned int flag = is_display ? AIR_MD_STYLE_MATH_DISPLAY : AIR_MD_STYLE_MATH_INLINE;
    for (size_t b = 0; b < doc->block_count; b++) {
        const air_md_block_t *blk = &doc->blocks[b];
        for (size_t s = 0; s < blk->span_count; s++) {
            const air_md_span_t *sp = &blk->spans[s];
            if ((sp->style & flag) != 0 && sp->latex && strcmp(sp->latex, expected_latex) == 0) {
                return true;
            }
        }
        for (size_t r = 0; r < blk->table_row_count; r++) {
            const air_md_table_row_t *row = &blk->table_rows[r];
            for (size_t c = 0; c < row->cell_count; c++) {
                const air_md_table_cell_t *cell = &row->cells[c];
                for (size_t s = 0; s < cell->span_count; s++) {
                    const air_md_span_t *sp = &cell->spans[s];
                    if ((sp->style & flag) != 0 && sp->latex && strcmp(sp->latex, expected_latex) == 0) {
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

/* Group 1: Markdown (plain, H1-H6, bold/italic/bold+italic, code, lists, quotes, tables, links, CJK, Emoji, HTML) */
static void test_group1_markdown(void) {
    assert(air_richtext_detect_kind(NULL) == AIR_RICHTEXT_KIND_PLAIN);
    assert(air_richtext_detect_kind("") == AIR_RICHTEXT_KIND_PLAIN);
    assert(air_richtext_detect_kind("hello world") == AIR_RICHTEXT_KIND_PLAIN);
    assert(air_richtext_detect_kind("a < b && c > d") == AIR_RICHTEXT_KIND_PLAIN);

    /* Plain fast-path check */
    air_md_doc_t plain_doc;
    assert(air_md_parse("Just a normal message without formatting.", &plain_doc) == true);
    assert(plain_doc.used_fast_path == true);
    assert(plain_doc.block_count == 1);
    assert(plain_doc.blocks[0].type == AIR_MD_BLOCK_PARAGRAPH);
    air_md_doc_free(&plain_doc);

    /* Full Markdown document */
    const char *md =
        "# H1 Title\n"
        "## H2 Title\n"
        "### H3 Title\n"
        "#### H4 Title\n"
        "##### H5 Title\n"
        "###### H6 Title\n"
        "Hello **粗体** *斜体* ***粗斜体*** ~~删除~~ `code` [链接](https://example.com/a) 🚀\n"
        "> Quoted text\n"
        "- Unordered item\n"
        "1. Ordered item\n"
        "- [x] Done task\n"
        "```c\n"
        "int x = 1;\n"
        "```\n"
        "| ColA | ColB |\n"
        "| :--- | ---: |\n"
        "| 左对齐 | 右对齐 |\n";

    air_md_doc_t doc;
    assert(air_md_parse(md, &doc) == true);
    assert(doc.used_fast_path == false);
    assert(doc.heading_count == 6);
    assert(doc.code_block_count == 1);
    assert(doc.table_count == 1);
    assert(doc.link_count == 1);

    for (int lvl = 1; lvl <= 6; lvl++) {
        assert(doc.blocks[lvl - 1].type == AIR_MD_BLOCK_HEADING);
        assert(doc.blocks[lvl - 1].level == lvl);
    }

    const air_md_block_t *p = &doc.blocks[6];
    assert(p->type == AIR_MD_BLOCK_PARAGRAPH);
    assert(block_has_style(p, AIR_MD_STYLE_BOLD, "粗体"));
    assert(block_has_style(p, AIR_MD_STYLE_ITALIC, "斜体"));
    assert(block_has_style(p, AIR_MD_STYLE_BOLD | AIR_MD_STYLE_ITALIC, "粗斜体"));
    assert(block_has_style(p, AIR_MD_STYLE_STRIKETHROUGH, "删除"));
    assert(block_has_style(p, AIR_MD_STYLE_CODE, "code"));
    assert(block_has_style(p, AIR_MD_STYLE_LINK, "链接"));
    assert(strstr(p->text, "\xF0\x9F\x9A\x80") != NULL); /* 🚀 preserved */

    /* Check link URL */
    bool found_url = false;
    for (size_t i = 0; i < p->span_count; i++) {
        if ((p->spans[i].style & AIR_MD_STYLE_LINK) != 0 && p->spans[i].url &&
            strcmp(p->spans[i].url, "https://example.com/a") == 0) {
            found_url = true;
        }
    }
    assert(found_url);

    assert(doc.blocks[7].type == AIR_MD_BLOCK_QUOTE);
    assert(doc.blocks[8].type == AIR_MD_BLOCK_LIST_ITEM && !doc.blocks[8].list_ordered);
    assert(doc.blocks[9].type == AIR_MD_BLOCK_LIST_ITEM && doc.blocks[9].list_ordered);
    assert(doc.blocks[10].type == AIR_MD_BLOCK_LIST_ITEM && doc.blocks[10].is_task && doc.blocks[10].task_checked);
    assert(doc.blocks[11].type == AIR_MD_BLOCK_CODE && doc.blocks[11].code_lang && strcmp(doc.blocks[11].code_lang, "c") == 0);
    assert(strcmp(doc.blocks[11].text, "int x = 1;") == 0);

    const air_md_block_t *tbl = &doc.blocks[12];
    assert(tbl->type == AIR_MD_BLOCK_TABLE);
    assert(tbl->table_col_count == 2);
    assert(tbl->table_row_count == 2);
    assert(tbl->table_rows[0].is_header == true);
    assert(strcmp(tbl->table_rows[0].cells[0].text, "ColA") == 0);
    assert(tbl->table_rows[1].is_header == false);
    assert(tbl->table_rows[1].cells[0].align == AIR_MD_ALIGN_LEFT);
    assert(tbl->table_rows[1].cells[1].align == AIR_MD_ALIGN_RIGHT);
    assert(strcmp(tbl->table_rows[1].cells[0].text, "左对齐") == 0);

    air_md_doc_free(&doc);

    /* HTML detection & sanitization */
    assert(air_richtext_detect_kind("<b>Bold</b> text") == AIR_RICHTEXT_KIND_HTML);
    char out[1024];
    const char *dirty =
        "<p><b>Hello</b> <script>alert('xss')</script>"
        "<iframe src=\"https://evil.test\"></iframe>"
        "<span style=\"color: #ff0\" onclick=\"steal()\">Warn</span> "
        "<a href=\"javascript:alert(1)\">Bad</a> "
        "<a href=\"https://example.com\" onmouseover=\"x()\">Good</a><br/></p>";
    int len = air_richtext_sanitize_html(dirty, out, sizeof(out));
    assert(len > 0);
    assert(strstr(out, "<script") == NULL);
    assert(strstr(out, "alert") == NULL);
    assert(strstr(out, "<iframe") == NULL);
    assert(strstr(out, "onclick") == NULL);
    assert(strstr(out, "javascript:") == NULL);
    assert(strstr(out, "<b>Hello</b>") != NULL);
    assert(strstr(out, "<a href=\"https://example.com\">Good</a>") != NULL);
}

/* Group 2: Math syntax ($E=mc^2$, \frac, quadratic, \sqrt, \sum, \int, \lim, pmatrix, \(..\), \[..\]) */
static void test_group2_math_syntax(void) {
    assert(air_richtext_detect_kind("$E=mc^2$") == AIR_RICHTEXT_KIND_MATH_ONLY);
    assert(air_richtext_detect_kind("$$\\frac{a}{b}$$") == AIR_RICHTEXT_KIND_MATH_ONLY);
    assert(air_richtext_detect_kind("\\(\\sqrt{x+1}\\)") == AIR_RICHTEXT_KIND_MATH_ONLY);
    assert(air_richtext_detect_kind("\\[\\sum_{i=1}^n i\\]") == AIR_RICHTEXT_KIND_MATH_ONLY);

    const char *cases[] = {
        "$E=mc^2$",
        "$\\frac{a}{b}$",
        "$$x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}$$",
        "$\\sqrt{a_1^2 + b_2^2}$",
        "$$\\sum_{i=1}^{n} i^2 = \\frac{n(n+1)(2n+1)}{6}$$",
        "$$\\int_{0}^{\\infty} e^{-x} \\, dx = 1$$",
        "$\\lim_{x \\to 0} \\frac{\\sin x}{x} = 1$",
        "$$\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}$$",
        "\\(a_1 * b_2 + c_3\\)",
        "\\[\\frac{\\partial f}{\\partial x}\\]"
    };

    AirMathComplexityLimits lim = air_math_default_limits();
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        air_md_doc_t doc;
        assert(air_md_parse(cases[i], &doc) == true);
        assert(doc.inline_math_count + doc.display_math_count == 1);
        /* Verify extracted latex passes complexity check and retains backslashes / underscores */
        bool found_valid = false;
        for (size_t b = 0; b < doc.block_count; b++) {
            for (size_t s = 0; s < doc.blocks[b].span_count; s++) {
                const air_md_span_t *sp = &doc.blocks[b].spans[s];
                if ((sp->style & (AIR_MD_STYLE_MATH_INLINE | AIR_MD_STYLE_MATH_DISPLAY)) != 0) {
                    assert(sp->latex != NULL && sp->latex[0] != '\0');
                    assert(air_math_check_complexity(sp->latex, strlen(sp->latex), &lim) == AIR_MATH_FALLBACK_NONE);
                    found_valid = true;
                }
            }
        }
        assert(found_valid);
        air_md_doc_free(&doc);
    }

    /* Ensure underscores and asterisks inside math are NOT converted to emphasis */
    air_md_doc_t doc;
    assert(air_md_parse("$a_1 + b_2 * c_3$", &doc) == true);
    assert(doc.inline_math_count == 1);
    assert(doc_has_math_latex(&doc, false, "a_1 + b_2 * c_3"));
    air_md_doc_free(&doc);
}

/* Group 3: Mixed layout (Pythagorean, Emoji + math, Quadratic heading + display formula) */
static void test_group3_mixed_layout(void) {
    const char *mixed =
        "## 一元二次方程求根公式\n"
        "勾股定理：$a^2 + b^2 = c^2$，其中 $c$ 为斜边 🚀。\n"
        "$$x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}$$\n"
        "- 判别式 🎯 $\\Delta = b^2 - 4ac$\n";

    air_md_doc_t doc;
    assert(air_md_parse(mixed, &doc) == true);
    assert(doc.heading_count == 1);
    assert(doc.inline_math_count == 3);
    assert(doc.display_math_count == 1);
    assert(doc.block_count >= 3);
    assert(doc.blocks[0].type == AIR_MD_BLOCK_HEADING && doc.blocks[0].level == 2);
    assert(doc_has_math_latex(&doc, false, "a^2 + b^2 = c^2"));
    assert(doc_has_math_latex(&doc, false, "c"));
    assert(doc_has_math_latex(&doc, true, "x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}"));
    assert(doc_has_math_latex(&doc, false, "\\Delta = b^2 - 4ac"));
    air_md_doc_free(&doc);

    /* Emoji + inline math UTF-16 alignment check */
    const char *emoji_math = "\xF0\x9F\x9A\x80 $E=mc^2$ \xF0\x9F\x8E\xAF";
    assert(air_md_parse(emoji_math, &doc) == true);
    assert(doc.inline_math_count == 1);
    assert(doc_has_math_latex(&doc, false, "E=mc^2"));
    assert(doc.blocks[0].span_count == 1);
    size_t u16_off = air_utf8_to_utf16_offset(doc.blocks[0].text, doc.blocks[0].text_len, doc.blocks[0].spans[0].offset);
    assert(u16_off == 3); /* 🚀 (2) + space (1) */
    air_md_doc_free(&doc);
}

/* Group 4: Adversarial / Edge Inputs */
static void test_group4_edge_inputs(void) {
    /* 1. Currency must NOT become math */
    const char *currencies[] = {
        "$5",
        "$10",
        "$100",
        "Total price is $5, then $10, and finally $100.",
        "Save $50 when spending $200 today!"
    };
    for (size_t i = 0; i < sizeof(currencies) / sizeof(currencies[0]); i++) {
        air_md_doc_t doc;
        assert(air_md_parse(currencies[i], &doc) == true);
        assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
        air_md_doc_free(&doc);
    }

    /* 2. Escaped dollar signs must NOT become math */
    {
        air_md_doc_t doc;
        assert(air_md_parse("Escaped \\$E=mc^2\\$ stays literal", &doc) == true);
        assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
        air_md_doc_free(&doc);
    }

    /* 3. JSON configs must stay PLAIN */
    const char *json_cfg =
        "{\n"
        "  \"banner\": {\"top_offset_ratio\": 0.9, \"font_size\": 15},\n"
        "  \"asrUrl\": \"https://example.org/asr\",\n"
        "  \"wakePrefixes\": [\"$wake\"]\n"
        "}";
    assert(air_richtext_detect_kind(json_cfg) == AIR_RICHTEXT_KIND_PLAIN);
    {
        air_md_doc_t doc;
        assert(air_md_parse(json_cfg, &doc) == true);
        assert(doc.used_fast_path == true);
        assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
        air_md_doc_free(&doc);
    }

    /* 4. Math inside inline code or fenced code blocks must NOT be parsed as math */
    {
        air_md_doc_t doc;
        const char *code_math =
            "Inline `$E=mc^2$` and\n"
            "```latex\n"
            "$$\\frac{1}{2}$$\n"
            "\\(x+y\\)\n"
            "```\n";
        assert(air_md_parse(code_math, &doc) == true);
        assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
        assert(doc.code_block_count == 1);
        air_md_doc_free(&doc);
    }

    /* 5. Unclosed delimiters preserve original text */
    const char *unclosed[] = {
        "Unclosed $E=mc^2",
        "Unclosed \\(a + b",
        "Unclosed \\[x^2 + y^2",
        "Unclosed $$\\frac{1}{2}"
    };
    for (size_t i = 0; i < sizeof(unclosed) / sizeof(unclosed[0]); i++) {
        air_md_doc_t doc;
        assert(air_md_parse(unclosed[i], &doc) == true);
        assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
        air_md_doc_free(&doc);
    }

    /* 6. Empty math delimiters */
    {
        air_md_doc_t doc;
        assert(air_md_parse("$$   $$ and \\(  \\) and $ $", &doc) == true);
        assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
        air_md_doc_free(&doc);
    }

    /* 7. Special Unicode (CJK + ZWJ emoji + RTL Arabic + combining accents) */
    {
        air_md_doc_t doc;
        const char *unicode_mix = "e\xCC\x81 \xD9\x85\xD8\xB1\xD8\xAD\xD8\xA8\xD8\xA7 \xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x92\xBB **$x_1$**";
        assert(air_md_parse(unicode_mix, &doc) == true);
        assert(doc.block_count == 1);
        air_md_doc_free(&doc);
    }

    /* 8. Invalid LaTeX / unknown command / unbalanced brace / oversized matrix / too long -> safe complexity rejection */
    AirMathComplexityLimits lim = air_math_default_limits();
    assert(air_math_check_complexity("\\frac{a}{b", 10, &lim) == AIR_MATH_FALLBACK_PARSE_ERROR);
    assert(air_math_check_complexity("", 0, &lim) == AIR_MATH_FALLBACK_EMPTY);
    assert(air_math_check_complexity("\\unknowncommand{123}", 20, &lim) == AIR_MATH_FALLBACK_NONE);

    /* 9. HTML blocks inside Markdown must never silently drop visible user text */
    {
        air_md_doc_t doc;
        assert(air_md_parse("hello **world**\n\n<div>secret text</div>\n\nbye", &doc) == true);
        assert(doc.block_count == 3);
        assert(strstr(doc.blocks[0].text, "hello world") != NULL);
        assert(strstr(doc.blocks[1].text, "secret text") != NULL);
        assert(strstr(doc.blocks[2].text, "bye") != NULL);
        air_md_doc_free(&doc);
    }
    {
        air_md_doc_t doc;
        assert(air_md_parse("<!-- c --> **m**", &doc) == true);
        assert(doc.block_count == 1);
        assert(strstr(doc.blocks[0].text, "**m**") != NULL);
        air_md_doc_free(&doc);
    }
    {
        air_md_doc_t doc;
        assert(air_md_parse("<div>\n**x** $a$\n</div>", &doc) == true);
        assert(doc.block_count == 1);
        assert(strstr(doc.blocks[0].text, "**x**") != NULL);
        assert(doc.inline_math_count == 1);
        assert(doc_has_math_latex(&doc, false, "a"));
        air_md_doc_free(&doc);
    }
    {
        air_md_doc_t doc;
        assert(air_md_parse("hello\n\n<script>alert(1)</script>\n\nworld", &doc) == true);
        assert(doc.block_count == 2);
        assert(strcmp(doc.blocks[0].text, "hello") == 0);
        assert(strcmp(doc.blocks[1].text, "world") == 0);
        air_md_doc_free(&doc);
    }
    {
        air_md_doc_t doc;
        assert(air_md_parse("<div>a < b</div>", &doc) == true);
        assert(doc.block_count == 1);
        assert(strcmp(doc.blocks[0].text, "a < b") == 0);
        air_md_doc_free(&doc);
    }
}

/* Group 7: Stress benchmarks (1000 plain, 500 markdown, 200 math, repeated formula, many distinct formulas) */
static void test_group7_stress(void) {
    /* 1. 1000 plain messages */
    double t0 = now_ms();
    for (int i = 0; i < 1000; i++) {
        char buf[128];
        snprintf(buf, sizeof(buf), "Plain message #%d with normal text and price $%d.", i, (i % 90) + 10);
        air_md_doc_t doc;
        assert(air_md_parse(buf, &doc) == true);
        assert(doc.used_fast_path == true);
        air_md_doc_free(&doc);
    }
    double t_plain = now_ms() - t0;

    /* 2. 500 Markdown messages */
    t0 = now_ms();
    for (int i = 0; i < 500; i++) {
        char buf[256];
        snprintf(buf, sizeof(buf),
                 "## Item %d\n- **Bold** and *italic* with `code_%d`\n> Quote line %d\n",
                 i, i, i);
        air_md_doc_t doc;
        assert(air_md_parse(buf, &doc) == true);
        assert(doc.heading_count == 1);
        air_md_doc_free(&doc);
    }
    double t_md = now_ms() - t0;

    /* 3. 200 math messages */
    t0 = now_ms();
    AirMathComplexityLimits lim = air_math_default_limits();
    for (int i = 0; i < 200; i++) {
        char buf[256];
        snprintf(buf, sizeof(buf),
                 "Formula %d: $E_%d = m c^2 + \\frac{%d}{x}$ and $$\\sum_{k=1}^{%d} k$$",
                 i, i, i + 1, (i % 20) + 1);
        air_md_doc_t doc;
        assert(air_md_parse(buf, &doc) == true);
        assert(doc.inline_math_count == 1 && doc.display_math_count == 1);
        for (size_t b = 0; b < doc.block_count; b++) {
            for (size_t s = 0; s < doc.blocks[b].span_count; s++) {
                const air_md_span_t *sp = &doc.blocks[b].spans[s];
                if (sp->latex) {
                    assert(air_math_check_complexity(sp->latex, strlen(sp->latex), &lim) == AIR_MATH_FALLBACK_NONE);
                }
            }
        }
        air_md_doc_free(&doc);
    }
    double t_math = now_ms() - t0;

    /* 4. Same formula repeated 1000x + cache key build */
    const char *same = "$$x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}$$";
    t0 = now_ms();
    char key[AIR_CACHE_KEY_BUF_SIZE];
    for (int i = 0; i < 1000; i++) {
        air_md_doc_t doc;
        assert(air_md_parse(same, &doc) == true);
        assert(doc.display_math_count == 1);
        AirCacheKeyParams kp = {
            .content = same,
            .contentLen = strlen(same),
            .fontName = "latinmodern-math",
            .fontSize = 16.0,
            .contentKind = AIR_RICHTEXT_KIND_MATH_ONLY,
            .mathMode = AIR_MATH_MODE_DISPLAY,
            .maxWidth = 220.0,
            .textColorRGBA = 0xFFFFFFFFu,
            .isOutgoing = true,
            .renderVersion = AIR_RICHTEXT_RENDER_VERSION
        };
        assert(air_richtext_build_cache_key(&kp, key, sizeof(key)) == true);
        air_md_doc_free(&doc);
    }
    double t_repeat = now_ms() - t0;

    /* 5. 500 distinct formulas */
    t0 = now_ms();
    for (int i = 0; i < 500; i++) {
        char f[128];
        snprintf(f, sizeof(f), "$\\frac{x^{%d} + %d}{\\sqrt{y^2 + %d}}$", (i % 12) + 1, i, (i % 30) + 1);
        air_md_doc_t doc;
        assert(air_md_parse(f, &doc) == true);
        assert(doc.inline_math_count == 1);
        air_md_doc_free(&doc);
    }
    double t_distinct = now_ms() - t0;

    printf("[PERF] stress_1000_plain=%.2f ms, stress_500_md=%.2f ms, stress_200_math=%.2f ms, stress_1000_repeat=%.2f ms, stress_500_distinct=%.2f ms\n",
           t_plain, t_md, t_math, t_repeat, t_distinct);
}

static void test_user_testmd_sample_and_pure_json(void) {
    const char *test_md =
        "# 一元二次方程与混合测试\n\n"
        "根据**勾股定理**，有 $a^2+b^2=c^2$。当 $x=2$ 时，$y=x^2=4$。😊\n\n"
        "对于 $ax^2+bx+c=0$，其求根公式为：\n\n"
        "$$\n"
        "x=\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}\n"
        "$$\n\n"
        "求和与积分：$\\sum_{i=1}^{n}i=\\frac{n(n+1)}{2}$，$\\int_0^\\infty e^{-x}\\,dx=1$，$\\lim_{x\\to0}\\frac{\\sin x}{x}=1$。\n\n"
        "$$\n"
        "\\begin{pmatrix}\n"
        "a & b \\\\\n"
        "c & d\n"
        "\\end{pmatrix}\n"
        "$$\n\n"
        "> 价格防误判：今天花了 $5，明天预计花 $10，总价为 $100。\n"
        "> 代码防误判：行内 `$x^2$` 保持原文。\n\n"
        "```tex\n"
        "$E=mc^2$\n"
        "```\n";

    air_md_doc_t doc;
    assert(air_md_parse(test_md, &doc) == true);
    assert(doc.used_fast_path == false);
    assert(doc.heading_count == 1);
    assert(doc.code_block_count == 1);
    assert(doc.inline_math_count == 7);
    assert(doc.display_math_count == 2);

    assert(doc_has_math_latex(&doc, false, "a^2+b^2=c^2"));
    assert(doc_has_math_latex(&doc, false, "x=2"));
    assert(doc_has_math_latex(&doc, false, "y=x^2=4"));
    assert(doc_has_math_latex(&doc, false, "ax^2+bx+c=0"));
    assert(doc_has_math_latex(&doc, false, "\\sum_{i=1}^{n}i=\\frac{n(n+1)}{2}"));
    assert(doc_has_math_latex(&doc, false, "\\int_0^\\infty e^{-x}\\,dx=1"));
    assert(doc_has_math_latex(&doc, false, "\\lim_{x\\to0}\\frac{\\sin x}{x}=1"));
    assert(doc_has_math_latex(&doc, true, "x=\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}"));
    assert(doc_has_math_latex(&doc, true, "\\begin{pmatrix}\na & b \\\\\nc & d\n\\end{pmatrix}"));

    /* Ensure currency and code spans in test.md were NOT misparsed as math */
    assert(!doc_has_math_latex(&doc, false, "E=mc^2"));
    assert(!doc_has_math_latex(&doc, false, "x^2"));
    assert(!doc_has_math_latex(&doc, false, "5"));
    assert(!doc_has_math_latex(&doc, false, "10"));
    assert(!doc_has_math_latex(&doc, false, "100"));

    /* Verify complexity guard passes for all extracted formulas in test.md */
    AirMathComplexityLimits lim = air_math_default_limits();
    for (size_t b = 0; b < doc.block_count; b++) {
        for (size_t s = 0; s < doc.blocks[b].span_count; s++) {
            const air_md_span_t *sp = &doc.blocks[b].spans[s];
            if (sp->latex) {
                assert(air_math_check_complexity(sp->latex, strlen(sp->latex), &lim) == AIR_MATH_FALLBACK_NONE);
            }
        }
    }
    air_md_doc_free(&doc);

    /* Pure 3-field deepseek.json must stay PLAIN and never trigger Markdown/math */
    const char *deepseek_json =
        "{\n"
        "  \"llmUrl\": \"https://api.deepseek.com\",\n"
        "  \"llmApiKey\": \"\",\n"
        "  \"llmModel\": \"deepseek-flash\"\n"
        "}\n";
    const char *deepseek_json_key =
        "{\n"
        "  \"llmUrl\": \"https://api.deepseek.com\",\n"
        "  \"llmApiKey\": \"sk-secret-value\",\n"
        "  \"llmModel\": \"deepseek-flash\"\n"
        "}\n";
    assert(air_richtext_detect_kind(deepseek_json) == AIR_RICHTEXT_KIND_PLAIN);
    assert(air_richtext_is_json_document(deepseek_json, strlen(deepseek_json)) == true);
    assert(air_md_parse(deepseek_json, &doc) == true);
    assert(doc.used_fast_path == true);
    assert(doc.inline_math_count == 0 && doc.display_math_count == 0);
    air_md_doc_free(&doc);

    assert(air_richtext_detect_kind(deepseek_json_key) == AIR_RICHTEXT_KIND_PLAIN);
    assert(air_richtext_is_json_document(deepseek_json_key, strlen(deepseek_json_key)) == true);

    /* Conversation-level richtext bypass policy */
    assert(air_is_protected_config_account("config@airbanner7") == true);
    assert(air_is_protected_config_account("config@airvoice7") == true);
    assert(air_is_protected_config_account("deepseek@airimessage7") == false);
    assert(air_is_protected_config_account("test@airimessage7") == false);
    assert(air_is_deepseek_account("iMessage;-;mailto:DeepSeek@AirImessage7") == true);
    assert(air_is_pure_json_object_text(deepseek_json, strlen(deepseek_json)) == true);
    assert(air_is_pure_json_object_text("  {\"llmModel\":\"deepseek-flash\"}  ", 32) == true);
    assert(air_is_pure_json_object_text(test_md, strlen(test_md)) == false);

    assert(air_should_bypass_richtext_for_conversation("config@airbanner7", "# Title $x$", 11) == true);
    assert(air_should_bypass_richtext_for_conversation("config@airvoice7", "# Title $x$", 11) == true);
    assert(air_should_bypass_richtext_for_conversation("deepseek@airimessage7", deepseek_json, strlen(deepseek_json)) == true);
    assert(air_should_bypass_richtext_for_conversation("iMessage;-;deepseek@airimessage7", deepseek_json_key, strlen(deepseek_json_key)) == true);
    const char *ds_md_reply = "# 推导\n\n公式 $a^2+b^2=c^2$";
    assert(air_should_bypass_richtext_for_conversation("deepseek@airimessage7", ds_md_reply, strlen(ds_md_reply)) == false);
    assert(air_should_bypass_richtext_for_conversation("test@airimessage7", test_md, strlen(test_md)) == false);
    assert(air_should_bypass_richtext_for_conversation("test@airimessage7", "{\"a\":1}", 7) == false);
}

static void test_ast_serialization_and_native_html_to_md(void) {
    /* 1. Pure-native HTML to Markdown (zero WebKit NSHTMLTextDocumentType) */
    assert(air_richtext_html_to_markdown_alloc(NULL) == NULL);
    const char *html =
        "<h1>标题</h1>"
        "<p>Hello <b>bold</b>, <em>italic</em> &amp; <code>x^2</code></p>"
        "<pre>$E=mc^2$</pre>"
        "<ul><li>Item 1</li></ul>"
        "<a href=\"https://example.com\">ok</a>"
        "<a href=\"javascript:alert(1)\">bad</a>"
        "<script>evil()</script>";
    char *md = air_richtext_html_to_markdown_alloc(html);
    assert(md != NULL);
    assert(strstr(md, "# 标题") != NULL);
    assert(strstr(md, "**bold**") != NULL);
    assert(strstr(md, "*italic*") != NULL);
    assert(strstr(md, "`x^2`") != NULL);
    assert(strstr(md, "```") != NULL);
    assert(strstr(md, "- Item 1") != NULL);
    assert(strstr(md, "[ok](https://example.com)") != NULL);
    assert(strstr(md, "javascript:") == NULL);
    assert(strstr(md, "evil()") == NULL);
    free(md);

    /* 2. Fenced code block code_lang propagation + L2 AST binary round-trip */
    const char *rich_sample =
        "# 一元二次方程与混合测试\n\n"
        "公式 $a^2+b^2=c^2$ 与 **粗体**。\n\n"
        "$$\nx=\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}\n$$\n\n"
        "| Col1 | Col2 |\n"
        "| :--- | ---: |\n"
        "| [link](https://example.org) | $y=2$ |\n\n"
        "```tex\n$E=mc^2$\n```\n\n"
        "```\nplain code\n```\n";

    air_md_doc_t doc;
    assert(air_md_parse(rich_sample, &doc) == true);
    assert(doc.heading_count == 1);
    assert(doc.code_block_count == 2);
    assert(doc.table_count == 1);
    assert(doc.link_count == 1);
    assert(doc.inline_math_count == 2);
    assert(doc.display_math_count == 1);

    /* Verify code_lang is "tex" on first code block and NULL/empty on second */
    int seen_tex = 0, seen_plain_code = 0;
    for (size_t i = 0; i < doc.block_count; i++) {
        if (doc.blocks[i].type == AIR_MD_BLOCK_CODE) {
            if (doc.blocks[i].code_lang && strcmp(doc.blocks[i].code_lang, "tex") == 0) {
                seen_tex++;
                assert(strstr(doc.blocks[i].text, "$E=mc^2$") != NULL);
            } else {
                seen_plain_code++;
                assert(!doc.blocks[i].code_lang || doc.blocks[i].code_lang[0] == '\0');
            }
        }
    }
    assert(seen_tex == 1 && seen_plain_code == 1);

    uint8_t *bin = NULL;
    size_t bin_len = 0;
    assert(air_md_doc_serialize(&doc, &bin, &bin_len) == true);
    assert(bin != NULL && bin_len > 41u);

    air_md_doc_t doc2;
    assert(air_md_doc_deserialize(bin, bin_len, &doc2) == true);
    assert(doc2.block_count == doc.block_count);
    assert(doc2.heading_count == doc.heading_count);
    assert(doc2.code_block_count == doc.code_block_count);
    assert(doc2.table_count == doc.table_count);
    assert(doc2.link_count == doc.link_count);
    assert(doc2.inline_math_count == doc.inline_math_count);
    assert(doc2.display_math_count == doc.display_math_count);
    assert(doc2.used_fast_path == doc.used_fast_path);
    assert(doc_has_math_latex(&doc2, false, "a^2+b^2=c^2"));
    assert(doc_has_math_latex(&doc2, false, "y=2"));
    assert(doc_has_math_latex(&doc2, true, "x=\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}"));

    int seen_tex2 = 0;
    for (size_t i = 0; i < doc2.block_count; i++) {
        if (doc2.blocks[i].type == AIR_MD_BLOCK_CODE && doc2.blocks[i].code_lang &&
            strcmp(doc2.blocks[i].code_lang, "tex") == 0) {
            seen_tex2++;
        }
    }
    assert(seen_tex2 == 1);
    air_md_doc_free(&doc2);

    /* 3. Rejection of corrupted magic, old renderVersion, truncated, and trailing bytes */
    assert(air_md_doc_deserialize(NULL, 0, &doc2) == false);
    assert(air_md_doc_deserialize(bin, 20, &doc2) == false);

    uint8_t *bad = (uint8_t *)malloc(bin_len + 1u);
    assert(bad != NULL);

    /* Bad magic */
    memcpy(bad, bin, bin_len);
    bad[0] = 'X';
    assert(air_md_doc_deserialize(bad, bin_len, &doc2) == false);

    /* Stale renderVersion (bytes 8..11 != AIR_RICHTEXT_RENDER_VERSION) */
    memcpy(bad, bin, bin_len);
    bad[8] ^= 0x01u;
    assert(air_md_doc_deserialize(bad, bin_len, &doc2) == false);

    /* Truncated buffer */
    assert(air_md_doc_deserialize(bin, bin_len - 5u, &doc2) == false);

    /* Trailing unexpected byte */
    memcpy(bad, bin, bin_len);
    bad[bin_len] = 0xAAu;
    assert(air_md_doc_deserialize(bad, bin_len + 1u, &doc2) == false);

    free(bad);
    free(bin);
    air_md_doc_free(&doc);
}

int main(void) {
    test_group1_markdown();
    test_group2_math_syntax();
    test_group3_mixed_layout();
    test_group4_edge_inputs();
    test_user_testmd_sample_and_pure_json();
    test_ast_serialization_and_native_html_to_md();
    test_group7_stress();
    printf("[PASS] test_richtext_core: all Markdown, LaTeX math, mixed, edge-case, AST-cache, and stress assertions passed.\n");
    return 0;
}

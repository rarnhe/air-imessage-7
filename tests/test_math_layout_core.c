#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "../src/richtext/air_math_layout_core.h"

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

static bool near_eq(double a, double b, double eps) {
    return fabs(a - b) <= eps;
}

static void test_metrics_and_proportional_scaling(void) {
    /* Valid & invalid metrics checks */
    assert(air_math_metrics_are_valid(40.0, 12.0, 4.0, 16.0) == true);
    assert(air_math_metrics_are_valid(0.0, 12.0, 4.0, 16.0) == false);
    assert(air_math_metrics_are_valid(-5.0, 12.0, 4.0, 16.0) == false);
    assert(air_math_metrics_are_valid(40.0, -1.0, 4.0, 3.0) == false);
    assert(air_math_metrics_are_valid(40.0, 12.0, -1.0, 11.0) == false);
    assert(air_math_metrics_are_valid(40.0, 0.0, 0.0, 0.0) == false);
    assert(air_math_metrics_are_valid(40.0, 12.0, 4.0, 20.0) == false);
    assert(air_math_metrics_are_valid(NAN, 12.0, 4.0, 16.0) == false);
    assert(air_math_metrics_are_valid(40.0, INFINITY, 4.0, INFINITY) == false);
    assert(air_math_metrics_are_valid(AIR_MATH_MAX_REASONABLE_WIDTH + 1.0, 10.0, 2.0, 12.0) == false);

    /* Case 1: Fits within max_bubble_width -> unscaled */
    AirMathMetrics m;
    assert(air_math_layout_fit(120.0, 18.0, 6.0, 220.0, AIR_MATH_MIN_READABLE_SCALE, &m) == true);
    assert(m.valid == true);
    assert(m.fallbackReason == AIR_MATH_FALLBACK_NONE);
    assert(near_eq(m.scale, 1.0, 1e-9));
    assert(near_eq(m.width, 120.0, 1e-9));
    assert(near_eq(m.ascent, 18.0, 1e-9));
    assert(near_eq(m.descent, 6.0, 1e-9));
    assert(near_eq(m.height, 24.0, 1e-9));
    assert(near_eq(m.baselineOffset, -6.0, 1e-9));

    AirMathRect bounds = air_math_attachment_bounds(&m);
    assert(near_eq(bounds.x, 0.0, 1e-9));
    assert(near_eq(bounds.y, -6.0, 1e-9));
    assert(near_eq(bounds.width, 120.0, 1e-9));
    assert(near_eq(bounds.height, 24.0, 1e-9));

    /* Case 2: Exceeds max_bubble_width but >= min_readable_scale (e.g. 300 -> 210, scale=0.70) */
    assert(air_math_layout_fit(300.0, 20.0, 10.0, 210.0, AIR_MATH_MIN_READABLE_SCALE, &m) == true);
    assert(m.valid == true);
    assert(m.fallbackReason == AIR_MATH_FALLBACK_NONE);
    assert(near_eq(m.scale, 0.70, 1e-6));
    assert(near_eq(m.width, 210.0, 1e-6));
    assert(near_eq(m.ascent, 14.0, 1e-6));
    assert(near_eq(m.descent, 7.0, 1e-6));
    assert(near_eq(m.height, 21.0, 1e-6));
    assert(near_eq(m.baselineOffset, -7.0, 1e-6));
    bounds = air_math_attachment_bounds(&m);
    assert(near_eq(bounds.y, -7.0, 1e-6));
    assert(near_eq(bounds.width, 210.0, 1e-6));
    assert(near_eq(bounds.height, 21.0, 1e-6));

    /* Case 3: Too wide -> below min_readable_scale (600 -> 220 => 0.367 < 0.55) -> fallback */
    assert(air_math_layout_fit(600.0, 20.0, 10.0, 220.0, AIR_MATH_MIN_READABLE_SCALE, &m) == false);
    assert(m.valid == false);
    assert(m.fallbackReason == AIR_MATH_FALLBACK_TOO_WIDE_UNREADABLE);
    bounds = air_math_attachment_bounds(&m);
    assert(near_eq(bounds.width, 0.0, 1e-9) && near_eq(bounds.height, 0.0, 1e-9));

    /* Case 4: Available bubble width calculation */
    assert(near_eq(air_math_compute_bubble_available_width(260.0, 12.0, 18.0, 4.0), 226.0, 1e-9));
    assert(near_eq(air_math_compute_bubble_available_width(20.0, 15.0, 15.0, 0.0), 0.0, 1e-9));
    assert(near_eq(air_math_compute_bubble_available_width(-10.0, 0.0, 0.0, 0.0), 0.0, 1e-9));
}

static void test_utf8_utf16_emoji_attachment_mapping(void) {
    /* "🚀公式$E=mc^2$🎯"
     * 🚀 = 4 bytes UTF-8, 2 UTF-16 code units
     * 公 = 3 bytes UTF-8, 1 UTF-16 code unit
     * 式 = 3 bytes UTF-8, 1 UTF-16 code unit
     * $E=mc^2$ = 8 bytes UTF-8, 8 UTF-16 code units (collapsed to 1 U+FFFC attachment)
     * 🎯 = 4 bytes UTF-8, 2 UTF-16 code units
     */
    const char *msg = "\xF0\x9F\x9A\x80\xE5\x85\xAC\xE5\xBC\x8F$E=mc^2$\xF0\x9F\x8E\xAF";
    size_t len = strlen(msg);
    assert(len == 22);

    assert(air_utf8_to_utf16_offset(msg, len, 0) == 0);
    assert(air_utf8_to_utf16_offset(msg, len, 4) == 2);  /* after 🚀 */
    assert(air_utf8_to_utf16_offset(msg, len, 10) == 4); /* after 🚀公式 */
    assert(air_utf8_to_utf16_offset(msg, len, 18) == 12); /* after $E=mc^2$ */
    assert(air_utf8_to_utf16_offset(msg, len, 22) == 14); /* after 🎯 */

    assert(air_utf16_to_utf8_offset(msg, len, 2) == 4);
    assert(air_utf16_to_utf8_offset(msg, len, 4) == 10);

    size_t u16_start = 0, u16_len = 0;
    assert(air_utf8_range_to_utf16_range(msg, len, 4, 6, &u16_start, &u16_len) == true);
    assert(u16_start == 2 && u16_len == 2);

    /* Multi-formula span mapping with Emoji before, between, and after */
    const char *multi = "\xF0\x9F\x9A\x80$a+b$\xF0\x9F\x98\x80$$x^2$$\xF0\x9F\x8E\xAF";
    /* Offsets:
     * 🚀: [0,4) -> 2 u16 units
     * $a+b$: [4, 5) -> attachment length 1 u16 unit (cursor 2..3)
     * 😀: [9, 4) -> 2 u16 units (cursor 3..5)
     * $$x^2$$: [13, 7) -> attachment length 1 u16 unit (cursor 5..6)
     */
    AirMathUtf8Span in_spans[2] = {
        { 4, 5, AIR_MATH_MODE_INLINE, false },
        { 13, 7, AIR_MATH_MODE_DISPLAY, false }
    };
    AirMathUtf16Span out_spans[2];
    size_t mapped = air_math_map_spans_to_utf16(multi, strlen(multi), in_spans, 2, out_spans, 2);
    assert(mapped == 2);
    assert(out_spans[0].utf16Offset == 2 && out_spans[0].utf16Length == 1 && out_spans[0].isAttachment == true);
    assert(out_spans[0].displayMode == AIR_MATH_MODE_INLINE);
    assert(out_spans[1].utf16Offset == 5 && out_spans[1].utf16Length == 1 && out_spans[1].isAttachment == true);
    assert(out_spans[1].displayMode == AIR_MATH_MODE_DISPLAY);

    /* Fallback span preserves original UTF-16 length instead of 1 */
    in_spans[0].fallbackToLatex = true;
    mapped = air_math_map_spans_to_utf16(multi, strlen(multi), in_spans, 2, out_spans, 2);
    assert(mapped == 2);
    assert(out_spans[0].utf16Offset == 2 && out_spans[0].utf16Length == 5 && out_spans[0].isAttachment == false);
    assert(out_spans[1].utf16Offset == 9 && out_spans[1].utf16Length == 1 && out_spans[1].isAttachment == true);
}

static void test_complexity_and_quota_guards(void) {
    AirMathComplexityLimits lim = air_math_default_limits();

    assert(air_math_check_complexity(NULL, 0, &lim) == AIR_MATH_FALLBACK_EMPTY);
    assert(air_math_check_complexity("   \n\t ", 6, &lim) == AIR_MATH_FALLBACK_EMPTY);
    assert(air_math_check_complexity("E = mc^2", 8, &lim) == AIR_MATH_FALLBACK_NONE);
    assert(air_math_check_complexity("\\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}", 32, &lim) == AIR_MATH_FALLBACK_NONE);

    /* Unbalanced braces */
    assert(air_math_check_complexity("\\frac{a}{b", 10, &lim) == AIR_MATH_FALLBACK_PARSE_ERROR);
    assert(air_math_check_complexity("a + b}", 6, &lim) == AIR_MATH_FALLBACK_PARSE_ERROR);

    /* Too deep nesting */
    char deep[256];
    memset(deep, '{', 24);
    deep[24] = 'x';
    memset(deep + 25, '}', 24);
    deep[49] = '\0';
    assert(air_math_check_complexity(deep, 49, &lim) == AIR_MATH_FALLBACK_TOO_DEEP);

    /* Oversized matrix */
    char big_mat[4096];
    size_t pos = 0;
    pos += (size_t)snprintf(big_mat + pos, sizeof(big_mat) - pos, "\\begin{pmatrix}");
    for (int r = 0; r < 12; r++) {
        pos += (size_t)snprintf(big_mat + pos, sizeof(big_mat) - pos, "1 & 2 & 3 & 4 & 5 & 6 & 7 & 8 \\\\ ");
    }
    pos += (size_t)snprintf(big_mat + pos, sizeof(big_mat) - pos, "\\end{pmatrix}");
    assert(air_math_check_complexity(big_mat, pos, &lim) == AIR_MATH_FALLBACK_MATRIX_TOO_LARGE);

    /* Reasonable 2x2 matrix passes */
    const char *ok_mat = "\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}";
    assert(air_math_check_complexity(ok_mat, strlen(ok_mat), &lim) == AIR_MATH_FALLBACK_NONE);

    /* Too long LaTeX */
    char long_latex[AIR_MATH_MAX_LATEX_LENGTH + 32];
    memset(long_latex, 'x', sizeof(long_latex) - 1);
    long_latex[sizeof(long_latex) - 1] = '\0';
    assert(air_math_check_complexity(long_latex, strlen(long_latex), &lim) == AIR_MATH_FALLBACK_TOO_LONG);

    /* Message quota */
    assert(air_math_check_message_quota(1024, 5, &lim) == AIR_MATH_FALLBACK_NONE);
    assert(air_math_check_message_quota(AIR_RICHTEXT_MAX_INPUT_BYTES + 1, 1, &lim) == AIR_MATH_FALLBACK_TOO_LONG);
    assert(air_math_check_message_quota(1024, AIR_MATH_MAX_FORMULAS_PER_MSG + 1, &lim) == AIR_MATH_FALLBACK_TOO_MANY_FORMULAS);
}

static void test_cache_key_isolation_and_config_accounts(void) {
    /* Protected account isolation */
    assert(air_richtext_is_protected_account("config@airbanner7") == true);
    assert(air_richtext_is_protected_account("iMessage;-;Config@AirBanner7") == true);
    assert(air_richtext_is_protected_account("iMessage;-;mailto:config@airvoice7") == true);
    assert(air_richtext_is_protected_account("airimessage7@air") == false);
    assert(air_richtext_is_protected_account("friend@icloud.com") == false);
    assert(air_richtext_is_protected_account(NULL) == false);

    /* Cache keys must vary by width, font size, color, outgoing flag, mode, content, version, and never contain raw secret */
    const char *secret_sample = "{\"asrApiKey\":\"sk-secret-do-not-leak\"}";
    AirCacheKeyParams base = {
        .content = secret_sample,
        .contentLen = strlen(secret_sample),
        .fontName = "HelveticaNeue",
        .fontSize = 16.0,
        .contentKind = AIR_RICHTEXT_KIND_MARKDOWN,
        .mathMode = AIR_MATH_MODE_INLINE,
        .maxWidth = 220.0,
        .textColorRGBA = 0xFFFFFFFFu,
        .isOutgoing = true,
        .renderVersion = AIR_RICHTEXT_RENDER_VERSION
    };
    char k1[AIR_CACHE_KEY_BUF_SIZE];
    char k2[AIR_CACHE_KEY_BUF_SIZE];
    assert(air_richtext_build_cache_key(&base, k1, sizeof(k1)) == true);
    assert(strstr(k1, "sk-secret") == NULL);

    /* Different width (portrait vs landscape rotation) */
    AirCacheKeyParams rotated = base;
    rotated.maxWidth = 420.0;
    assert(air_richtext_build_cache_key(&rotated, k2, sizeof(k2)) == true);
    assert(strcmp(k1, k2) != 0);

    /* Different outgoing/color */
    AirCacheKeyParams incoming = base;
    incoming.isOutgoing = false;
    incoming.textColorRGBA = 0x000000FFu;
    assert(air_richtext_build_cache_key(&incoming, k2, sizeof(k2)) == true);
    assert(strcmp(k1, k2) != 0);

    /* Different font size */
    AirCacheKeyParams bigger = base;
    bigger.fontSize = 20.0;
    assert(air_richtext_build_cache_key(&bigger, k2, sizeof(k2)) == true);
    assert(strcmp(k1, k2) != 0);

    /* Cost estimation */
    assert(air_richtext_estimate_cost(100, 2) > air_richtext_estimate_cost(100, 0));
}

static void test_layout_and_cache_stress(void) {
    double t0 = now_ms();
    AirMathComplexityLimits lim = air_math_default_limits();
    char key[AIR_CACHE_KEY_BUF_SIZE];
    char expr[128];

    /* Simulate rapid cache key rebuild + complexity + proportional fit for 20,000 iterations */
    for (int i = 0; i < 20000; i++) {
        int n = snprintf(expr, sizeof(expr), "\\frac{x^{%d} + %d}{\\sqrt{%d + y^2}}", (i % 9) + 1, i, (i % 50) + 1);
        assert(n > 0);
        assert(air_math_check_complexity(expr, (size_t)n, &lim) == AIR_MATH_FALLBACK_NONE);

        AirCacheKeyParams p = {
            .content = expr,
            .contentLen = (size_t)n,
            .fontName = "latinmodern-math",
            .fontSize = 16.0,
            .contentKind = AIR_RICHTEXT_KIND_MATH_ONLY,
            .mathMode = (i % 2 == 0) ? AIR_MATH_MODE_INLINE : AIR_MATH_MODE_DISPLAY,
            .maxWidth = (i % 3 == 0) ? 180.0 : 260.0,
            .textColorRGBA = (i % 2 == 0) ? 0xFFFFFFFFu : 0x111111FFu,
            .isOutgoing = (i % 2 == 0),
            .renderVersion = AIR_RICHTEXT_RENDER_VERSION
        };
        assert(air_richtext_build_cache_key(&p, key, sizeof(key)) == true);

        AirMathMetrics m;
        double w = 80.0 + (double)(i % 220);
        assert(air_math_layout_fit(w, 16.0, 6.0, p.maxWidth, AIR_MATH_MIN_READABLE_SCALE, &m) == true);
        assert(m.width <= p.maxWidth + 1e-6);
    }
    double elapsed = now_ms() - t0;
    printf("[PERF] test_math_layout_core stress (20000 complexity+hash+fit cycles): %.2f ms\n", elapsed);
}

static void test_vector_drawing_gates_and_top_inset_clamp(void) {
    /* Bug 1.1: LayoutManager gate must allow UNSET (e.g. shared NSStringDrawing / cleared on reuse) & ENABLED, reject only DISABLED */
    assert(air_math_drawing_should_allow_layout_manager(true, true, AIR_LM_DRAW_STATE_UNSET) == true);
    assert(air_math_drawing_should_allow_layout_manager(true, true, AIR_LM_DRAW_STATE_ENABLED) == true);
    assert(air_math_drawing_should_allow_layout_manager(true, true, AIR_LM_DRAW_STATE_DISABLED) == false);
    assert(air_math_drawing_should_allow_layout_manager(false, true, AIR_LM_DRAW_STATE_ENABLED) == false);
    assert(air_math_drawing_should_allow_layout_manager(false, true, AIR_LM_DRAW_STATE_UNSET) == false);
    assert(air_math_drawing_should_allow_layout_manager(true, false, AIR_LM_DRAW_STATE_ENABLED) == false);
    assert(air_math_drawing_should_allow_layout_manager(true, false, AIR_LM_DRAW_STATE_UNSET) == false);

    /* Bug 1.2: Never skip AirMathAttachment glyph drawing just because TextKit marked notShown=true */
    assert(air_math_drawing_should_render_glyph(5, 20, 0, 10, true, false) == true);
    assert(air_math_drawing_should_render_glyph(5, 20, 0, 10, true, true) == true);
    assert(air_math_drawing_should_render_glyph(0, 1, 0, 1, true, true) == true);
    assert(air_math_drawing_should_render_glyph(9, 10, 5, 5, true, true) == true);
    assert(air_math_drawing_should_render_glyph(10, 10, 5, 5, true, false) == false); /* glyph_idx >= total_glyphs */
    assert(air_math_drawing_should_render_glyph(4, 20, 5, 5, true, false) == false);  /* before range */
    assert(air_math_drawing_should_render_glyph(10, 20, 5, 5, true, false) == false); /* past range end */
    assert(air_math_drawing_should_render_glyph(5, 20, 0, 0, true, false) == false);  /* empty range */
    assert(air_math_drawing_should_render_glyph(5, 20, 0, 10, false, false) == false); /* missing display */

    /* Bug 1.3: Baseline Y resolution falls back to mathAscent when glyphLoc.y <= 0.01 */
    assert(near_eq(air_math_resolve_glyph_baseline_y(18.5, 14.0), 18.5, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(0.02, 14.0), 0.02, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(0.0, 14.0), 14.0, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(0.01, 14.0), 14.0, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(-2.0, 14.0), 14.0, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(NAN, 14.0), 14.0, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(INFINITY, 14.0), 14.0, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(0.0, 0.0), 0.0, 1e-9));
    assert(near_eq(air_math_resolve_glyph_baseline_y(NAN, -1.0), 0.0, 1e-9));

    /* IMG_1498 Problem 1: Clamped baseline Y prevents downward overlap on large-descent & display math */
    /* Display mode centers inside used_line_height regardless of oversized glyph_loc_y */
    assert(near_eq(air_math_compute_clamped_baseline_y(100.0, 56.0, 54.0, 20.0, 18.0, true), 129.0, 1e-9));
    assert(near_eq(air_math_compute_clamped_baseline_y(100.0, 38.0, 37.0, 20.0, 18.0, true), 120.0, 1e-9));
    assert(near_eq(air_math_compute_clamped_baseline_y(100.0, 30.0, 29.0, 20.0, 18.0, true), 120.0, 1e-9));

    /* Inline mode preserves normal alignment when inside [line_top + ascent, line_top + used_h - descent] */
    assert(near_eq(air_math_compute_clamped_baseline_y(50.0, 20.0, 14.0, 12.0, 2.0, false), 64.0, 1e-9));
    /* Inline mode clamps down oversized glyph_loc_y (e.g. \sum pushed to bottom of line) */
    assert(near_eq(air_math_compute_clamped_baseline_y(50.0, 26.0, 25.0, 14.0, 10.0, false), 66.0, 1e-9));
    /* Inline mode clamps up undersized glyph_loc_y to at least line_top + ascent */
    assert(near_eq(air_math_compute_clamped_baseline_y(50.0, 26.0, 6.0, 14.0, 10.0, false), 64.0, 1e-9));
    /* Inline mode with glyph_loc_y <= 0.01 falls back to math_ascent cleanly */
    assert(near_eq(air_math_compute_clamped_baseline_y(50.0, 26.0, 0.0, 14.0, 10.0, false), 64.0, 1e-9));
    /* Tight inline line (used_line_height < ascent + descent) pins top at line_top */
    assert(near_eq(air_math_compute_clamped_baseline_y(50.0, 18.0, 17.0, 14.0, 10.0, false), 64.0, 1e-9));
    /* Non-finite inputs stay finite */
    double bad_base = air_math_compute_clamped_baseline_y(NAN, NAN, NAN, 14.0, 6.0, false);
    assert(isfinite(bad_base) && near_eq(bad_base, 14.0, 1e-9));

    /* #218 Req 2 + #235 Req 1: Inline formula visual-center locking & render version 5u */
    assert(AIR_RICHTEXT_RENDER_VERSION == 5u);
    /* Valid peer_text_baseline_y overrides drifted glyph_loc_y when within [min_y, max_y] */
    assert(near_eq(air_math_compute_inline_aligned_baseline_y(50.0, 24.0, 16.0, 19.0, 12.0, 5.0), 66.0, 1e-9));
    /* No peer text on line (<= 0.01 / NAN) falls back to glyph_loc_y resolution */
    assert(near_eq(air_math_compute_inline_aligned_baseline_y(50.0, 24.0, 0.0, 17.5, 12.0, 5.0), 67.5, 1e-9));
    assert(near_eq(air_math_compute_inline_aligned_baseline_y(50.0, 24.0, NAN, 0.0, 12.0, 5.0), 62.0, 1e-9));
    /* Tall formula (\sum) clamps to max_y = line_top + used_h - descent even if peer_text_baseline_y is lower */
    assert(near_eq(air_math_compute_inline_aligned_baseline_y(50.0, 26.0, 20.0, 24.0, 14.0, 10.0), 66.0, 1e-9));
    /* Formula with tall ascent clamps up to min_y = line_top + ascent */
    assert(near_eq(air_math_compute_inline_aligned_baseline_y(50.0, 28.0, 12.0, 12.0, 16.0, 4.0), 66.0, 1e-9));
    /* Tight line (< ascent + descent) pins top at line_top */
    assert(near_eq(air_math_compute_inline_aligned_baseline_y(50.0, 18.0, 16.0, 17.0, 14.0, 10.0), 64.0, 1e-9));
    double bad_inline = air_math_compute_inline_aligned_baseline_y(NAN, 24.0, INFINITY, NAN, 12.0, 4.0);
    assert(isfinite(bad_inline) && near_eq(bad_inline, 12.0, 1e-9));

    /* #225 + #235 Req 1: Code block card vertical glyph bounds (explicit 10pt spacer lines + 5pt symmetric card pad) */
    {
        double top = 0.0, bottom = 0.0;
        /* #235 symmetric 5pt padding with paragraphSpacingBefore=0: glyph top = 100, bottom = 114.5 -> 95..119.5 */
        air_code_card_compute_vertical_bounds(100.0, 11.0, 100.0, 11.0, 11.0, -3.5, 5.0, 5.0, &top, &bottom);
        assert(near_eq(top, 95.0, 1e-9));
        assert(near_eq(bottom, 119.5, 1e-9));

        /* Single line with paragraphSpacingBefore=12: glyph top = 100+26-11 = 115, bottom = 100+26-(-3.5) = 129.5 */
        air_code_card_compute_vertical_bounds(100.0, 26.0, 100.0, 26.0, 11.0, -3.5, 6.0, 7.0, &top, &bottom);
        assert(near_eq(top, 109.0, 1e-9));
        assert(near_eq(bottom, 136.5, 1e-9));

        /* Clamps card_top >= first_line_top + 4.0 when top_pad is large and first_glyph_top - first_line_top >= 10.0 */
        air_code_card_compute_vertical_bounds(100.0, 21.0, 100.0, 21.0, 11.0, -3.5, 8.0, 7.0, &top, &bottom);
        assert(near_eq(top, 104.0, 1e-9));
        assert(near_eq(bottom, 131.5, 1e-9));

        /* Multi-line code block spans from first glyph top to last glyph bottom + bottom_pad */
        air_code_card_compute_vertical_bounds(100.0, 26.0, 140.0, 14.0, 11.0, -3.5, 5.0, 5.0, &top, &bottom);
        assert(near_eq(top, 110.0, 1e-9));
        assert(near_eq(bottom, 162.5, 1e-9));

        /* Positive descender normalized to negative; NaN/Inf safe with min height >= 4pt */
        air_code_card_compute_vertical_bounds(NAN, 0.0, INFINITY, -1.0, 11.0, 3.5, -1.0, -1.0, &top, &bottom);
        assert(isfinite(top) && isfinite(bottom) && bottom >= top + 4.0);
    }

    /* Bug 2 + #211 Req 2: First-line heading converges to min(orig, 4.0) while math clamps to 0.0 */
    assert(air_richtext_should_clamp_top_alignment_inset(false, 20.0, 16.0, true) == false);
    assert(air_richtext_should_clamp_top_alignment_inset(true, 16.0, 16.0, false) == false);
    assert(air_richtext_should_clamp_top_alignment_inset(true, 16.5, 16.0, false) == false);
    assert(air_richtext_should_clamp_top_alignment_inset(true, 20.0, 16.0, false) == true); /* H1 (16*1.25=20) */
    assert(air_richtext_should_clamp_top_alignment_inset(true, 16.0, 16.0, true) == true);  /* math on first line */
    assert(air_richtext_should_clamp_top_alignment_inset(true, NAN, 16.0, false) == false);

    assert(near_eq(air_richtext_adjust_top_alignment_inset(4.5, true, 20.0, 16.0, false), 4.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(8.0, true, 20.0, 16.0, false), 4.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(3.0, true, 20.0, 16.0, false), 3.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(4.5, true, 16.0, 16.0, true), 0.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(4.5, true, 20.0, 16.0, true), 0.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(4.5, true, 16.0, 16.0, false), 4.5, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(4.5, false, 20.0, 16.0, true), 4.5, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(0.0, true, 20.0, 16.0, false), 0.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(-2.0, true, 20.0, 16.0, false), -2.0, 1e-9));
    assert(near_eq(air_richtext_adjust_top_alignment_inset(NAN, true, 20.0, 16.0, false), 0.0, 1e-9));

    /* #211 Req 4: 32pt width bucketing (min 120pt) collapses repeated layout widths */
    assert(near_eq(air_richtext_quantize_width(0.0), 0.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(-20.0), 0.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(NAN), 0.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(INFINITY), 0.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(80.0), 120.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(120.0), 120.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(127.9), 120.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(128.0), 128.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(260.0), 256.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(532.0), 512.0, 1e-9));
    assert(near_eq(air_richtext_quantize_width(540.0), 512.0, 1e-9));
}

int main(void) {
    test_metrics_and_proportional_scaling();
    test_utf8_utf16_emoji_attachment_mapping();
    test_complexity_and_quota_guards();
    test_cache_key_isolation_and_config_accounts();
    test_vector_drawing_gates_and_top_inset_clamp();
    test_layout_and_cache_stress();
    printf("[PASS] test_math_layout_core: all layout, UTF-8/16, complexity, isolation, drawing-gate, top-inset, and stress assertions passed.\n");
    return 0;
}

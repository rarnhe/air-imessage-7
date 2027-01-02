#include "air_math_layout_core.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

static bool air_is_finite_double(double v) {
    return isfinite(v) != 0;
}

bool air_math_metrics_are_valid(double width, double ascent, double descent, double height) {
    if (!air_is_finite_double(width) ||
        !air_is_finite_double(ascent) ||
        !air_is_finite_double(descent) ||
        !air_is_finite_double(height)) {
        return false;
    }
    if (width <= 0.0 || width > AIR_MATH_MAX_REASONABLE_WIDTH) {
        return false;
    }
    if (ascent < 0.0 || descent < 0.0) {
        return false;
    }
    double total = ascent + descent;
    if (total <= 0.0 || total > AIR_MATH_MAX_REASONABLE_HEIGHT) {
        return false;
    }
    if (fabs(height - total) > 1e-4 * (1.0 + total)) {
        return false;
    }
    return true;
}

bool air_math_layout_fit(double raw_width,
                         double raw_ascent,
                         double raw_descent,
                         double max_bubble_width,
                         double min_readable_scale,
                         AirMathMetrics *out_metrics) {
    if (!out_metrics) {
        return false;
    }
    memset(out_metrics, 0, sizeof(*out_metrics));

    double raw_height = raw_ascent + raw_descent;
    if (!air_math_metrics_are_valid(raw_width, raw_ascent, raw_descent, raw_height) ||
        !air_is_finite_double(max_bubble_width) ||
        max_bubble_width <= 0.0) {
        out_metrics->valid = false;
        out_metrics->fallbackReason = AIR_MATH_FALLBACK_INVALID_METRICS;
        return false;
    }

    double min_scale = min_readable_scale;
    if (!air_is_finite_double(min_scale) || min_scale <= 0.0 || min_scale > 1.0) {
        min_scale = AIR_MATH_MIN_READABLE_SCALE;
    }

    if (raw_width <= max_bubble_width) {
        out_metrics->width = raw_width;
        out_metrics->ascent = raw_ascent;
        out_metrics->descent = raw_descent;
        out_metrics->height = raw_height;
        out_metrics->baselineOffset = -raw_descent;
        out_metrics->scale = 1.0;
        out_metrics->valid = true;
        out_metrics->fallbackReason = AIR_MATH_FALLBACK_NONE;
        return true;
    }

    double needed_scale = max_bubble_width / raw_width;
    if (needed_scale < min_scale) {
        out_metrics->width = raw_width;
        out_metrics->ascent = raw_ascent;
        out_metrics->descent = raw_descent;
        out_metrics->height = raw_height;
        out_metrics->baselineOffset = -raw_descent;
        out_metrics->scale = needed_scale;
        out_metrics->valid = false;
        out_metrics->fallbackReason = AIR_MATH_FALLBACK_TOO_WIDE_UNREADABLE;
        return false;
    }

    double scaled_w = raw_width * needed_scale;
    if (scaled_w > max_bubble_width) {
        scaled_w = max_bubble_width;
    }
    double scaled_a = raw_ascent * needed_scale;
    double scaled_d = raw_descent * needed_scale;
    double scaled_h = scaled_a + scaled_d;

    if (!air_math_metrics_are_valid(scaled_w, scaled_a, scaled_d, scaled_h)) {
        out_metrics->valid = false;
        out_metrics->fallbackReason = AIR_MATH_FALLBACK_INVALID_METRICS;
        return false;
    }

    out_metrics->width = scaled_w;
    out_metrics->ascent = scaled_a;
    out_metrics->descent = scaled_d;
    out_metrics->height = scaled_h;
    out_metrics->baselineOffset = -scaled_d;
    out_metrics->scale = needed_scale;
    out_metrics->valid = true;
    out_metrics->fallbackReason = AIR_MATH_FALLBACK_NONE;
    return true;
}

AirMathRect air_math_attachment_bounds(const AirMathMetrics *metrics) {
    AirMathRect zero = { 0.0, 0.0, 0.0, 0.0 };
    if (!metrics || !metrics->valid || metrics->fallbackReason != AIR_MATH_FALLBACK_NONE) {
        return zero;
    }
    if (!air_math_metrics_are_valid(metrics->width, metrics->ascent, metrics->descent, metrics->height)) {
        return zero;
    }
    AirMathRect rect;
    rect.x = 0.0;
    rect.y = -metrics->descent;
    rect.width = metrics->width;
    rect.height = metrics->ascent + metrics->descent;
    return rect;
}

double air_math_compute_bubble_available_width(double max_bubble_width,
                                               double left_inset,
                                               double right_inset,
                                               double extra_padding) {
    if (!air_is_finite_double(max_bubble_width) || max_bubble_width <= 0.0) {
        return 0.0;
    }
    double li = (air_is_finite_double(left_inset) && left_inset > 0.0) ? left_inset : 0.0;
    double ri = (air_is_finite_double(right_inset) && right_inset > 0.0) ? right_inset : 0.0;
    double ep = (air_is_finite_double(extra_padding) && extra_padding > 0.0) ? extra_padding : 0.0;
    double avail = max_bubble_width - (li + ri + ep);
    return (avail > 0.0) ? avail : 0.0;
}

/* Decode one UTF-8 sequence starting at p (< end), returning bytes consumed (>= 1)
 * and UTF-16 code unit count (1 for BMP/replacement, 2 for supplementary >= U+10000). */
static size_t air_utf8_step(const unsigned char *p, const unsigned char *end, size_t *out_u16_units) {
    unsigned char b0 = p[0];
    if (b0 < 0x80U) {
        *out_u16_units = 1U;
        return 1U;
    }
    if ((b0 & 0xE0U) == 0xC0U && p + 1 < end && (p[1] & 0xC0U) == 0x80U) {
        uint32_t cp = ((uint32_t)(b0 & 0x1FU) << 6) | (uint32_t)(p[1] & 0x3FU);
        if (cp >= 0x80U) {
            *out_u16_units = 1U;
            return 2U;
        }
    } else if ((b0 & 0xF0U) == 0xE0U && p + 2 < end &&
               (p[1] & 0xC0U) == 0x80U && (p[2] & 0xC0U) == 0x80U) {
        uint32_t cp = ((uint32_t)(b0 & 0x0FU) << 12) |
                      ((uint32_t)(p[1] & 0x3FU) << 6) |
                      (uint32_t)(p[2] & 0x3FU);
        if (cp >= 0x800U && (cp < 0xD800U || cp > 0xDFFFU)) {
            *out_u16_units = 1U;
            return 3U;
        }
    } else if ((b0 & 0xF8U) == 0xF0U && p + 3 < end &&
               (p[1] & 0xC0U) == 0x80U && (p[2] & 0xC0U) == 0x80U && (p[3] & 0xC0U) == 0x80U) {
        uint32_t cp = ((uint32_t)(b0 & 0x07U) << 18) |
                      ((uint32_t)(p[1] & 0x3FU) << 12) |
                      ((uint32_t)(p[2] & 0x3FU) << 6) |
                      (uint32_t)(p[3] & 0x3FU);
        if (cp >= 0x10000U && cp <= 0x10FFFFU) {
            *out_u16_units = 2U;
            return 4U;
        }
    }
    *out_u16_units = 1U;
    return 1U;
}

size_t air_utf8_to_utf16_offset(const char *utf8, size_t utf8_byte_len, size_t byte_offset) {
    if (!utf8 || utf8_byte_len == 0 || byte_offset == 0) {
        return 0;
    }
    size_t target = (byte_offset < utf8_byte_len) ? byte_offset : utf8_byte_len;
    const unsigned char *p = (const unsigned char *)utf8;
    const unsigned char *end = p + target;
    const unsigned char *full_end = p + utf8_byte_len;
    size_t u16 = 0;

    while (p < end) {
        size_t units = 0;
        size_t adv = air_utf8_step(p, full_end, &units);
        if (p + adv > end) {
            break;
        }
        u16 += units;
        p += adv;
    }
    return u16;
}

size_t air_utf16_to_utf8_offset(const char *utf8, size_t utf8_byte_len, size_t utf16_offset) {
    if (!utf8 || utf8_byte_len == 0 || utf16_offset == 0) {
        return 0;
    }
    const unsigned char *start = (const unsigned char *)utf8;
    const unsigned char *p = start;
    const unsigned char *end = start + utf8_byte_len;
    size_t u16 = 0;

    while (p < end && u16 < utf16_offset) {
        size_t units = 0;
        size_t adv = air_utf8_step(p, end, &units);
        if (u16 + units > utf16_offset) {
            break;
        }
        u16 += units;
        p += adv;
    }
    return (size_t)(p - start);
}

bool air_utf8_range_to_utf16_range(const char *utf8,
                                   size_t utf8_byte_len,
                                   size_t byte_start,
                                   size_t byte_len,
                                   size_t *out_utf16_start,
                                   size_t *out_utf16_len) {
    if (!utf8 || byte_start > utf8_byte_len || byte_len > utf8_byte_len - byte_start) {
        return false;
    }
    size_t u16_start = air_utf8_to_utf16_offset(utf8, utf8_byte_len, byte_start);
    size_t u16_end = air_utf8_to_utf16_offset(utf8, utf8_byte_len, byte_start + byte_len);
    if (out_utf16_start) {
        *out_utf16_start = u16_start;
    }
    if (out_utf16_len) {
        *out_utf16_len = (u16_end >= u16_start) ? (u16_end - u16_start) : 0;
    }
    return true;
}

size_t air_math_map_spans_to_utf16(const char *utf8,
                                   size_t utf8_byte_len,
                                   const AirMathUtf8Span *spans,
                                   size_t span_count,
                                   AirMathUtf16Span *out_spans,
                                   size_t out_cap) {
    if (!utf8 || !spans || span_count == 0 || !out_spans || out_cap == 0) {
        return 0;
    }

    size_t written = 0;
    size_t prev_byte_end = 0;
    size_t out_u16_cursor = 0;

    for (size_t i = 0; i < span_count && written < out_cap; i++) {
        const AirMathUtf8Span *sp = &spans[i];
        if (sp->byteOffset < prev_byte_end ||
            sp->byteOffset > utf8_byte_len ||
            sp->byteLength > utf8_byte_len - sp->byteOffset) {
            return written;
        }

        size_t gap_bytes = sp->byteOffset - prev_byte_end;
        size_t gap_u16 = (gap_bytes > 0)
            ? air_utf8_to_utf16_offset(utf8 + prev_byte_end, gap_bytes, gap_bytes)
            : 0;
        out_u16_cursor += gap_u16;

        size_t orig_u16_len = (sp->byteLength > 0)
            ? air_utf8_to_utf16_offset(utf8 + sp->byteOffset, sp->byteLength, sp->byteLength)
            : 0;

        AirMathUtf16Span *dst = &out_spans[written++];
        dst->utf16Offset = out_u16_cursor;
        dst->displayMode = sp->displayMode;
        if (sp->fallbackToLatex) {
            dst->isAttachment = false;
            dst->utf16Length = orig_u16_len;
        } else {
            dst->isAttachment = true;
            dst->utf16Length = 1U;
        }

        out_u16_cursor += dst->utf16Length;
        prev_byte_end = sp->byteOffset + sp->byteLength;
    }

    return written;
}

AirMathComplexityLimits air_math_default_limits(void) {
    AirMathComplexityLimits lim;
    lim.maxLatexLen = AIR_MATH_MAX_LATEX_LENGTH;
    lim.maxMessageBytes = AIR_RICHTEXT_MAX_INPUT_BYTES;
    lim.maxFormulasPerMsg = AIR_MATH_MAX_FORMULAS_PER_MSG;
    lim.maxNestingDepth = AIR_MATH_MAX_NESTING_DEPTH;
    lim.maxMatrixRows = AIR_MATH_MAX_MATRIX_DIM;
    lim.maxMatrixCols = AIR_MATH_MAX_MATRIX_DIM;
    lim.maxMatrixCells = AIR_MATH_MAX_MATRIX_CELLS;
    lim.maxCommands = AIR_MATH_MAX_COMMANDS;
    return lim;
}

static bool air_is_matrix_env_name(const char *name, size_t len) {
    static const char *const kEnvs[] = {
        "matrix", "pmatrix", "bmatrix", "vmatrix", "Vmatrix", "Bmatrix",
        "smallmatrix", "array", "cases", "aligned", "align", "align*",
        "gather", "gather*", "split"
    };
    for (size_t i = 0; i < sizeof(kEnvs) / sizeof(kEnvs[0]); i++) {
        size_t elen = strlen(kEnvs[i]);
        if (len == elen && memcmp(name, kEnvs[i], elen) == 0) {
            return true;
        }
    }
    return false;
}

typedef struct {
    bool is_matrix;
    size_t brace_depth_at_entry;
    size_t rows;
    size_t current_cols;
    size_t max_cols;
} air_env_frame_t;

AirMathFallbackReason air_math_check_complexity(const char *latex,
                                                size_t len,
                                                const AirMathComplexityLimits *limits) {
    AirMathComplexityLimits eff = limits ? *limits : air_math_default_limits();
    if (!latex || len == 0) {
        return AIR_MATH_FALLBACK_EMPTY;
    }

    bool has_non_ws = false;
    for (size_t i = 0; i < len; i++) {
        if (!isspace((unsigned char)latex[i])) {
            has_non_ws = true;
            break;
        }
    }
    if (!has_non_ws) {
        return AIR_MATH_FALLBACK_EMPTY;
    }

    if (eff.maxLatexLen > 0 && len > eff.maxLatexLen) {
        return AIR_MATH_FALLBACK_TOO_LONG;
    }

    size_t depth = 0;
    size_t cmd_count = 0;
    air_env_frame_t env_stack[32];
    size_t env_top = 0;

    for (size_t i = 0; i < len; i++) {
        char c = latex[i];
        if (c == '\\') {
            if (i + 1 >= len) {
                break;
            }
            char next = latex[i + 1];
            if (next == '\\') {
                if (env_top > 0) {
                    air_env_frame_t *top = &env_stack[env_top - 1];
                    if (top->is_matrix && depth == top->brace_depth_at_entry) {
                        top->rows++;
                        top->current_cols = 1;
                        if ((eff.maxMatrixRows > 0 && top->rows > eff.maxMatrixRows) ||
                            (eff.maxMatrixCells > 0 && top->rows * top->max_cols > eff.maxMatrixCells)) {
                            return AIR_MATH_FALLBACK_MATRIX_TOO_LARGE;
                        }
                    }
                }
                i++;
                continue;
            }
            if (!isalpha((unsigned char)next)) {
                cmd_count++;
                if (eff.maxCommands > 0 && cmd_count > eff.maxCommands) {
                    return AIR_MATH_FALLBACK_TOO_LONG;
                }
                i++;
                continue;
            }

            size_t cmd_start = i + 1;
            size_t cmd_end = cmd_start;
            while (cmd_end < len && isalpha((unsigned char)latex[cmd_end])) {
                cmd_end++;
            }
            size_t cmd_len = cmd_end - cmd_start;
            cmd_count++;
            if (eff.maxCommands > 0 && cmd_count > eff.maxCommands) {
                return AIR_MATH_FALLBACK_TOO_LONG;
            }

            if ((cmd_len == 5 && memcmp(latex + cmd_start, "begin", 5) == 0) ||
                (cmd_len == 3 && memcmp(latex + cmd_start, "end", 3) == 0)) {
                bool is_begin = (cmd_len == 5);
                size_t p = cmd_end;
                while (p < len && isspace((unsigned char)latex[p])) {
                    p++;
                }
                if (p < len && latex[p] == '{') {
                    size_t ename_start = p + 1;
                    size_t ename_end = ename_start;
                    while (ename_end < len && latex[ename_end] != '}' && latex[ename_end] != '{') {
                        ename_end++;
                    }
                    if (ename_end < len && latex[ename_end] == '}') {
                        size_t ename_len = ename_end - ename_start;
                        if (is_begin) {
                            if ((eff.maxNestingDepth > 0 && (depth + env_top + 1) > eff.maxNestingDepth) || env_top >= 32) {
                                return AIR_MATH_FALLBACK_TOO_DEEP;
                            }
                            air_env_frame_t *frm = &env_stack[env_top++];
                            frm->is_matrix = air_is_matrix_env_name(latex + ename_start, ename_len);
                            frm->brace_depth_at_entry = depth;
                            frm->rows = 1;
                            frm->current_cols = 1;
                            frm->max_cols = 1;
                        } else if (env_top > 0) {
                            env_top--;
                        }
                        i = ename_end;
                        continue;
                    }
                }
            }

            i = cmd_end - 1;
            continue;
        }

        if (c == '{') {
            depth++;
            if (eff.maxNestingDepth > 0 && (depth + env_top) > eff.maxNestingDepth) {
                return AIR_MATH_FALLBACK_TOO_DEEP;
            }
        } else if (c == '}') {
            if (depth == 0) {
                return AIR_MATH_FALLBACK_PARSE_ERROR;
            }
            depth--;
        } else if (c == '&') {
            if (env_top > 0) {
                air_env_frame_t *top = &env_stack[env_top - 1];
                if (top->is_matrix && depth == top->brace_depth_at_entry) {
                    top->current_cols++;
                    if (top->current_cols > top->max_cols) {
                        top->max_cols = top->current_cols;
                    }
                    if ((eff.maxMatrixCols > 0 && top->max_cols > eff.maxMatrixCols) ||
                        (eff.maxMatrixCells > 0 && top->rows * top->max_cols > eff.maxMatrixCells)) {
                        return AIR_MATH_FALLBACK_MATRIX_TOO_LARGE;
                    }
                }
            }
        }
    }

    if (depth != 0) {
        return AIR_MATH_FALLBACK_PARSE_ERROR;
    }

    return AIR_MATH_FALLBACK_NONE;
}

AirMathFallbackReason air_math_check_message_quota(size_t message_bytes,
                                                   size_t formula_count,
                                                   const AirMathComplexityLimits *limits) {
    AirMathComplexityLimits eff = limits ? *limits : air_math_default_limits();
    if (eff.maxMessageBytes > 0 && message_bytes > eff.maxMessageBytes) {
        return AIR_MATH_FALLBACK_TOO_LONG;
    }
    if (eff.maxFormulasPerMsg > 0 && formula_count > eff.maxFormulasPerMsg) {
        return AIR_MATH_FALLBACK_TOO_MANY_FORMULAS;
    }
    return AIR_MATH_FALLBACK_NONE;
}

const char *air_math_fallback_reason_string(AirMathFallbackReason reason) {
    switch (reason) {
        case AIR_MATH_FALLBACK_NONE: return "none";
        case AIR_MATH_FALLBACK_EMPTY: return "empty";
        case AIR_MATH_FALLBACK_TOO_LONG: return "too_long";
        case AIR_MATH_FALLBACK_TOO_DEEP: return "too_deep";
        case AIR_MATH_FALLBACK_MATRIX_TOO_LARGE: return "matrix_too_large";
        case AIR_MATH_FALLBACK_TOO_MANY_FORMULAS: return "too_many_formulas";
        case AIR_MATH_FALLBACK_FONT_UNAVAILABLE: return "font_unavailable";
        case AIR_MATH_FALLBACK_PARSE_ERROR: return "parse_error";
        case AIR_MATH_FALLBACK_TYPESET_ERROR: return "typeset_error";
        case AIR_MATH_FALLBACK_INVALID_METRICS: return "invalid_metrics";
        case AIR_MATH_FALLBACK_TOO_WIDE_UNREADABLE: return "too_wide_unreadable";
        default: return "unknown";
    }
}

bool air_richtext_is_protected_account(const char *account_or_chat_id) {
    if (!account_or_chat_id || account_or_chat_id[0] == '\0') {
        return false;
    }
    if (air_is_protected_config_account(account_or_chat_id)) {
        return true;
    }
    const char *semi = strrchr(account_or_chat_id, ';');
    if (semi && semi[1] != '\0') {
        return air_is_protected_config_account(semi + 1);
    }
    return false;
}

static uint64_t air_splitmix64(uint64_t x) {
    x += 0x9e3779b97f4a7c15ULL;
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

void air_richtext_hash_128(const void *data, size_t len, uint64_t *out_hi, uint64_t *out_lo) {
    uint64_t h1 = 14695981039346656037ULL;
    uint64_t h2 = 0x243f6a8885a308d3ULL;
    const unsigned char *bytes = (const unsigned char *)data;

    if (bytes && len > 0) {
        for (size_t i = 0; i < len; i++) {
            uint64_t b = (uint64_t)bytes[i];
            h1 ^= b;
            h1 *= 1099511628211ULL;

            h2 = (h2 ^ (b + 0x9e3779b97f4a7c15ULL + (h2 << 6) + (h2 >> 2)));
            h2 *= 0x100000001b3ULL;
        }
    }

    h1 ^= (uint64_t)len;
    h2 ^= ((uint64_t)len * 0x9e3779b97f4a7c15ULL);

    if (out_hi) {
        *out_hi = air_splitmix64(h1);
    }
    if (out_lo) {
        *out_lo = air_splitmix64(h2 ^ (h1 >> 17));
    }
}

void air_richtext_hash_hex(const void *data, size_t len, char out_hex[AIR_CACHE_KEY_HEX_LEN + 1]) {
    static const char kHex[] = "0123456789abcdef";
    if (!out_hex) {
        return;
    }
    uint64_t hi = 0;
    uint64_t lo = 0;
    air_richtext_hash_128(data, len, &hi, &lo);
    for (int i = 0; i < 16; i++) {
        out_hex[i] = kHex[(hi >> ((15 - i) * 4)) & 0xFU];
        out_hex[16 + i] = kHex[(lo >> ((15 - i) * 4)) & 0xFU];
    }
    out_hex[AIR_CACHE_KEY_HEX_LEN] = '\0';
}

bool air_richtext_build_cache_key(const AirCacheKeyParams *params,
                                  char *out_buf,
                                  size_t out_cap) {
    if (!params || !params->content || !out_buf || out_cap < 96U) {
        return false;
    }

    char content_hex[AIR_CACHE_KEY_HEX_LEN + 1];
    air_richtext_hash_hex(params->content, params->contentLen, content_hex);

    const char *fname = (params->fontName && params->fontName[0] != '\0') ? params->fontName : "sys";
    uint64_t f_hi = 0;
    uint64_t f_lo = 0;
    air_richtext_hash_128(fname, strlen(fname), &f_hi, &f_lo);
    uint32_t font_tag = (uint32_t)((f_hi ^ f_lo) & 0xffffffffU);

    double fsz = (air_is_finite_double(params->fontSize) && params->fontSize > 0.0)
        ? params->fontSize : 16.0;
    long font_tenths = (long)llround(fsz * 10.0);

    double mw = (air_is_finite_double(params->maxWidth) && params->maxWidth > 0.0)
        ? params->maxWidth : 0.0;
    long width_tenths = (long)llround(mw * 10.0);

    uint32_t ver = (params->renderVersion != 0U) ? params->renderVersion : AIR_RICHTEXT_RENDER_VERSION;

    int n = snprintf(out_buf,
                     out_cap,
                     "v%u|k%d|m%d|o%d|f%08x_%ld|w%ld|c%08x|%s",
                     ver,
                     params->contentKind,
                     (int)params->mathMode,
                     params->isOutgoing ? 1 : 0,
                     font_tag,
                     font_tenths,
                     width_tenths,
                     params->textColorRGBA,
                     content_hex);
    if (n <= 0 || (size_t)n >= out_cap) {
        out_buf[0] = '\0';
        return false;
    }
    return true;
}

size_t air_richtext_estimate_cost(size_t utf16_len, size_t attachment_count) {
    size_t base = 256U;
    size_t text_cost = utf16_len * 8U;
    size_t attach_cost = attachment_count * 2048U;
    return base + text_cost + attach_cost;
}

bool air_math_drawing_should_allow_layout_manager(bool is_mobile_sms,
                                                  bool richtext_enabled,
                                                  AirLayoutManagerDrawState lm_state) {
    if (!is_mobile_sms || !richtext_enabled) {
        return false;
    }
    return lm_state != AIR_LM_DRAW_STATE_DISABLED;
}

bool air_math_drawing_should_render_glyph(size_t glyph_idx,
                                          size_t total_glyphs,
                                          size_t range_loc,
                                          size_t range_len,
                                          bool has_display,
                                          bool not_shown_attr) {
    /* Never skip AirMathAttachment due to TextKit's notShown flag on imageForBounds:==nil */
    (void)not_shown_attr;
    if (!has_display || range_len == 0 || glyph_idx >= total_glyphs) {
        return false;
    }
    if (glyph_idx < range_loc) {
        return false;
    }
    return (glyph_idx - range_loc) < range_len;
}

double air_math_resolve_glyph_baseline_y(double glyph_loc_y, double math_ascent) {
    if (air_is_finite_double(glyph_loc_y) && glyph_loc_y > 0.01) {
        return glyph_loc_y;
    }
    if (air_is_finite_double(math_ascent) && math_ascent > 0.0) {
        return math_ascent;
    }
    return air_is_finite_double(glyph_loc_y) ? glyph_loc_y : 0.0;
}

double air_math_compute_clamped_baseline_y(double line_top,
                                           double used_line_height,
                                           double glyph_loc_y,
                                           double math_ascent,
                                           double math_descent,
                                           bool is_display_mode) {
    double safe_top = air_is_finite_double(line_top) ? line_top : 0.0;
    double safe_ascent = (air_is_finite_double(math_ascent) && math_ascent > 0.0) ? math_ascent : 0.0;
    double safe_descent = (air_is_finite_double(math_descent) && math_descent > 0.0) ? math_descent : 0.0;
    double total_math_h = safe_ascent + safe_descent;
    double safe_height = (air_is_finite_double(used_line_height) && used_line_height > 0.0)
        ? used_line_height
        : total_math_h;

    if (is_display_mode) {
        double extra = safe_height - total_math_h;
        return safe_top + (extra > 0.0 ? extra * 0.5 : 0.0) + safe_ascent;
    }

    double min_y = safe_top + safe_ascent;
    if (safe_height < total_math_h) {
        return min_y;
    }
    double max_y = safe_top + safe_height - safe_descent;
    double candidate = safe_top + air_math_resolve_glyph_baseline_y(glyph_loc_y, safe_ascent);
    if (candidate < min_y) {
        return min_y;
    }
    if (candidate > max_y) {
        return max_y;
    }
    return candidate;
}

double air_math_compute_inline_aligned_baseline_y(double line_top,
                                                  double used_line_height,
                                                  double peer_text_baseline_y,
                                                  double glyph_loc_y,
                                                  double math_ascent,
                                                  double math_descent) {
    double safe_top = air_is_finite_double(line_top) ? line_top : 0.0;
    double safe_ascent = (air_is_finite_double(math_ascent) && math_ascent > 0.0) ? math_ascent : 0.0;
    double safe_descent = (air_is_finite_double(math_descent) && math_descent > 0.0) ? math_descent : 0.0;
    double total_math_h = safe_ascent + safe_descent;
    double safe_height = (air_is_finite_double(used_line_height) && used_line_height > 0.0)
        ? used_line_height
        : total_math_h;

    double min_y = safe_top + safe_ascent;
    if (safe_height < total_math_h) {
        return min_y;
    }
    double max_y = safe_top + safe_height - safe_descent;
    double candidate = (air_is_finite_double(peer_text_baseline_y) && peer_text_baseline_y > 0.01)
        ? (safe_top + peer_text_baseline_y)
        : (safe_top + air_math_resolve_glyph_baseline_y(glyph_loc_y, safe_ascent));
    if (candidate < min_y) {
        return min_y;
    }
    if (candidate > max_y) {
        return max_y;
    }
    return candidate;
}

bool air_richtext_should_clamp_top_alignment_inset(bool is_rendered_richtext,
                                                   double first_line_max_font_size,
                                                   double base_font_size,
                                                   bool first_line_has_math_attachment) {
    if (!is_rendered_richtext) {
        return false;
    }
    if (first_line_has_math_attachment) {
        return true;
    }
    if (air_is_finite_double(first_line_max_font_size) &&
        air_is_finite_double(base_font_size) &&
        base_font_size > 0.0 &&
        first_line_max_font_size > base_font_size + 0.5) {
        return true;
    }
    return false;
}

double air_richtext_adjust_top_alignment_inset(double orig_top_inset,
                                               bool is_rendered_richtext,
                                               double first_line_max_font_size,
                                               double base_font_size,
                                               bool first_line_has_math_attachment) {
    if (!air_is_finite_double(orig_top_inset)) {
        return 0.0;
    }
    if (!is_rendered_richtext || orig_top_inset <= 0.0) {
        return orig_top_inset;
    }
    if (first_line_has_math_attachment) {
        return 0.0;
    }
    if (air_richtext_should_clamp_top_alignment_inset(is_rendered_richtext,
                                                      first_line_max_font_size,
                                                      base_font_size,
                                                      false)) {
        return (orig_top_inset > 4.0) ? 4.0 : orig_top_inset;
    }
    return orig_top_inset;
}

double air_richtext_quantize_width(double width) {
    if (!air_is_finite_double(width) || width <= 0.0) {
        return 0.0;
    }
    if (width < 120.0) {
        return 120.0;
    }
    double bucket = floor(width / 32.0) * 32.0;
    if (bucket < 120.0) {
        bucket = 120.0;
    }
    return bucket;
}

void air_code_card_compute_vertical_bounds(double first_line_top,
                                           double first_glyph_baseline_y,
                                           double last_line_top,
                                           double last_glyph_baseline_y,
                                           double font_ascender,
                                           double font_descender,
                                           double top_pad,
                                           double bottom_pad,
                                           double *out_card_top,
                                           double *out_card_bottom) {
    double safe_first_top = air_is_finite_double(first_line_top) ? first_line_top : 0.0;
    double safe_last_top = air_is_finite_double(last_line_top) ? last_line_top : safe_first_top;
    double safe_asc = (air_is_finite_double(font_ascender) && font_ascender > 0.0) ? font_ascender : 11.0;
    double safe_desc = air_is_finite_double(font_descender) ? font_descender : -3.5;
    if (safe_desc > 0.0) {
        safe_desc = -safe_desc;
    }
    double safe_first_base = (air_is_finite_double(first_glyph_baseline_y) && first_glyph_baseline_y > 0.01)
        ? first_glyph_baseline_y
        : safe_asc;
    double safe_last_base = (air_is_finite_double(last_glyph_baseline_y) && last_glyph_baseline_y > 0.01)
        ? last_glyph_baseline_y
        : safe_asc;
    double safe_tpad = (air_is_finite_double(top_pad) && top_pad >= 0.0) ? top_pad : 6.0;
    double safe_bpad = (air_is_finite_double(bottom_pad) && bottom_pad >= 0.0) ? bottom_pad : 7.0;

    double first_glyph_top = safe_first_top + safe_first_base - safe_asc;
    double last_glyph_bottom = safe_last_top + safe_last_base - safe_desc;

    double card_top = first_glyph_top - safe_tpad;
    if ((first_glyph_top - safe_first_top) >= 10.0 && card_top < safe_first_top + 4.0) {
        card_top = safe_first_top + 4.0;
    }
    double card_bottom = last_glyph_bottom + safe_bpad;
    if (card_bottom < card_top + 4.0) {
        card_bottom = card_top + 4.0;
    }

    if (out_card_top) {
        *out_card_top = card_top;
    }
    if (out_card_bottom) {
        *out_card_bottom = card_bottom;
    }
}

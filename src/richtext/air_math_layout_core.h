#ifndef AIRIMESSAGE7_AIR_MATH_LAYOUT_CORE_H
#define AIRIMESSAGE7_AIR_MATH_LAYOUT_CORE_H

#include "AirRichTextTypes.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AIR_MATH_MAX_REASONABLE_WIDTH      4096.0
#define AIR_MATH_MAX_REASONABLE_HEIGHT     4096.0
#define AIR_MATH_MAX_COMMANDS              512U

/* Tuned for 1st-gen iPad Air (1 GB RAM) inside MobileSMS */
#define AIR_CACHE_RENDERED_COUNT_LIMIT     160U
#define AIR_CACHE_RENDERED_COST_LIMIT      (4U * 1024U * 1024U)
#define AIR_CACHE_MATH_COUNT_LIMIT         128U
#define AIR_CACHE_MATH_COST_LIMIT          (2U * 1024U * 1024U)
#define AIR_CACHE_MARKDOWN_COUNT_LIMIT     192U
#define AIR_CACHE_MARKDOWN_COST_LIMIT      (1024U * 1024U)

#define AIR_CACHE_KEY_HEX_LEN              32U
#define AIR_CACHE_KEY_BUF_SIZE             192U

typedef struct {
    double x;
    double y;
    double width;
    double height;
} AirMathRect;

typedef struct {
    size_t maxLatexLen;
    size_t maxMessageBytes;
    size_t maxFormulasPerMsg;
    size_t maxNestingDepth;
    size_t maxMatrixRows;
    size_t maxMatrixCols;
    size_t maxMatrixCells;
    size_t maxCommands;
} AirMathComplexityLimits;

typedef struct {
    size_t byteOffset;
    size_t byteLength;
    AirMathDisplayMode displayMode;
    bool fallbackToLatex;
} AirMathUtf8Span;

typedef struct {
    size_t utf16Offset;
    size_t utf16Length;
    AirMathDisplayMode displayMode;
    bool isAttachment;
} AirMathUtf16Span;

typedef struct {
    const char *content;
    size_t contentLen;
    const char *fontName;
    double fontSize;
    int contentKind;
    AirMathDisplayMode mathMode;
    double maxWidth;
    uint32_t textColorRGBA;
    bool isOutgoing;
    uint32_t renderVersion;
} AirCacheKeyParams;

/* 1. Layout metrics validation, proportional scaling, and attachment bounds */
bool air_math_metrics_are_valid(double width, double ascent, double descent, double height);

bool air_math_layout_fit(double raw_width,
                         double raw_ascent,
                         double raw_descent,
                         double max_bubble_width,
                         double min_readable_scale,
                         AirMathMetrics *out_metrics);

AirMathRect air_math_attachment_bounds(const AirMathMetrics *metrics);

double air_math_compute_bubble_available_width(double max_bubble_width,
                                               double left_inset,
                                               double right_inset,
                                               double extra_padding);

/* 2. UTF-8 / UTF-16 index mapping for Emoji, CJK, and multi-formula attachments */
size_t air_utf8_to_utf16_offset(const char *utf8, size_t utf8_byte_len, size_t byte_offset);

size_t air_utf16_to_utf8_offset(const char *utf8, size_t utf8_byte_len, size_t utf16_offset);

bool air_utf8_range_to_utf16_range(const char *utf8,
                                   size_t utf8_byte_len,
                                   size_t byte_start,
                                   size_t byte_len,
                                   size_t *out_utf16_start,
                                   size_t *out_utf16_len);

size_t air_math_map_spans_to_utf16(const char *utf8,
                                   size_t utf8_byte_len,
                                   const AirMathUtf8Span *spans,
                                   size_t span_count,
                                   AirMathUtf16Span *out_spans,
                                   size_t out_cap);

/* 3. Complexity and quota guard */
AirMathComplexityLimits air_math_default_limits(void);

AirMathFallbackReason air_math_check_complexity(const char *latex,
                                                size_t len,
                                                const AirMathComplexityLimits *limits);

AirMathFallbackReason air_math_check_message_quota(size_t message_bytes,
                                                   size_t formula_count,
                                                   const AirMathComplexityLimits *limits);

const char *air_math_fallback_reason_string(AirMathFallbackReason reason);

/* 4. Protected configuration account isolation (config@airbanner7 / config@airvoice7) */
bool air_richtext_is_protected_account(const char *account_or_chat_id);

/* 5. Safe 128-bit content hashing, cache key generation, and memory cost estimation */
void air_richtext_hash_128(const void *data, size_t len, uint64_t *out_hi, uint64_t *out_lo);

void air_richtext_hash_hex(const void *data, size_t len, char out_hex[AIR_CACHE_KEY_HEX_LEN + 1]);

bool air_richtext_build_cache_key(const AirCacheKeyParams *params,
                                  char *out_buf,
                                  size_t out_cap);

size_t air_richtext_estimate_cost(size_t utf16_len, size_t attachment_count);

/* 6. Vector math drawing gate, baseline fallback, and first-line top-inset clamp */
typedef enum {
    AIR_LM_DRAW_STATE_UNSET = 0,
    AIR_LM_DRAW_STATE_ENABLED = 1,
    AIR_LM_DRAW_STATE_DISABLED = 2
} AirLayoutManagerDrawState;

bool air_math_drawing_should_allow_layout_manager(bool is_mobile_sms,
                                                  bool richtext_enabled,
                                                  AirLayoutManagerDrawState lm_state);

bool air_math_drawing_should_render_glyph(size_t glyph_idx,
                                          size_t total_glyphs,
                                          size_t range_loc,
                                          size_t range_len,
                                          bool has_display,
                                          bool not_shown_attr);

double air_math_resolve_glyph_baseline_y(double glyph_loc_y, double math_ascent);

double air_math_compute_clamped_baseline_y(double line_top,
                                           double used_line_height,
                                           double glyph_loc_y,
                                           double math_ascent,
                                           double math_descent,
                                           bool is_display_mode);

double air_math_compute_inline_aligned_baseline_y(double line_top,
                                                  double used_line_height,
                                                  double peer_text_baseline_y,
                                                  double glyph_loc_y,
                                                  double math_ascent,
                                                  double math_descent);

bool air_richtext_should_clamp_top_alignment_inset(bool is_rendered_richtext,
                                                   double first_line_max_font_size,
                                                   double base_font_size,
                                                   bool first_line_has_math_attachment);

double air_richtext_adjust_top_alignment_inset(double orig_top_inset,
                                               bool is_rendered_richtext,
                                               double first_line_max_font_size,
                                               double base_font_size,
                                               bool first_line_has_math_attachment);

double air_richtext_quantize_width(double width);

void air_code_card_compute_vertical_bounds(double first_line_top,
                                           double first_glyph_baseline_y,
                                           double last_line_top,
                                           double last_glyph_baseline_y,
                                           double font_ascender,
                                           double font_descender,
                                           double top_pad,
                                           double bottom_pad,
                                           double *out_card_top,
                                           double *out_card_bottom);

#ifdef __cplusplus
}
#endif

#endif /* AIRIMESSAGE7_AIR_MATH_LAYOUT_CORE_H */

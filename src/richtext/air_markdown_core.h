#ifndef AIRIMESSAGE7_AIR_MARKDOWN_CORE_H
#define AIRIMESSAGE7_AIR_MARKDOWN_CORE_H

#include "AirRichTextTypes.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    AIR_MD_BLOCK_PARAGRAPH = 0,
    AIR_MD_BLOCK_HEADING = 1,
    AIR_MD_BLOCK_CODE = 2,
    AIR_MD_BLOCK_QUOTE = 3,
    AIR_MD_BLOCK_LIST_ITEM = 4,
    AIR_MD_BLOCK_HR = 5,
    AIR_MD_BLOCK_TABLE = 6
} air_md_block_type_t;

typedef enum {
    AIR_MD_ALIGN_DEFAULT = 0,
    AIR_MD_ALIGN_LEFT = 1,
    AIR_MD_ALIGN_CENTER = 2,
    AIR_MD_ALIGN_RIGHT = 3
} air_md_align_t;

typedef enum {
    AIR_MD_STYLE_NONE = 0,
    AIR_MD_STYLE_BOLD = (1u << 0),
    AIR_MD_STYLE_ITALIC = (1u << 1),
    AIR_MD_STYLE_CODE = (1u << 2),
    AIR_MD_STYLE_LINK = (1u << 3),
    AIR_MD_STYLE_STRIKETHROUGH = (1u << 4),
    AIR_MD_STYLE_MATH_INLINE = (1u << 5),
    AIR_MD_STYLE_MATH_DISPLAY = (1u << 6)
} air_md_style_flags_t;

typedef struct {
    size_t offset;
    size_t length;
    unsigned int style;
    char *url;
    char *latex;
} air_md_span_t;

typedef struct {
    air_md_align_t align;
    char *text;
    size_t text_len;
    air_md_span_t *spans;
    size_t span_count;
    size_t span_cap;
} air_md_table_cell_t;

typedef struct {
    bool is_header;
    air_md_table_cell_t *cells;
    size_t cell_count;
    size_t cell_cap;
} air_md_table_row_t;

typedef struct {
    air_md_block_type_t type;
    int level;
    int quote_depth;
    int list_depth;
    bool list_ordered;
    unsigned int list_index;
    bool list_continuation;
    bool is_task;
    bool task_checked;
    char *code_lang;
    char *text;
    size_t text_len;
    air_md_span_t *spans;
    size_t span_count;
    size_t span_cap;
    size_t table_col_count;
    air_md_table_row_t *table_rows;
    size_t table_row_count;
    size_t table_row_cap;
} air_md_block_t;

typedef struct {
    air_md_block_t *blocks;
    size_t block_count;
    size_t block_cap;
    size_t inline_math_count;
    size_t display_math_count;
    size_t heading_count;
    size_t code_block_count;
    size_t table_count;
    size_t link_count;
    bool used_fast_path;
} air_md_doc_t;

/* Fast content kind classification (plain / markdown / html / math-only) */
AirRichTextContentKind air_richtext_detect_kind(const char *text);

/* Returns true if trimmed input is a syntactically valid JSON object or array */
bool air_richtext_is_json_document(const char *text, size_t len);

/* Lightweight HTML safety filter (strips unsafe tags, handlers, remote media) */
int air_richtext_sanitize_html(const char *html, char *out, size_t out_cap);
char *air_richtext_sanitize_html_alloc(const char *html);

/* Pure-native safe HTML to Markdown conversion (zero WebKit / NSHTMLTextDocumentType) */
char *air_richtext_html_to_markdown_alloc(const char *html);

/* Context-aware Markdown + LaTeX parser powered by md4c; caller frees via air_md_doc_free() */
bool air_md_parse(const char *markdown, air_md_doc_t *out_doc);
void air_md_doc_free(air_md_doc_t *doc);

/* Versioned pure-AST binary serialization for L2 disk cache (zero images/bitmaps) */
bool air_md_doc_serialize(const air_md_doc_t *doc, uint8_t **out_buf, size_t *out_len);
bool air_md_doc_deserialize(const uint8_t *buf, size_t len, air_md_doc_t *out_doc);

#ifdef __cplusplus
}
#endif

#endif /* AIRIMESSAGE7_AIR_MARKDOWN_CORE_H */

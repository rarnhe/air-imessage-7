#include "air_markdown_core.h"

#include "../../vendor/md4c/entity.h"
#include "../../vendor/md4c/md4c.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char *buf;
    size_t len;
    size_t cap;
} air_strbuf_t;

static bool air_strbuf_reserve(air_strbuf_t *sb, size_t extra) {
    if (!sb) return false;
    if (extra > SIZE_MAX - sb->len - 1) return false;
    size_t needed = sb->len + extra + 1;
    if (needed <= sb->cap) return true;
    size_t new_cap = (sb->cap == 0) ? 128 : sb->cap;
    while (new_cap < needed) {
        if (new_cap > SIZE_MAX / 2) {
            new_cap = needed;
            break;
        }
        new_cap *= 2;
    }
    char *nb = (char *)realloc(sb->buf, new_cap);
    if (!nb) return false;
    sb->buf = nb;
    sb->cap = new_cap;
    return true;
}

static bool air_strbuf_append(air_strbuf_t *sb, const char *s, size_t len) {
    if (!air_strbuf_reserve(sb, len)) return false;
    if (len > 0 && s) {
        memcpy(sb->buf + sb->len, s, len);
        sb->len += len;
    }
    sb->buf[sb->len] = '\0';
    return true;
}

static bool air_strbuf_append_char(air_strbuf_t *sb, char c) {
    return air_strbuf_append(sb, &c, 1);
}

static bool air_strbuf_append_utf8_cp(air_strbuf_t *sb, unsigned int cp) {
    unsigned char tmp[4];
    size_t n = 0;
    if (cp == 0 || (cp >= 0xD800u && cp <= 0xDFFFu) || cp > 0x10FFFFu) {
        cp = 0xFFFDu;
    }
    if (cp <= 0x7Fu) {
        tmp[0] = (unsigned char)cp;
        n = 1;
    } else if (cp <= 0x7FFu) {
        tmp[0] = (unsigned char)(0xC0u | (cp >> 6));
        tmp[1] = (unsigned char)(0x80u | (cp & 0x3Fu));
        n = 2;
    } else if (cp <= 0xFFFFu) {
        tmp[0] = (unsigned char)(0xE0u | (cp >> 12));
        tmp[1] = (unsigned char)(0x80u | ((cp >> 6) & 0x3Fu));
        tmp[2] = (unsigned char)(0x80u | (cp & 0x3Fu));
        n = 3;
    } else {
        tmp[0] = (unsigned char)(0xF0u | (cp >> 18));
        tmp[1] = (unsigned char)(0x80u | ((cp >> 12) & 0x3Fu));
        tmp[2] = (unsigned char)(0x80u | ((cp >> 6) & 0x3Fu));
        tmp[3] = (unsigned char)(0x80u | (cp & 0x3Fu));
        n = 4;
    }
    return air_strbuf_append(sb, (const char *)tmp, n);
}

static char *air_strdup_range(const char *s, size_t len) {
    char *p = (char *)malloc(len + 1);
    if (!p) return NULL;
    if (len > 0 && s) memcpy(p, s, len);
    p[len] = '\0';
    return p;
}

static int air_strncasecmp_local(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)tolower((unsigned char)a[i]);
        unsigned char cb = (unsigned char)tolower((unsigned char)b[i]);
        if (ca != cb) return (int)ca - (int)cb;
        if (ca == '\0') return 0;
    }
    return 0;
}

/* ==================== JSON Detection (Document & Inline Object) ==================== */

static void json_skip_ws(const char *s, size_t len, size_t *pos) {
    while (*pos < len) {
        char c = s[*pos];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            (*pos)++;
        } else {
            break;
        }
    }
}

static bool json_parse_string(const char *s, size_t len, size_t *pos) {
    if (*pos >= len || s[*pos] != '"') return false;
    (*pos)++;
    while (*pos < len) {
        unsigned char c = (unsigned char)s[*pos];
        if (c == '"') {
            (*pos)++;
            return true;
        }
        if (c < 0x20u) return false;
        if (c == '\\') {
            (*pos)++;
            if (*pos >= len) return false;
            char esc = s[*pos];
            if (esc == '"' || esc == '\\' || esc == '/' || esc == 'b' ||
                esc == 'f' || esc == 'n' || esc == 'r' || esc == 't') {
                (*pos)++;
            } else if (esc == 'u') {
                (*pos)++;
                for (int k = 0; k < 4; k++) {
                    if (*pos >= len || !isxdigit((unsigned char)s[*pos])) return false;
                    (*pos)++;
                }
            } else {
                return false;
            }
        } else {
            (*pos)++;
        }
    }
    return false;
}

static bool json_parse_number(const char *s, size_t len, size_t *pos) {
    size_t p = *pos;
    if (p < len && s[p] == '-') p++;
    if (p >= len) return false;
    if (s[p] == '0') {
        p++;
    } else if (s[p] >= '1' && s[p] <= '9') {
        while (p < len && isdigit((unsigned char)s[p])) p++;
    } else {
        return false;
    }
    if (p < len && s[p] == '.') {
        p++;
        if (p >= len || !isdigit((unsigned char)s[p])) return false;
        while (p < len && isdigit((unsigned char)s[p])) p++;
    }
    if (p < len && (s[p] == 'e' || s[p] == 'E')) {
        p++;
        if (p < len && (s[p] == '+' || s[p] == '-')) p++;
        if (p >= len || !isdigit((unsigned char)s[p])) return false;
        while (p < len && isdigit((unsigned char)s[p])) p++;
    }
    *pos = p;
    return true;
}

static bool json_parse_value(const char *s, size_t len, size_t *pos, int depth) {
    if (depth > 64) return false;
    json_skip_ws(s, len, pos);
    if (*pos >= len) return false;
    char c = s[*pos];
    if (c == '"') return json_parse_string(s, len, pos);
    if (c == '-' || isdigit((unsigned char)c)) return json_parse_number(s, len, pos);
    if (c == 't') {
        if (len - *pos >= 4 && memcmp(s + *pos, "true", 4) == 0) {
            *pos += 4;
            return true;
        }
        return false;
    }
    if (c == 'f') {
        if (len - *pos >= 5 && memcmp(s + *pos, "false", 5) == 0) {
            *pos += 5;
            return true;
        }
        return false;
    }
    if (c == 'n') {
        if (len - *pos >= 4 && memcmp(s + *pos, "null", 4) == 0) {
            *pos += 4;
            return true;
        }
        return false;
    }
    if (c == '{') {
        (*pos)++;
        json_skip_ws(s, len, pos);
        if (*pos < len && s[*pos] == '}') {
            (*pos)++;
            return true;
        }
        while (1) {
            json_skip_ws(s, len, pos);
            if (!json_parse_string(s, len, pos)) return false;
            json_skip_ws(s, len, pos);
            if (*pos >= len || s[*pos] != ':') return false;
            (*pos)++;
            if (!json_parse_value(s, len, pos, depth + 1)) return false;
            json_skip_ws(s, len, pos);
            if (*pos >= len) return false;
            if (s[*pos] == '}') {
                (*pos)++;
                return true;
            }
            if (s[*pos] != ',') return false;
            (*pos)++;
        }
    }
    if (c == '[') {
        (*pos)++;
        json_skip_ws(s, len, pos);
        if (*pos < len && s[*pos] == ']') {
            (*pos)++;
            return true;
        }
        while (1) {
            if (!json_parse_value(s, len, pos, depth + 1)) return false;
            json_skip_ws(s, len, pos);
            if (*pos >= len) return false;
            if (s[*pos] == ']') {
                (*pos)++;
                return true;
            }
            if (s[*pos] != ',') return false;
            (*pos)++;
        }
    }
    return false;
}

bool air_richtext_is_json_document(const char *text, size_t len) {
    if (!text || len == 0) return false;
    size_t pos = 0;
    json_skip_ws(text, len, &pos);
    if (pos >= len) return false;
    if (text[pos] != '{' && text[pos] != '[') return false;
    if (!json_parse_value(text, len, &pos, 0)) return false;
    json_skip_ws(text, len, &pos);
    return pos == len;
}

static bool json_try_span_object(const char *text, size_t len, size_t start, size_t *out_end) {
    if (!text || start >= len || text[start] != '{') return false;
    size_t p = start + 1;
    json_skip_ws(text, len, &p);
    if (p >= len || text[p] != '"') return false;
    size_t pos = start;
    if (!json_parse_value(text, len, &pos, 0)) return false;
    *out_end = pos;
    return true;
}

/* ==================== Lightweight HTML Safety Filter ==================== */

static bool is_safe_html_tag_name(const char *name, size_t len) {
    static const char *const kTags[] = {
        "b", "i", "u", "s", "del", "p", "a", "strong", "em", "span", "br",
        "pre", "code", "ul", "ol", "li", "blockquote",
        "h1", "h2", "h3", "h4", "h5", "h6", "div", "hr"
    };
    for (size_t i = 0; i < sizeof(kTags) / sizeof(kTags[0]); i++) {
        size_t tlen = strlen(kTags[i]);
        if (len == tlen && air_strncasecmp_local(name, kTags[i], tlen) == 0) {
            return true;
        }
    }
    return false;
}

static bool is_dangerous_strip_block_tag(const char *name, size_t len) {
    static const char *const kDanger[] = {
        "script", "iframe", "object", "embed", "applet", "style", "noscript",
        "svg", "math", "video", "audio", "source", "form", "input", "button",
        "textarea", "select", "meta", "link", "base"
    };
    for (size_t i = 0; i < sizeof(kDanger) / sizeof(kDanger[0]); i++) {
        size_t tlen = strlen(kDanger[i]);
        if (len == tlen && air_strncasecmp_local(name, kDanger[i], tlen) == 0) {
            return true;
        }
    }
    return false;
}

static bool is_void_media_tag(const char *name, size_t len) {
    static const char *const kMedia[] = {
        "img", "picture", "track"
    };
    for (size_t i = 0; i < sizeof(kMedia) / sizeof(kMedia[0]); i++) {
        size_t tlen = strlen(kMedia[i]);
        if (len == tlen && air_strncasecmp_local(name, kMedia[i], tlen) == 0) {
            return true;
        }
    }
    return false;
}

static bool is_safe_href_value(const char *val, size_t val_len) {
    if (!val || val_len == 0) return false;
    const char *v = val;
    size_t vl = val_len;
    while (vl > 0 && (isspace((unsigned char)*v) || (unsigned char)*v < 0x20u)) {
        v++;
        vl--;
    }
    if (vl == 0) return false;
    if (vl >= 11 && air_strncasecmp_local(v, "javascript:", 11) == 0) return false;
    if (vl >= 9 && air_strncasecmp_local(v, "vbscript:", 9) == 0) return false;
    if (vl >= 5 && air_strncasecmp_local(v, "data:", 5) == 0) return false;
    return true;
}

static bool style_has_unsafe_directive(const char *val, size_t val_len) {
    if (!val || val_len == 0) return false;
    for (size_t i = 0; i < val_len; i++) {
        if (i + 4 <= val_len && air_strncasecmp_local(val + i, "url(", 4) == 0) return true;
        if (i + 11 <= val_len && air_strncasecmp_local(val + i, "expression(", 11) == 0) return true;
        if (i + 7 <= val_len && air_strncasecmp_local(val + i, "@import", 7) == 0) return true;
    }
    return false;
}

static bool sanitize_tag_attributes_sb(const char *attr_start, size_t attr_len, air_strbuf_t *sb) {
    const char *p = attr_start;
    const char *end = attr_start + attr_len;
    while (p < end) {
        while (p < end && isspace((unsigned char)*p)) p++;
        if (p >= end) break;
        if (*p == '/') {
            if (!air_strbuf_append(sb, "/", 1)) return false;
            p++;
            continue;
        }
        const char *name_s = p;
        while (p < end && (isalnum((unsigned char)*p) || *p == '-' || *p == '_' || *p == ':')) p++;
        size_t name_l = (size_t)(p - name_s);
        while (p < end && isspace((unsigned char)*p)) p++;
        const char *val_s = NULL;
        size_t val_l = 0;
        if (p < end && *p == '=') {
            p++;
            while (p < end && isspace((unsigned char)*p)) p++;
            if (p < end && (*p == '"' || *p == '\'')) {
                char quote = *p++;
                val_s = p;
                while (p < end && *p != quote) p++;
                val_l = (size_t)(p - val_s);
                if (p < end && *p == quote) p++;
            } else {
                val_s = p;
                while (p < end && !isspace((unsigned char)*p)) p++;
                val_l = (size_t)(p - val_s);
            }
        }
        if (name_l >= 2 && air_strncasecmp_local(name_s, "on", 2) == 0) {
            continue;
        }
        bool is_href = (name_l == 4 && air_strncasecmp_local(name_s, "href", 4) == 0);
        bool is_style = (name_l == 5 && air_strncasecmp_local(name_s, "style", 5) == 0);
        bool is_color = (name_l == 5 && air_strncasecmp_local(name_s, "color", 5) == 0);
        if (!is_href && !is_style && !is_color) {
            continue;
        }
        if (is_href && val_s && !is_safe_href_value(val_s, val_l)) {
            continue;
        }
        if (is_style && val_s && style_has_unsafe_directive(val_s, val_l)) {
            continue;
        }
        if (!air_strbuf_append(sb, " ", 1)) return false;
        if (!air_strbuf_append(sb, name_s, name_l)) return false;
        if (val_s) {
            if (!air_strbuf_append(sb, "=\"", 2)) return false;
            if (!air_strbuf_append(sb, val_s, val_l)) return false;
            if (!air_strbuf_append(sb, "\"", 1)) return false;
        }
    }
    return true;
}

char *air_richtext_sanitize_html_alloc(const char *html) {
    if (!html) return NULL;
    air_strbuf_t sb = { NULL, 0, 0 };
    if (!air_strbuf_append(&sb, "", 0)) return NULL;

    const char *p = html;
    while (*p) {
        if (*p != '<') {
            if (!air_strbuf_append_char(&sb, *p)) {
                free(sb.buf);
                return NULL;
            }
            p++;
            continue;
        }
        const char *q = p + 1;
        bool is_close = false;
        if (*q == '/') {
            is_close = true;
            q++;
        }
        if (!isalpha((unsigned char)*q)) {
            if (!air_strbuf_append(&sb, "&lt;", 4)) {
                free(sb.buf);
                return NULL;
            }
            p++;
            continue;
        }
        const char *name_s = q;
        while (*q && isalnum((unsigned char)*q)) q++;
        size_t name_l = (size_t)(q - name_s);
        const char *close_gt = strchr(q, '>');
        if (!close_gt) {
            if (!air_strbuf_append(&sb, "&lt;", 4)) {
                free(sb.buf);
                return NULL;
            }
            p++;
            continue;
        }

        if (!is_close && is_dangerous_strip_block_tag(name_s, name_l)) {
            bool self_closed = (close_gt > q && close_gt[-1] == '/');
            p = close_gt + 1;
            if (!self_closed) {
                while (*p) {
                    if (p[0] == '<' && p[1] == '/' &&
                        air_strncasecmp_local(p + 2, name_s, name_l) == 0 &&
                        (p[2 + name_l] == '>' || isspace((unsigned char)p[2 + name_l]))) {
                        const char *end_tag = strchr(p + 2 + name_l, '>');
                        if (end_tag) {
                            p = end_tag + 1;
                            break;
                        }
                    }
                    p++;
                }
            }
            continue;
        }

        if (is_void_media_tag(name_s, name_l) || !is_safe_html_tag_name(name_s, name_l)) {
            p = close_gt + 1;
            continue;
        }

        if (!air_strbuf_append(&sb, is_close ? "</" : "<", is_close ? 2 : 1) ||
            !air_strbuf_append(&sb, name_s, name_l)) {
            free(sb.buf);
            return NULL;
        }
        if (!is_close && close_gt > q) {
            if (!sanitize_tag_attributes_sb(q, (size_t)(close_gt - q), &sb)) {
                free(sb.buf);
                return NULL;
            }
        }
        if (!air_strbuf_append(&sb, ">", 1)) {
            free(sb.buf);
            return NULL;
        }
        p = close_gt + 1;
    }
    return sb.buf;
}

int air_richtext_sanitize_html(const char *html, char *out, size_t out_cap) {
    if (!html || !out || out_cap == 0) return -1;
    char *san = air_richtext_sanitize_html_alloc(html);
    if (!san) return -1;
    size_t len = strlen(san);
    if (len >= out_cap) {
        free(san);
        out[0] = '\0';
        return -1;
    }
    memcpy(out, san, len + 1);
    free(san);
    return (int)len;
}

/* ==================== Context-Aware Math Preprocessor & Detection ==================== */

typedef struct {
    char *latex;
    size_t len;
    bool is_display;
} air_math_token_t;

typedef struct {
    air_math_token_t *items;
    size_t count;
    size_t cap;
    char sentinel_open;
    char sentinel_close;
} air_math_table_t;

static void air_math_table_free(air_math_table_t *tbl) {
    if (!tbl) return;
    for (size_t i = 0; i < tbl->count; i++) {
        free(tbl->items[i].latex);
    }
    free(tbl->items);
    memset(tbl, 0, sizeof(*tbl));
}

static bool is_horiz_space(char c);
static bool is_any_space(char c);

static bool air_math_table_push(air_math_table_t *tbl,
                                const char *latex,
                                size_t len,
                                bool is_display,
                                size_t *out_idx) {
    while (len > 0 && is_any_space(latex[0])) {
        latex++;
        len--;
    }
    while (len > 0 && is_any_space(latex[len - 1])) {
        len--;
    }
    if (tbl->count >= tbl->cap) {
        size_t nc = (tbl->cap == 0) ? 8 : tbl->cap * 2;
        air_math_token_t *ni = (air_math_token_t *)realloc(tbl->items, nc * sizeof(air_math_token_t));
        if (!ni) return false;
        tbl->items = ni;
        tbl->cap = nc;
    }
    char *copy = air_strdup_range(latex, len);
    if (!copy) return false;
    size_t idx = tbl->count++;
    tbl->items[idx].latex = copy;
    tbl->items[idx].len = len;
    tbl->items[idx].is_display = is_display;
    if (out_idx) *out_idx = idx;
    return true;
}

static bool is_horiz_space(char c) {
    return c == ' ' || c == '\t';
}

static bool is_any_space(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static bool has_non_space(const char *s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (!is_any_space(s[i])) return true;
    }
    return false;
}

static bool is_fence_line_start(const char *line, size_t line_len, char *out_char, size_t *out_len) {
    size_t i = 0;
    while (i < line_len && i < 3 && line[i] == ' ') i++;
    if (i >= line_len) return false;
    char ch = line[i];
    if (ch != '`' && ch != '~') return false;
    size_t cnt = 0;
    while (i + cnt < line_len && line[i + cnt] == ch) cnt++;
    if (cnt < 3) return false;
    if (ch == '`') {
        for (size_t k = i + cnt; k < line_len; k++) {
            if (line[k] == '`') return false;
        }
    }
    if (out_char) *out_char = ch;
    if (out_len) *out_len = cnt;
    return true;
}

static bool is_fence_line_close(const char *line, size_t line_len, char fence_char, size_t min_len) {
    size_t i = 0;
    while (i < line_len && i < 3 && line[i] == ' ') i++;
    size_t cnt = 0;
    while (i + cnt < line_len && line[i + cnt] == fence_char) cnt++;
    if (cnt < min_len) return false;
    for (size_t k = i + cnt; k < line_len; k++) {
        if (line[k] != ' ' && line[k] != '\t' && line[k] != '\r') return false;
    }
    return true;
}

static size_t line_end_offset(const char *s, size_t len, size_t line_start) {
    const char *nl = (const char *)memchr(s + line_start, '\n', len - line_start);
    return nl ? (size_t)(nl - s) : len;
}

static bool is_blank_line(const char *s, size_t line_start, size_t line_end) {
    for (size_t i = line_start; i < line_end; i++) {
        if (s[i] != ' ' && s[i] != '\t' && s[i] != '\r') return false;
    }
    return true;
}

static size_t count_backslashes_before(const char *s, size_t pos) {
    size_t cnt = 0;
    while (pos > 0 && s[pos - 1] == '\\') {
        cnt++;
        pos--;
    }
    return cnt;
}

static bool find_inline_code_end(const char *s, size_t len, size_t open_start, size_t tick_len, size_t *out_after) {
    size_t i = open_start + tick_len;
    while (i < len) {
        if (s[i] == '\n') {
            size_t next_start = i + 1;
            size_t next_end = line_end_offset(s, len, next_start);
            if (is_blank_line(s, next_start, next_end)) return false;
            i++;
            continue;
        }
        if (s[i] == '`') {
            size_t cnt = 0;
            while (i + cnt < len && s[i + cnt] == '`') cnt++;
            if (cnt == tick_len) {
                *out_after = i + cnt;
                return true;
            }
            i += cnt;
            continue;
        }
        i++;
    }
    return false;
}

static bool find_paren_or_bracket_math_end(const char *s,
                                           size_t len,
                                           size_t content_start,
                                           char close_ch,
                                           size_t *out_content_end) {
    size_t i = content_start;
    while (i + 1 < len) {
        if (s[i] == '\n') {
            size_t ls = i + 1;
            size_t le = line_end_offset(s, len, ls);
            if (is_blank_line(s, ls, le)) return false;
            if (is_fence_line_start(s + ls, le - ls, NULL, NULL)) return false;
            i++;
            continue;
        }
        if (s[i] == '\\' && s[i + 1] == close_ch) {
            if ((count_backslashes_before(s, i) % 2) == 0) {
                *out_content_end = i;
                return true;
            }
        }
        i++;
    }
    return false;
}

static bool find_double_dollar_end(const char *s, size_t len, size_t content_start, size_t *out_content_end) {
    size_t i = content_start;
    while (i + 1 < len) {
        if (s[i] == '\n') {
            size_t ls = i + 1;
            size_t le = line_end_offset(s, len, ls);
            if (is_blank_line(s, ls, le)) return false;
            if (is_fence_line_start(s + ls, le - ls, NULL, NULL)) return false;
            i++;
            continue;
        }
        if (s[i] == '$') {
            size_t cnt = 0;
            while (i + cnt < len && s[i + cnt] == '$') cnt++;
            if (cnt == 2 && (count_backslashes_before(s, i) % 2) == 0) {
                *out_content_end = i;
                return true;
            }
            i += cnt;
            continue;
        }
        i++;
    }
    return false;
}

static bool is_utf8_cjk_currency_punct(const char *s, size_t remaining) {
    if (!s || remaining < 3) return false;
    unsigned char b0 = (unsigned char)s[0];
    unsigned char b1 = (unsigned char)s[1];
    unsigned char b2 = (unsigned char)s[2];
    /* 。 (E3 80 82), 、 (E3 80 81) */
    if (b0 == 0xE3u && b1 == 0x80u && (b2 == 0x81u || b2 == 0x82u)) return true;
    /* Fullwidth punct: ！(81), ）(89), ，(8C), ：(9A), ；(9B), ？(9F) */
    if (b0 == 0xEFu && b1 == 0xBCu &&
        (b2 == 0x81u || b2 == 0x89u || b2 == 0x8Cu ||
         b2 == 0x9Au || b2 == 0x9Bu || b2 == 0x9Fu)) {
        return true;
    }
    return false;
}

static bool span_looks_like_currency(const char *content, size_t len) {
    if (len == 0 || !isdigit((unsigned char)content[0])) return false;
    size_t i = 0;
    while (i < len && (isdigit((unsigned char)content[i]) || content[i] == ',' || content[i] == '.')) {
        i++;
    }
    if (i == len) return true;
    /* Digits immediately followed by CJK sentence/clause punctuation (e.g. $100。, $5，) */
    if (is_utf8_cjk_currency_punct(content + i, len - i)) {
        return true;
    }
    /* Digits followed by space, ASCII punct, or non-ASCII UTF-8 with no math operators */
    unsigned char next = (unsigned char)content[i];
    if (is_any_space(content[i]) || content[i] == ',' || content[i] == ';' ||
        content[i] == ')' || content[i] == '.' || content[i] == '!' ||
        content[i] == '?' || content[i] == ':' || next >= 0x80u) {
        for (size_t k = i; k < len; k++) {
            char c = content[k];
            if (c == '+' || c == '-' || c == '*' || c == '/' || c == '=' ||
                c == '^' || c == '_' || c == '\\' || c == '<' || c == '>') {
                return false;
            }
        }
        return true;
    }
    return false;
}

static bool find_single_dollar_end(const char *s, size_t len, size_t content_start, size_t *out_content_end) {
    if (content_start >= len || is_any_space(s[content_start])) return false;

    size_t i = content_start;
    while (i < len) {
        if (s[i] == '\n' || s[i] == '\r') {
            /* Single-$ inline math must not span across line breaks */
            return false;
        }
        if (s[i] == '`') {
            /* Single-$ inline math must not cross inline-code backticks */
            return false;
        }
        if (s[i] == '$') {
            size_t bs = count_backslashes_before(s, i);
            if (bs % 2 != 0) {
                i++;
                continue;
            }
            size_t cnt = 0;
            while (i + cnt < len && s[i + cnt] == '$') cnt++;
            if (cnt != 1) {
                /* Embedded $$ breaks single-dollar inline math */
                return false;
            }
            bool prev_space = (i == content_start) || is_any_space(s[i - 1]);
            bool next_digit = (i + 1 < len) && isdigit((unsigned char)s[i + 1]);
            if (prev_space || next_digit) {
                /* Another opener / currency in between; cannot cross unescaped $ */
                return false;
            }
            size_t inner_len = i - content_start;
            if (inner_len == 0) return false;
            if (span_looks_like_currency(s + content_start, inner_len)) return false;
            *out_content_end = i;
            return true;
        }
        i++;
    }
    return false;
}

static bool pick_sentinels(const char *text, size_t len, char *out_open, char *out_close) {
    static const char kCandidates[] = { '\x02', '\x03', '\x04', '\x05', '\x06', '\x1D', '\x1E', '\x1F' };
    char open = 0, close = 0;
    for (size_t i = 0; i < sizeof(kCandidates); i++) {
        if (memchr(text, (unsigned char)kCandidates[i], len) == NULL) {
            if (!open) {
                open = kCandidates[i];
            } else {
                close = kCandidates[i];
                break;
            }
        }
    }
    if (!open || !close) return false;
    *out_open = open;
    *out_close = close;
    return true;
}

static bool emit_escaped_json_object(air_strbuf_t *sb, const char *s, size_t start, size_t end) {
    for (size_t i = start; i < end; i++) {
        if (s[i] == '$') {
            if (!air_strbuf_append(sb, "\\$", 2)) return false;
        } else if (s[i] == '\\' && i + 1 < end && (s[i + 1] == '(' || s[i + 1] == '[')) {
            if (!air_strbuf_append(sb, "\\\\", 2)) return false;
        } else {
            if (!air_strbuf_append_char(sb, s[i])) return false;
        }
    }
    return true;
}

/*
 * Context-aware scanner & preprocessor.
 * If out_buf != NULL and out_tbl != NULL, builds preprocessed Markdown + extracted math table.
 * Always sets *out_has_math if at least one valid math span was found.
 */
static bool air_scan_and_preprocess_math(const char *text,
                                         size_t len,
                                         air_strbuf_t *out_buf,
                                         air_math_table_t *out_tbl,
                                         bool *out_has_math) {
    if (out_has_math) *out_has_math = false;
    bool build = (out_buf != NULL && out_tbl != NULL);

    if (build) {
        if (!pick_sentinels(text, len, &out_tbl->sentinel_open, &out_tbl->sentinel_close)) {
            build = false;
        } else if (!air_strbuf_reserve(out_buf, len + 32) || !air_strbuf_append(out_buf, "", 0)) {
            return false;
        }
    }

    bool in_fence = false;
    char fence_char = 0;
    size_t fence_len = 0;
    bool at_block_start = true;
    size_t i = 0;

    while (i < len) {
        size_t le = line_end_offset(text, len, i);
        size_t line_len = le - i;
        bool has_nl = (le < len && text[le] == '\n');

        if (in_fence) {
            if (is_fence_line_close(text + i, line_len, fence_char, fence_len)) {
                in_fence = false;
                at_block_start = false;
            }
            if (build) {
                if (!air_strbuf_append(out_buf, text + i, line_len + (has_nl ? 1 : 0))) return false;
            }
            i = le + (has_nl ? 1 : 0);
            continue;
        }

        if (is_blank_line(text, i, le)) {
            at_block_start = true;
            if (build) {
                if (!air_strbuf_append(out_buf, text + i, line_len + (has_nl ? 1 : 0))) return false;
            }
            i = le + (has_nl ? 1 : 0);
            continue;
        }

        char fc = 0;
        size_t flen = 0;
        if (is_fence_line_start(text + i, line_len, &fc, &flen)) {
            in_fence = true;
            fence_char = fc;
            fence_len = flen;
            at_block_start = false;
            if (build) {
                if (!air_strbuf_append(out_buf, text + i, line_len + (has_nl ? 1 : 0))) return false;
            }
            i = le + (has_nl ? 1 : 0);
            continue;
        }

        if (at_block_start) {
            size_t indent = 0;
            size_t k = i;
            while (k < le && (text[k] == ' ' || text[k] == '\t')) {
                indent += (text[k] == '\t') ? 4 : 1;
                k++;
            }
            if (indent >= 4) {
                if (build) {
                    if (!air_strbuf_append(out_buf, text + i, line_len + (has_nl ? 1 : 0))) return false;
                }
                i = le + (has_nl ? 1 : 0);
                continue;
            }
        }
        at_block_start = false;

        /* Inline scan across the current line (math may cross soft line breaks) */
        while (i < le) {
            char ch = text[i];

            if (ch == '`') {
                size_t ticks = 0;
                while (i + ticks < len && text[i + ticks] == '`') ticks++;
                size_t after = 0;
                if (find_inline_code_end(text, len, i, ticks, &after)) {
                    if (build && !air_strbuf_append(out_buf, text + i, after - i)) return false;
                    i = after;
                    if (i > le) break;
                    continue;
                }
                if (build && !air_strbuf_append(out_buf, text + i, ticks)) return false;
                i += ticks;
                continue;
            }

            if (ch == '{') {
                size_t json_end = 0;
                if (json_try_span_object(text, len, i, &json_end)) {
                    if (build && !emit_escaped_json_object(out_buf, text, i, json_end)) return false;
                    i = json_end;
                    if (i > le) break;
                    continue;
                }
            }

            if (ch == '\\' && i + 1 < len) {
                char next = text[i + 1];
                if (next == '\\' || next == '$') {
                    if (build && !air_strbuf_append(out_buf, text + i, 2)) return false;
                    i += 2;
                    continue;
                }
                if (next == '(' || next == '[') {
                    bool is_display = (next == '[');
                    char close_ch = is_display ? ']' : ')';
                    size_t content_end = 0;
                    if (find_paren_or_bracket_math_end(text, len, i + 2, close_ch, &content_end) &&
                        has_non_space(text + i + 2, content_end - (i + 2))) {
                        if (out_has_math) *out_has_math = true;
                        if (build) {
                            size_t idx = 0;
                            if (!air_math_table_push(out_tbl, text + i + 2, content_end - (i + 2), is_display, &idx)) {
                                return false;
                            }
                            char marker[48];
                            int mlen = snprintf(marker, sizeof(marker), "%c%c%zu%c",
                                                out_tbl->sentinel_open,
                                                is_display ? 'D' : 'M',
                                                idx,
                                                out_tbl->sentinel_close);
                            if (mlen <= 0 || !air_strbuf_append(out_buf, marker, (size_t)mlen)) return false;
                        }
                        i = content_end + 2;
                        if (i > le) break;
                        continue;
                    }
                    /* Unclosed \( or \[ -> escape backslash for md4c so literal \( or \[ is preserved */
                    if (build && !air_strbuf_append(out_buf, is_display ? "\\\\[" : "\\\\(", 3)) return false;
                    i += 2;
                    continue;
                }
            }

            if (ch == '$') {
                size_t cnt = 0;
                while (i + cnt < len && text[i + cnt] == '$') cnt++;
                if (cnt >= 3) {
                    if (build && !air_strbuf_append(out_buf, text + i, cnt)) return false;
                    i += cnt;
                    continue;
                }
                if (cnt == 2) {
                    size_t content_end = 0;
                    if (find_double_dollar_end(text, len, i + 2, &content_end) &&
                        has_non_space(text + i + 2, content_end - (i + 2))) {
                        if (out_has_math) *out_has_math = true;
                        if (build) {
                            size_t idx = 0;
                            if (!air_math_table_push(out_tbl, text + i + 2, content_end - (i + 2), true, &idx)) {
                                return false;
                            }
                            char marker[48];
                            int mlen = snprintf(marker, sizeof(marker), "%cD%zu%c",
                                                out_tbl->sentinel_open, idx, out_tbl->sentinel_close);
                            if (mlen <= 0 || !air_strbuf_append(out_buf, marker, (size_t)mlen)) return false;
                        }
                        i = content_end + 2;
                        if (i > le) break;
                        continue;
                    }
                    if (build && !air_strbuf_append(out_buf, "$$", 2)) return false;
                    i += 2;
                    continue;
                }
                /* Single $ */
                size_t content_end = 0;
                if (find_single_dollar_end(text, len, i + 1, &content_end) &&
                    has_non_space(text + i + 1, content_end - (i + 1))) {
                    if (out_has_math) *out_has_math = true;
                    if (build) {
                        size_t idx = 0;
                        if (!air_math_table_push(out_tbl, text + i + 1, content_end - (i + 1), false, &idx)) {
                            return false;
                        }
                        char marker[48];
                        int mlen = snprintf(marker, sizeof(marker), "%cM%zu%c",
                                            out_tbl->sentinel_open, idx, out_tbl->sentinel_close);
                        if (mlen <= 0 || !air_strbuf_append(out_buf, marker, (size_t)mlen)) return false;
                    }
                    i = content_end + 1;
                    if (i > le) break;
                    continue;
                }
                /* Currency / unclosed / invalid $: escape so md4c emits literal $ */
                if (build && !air_strbuf_append(out_buf, "\\$", 2)) return false;
                i += 1;
                continue;
            }

            if (build && !air_strbuf_append_char(out_buf, ch)) return false;
            i++;
        }

        if (i == le && has_nl) {
            if (build && !air_strbuf_append_char(out_buf, '\n')) return false;
            i++;
        }
    }

    return true;
}

/* ==================== Content Kind Detection ==================== */

static bool contains_html_tag(const char *text) {
    if (!text) return false;
    for (const char *p = text; *p; p++) {
        if (*p != '<') continue;
        const char *q = p + 1;
        if (*q == '/') q++;
        if (!isalpha((unsigned char)*q)) continue;
        const char *name_start = q;
        while (*q && isalnum((unsigned char)*q)) q++;
        size_t name_len = (size_t)(q - name_start);
        if (name_len == 0) continue;
        if (*q != '>' && *q != '/' && !isspace((unsigned char)*q)) continue;
        const char *close = strchr(q, '>');
        if (!close) continue;
        if (is_safe_html_tag_name(name_start, name_len) ||
            is_dangerous_strip_block_tag(name_start, name_len) ||
            is_void_media_tag(name_start, name_len)) {
            return true;
        }
    }
    return false;
}

static bool is_table_delimiter_row(const char *line, size_t len) {
    if (!line || len < 3) return false;
    bool has_dash = false;
    bool has_pipe = false;
    size_t i = 0;
    while (i < len && is_horiz_space(line[i])) i++;
    if (i < len && line[i] == '|') {
        has_pipe = true;
        i++;
    }
    size_t cols = 0;
    while (i < len) {
        while (i < len && is_horiz_space(line[i])) i++;
        if (i >= len) break;
        if (line[i] == ':') i++;
        size_t dashes = 0;
        while (i < len && line[i] == '-') {
            dashes++;
            i++;
        }
        if (dashes == 0) return false;
        has_dash = true;
        if (i < len && line[i] == ':') i++;
        while (i < len && is_horiz_space(line[i])) i++;
        cols++;
        if (i < len) {
            if (line[i] == '|') {
                has_pipe = true;
                i++;
            } else {
                return false;
            }
        }
    }
    return has_dash && (has_pipe || cols >= 1) && (has_pipe);
}

static bool line_starts_with_md_block(const char *line, size_t len, const char *next_line, size_t next_len) {
    if (!line || len == 0) return false;
    size_t indent = 0;
    while (indent < len && indent < 3 && line[indent] == ' ') indent++;
    const char *p = line + indent;
    size_t rem = len - indent;
    if (rem == 0) return false;

    /* Fenced code ``` or ~~~ */
    if (rem >= 3 && ((p[0] == '`' && p[1] == '`' && p[2] == '`') ||
                     (p[0] == '~' && p[1] == '~' && p[2] == '~'))) {
        return true;
    }
    /* ATX Heading # .. ###### */
    if (p[0] == '#') {
        size_t hashes = 0;
        while (hashes < rem && hashes < 7 && p[hashes] == '#') hashes++;
        if (hashes >= 1 && hashes <= 6 && (hashes == rem || p[hashes] == ' ' || p[hashes] == '\t')) {
            return true;
        }
    }
    /* Blockquote > */
    if (p[0] == '>' && (rem == 1 || p[1] == ' ' || p[1] == '\t' || p[1] == '>')) {
        return true;
    }
    /* Unordered list - / * / + */
    if (rem >= 2 && (p[0] == '-' || p[0] == '*' || p[0] == '+') && (p[1] == ' ' || p[1] == '\t')) {
        return true;
    }
    /* Ordered list 1. / 1) */
    if (isdigit((unsigned char)p[0])) {
        size_t d = 0;
        while (d < rem && d < 9 && isdigit((unsigned char)p[d])) d++;
        if (d > 0 && d + 1 < rem && (p[d] == '.' || p[d] == ')') && (p[d + 1] == ' ' || p[d + 1] == '\t')) {
            return true;
        }
    }
    /* Horizontal rule --- / *** / ___ */
    if (rem >= 3 && (p[0] == '-' || p[0] == '*' || p[0] == '_')) {
        char mark = p[0];
        size_t cnt = 0;
        bool valid_hr = true;
        for (size_t k = 0; k < rem; k++) {
            if (p[k] == mark) cnt++;
            else if (p[k] != ' ' && p[k] != '\t') {
                valid_hr = false;
                break;
            }
        }
        if (valid_hr && cnt >= 3) return true;
    }
    /* GFM Table header + delimiter row */
    if (next_line && next_len >= 3 && memchr(p, '|', rem) != NULL &&
        is_table_delimiter_row(next_line, next_len)) {
        return true;
    }
    return false;
}

static bool is_ascii_alnum_byte(unsigned char c) {
    return isalnum(c) != 0;
}

static bool has_paired_inline_md(const char *text, size_t len) {
    if (!text || len < 2) return false;
    for (size_t i = 0; i < len; i++) {
        char ch = text[i];
        if (ch == '\\' && i + 1 < len) {
            i++;
            continue;
        }
        if (ch == '`') {
            size_t ticks = 0;
            while (i + ticks < len && text[i + ticks] == '`') ticks++;
            size_t after = 0;
            if (find_inline_code_end(text, len, i, ticks, &after)) {
                return true;
            }
            i += ticks - 1;
            continue;
        }
        if ((ch == '*' || ch == '_') && i + 3 < len && text[i + 1] == ch) {
            if (ch == '_' && i > 0 && is_ascii_alnum_byte((unsigned char)text[i - 1])) continue;
            if (!is_any_space(text[i + 2])) {
                for (size_t j = i + 2; j + 1 < len; j++) {
                    if (text[j] == '\n' && j + 1 < len && text[j + 1] == '\n') break;
                    if (text[j] == ch && text[j + 1] == ch && !is_any_space(text[j - 1])) {
                        if (ch == '_' && j + 2 < len && is_ascii_alnum_byte((unsigned char)text[j + 2])) continue;
                        return true;
                    }
                }
            }
        } else if ((ch == '*' || ch == '_') && i + 2 < len && text[i + 1] != ch) {
            if (ch == '_' && i > 0 && is_ascii_alnum_byte((unsigned char)text[i - 1])) continue;
            if (!is_any_space(text[i + 1])) {
                for (size_t j = i + 1; j < len; j++) {
                    if (text[j] == '\n' && j + 1 < len && text[j + 1] == '\n') break;
                    if (text[j] == ch && (j + 1 >= len || text[j + 1] != ch) && !is_any_space(text[j - 1])) {
                        if (ch == '_' && j + 1 < len && is_ascii_alnum_byte((unsigned char)text[j + 1])) continue;
                        return true;
                    }
                }
            }
        } else if (ch == '~' && i + 4 < len && text[i + 1] == '~' && !is_any_space(text[i + 2])) {
            for (size_t j = i + 2; j + 1 < len; j++) {
                if (text[j] == '\n' && j + 1 < len && text[j + 1] == '\n') break;
                if (text[j] == '~' && text[j + 1] == '~' && !is_any_space(text[j - 1])) {
                    return true;
                }
            }
        } else if (ch == '[') {
            for (size_t j = i + 1; j < len; j++) {
                if (text[j] == '\n' && j + 1 < len && text[j + 1] == '\n') break;
                if (text[j] == ']') {
                    if (j > i + 1 && j + 2 < len && text[j + 1] == '(') {
                        for (size_t k = j + 2; k < len; k++) {
                            if (text[k] == '\n') break;
                            if (text[k] == ')') {
                                if (k > j + 2) return true;
                                break;
                            }
                        }
                    }
                    break;
                }
            }
        }
    }
    return false;
}

AirRichTextContentKind air_richtext_detect_kind(const char *text) {
    if (!text || text[0] == '\0') {
        return AIR_RICHTEXT_KIND_PLAIN;
    }
    size_t len = strlen(text);
    if (air_richtext_is_json_document(text, len)) {
        return AIR_RICHTEXT_KIND_PLAIN;
    }

    bool has_md = false;
    size_t pos = 0;
    while (pos < len) {
        size_t le = line_end_offset(text, len, pos);
        size_t line_len = le - pos;
        if (line_len > 0 && text[pos + line_len - 1] == '\r') line_len--;

        const char *next_line = NULL;
        size_t next_len = 0;
        if (le < len) {
            size_t ns = le + 1;
            size_t ne = line_end_offset(text, len, ns);
            next_line = text + ns;
            next_len = ne - ns;
            if (next_len > 0 && next_line[next_len - 1] == '\r') next_len--;
        }

        if (line_starts_with_md_block(text + pos, line_len, next_line, next_len)) {
            has_md = true;
            break;
        }
        if (le >= len) break;
        pos = le + 1;
    }

    if (!has_md && has_paired_inline_md(text, len)) {
        has_md = true;
    }

    if (has_md) {
        return AIR_RICHTEXT_KIND_MARKDOWN;
    }
    if (contains_html_tag(text)) {
        return AIR_RICHTEXT_KIND_HTML;
    }

    bool has_math = false;
    air_scan_and_preprocess_math(text, len, NULL, NULL, &has_math);
    if (has_math) {
        return AIR_RICHTEXT_KIND_MATH_ONLY;
    }
    return AIR_RICHTEXT_KIND_PLAIN;
}

/* ==================== MD4C AST Builder ==================== */

typedef struct {
    unsigned int style;
    size_t start_offset;
    char *url;
    bool is_math;
    bool is_display_math;
    bool is_img;
} air_active_span_t;

typedef struct {
    bool ordered;
    unsigned int next_index;
} air_list_frame_t;

typedef struct {
    air_md_doc_t *doc;
    const air_math_table_t *math_tbl;
    air_strbuf_t cur_text;
    air_md_span_t *cur_spans;
    size_t cur_span_count;
    size_t cur_span_cap;

    air_md_block_t *active_block;
    air_md_block_t *active_table;
    air_md_table_row_t *active_row;
    air_md_table_cell_t *active_cell;

    int quote_depth;
    int in_code_block;
    int in_html_block;
    int in_thead;
    int in_math_span;
    bool in_math_display;
    air_strbuf_t math_buf;
    air_strbuf_t html_buf;

    air_list_frame_t list_stack[32];
    int list_depth;
    bool li_needs_open;
    bool li_emitted_para;
    bool li_is_task;
    bool li_task_checked;
    unsigned int li_index;
    bool li_ordered;

    air_active_span_t span_stack[64];
    int span_depth;
    bool failed;
} air_parse_ctx_t;

static char *decode_md_attribute(const MD_ATTRIBUTE *attr) {
    if (!attr || !attr->text || attr->size == 0 || !attr->substr_offsets || !attr->substr_types) {
        return NULL;
    }
    air_strbuf_t sb = { NULL, 0, 0 };
    if (!air_strbuf_append(&sb, "", 0)) return NULL;
    for (int i = 0; attr->substr_offsets[i] < attr->size; i++) {
        MD_TEXTTYPE t = attr->substr_types[i];
        MD_OFFSET off = attr->substr_offsets[i];
        MD_SIZE sz = attr->substr_offsets[i + 1] - off;
        const MD_CHAR *txt = attr->text + off;
        if (t == MD_TEXT_NULLCHAR) {
            air_strbuf_append_utf8_cp(&sb, 0xFFFDu);
        } else if (t == MD_TEXT_ENTITY) {
            if (sz >= 4 && txt[0] == '&' && txt[1] == '#') {
                unsigned int cp = 0;
                if (txt[2] == 'x' || txt[2] == 'X') {
                    for (MD_SIZE k = 3; k + 1 < sz; k++) {
                        char c = txt[k];
                        unsigned int v = (c >= '0' && c <= '9') ? (unsigned int)(c - '0')
                                       : (c >= 'a' && c <= 'f') ? (unsigned int)(c - 'a' + 10)
                                       : (unsigned int)(c - 'A' + 10);
                        cp = cp * 16u + v;
                    }
                } else {
                    for (MD_SIZE k = 2; k + 1 < sz; k++) {
                        cp = cp * 10u + (unsigned int)(txt[k] - '0');
                    }
                }
                air_strbuf_append_utf8_cp(&sb, cp);
            } else {
                const ENTITY *ent = entity_lookup(txt, sz);
                if (ent) {
                    air_strbuf_append_utf8_cp(&sb, ent->codepoints[0]);
                    if (ent->codepoints[1]) air_strbuf_append_utf8_cp(&sb, ent->codepoints[1]);
                } else {
                    air_strbuf_append(&sb, txt, sz);
                }
            }
        } else {
            air_strbuf_append(&sb, txt, sz);
        }
    }
    return sb.buf;
}

static air_md_block_t *doc_push_block(air_md_doc_t *doc, air_md_block_type_t type, int level) {
    if (doc->block_count >= doc->block_cap) {
        size_t nc = (doc->block_cap == 0) ? 8 : doc->block_cap * 2;
        air_md_block_t *nb = (air_md_block_t *)realloc(doc->blocks, nc * sizeof(air_md_block_t));
        if (!nb) return NULL;
        doc->blocks = nb;
        doc->block_cap = nc;
    }
    air_md_block_t *blk = &doc->blocks[doc->block_count++];
    memset(blk, 0, sizeof(*blk));
    blk->type = type;
    blk->level = level;
    return blk;
}

static bool append_span_to_list(air_md_span_t **arr,
                                size_t *count,
                                size_t *cap,
                                size_t offset,
                                size_t length,
                                unsigned int style,
                                const char *url,
                                const char *latex) {
    if (length == 0 || style == AIR_MD_STYLE_NONE) return true;
    if (*count >= *cap) {
        size_t nc = (*cap == 0) ? 8 : (*cap) * 2;
        air_md_span_t *ns = (air_md_span_t *)realloc(*arr, nc * sizeof(air_md_span_t));
        if (!ns) return false;
        *arr = ns;
        *cap = nc;
    }
    air_md_span_t *sp = &(*arr)[(*count)++];
    sp->offset = offset;
    sp->length = length;
    sp->style = style;
    sp->url = url ? air_strdup_range(url, strlen(url)) : NULL;
    sp->latex = latex ? air_strdup_range(latex, strlen(latex)) : NULL;
    return true;
}

static void reset_cur_target(air_parse_ctx_t *p) {
    p->cur_text.len = 0;
    if (p->cur_text.buf) p->cur_text.buf[0] = '\0';
    for (size_t i = 0; i < p->cur_span_count; i++) {
        free(p->cur_spans[i].url);
        free(p->cur_spans[i].latex);
    }
    free(p->cur_spans);
    p->cur_spans = NULL;
    p->cur_span_count = 0;
    p->cur_span_cap = 0;
}

static bool flush_cur_target(air_parse_ctx_t *p) {
    if (p->active_cell) {
        p->active_cell->text = air_strdup_range(p->cur_text.buf ? p->cur_text.buf : "", p->cur_text.len);
        if (!p->active_cell->text) return false;
        p->active_cell->text_len = p->cur_text.len;
        p->active_cell->spans = p->cur_spans;
        p->active_cell->span_count = p->cur_span_count;
        p->active_cell->span_cap = p->cur_span_cap;
        p->cur_spans = NULL;
        p->cur_span_count = 0;
        p->cur_span_cap = 0;
        p->cur_text.len = 0;
        if (p->cur_text.buf) p->cur_text.buf[0] = '\0';
        p->active_cell = NULL;
        return true;
    }
    if (p->active_block) {
        if (p->active_block->type == AIR_MD_BLOCK_CODE && p->cur_text.len > 0 &&
            p->cur_text.buf[p->cur_text.len - 1] == '\n') {
            p->cur_text.len--;
            p->cur_text.buf[p->cur_text.len] = '\0';
        }
        p->active_block->text = air_strdup_range(p->cur_text.buf ? p->cur_text.buf : "", p->cur_text.len);
        if (!p->active_block->text) return false;
        p->active_block->text_len = p->cur_text.len;
        p->active_block->spans = p->cur_spans;
        p->active_block->span_count = p->cur_span_count;
        p->active_block->span_cap = p->cur_span_cap;
        p->cur_spans = NULL;
        p->cur_span_count = 0;
        p->cur_span_cap = 0;
        p->cur_text.len = 0;
        if (p->cur_text.buf) p->cur_text.buf[0] = '\0';
        p->active_block = NULL;
        return true;
    }
    reset_cur_target(p);
    return true;
}

static bool ensure_open_block_for_inline(air_parse_ctx_t *p) {
    if (p->active_cell || p->active_block) return true;
    if (p->list_depth > 0 && p->li_needs_open) {
        air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_LIST_ITEM, 0);
        if (!blk) return false;
        blk->quote_depth = p->quote_depth;
        blk->list_depth = p->list_depth;
        blk->list_ordered = p->li_ordered;
        blk->list_index = p->li_index;
        blk->list_continuation = p->li_emitted_para;
        blk->is_task = p->li_is_task;
        blk->task_checked = p->li_task_checked;
        p->li_emitted_para = true;
        p->li_needs_open = false;
        p->active_block = blk;
        reset_cur_target(p);
        return true;
    }
    return false;
}

static bool emit_math_span_value(air_parse_ctx_t *p, const char *latex, size_t len, bool is_display) {
    if (!ensure_open_block_for_inline(p)) return false;
    size_t off = p->cur_text.len;
    if (!air_strbuf_append(&p->cur_text, latex, len)) return false;
    unsigned int style = is_display ? AIR_MD_STYLE_MATH_DISPLAY : AIR_MD_STYLE_MATH_INLINE;
    char *copy = air_strdup_range(latex, len);
    if (!copy) return false;
    bool ok = append_span_to_list(&p->cur_spans, &p->cur_span_count, &p->cur_span_cap,
                                  off, len, style, NULL, copy);
    free(copy);
    if (!ok) return false;
    if (is_display) p->doc->display_math_count++;
    else p->doc->inline_math_count++;
    return true;
}

static bool emit_plain_with_sentinels(air_parse_ctx_t *p, const char *s, size_t len) {
    if (!ensure_open_block_for_inline(p)) return true;
    if (!p->math_tbl || p->math_tbl->count == 0) {
        return air_strbuf_append(&p->cur_text, s, len);
    }
    char open = p->math_tbl->sentinel_open;
    char close = p->math_tbl->sentinel_close;
    size_t i = 0;
    while (i < len) {
        if (s[i] == open && i + 3 < len && (s[i + 1] == 'M' || s[i + 1] == 'D')) {
            size_t j = i + 2;
            size_t idx = 0;
            bool has_digits = false;
            while (j < len && isdigit((unsigned char)s[j])) {
                has_digits = true;
                idx = idx * 10 + (size_t)(s[j] - '0');
                j++;
            }
            if (has_digits && j < len && s[j] == close && idx < p->math_tbl->count) {
                const air_math_token_t *tok = &p->math_tbl->items[idx];
                if (!emit_math_span_value(p, tok->latex, tok->len, tok->is_display)) return false;
                i = j + 1;
                continue;
            }
        }
        size_t start = i;
        while (i < len && s[i] != open) i++;
        if (i == start) i++;
        if (!air_strbuf_append(&p->cur_text, s + start, i - start)) return false;
    }
    return true;
}

static bool strip_html_block_to_plain_text(const char *raw, size_t len, air_strbuf_t *out) {
    if (!out) return false;
    if (!air_strbuf_append(out, "", 0)) return false;
    if (!raw || len == 0) return true;

    size_t i = 0;
    while (i < len) {
        if (raw[i] != '<') {
            if (!air_strbuf_append_char(out, raw[i])) return false;
            i++;
            continue;
        }
        /* HTML comment <!-- ... --> */
        if (i + 4 <= len && memcmp(raw + i, "<!--", 4) == 0) {
            size_t end_c = i + 4;
            bool closed = false;
            while (end_c + 3 <= len) {
                if (memcmp(raw + end_c, "-->", 3) == 0) {
                    i = end_c + 3;
                    closed = true;
                    break;
                }
                end_c++;
            }
            if (closed) continue;
        }
        size_t q = i + 1;
        bool is_close = false;
        if (q < len && raw[q] == '/') {
            is_close = true;
            q++;
        }
        if (q >= len || !isalpha((unsigned char)raw[q])) {
            if (!air_strbuf_append_char(out, '<')) return false;
            i++;
            continue;
        }
        size_t name_s = q;
        while (q < len && (isalnum((unsigned char)raw[q]) || raw[q] == '-' || raw[q] == ':')) q++;
        size_t name_l = q - name_s;
        if (q < len && raw[q] != '>' && raw[q] != '/' && !isspace((unsigned char)raw[q])) {
            if (!air_strbuf_append_char(out, '<')) return false;
            i++;
            continue;
        }
        const char *gt = (const char *)memchr(raw + q, '>', len - q);
        if (!gt) {
            if (!air_strbuf_append_char(out, '<')) return false;
            i++;
            continue;
        }
        size_t close_gt = (size_t)(gt - raw);

        if (!is_close && is_dangerous_strip_block_tag(raw + name_s, name_l)) {
            bool self_closed = (close_gt > q && raw[close_gt - 1] == '/');
            i = close_gt + 1;
            if (!self_closed) {
                while (i + 2 + name_l < len) {
                    if (raw[i] == '<' && raw[i + 1] == '/' &&
                        air_strncasecmp_local(raw + i + 2, raw + name_s, name_l) == 0 &&
                        (raw[i + 2 + name_l] == '>' || isspace((unsigned char)raw[i + 2 + name_l]))) {
                        const char *end_tag = (const char *)memchr(raw + i + 2 + name_l, '>', len - (i + 2 + name_l));
                        if (end_tag) {
                            i = (size_t)(end_tag - raw) + 1;
                            break;
                        }
                    }
                    i++;
                }
            }
            continue;
        }

        bool emit_nl = false;
        if ((name_l == 2 && air_strncasecmp_local(raw + name_s, "br", 2) == 0) ||
            (is_close && ((name_l == 1 && air_strncasecmp_local(raw + name_s, "p", 1) == 0) ||
                          (name_l == 3 && air_strncasecmp_local(raw + name_s, "div", 3) == 0) ||
                          (name_l == 2 && (air_strncasecmp_local(raw + name_s, "li", 2) == 0 ||
                                           air_strncasecmp_local(raw + name_s, "tr", 2) == 0 ||
                                           (tolower((unsigned char)raw[name_s]) == 'h' &&
                                            raw[name_s + 1] >= '1' && raw[name_s + 1] <= '6'))) ||
                          (name_l == 10 && air_strncasecmp_local(raw + name_s, "blockquote", 10) == 0)))) {
            emit_nl = true;
        }
        if (emit_nl && out->len > 0 && out->buf[out->len - 1] != '\n') {
            if (!air_strbuf_append_char(out, '\n')) return false;
        }
        i = close_gt + 1;
    }
    return true;
}

static bool flush_html_block(air_parse_ctx_t *p) {
    if (!p || p->html_buf.len == 0) return true;

    air_strbuf_t plain = { NULL, 0, 0 };
    if (!strip_html_block_to_plain_text(p->html_buf.buf, p->html_buf.len, &plain)) {
        free(plain.buf);
        return false;
    }

    size_t start = 0;
    size_t end = plain.len;
    while (start < end && is_any_space(plain.buf[start])) start++;
    while (end > start && is_any_space(plain.buf[end - 1])) end--;

    bool ok = true;
    if (end > start) {
        if (p->list_depth > 0) {
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_LIST_ITEM, 0);
            if (!blk) {
                ok = false;
            } else {
                blk->quote_depth = p->quote_depth;
                blk->list_depth = p->list_depth;
                blk->list_ordered = p->li_ordered;
                blk->list_index = p->li_index;
                blk->list_continuation = p->li_emitted_para;
                blk->is_task = p->li_is_task;
                blk->task_checked = p->li_task_checked;
                p->li_emitted_para = true;
                p->li_needs_open = false;
                p->active_block = blk;
            }
        } else if (p->quote_depth > 0) {
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_QUOTE, p->quote_depth);
            if (!blk) ok = false;
            else {
                blk->quote_depth = p->quote_depth;
                p->active_block = blk;
            }
        } else {
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_PARAGRAPH, 0);
            if (!blk) ok = false;
            else p->active_block = blk;
        }

        if (ok) {
            reset_cur_target(p);
            if (!emit_plain_with_sentinels(p, plain.buf + start, end - start) ||
                !flush_cur_target(p)) {
                ok = false;
            }
        }
    }

    free(plain.buf);
    p->html_buf.len = 0;
    if (p->html_buf.buf) p->html_buf.buf[0] = '\0';
    return ok;
}

static int md_cb_enter_block(MD_BLOCKTYPE type, void *detail, void *userdata) {
    air_parse_ctx_t *p = (air_parse_ctx_t *)userdata;
    switch (type) {
        case MD_BLOCK_DOC:
            break;
        case MD_BLOCK_QUOTE:
            if (p->active_block && !flush_cur_target(p)) return -1;
            p->quote_depth++;
            break;
        case MD_BLOCK_UL: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            if (p->list_depth < 32) {
                p->list_stack[p->list_depth].ordered = false;
                p->list_stack[p->list_depth].next_index = 1;
                p->list_depth++;
            }
            break;
        }
        case MD_BLOCK_OL: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            const MD_BLOCK_OL_DETAIL *det = (const MD_BLOCK_OL_DETAIL *)detail;
            if (p->list_depth < 32) {
                p->list_stack[p->list_depth].ordered = true;
                p->list_stack[p->list_depth].next_index = det ? det->start : 1;
                p->list_depth++;
            }
            break;
        }
        case MD_BLOCK_LI: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            const MD_BLOCK_LI_DETAIL *det = (const MD_BLOCK_LI_DETAIL *)detail;
            bool ordered = false;
            unsigned int idx = 1;
            if (p->list_depth > 0) {
                air_list_frame_t *frm = &p->list_stack[p->list_depth - 1];
                ordered = frm->ordered;
                idx = frm->next_index;
                if (ordered) frm->next_index++;
            }
            p->li_ordered = ordered;
            p->li_index = idx;
            p->li_is_task = (det && det->is_task != 0);
            p->li_task_checked = (det && det->is_task && (det->task_mark == 'x' || det->task_mark == 'X'));
            p->li_emitted_para = false;
            p->li_needs_open = true;
            break;
        }
        case MD_BLOCK_P: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            if (p->list_depth > 0) {
                air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_LIST_ITEM, 0);
                if (!blk) return -1;
                blk->quote_depth = p->quote_depth;
                blk->list_depth = p->list_depth;
                blk->list_ordered = p->li_ordered;
                blk->list_index = p->li_index;
                blk->list_continuation = p->li_emitted_para;
                blk->is_task = p->li_is_task;
                blk->task_checked = p->li_task_checked;
                p->li_emitted_para = true;
                p->li_needs_open = false;
                p->active_block = blk;
            } else if (p->quote_depth > 0) {
                air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_QUOTE, p->quote_depth);
                if (!blk) return -1;
                blk->quote_depth = p->quote_depth;
                p->active_block = blk;
            } else {
                air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_PARAGRAPH, 0);
                if (!blk) return -1;
                p->active_block = blk;
            }
            reset_cur_target(p);
            break;
        }
        case MD_BLOCK_H: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            const MD_BLOCK_H_DETAIL *det = (const MD_BLOCK_H_DETAIL *)detail;
            int lvl = det ? (int)det->level : 1;
            if (lvl < 1) lvl = 1;
            if (lvl > 6) lvl = 6;
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_HEADING, lvl);
            if (!blk) return -1;
            blk->quote_depth = p->quote_depth;
            p->active_block = blk;
            p->doc->heading_count++;
            reset_cur_target(p);
            break;
        }
        case MD_BLOCK_CODE: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            const MD_BLOCK_CODE_DETAIL *det = (const MD_BLOCK_CODE_DETAIL *)detail;
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_CODE, 0);
            if (!blk) return -1;
            blk->quote_depth = p->quote_depth;
            blk->list_depth = p->list_depth;
            if (det) blk->code_lang = decode_md_attribute(&det->lang);
            p->active_block = blk;
            p->in_code_block++;
            p->doc->code_block_count++;
            reset_cur_target(p);
            break;
        }
        case MD_BLOCK_HR: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_HR, 0);
            if (!blk) return -1;
            blk->text = air_strdup_range("", 0);
            if (!blk->text) return -1;
            break;
        }
        case MD_BLOCK_HTML:
            if (p->active_block && !flush_cur_target(p)) return -1;
            p->in_html_block++;
            p->html_buf.len = 0;
            if (p->html_buf.buf) p->html_buf.buf[0] = '\0';
            break;
        case MD_BLOCK_TABLE: {
            if (p->active_block && !flush_cur_target(p)) return -1;
            const MD_BLOCK_TABLE_DETAIL *det = (const MD_BLOCK_TABLE_DETAIL *)detail;
            air_md_block_t *blk = doc_push_block(p->doc, AIR_MD_BLOCK_TABLE, 0);
            if (!blk) return -1;
            blk->table_col_count = det ? det->col_count : 0;
            blk->text = air_strdup_range("", 0);
            if (!blk->text) return -1;
            p->active_table = blk;
            p->doc->table_count++;
            break;
        }
        case MD_BLOCK_THEAD:
            p->in_thead++;
            break;
        case MD_BLOCK_TBODY:
            break;
        case MD_BLOCK_TR: {
            if (!p->active_table) break;
            air_md_block_t *tbl = p->active_table;
            if (tbl->table_row_count >= tbl->table_row_cap) {
                size_t nc = (tbl->table_row_cap == 0) ? 4 : tbl->table_row_cap * 2;
                air_md_table_row_t *nr = (air_md_table_row_t *)realloc(tbl->table_rows, nc * sizeof(air_md_table_row_t));
                if (!nr) return -1;
                tbl->table_rows = nr;
                tbl->table_row_cap = nc;
            }
            air_md_table_row_t *row = &tbl->table_rows[tbl->table_row_count++];
            memset(row, 0, sizeof(*row));
            row->is_header = (p->in_thead > 0);
            p->active_row = row;
            break;
        }
        case MD_BLOCK_TH:
        case MD_BLOCK_TD: {
            if (!p->active_row) break;
            const MD_BLOCK_TD_DETAIL *det = (const MD_BLOCK_TD_DETAIL *)detail;
            air_md_table_row_t *row = p->active_row;
            if (row->cell_count >= row->cell_cap) {
                size_t nc = (row->cell_cap == 0) ? 4 : row->cell_cap * 2;
                air_md_table_cell_t *ncl = (air_md_table_cell_t *)realloc(row->cells, nc * sizeof(air_md_table_cell_t));
                if (!ncl) return -1;
                row->cells = ncl;
                row->cell_cap = nc;
            }
            air_md_table_cell_t *cell = &row->cells[row->cell_count++];
            memset(cell, 0, sizeof(*cell));
            if (det) {
                switch (det->align) {
                    case MD_ALIGN_LEFT:   cell->align = AIR_MD_ALIGN_LEFT; break;
                    case MD_ALIGN_CENTER: cell->align = AIR_MD_ALIGN_CENTER; break;
                    case MD_ALIGN_RIGHT:  cell->align = AIR_MD_ALIGN_RIGHT; break;
                    default:              cell->align = AIR_MD_ALIGN_DEFAULT; break;
                }
            }
            p->active_cell = cell;
            reset_cur_target(p);
            break;
        }
        case MD_BLOCK_ADMONITION:
            if (p->active_block && !flush_cur_target(p)) return -1;
            p->quote_depth++;
            break;
        case MD_BLOCK_FOOTNOTE_DEF_SECTION:
        case MD_BLOCK_FOOTNOTE_DEF:
        case MD_BLOCK_BLANK:
        default:
            break;
    }
    return 0;
}

static int md_cb_leave_block(MD_BLOCKTYPE type, void *detail, void *userdata) {
    (void)detail;
    air_parse_ctx_t *p = (air_parse_ctx_t *)userdata;
    switch (type) {
        case MD_BLOCK_QUOTE:
        case MD_BLOCK_ADMONITION:
            if (p->active_block && !flush_cur_target(p)) return -1;
            if (p->quote_depth > 0) p->quote_depth--;
            break;
        case MD_BLOCK_UL:
        case MD_BLOCK_OL:
            if (p->active_block && !flush_cur_target(p)) return -1;
            if (p->list_depth > 0) p->list_depth--;
            break;
        case MD_BLOCK_LI:
            if (p->active_block && !flush_cur_target(p)) return -1;
            p->li_needs_open = false;
            p->li_is_task = false;
            p->li_task_checked = false;
            break;
        case MD_BLOCK_CODE:
            if (p->active_block) {
                size_t len = p->cur_text.len;
                if (len > 0 && p->cur_text.buf[len - 1] == '\n') len--;
                if (!append_span_to_list(&p->cur_spans, &p->cur_span_count, &p->cur_span_cap,
                                         0, len, AIR_MD_STYLE_CODE, NULL, NULL)) {
                    return -1;
                }
                if (!flush_cur_target(p)) return -1;
            }
            if (p->in_code_block > 0) p->in_code_block--;
            break;
        case MD_BLOCK_P:
        case MD_BLOCK_H:
            if (!flush_cur_target(p)) return -1;
            break;
        case MD_BLOCK_HTML:
            if (p->in_html_block > 0) p->in_html_block--;
            if (p->in_html_block == 0 && !flush_html_block(p)) return -1;
            break;
        case MD_BLOCK_TH:
        case MD_BLOCK_TD:
            if (!flush_cur_target(p)) return -1;
            break;
        case MD_BLOCK_TR:
            p->active_row = NULL;
            break;
        case MD_BLOCK_THEAD:
            if (p->in_thead > 0) p->in_thead--;
            break;
        case MD_BLOCK_TABLE:
            p->active_table = NULL;
            break;
        default:
            break;
    }
    return 0;
}

static int md_cb_enter_span(MD_SPANTYPE type, void *detail, void *userdata) {
    air_parse_ctx_t *p = (air_parse_ctx_t *)userdata;
    if (!ensure_open_block_for_inline(p)) return -1;
    if (p->span_depth >= 64) return 0;

    air_active_span_t *sp = &p->span_stack[p->span_depth++];
    memset(sp, 0, sizeof(*sp));
    sp->start_offset = p->cur_text.len;

    switch (type) {
        case MD_SPAN_STRONG:
            sp->style = AIR_MD_STYLE_BOLD;
            break;
        case MD_SPAN_EM:
            sp->style = AIR_MD_STYLE_ITALIC;
            break;
        case MD_SPAN_CODE:
            sp->style = AIR_MD_STYLE_CODE;
            break;
        case MD_SPAN_DEL:
            sp->style = AIR_MD_STYLE_STRIKETHROUGH;
            break;
        case MD_SPAN_A: {
            const MD_SPAN_A_DETAIL *det = (const MD_SPAN_A_DETAIL *)detail;
            char *href = det ? decode_md_attribute(&det->href) : NULL;
            if (href && is_safe_href_value(href, strlen(href))) {
                sp->style = AIR_MD_STYLE_LINK;
                sp->url = href;
            } else {
                free(href);
                sp->style = AIR_MD_STYLE_NONE;
            }
            break;
        }
        case MD_SPAN_LATEXMATH:
            sp->is_math = true;
            sp->is_display_math = false;
            sp->style = AIR_MD_STYLE_MATH_INLINE;
            p->in_math_span++;
            p->in_math_display = false;
            p->math_buf.len = 0;
            if (p->math_buf.buf) p->math_buf.buf[0] = '\0';
            break;
        case MD_SPAN_LATEXMATH_DISPLAY:
            sp->is_math = true;
            sp->is_display_math = true;
            sp->style = AIR_MD_STYLE_MATH_DISPLAY;
            p->in_math_span++;
            p->in_math_display = true;
            p->math_buf.len = 0;
            if (p->math_buf.buf) p->math_buf.buf[0] = '\0';
            break;
        case MD_SPAN_IMG:
            sp->is_img = true;
            sp->style = AIR_MD_STYLE_NONE;
            break;
        default:
            sp->style = AIR_MD_STYLE_NONE;
            break;
    }
    return 0;
}

static int md_cb_leave_span(MD_SPANTYPE type, void *detail, void *userdata) {
    (void)type;
    (void)detail;
    air_parse_ctx_t *p = (air_parse_ctx_t *)userdata;
    if (p->span_depth <= 0) return 0;

    air_active_span_t sp = p->span_stack[--p->span_depth];
    if (sp.is_math) {
        if (p->in_math_span > 0) p->in_math_span--;
        if (p->math_buf.len > 0 && has_non_space(p->math_buf.buf, p->math_buf.len)) {
            if (!emit_math_span_value(p, p->math_buf.buf, p->math_buf.len, sp.is_display_math)) {
                free(sp.url);
                return -1;
            }
        }
        p->math_buf.len = 0;
        if (p->math_buf.buf) p->math_buf.buf[0] = '\0';
        free(sp.url);
        return 0;
    }

    if (sp.style != AIR_MD_STYLE_NONE && p->cur_text.len > sp.start_offset) {
        size_t slen = p->cur_text.len - sp.start_offset;
        if (!append_span_to_list(&p->cur_spans, &p->cur_span_count, &p->cur_span_cap,
                                 sp.start_offset, slen, sp.style, sp.url, NULL)) {
            free(sp.url);
            return -1;
        }
        if ((sp.style & AIR_MD_STYLE_LINK) != 0) {
            p->doc->link_count++;
        }
    }
    free(sp.url);
    return 0;
}

static int md_cb_text(MD_TEXTTYPE type, const MD_CHAR *text, MD_SIZE size, void *userdata) {
    air_parse_ctx_t *p = (air_parse_ctx_t *)userdata;
    if (p->in_html_block > 0) {
        if (!air_strbuf_append(&p->html_buf, text, size)) return -1;
        return 0;
    }

    if (p->in_math_span > 0) {
        if (!air_strbuf_append(&p->math_buf, text, size)) return -1;
        return 0;
    }

    if (!ensure_open_block_for_inline(p)) return -1;
    if (!p->active_block && !p->active_cell) return 0;

    switch (type) {
        case MD_TEXT_NORMAL:
            if (!emit_plain_with_sentinels(p, text, size)) return -1;
            break;
        case MD_TEXT_CODE:
            if (!air_strbuf_append(&p->cur_text, text, size)) return -1;
            break;
        case MD_TEXT_NULLCHAR:
            if (!air_strbuf_append_utf8_cp(&p->cur_text, 0xFFFDu)) return -1;
            break;
        case MD_TEXT_BR:
        case MD_TEXT_SOFTBR:
            if (!air_strbuf_append_char(&p->cur_text, '\n')) return -1;
            break;
        case MD_TEXT_ENTITY: {
            if (size >= 4 && text[0] == '&' && text[1] == '#') {
                unsigned int cp = 0;
                if (text[2] == 'x' || text[2] == 'X') {
                    for (MD_SIZE k = 3; k + 1 < size; k++) {
                        char c = text[k];
                        unsigned int v = (c >= '0' && c <= '9') ? (unsigned int)(c - '0')
                                       : (c >= 'a' && c <= 'f') ? (unsigned int)(c - 'a' + 10)
                                       : (unsigned int)(c - 'A' + 10);
                        cp = cp * 16u + v;
                    }
                } else {
                    for (MD_SIZE k = 2; k + 1 < size; k++) {
                        cp = cp * 10u + (unsigned int)(text[k] - '0');
                    }
                }
                if (!air_strbuf_append_utf8_cp(&p->cur_text, cp)) return -1;
            } else {
                const ENTITY *ent = entity_lookup(text, size);
                if (ent) {
                    if (!air_strbuf_append_utf8_cp(&p->cur_text, ent->codepoints[0])) return -1;
                    if (ent->codepoints[1] && !air_strbuf_append_utf8_cp(&p->cur_text, ent->codepoints[1])) return -1;
                } else {
                    if (!air_strbuf_append(&p->cur_text, text, size)) return -1;
                }
            }
            break;
        }
        case MD_TEXT_HTML: {
            /* Only preserve <br> / <br/> as newline; strip all other raw HTML tags */
            if (size >= 4 && (air_strncasecmp_local(text, "<br>", 4) == 0 ||
                              air_strncasecmp_local(text, "<br/>", 5) == 0 ||
                              air_strncasecmp_local(text, "<br />", 6) == 0)) {
                if (!air_strbuf_append_char(&p->cur_text, '\n')) return -1;
            }
            break;
        }
        case MD_TEXT_LATEXMATH:
            if (!air_strbuf_append(&p->math_buf, text, size)) return -1;
            break;
        default:
            break;
    }
    return 0;
}

bool air_md_parse(const char *markdown, air_md_doc_t *out_doc) {
    if (!markdown || !out_doc) return false;
    memset(out_doc, 0, sizeof(*out_doc));

    size_t len = strlen(markdown);
    if (len == 0) {
        out_doc->used_fast_path = true;
        return true;
    }

    AirRichTextContentKind kind = air_richtext_detect_kind(markdown);
    if (kind == AIR_RICHTEXT_KIND_PLAIN) {
        air_md_block_t *blk = doc_push_block(out_doc, AIR_MD_BLOCK_PARAGRAPH, 0);
        if (!blk) {
            air_md_doc_free(out_doc);
            return false;
        }
        blk->text = air_strdup_range(markdown, len);
        if (!blk->text) {
            air_md_doc_free(out_doc);
            return false;
        }
        blk->text_len = len;
        out_doc->used_fast_path = true;
        return true;
    }

    air_strbuf_t prep = { NULL, 0, 0 };
    air_math_table_t math_tbl;
    memset(&math_tbl, 0, sizeof(math_tbl));
    bool has_math = false;

    if (!air_scan_and_preprocess_math(markdown, len, &prep, &math_tbl, &has_math)) {
        free(prep.buf);
        air_math_table_free(&math_tbl);
        return false;
    }

    const char *parse_src = prep.buf ? prep.buf : markdown;
    size_t parse_len = prep.buf ? prep.len : len;

    air_parse_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.doc = out_doc;
    ctx.math_tbl = &math_tbl;

    MD_PARSER parser;
    memset(&parser, 0, sizeof(parser));
    parser.abi_version = 0;
    parser.flags = MD_DIALECT_GITHUB | MD_FLAG_LATEXMATHSPANS;
    parser.enter_block = md_cb_enter_block;
    parser.leave_block = md_cb_leave_block;
    parser.enter_span = md_cb_enter_span;
    parser.leave_span = md_cb_leave_span;
    parser.text = md_cb_text;

    int rc = md_parse(parse_src, (MD_SIZE)parse_len, &parser, &ctx);

    free(ctx.cur_text.buf);
    free(ctx.math_buf.buf);
    free(ctx.html_buf.buf);
    for (size_t i = 0; i < ctx.cur_span_count; i++) {
        free(ctx.cur_spans[i].url);
        free(ctx.cur_spans[i].latex);
    }
    free(ctx.cur_spans);
    while (ctx.span_depth > 0) {
        free(ctx.span_stack[--ctx.span_depth].url);
    }
    free(prep.buf);
    air_math_table_free(&math_tbl);

    if (rc != 0) {
        air_md_doc_free(out_doc);
        return false;
    }
    return true;
}

static void free_span_array(air_md_span_t *spans, size_t count) {
    for (size_t i = 0; i < count; i++) {
        free(spans[i].url);
        free(spans[i].latex);
    }
    free(spans);
}

void air_md_doc_free(air_md_doc_t *doc) {
    if (!doc) return;
    for (size_t i = 0; i < doc->block_count; i++) {
        air_md_block_t *blk = &doc->blocks[i];
        free(blk->code_lang);
        free(blk->text);
        free_span_array(blk->spans, blk->span_count);
        for (size_t r = 0; r < blk->table_row_count; r++) {
            air_md_table_row_t *row = &blk->table_rows[r];
            for (size_t c = 0; c < row->cell_count; c++) {
                free(row->cells[c].text);
                free_span_array(row->cells[c].spans, row->cells[c].span_count);
            }
            free(row->cells);
        }
        free(blk->table_rows);
    }
    free(doc->blocks);
    memset(doc, 0, sizeof(*doc));
}

/* ==================== Pure-Native Safe HTML to Markdown (Zero WebKit) ==================== */

static bool html_tag_eq(const char *name, size_t len, const char *lit) {
    size_t l = strlen(lit);
    return len == l && air_strncasecmp_local(name, lit, l) == 0;
}

static bool extract_href_attr(const char *attrs, size_t attr_len, const char **out_val, size_t *out_len) {
    const char *p = attrs;
    const char *end = attrs + attr_len;
    while (p < end) {
        while (p < end && isspace((unsigned char)*p)) p++;
        if (p >= end) break;
        const char *ns = p;
        while (p < end && (isalnum((unsigned char)*p) || *p == '-' || *p == '_')) p++;
        size_t nl = (size_t)(p - ns);
        while (p < end && isspace((unsigned char)*p)) p++;
        const char *vs = NULL;
        size_t vl = 0;
        if (p < end && *p == '=') {
            p++;
            while (p < end && isspace((unsigned char)*p)) p++;
            if (p < end && (*p == '"' || *p == '\'')) {
                char q = *p++;
                vs = p;
                while (p < end && *p != q) p++;
                vl = (size_t)(p - vs);
                if (p < end && *p == q) p++;
            } else {
                vs = p;
                while (p < end && !isspace((unsigned char)*p) && *p != '>') p++;
                vl = (size_t)(p - vs);
            }
        }
        if (nl == 4 && air_strncasecmp_local(ns, "href", 4) == 0 && vs && vl > 0 &&
            is_safe_href_value(vs, vl)) {
            *out_val = vs;
            *out_len = vl;
            return true;
        }
    }
    return false;
}

char *air_richtext_html_to_markdown_alloc(const char *html) {
    if (!html) return NULL;
    char *san = air_richtext_sanitize_html_alloc(html);
    if (!san) return NULL;

    air_strbuf_t sb = { NULL, 0, 0 };
    if (!air_strbuf_append(&sb, "", 0)) {
        free(san);
        return NULL;
    }

    char *pending_href = NULL;
    const char *p = san;
    while (*p) {
        if (*p == '<') {
            const char *q = p + 1;
            bool is_close = false;
            if (*q == '/') {
                is_close = true;
                q++;
            }
            const char *ns = q;
            while (*q && isalnum((unsigned char)*q)) q++;
            size_t nl = (size_t)(q - ns);
            const char *gt = strchr(q, '>');
            if (!gt || nl == 0) {
                if (!air_strbuf_append_char(&sb, *p++)) goto oom;
                continue;
            }
            const char *attr_s = q;
            size_t attr_l = (size_t)(gt - q);

            if (html_tag_eq(ns, nl, "b") || html_tag_eq(ns, nl, "strong")) {
                if (!air_strbuf_append(&sb, "**", 2)) goto oom;
            } else if (html_tag_eq(ns, nl, "i") || html_tag_eq(ns, nl, "em")) {
                if (!air_strbuf_append(&sb, "*", 1)) goto oom;
            } else if (html_tag_eq(ns, nl, "s") || html_tag_eq(ns, nl, "del")) {
                if (!air_strbuf_append(&sb, "~~", 2)) goto oom;
            } else if (html_tag_eq(ns, nl, "code")) {
                if (!air_strbuf_append(&sb, "`", 1)) goto oom;
            } else if (html_tag_eq(ns, nl, "pre")) {
                if (!air_strbuf_append(&sb, is_close ? "\n```\n\n" : "\n```\n", is_close ? 6 : 5)) goto oom;
            } else if (html_tag_eq(ns, nl, "br")) {
                if (!air_strbuf_append(&sb, "\n", 1)) goto oom;
            } else if (html_tag_eq(ns, nl, "hr")) {
                if (!air_strbuf_append(&sb, "\n---\n", 5)) goto oom;
            } else if (html_tag_eq(ns, nl, "p") || html_tag_eq(ns, nl, "div")) {
                if (is_close) {
                    if (!air_strbuf_append(&sb, "\n\n", 2)) goto oom;
                } else if (sb.len > 0 && sb.buf[sb.len - 1] != '\n') {
                    if (!air_strbuf_append(&sb, "\n", 1)) goto oom;
                }
            } else if (html_tag_eq(ns, nl, "li")) {
                if (!is_close) {
                    if (sb.len > 0 && sb.buf[sb.len - 1] != '\n') {
                        if (!air_strbuf_append(&sb, "\n", 1)) goto oom;
                    }
                    if (!air_strbuf_append(&sb, "- ", 2)) goto oom;
                } else {
                    if (!air_strbuf_append(&sb, "\n", 1)) goto oom;
                }
            } else if (html_tag_eq(ns, nl, "blockquote")) {
                if (!is_close) {
                    if (sb.len > 0 && sb.buf[sb.len - 1] != '\n') {
                        if (!air_strbuf_append(&sb, "\n", 1)) goto oom;
                    }
                    if (!air_strbuf_append(&sb, "> ", 2)) goto oom;
                } else {
                    if (!air_strbuf_append(&sb, "\n\n", 2)) goto oom;
                }
            } else if (nl == 2 && (ns[0] == 'h' || ns[0] == 'H') && ns[1] >= '1' && ns[1] <= '6') {
                if (!is_close) {
                    if (sb.len > 0 && sb.buf[sb.len - 1] != '\n') {
                        if (!air_strbuf_append(&sb, "\n", 1)) goto oom;
                    }
                    int lvl = ns[1] - '0';
                    for (int k = 0; k < lvl; k++) {
                        if (!air_strbuf_append_char(&sb, '#')) goto oom;
                    }
                    if (!air_strbuf_append_char(&sb, ' ')) goto oom;
                } else {
                    if (!air_strbuf_append(&sb, "\n\n", 2)) goto oom;
                }
            } else if (html_tag_eq(ns, nl, "a")) {
                if (!is_close) {
                    const char *hv = NULL;
                    size_t hl = 0;
                    free(pending_href);
                    pending_href = NULL;
                    if (extract_href_attr(attr_s, attr_l, &hv, &hl)) {
                        pending_href = air_strdup_range(hv, hl);
                        if (!air_strbuf_append_char(&sb, '[')) goto oom;
                    }
                } else if (pending_href) {
                    if (!air_strbuf_append(&sb, "](", 2) ||
                        !air_strbuf_append(&sb, pending_href, strlen(pending_href)) ||
                        !air_strbuf_append_char(&sb, ')')) {
                        goto oom;
                    }
                    free(pending_href);
                    pending_href = NULL;
                }
            }
            p = gt + 1;
            continue;
        }

        if (*p == '&') {
            if (strncmp(p, "&amp;", 5) == 0) {
                if (!air_strbuf_append_char(&sb, '&')) goto oom;
                p += 5;
                continue;
            }
            if (strncmp(p, "&lt;", 4) == 0) {
                if (!air_strbuf_append_char(&sb, '<')) goto oom;
                p += 4;
                continue;
            }
            if (strncmp(p, "&gt;", 4) == 0) {
                if (!air_strbuf_append_char(&sb, '>')) goto oom;
                p += 4;
                continue;
            }
            if (strncmp(p, "&quot;", 6) == 0) {
                if (!air_strbuf_append_char(&sb, '"')) goto oom;
                p += 6;
                continue;
            }
            if (strncmp(p, "&#39;", 5) == 0 || strncmp(p, "&apos;", 6) == 0) {
                if (!air_strbuf_append_char(&sb, '\'')) goto oom;
                p += (p[1] == '#') ? 5 : 6;
                continue;
            }
            if (strncmp(p, "&nbsp;", 6) == 0) {
                if (!air_strbuf_append_char(&sb, ' ')) goto oom;
                p += 6;
                continue;
            }
        }

        if (!air_strbuf_append_char(&sb, *p++)) goto oom;
    }

    while (sb.len > 0 && (sb.buf[sb.len - 1] == '\n' || sb.buf[sb.len - 1] == ' ')) {
        sb.buf[--sb.len] = '\0';
    }
    free(pending_href);
    free(san);
    return sb.buf;

oom:
    free(pending_href);
    free(san);
    free(sb.buf);
    return NULL;
}

/* ==================== Versioned AST Binary Serialization (L2 Disk Cache) ==================== */

#define AIR_MD_BIN_MAGIC_0 'A'
#define AIR_MD_BIN_MAGIC_1 'I'
#define AIR_MD_BIN_MAGIC_2 'M'
#define AIR_MD_BIN_MAGIC_3 'D'
#define AIR_MD_BIN_FORMAT_VERSION 1u
#define AIR_MD_BIN_NULL_STR 0xFFFFFFFFu
#define AIR_MD_BIN_MAX_BLOCKS 4096u
#define AIR_MD_BIN_MAX_SPANS 4096u
#define AIR_MD_BIN_MAX_ROWS 512u
#define AIR_MD_BIN_MAX_COLS 64u
#define AIR_MD_BIN_MAX_STR_LEN 65536u

typedef struct {
    uint8_t *buf;
    size_t len;
    size_t cap;
} air_binbuf_t;

static bool binbuf_write(air_binbuf_t *b, const void *data, size_t n) {
    if (!b) return false;
    if (n > SIZE_MAX - b->len) return false;
    size_t needed = b->len + n;
    if (needed > b->cap) {
        size_t ncap = b->cap ? b->cap : 256u;
        while (ncap < needed) {
            if (ncap > SIZE_MAX / 2u) {
                ncap = needed;
                break;
            }
            ncap *= 2u;
        }
        uint8_t *nb = (uint8_t *)realloc(b->buf, ncap);
        if (!nb) return false;
        b->buf = nb;
        b->cap = ncap;
    }
    if (n > 0 && data) {
        memcpy(b->buf + b->len, data, n);
        b->len += n;
    }
    return true;
}

static bool binbuf_write_u8(air_binbuf_t *b, uint8_t v) {
    return binbuf_write(b, &v, 1u);
}

static bool binbuf_write_u32(air_binbuf_t *b, uint32_t v) {
    uint8_t tmp[4];
    tmp[0] = (uint8_t)(v & 0xFFu);
    tmp[1] = (uint8_t)((v >> 8) & 0xFFu);
    tmp[2] = (uint8_t)((v >> 16) & 0xFFu);
    tmp[3] = (uint8_t)((v >> 24) & 0xFFu);
    return binbuf_write(b, tmp, 4u);
}

static bool binbuf_write_nullable_str(air_binbuf_t *b, const char *s) {
    if (!s) {
        return binbuf_write_u32(b, AIR_MD_BIN_NULL_STR);
    }
    size_t l = strlen(s);
    if (l > AIR_MD_BIN_MAX_STR_LEN) return false;
    if (!binbuf_write_u32(b, (uint32_t)l)) return false;
    return (l == 0) ? true : binbuf_write(b, s, l);
}

static bool binbuf_write_sized_str(air_binbuf_t *b, const char *s, size_t len) {
    if (!s) {
        return binbuf_write_u32(b, 0u);
    }
    if (len > AIR_MD_BIN_MAX_STR_LEN) return false;
    if (!binbuf_write_u32(b, (uint32_t)len)) return false;
    return (len == 0) ? true : binbuf_write(b, s, len);
}

static bool binbuf_write_spans(air_binbuf_t *b, const air_md_span_t *spans, size_t count) {
    if (count > AIR_MD_BIN_MAX_SPANS) return false;
    if (!binbuf_write_u32(b, (uint32_t)count)) return false;
    for (size_t i = 0; i < count; i++) {
        const air_md_span_t *sp = &spans[i];
        if (!binbuf_write_u32(b, (uint32_t)sp->offset) ||
            !binbuf_write_u32(b, (uint32_t)sp->length) ||
            !binbuf_write_u32(b, (uint32_t)sp->style) ||
            !binbuf_write_nullable_str(b, sp->url) ||
            !binbuf_write_nullable_str(b, sp->latex)) {
            return false;
        }
    }
    return true;
}

bool air_md_doc_serialize(const air_md_doc_t *doc, uint8_t **out_buf, size_t *out_len) {
    if (!doc || !out_buf || !out_len) return false;
    *out_buf = NULL;
    *out_len = 0;
    if (doc->block_count > AIR_MD_BIN_MAX_BLOCKS) return false;

    air_binbuf_t b = { NULL, 0, 0 };
    uint8_t magic[4] = { AIR_MD_BIN_MAGIC_0, AIR_MD_BIN_MAGIC_1, AIR_MD_BIN_MAGIC_2, AIR_MD_BIN_MAGIC_3 };
    if (!binbuf_write(&b, magic, 4u) ||
        !binbuf_write_u32(&b, AIR_MD_BIN_FORMAT_VERSION) ||
        !binbuf_write_u32(&b, AIR_RICHTEXT_RENDER_VERSION) ||
        !binbuf_write_u32(&b, (uint32_t)doc->inline_math_count) ||
        !binbuf_write_u32(&b, (uint32_t)doc->display_math_count) ||
        !binbuf_write_u32(&b, (uint32_t)doc->heading_count) ||
        !binbuf_write_u32(&b, (uint32_t)doc->code_block_count) ||
        !binbuf_write_u32(&b, (uint32_t)doc->table_count) ||
        !binbuf_write_u32(&b, (uint32_t)doc->link_count) ||
        !binbuf_write_u8(&b, doc->used_fast_path ? 1u : 0u) ||
        !binbuf_write_u32(&b, (uint32_t)doc->block_count)) {
        free(b.buf);
        return false;
    }

    for (size_t i = 0; i < doc->block_count; i++) {
        const air_md_block_t *blk = &doc->blocks[i];
        uint8_t flags = (blk->list_ordered ? 1u : 0u) |
                        (blk->list_continuation ? 2u : 0u) |
                        (blk->is_task ? 4u : 0u) |
                        (blk->task_checked ? 8u : 0u);
        if (!binbuf_write_u8(&b, (uint8_t)blk->type) ||
            !binbuf_write_u32(&b, (uint32_t)blk->level) ||
            !binbuf_write_u32(&b, (uint32_t)blk->quote_depth) ||
            !binbuf_write_u32(&b, (uint32_t)blk->list_depth) ||
            !binbuf_write_u32(&b, (uint32_t)blk->list_index) ||
            !binbuf_write_u8(&b, flags) ||
            !binbuf_write_nullable_str(&b, blk->code_lang) ||
            !binbuf_write_sized_str(&b, blk->text, blk->text_len) ||
            !binbuf_write_spans(&b, blk->spans, blk->span_count) ||
            !binbuf_write_u32(&b, (uint32_t)blk->table_col_count) ||
            !binbuf_write_u32(&b, (uint32_t)blk->table_row_count)) {
            free(b.buf);
            return false;
        }
        if (blk->table_row_count > AIR_MD_BIN_MAX_ROWS) {
            free(b.buf);
            return false;
        }
        for (size_t r = 0; r < blk->table_row_count; r++) {
            const air_md_table_row_t *row = &blk->table_rows[r];
            if (row->cell_count > AIR_MD_BIN_MAX_COLS ||
                !binbuf_write_u8(&b, row->is_header ? 1u : 0u) ||
                !binbuf_write_u32(&b, (uint32_t)row->cell_count)) {
                free(b.buf);
                return false;
            }
            for (size_t c = 0; c < row->cell_count; c++) {
                const air_md_table_cell_t *cell = &row->cells[c];
                if (!binbuf_write_u8(&b, (uint8_t)cell->align) ||
                    !binbuf_write_sized_str(&b, cell->text, cell->text_len) ||
                    !binbuf_write_spans(&b, cell->spans, cell->span_count)) {
                    free(b.buf);
                    return false;
                }
            }
        }
    }

    *out_buf = b.buf;
    *out_len = b.len;
    return true;
}

typedef struct {
    const uint8_t *buf;
    size_t len;
    size_t pos;
} air_binreader_t;

static bool binread_u8(air_binreader_t *r, uint8_t *out) {
    if (!r || r->pos >= r->len) return false;
    *out = r->buf[r->pos++];
    return true;
}

static bool binread_u32(air_binreader_t *r, uint32_t *out) {
    if (!r || r->len - r->pos < 4u) return false;
    const uint8_t *p = r->buf + r->pos;
    *out = ((uint32_t)p[0]) |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
    r->pos += 4u;
    return true;
}

static bool binread_nullable_str(air_binreader_t *r, char **out_str) {
    uint32_t slen = 0;
    if (!binread_u32(r, &slen)) return false;
    if (slen == AIR_MD_BIN_NULL_STR) {
        *out_str = NULL;
        return true;
    }
    if (slen > AIR_MD_BIN_MAX_STR_LEN || r->len - r->pos < slen) return false;
    char *copy = air_strdup_range((const char *)(r->buf + r->pos), slen);
    if (!copy) return false;
    r->pos += slen;
    *out_str = copy;
    return true;
}

static bool binread_sized_str(air_binreader_t *r, char **out_str, size_t *out_len) {
    uint32_t slen = 0;
    if (!binread_u32(r, &slen)) return false;
    if (slen > AIR_MD_BIN_MAX_STR_LEN || r->len - r->pos < slen) return false;
    char *copy = air_strdup_range((const char *)(r->buf + r->pos), slen);
    if (!copy) return false;
    r->pos += slen;
    *out_str = copy;
    *out_len = slen;
    return true;
}

static bool binread_spans(air_binreader_t *r, air_md_span_t **out_spans, size_t *out_count, size_t *out_cap) {
    uint32_t cnt = 0;
    if (!binread_u32(r, &cnt) || cnt > AIR_MD_BIN_MAX_SPANS) return false;
    if (cnt == 0) {
        *out_spans = NULL;
        *out_count = 0;
        *out_cap = 0;
        return true;
    }
    air_md_span_t *arr = (air_md_span_t *)calloc(cnt, sizeof(air_md_span_t));
    if (!arr) return false;
    for (uint32_t i = 0; i < cnt; i++) {
        uint32_t off = 0, slen = 0, style = 0;
        if (!binread_u32(r, &off) ||
            !binread_u32(r, &slen) ||
            !binread_u32(r, &style) ||
            !binread_nullable_str(r, &arr[i].url) ||
            !binread_nullable_str(r, &arr[i].latex)) {
            free_span_array(arr, cnt);
            return false;
        }
        arr[i].offset = off;
        arr[i].length = slen;
        arr[i].style = style;
    }
    *out_spans = arr;
    *out_count = cnt;
    *out_cap = cnt;
    return true;
}

bool air_md_doc_deserialize(const uint8_t *buf, size_t len, air_md_doc_t *out_doc) {
    if (!buf || !out_doc || len < 41u) return false;
    memset(out_doc, 0, sizeof(*out_doc));

    if (buf[0] != AIR_MD_BIN_MAGIC_0 || buf[1] != AIR_MD_BIN_MAGIC_1 ||
        buf[2] != AIR_MD_BIN_MAGIC_2 || buf[3] != AIR_MD_BIN_MAGIC_3) {
        return false;
    }

    air_binreader_t r = { buf, len, 4u };
    uint32_t fmt_ver = 0, ren_ver = 0;
    uint32_t inline_m = 0, disp_m = 0, headings = 0, codes = 0, tables = 0, links = 0;
    uint8_t fast_path = 0;
    uint32_t blk_cnt = 0;

    if (!binread_u32(&r, &fmt_ver) || fmt_ver != AIR_MD_BIN_FORMAT_VERSION ||
        !binread_u32(&r, &ren_ver) || ren_ver != AIR_RICHTEXT_RENDER_VERSION ||
        !binread_u32(&r, &inline_m) ||
        !binread_u32(&r, &disp_m) ||
        !binread_u32(&r, &headings) ||
        !binread_u32(&r, &codes) ||
        !binread_u32(&r, &tables) ||
        !binread_u32(&r, &links) ||
        !binread_u8(&r, &fast_path) ||
        !binread_u32(&r, &blk_cnt) || blk_cnt > AIR_MD_BIN_MAX_BLOCKS) {
        return false;
    }

    out_doc->inline_math_count = inline_m;
    out_doc->display_math_count = disp_m;
    out_doc->heading_count = headings;
    out_doc->code_block_count = codes;
    out_doc->table_count = tables;
    out_doc->link_count = links;
    out_doc->used_fast_path = (fast_path != 0);

    if (blk_cnt > 0) {
        out_doc->blocks = (air_md_block_t *)calloc(blk_cnt, sizeof(air_md_block_t));
        if (!out_doc->blocks) return false;
        out_doc->block_cap = blk_cnt;
    }

    for (uint32_t i = 0; i < blk_cnt; i++) {
        air_md_block_t *blk = &out_doc->blocks[i];
        out_doc->block_count = i + 1u;

        uint8_t btype = 0, flags = 0;
        uint32_t lvl = 0, qd = 0, ld = 0, lidx = 0, tcols = 0, trows = 0;
        if (!binread_u8(&r, &btype) || btype > (uint8_t)AIR_MD_BLOCK_TABLE ||
            !binread_u32(&r, &lvl) ||
            !binread_u32(&r, &qd) ||
            !binread_u32(&r, &ld) ||
            !binread_u32(&r, &lidx) ||
            !binread_u8(&r, &flags) ||
            !binread_nullable_str(&r, &blk->code_lang) ||
            !binread_sized_str(&r, &blk->text, &blk->text_len) ||
            !binread_spans(&r, &blk->spans, &blk->span_count, &blk->span_cap) ||
            !binread_u32(&r, &tcols) ||
            !binread_u32(&r, &trows) || trows > AIR_MD_BIN_MAX_ROWS) {
            air_md_doc_free(out_doc);
            return false;
        }
        blk->type = (air_md_block_type_t)btype;
        blk->level = (int)lvl;
        blk->quote_depth = (int)qd;
        blk->list_depth = (int)ld;
        blk->list_index = lidx;
        blk->list_ordered = (flags & 1u) != 0;
        blk->list_continuation = (flags & 2u) != 0;
        blk->is_task = (flags & 4u) != 0;
        blk->task_checked = (flags & 8u) != 0;
        blk->table_col_count = tcols;

        if (trows > 0) {
            blk->table_rows = (air_md_table_row_t *)calloc(trows, sizeof(air_md_table_row_t));
            if (!blk->table_rows) {
                air_md_doc_free(out_doc);
                return false;
            }
            blk->table_row_cap = trows;
            for (uint32_t row_i = 0; row_i < trows; row_i++) {
                air_md_table_row_t *row = &blk->table_rows[row_i];
                blk->table_row_count = row_i + 1u;
                uint8_t is_hdr = 0;
                uint32_t ccnt = 0;
                if (!binread_u8(&r, &is_hdr) ||
                    !binread_u32(&r, &ccnt) || ccnt > AIR_MD_BIN_MAX_COLS) {
                    air_md_doc_free(out_doc);
                    return false;
                }
                row->is_header = (is_hdr != 0);
                if (ccnt > 0) {
                    row->cells = (air_md_table_cell_t *)calloc(ccnt, sizeof(air_md_table_cell_t));
                    if (!row->cells) {
                        air_md_doc_free(out_doc);
                        return false;
                    }
                    row->cell_cap = ccnt;
                    for (uint32_t c = 0; c < ccnt; c++) {
                        air_md_table_cell_t *cell = &row->cells[c];
                        row->cell_count = c + 1u;
                        uint8_t align = 0;
                        if (!binread_u8(&r, &align) || align > (uint8_t)AIR_MD_ALIGN_RIGHT ||
                            !binread_sized_str(&r, &cell->text, &cell->text_len) ||
                            !binread_spans(&r, &cell->spans, &cell->span_count, &cell->span_cap)) {
                            air_md_doc_free(out_doc);
                            return false;
                        }
                        cell->align = (air_md_align_t)align;
                    }
                }
            }
        }
    }

    if (r.pos != r.len) {
        air_md_doc_free(out_doc);
        return false;
    }
    return true;
}

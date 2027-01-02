#ifndef AIRIMESSAGE7_RICHTEXT_TYPES_H
#define AIRIMESSAGE7_RICHTEXT_TYPES_H

#include "../Manifest.h"
#include <ctype.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AIR_RICHTEXT_RENDER_VERSION 4u

#define AIR_MATH_FONTS_DIR APP_RUNTIME_DIR "/fonts"
#define AIR_MATH_DEFAULT_FONT_NAME "latinmodern-math"

/* Defensive complexity and memory bounds for iPad Air (1st gen, 1GB RAM) */
#define AIR_RICHTEXT_MAX_INPUT_BYTES 32768u
#define AIR_MATH_MAX_LATEX_LENGTH 2048u
#define AIR_MATH_MAX_FORMULAS_PER_MSG 64u
#define AIR_MATH_MAX_NESTING_DEPTH 16u
#define AIR_MATH_MAX_MATRIX_CELLS 64u
#define AIR_MATH_MAX_MATRIX_DIM 10u
#define AIR_MATH_MIN_READABLE_SCALE 0.55
#define AIR_MATH_DEFAULT_MAX_WIDTH 220.0

/* Diagnostic log tags (can be toggled; never log full message body or config JSON) */
#define AIR_LOG_TAG_RICHTEXT "[RichText]"
#define AIR_LOG_TAG_MARKDOWN "[Markdown]"
#define AIR_LOG_TAG_MATH_PARSER "[MathParser]"
#define AIR_LOG_TAG_MATH_LAYOUT "[MathLayout]"
#define AIR_LOG_TAG_MATH_ATTACHMENT "[MathAttachment]"
#define AIR_LOG_TAG_MATH_DRAW "[MathDraw]"
#define AIR_LOG_TAG_BALLOON_MEASURE "[BalloonMeasure]"
#define AIR_LOG_TAG_MATH_CACHE "[MathCache]"

typedef enum {
    AIR_RICHTEXT_KIND_PLAIN = 0,
    AIR_RICHTEXT_KIND_MARKDOWN = 1,
    AIR_RICHTEXT_KIND_HTML = 2,
    AIR_RICHTEXT_KIND_MATH_ONLY = 3
} AirRichTextContentKind;

typedef enum {
    AIR_MATH_MODE_INLINE = 0,
    AIR_MATH_MODE_DISPLAY = 1
} AirMathDisplayMode;

typedef enum {
    AIR_MATH_FALLBACK_NONE = 0,
    AIR_MATH_FALLBACK_EMPTY = 1,
    AIR_MATH_FALLBACK_TOO_LONG = 2,
    AIR_MATH_FALLBACK_TOO_DEEP = 3,
    AIR_MATH_FALLBACK_MATRIX_TOO_LARGE = 4,
    AIR_MATH_FALLBACK_TOO_MANY_FORMULAS = 5,
    AIR_MATH_FALLBACK_FONT_UNAVAILABLE = 6,
    AIR_MATH_FALLBACK_PARSE_ERROR = 7,
    AIR_MATH_FALLBACK_TYPESET_ERROR = 8,
    AIR_MATH_FALLBACK_INVALID_METRICS = 9,
    AIR_MATH_FALLBACK_TOO_WIDE_UNREADABLE = 10
} AirMathFallbackReason;

typedef struct {
    double width;
    double ascent;
    double descent;
    double height;
    double baselineOffset;
    double scale;
    bool valid;
    AirMathFallbackReason fallbackReason;
} AirMathMetrics;

static inline bool air_ascii_iequal(const char *a, const char *b) {
    if (!a || !b) return false;
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

static inline int air_ascii_strncasecmp(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)tolower((unsigned char)a[i]);
        unsigned char cb = (unsigned char)tolower((unsigned char)b[i]);
        if (ca != cb) return (int)ca - (int)cb;
        if (ca == '\0') return 0;
    }
    return 0;
}

static inline bool air_is_protected_config_account(const char *identifier) {
    if (!identifier || identifier[0] == '\0') return false;
    const char *p = identifier;
    while (*p && isspace((unsigned char)*p)) p++;
    if (air_ascii_strncasecmp(p, "iMessage;-;", 11) == 0) p += 11;
    if (air_ascii_strncasecmp(p, "mailto:", 7) == 0) p += 7;
    return air_ascii_iequal(p, "config@airbanner7") ||
           air_ascii_iequal(p, "config@airvoice7");
}

static inline bool air_is_deepseek_account(const char *identifier) {
    if (!identifier || identifier[0] == '\0') return false;
    const char *p = identifier;
    while (*p && isspace((unsigned char)*p)) p++;
    if (air_ascii_strncasecmp(p, "iMessage;-;", 11) == 0) p += 11;
    if (air_ascii_strncasecmp(p, "mailto:", 7) == 0) p += 7;
    return air_ascii_iequal(p, "deepseek@airimessage7");
}

static inline bool air_is_pure_json_object_text(const char *text, size_t len) {
    if (!text || len < 2) return false;
    size_t start = 0;
    while (start < len && isspace((unsigned char)text[start])) start++;
    size_t end = len;
    while (end > start && isspace((unsigned char)text[end - 1])) end--;
    if (end - start < 2) return false;
    return text[start] == '{' && text[end - 1] == '}';
}

static inline bool air_should_bypass_richtext_for_conversation(const char *identifier,
                                                               const char *text,
                                                               size_t text_len) {
    if (air_is_protected_config_account(identifier)) {
        return true;
    }
    if (air_is_deepseek_account(identifier) && air_is_pure_json_object_text(text, text_len)) {
        return true;
    }
    return false;
}

#ifdef __cplusplus
}
#endif

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

extern NSString *const kAirRichTextRenderedAttributeName;
extern NSString *const kAirRichTextSourceTextAttributeName;
extern NSString *const kAirRichTextAvailableWidthAttributeName;
extern NSString *const kAirRichTextRenderVersionAttributeName;
extern NSString *const kAirRichTextCodeBlockAttributeName;

extern BOOL AirRichTextIsProtectedConfigAccount(NSString *identifier);
extern BOOL AirRichTextIsDeepSeekAccount(NSString *identifier);
extern BOOL AirRichTextTextIsPureJSONObject(NSString *text);
extern BOOL AirRichTextIsEnabled(void);
extern BOOL AirRichTextDiagnosticsEnabled(void);
extern void AirRichTextSetDiagnosticsEnabled(BOOL enabled);
extern void AirRichTextDiagLog(const char *tag, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
extern void AirRichTextLogException(const char *where, NSException *exception);
extern BOOL AirRichTextColorIsLight(UIColor *color, BOOL fallbackLight);

@interface AirRichTextRenderContext : NSObject <NSCopying>

@property (nonatomic, readonly, strong) UIFont *baseFont;
@property (nonatomic, readonly, strong) UIColor *baseTextColor;
@property (nonatomic, readonly) BOOL isOutgoing;
@property (nonatomic, readonly) BOOL isLightText;
@property (nonatomic, readonly) CGFloat availableWidth;
@property (nonatomic, readonly, copy) NSString *chatIdentifier;
@property (nonatomic, readonly) BOOL disableRichText;

+ (instancetype)contextWithBaseFont:(UIFont *)baseFont
                          textColor:(UIColor *)baseTextColor
                           outgoing:(BOOL)isOutgoing
                     availableWidth:(CGFloat)availableWidth
                     chatIdentifier:(NSString *)chatIdentifier;

- (instancetype)initWithBaseFont:(UIFont *)baseFont
                       textColor:(UIColor *)baseTextColor
                        outgoing:(BOOL)isOutgoing
                  availableWidth:(CGFloat)availableWidth
                  chatIdentifier:(NSString *)chatIdentifier
                 disableRichText:(BOOL)disableRichText;

- (instancetype)contextWithAvailableWidth:(CGFloat)availableWidth;
- (BOOL)isProtectedConfigConversation;

@end

#endif /* __OBJC__ */

#endif /* AIRIMESSAGE7_RICHTEXT_TYPES_H */

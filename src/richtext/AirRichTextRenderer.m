#import "AirRichTextRenderer.h"
#import "AirMarkdownParser.h"
#import "AirMathAttachment.h"
#import "AirMathDrawing.h"
#import "AirMathRenderer.h"
#import "AirRichTextCache.h"
#import "AirTextKitHooks.h"
#include "air_markdown_core.h"
#include "air_math_layout_core.h"
#import "../imessage/Hooks.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

NSString *const kAirRichTextRenderedAttributeName = @"AirImessage7RichTextRendered";
NSString *const kAirRichTextSourceTextAttributeName = @"AirImessage7RichTextSourceText";
NSString *const kAirRichTextAvailableWidthAttributeName = @"AirImessage7RichTextAvailableWidth";
NSString *const kAirRichTextRenderVersionAttributeName = @"AirImessage7RichTextRenderVersion";
NSString *const kAirRichTextCodeBlockAttributeName = @"AirImessage7CodeBlockStyle";

static NSString *const kAirRichTextBaseFontAttrKey = @"AirImessage7RichTextBaseFont";
static NSString *const kAirRichTextBaseColorAttrKey = @"AirImessage7RichTextBaseColor";

static BOOL gAirRichTextDiagEnabled = NO;
static BOOL gAirRichTextDiagInitialized = NO;

static BOOL IsCurrentProcessMobileSMS(void) {
    static BOOL sChecked = NO;
    static BOOL sIsMobileSMS = NO;
    if (!sChecked) {
        NSString *procName = [[NSProcessInfo processInfo] processName] ?: @"";
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        sIsMobileSMS = ([bundleId isEqualToString:@"com.apple.MobileSMS"] ||
                        [procName isEqualToString:@"MobileSMS"]);
        sChecked = YES;
    }
    return sIsMobileSMS;
}

static void EnsureDiagnosticsSettingLoaded(void) {
    if (gAirRichTextDiagInitialized) return;
    gAirRichTextDiagInitialized = YES;
    const char *path = APP_RUNTIME_DIR "/richtext_diag";
    FILE *fp = fopen(path, "r");
    if (!fp) return;
    char buf[16];
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    buf[n] = '\0';
    for (size_t i = 0; i < n; i++) {
        if (buf[i] == '0') {
            gAirRichTextDiagEnabled = NO;
            return;
        }
        if (buf[i] == '1') {
            gAirRichTextDiagEnabled = YES;
            return;
        }
    }
}

BOOL AirRichTextIsProtectedConfigAccount(NSString *identifier) {
    if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
        return NO;
    }
    const char *utf8 = [identifier UTF8String];
    if (!utf8) return NO;
    return air_is_protected_config_account(utf8) ? YES : NO;
}

BOOL AirRichTextIsDeepSeekAccount(NSString *identifier) {
    if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
        return NO;
    }
    const char *utf8 = [identifier UTF8String];
    if (!utf8) return NO;
    return air_is_deepseek_account(utf8) ? YES : NO;
}

BOOL AirRichTextTextIsPureJSONObject(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length < 2) {
        return NO;
    }
    const char *utf8 = [text UTF8String];
    if (!utf8) return NO;
    return air_is_pure_json_object_text(utf8, strlen(utf8)) ? YES : NO;
}

BOOL AirRichTextIsEnabled(void) {
    return IsCurrentProcessMobileSMS() && IsBridgeEnabledNow();
}

BOOL AirRichTextDiagnosticsEnabled(void) {
    EnsureDiagnosticsSettingLoaded();
    return gAirRichTextDiagEnabled;
}

void AirRichTextSetDiagnosticsEnabled(BOOL enabled) {
    gAirRichTextDiagInitialized = YES;
    gAirRichTextDiagEnabled = enabled;
}

void AirRichTextDiagLog(const char *tag, NSString *format, ...) {
    if (!AirRichTextDiagnosticsEnabled() || !format) return;
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (!body) return;
    const char *safeTag = (tag && tag[0] != '\0') ? tag : AIR_LOG_TAG_RICHTEXT;
    MsgHookLog([NSString stringWithFormat:@"%s %@", safeTag, body]);
}

void AirRichTextLogException(const char *where, NSException *exception) {
    const char *loc = (where && where[0] != '\0') ? where : "unknown";
    NSString *name = exception ? (exception.name ?: @"") : @"";
    NSString *reason = exception ? (exception.reason ?: @"") : @"";
    MsgHookLog([NSString stringWithFormat:@"[RichText:EXC] where=%s name=%@ reason=%@", loc, name, reason]);
}

BOOL AirRichTextColorIsLight(UIColor *color, BOOL fallbackLight) {
    if (![color isKindOfClass:[UIColor class]]) return fallbackLight;
    CGFloat r = 0.0f, g = 0.0f, b = 0.0f, a = 1.0f;
    if ([color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat lum = 0.299f * r + 0.587f * g + 0.114f * b;
        return lum > 0.65f;
    }
    CGFloat w = 0.0f;
    if ([color getWhite:&w alpha:&a]) {
        return w > 0.65f;
    }
    return fallbackLight;
}

@implementation AirRichTextRenderContext

+ (instancetype)contextWithBaseFont:(UIFont *)baseFont
                          textColor:(UIColor *)baseTextColor
                           outgoing:(BOOL)isOutgoing
                     availableWidth:(CGFloat)availableWidth
                     chatIdentifier:(NSString *)chatIdentifier {
    return [[self alloc] initWithBaseFont:baseFont
                                textColor:baseTextColor
                                 outgoing:isOutgoing
                           availableWidth:availableWidth
                           chatIdentifier:chatIdentifier
                          disableRichText:NO];
}

- (instancetype)initWithBaseFont:(UIFont *)baseFont
                       textColor:(UIColor *)baseTextColor
                        outgoing:(BOOL)isOutgoing
                  availableWidth:(CGFloat)availableWidth
                  chatIdentifier:(NSString *)chatIdentifier
                 disableRichText:(BOOL)disableRichText {
    self = [super init];
    if (self) {
        _baseFont = [baseFont isKindOfClass:[UIFont class]] ? baseFont : nil;
        _baseTextColor = [baseTextColor isKindOfClass:[UIColor class]] ? baseTextColor : nil;
        _isOutgoing = isOutgoing;
        _isLightText = AirRichTextColorIsLight(_baseTextColor, isOutgoing);
        _availableWidth = (isfinite(availableWidth) && availableWidth > 1.0f) ? availableWidth : 0.0f;
        _chatIdentifier = [chatIdentifier isKindOfClass:[NSString class]] ? [chatIdentifier copy] : nil;
        _disableRichText = disableRichText;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    return [[[self class] allocWithZone:zone] initWithBaseFont:self.baseFont
                                                     textColor:self.baseTextColor
                                                      outgoing:self.isOutgoing
                                                availableWidth:self.availableWidth
                                                chatIdentifier:self.chatIdentifier
                                               disableRichText:self.disableRichText];
}

- (instancetype)contextWithAvailableWidth:(CGFloat)availableWidth {
    return [[[self class] alloc] initWithBaseFont:self.baseFont
                                        textColor:self.baseTextColor
                                         outgoing:self.isOutgoing
                                   availableWidth:availableWidth
                                   chatIdentifier:self.chatIdentifier
                                  disableRichText:self.disableRichText];
}

- (BOOL)isProtectedConfigConversation {
    return AirRichTextIsProtectedConfigAccount(self.chatIdentifier);
}

@end

static BOOL AttributedStringHasNonMathAttachment(NSAttributedString *attr) {
    if (![attr isKindOfClass:[NSAttributedString class]] || attr.length == 0) {
        return NO;
    }
    __block BOOL foundNonMath = NO;
    [attr enumerateAttribute:NSAttachmentAttributeName
                     inRange:NSMakeRange(0, attr.length)
                     options:0
                  usingBlock:^(id value, NSRange range, BOOL *stop) {
        (void)range;
        if (value && ![value isKindOfClass:[AirMathAttachment class]]) {
            foundNonMath = YES;
            *stop = YES;
        }
    }];
    return foundNonMath;
}

/* Pure-native lightweight HTML rendering via safe HTML->Markdown->md4c (zero WebKit / RunLoop re-entry) */
static NSAttributedString *RenderSanitizedHTMLAttributed(NSString *rawText,
                                                         AirRichTextRenderContext *context,
                                                         AirMarkdownParseStats *outStats) {
    if (!rawText || rawText.length == 0) {
        return nil;
    }
    const char *utf8 = [rawText UTF8String];
    if (!utf8 || utf8[0] == '\0') {
        return nil;
    }
    char *mdUtf8 = air_richtext_html_to_markdown_alloc(utf8);
    if (!mdUtf8 || mdUtf8[0] == '\0') {
        free(mdUtf8);
        return nil;
    }
    NSString *mdText = [NSString stringWithUTF8String:mdUtf8];
    free(mdUtf8);
    if (!mdText || mdText.length == 0) {
        return nil;
    }

    NSAttributedString *parsed = [[AirMarkdownParser sharedParser] attributedStringFromMarkdown:mdText
                                                                                        context:context
                                                                                          stats:outStats];
    if (parsed && parsed.length > 0) {
        return parsed;
    }
    UIFont *bodyFont = context.baseFont ?: [UIFont systemFontOfSize:16.0f];
    BOOL lightText = context.isLightText;
    UIColor *fg = context.baseTextColor ?: (lightText ? [UIColor whiteColor] : [UIColor darkTextColor]);
    return [[NSAttributedString alloc] initWithString:mdText
                                           attributes:@{
                                               NSFontAttributeName: bodyFont,
                                               NSForegroundColorAttributeName: fg
                                           }];
}

@implementation AirRichTextRenderer

+ (instancetype)sharedRenderer {
    static AirRichTextRenderer *sShared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sShared = [[AirRichTextRenderer alloc] init];
    });
    return sShared;
}

+ (void)initializeForMobileSMSIfNeeded {
    if (!IsCurrentProcessMobileSMS()) {
        return;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        EnsureDiagnosticsSettingLoaded();
        BOOL fontReady = [[AirMathRenderer sharedRenderer] prepareFontResourcesIfNeeded];
        AirMathDrawingInstallHooks();
        AirTextKitHooksInstallIfNeeded();
        AirRichTextDiagLog(AIR_LOG_TAG_RICHTEXT,
                           @"initialized in MobileSMS fontReady=%d fontPath=%@ version=%u",
                           fontReady ? 1 : 0,
                           [[AirMathRenderer sharedRenderer] loadedFontPath] ?: @"none",
                           AIR_RICHTEXT_RENDER_VERSION);
    });
}

+ (BOOL)isRichTextEnabled {
    return AirRichTextIsEnabled();
}

- (BOOL)isAlreadyRendered:(NSAttributedString *)attributedString
        forAvailableWidth:(CGFloat)availableWidth {
    if (![attributedString isKindOfClass:[NSAttributedString class]] || attributedString.length == 0) {
        return NO;
    }
    if (![attributedString attribute:kAirRichTextRenderedAttributeName atIndex:0 effectiveRange:NULL]) {
        return NO;
    }
    NSNumber *verNum = [attributedString attribute:kAirRichTextRenderVersionAttributeName atIndex:0 effectiveRange:NULL];
    if ([verNum isKindOfClass:[NSNumber class]] && verNum.unsignedIntValue != AIR_RICHTEXT_RENDER_VERSION) {
        return NO;
    }
    if (!isfinite(availableWidth) || availableWidth <= 1.0f) {
        return YES;
    }
    NSNumber *widthNum = [attributedString attribute:kAirRichTextAvailableWidthAttributeName atIndex:0 effectiveRange:NULL];
    if (![widthNum isKindOfClass:[NSNumber class]]) {
        return YES;
    }
    double prevBucket = air_richtext_quantize_width([widthNum doubleValue]);
    double reqBucket = air_richtext_quantize_width((double)availableWidth);
    if (prevBucket <= 0.0 || reqBucket <= 0.0) {
        return YES;
    }
    return fabs(prevBucket - reqBucket) <= 1.0;
}

- (NSAttributedString *)renderAttributedString:(NSAttributedString *)input
                                       context:(AirRichTextRenderContext *)context {
    if (!AirRichTextIsEnabled()) {
        return input;
    }
    if (![input isKindOfClass:[NSAttributedString class]] || input.length == 0) {
        return input;
    }
    if (context && (context.disableRichText || [context isProtectedConfigConversation])) {
        AirRichTextDiagLog(AIR_LOG_TAG_RICHTEXT,
                           @"bypass protected/disabled conversation len=%lu",
                           (unsigned long)input.length);
        return input;
    }

    /* Never alter native non-math attachments (photos, videos, files, etc.) */
    if (AttributedStringHasNonMathAttachment(input)) {
        return input;
    }

    CGFloat requestedWidth = (context && isfinite(context.availableWidth) && context.availableWidth > 1.0f)
        ? (CGFloat)air_richtext_quantize_width((double)context.availableWidth)
        : 0.0f;

    NSString *rawText = nil;
    UIFont *storedBaseFont = nil;
    UIColor *storedBaseColor = nil;

    if ([input attribute:kAirRichTextRenderedAttributeName atIndex:0 effectiveRange:NULL]) {
        if ([self isAlreadyRendered:input forAvailableWidth:requestedWidth]) {
            return input;
        }
        id srcAttr = [input attribute:kAirRichTextSourceTextAttributeName atIndex:0 effectiveRange:NULL];
        if (![srcAttr isKindOfClass:[NSString class]] || [(NSString *)srcAttr length] == 0) {
            return input;
        }
        rawText = (NSString *)srcAttr;
        id fAttr = [input attribute:kAirRichTextBaseFontAttrKey atIndex:0 effectiveRange:NULL];
        if ([fAttr isKindOfClass:[UIFont class]]) {
            storedBaseFont = (UIFont *)fAttr;
        }
        id cAttr = [input attribute:kAirRichTextBaseColorAttrKey atIndex:0 effectiveRange:NULL];
        if ([cAttr isKindOfClass:[UIColor class]]) {
            storedBaseColor = (UIColor *)cAttr;
        }
    } else {
        rawText = input.string;
    }

    if (![rawText isKindOfClass:[NSString class]] || rawText.length == 0) {
        return input;
    }

    if (context && AirRichTextIsDeepSeekAccount(context.chatIdentifier) &&
        AirRichTextTextIsPureJSONObject(rawText)) {
        AirRichTextDiagLog(AIR_LOG_TAG_RICHTEXT,
                           @"bypass deepseek json message len=%lu",
                           (unsigned long)rawText.length);
        return input;
    }

    NSUInteger utf8Bytes = [rawText lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (utf8Bytes == 0 || utf8Bytes > AIR_RICHTEXT_MAX_INPUT_BYTES) {
        if (utf8Bytes > AIR_RICHTEXT_MAX_INPUT_BYTES) {
            AirRichTextDiagLog(AIR_LOG_TAG_RICHTEXT,
                               @"input exceeds max bytes (%lu > %u), keeping plain text",
                               (unsigned long)utf8Bytes, AIR_RICHTEXT_MAX_INPUT_BYTES);
        }
        return input;
    }

    AirMarkdownParser *parser = [AirMarkdownParser sharedParser];
    AirRichTextContentKind kind = [parser detectContentKind:rawText];
    if (kind == AIR_RICHTEXT_KIND_PLAIN) {
        return input;
    }

    UIFont *baseFont = context.baseFont ?: storedBaseFont;
    if (!baseFont) {
        id f = [input attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
        if ([f isKindOfClass:[UIFont class]]) {
            baseFont = (UIFont *)f;
        }
    }
    if (!baseFont) {
        baseFont = [UIFont systemFontOfSize:16.0f];
    }

    UIColor *baseColor = context.baseTextColor ?: storedBaseColor;
    if (!baseColor) {
        id c = [input attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL];
        if ([c isKindOfClass:[UIColor class]]) {
            baseColor = (UIColor *)c;
        }
    }

    CGFloat effectiveWidth = (requestedWidth > 1.0f)
        ? requestedWidth
        : (CGFloat)air_richtext_quantize_width(AIR_MATH_DEFAULT_MAX_WIDTH);
    AirRichTextRenderContext *effectiveCtx = [AirRichTextRenderContext contextWithBaseFont:baseFont
                                                                               textColor:baseColor
                                                                                outgoing:(context ? context.isOutgoing : NO)
                                                                          availableWidth:effectiveWidth
                                                                          chatIdentifier:context.chatIdentifier];

    AirRichTextCache *cache = [AirRichTextCache sharedCache];
    NSString *cacheKey = [cache renderedCacheKeyForText:rawText context:effectiveCtx];
    if (cacheKey) {
        NSAttributedString *cached = [cache renderedAttributedStringForKey:cacheKey];
        if (cached && cached.length > 0) {
            return cached;
        }
    }

    NSAttributedString *rendered = nil;
    AirMarkdownParseStats stats;
    memset(&stats, 0, sizeof(stats));

    if (kind == AIR_RICHTEXT_KIND_HTML) {
        rendered = RenderSanitizedHTMLAttributed(rawText, effectiveCtx, &stats);
    } else {
        rendered = [parser attributedStringFromMarkdown:rawText context:effectiveCtx stats:&stats];
    }

    if (!rendered || rendered.length == 0) {
        return input;
    }

    NSMutableAttributedString *tagged = [[NSMutableAttributedString alloc] initWithAttributedString:rendered];
    NSRange fullRange = NSMakeRange(0, tagged.length);
    [tagged addAttribute:kAirRichTextRenderedAttributeName value:@YES range:fullRange];
    [tagged addAttribute:kAirRichTextSourceTextAttributeName value:[rawText copy] range:fullRange];
    [tagged addAttribute:kAirRichTextAvailableWidthAttributeName value:@(effectiveWidth) range:fullRange];
    [tagged addAttribute:kAirRichTextRenderVersionAttributeName value:@(AIR_RICHTEXT_RENDER_VERSION) range:fullRange];
    if (baseFont) {
        [tagged addAttribute:kAirRichTextBaseFontAttrKey value:baseFont range:fullRange];
    }
    if (baseColor) {
        [tagged addAttribute:kAirRichTextBaseColorAttrKey value:baseColor range:fullRange];
    }

    NSAttributedString *finalCopy = [tagged copy];
    if (cacheKey) {
        [cache setRenderedAttributedString:finalCopy forKey:cacheKey cost:finalCopy.length];
    }

    AirRichTextDiagLog(AIR_LOG_TAG_RICHTEXT,
                       @"rendered kind=%d width=%.1f blocks=%lu inlineMath=%lu displayMath=%lu fallback=%lu",
                       (int)kind, (double)effectiveWidth,
                       (unsigned long)stats.blockCount,
                       (unsigned long)stats.inlineMathCount,
                       (unsigned long)stats.displayMathCount,
                       (unsigned long)stats.mathFallbackCount);
    return finalCopy;
}

- (NSString *)originalPlainTextFromAttributedString:(NSAttributedString *)attributedString {
    if (![attributedString isKindOfClass:[NSAttributedString class]] || attributedString.length == 0) {
        return @"";
    }
    id srcAttr = [attributedString attribute:kAirRichTextSourceTextAttributeName atIndex:0 effectiveRange:NULL];
    if ([srcAttr isKindOfClass:[NSString class]] && [(NSString *)srcAttr length] > 0) {
        return (NSString *)srcAttr;
    }
    return [AirMathAttachment plainTextByExpandingMathAttachmentsInAttributedString:attributedString];
}

- (BOOL)attributedStringContainsHyperlink:(NSAttributedString *)attributedString {
    if (![attributedString isKindOfClass:[NSAttributedString class]] || attributedString.length == 0) {
        return NO;
    }
    __block BOOL found = NO;
    [attributedString enumerateAttribute:NSLinkAttributeName
                                 inRange:NSMakeRange(0, attributedString.length)
                                 options:0
                              usingBlock:^(id val, NSRange range, BOOL *stop) {
        (void)range;
        if (val) {
            found = YES;
            *stop = YES;
        }
    }];
    return found;
}

- (void)purgeCaches {
    [[AirRichTextCache sharedCache] purgeAll];
    [[AirMathRenderer sharedRenderer] resetCaches];
}

@end

#ifndef AIRIMESSAGE7_RICHTEXT_RENDERER_H
#define AIRIMESSAGE7_RICHTEXT_RENDERER_H

#import "AirRichTextTypes.h"

@interface AirRichTextRenderer : NSObject

+ (instancetype)sharedRenderer;

/*
 * Initializes rich text rendering, math font loading, vector drawing hooks,
 * and ChatKit/TextKit hooks strictly inside MobileSMS.
 * No-op in SpringBoard and imagent.
 */
+ (void)initializeForMobileSMSIfNeeded;
+ (BOOL)isRichTextEnabled;

/*
 * Orchestrates:
 * 1. Process / enablement / protected config account isolation
 * 2. Native non-math attachment preservation (returns input untouched)
 * 3. Re-render check for width changes via preserved source text
 * 4. Bounded cache lookup
 * 5. Markdown + LaTeX vector rendering or sanitized lightweight HTML rendering
 * 6. Fail-safe fallback to original input on any error
 */
- (NSAttributedString *)renderAttributedString:(NSAttributedString *)input
                                       context:(AirRichTextRenderContext *)context;

/* Restores copy-friendly plain text (original source or expanded LaTeX, never U+FFFC) */
- (NSString *)originalPlainTextFromAttributedString:(NSAttributedString *)attributedString;

- (BOOL)attributedStringContainsHyperlink:(NSAttributedString *)attributedString;
- (BOOL)isAlreadyRendered:(NSAttributedString *)attributedString
        forAvailableWidth:(CGFloat)availableWidth;

- (void)purgeCaches;

@end

#endif /* AIRIMESSAGE7_RICHTEXT_RENDERER_H */

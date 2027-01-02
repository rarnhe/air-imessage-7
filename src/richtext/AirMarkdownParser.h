#ifndef AIRIMESSAGE7_MARKDOWN_PARSER_H
#define AIRIMESSAGE7_MARKDOWN_PARSER_H

#import "AirRichTextTypes.h"

typedef struct {
    NSUInteger blockCount;
    NSUInteger headingCount;
    NSUInteger codeBlockCount;
    NSUInteger tableCount;
    NSUInteger linkCount;
    NSUInteger inlineMathCount;
    NSUInteger displayMathCount;
    NSUInteger mathFallbackCount;
    BOOL usedFastPath;
} AirMarkdownParseStats;

@interface AirMarkdownParser : NSObject

+ (instancetype)sharedParser;

/* Fast classification of message text (plain / markdown / html / math-only) */
- (AirRichTextContentKind)detectContentKind:(NSString *)rawText;

/*
 * Parse Markdown + LaTeX into an NSAttributedString backed by md4c and
 * bitmap-free AirMathAttachment nodes. Returns nil on plain fast-path or
 * unrecoverable error so callers can preserve the original input safely.
 */
- (NSAttributedString *)attributedStringFromMarkdown:(NSString *)rawText
                                             context:(AirRichTextRenderContext *)context
                                               stats:(AirMarkdownParseStats *)outStats;

/* Lightweight HTML safety filter (strips scripts/iframes/handlers/remote media) */
+ (NSString *)sanitizeHTMLString:(NSString *)rawHTML;

@end

#endif /* AIRIMESSAGE7_MARKDOWN_PARSER_H */

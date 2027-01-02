#import "AirMarkdownParser.h"

#import "AirMathAttachment.h"
#import "AirMathRenderer.h"
#import "AirRichTextCache.h"
#include "air_markdown_core.h"
#include "air_math_layout_core.h"

#include <stdlib.h>
#include <string.h>

@interface AirParsedMarkdownDoc : NSObject {
@public
    air_md_doc_t _doc;
}
- (instancetype)initWithDoc:(air_md_doc_t *)doc;
@end

@implementation AirParsedMarkdownDoc

- (instancetype)initWithDoc:(air_md_doc_t *)doc {
    self = [super init];
    if (self) {
        if (doc) {
            _doc = *doc;
            memset(doc, 0, sizeof(*doc));
        } else {
            memset(&_doc, 0, sizeof(_doc));
        }
    }
    return self;
}

- (void)dealloc {
    air_md_doc_free(&_doc);
}

@end

static NSString *AirNSStringFromUTF8Bytes(const char *bytes, size_t len) {
    if (!bytes || len == 0) return @"";
    NSString *str = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    if (!str) {
        str = [[NSString alloc] initWithBytes:bytes length:len encoding:NSISOLatin1StringEncoding];
    }
    return str ?: @"";
}

static UIFont *AirDeriveFontWithTraits(UIFont *baseFont, UIFontDescriptorSymbolicTraits traits, CGFloat pointSize) {
    if (!baseFont) {
        baseFont = [UIFont systemFontOfSize:pointSize > 0.0 ? pointSize : 16.0];
    }
    CGFloat targetSize = pointSize > 0.0 ? pointSize : baseFont.pointSize;
    if (traits == 0) {
        if (fabs(baseFont.pointSize - targetSize) < 0.01) {
            return baseFont;
        }
        return [baseFont fontWithSize:targetSize];
    }

    UIFontDescriptor *desc = [baseFont fontDescriptor];
    UIFontDescriptorSymbolicTraits combined = desc.symbolicTraits | traits;
    UIFontDescriptor *derivedDesc = [desc fontDescriptorWithSymbolicTraits:combined];
    if (derivedDesc) {
        UIFont *font = [UIFont fontWithDescriptor:derivedDesc size:targetSize];
        if (font) return font;
    }

    if ((traits & UIFontDescriptorTraitBold) != 0 && (traits & UIFontDescriptorTraitItalic) == 0) {
        return [UIFont boldSystemFontOfSize:targetSize];
    }
    if ((traits & UIFontDescriptorTraitItalic) != 0 && (traits & UIFontDescriptorTraitBold) == 0) {
        return [UIFont italicSystemFontOfSize:targetSize];
    }
    return [baseFont fontWithSize:targetSize];
}

static UIFont *AirMonospaceFontWithSize(CGFloat size) {
    CGFloat s = size > 6.0 ? size : 13.0;
    UIFont *font = [UIFont fontWithName:@"Menlo-Regular" size:s];
    if (!font) font = [UIFont fontWithName:@"CourierNewPSMT" size:s];
    if (!font) font = [UIFont fontWithName:@"Courier" size:s];
    return font ?: [UIFont systemFontOfSize:s];
}

static UIColor *AirEffectiveLinkColor(BOOL isLightText) {
    if (isLightText) {
        return [UIColor colorWithRed:0.86 green:0.95 blue:1.0 alpha:1.0];
    }
    return [UIColor colorWithRed:0.0 green:0.42 blue:0.88 alpha:1.0];
}

static UIColor *AirEffectiveCodeBackgroundColor(BOOL isLightText) {
    if (isLightText) {
        return [UIColor colorWithWhite:0.0 alpha:0.20];
    }
    return [UIColor colorWithWhite:0.0 alpha:0.07];
}

static NSString *AirFormatFallbackLatex(NSString *latex, BOOL isDisplay) {
    if (!latex) return @"";
    return isDisplay
        ? [NSString stringWithFormat:@"$$%@$$", latex]
        : [NSString stringWithFormat:@"$%@$", latex];
}

static void AirApplyDefaultParagraphStyle(NSMutableAttributedString *attr,
                                          NSRange range,
                                          NSParagraphStyle *style) {
    if (!attr || !style || range.length == 0 || range.location + range.length > attr.length) {
        return;
    }
    [attr enumerateAttribute:NSParagraphStyleAttributeName
                     inRange:range
                     options:0
                  usingBlock:^(id val, NSRange subRange, BOOL *stop) {
        (void)stop;
        if (!val) {
            [attr addAttribute:NSParagraphStyleAttributeName value:style range:subRange];
        }
    }];
}

typedef struct {
    size_t spanIndex;
    size_t start;
    size_t end;
    BOOL isDisplay;
} AirMathSpanRange;

static int AirCompareMathSpanRange(const void *a, const void *b) {
    const AirMathSpanRange *ra = (const AirMathSpanRange *)a;
    const AirMathSpanRange *rb = (const AirMathSpanRange *)b;
    if (ra->start < rb->start) return -1;
    if (ra->start > rb->start) return 1;
    return 0;
}

static void AirAppendInlineTextSegment(NSMutableAttributedString *outAttr,
                                       const char *blockText,
                                       size_t segStart,
                                       size_t segEnd,
                                       const air_md_span_t *spans,
                                       size_t spanCount,
                                       UIFont *defaultFont,
                                       UIColor *defaultColor,
                                       UIFont *monoFont,
                                       UIColor *codeBgColor,
                                       UIColor *linkColor,
                                       BOOL isHeading) {
    if (!outAttr || !blockText || segEnd <= segStart) return;
    size_t segBytes = segEnd - segStart;
    NSString *segStr = AirNSStringFromUTF8Bytes(blockText + segStart, segBytes);
    if (segStr.length == 0) return;

    NSUInteger baseOffset = outAttr.length;
    NSMutableDictionary *baseAttrs = [NSMutableDictionary dictionaryWithCapacity:3];
    if (defaultFont) baseAttrs[NSFontAttributeName] = defaultFont;
    if (defaultColor) baseAttrs[NSForegroundColorAttributeName] = defaultColor;

    NSAttributedString *piece = [[NSAttributedString alloc] initWithString:segStr attributes:baseAttrs];
    [outAttr appendAttributedString:piece];

    if (!spans || spanCount == 0) return;

    /* Accumulate overlapping bold/italic traits inside the segment */
    for (size_t i = 0; i < spanCount; i++) {
        const air_md_span_t *sp = &spans[i];
        if ((sp->style & (AIR_MD_STYLE_MATH_INLINE | AIR_MD_STYLE_MATH_DISPLAY)) != 0) continue;
        size_t spStart = sp->offset;
        size_t spEnd = sp->offset + sp->length;
        if (spEnd <= segStart || spStart >= segEnd) continue;

        size_t clStart = (spStart > segStart) ? spStart : segStart;
        size_t clEnd = (spEnd < segEnd) ? spEnd : segEnd;
        if (clEnd <= clStart) continue;

        size_t u16Start = 0;
        size_t u16Len = 0;
        if (!air_utf8_range_to_utf16_range(blockText + segStart, segBytes,
                                           clStart - segStart, clEnd - clStart,
                                           &u16Start, &u16Len)) {
            continue;
        }
        if (u16Start >= segStr.length || u16Len == 0) continue;
        if (u16Start + u16Len > segStr.length) {
            u16Len = segStr.length - u16Start;
        }
        NSRange targetRange = NSMakeRange(baseOffset + u16Start, u16Len);

        if ((sp->style & AIR_MD_STYLE_CODE) != 0) {
            if (monoFont) {
                [outAttr addAttribute:NSFontAttributeName value:monoFont range:targetRange];
            }
            if (codeBgColor) {
                [outAttr addAttribute:NSBackgroundColorAttributeName value:codeBgColor range:targetRange];
            }
        } else if ((sp->style & (AIR_MD_STYLE_BOLD | AIR_MD_STYLE_ITALIC)) != 0) {
            [outAttr enumerateAttribute:NSFontAttributeName
                                inRange:targetRange
                                options:0
                             usingBlock:^(id val, NSRange subRange, BOOL *stop) {
                (void)stop;
                UIFont *curFont = [val isKindOfClass:[UIFont class]] ? (UIFont *)val : defaultFont;
                UIFontDescriptorSymbolicTraits existing = curFont.fontDescriptor.symbolicTraits;
                UIFontDescriptorSymbolicTraits addTraits = existing;
                if ((sp->style & AIR_MD_STYLE_BOLD) != 0 || isHeading) {
                    addTraits |= UIFontDescriptorTraitBold;
                }
                if ((sp->style & AIR_MD_STYLE_ITALIC) != 0) {
                    addTraits |= UIFontDescriptorTraitItalic;
                }
                UIFont *nextFont = AirDeriveFontWithTraits(curFont, addTraits, curFont.pointSize);
                if (nextFont) {
                    [outAttr addAttribute:NSFontAttributeName value:nextFont range:subRange];
                }
            }];
        }

        if ((sp->style & AIR_MD_STYLE_STRIKETHROUGH) != 0) {
            [outAttr addAttribute:NSStrikethroughStyleAttributeName
                            value:@(NSUnderlineStyleSingle)
                            range:targetRange];
        }

        if ((sp->style & AIR_MD_STYLE_LINK) != 0 && sp->url && sp->url[0] != '\0') {
            NSString *urlString = [NSString stringWithUTF8String:sp->url];
            NSURL *url = urlString ? [NSURL URLWithString:urlString] : nil;
            if (url) {
                [outAttr addAttribute:NSLinkAttributeName value:url range:targetRange];
            }
            if (linkColor) {
                [outAttr addAttribute:NSForegroundColorAttributeName value:linkColor range:targetRange];
            }
            [outAttr addAttribute:NSUnderlineStyleAttributeName
                            value:@(NSUnderlineStyleSingle)
                            range:targetRange];
        }
    }
}

@implementation AirMarkdownParser

+ (instancetype)sharedParser {
    static AirMarkdownParser *sInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInstance = [[AirMarkdownParser alloc] init];
    });
    return sInstance;
}

- (AirRichTextContentKind)detectContentKind:(NSString *)rawText {
    if (!rawText || rawText.length == 0) {
        return AIR_RICHTEXT_KIND_PLAIN;
    }
    const char *utf8 = [rawText UTF8String];
    if (!utf8) {
        return AIR_RICHTEXT_KIND_PLAIN;
    }
    return air_richtext_detect_kind(utf8);
}

+ (NSString *)sanitizeHTMLString:(NSString *)rawHTML {
    if (!rawHTML || rawHTML.length == 0) return @"";
    const char *utf8 = [rawHTML UTF8String];
    if (!utf8) return @"";
    char *san = air_richtext_sanitize_html_alloc(utf8);
    if (!san) return @"";
    NSString *result = [NSString stringWithUTF8String:san] ?: @"";
    free(san);
    return result;
}

- (NSAttributedString *)renderInlineText:(const char *)text
                                 textLen:(size_t)textLen
                                   spans:(const air_md_span_t *)spans
                               spanCount:(size_t)spanCount
                             defaultFont:(UIFont *)defaultFont
                            defaultColor:(UIColor *)defaultColor
                                monoFont:(UIFont *)monoFont
                             codeBgColor:(UIColor *)codeBgColor
                               linkColor:(UIColor *)linkColor
                               isHeading:(BOOL)isHeading
                             contextWidth:(CGFloat)availWidth
                         formulaCounter:(NSUInteger *)formulaCounter
                                  stats:(AirMarkdownParseStats *)stats
                   containsDisplayMath:(BOOL *)outHasDisplayMath {
    if (outHasDisplayMath) *outHasDisplayMath = NO;
    NSMutableAttributedString *outAttr = [[NSMutableAttributedString alloc] init];
    if (!text || textLen == 0) return outAttr;

    AirMathSpanRange *mathRanges = NULL;
    size_t mathCount = 0;
    if (spans && spanCount > 0) {
        mathRanges = (AirMathSpanRange *)calloc(spanCount, sizeof(AirMathSpanRange));
        if (mathRanges) {
            for (size_t i = 0; i < spanCount; i++) {
                const air_md_span_t *sp = &spans[i];
                if ((sp->style & (AIR_MD_STYLE_MATH_INLINE | AIR_MD_STYLE_MATH_DISPLAY)) != 0 &&
                    sp->offset <= textLen && sp->length <= textLen - sp->offset) {
                    mathRanges[mathCount].spanIndex = i;
                    mathRanges[mathCount].start = sp->offset;
                    mathRanges[mathCount].end = sp->offset + sp->length;
                    mathRanges[mathCount].isDisplay = ((sp->style & AIR_MD_STYLE_MATH_DISPLAY) != 0);
                    mathCount++;
                }
            }
            if (mathCount > 1) {
                qsort(mathRanges, mathCount, sizeof(AirMathSpanRange), AirCompareMathSpanRange);
            }
        }
    }

    size_t cursor = 0;
    CGFloat mathFontSize = defaultFont ? defaultFont.pointSize : 16.0;
    CGFloat mathMaxWidth = availWidth > 20.0 ? availWidth : (CGFloat)AIR_MATH_DEFAULT_MAX_WIDTH;
    AirMathRenderer *mathRenderer = [AirMathRenderer sharedRenderer];

    for (size_t m = 0; m < mathCount; m++) {
        AirMathSpanRange mr = mathRanges[m];
        if (mr.start < cursor) continue;

        if (mr.start > cursor) {
            AirAppendInlineTextSegment(outAttr, text, cursor, mr.start,
                                       spans, spanCount,
                                       defaultFont, defaultColor,
                                       monoFont, codeBgColor, linkColor, isHeading);
        }

        const air_md_span_t *sp = &spans[mr.spanIndex];
        NSString *latexStr = (sp->latex && sp->latex[0] != '\0')
            ? [NSString stringWithUTF8String:sp->latex]
            : AirNSStringFromUTF8Bytes(text + mr.start, mr.end - mr.start);

        if (mr.isDisplay) {
            if (outHasDisplayMath) *outHasDisplayMath = YES;
            if (stats) stats->displayMathCount++;
        } else {
            if (stats) stats->inlineMathCount++;
        }

        BOOL canRenderMath = (latexStr.length > 0 &&
                              (!formulaCounter || *formulaCounter < AIR_MATH_MAX_FORMULAS_PER_MSG));
        if (formulaCounter) {
            (*formulaCounter)++;
        }

        AirMathLayoutResult *layoutRes = nil;
        if (canRenderMath) {
            AirMathDisplayMode mode = mr.isDisplay ? AIR_MATH_MODE_DISPLAY : AIR_MATH_MODE_INLINE;
            layoutRes = [mathRenderer layoutLatex:latexStr
                                      displayMode:mode
                                         fontSize:mathFontSize
                                        textColor:defaultColor
                                         maxWidth:mathMaxWidth];
        }

        if (mr.isDisplay && outAttr.length > 0) {
            NSString *existingStr = outAttr.string;
            if (![existingStr hasSuffix:@"\n"]) {
                NSMutableDictionary *nlAttrs = [NSMutableDictionary dictionaryWithCapacity:2];
                if (defaultFont) nlAttrs[NSFontAttributeName] = defaultFont;
                if (defaultColor) nlAttrs[NSForegroundColorAttributeName] = defaultColor;
                [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:nlAttrs]];
            }
        }

        NSUInteger attStart = outAttr.length;
        if (layoutRes && layoutRes.succeeded && layoutRes.display) {
            AirMathAttachment *attachment = [AirMathAttachment attachmentWithLayoutResult:layoutRes
                                                                                textColor:defaultColor];
            if (attachment) {
                NSAttributedString *attStr = [NSAttributedString attributedStringWithAttachment:attachment];
                if (attStr) {
                    NSMutableAttributedString *mutableAtt = [attStr mutableCopy];
                    if (defaultFont) {
                        [mutableAtt addAttribute:NSFontAttributeName
                                           value:defaultFont
                                           range:NSMakeRange(0, mutableAtt.length)];
                    }
                    [outAttr appendAttributedString:mutableAtt];
                } else {
                    canRenderMath = NO;
                }
            } else {
                canRenderMath = NO;
            }
        } else {
            canRenderMath = NO;
        }

        if (!canRenderMath) {
            if (stats) stats->mathFallbackCount++;
            NSString *fallbackText = AirFormatFallbackLatex(latexStr, mr.isDisplay);
            NSMutableDictionary *fbAttrs = [NSMutableDictionary dictionaryWithCapacity:2];
            if (defaultFont) fbAttrs[NSFontAttributeName] = defaultFont;
            if (defaultColor) fbAttrs[NSForegroundColorAttributeName] = defaultColor;
            [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:fallbackText attributes:fbAttrs]];
        }

        if (mr.isDisplay) {
            NSMutableParagraphStyle *dispStyle = [[NSMutableParagraphStyle alloc] init];
            dispStyle.alignment = NSTextAlignmentCenter;
            dispStyle.paragraphSpacingBefore = 6.0;
            dispStyle.paragraphSpacing = 6.0;
            NSRange dispRange = NSMakeRange(attStart, outAttr.length - attStart);
            if (dispRange.length > 0) {
                [outAttr addAttribute:NSParagraphStyleAttributeName value:dispStyle range:dispRange];
            }
            size_t nextPos = mr.end;
            while (nextPos < textLen && (text[nextPos] == ' ' || text[nextPos] == '\t')) {
                nextPos++;
            }
            if (nextPos < textLen) {
                if (text[nextPos] != '\n') {
                    NSMutableDictionary *nlAttrs = [NSMutableDictionary dictionaryWithCapacity:2];
                    if (defaultFont) nlAttrs[NSFontAttributeName] = defaultFont;
                    nlAttrs[NSParagraphStyleAttributeName] = dispStyle;
                    [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:nlAttrs]];
                }
                cursor = nextPos;
                continue;
            }
        }

        cursor = mr.end;
    }

    if (cursor < textLen) {
        AirAppendInlineTextSegment(outAttr, text, cursor, textLen,
                                   spans, spanCount,
                                   defaultFont, defaultColor,
                                   monoFont, codeBgColor, linkColor, isHeading);
    }

    free(mathRanges);
    return outAttr;
}

- (NSAttributedString *)renderTableBlock:(const air_md_block_t *)blk
                                baseFont:(UIFont *)baseFont
                               boldFont:(UIFont *)boldFont
                              baseColor:(UIColor *)baseColor
                               monoFont:(UIFont *)monoFont
                            codeBgColor:(UIColor *)codeBgColor
                              linkColor:(UIColor *)linkColor
                           isLightText:(BOOL)isLightText
                         availableWidth:(CGFloat)availWidth
                         formulaCounter:(NSUInteger *)formulaCounter
                                  stats:(AirMarkdownParseStats *)stats {
    NSMutableAttributedString *outAttr = [[NSMutableAttributedString alloc] init];
    if (!blk || blk->table_row_count == 0 || blk->table_col_count == 0) return outAttr;

    size_t colCount = blk->table_col_count;
    size_t rowCount = blk->table_row_count;
    CGFloat maxTableWidth = availWidth > 60.0 ? availWidth : (CGFloat)AIR_MATH_DEFAULT_MAX_WIDTH;
    CGFloat colGap = 10.0;

    /* Render every cell first so we know true natural widths (including math attachments) */
    NSMutableArray *renderedRows = [NSMutableArray arrayWithCapacity:rowCount];
    CGFloat *colWidths = (CGFloat *)calloc(colCount, sizeof(CGFloat));
    if (!colWidths) return outAttr;

    for (size_t r = 0; r < rowCount; r++) {
        const air_md_table_row_t *row = &blk->table_rows[r];
        NSMutableArray *rowCells = [NSMutableArray arrayWithCapacity:colCount];
        UIFont *cellFont = row->is_header ? boldFont : baseFont;

        for (size_t c = 0; c < colCount; c++) {
            NSAttributedString *cellAttr = nil;
            if (c < row->cell_count) {
                const air_md_table_cell_t *cell = &row->cells[c];
                BOOL hasDisp = NO;
                cellAttr = [self renderInlineText:cell->text
                                          textLen:cell->text_len
                                            spans:cell->spans
                                        spanCount:cell->span_count
                                      defaultFont:cellFont
                                     defaultColor:baseColor
                                         monoFont:monoFont
                                      codeBgColor:codeBgColor
                                        linkColor:linkColor
                                        isHeading:row->is_header
                                     contextWidth:(maxTableWidth / (CGFloat)colCount)
                                   formulaCounter:formulaCounter
                                            stats:stats
                              containsDisplayMath:&hasDisp];
            } else {
                cellAttr = [[NSAttributedString alloc] initWithString:@""];
            }
            [rowCells addObject:cellAttr ?: [[NSAttributedString alloc] initWithString:@""]];

            if (cellAttr.length > 0) {
                CGRect bounds = [cellAttr boundingRectWithSize:CGSizeMake(maxTableWidth, 1000.0)
                                                       options:(NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading)
                                                       context:nil];
                CGFloat w = ceil(bounds.size.width) + 2.0;
                if (w > colWidths[c]) colWidths[c] = w;
            }
        }
        [renderedRows addObject:rowCells];
    }

    CGFloat totalTabWidth = 0.0;
    for (size_t c = 0; c < colCount; c++) {
        if (colWidths[c] < 16.0) colWidths[c] = 16.0;
        totalTabWidth += colWidths[c];
        if (c + 1 < colCount) totalTabWidth += colGap;
    }

    BOOL useTabLayout = (colCount <= 5 && totalTabWidth <= maxTableWidth);
    UIColor *sepColor = [baseColor colorWithAlphaComponent:(isLightText ? 0.40 : 0.28)];
    UIFont *smallMono = AirMonospaceFontWithSize(MAX(10.0, baseFont.pointSize - 3.0));

    if (useTabLayout) {
        NSMutableArray *tabStops = [NSMutableArray arrayWithCapacity:colCount];
        CGFloat cursorX = 0.0;
        const air_md_table_row_t *headerRow = &blk->table_rows[0];

        for (size_t c = 1; c < colCount; c++) {
            cursorX += colWidths[c - 1] + colGap;
            air_md_align_t align = (c < headerRow->cell_count) ? headerRow->cells[c].align : AIR_MD_ALIGN_DEFAULT;
            NSTextAlignment tabAlign = NSTextAlignmentLeft;
            CGFloat tabLoc = cursorX;
            if (align == AIR_MD_ALIGN_RIGHT) {
                tabAlign = NSTextAlignmentRight;
                tabLoc = cursorX + colWidths[c];
            } else if (align == AIR_MD_ALIGN_CENTER) {
                tabAlign = NSTextAlignmentCenter;
                tabLoc = cursorX + colWidths[c] * 0.5;
            }
            NSTextTab *tab = [[NSTextTab alloc] initWithTextAlignment:tabAlign location:tabLoc options:@{}];
            if (tab) [tabStops addObject:tab];
        }

        CGFloat bodyMinLineHeight = ceil(baseFont.lineHeight + 2.0);
        CGFloat bodyLineSpacing = 3.0;
        NSMutableParagraphStyle *rowStyle = [[NSMutableParagraphStyle alloc] init];
        rowStyle.tabStops = tabStops;
        rowStyle.minimumLineHeight = bodyMinLineHeight;
        rowStyle.lineSpacing = bodyLineSpacing;
        rowStyle.paragraphSpacing = 3.0;

        for (size_t r = 0; r < rowCount; r++) {
            if (r > 0) {
                [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                                                attributes:@{
                                                                                    NSFontAttributeName: baseFont,
                                                                                    NSParagraphStyleAttributeName: rowStyle
                                                                                }]];
            }
            NSUInteger rowStart = outAttr.length;
            NSArray *rowCells = renderedRows[r];
            for (size_t c = 0; c < colCount; c++) {
                if (c > 0) {
                    [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@"\t"
                                                                                    attributes:@{NSFontAttributeName: baseFont}]];
                }
                [outAttr appendAttributedString:rowCells[c]];
            }
            [outAttr addAttribute:NSParagraphStyleAttributeName
                            value:rowStyle
                            range:NSMakeRange(rowStart, outAttr.length - rowStart)];

            if (blk->table_rows[r].is_header && r + 1 < rowCount) {
                NSAttributedString *div = [[NSAttributedString alloc] initWithString:@"\n────────────────────"
                                                                          attributes:@{
                                                                              NSFontAttributeName: smallMono,
                                                                              NSForegroundColorAttributeName: sepColor,
                                                                              NSParagraphStyleAttributeName: rowStyle
                                                                          }];
                [outAttr appendAttributedString:div];
            }
        }
    } else {
        /* Multi-line readable layout for wide tables (never rasterized) */
        NSArray *headerCells = (rowCount > 0 && blk->table_rows[0].is_header) ? renderedRows[0] : nil;
        size_t startRow = headerCells ? 1 : 0;
        if (startRow >= rowCount) startRow = 0;

        CGFloat bodyMinLineHeight = ceil(baseFont.lineHeight + 2.0);
        CGFloat bodyLineSpacing = 3.0;
        NSMutableParagraphStyle *cardStyle = [[NSMutableParagraphStyle alloc] init];
        cardStyle.firstLineHeadIndent = 6.0;
        cardStyle.headIndent = 14.0;
        cardStyle.minimumLineHeight = bodyMinLineHeight;
        cardStyle.lineSpacing = bodyLineSpacing;
        cardStyle.paragraphSpacing = 2.0;

        for (size_t r = startRow; r < rowCount; r++) {
            if (r > startRow) {
                NSAttributedString *div = [[NSAttributedString alloc] initWithString:@"\n──────────\n"
                                                                          attributes:@{
                                                                              NSFontAttributeName: smallMono,
                                                                              NSForegroundColorAttributeName: sepColor,
                                                                              NSParagraphStyleAttributeName: cardStyle
                                                                          }];
                [outAttr appendAttributedString:div];
            }
            NSArray *rowCells = renderedRows[r];
            for (size_t c = 0; c < colCount; c++) {
                if (c > 0) {
                    [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                                                    attributes:@{
                                                                                        NSFontAttributeName: baseFont,
                                                                                        NSParagraphStyleAttributeName: cardStyle
                                                                                    }]];
                }
                NSUInteger lineStart = outAttr.length;
                if (headerCells && r > 0 && c < headerCells.count && [(NSAttributedString *)headerCells[c] length] > 0) {
                    [outAttr appendAttributedString:headerCells[c]];
                    [outAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@": "
                                                                                    attributes:@{
                                                                                        NSFontAttributeName: boldFont,
                                                                                        NSForegroundColorAttributeName: baseColor
                                                                                    }]];
                }
                [outAttr appendAttributedString:rowCells[c]];
                [outAttr addAttribute:NSParagraphStyleAttributeName
                                value:cardStyle
                                range:NSMakeRange(lineStart, outAttr.length - lineStart)];
            }
        }
    }

    free(colWidths);
    return outAttr;
}

- (NSAttributedString *)attributedStringFromMarkdown:(NSString *)rawText
                                             context:(AirRichTextRenderContext *)context
                                               stats:(AirMarkdownParseStats *)outStats {
    if (outStats) {
        memset(outStats, 0, sizeof(*outStats));
    }

    /* Strict early bypass for empty input or protected config conversations (before any cache call) */
    if (!rawText || rawText.length == 0) {
        if (outStats) outStats->usedFastPath = YES;
        return nil;
    }
    if (context && ([context isProtectedConfigConversation] || context.disableRichText)) {
        if (outStats) outStats->usedFastPath = YES;
        return nil;
    }
    if (context && AirRichTextIsDeepSeekAccount(context.chatIdentifier) &&
        AirRichTextTextIsPureJSONObject(rawText)) {
        if (outStats) outStats->usedFastPath = YES;
        return nil;
    }

    const char *utf8 = [rawText UTF8String];
    if (!utf8) {
        if (outStats) outStats->usedFastPath = YES;
        return nil;
    }
    size_t utf8Len = strlen(utf8);
    if (utf8Len == 0 || utf8Len > AIR_RICHTEXT_MAX_INPUT_BYTES) {
        if (outStats) outStats->usedFastPath = YES;
        return nil;
    }

    AirRichTextContentKind kind = air_richtext_detect_kind(utf8);
    if (kind == AIR_RICHTEXT_KIND_PLAIN || kind == AIR_RICHTEXT_KIND_HTML) {
        if (outStats) outStats->usedFastPath = YES;
        return nil;
    }

    BOOL allowDiskCache = !AirRichTextTextIsPureJSONObject(rawText);
    AirRichTextCache *cache = [AirRichTextCache sharedCache];
    NSString *mdCacheKey = [cache markdownCacheKeyForText:rawText];
    AirParsedMarkdownDoc *parsedObj = mdCacheKey ? (AirParsedMarkdownDoc *)[cache markdownIntermediateForKey:mdCacheKey] : nil;

    if (!parsedObj || ![parsedObj isKindOfClass:[AirParsedMarkdownDoc class]]) {
        air_md_doc_t rawDoc;
        memset(&rawDoc, 0, sizeof(rawDoc));
        BOOL loadedFromDisk = NO;

        if (allowDiskCache && mdCacheKey) {
            NSData *diskData = [cache diskMarkdownDataForKey:mdCacheKey];
            if (diskData.length > 0 &&
                air_md_doc_deserialize((const uint8_t *)diskData.bytes, diskData.length, &rawDoc)) {
                loadedFromDisk = YES;
            }
        }

        if (!loadedFromDisk) {
            if (!air_md_parse(utf8, &rawDoc)) {
                if (outStats) outStats->usedFastPath = YES;
                return nil;
            }
        }
        if (rawDoc.used_fast_path || rawDoc.block_count == 0) {
            air_md_doc_free(&rawDoc);
            if (outStats) outStats->usedFastPath = YES;
            return nil;
        }

        if (!loadedFromDisk && allowDiskCache && mdCacheKey) {
            uint8_t *serBuf = NULL;
            size_t serLen = 0;
            if (air_md_doc_serialize(&rawDoc, &serBuf, &serLen) && serBuf && serLen > 0) {
                NSData *serData = [NSData dataWithBytesNoCopy:serBuf length:serLen freeWhenDone:YES];
                [cache setDiskMarkdownData:serData forKey:mdCacheKey];
            } else {
                free(serBuf);
            }
        }

        parsedObj = [[AirParsedMarkdownDoc alloc] initWithDoc:&rawDoc];
        if (mdCacheKey && parsedObj) {
            NSUInteger cost = (NSUInteger)(utf8Len + parsedObj->_doc.block_count * 64u);
            [cache setMarkdownIntermediate:parsedObj forKey:mdCacheKey cost:cost];
        }
    }

    const air_md_doc_t *doc = &parsedObj->_doc;

    UIFont *baseFont = (context && context.baseFont) ? context.baseFont : [UIFont systemFontOfSize:16.0];
    UIColor *baseColor = (context && context.baseTextColor)
        ? context.baseTextColor
        : ((context && context.isOutgoing) ? [UIColor whiteColor] : [UIColor darkTextColor]);
    BOOL isLightText = context ? context.isLightText : AirRichTextColorIsLight(baseColor, NO);
    CGFloat availWidth = (context && context.availableWidth > 20.0) ? context.availableWidth : (CGFloat)AIR_MATH_DEFAULT_MAX_WIDTH;

    UIFont *boldFont = AirDeriveFontWithTraits(baseFont, UIFontDescriptorTraitBold, baseFont.pointSize);
    UIFont *monoFont = AirMonospaceFontWithSize(MAX(11.0, baseFont.pointSize - 1.5));
    UIFont *codeBlockFont = AirMonospaceFontWithSize(MAX(10.5, baseFont.pointSize - 2.0));
    UIColor *codeBgColor = AirEffectiveCodeBackgroundColor(isLightText);
    UIColor *linkColor = AirEffectiveLinkColor(isLightText);
    UIColor *quoteColor = [baseColor colorWithAlphaComponent:0.92];
    UIColor *quoteBarColor = [baseColor colorWithAlphaComponent:(isLightText ? 0.65 : 0.45)];
    UIColor *hrColor = [baseColor colorWithAlphaComponent:(isLightText ? 0.45 : 0.30)];

    CGFloat bodyMinLineHeight = ceil(baseFont.lineHeight + 2.0);
    CGFloat bodyLineSpacing = 3.0;

    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] init];
    AirMarkdownParseStats localStats;
    memset(&localStats, 0, sizeof(localStats));
    localStats.blockCount = (NSUInteger)doc->block_count;
    localStats.headingCount = (NSUInteger)doc->heading_count;
    localStats.codeBlockCount = (NSUInteger)doc->code_block_count;
    localStats.tableCount = (NSUInteger)doc->table_count;
    localStats.linkCount = (NSUInteger)doc->link_count;

    NSUInteger formulaCounter = 0;

    for (size_t i = 0; i < doc->block_count; i++) {
        const air_md_block_t *blk = &doc->blocks[i];
        NSUInteger blockStart = result.length;
        UIFont *blockSepFont = baseFont;
        NSParagraphStyle *blockSepStyle = nil;

        switch (blk->type) {
            case AIR_MD_BLOCK_HEADING: {
                static const CGFloat kHeadingScales[6] = { 1.25, 1.22, 1.14, 1.08, 1.04, 1.00 };
                int lvl = (blk->level >= 1 && blk->level <= 6) ? blk->level : 1;
                CGFloat hSize = round(baseFont.pointSize * kHeadingScales[lvl - 1]);
                UIFont *hFont = AirDeriveFontWithTraits(baseFont, UIFontDescriptorTraitBold, hSize);
                UIColor *hColor = (lvl == 6) ? [baseColor colorWithAlphaComponent:0.85] : baseColor;
                UIFont *hMono = AirMonospaceFontWithSize(MAX(11.0, hSize - 1.5));

                BOOL hasDisp = NO;
                NSAttributedString *body = [self renderInlineText:blk->text
                                                          textLen:blk->text_len
                                                            spans:blk->spans
                                                        spanCount:blk->span_count
                                                      defaultFont:hFont
                                                     defaultColor:hColor
                                                         monoFont:hMono
                                                      codeBgColor:codeBgColor
                                                        linkColor:linkColor
                                                        isHeading:YES
                                                     contextWidth:availWidth
                                                   formulaCounter:&formulaCounter
                                                            stats:&localStats
                                              containsDisplayMath:&hasDisp];
                [result appendAttributedString:body];

                NSMutableParagraphStyle *pStyle = [[NSMutableParagraphStyle alloc] init];
                pStyle.minimumLineHeight = ceil(hFont.lineHeight + 1.0);
                pStyle.paragraphSpacingBefore = (i == 0) ? 0.0 : 4.0;
                pStyle.paragraphSpacing = 5.0;
                if (blk->quote_depth > 0) {
                    pStyle.firstLineHeadIndent = (CGFloat)(blk->quote_depth * 10);
                    pStyle.headIndent = (CGFloat)(blk->quote_depth * 10);
                }
                NSRange br = NSMakeRange(blockStart, result.length - blockStart);
                AirApplyDefaultParagraphStyle(result, br, pStyle);
                blockSepFont = hFont;
                blockSepStyle = pStyle;
                (void)hasDisp;
                break;
            }

            case AIR_MD_BLOCK_CODE: {
                NSString *codeStr = AirNSStringFromUTF8Bytes(blk->text, blk->text_len);
                if (codeStr.length == 0) codeStr = @" ";
                NSString *upperLang = @"";
                if (blk->code_lang && blk->code_lang[0] != '\0') {
                    NSString *rawLang = [NSString stringWithUTF8String:blk->code_lang];
                    if (rawLang) {
                        rawLang = [rawLang stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        if (rawLang.length > 24) {
                            rawLang = [rawLang substringToIndex:24];
                        }
                        if (rawLang.length > 0) {
                            upperLang = [rawLang uppercaseString];
                        }
                    }
                }

                UIFont *spacerFont = [UIFont systemFontOfSize:10.0];
                NSMutableParagraphStyle *spacerStyle = [[NSMutableParagraphStyle alloc] init];
                spacerStyle.minimumLineHeight = 10.0;
                spacerStyle.maximumLineHeight = 10.0;
                spacerStyle.lineSpacing = 0.0;
                spacerStyle.paragraphSpacingBefore = 0.0;
                spacerStyle.paragraphSpacing = 0.0;
                NSDictionary *spacerAttrs = @{
                    NSFontAttributeName: spacerFont,
                    NSParagraphStyleAttributeName: spacerStyle
                };

                /* Explicit 10pt blank spacer line above code card (never relies on paragraphSpacingBefore) */
                if (i > 0) {
                    [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:spacerAttrs]];
                }

                NSMutableParagraphStyle *cStyle = [[NSMutableParagraphStyle alloc] init];
                cStyle.firstLineHeadIndent = 10.0;
                cStyle.headIndent = 10.0;
                cStyle.tailIndent = -10.0;
                cStyle.lineSpacing = 2.0;
                cStyle.minimumLineHeight = 0.0;
                cStyle.paragraphSpacingBefore = 0.0;
                cStyle.paragraphSpacing = 0.0;

                NSDictionary *cardMeta = @{
                    @"lang": upperLang,
                    @"isLightText": @(isLightText)
                };
                NSDictionary *cAttrs = @{
                    NSFontAttributeName: codeBlockFont,
                    NSForegroundColorAttributeName: baseColor,
                    NSParagraphStyleAttributeName: cStyle,
                    kAirRichTextCodeBlockAttributeName: cardMeta
                };
                [result appendAttributedString:[[NSAttributedString alloc] initWithString:codeStr attributes:cAttrs]];

                /* Terminate code block line without card attribute, then append guaranteed 10pt spacer line */
                [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                                               attributes:@{
                                                                                   NSFontAttributeName: codeBlockFont,
                                                                                   NSParagraphStyleAttributeName: cStyle
                                                                               }]];
                NSString *trailingSpacer = (i + 1 < doc->block_count) ? @"\u200B\n" : @"\u200B";
                [result appendAttributedString:[[NSAttributedString alloc] initWithString:trailingSpacer attributes:spacerAttrs]];
                blockSepFont = nil;
                blockSepStyle = nil;
                break;
            }

            case AIR_MD_BLOCK_QUOTE: {
                int depth = blk->quote_depth > 0 ? blk->quote_depth : (blk->level > 0 ? blk->level : 1);
                NSMutableString *bars = [NSMutableString stringWithCapacity:(NSUInteger)(depth * 2)];
                for (int d = 0; d < depth; d++) {
                    [bars appendString:@"┃ "];
                }
                [result appendAttributedString:[[NSAttributedString alloc] initWithString:bars
                                                                              attributes:@{
                                                                                  NSFontAttributeName: boldFont,
                                                                                  NSForegroundColorAttributeName: quoteBarColor
                                                                              }]];
                CGFloat indent = (CGFloat)(depth * 14.0);
                BOOL hasDisp = NO;
                NSAttributedString *body = [self renderInlineText:blk->text
                                                          textLen:blk->text_len
                                                            spans:blk->spans
                                                        spanCount:blk->span_count
                                                      defaultFont:baseFont
                                                     defaultColor:quoteColor
                                                         monoFont:monoFont
                                                      codeBgColor:codeBgColor
                                                        linkColor:linkColor
                                                        isHeading:NO
                                                     contextWidth:MAX(40.0, availWidth - indent)
                                                   formulaCounter:&formulaCounter
                                                            stats:&localStats
                                              containsDisplayMath:&hasDisp];
                [result appendAttributedString:body];

                NSMutableParagraphStyle *qStyle = [[NSMutableParagraphStyle alloc] init];
                qStyle.firstLineHeadIndent = (CGFloat)((depth - 1) * 10.0 + 2.0);
                qStyle.headIndent = indent;
                qStyle.minimumLineHeight = bodyMinLineHeight;
                qStyle.lineSpacing = bodyLineSpacing;
                qStyle.paragraphSpacing = 3.0;
                NSRange br = NSMakeRange(blockStart, result.length - blockStart);
                AirApplyDefaultParagraphStyle(result, br, qStyle);
                blockSepFont = baseFont;
                blockSepStyle = qStyle;
                (void)hasDisp;
                break;
            }

            case AIR_MD_BLOCK_LIST_ITEM: {
                int ldepth = blk->list_depth > 0 ? blk->list_depth : 1;
                CGFloat baseIndent = (CGFloat)((ldepth - 1) * 14.0 + blk->quote_depth * 10.0);
                NSString *prefix = @"";
                if (!blk->list_continuation) {
                    if (blk->is_task) {
                        prefix = blk->task_checked ? @"☑ " : @"☐ ";
                    } else if (blk->list_ordered) {
                        prefix = [NSString stringWithFormat:@"%u. ", blk->list_index];
                    } else {
                        prefix = (ldepth == 1) ? @"• " : ((ldepth == 2) ? @"◦ " : @"▪ ");
                    }
                }
                CGFloat prefixWidth = 0.0;
                if (prefix.length > 0) {
                    NSAttributedString *prefAttr = [[NSAttributedString alloc] initWithString:prefix
                                                                                   attributes:@{
                                                                                       NSFontAttributeName: baseFont,
                                                                                       NSForegroundColorAttributeName: baseColor
                                                                                   }];
                    prefixWidth = ceil([prefAttr size].width);
                    [result appendAttributedString:prefAttr];
                }
                CGFloat headIndent = baseIndent + (prefixWidth > 0.0 ? prefixWidth : 14.0);
                BOOL hasDisp = NO;
                NSAttributedString *body = [self renderInlineText:blk->text
                                                          textLen:blk->text_len
                                                            spans:blk->spans
                                                        spanCount:blk->span_count
                                                      defaultFont:baseFont
                                                     defaultColor:baseColor
                                                         monoFont:monoFont
                                                      codeBgColor:codeBgColor
                                                        linkColor:linkColor
                                                        isHeading:NO
                                                     contextWidth:MAX(40.0, availWidth - headIndent)
                                                   formulaCounter:&formulaCounter
                                                            stats:&localStats
                                              containsDisplayMath:&hasDisp];
                [result appendAttributedString:body];

                NSMutableParagraphStyle *lStyle = [[NSMutableParagraphStyle alloc] init];
                lStyle.firstLineHeadIndent = blk->list_continuation ? headIndent : baseIndent;
                lStyle.headIndent = headIndent;
                lStyle.minimumLineHeight = bodyMinLineHeight;
                lStyle.lineSpacing = bodyLineSpacing;
                lStyle.paragraphSpacing = 2.0;
                NSRange br = NSMakeRange(blockStart, result.length - blockStart);
                AirApplyDefaultParagraphStyle(result, br, lStyle);
                blockSepFont = baseFont;
                blockSepStyle = lStyle;
                (void)hasDisp;
                break;
            }

            case AIR_MD_BLOCK_HR: {
                UIFont *hrFont = AirMonospaceFontWithSize(MAX(10.0, baseFont.pointSize - 3.0));
                NSMutableParagraphStyle *hrStyle = [[NSMutableParagraphStyle alloc] init];
                hrStyle.paragraphSpacingBefore = 3.0;
                hrStyle.paragraphSpacing = 3.0;
                NSAttributedString *hr = [[NSAttributedString alloc] initWithString:@"────────────────────"
                                                                         attributes:@{
                                                                             NSFontAttributeName: hrFont,
                                                                             NSForegroundColorAttributeName: hrColor,
                                                                             NSParagraphStyleAttributeName: hrStyle
                                                                         }];
                [result appendAttributedString:hr];
                blockSepFont = hrFont;
                blockSepStyle = hrStyle;
                break;
            }

            case AIR_MD_BLOCK_TABLE: {
                NSAttributedString *tblAttr = [self renderTableBlock:blk
                                                            baseFont:baseFont
                                                            boldFont:boldFont
                                                           baseColor:baseColor
                                                            monoFont:monoFont
                                                         codeBgColor:codeBgColor
                                                           linkColor:linkColor
                                                         isLightText:isLightText
                                                      availableWidth:availWidth
                                                      formulaCounter:&formulaCounter
                                                               stats:&localStats];
                [result appendAttributedString:tblAttr];
                NSMutableParagraphStyle *tStyle = [[NSMutableParagraphStyle alloc] init];
                tStyle.minimumLineHeight = bodyMinLineHeight;
                tStyle.lineSpacing = bodyLineSpacing;
                tStyle.paragraphSpacing = 3.0;
                blockSepFont = baseFont;
                blockSepStyle = tStyle;
                break;
            }

            case AIR_MD_BLOCK_PARAGRAPH:
            default: {
                BOOL hasDisp = NO;
                NSAttributedString *body = [self renderInlineText:blk->text
                                                          textLen:blk->text_len
                                                            spans:blk->spans
                                                        spanCount:blk->span_count
                                                      defaultFont:baseFont
                                                     defaultColor:baseColor
                                                         monoFont:monoFont
                                                      codeBgColor:codeBgColor
                                                        linkColor:linkColor
                                                        isHeading:NO
                                                     contextWidth:availWidth
                                                   formulaCounter:&formulaCounter
                                                            stats:&localStats
                                              containsDisplayMath:&hasDisp];
                [result appendAttributedString:body];

                NSMutableParagraphStyle *pStyle = [[NSMutableParagraphStyle alloc] init];
                pStyle.minimumLineHeight = bodyMinLineHeight;
                pStyle.lineSpacing = bodyLineSpacing;
                pStyle.paragraphSpacing = (i + 1 < doc->block_count) ? 4.0 : 0.0;
                NSRange br = NSMakeRange(blockStart, result.length - blockStart);
                AirApplyDefaultParagraphStyle(result, br, pStyle);
                blockSepFont = baseFont;
                blockSepStyle = pStyle;
                (void)hasDisp;
                break;
            }
        }

        if (i + 1 < doc->block_count && (blockSepFont || blockSepStyle)) {
            NSMutableDictionary *sepAttrs = [NSMutableDictionary dictionaryWithCapacity:2];
            if (blockSepFont) sepAttrs[NSFontAttributeName] = blockSepFont;
            if (blockSepStyle) sepAttrs[NSParagraphStyleAttributeName] = blockSepStyle;
            [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:sepAttrs]];
        }
    }

    if (outStats) {
        *outStats = localStats;
    }

    AirRichTextDiagLog(AIR_LOG_TAG_MARKDOWN,
                       @"blocks=%lu headings=%lu code=%lu tables=%lu links=%lu fastPath=%d",
                       (unsigned long)localStats.blockCount,
                       (unsigned long)localStats.headingCount,
                       (unsigned long)localStats.codeBlockCount,
                       (unsigned long)localStats.tableCount,
                       (unsigned long)localStats.linkCount,
                       localStats.usedFastPath ? 1 : 0);

    if (localStats.inlineMathCount > 0 || localStats.displayMathCount > 0 || localStats.mathFallbackCount > 0) {
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_PARSER,
                           @"inline=%lu display=%lu fallback=%lu",
                           (unsigned long)localStats.inlineMathCount,
                           (unsigned long)localStats.displayMathCount,
                           (unsigned long)localStats.mathFallbackCount);
    }

    return result.length > 0 ? result : nil;
}

@end

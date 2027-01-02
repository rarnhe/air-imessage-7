#ifndef AIRIMESSAGE7_MATH_ATTACHMENT_H
#define AIRIMESSAGE7_MATH_ATTACHMENT_H

#import "AirMathRenderer.h"

/*
 * Strictly bitmap-free NSTextAttachment subclass for vector math formulas.
 *
 * Contract:
 * - imageForBounds:textContainer:characterIndex: ALWAYS returns nil.
 * - attachmentBoundsForTextContainer:proposedLineFragment:glyphPosition:characterIndex:
 *   returns CGRectMake(0, -descent, width, ascent + descent) using scaled metrics.
 * - Actual vector glyphs are drawn directly into CGContext by AirMathDrawing.
 */
@interface AirMathAttachment : NSTextAttachment

@property (nonatomic, readonly, strong) AirMathLayoutResult *layoutResult;
@property (nonatomic, readonly, strong) MTMathListDisplay *mathDisplay;
@property (nonatomic, readonly, copy) NSString *sourceLatex;
@property (nonatomic, readonly) AirMathDisplayMode displayMode;
@property (nonatomic, readonly) CGFloat mathWidth;
@property (nonatomic, readonly) CGFloat mathAscent;
@property (nonatomic, readonly) CGFloat mathDescent;
@property (nonatomic, readonly) CGFloat mathHeight;
@property (nonatomic, readonly) CGFloat mathScale;
@property (nonatomic, readonly, strong) UIColor *textColor;

+ (instancetype)attachmentWithLayoutResult:(AirMathLayoutResult *)result
                                 textColor:(UIColor *)textColor;

- (instancetype)initWithLayoutResult:(AirMathLayoutResult *)result
                           textColor:(UIColor *)textColor;

/* Returns copy-friendly LaTeX text (e.g. $...$ or $$...$$) without U+FFFC */
- (NSString *)copyableLatexRepresentation;

/* Expands AirMathAttachment placeholders into source LaTeX while preserving all other text */
+ (NSString *)plainTextByExpandingMathAttachmentsInAttributedString:(NSAttributedString *)attributedString;

@end

#endif /* AIRIMESSAGE7_MATH_ATTACHMENT_H */

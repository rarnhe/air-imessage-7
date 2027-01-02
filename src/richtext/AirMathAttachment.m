#import "AirMathAttachment.h"
#include <math.h>

@implementation AirMathAttachment

+ (instancetype)attachmentWithLayoutResult:(AirMathLayoutResult *)result
                                 textColor:(UIColor *)textColor {
    return [[self alloc] initWithLayoutResult:result textColor:textColor];
}

- (instancetype)initWithLayoutResult:(AirMathLayoutResult *)result
                           textColor:(UIColor *)textColor {
    self = [super initWithData:nil ofType:nil];
    if (!self) {
        return nil;
    }

    _layoutResult = result;
    _mathDisplay = (result && result.succeeded) ? result.display : nil;
    _sourceLatex = (result && result.sourceLatex) ? [result.sourceLatex copy] : @"";
    _displayMode = result ? result.displayMode : AIR_MATH_MODE_INLINE;

    CGFloat w = (result && isfinite(result.width) && result.width > 0.0) ? result.width : 0.0;
    CGFloat a = (result && isfinite(result.ascent) && result.ascent >= 0.0) ? result.ascent : 0.0;
    CGFloat d = (result && isfinite(result.descent) && result.descent >= 0.0) ? result.descent : 0.0;
    CGFloat h = (result && isfinite(result.height) && result.height > 0.0) ? result.height : (a + d);
    CGFloat s = (result && isfinite(result.scale) && result.scale > 0.0 && result.scale <= 1.0)
        ? result.scale
        : 1.0;

    _mathWidth = w;
    _mathAscent = a;
    _mathDescent = d;
    _mathHeight = h;
    _mathScale = s;
    _textColor = textColor;

    if (w > 0.0 && (a + d) > 0.0) {
        self.bounds = CGRectMake(0.0, -d, w, a + d);
    } else {
        self.bounds = CGRectZero;
    }

    AirRichTextDiagLog(AIR_LOG_TAG_MATH_ATTACHMENT,
                       @"init mode=%d width=%.2f ascent=%.2f descent=%.2f height=%.2f scale=%.3f hasDisplay=%d",
                       (int)_displayMode,
                       (double)_mathWidth,
                       (double)_mathAscent,
                       (double)_mathDescent,
                       (double)_mathHeight,
                       (double)_mathScale,
                       (_mathDisplay != nil) ? 1 : 0);

    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (!self) {
        return nil;
    }
    _sourceLatex = [[coder decodeObjectForKey:@"AirMathSourceLatex"] copy] ?: @"";
    _displayMode = (AirMathDisplayMode)[coder decodeIntegerForKey:@"AirMathDisplayMode"];
    _mathWidth = (CGFloat)[coder decodeDoubleForKey:@"AirMathWidth"];
    _mathAscent = (CGFloat)[coder decodeDoubleForKey:@"AirMathAscent"];
    _mathDescent = (CGFloat)[coder decodeDoubleForKey:@"AirMathDescent"];
    _mathHeight = (CGFloat)[coder decodeDoubleForKey:@"AirMathHeight"];
    _mathScale = (CGFloat)[coder decodeDoubleForKey:@"AirMathScale"];
    if (!isfinite(_mathScale) || _mathScale <= 0.0 || _mathScale > 1.0) {
        _mathScale = 1.0;
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [super encodeWithCoder:coder];
    if (_sourceLatex) {
        [coder encodeObject:_sourceLatex forKey:@"AirMathSourceLatex"];
    }
    [coder encodeInteger:(NSInteger)_displayMode forKey:@"AirMathDisplayMode"];
    [coder encodeDouble:(double)_mathWidth forKey:@"AirMathWidth"];
    [coder encodeDouble:(double)_mathAscent forKey:@"AirMathAscent"];
    [coder encodeDouble:(double)_mathDescent forKey:@"AirMathDescent"];
    [coder encodeDouble:(double)_mathHeight forKey:@"AirMathHeight"];
    [coder encodeDouble:(double)_mathScale forKey:@"AirMathScale"];
}

- (UIImage *)imageForBounds:(CGRect)imageBounds
              textContainer:(NSTextContainer *)textContainer
             characterIndex:(NSUInteger)charIndex {
    (void)imageBounds;
    (void)textContainer;
    (void)charIndex;
    return nil;
}

- (CGRect)attachmentBoundsForTextContainer:(NSTextContainer *)textContainer
                      proposedLineFragment:(CGRect)lineFrag
                             glyphPosition:(CGPoint)position
                            characterIndex:(NSUInteger)charIndex {
    (void)textContainer;
    (void)lineFrag;
    (void)position;
    (void)charIndex;

    if (!isfinite(_mathWidth) || !isfinite(_mathAscent) || !isfinite(_mathDescent) ||
        _mathWidth <= 0.0 || _mathAscent < 0.0 || _mathDescent < 0.0 ||
        (_mathAscent + _mathDescent) <= 0.0) {
        return CGRectZero;
    }

    return CGRectMake(0.0, -_mathDescent, _mathWidth, _mathAscent + _mathDescent);
}

- (NSString *)copyableLatexRepresentation {
    if (!_sourceLatex || _sourceLatex.length == 0) {
        return @"";
    }
    if (_displayMode == AIR_MATH_MODE_DISPLAY) {
        return [NSString stringWithFormat:@"$$%@$$", _sourceLatex];
    }
    return [NSString stringWithFormat:@"$%@$", _sourceLatex];
}

+ (NSString *)plainTextByExpandingMathAttachmentsInAttributedString:(NSAttributedString *)attributedString {
    if (![attributedString isKindOfClass:[NSAttributedString class]] || attributedString.length == 0) {
        return [attributedString isKindOfClass:[NSAttributedString class]] ? (attributedString.string ?: @"") : @"";
    }

    NSString *raw = attributedString.string ?: @"";
    NSMutableString *expanded = [NSMutableString stringWithCapacity:raw.length];
    NSRange fullRange = NSMakeRange(0, attributedString.length);

    [attributedString enumerateAttribute:NSAttachmentAttributeName
                                 inRange:fullRange
                                 options:0
                              usingBlock:^(id value, NSRange range, BOOL *stop) {
        (void)stop;
        if ([value isKindOfClass:[AirMathAttachment class]]) {
            NSString *latex = [(AirMathAttachment *)value copyableLatexRepresentation] ?: @"";
            NSUInteger end = NSMaxRange(range);
            for (NSUInteger idx = range.location; idx < end; idx++) {
                unichar ch = [raw characterAtIndex:idx];
                if (ch == (unichar)NSAttachmentCharacter) {
                    [expanded appendString:latex];
                } else {
                    [expanded appendString:[raw substringWithRange:NSMakeRange(idx, 1)]];
                }
            }
        } else {
            [expanded appendString:[raw substringWithRange:range]];
        }
    }];

    return expanded;
}

@end

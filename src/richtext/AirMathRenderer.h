#ifndef AIRIMESSAGE7_MATH_RENDERER_H
#define AIRIMESSAGE7_MATH_RENDERER_H

#import "AirRichTextTypes.h"

@class MTMathListDisplay;

/*
 * Immutable vector math layout result.
 * Callers MUST NOT mutate display.position on shared/cached instances;
 * AirMathDrawing translates the CGContext instead.
 */
@interface AirMathLayoutResult : NSObject

@property (nonatomic, readonly, copy) NSString *sourceLatex;
@property (nonatomic, readonly) AirMathDisplayMode displayMode;
@property (nonatomic, readonly) CGFloat fontSize;
@property (nonatomic, readonly) CGFloat maxWidth;
@property (nonatomic, readonly) CGFloat width;
@property (nonatomic, readonly) CGFloat ascent;
@property (nonatomic, readonly) CGFloat descent;
@property (nonatomic, readonly) CGFloat height;
@property (nonatomic, readonly) CGFloat baselineOffset;
@property (nonatomic, readonly) CGFloat scale;
@property (nonatomic, readonly) BOOL succeeded;
@property (nonatomic, readonly) AirMathFallbackReason fallbackReason;
@property (nonatomic, readonly, strong) MTMathListDisplay *display;
@property (nonatomic, readonly) AirMathMetrics metrics;

- (instancetype)initWithSourceLatex:(NSString *)sourceLatex
                        displayMode:(AirMathDisplayMode)displayMode
                           fontSize:(CGFloat)fontSize
                           maxWidth:(CGFloat)maxWidth
                            metrics:(AirMathMetrics)metrics
                            display:(MTMathListDisplay *)display;

+ (instancetype)fallbackResultForLatex:(NSString *)sourceLatex
                           displayMode:(AirMathDisplayMode)displayMode
                                reason:(AirMathFallbackReason)reason;

@end

@interface AirMathRenderer : NSObject

+ (instancetype)sharedRenderer;

/*
 * Loads OpenType math font and metrics plist from AIR_MATH_FONTS_DIR
 * (/var/mobile/Library/AirImessage7/fonts/) inside MobileSMS only.
 */
- (BOOL)prepareFontResourcesIfNeeded;
- (BOOL)isFontAvailable;
- (NSString *)loadedFontPath;

/*
 * Vector-only LaTeX layout pipeline:
 * LaTeX -> MTMathListBuilder -> MTMathList -> MTTypesetter -> MTMathListDisplay.
 * Applies complexity guards, proportional width scaling, and cache lookup.
 * Thread-safe; returns a fallback result on unsupported syntax or invalid metrics.
 */
- (AirMathLayoutResult *)layoutLatex:(NSString *)latex
                         displayMode:(AirMathDisplayMode)displayMode
                            fontSize:(CGFloat)fontSize
                           textColor:(UIColor *)textColor
                            maxWidth:(CGFloat)maxWidth;

- (void)resetCaches;

@end

#endif /* AIRIMESSAGE7_MATH_RENDERER_H */

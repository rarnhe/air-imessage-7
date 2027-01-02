#import "AirMathRenderer.h"
#import "AirRichTextCache.h"
#import "air_math_layout_core.h"

#import "MTFont.h"
#import "MTFontManager.h"
#import "MTMathList.h"
#import "MTMathListBuilder.h"
#import "MTMathListDisplay.h"
#import "MTTypesetter.h"

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define AIR_MATH_SIZED_FONT_CACHE_CAP 16U

static BOOL AirIsMobileSMSProcess(void) {
    static BOOL sChecked = NO;
    static BOOL sIsMobileSMS = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *prog = getprogname();
        if (prog && strcmp(prog, "MobileSMS") == 0) {
            sIsMobileSMS = YES;
        } else {
            NSString *procName = [[NSProcessInfo processInfo] processName];
            sIsMobileSMS = [procName isEqualToString:@"MobileSMS"];
        }
        sChecked = YES;
    });
    (void)sChecked;
    return sIsMobileSMS;
}

@implementation AirMathLayoutResult

- (instancetype)initWithSourceLatex:(NSString *)sourceLatex
                        displayMode:(AirMathDisplayMode)displayMode
                           fontSize:(CGFloat)fontSize
                           maxWidth:(CGFloat)maxWidth
                            metrics:(AirMathMetrics)metrics
                            display:(MTMathListDisplay *)display {
    self = [super init];
    if (self) {
        _sourceLatex = sourceLatex ? [sourceLatex copy] : @"";
        _displayMode = displayMode;
        _fontSize = fontSize;
        _maxWidth = maxWidth;
        _metrics = metrics;
        _display = display;

        _width = (CGFloat)metrics.width;
        _ascent = (CGFloat)metrics.ascent;
        _descent = (CGFloat)metrics.descent;
        _height = (CGFloat)metrics.height;
        _baselineOffset = (CGFloat)metrics.baselineOffset;
        _scale = (CGFloat)metrics.scale;
        _fallbackReason = metrics.fallbackReason;
        _succeeded = (metrics.valid &&
                      metrics.fallbackReason == AIR_MATH_FALLBACK_NONE &&
                      display != nil);
    }
    return self;
}

+ (instancetype)fallbackResultForLatex:(NSString *)sourceLatex
                           displayMode:(AirMathDisplayMode)displayMode
                                reason:(AirMathFallbackReason)reason {
    AirMathMetrics m;
    memset(&m, 0, sizeof(m));
    m.valid = false;
    m.scale = 1.0;
    m.fallbackReason = (reason != AIR_MATH_FALLBACK_NONE) ? reason : AIR_MATH_FALLBACK_PARSE_ERROR;
    return [[self alloc] initWithSourceLatex:sourceLatex
                                 displayMode:displayMode
                                    fontSize:0.0
                                    maxWidth:0.0
                                     metrics:m
                                     display:nil];
}

@end

@implementation AirMathRenderer {
    pthread_mutex_t _lock;
    BOOL _fontAttempted;
    BOOL _fontAvailable;
    NSString *_loadedFontPath;
    MTFont *_baseFont;
    NSMutableDictionary<NSNumber *, MTFont *> *_sizedFontCache;
}

+ (instancetype)sharedRenderer {
    static AirMathRenderer *sShared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sShared = [[AirMathRenderer alloc] init];
    });
    return sShared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        _sizedFontCache = [[NSMutableDictionary alloc] initWithCapacity:AIR_MATH_SIZED_FONT_CACHE_CAP];
    }
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&_lock);
}

- (BOOL)prepareFontResourcesLocked {
    if (!AirIsMobileSMSProcess()) {
        return NO;
    }
    if (_fontAttempted) {
        return _fontAvailable;
    }
    _fontAttempted = YES;

    NSString *fontsDir = @AIR_MATH_FONTS_DIR;
    NSString *otfPath = [fontsDir stringByAppendingPathComponent:@AIR_MATH_DEFAULT_FONT_NAME ".otf"];
    NSString *plistPath = [fontsDir stringByAppendingPathComponent:@AIR_MATH_DEFAULT_FONT_NAME ".plist"];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isReadableFileAtPath:otfPath] || ![fm isReadableFileAtPath:plistPath]) {
        _fontAvailable = NO;
        _loadedFontPath = nil;
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"font missing/unreadable otf=%d plist=%d dir=%@",
                           [fm isReadableFileAtPath:otfPath] ? 1 : 0,
                           [fm isReadableFileAtPath:plistPath] ? 1 : 0,
                           fontsDir);
        return NO;
    }

    MTFontManager *fontMgr = [MTFontManager fontManager];
    [fontMgr setFontDirectory:fontsDir];

    MTFont *loaded = [[MTFont alloc] initFontWithFilePath:otfPath mathTablePath:plistPath size:20.0];
    if (!loaded) {
        _fontAvailable = NO;
        _loadedFontPath = nil;
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"font load failed from dir=%@",
                           fontsDir);
        return NO;
    }

    _baseFont = loaded;
    _loadedFontPath = [otfPath copy];
    _fontAvailable = YES;
    AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                       @"font loaded path=%@ size=%.1f",
                       _loadedFontPath,
                       (double)_baseFont.fontSize);
    return YES;
}

- (MTFont *)sizedFontLockedForPointSize:(CGFloat)pointSize {
    if (!_baseFont) {
        return nil;
    }
    /* Quantize to 0.5pt steps to bound CTFont allocations on 1GB iPad Air */
    double quantized = floor((double)pointSize * 2.0 + 0.5) * 0.5;
    if (quantized < 8.0) quantized = 8.0;
    if (quantized > 72.0) quantized = 72.0;

    NSNumber *key = @(quantized);
    MTFont *cached = _sizedFontCache[key];
    if (cached) {
        return cached;
    }

    MTFont *sized = [_baseFont copyFontWithSize:(CGFloat)quantized];
    if (!sized) {
        return nil;
    }
    if (_sizedFontCache.count >= AIR_MATH_SIZED_FONT_CACHE_CAP) {
        [_sizedFontCache removeAllObjects];
    }
    _sizedFontCache[key] = sized;
    return sized;
}

- (BOOL)prepareFontResourcesIfNeeded {
    pthread_mutex_lock(&_lock);
    BOOL ok = [self prepareFontResourcesLocked];
    pthread_mutex_unlock(&_lock);
    return ok;
}

- (BOOL)isFontAvailable {
    pthread_mutex_lock(&_lock);
    BOOL ok = _fontAvailable;
    pthread_mutex_unlock(&_lock);
    return ok;
}

- (NSString *)loadedFontPath {
    pthread_mutex_lock(&_lock);
    NSString *path = [_loadedFontPath copy];
    pthread_mutex_unlock(&_lock);
    return path;
}

- (void)resetCaches {
    pthread_mutex_lock(&_lock);
    [_sizedFontCache removeAllObjects];
    pthread_mutex_unlock(&_lock);
    [[AirRichTextCache sharedCache] purgeAll];
}

- (AirMathLayoutResult *)layoutLatex:(NSString *)latex
                         displayMode:(AirMathDisplayMode)displayMode
                            fontSize:(CGFloat)fontSize
                           textColor:(UIColor *)textColor
                            maxWidth:(CGFloat)maxWidth {
    if (![latex isKindOfClass:[NSString class]] || latex.length == 0) {
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"fallback reason=%s",
                           air_math_fallback_reason_string(AIR_MATH_FALLBACK_EMPTY));
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:AIR_MATH_FALLBACK_EMPTY];
    }

    if (!AirIsMobileSMSProcess()) {
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:AIR_MATH_FALLBACK_FONT_UNAVAILABLE];
    }

    NSData *utf8 = [latex dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8 || utf8.length == 0) {
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"fallback reason=%s len=%lu",
                           air_math_fallback_reason_string(AIR_MATH_FALLBACK_PARSE_ERROR),
                           (unsigned long)latex.length);
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:AIR_MATH_FALLBACK_PARSE_ERROR];
    }

    AirMathComplexityLimits limits = air_math_default_limits();
    AirMathFallbackReason guardReason = air_math_check_complexity((const char *)utf8.bytes,
                                                                  utf8.length,
                                                                  &limits);
    if (guardReason != AIR_MATH_FALLBACK_NONE) {
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"fallback reason=%s bytes=%lu",
                           air_math_fallback_reason_string(guardReason),
                           (unsigned long)utf8.length);
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:guardReason];
    }

    CGFloat effectiveSize = (isfinite(fontSize) && fontSize >= 8.0 && fontSize <= 72.0)
        ? fontSize
        : 16.0;
    CGFloat effectiveMaxWidth = (isfinite(maxWidth) && maxWidth > 20.0)
        ? maxWidth
        : (CGFloat)AIR_MATH_DEFAULT_MAX_WIDTH;
    UIColor *effectiveColor = [textColor isKindOfClass:[UIColor class]]
        ? textColor
        : [UIColor blackColor];

    AirRichTextCache *cache = [AirRichTextCache sharedCache];
    NSString *cacheKey = [cache mathCacheKeyForLatex:latex
                                         displayMode:displayMode
                                            fontSize:effectiveSize
                                           textColor:effectiveColor
                                            maxWidth:effectiveMaxWidth];
    if (cacheKey) {
        AirMathLayoutResult *cached = [cache mathLayoutResultForKey:cacheKey];
        if (cached && cached.succeeded && cached.display) {
            return cached;
        }
    }

    /*
     * Thread safety: MTFont sizing, MTMathListBuilder, and MTTypesetter run
     * serialized under _lock so CoreText font tables and display trees are
     * built deterministically without shared mutable state across threads.
     */
    NSError *parseError = nil;
    MTMathListDisplay *display = nil;
    BOOL fontReady = NO;

    pthread_mutex_lock(&_lock);
    fontReady = [self prepareFontResourcesLocked];
    if (fontReady) {
        MTFont *sizedFont = [self sizedFontLockedForPointSize:effectiveSize];
        if (sizedFont) {
            MTMathList *mathList = [MTMathListBuilder buildFromString:latex error:&parseError];
            if (mathList && !parseError && mathList.atoms.count > 0) {
                MTLineStyle lineStyle = (displayMode == AIR_MATH_MODE_DISPLAY)
                    ? kMTLineStyleDisplay
                    : kMTLineStyleText;
                display = [MTTypesetter createLineForMathList:mathList
                                                         font:sizedFont
                                                        style:lineStyle];
                if (display) {
                    display.textColor = effectiveColor;
                    display.position = CGPointZero;
                }
            }
        } else {
            fontReady = NO;
        }
    }
    pthread_mutex_unlock(&_lock);

    if (!fontReady) {
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"fallback reason=%s",
                           air_math_fallback_reason_string(AIR_MATH_FALLBACK_FONT_UNAVAILABLE));
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:AIR_MATH_FALLBACK_FONT_UNAVAILABLE];
    }

    if (parseError || !display) {
        AirMathFallbackReason reason = parseError
            ? AIR_MATH_FALLBACK_PARSE_ERROR
            : AIR_MATH_FALLBACK_TYPESET_ERROR;
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"fallback reason=%s code=%ld bytes=%lu",
                           air_math_fallback_reason_string(reason),
                           (long)(parseError ? parseError.code : 0),
                           (unsigned long)utf8.length);
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:reason];
    }

    double rawW = (double)display.width;
    double rawA = (double)display.ascent;
    double rawD = (double)display.descent;

    AirMathMetrics metrics;
    BOOL fitted = air_math_layout_fit(rawW,
                                      rawA,
                                      rawD,
                                      (double)effectiveMaxWidth,
                                      AIR_MATH_MIN_READABLE_SCALE,
                                      &metrics);
    if (!fitted) {
        AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                           @"fallback reason=%s raw=(%.2f,%.2f,%.2f) maxW=%.2f scale=%.3f",
                           air_math_fallback_reason_string(metrics.fallbackReason),
                           rawW, rawA, rawD,
                           (double)effectiveMaxWidth,
                           metrics.scale);
        return [AirMathLayoutResult fallbackResultForLatex:latex
                                               displayMode:displayMode
                                                    reason:metrics.fallbackReason];
    }

    AirMathLayoutResult *result = [[AirMathLayoutResult alloc] initWithSourceLatex:latex
                                                                       displayMode:displayMode
                                                                          fontSize:effectiveSize
                                                                          maxWidth:effectiveMaxWidth
                                                                           metrics:metrics
                                                                           display:display];
    if (cacheKey && result.succeeded) {
        [cache setMathLayoutResult:result forKey:cacheKey];
    }

    AirRichTextDiagLog(AIR_LOG_TAG_MATH_LAYOUT,
                       @"layout mode=%d font=%.1f rawW=%.2f w=%.2f a=%.2f d=%.2f h=%.2f scale=%.3f",
                       (int)displayMode,
                       (double)effectiveSize,
                       rawW,
                       (double)result.width,
                       (double)result.ascent,
                       (double)result.descent,
                       (double)result.height,
                       (double)result.scale);

    return result;
}

@end

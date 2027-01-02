#ifndef AIRIMESSAGE7_RICHTEXT_CACHE_H
#define AIRIMESSAGE7_RICHTEXT_CACHE_H

#import "AirMathRenderer.h"

typedef struct {
    NSUInteger renderedHits;
    NSUInteger renderedMisses;
    NSUInteger mathHits;
    NSUInteger mathMisses;
    NSUInteger markdownHits;
    NSUInteger markdownMisses;
    NSUInteger memoryWarningPurges;
} AirRichTextCacheStats;

/*
 * Bounded three-tier NSCache manager tuned for iOS 7 1GB devices.
 * Keys use deterministic content hashes rather than raw sensitive strings,
 * and all tiers auto-purge on UIApplicationDidReceiveMemoryWarningNotification.
 */
@interface AirRichTextCache : NSObject

+ (instancetype)sharedCache;

/* Tier 1: Final rendered NSAttributedString cache */
- (NSString *)renderedCacheKeyForText:(NSString *)rawText
                              context:(AirRichTextRenderContext *)context;
- (NSAttributedString *)renderedAttributedStringForKey:(NSString *)key;
- (void)setRenderedAttributedString:(NSAttributedString *)attributedString
                             forKey:(NSString *)key
                               cost:(NSUInteger)cost;

/* Tier 2: Immutable vector AirMathLayoutResult cache */
- (NSString *)mathCacheKeyForLatex:(NSString *)latex
                       displayMode:(AirMathDisplayMode)displayMode
                          fontSize:(CGFloat)fontSize
                         textColor:(UIColor *)textColor
                          maxWidth:(CGFloat)maxWidth;
- (AirMathLayoutResult *)mathLayoutResultForKey:(NSString *)key;
- (void)setMathLayoutResult:(AirMathLayoutResult *)result forKey:(NSString *)key;

/* Tier 3: Optional Markdown intermediate parse cache (L1 RAM + L2 versioned disk AST) */
- (NSString *)markdownCacheKeyForText:(NSString *)rawText;
- (id)markdownIntermediateForKey:(NSString *)key;
- (void)setMarkdownIntermediate:(id)obj forKey:(NSString *)key cost:(NSUInteger)cost;
- (NSData *)diskMarkdownDataForKey:(NSString *)key;
- (void)setDiskMarkdownData:(NSData *)data forKey:(NSString *)key;

- (void)purgeAll;
- (AirRichTextCacheStats)snapshotStats;

@end

#endif /* AIRIMESSAGE7_RICHTEXT_CACHE_H */

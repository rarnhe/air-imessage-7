#import "AirRichTextCache.h"
#import "air_math_layout_core.h"

#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>

#define AIR_HOT_RENDERED_LRU_LIMIT 64u
#define AIR_HOT_MATH_LRU_LIMIT 128u
#define AIR_DISK_AST_MAX_FILES 64u
#define AIR_DISK_AST_MAX_BYTES (2u * 1024u * 1024u)
#define AIR_DISK_AST_MAX_ENTRY_BYTES (256u * 1024u)

static uint32_t AirPackColorRGBA(UIColor *color, BOOL fallbackLight) {
    if (!color) {
        return fallbackLight ? 0xFFFFFFFEu : 0x000000FEu;
    }
    CGFloat r = 0.0, g = 0.0, b = 0.0, a = 1.0;
    if ([color getRed:&r green:&g blue:&b alpha:&a]) {
        /* RGB color space */
    } else {
        CGFloat w = 0.0;
        if ([color getWhite:&w alpha:&a]) {
            r = w;
            g = w;
            b = w;
        } else {
            return fallbackLight ? 0xFFFFFFFDu : 0x000000FDu;
        }
    }
    if (r < 0.0) r = 0.0; else if (r > 1.0) r = 1.0;
    if (g < 0.0) g = 0.0; else if (g > 1.0) g = 1.0;
    if (b < 0.0) b = 0.0; else if (b > 1.0) b = 1.0;
    if (a < 0.0) a = 0.0; else if (a > 1.0) a = 1.0;

    uint32_t ri = (uint32_t)(r * 255.0 + 0.5) & 0xFFu;
    uint32_t gi = (uint32_t)(g * 255.0 + 0.5) & 0xFFu;
    uint32_t bi = (uint32_t)(b * 255.0 + 0.5) & 0xFFu;
    uint32_t ai = (uint32_t)(a * 255.0 + 0.5) & 0xFFu;
    return (ri << 24) | (gi << 16) | (bi << 8) | ai;
}

static NSString *AirDiskCacheDirectoryPath(void) {
    const char *envDir = getenv("AIRIMESSAGE7_DIR");
    NSString *base = (envDir && envDir[0] != '\0')
        ? [NSString stringWithUTF8String:envDir]
        : @APP_RUNTIME_DIR;
    return [base stringByAppendingPathComponent:@"cache"];
}

static NSString *AirSanitizedDiskFilenameForKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) {
        return nil;
    }
    NSMutableString *safe = [NSMutableString stringWithCapacity:key.length + 4];
    for (NSUInteger i = 0; i < key.length; i++) {
        unichar c = [key characterAtIndex:i];
        if ((c >= '0' && c <= '9') ||
            (c >= 'a' && c <= 'z') ||
            (c >= 'A' && c <= 'Z') ||
            c == '_' || c == '-') {
            [safe appendFormat:@"%C", c];
        } else {
            [safe appendString:@"_"];
        }
    }
    if (safe.length == 0) {
        return nil;
    }
    return [safe stringByAppendingString:@".ast"];
}

static BOOL AirWriteDataAtomically(NSString *path, NSData *data) {
    if (!path.length || !data.length || data.length > AIR_DISK_AST_MAX_ENTRY_BYTES) {
        return NO;
    }
    const char *dst = path.fileSystemRepresentation;
    if (!dst || dst[0] == '\0') {
        return NO;
    }
    char tmpl[1024];
    int n = snprintf(tmpl, sizeof(tmpl), "%s.XXXXXX", dst);
    if (n <= 0 || (size_t)n >= sizeof(tmpl)) {
        return NO;
    }
    int fd = mkstemp(tmpl);
    if (fd < 0) {
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t remaining = data.length;
    BOOL ok = YES;
    while (remaining > 0) {
        ssize_t w = write(fd, bytes, remaining);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) {
            ok = NO;
            break;
        }
        bytes += w;
        remaining -= (size_t)w;
    }
    if (ok && fchmod(fd, 0600) != 0) {
        ok = NO;
    }
    if (close(fd) != 0) {
        ok = NO;
    }
    if (!ok || rename(tmpl, dst) != 0) {
        unlink(tmpl);
        return NO;
    }
    return YES;
}

static void AirEnforceDiskCacheQuotaLocked(NSString *dirPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    if (![names isKindOfClass:[NSArray class]] || names.count == 0) {
        return;
    }
    NSString *verPrefix = [NSString stringWithFormat:@"md_v%u_", AIR_RICHTEXT_RENDER_VERSION];
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:names.count];
    unsigned long long totalBytes = 0;

    for (NSString *name in names) {
        if (![name hasSuffix:@".ast"]) continue;
        NSString *fullPath = [dirPath stringByAppendingPathComponent:name];
        if (![name hasPrefix:verPrefix]) {
            [fm removeItemAtPath:fullPath error:nil];
            continue;
        }
        struct stat st;
        if (lstat(fullPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
            continue;
        }
        unsigned long long sz = (st.st_size > 0) ? (unsigned long long)st.st_size : 0ULL;
        totalBytes += sz;
        [entries addObject:@{
            @"path": fullPath,
            @"mtime": @((long long)st.st_mtime),
            @"size": @(sz)
        }];
    }

    if (entries.count <= AIR_DISK_AST_MAX_FILES && totalBytes <= AIR_DISK_AST_MAX_BYTES) {
        return;
    }

    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        long long ta = [a[@"mtime"] longLongValue];
        long long tb = [b[@"mtime"] longLongValue];
        if (ta < tb) return NSOrderedAscending;
        if (ta > tb) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSUInteger remainingCount = entries.count;
    for (NSDictionary *entry in entries) {
        if (remainingCount <= AIR_DISK_AST_MAX_FILES && totalBytes <= AIR_DISK_AST_MAX_BYTES) {
            break;
        }
        NSString *p = entry[@"path"];
        unsigned long long sz = [entry[@"size"] unsignedLongLongValue];
        [fm removeItemAtPath:p error:nil];
        if (totalBytes >= sz) totalBytes -= sz; else totalBytes = 0;
        if (remainingCount > 0) remainingCount--;
    }
}

@interface AirRichTextCache () <NSCacheDelegate>
@end

@implementation AirRichTextCache {
    NSCache *_renderedCache;
    NSCache *_mathCache;
    NSCache *_markdownCache;
    NSMutableDictionary *_hotRenderedDict;
    NSMutableArray *_hotRenderedOrder;
    NSMutableDictionary *_hotMathDict;
    NSMutableArray *_hotMathOrder;
    pthread_mutex_t _lruLock;
    pthread_mutex_t _statsLock;
    dispatch_queue_t _diskQueue;
    AirRichTextCacheStats _stats;
    NSUInteger _renderedEvictions;
    NSUInteger _mathEvictions;
    NSUInteger _markdownEvictions;
    NSUInteger _manualPurges;
}

+ (instancetype)sharedCache {
    static AirRichTextCache *sShared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sShared = [[AirRichTextCache alloc] init];
    });
    return sShared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lruLock, NULL);
        pthread_mutex_init(&_statsLock, NULL);
        memset(&_stats, 0, sizeof(_stats));

        _hotRenderedDict = [[NSMutableDictionary alloc] initWithCapacity:AIR_HOT_RENDERED_LRU_LIMIT];
        _hotRenderedOrder = [[NSMutableArray alloc] initWithCapacity:AIR_HOT_RENDERED_LRU_LIMIT];
        _hotMathDict = [[NSMutableDictionary alloc] initWithCapacity:AIR_HOT_MATH_LRU_LIMIT];
        _hotMathOrder = [[NSMutableArray alloc] initWithCapacity:AIR_HOT_MATH_LRU_LIMIT];
        _diskQueue = dispatch_queue_create("airimessage7.cache.disk", DISPATCH_QUEUE_SERIAL);

        _renderedCache = [[NSCache alloc] init];
        _renderedCache.name = @"AirRichText.RenderedCache";
        _renderedCache.countLimit = AIR_CACHE_RENDERED_COUNT_LIMIT;
        _renderedCache.totalCostLimit = AIR_CACHE_RENDERED_COST_LIMIT;
        _renderedCache.delegate = self;

        _mathCache = [[NSCache alloc] init];
        _mathCache.name = @"AirRichText.MathCache";
        _mathCache.countLimit = AIR_CACHE_MATH_COUNT_LIMIT;
        _mathCache.totalCostLimit = AIR_CACHE_MATH_COST_LIMIT;
        _mathCache.delegate = self;

        _markdownCache = [[NSCache alloc] init];
        _markdownCache.name = @"AirRichText.MarkdownCache";
        _markdownCache.countLimit = AIR_CACHE_MARKDOWN_COUNT_LIMIT;
        _markdownCache.totalCostLimit = AIR_CACHE_MARKDOWN_COST_LIMIT;
        _markdownCache.delegate = self;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleMemoryWarning:)
                                                     name:UIApplicationDidReceiveMemoryWarningNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _renderedCache.delegate = nil;
    _mathCache.delegate = nil;
    _markdownCache.delegate = nil;
    pthread_mutex_destroy(&_lruLock);
    pthread_mutex_destroy(&_statsLock);
}

#pragma mark - L1 Strong LRU Helpers

- (id)lruObjectForKey:(NSString *)key
                 dict:(NSMutableDictionary *)dict
                order:(NSMutableArray *)order {
    pthread_mutex_lock(&_lruLock);
    id obj = dict[key];
    if (obj) {
        NSUInteger idx = [order indexOfObject:key];
        if (idx != NSNotFound && idx + 1 < order.count) {
            [order removeObjectAtIndex:idx];
            [order addObject:key];
        }
    }
    pthread_mutex_unlock(&_lruLock);
    return obj;
}

- (void)lruSetObject:(id)obj
              forKey:(NSString *)key
                dict:(NSMutableDictionary *)dict
               order:(NSMutableArray *)order
               limit:(NSUInteger)limit {
    pthread_mutex_lock(&_lruLock);
    if (dict[key]) {
        NSUInteger idx = [order indexOfObject:key];
        if (idx != NSNotFound) {
            [order removeObjectAtIndex:idx];
        }
    }
    dict[key] = obj;
    [order addObject:key];
    while (order.count > limit) {
        NSString *evictKey = order[0];
        [order removeObjectAtIndex:0];
        [dict removeObjectForKey:evictKey];
    }
    pthread_mutex_unlock(&_lruLock);
}

- (void)clearHotLruCaches {
    pthread_mutex_lock(&_lruLock);
    [_hotRenderedDict removeAllObjects];
    [_hotRenderedOrder removeAllObjects];
    [_hotMathDict removeAllObjects];
    [_hotMathOrder removeAllObjects];
    pthread_mutex_unlock(&_lruLock);
}

#pragma mark - Memory Warning & NSCacheDelegate

- (void)handleMemoryWarning:(NSNotification *)notification {
    (void)notification;
    [self clearHotLruCaches];
    [_renderedCache removeAllObjects];
    [_mathCache removeAllObjects];
    [_markdownCache removeAllObjects];

    pthread_mutex_lock(&_statsLock);
    _stats.memoryWarningPurges++;
    NSUInteger warnCount = _stats.memoryWarningPurges;
    NSUInteger rEvict = _renderedEvictions;
    NSUInteger mEvict = _mathEvictions;
    NSUInteger mdEvict = _markdownEvictions;
    pthread_mutex_unlock(&_statsLock);

    AirRichTextDiagLog(AIR_LOG_TAG_MATH_CACHE,
                       @"Memory warning purge completed (warnings=%lu evictions=r:%lu/m:%lu/md:%lu)",
                       (unsigned long)warnCount,
                       (unsigned long)rEvict,
                       (unsigned long)mEvict,
                       (unsigned long)mdEvict);
}

- (void)cache:(NSCache *)cache willEvictObject:(id)obj {
    (void)obj;
    pthread_mutex_lock(&_statsLock);
    if (cache == _renderedCache) {
        _renderedEvictions++;
    } else if (cache == _mathCache) {
        _mathEvictions++;
    } else if (cache == _markdownCache) {
        _markdownEvictions++;
    }
    pthread_mutex_unlock(&_statsLock);
}

#pragma mark - Tier 1: Final Rendered NSAttributedString Cache (L1 Strong LRU + NSCache)

- (NSString *)renderedCacheKeyForText:(NSString *)rawText
                              context:(AirRichTextRenderContext *)context {
    if (!rawText || rawText.length == 0 || !context || context.disableRichText) {
        return nil;
    }
    if ([context isProtectedConfigConversation]) {
        return nil;
    }
    if (context.chatIdentifier.length > 0 &&
        air_richtext_is_protected_account([context.chatIdentifier UTF8String])) {
        return nil;
    }

    NSData *utf8Data = [rawText dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8Data || utf8Data.length == 0) {
        return nil;
    }
    if (context.chatIdentifier.length > 0 &&
        air_should_bypass_richtext_for_conversation([context.chatIdentifier UTF8String],
                                                    (const char *)utf8Data.bytes,
                                                    utf8Data.length)) {
        return nil;
    }

    UIFont *font = context.baseFont;
    const char *fontName = (font && font.fontName.length > 0) ? [font.fontName UTF8String] : "sys";
    CGFloat fontSize = (font && font.pointSize > 0.0f) ? font.pointSize : 16.0f;
    double rawWidth = (context.availableWidth > 0.0f) ? (double)context.availableWidth : AIR_MATH_DEFAULT_MAX_WIDTH;
    double quantizedWidth = air_richtext_quantize_width(rawWidth);
    if (quantizedWidth <= 0.0) {
        quantizedWidth = AIR_MATH_DEFAULT_MAX_WIDTH;
    }
    uint32_t rgba = AirPackColorRGBA(context.baseTextColor, context.isLightText);

    AirCacheKeyParams params;
    memset(&params, 0, sizeof(params));
    params.content = (const char *)utf8Data.bytes;
    params.contentLen = utf8Data.length;
    params.fontName = fontName;
    params.fontSize = (double)fontSize;
    params.contentKind = 1;
    params.mathMode = AIR_MATH_MODE_INLINE;
    params.maxWidth = quantizedWidth;
    params.textColorRGBA = rgba;
    params.isOutgoing = (context.isOutgoing || context.isLightText) ? true : false;
    params.renderVersion = AIR_RICHTEXT_RENDER_VERSION;

    char buf[AIR_CACHE_KEY_BUF_SIZE];
    if (!air_richtext_build_cache_key(&params, buf, sizeof(buf))) {
        return nil;
    }
    return [NSString stringWithFormat:@"rt|%d|%s", context.isLightText ? 1 : 0, buf];
}

- (NSAttributedString *)renderedAttributedStringForKey:(NSString *)key {
    if (!key || key.length == 0) {
        return nil;
    }
    NSAttributedString *cached = [self lruObjectForKey:key dict:_hotRenderedDict order:_hotRenderedOrder];
    if (!cached) {
        cached = [_renderedCache objectForKey:key];
        if (cached) {
            [self lruSetObject:cached forKey:key dict:_hotRenderedDict order:_hotRenderedOrder limit:AIR_HOT_RENDERED_LRU_LIMIT];
        }
    }
    pthread_mutex_lock(&_statsLock);
    if (cached) {
        _stats.renderedHits++;
    } else {
        _stats.renderedMisses++;
    }
    pthread_mutex_unlock(&_statsLock);
    return cached;
}

- (void)setRenderedAttributedString:(NSAttributedString *)attributedString
                             forKey:(NSString *)key
                               cost:(NSUInteger)cost {
    if (!key || key.length == 0 || !attributedString || attributedString.length == 0) {
        return;
    }
    NSAttributedString *immutableCopy = [attributedString copy];
    if (!immutableCopy) {
        return;
    }
    NSUInteger effectiveCost = (cost > 0)
        ? cost
        : (NSUInteger)air_richtext_estimate_cost(immutableCopy.length, 0);
    [self lruSetObject:immutableCopy
                forKey:key
                  dict:_hotRenderedDict
                 order:_hotRenderedOrder
                 limit:AIR_HOT_RENDERED_LRU_LIMIT];
    [_renderedCache setObject:immutableCopy forKey:key cost:effectiveCost];
}

#pragma mark - Tier 2: Immutable Vector Math Layout Cache (L1 Strong LRU + NSCache)

- (NSString *)mathCacheKeyForLatex:(NSString *)latex
                       displayMode:(AirMathDisplayMode)displayMode
                          fontSize:(CGFloat)fontSize
                         textColor:(UIColor *)textColor
                          maxWidth:(CGFloat)maxWidth {
    if (!latex || latex.length == 0) {
        return nil;
    }
    NSData *utf8Data = [latex dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8Data || utf8Data.length == 0) {
        return nil;
    }

    CGFloat effectiveSize = (fontSize > 0.0f) ? fontSize : 16.0f;
    double rawWidth = (maxWidth > 0.0f) ? (double)maxWidth : AIR_MATH_DEFAULT_MAX_WIDTH;
    double quantizedWidth = air_richtext_quantize_width(rawWidth);
    if (quantizedWidth <= 0.0) {
        quantizedWidth = AIR_MATH_DEFAULT_MAX_WIDTH;
    }
    uint32_t rgba = AirPackColorRGBA(textColor, NO);

    AirCacheKeyParams params;
    memset(&params, 0, sizeof(params));
    params.content = (const char *)utf8Data.bytes;
    params.contentLen = utf8Data.length;
    params.fontName = AIR_MATH_DEFAULT_FONT_NAME;
    params.fontSize = (double)effectiveSize;
    params.contentKind = 2;
    params.mathMode = displayMode;
    params.maxWidth = quantizedWidth;
    params.textColorRGBA = rgba;
    params.isOutgoing = false;
    params.renderVersion = AIR_RICHTEXT_RENDER_VERSION;

    char buf[AIR_CACHE_KEY_BUF_SIZE];
    if (!air_richtext_build_cache_key(&params, buf, sizeof(buf))) {
        return nil;
    }
    return [NSString stringWithFormat:@"math|%s", buf];
}

- (AirMathLayoutResult *)mathLayoutResultForKey:(NSString *)key {
    if (!key || key.length == 0) {
        return nil;
    }
    AirMathLayoutResult *cached = [self lruObjectForKey:key dict:_hotMathDict order:_hotMathOrder];
    if (!cached) {
        cached = [_mathCache objectForKey:key];
        if (cached) {
            [self lruSetObject:cached forKey:key dict:_hotMathDict order:_hotMathOrder limit:AIR_HOT_MATH_LRU_LIMIT];
        }
    }
    pthread_mutex_lock(&_statsLock);
    if (cached) {
        _stats.mathHits++;
    } else {
        _stats.mathMisses++;
    }
    pthread_mutex_unlock(&_statsLock);
    return cached;
}

- (void)setMathLayoutResult:(AirMathLayoutResult *)result forKey:(NSString *)key {
    if (!key || key.length == 0 || !result || !result.succeeded) {
        return;
    }
    /* Never cache a result whose display lacks valid vector geometry */
    if (!result.display || !air_math_metrics_are_valid((double)result.width,
                                                       (double)result.ascent,
                                                       (double)result.descent,
                                                       (double)result.height)) {
        return;
    }
    NSUInteger cost = 3072u + (NSUInteger)(result.sourceLatex.length * 16u);
    [self lruSetObject:result
                forKey:key
                  dict:_hotMathDict
                 order:_hotMathOrder
                 limit:AIR_HOT_MATH_LRU_LIMIT];
    [_mathCache setObject:result forKey:key cost:cost];
}

#pragma mark - Tier 3: Markdown Intermediate Parse Cache (RAM + L2 Versioned Disk AST)

- (NSString *)markdownCacheKeyForText:(NSString *)rawText {
    if (!rawText || rawText.length == 0) {
        return nil;
    }
    NSData *utf8Data = [rawText dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8Data || utf8Data.length == 0) {
        return nil;
    }
    char hex[AIR_CACHE_KEY_HEX_LEN + 1];
    air_richtext_hash_hex(utf8Data.bytes, utf8Data.length, hex);
    return [NSString stringWithFormat:@"md|v%u|%lu|%s",
            AIR_RICHTEXT_RENDER_VERSION,
            (unsigned long)rawText.length,
            hex];
}

- (id)markdownIntermediateForKey:(NSString *)key {
    if (!key || key.length == 0) {
        return nil;
    }
    id cached = [_markdownCache objectForKey:key];
    pthread_mutex_lock(&_statsLock);
    if (cached) {
        _stats.markdownHits++;
    } else {
        _stats.markdownMisses++;
    }
    pthread_mutex_unlock(&_statsLock);
    return cached;
}

- (void)setMarkdownIntermediate:(id)obj forKey:(NSString *)key cost:(NSUInteger)cost {
    if (!key || key.length == 0 || !obj) {
        return;
    }
    NSUInteger effectiveCost = (cost > 0) ? cost : 512u;
    [_markdownCache setObject:obj forKey:key cost:effectiveCost];
}

- (NSData *)diskMarkdownDataForKey:(NSString *)key {
    NSString *fname = AirSanitizedDiskFilenameForKey(key);
    if (!fname) return nil;
    NSString *path = [AirDiskCacheDirectoryPath() stringByAppendingPathComponent:fname];
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 ||
        !S_ISREG(st.st_mode) ||
        st.st_size <= 0 ||
        (unsigned long long)st.st_size > AIR_DISK_AST_MAX_ENTRY_BYTES) {
        return nil;
    }
    return [NSData dataWithContentsOfFile:path options:0 error:nil];
}

- (void)setDiskMarkdownData:(NSData *)data forKey:(NSString *)key {
    if (![data isKindOfClass:[NSData class]] ||
        data.length == 0 ||
        data.length > AIR_DISK_AST_MAX_ENTRY_BYTES) {
        return;
    }
    NSString *fname = AirSanitizedDiskFilenameForKey(key);
    if (!fname) return;
    NSData *payload = [data copy];
    NSString *dirPath = AirDiskCacheDirectoryPath();
    NSString *fullPath = [dirPath stringByAppendingPathComponent:fname];

    dispatch_async(_diskQueue, ^{
        @autoreleasepool {
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:dirPath]) {
                [fm createDirectoryAtPath:dirPath
              withIntermediateDirectories:YES
                               attributes:@{ NSFilePosixPermissions: @(0700) }
                                    error:nil];
            }
            if (AirWriteDataAtomically(fullPath, payload)) {
                AirEnforceDiskCacheQuotaLocked(dirPath);
            }
        }
    });
}

#pragma mark - Management & Diagnostics

- (void)purgeAll {
    [self clearHotLruCaches];
    [_renderedCache removeAllObjects];
    [_mathCache removeAllObjects];
    [_markdownCache removeAllObjects];

    pthread_mutex_lock(&_statsLock);
    _manualPurges++;
    NSUInteger purges = _manualPurges;
    NSUInteger rEvict = _renderedEvictions;
    NSUInteger mEvict = _mathEvictions;
    NSUInteger mdEvict = _markdownEvictions;
    pthread_mutex_unlock(&_statsLock);

    AirRichTextDiagLog(AIR_LOG_TAG_MATH_CACHE,
                       @"Purged all 3 cache tiers (manualPurges=%lu evictions=r:%lu/m:%lu/md:%lu)",
                       (unsigned long)purges,
                       (unsigned long)rEvict,
                       (unsigned long)mEvict,
                       (unsigned long)mdEvict);
}

- (AirRichTextCacheStats)snapshotStats {
    pthread_mutex_lock(&_statsLock);
    AirRichTextCacheStats copy = _stats;
    pthread_mutex_unlock(&_statsLock);
    return copy;
}

@end

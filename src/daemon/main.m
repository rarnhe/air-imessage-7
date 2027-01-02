#import "../ConfigChannel.h"
#import <JavaScriptCore/JavaScriptCore.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#import <MobileCoreServices/MobileCoreServices.h>
#import <MobileCoreServices/UTCoreTypes.h>
#include <notify.h>
#include <pthread.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <limits.h>

#define STATE @APP_RUNTIME_DIR "/state"
#define DEEPSEEK_CONFIG_PATH @APP_RUNTIME_DIR "/deepseek.json"
#define TEST_MD_PATH @APP_RUNTIME_DIR "/test.md"

static pthread_mutex_t gFileMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gJsMutex = PTHREAD_MUTEX_INITIALIZER;

static NSString *const kDefaultDeepSeekJson =
    @"{\n"
    @"  \"llmUrl\": \"https://api.deepseek.com\",\n"
    @"  \"llmApiKey\": \"\",\n"
    @"  \"llmModel\": \"deepseek-flash\"\n"
    @"}\n";

static NSString *const kDeepSeekSystemPrompt =
    @"You are a helpful assistant. Reply in Markdown and use LaTeX ($...$ / $$...$$) for math formulas.";

static NSString *const kDefaultTestMarkdown =
    @"# 一元二次方程与混合测试\n\n"
    @"根据**勾股定理**，有 $a^2+b^2=c^2$。当 $x=2$ 时，$y=x^2=4$。😊\n\n"
    @"对于 $ax^2+bx+c=0$，其求根公式为：\n\n"
    @"$$\n"
    @"x=\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}\n"
    @"$$\n\n"
    @"求和与积分：$\\sum_{i=1}^{n}i=\\frac{n(n+1)}{2}$，$\\int_0^\\infty e^{-x}\\,dx=1$，$\\lim_{x\\to0}\\frac{\\sin x}{x}=1$。\n\n"
    @"$$\n"
    @"\\begin{pmatrix}\n"
    @"a & b \\\\\n"
    @"c & d\n"
    @"\\end{pmatrix}\n"
    @"$$\n\n"
    @"> 价格防误判：今天花了 $5，明天预计花 $10，总价为 $100。\n"
    @"> 代码防误判：行内 `$x^2$` 保持原文。\n\n"
    @"```tex\n"
    @"$E=mc^2$\n"
    @"```\n";

static BOOL AtomicWriteDataLocked(NSString *path, NSData *data, mode_t mode) {
    if (!path.length || !data.length || data.length > MAX_FRAME) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    if (dir.length) {
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    char temp[512];
    int written = snprintf(temp, sizeof(temp), "%s.XXXXXX", path.fileSystemRepresentation);
    if (written <= 0 || (size_t)written >= sizeof(temp)) return NO;
    int file = mkstemp(temp);
    if (file < 0) return NO;
    BOOL ok = TransferBytes(file, (void *)data.bytes, data.length, YES) &&
              fsync(file) == 0 &&
              fchmod(file, mode) == 0;
    if (close(file) || !ok || rename(temp, path.fileSystemRepresentation)) {
        unlink(temp);
        return NO;
    }
    return YES;
}

static NSString *EnsureAndReadFile(NSString *path, NSString *defaultText, mode_t defaultMode, BOOL *outMissingOrError) {
    if (outMissingOrError) *outMissingOrError = NO;
    pthread_mutex_lock(&gFileMutex);
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) {
        if (errno == ENOENT && defaultText.length > 0) {
            NSData *defData = [defaultText dataUsingEncoding:NSUTF8StringEncoding];
            if (!AtomicWriteDataLocked(path, defData, defaultMode)) {
                pthread_mutex_unlock(&gFileMutex);
                if (outMissingOrError) *outMissingOrError = YES;
                return nil;
            }
            if (lstat(path.fileSystemRepresentation, &st) != 0) {
                pthread_mutex_unlock(&gFileMutex);
                if (outMissingOrError) *outMissingOrError = YES;
                return nil;
            }
        } else {
            pthread_mutex_unlock(&gFileMutex);
            if (outMissingOrError) *outMissingOrError = YES;
            return nil;
        }
    }
    if (!S_ISREG(st.st_mode) || st.st_size > MAX_FRAME) {
        pthread_mutex_unlock(&gFileMutex);
        if (outMissingOrError) *outMissingOrError = YES;
        return nil;
    }
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    pthread_mutex_unlock(&gFileMutex);
    if (!content) {
        if (outMissingOrError) *outMissingOrError = YES;
    }
    return content;
}

static NSString *RedactSecretInMessage(NSString *msg, NSString *secret) {
    if (!msg) return @"";
    NSString *out = msg;
    NSString *trimmed = [secret isKindOfClass:NSString.class]
        ? [secret stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    if ([secret isKindOfClass:NSString.class] && secret.length >= 4 &&
        [out rangeOfString:secret].location != NSNotFound) {
        out = [out stringByReplacingOccurrencesOfString:secret withString:@"***"];
    }
    if (trimmed.length >= 4 && [out rangeOfString:trimmed].location != NSNotFound) {
        out = [out stringByReplacingOccurrencesOfString:trimmed withString:@"***"];
    }
    return out;
}

static NSString *BuildDeepSeekEndpoint(NSString *rawUrl) {
    if (![rawUrl isKindOfClass:NSString.class]) return @"";
    NSString *trimmed = [rawUrl stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return @"";
    while ([trimmed hasSuffix:@"/"]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    if (!trimmed.length) return @"";
    if ([trimmed hasSuffix:@"/chat/completions"]) {
        return trimmed;
    }
    return [trimmed stringByAppendingString:@"/chat/completions"];
}

static NSString *TruncateUTF8ForFrame(NSString *text) {
    if (!text.length) return @"";
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8 && utf8.length <= MAX_FRAME) return text;
    NSString *suffix = @"\n\n[内容过长已截断]";
    NSUInteger suffixBytes = [suffix lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    NSUInteger budget = (MAX_FRAME > suffixBytes + 16) ? (MAX_FRAME - suffixBytes - 16) : 1024;
    NSUInteger lo = 0, hi = text.length;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo + 1) / 2;
        NSRange range = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, mid)];
        NSUInteger endIdx = NSMaxRange(range);
        NSString *sub = [text substringToIndex:endIdx];
        if ([sub lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= budget) {
            lo = endIdx;
        } else {
            hi = mid - 1;
        }
    }
    return [[text substringToIndex:lo] stringByAppendingString:suffix];
}

static const NSUInteger kDeepSeekMaxImages = 4;
static const long long kDeepSeekMaxInputImageBytes = 25LL * 1024LL * 1024LL;
static const NSUInteger kDeepSeekTargetCompressedBytes = 350 * 1024;

static NSString *ResolveSafeAttachmentPath(id rawPath, unsigned long long *outOrigSize) {
    if (outOrigSize) *outOrigSize = 0;
    if (![rawPath isKindOfClass:NSString.class]) return nil;
    NSString *pathStr = (NSString *)rawPath;
    if (!pathStr.length || [pathStr rangeOfString:@"\0"].location != NSNotFound) return nil;
    if ([pathStr hasPrefix:@"file://"]) {
        NSURL *u = [NSURL URLWithString:pathStr];
        if (!u || !u.isFileURL || !u.path.length) return nil;
        pathStr = u.path;
    }
    if ([pathStr hasPrefix:@"~/"]) {
        pathStr = [@"/var/mobile/" stringByAppendingString:[pathStr substringFromIndex:2]];
    }

    NSString *stdPath = [pathStr stringByStandardizingPath];
    if (!stdPath.length) return nil;

    char realBuf[PATH_MAX];
    if (!realpath(stdPath.fileSystemRepresentation, realBuf)) return nil;

    NSString *canon = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:realBuf length:strlen(realBuf)];
    if (!canon.length) return nil;

    BOOL allowedPrefix =
        [canon hasPrefix:@"/var/mobile/Library/SMS/Attachments/"] ||
        [canon hasPrefix:@"/private/var/mobile/Library/SMS/Attachments/"] ||
        [canon hasPrefix:@"/var/mobile/Media/"] ||
        [canon hasPrefix:@"/private/var/mobile/Media/"] ||
        [canon hasPrefix:@"/tmp/"] ||
        [canon hasPrefix:@"/private/tmp/"];
    if (!allowedPrefix) return nil;

    struct stat st;
    if (stat(realBuf, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    if (st.st_size <= 0 || st.st_size > kDeepSeekMaxInputImageBytes) return nil;

    if (outOrigSize) *outOrigSize = (unsigned long long)st.st_size;
    return canon;
}

static NSData *EncodeCGImageAsJPEG(CGImageRef image, double quality) {
    if (!image) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, kUTTypeJPEG, 1, NULL);
    if (!dest) return nil;
    NSDictionary *opts = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality) };
    CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)opts);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return (ok && out.length > 0) ? out : nil;
}

static NSData *CompressImageFileAtPath(NSString *canonPath) {
    NSURL *fileURL = [NSURL fileURLWithPath:canonPath];
    if (!fileURL) return nil;
    NSDictionary *srcOpts = @{ (__bridge NSString *)kCGImageSourceShouldCache: @NO };
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL, (__bridge CFDictionaryRef)srcOpts);
    if (!src) return nil;
    if (CGImageSourceGetCount(src) == 0) {
        CFRelease(src);
        return nil;
    }

    NSDictionary *opts1280 = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @1280
    };
    CGImageRef thumb1280 = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts1280);
    NSData *bestData = nil;
    if (thumb1280) {
        const double qualities[] = { 0.75, 0.55, 0.40 };
        for (size_t i = 0; i < sizeof(qualities) / sizeof(qualities[0]); i++) {
            NSData *cand = EncodeCGImageAsJPEG(thumb1280, qualities[i]);
            if (cand.length > 0) {
                bestData = cand;
                if (cand.length <= kDeepSeekTargetCompressedBytes) {
                    break;
                }
            }
        }
        CGImageRelease(thumb1280);
    }

    if (!bestData || bestData.length > kDeepSeekTargetCompressedBytes) {
        NSDictionary *opts800 = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @800
        };
        CGImageRef thumb800 = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts800);
        if (thumb800) {
            NSData *fallback = EncodeCGImageAsJPEG(thumb800, 0.40);
            if (fallback.length > 0 && (!bestData || fallback.length < bestData.length)) {
                bestData = fallback;
            }
            CGImageRelease(thumb800);
        }
    }

    CFRelease(src);
    return bestData;
}

static NSArray *CompressImagesFromPaths(NSArray *imagePaths) {
    if (![imagePaths isKindOfClass:NSArray.class] || !imagePaths.count) return @[];
    NSMutableArray *dataURLs = [NSMutableArray arrayWithCapacity:kDeepSeekMaxImages];
    NSUInteger inspected = 0;
    for (id raw in imagePaths) {
        if (inspected >= kDeepSeekMaxImages || dataURLs.count >= kDeepSeekMaxImages) break;
        inspected++;
        unsigned long long origSize = 0;
        NSString *canon = ResolveSafeAttachmentPath(raw, &origSize);
        if (!canon) continue;
        @autoreleasepool {
            NSData *jpegData = CompressImageFileAtPath(canon);
            if (jpegData.length > 0) {
                NSLog(@"AirImessage7 image compressed: orig=%llu bytes -> jpeg=%lu bytes",
                      origSize, (unsigned long)jpegData.length);
                NSString *b64 = [jpegData base64EncodedStringWithOptions:0];
                if (b64.length > 0) {
                    [dataURLs addObject:[NSString stringWithFormat:@"data:image/jpeg;base64,%@", b64]];
                }
            }
        }
    }
    if (inspected > 0) {
        NSLog(@"AirImessage7 image batch prepared: count=%lu/%lu",
              (unsigned long)dataURLs.count, (unsigned long)inspected);
    }
    return dataURLs;
}

static NSString *CallDeepSeekAPI(NSDictionary *cfg, NSString *prompt, NSArray *imageDataURLs) {
    NSString *cleanPrompt = [prompt isKindOfClass:NSString.class]
        ? [prompt stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""]
        : @"";
    NSString *trimmedPrompt = [cleanPrompt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (imageDataURLs.count > 0 && !trimmedPrompt.length) {
        cleanPrompt = @"请分析这张图片并用简洁的 Markdown 回复。";
    }
    if (![cfg isKindOfClass:NSDictionary.class] || (!cleanPrompt.length && !imageDataURLs.count)) {
        return @"DeepSeek 请求参数无效。";
    }
    NSString *rawUrl = [cfg[@"llmUrl"] isKindOfClass:NSString.class] ? cfg[@"llmUrl"] : @"";
    NSString *rawKey = [cfg[@"llmApiKey"] isKindOfClass:NSString.class] ? cfg[@"llmApiKey"] : @"";
    NSString *rawModel = [cfg[@"llmModel"] isKindOfClass:NSString.class] ? cfg[@"llmModel"] : @"deepseek-flash";

    NSString *apiKey = [rawKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *model = [rawModel stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *endpoint = BuildDeepSeekEndpoint(rawUrl);

    NSURL *url = endpoint.length ? [NSURL URLWithString:endpoint] : nil;
    if (!url || !url.host.length ||
        (![url.scheme.lowercaseString isEqualToString:@"http"] &&
         ![url.scheme.lowercaseString isEqualToString:@"https"])) {
        return @"DeepSeek 配置错误：llmUrl 无效。";
    }
    if (!apiKey.length) {
        return @"DeepSeek 尚未配置 llmApiKey，请先填写配置 JSON。";
    }
    if (!model.length) {
        return @"DeepSeek 配置错误：llmModel 无效。";
    }

    id userContent = cleanPrompt;
    if (imageDataURLs.count > 0) {
        NSMutableArray *parts = [NSMutableArray arrayWithCapacity:1 + imageDataURLs.count];
        [parts addObject:@{@"type": @"text", @"text": cleanPrompt}];
        for (NSString *dataURL in imageDataURLs) {
            if ([dataURL isKindOfClass:NSString.class] && dataURL.length > 0) {
                [parts addObject:@{
                    @"type": @"image_url",
                    @"image_url": @{@"url": dataURL}
                }];
            }
        }
        userContent = parts;
    }

    const NSTimeInterval timeoutSec = 60.0;
    NSDictionary *payload = @{
        @"model": model,
        @"messages": @[
            @{@"role": @"system", @"content": kDeepSeekSystemPrompt},
            @{@"role": @"user", @"content": userContent}
        ],
        @"stream": @NO
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!bodyData) {
        return @"DeepSeek 请求体序列化失败。";
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:timeoutSec];
    req.HTTPMethod = @"POST";
    req.HTTPBody = bodyData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];

    NSURLSessionConfiguration *sessionCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionCfg.timeoutIntervalForRequest = timeoutSec;
    sessionCfg.timeoutIntervalForResource = timeoutSec;
    sessionCfg.URLCache = nil;
    sessionCfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionCfg];

    __block NSData *respData = nil;
    __block NSURLResponse *respObj = nil;
    __block NSError *respErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        respData = data;
        respObj = response;
        respErr = error;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];

    long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(62 * NSEC_PER_SEC)));
    if (waitRes != 0) {
        [session invalidateAndCancel];
        return @"DeepSeek 请求超时，请稍后重试。";
    }
    [session finishTasksAndInvalidate];

    if (respErr) {
        if (respErr.code == NSURLErrorTimedOut) {
            return @"DeepSeek 请求超时，请稍后重试。";
        }
        return [NSString stringWithFormat:@"DeepSeek 网络请求失败（错误码 %ld）。", (long)respErr.code];
    }

    NSInteger statusCode = [respObj isKindOfClass:NSHTTPURLResponse.class]
        ? [(NSHTTPURLResponse *)respObj statusCode]
        : 0;
    id parsed = respData.length ? [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil] : nil;

    if (statusCode < 200 || statusCode >= 300) {
        NSString *detail = @"";
        if ([parsed isKindOfClass:NSDictionary.class]) {
            id errObj = parsed[@"error"];
            NSString *rawErr = nil;
            if ([errObj isKindOfClass:NSDictionary.class] && [errObj[@"message"] isKindOfClass:NSString.class]) {
                rawErr = errObj[@"message"];
            } else if ([errObj isKindOfClass:NSString.class]) {
                rawErr = (NSString *)errObj;
            } else if ([parsed[@"message"] isKindOfClass:NSString.class]) {
                rawErr = parsed[@"message"];
            }
            if (rawErr.length) {
                NSString *clean = RedactSecretInMessage(rawErr, rawKey);
                if (clean.length > 160) clean = [clean substringToIndex:160];
                if (clean.length) detail = [NSString stringWithFormat:@"：%@", clean];
            }
        }
        return [NSString stringWithFormat:@"DeepSeek 接口返回错误（HTTP %ld）%@", (long)statusCode, detail];
    }

    if (![parsed isKindOfClass:NSDictionary.class]) {
        return @"DeepSeek 响应解析失败。";
    }
    id choices = parsed[@"choices"];
    if (![choices isKindOfClass:NSArray.class] || ![choices count]) {
        return @"DeepSeek 未返回有效回复。";
    }
    id first = [choices firstObject];
    id message = [first isKindOfClass:NSDictionary.class] ? first[@"message"] : nil;
    id content = [message isKindOfClass:NSDictionary.class] ? message[@"content"] : nil;
    if (![content isKindOfClass:NSString.class] || ![content length]) {
        return @"DeepSeek 返回内容为空。";
    }
    return TruncateUTF8ForFrame((NSString *)content);
}

static NSString *HandleCommand(NSData *data, JSContext *js, int clientFd) {
    if (!data) return nil;
    id request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![request isKindOfClass:NSDictionary.class]) return nil;
    NSString *account = request[@"account"];
    NSString *text = [request[@"text"] isKindOfClass:NSString.class] ? request[@"text"] : @"";
    NSString *action = [request[@"action"] isKindOfClass:NSString.class] ? request[@"action"] : nil;
    NSArray *imagePaths = [request[@"imagePaths"] isKindOfClass:NSArray.class] ? request[@"imagePaths"] : nil;
    if (![account isKindOfClass:NSString.class]) return nil;
    BOOL isDeepSeek = [account isEqualToString:@"deepseek@airimessage7"];
    BOOL isInitAction = (isDeepSeek && [action isEqualToString:@"init"]);
    BOOL hasImages = (isDeepSeek && imagePaths.count > 0);
    if (!isInitAction && !hasImages && !text.length) return nil;
    if (![[NSString stringWithContentsOfFile:STATE encoding:NSUTF8StringEncoding error:nil] boolValue]) return nil;

    if ([account isEqualToString:@"test@airimessage7"]) {
        BOOL err = NO;
        NSString *md = EnsureAndReadFile(TEST_MD_PATH, kDefaultTestMarkdown, 0644, &err);
        if (err || !md.length) return @"测试文件不存在或无法读取。";
        return TruncateUTF8ForFrame(md);
    }

    if (isDeepSeek) {
        SetTimeoutsSeconds(clientFd, 70);
        BOOL err = NO;
        NSString *current = EnsureAndReadFile(DEEPSEEK_CONFIG_PATH, kDefaultDeepSeekJson, 0600, &err);
        if (err || !current) return @"配置文件不存在或无法读取。";
        if (isInitAction) {
            return current;
        }
        NSString *cleanText = [text stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""];
        NSString *trimmedClean = [cleanText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!hasImages && !trimmedClean.length) {
            return @"未收到有效文字或图片内容。";
        }
        pthread_mutex_lock(&gJsMutex);
        NSDictionary *result = [[js[@"configCommand"] callWithArguments:@[account, cleanText, current, @(hasImages)]] toDictionary];
        pthread_mutex_unlock(&gJsMutex);

        if (result[@"write"]) {
            NSData *next = [result[@"write"] dataUsingEncoding:NSUTF8StringEncoding];
            if (!next.length || next.length > MAX_FRAME) return @"配置过大，未修改。";
            pthread_mutex_lock(&gFileMutex);
            BOOL saved = AtomicWriteDataLocked(DEEPSEEK_CONFIG_PATH, next, 0600);
            pthread_mutex_unlock(&gFileMutex);
            return saved ? @"收到！" : @"保存失败。";
        }
        if ([result[@"callDeepSeek"] boolValue]) {
            NSDictionary *cfg = [result[@"config"] isKindOfClass:NSDictionary.class] ? result[@"config"] : nil;
            NSString *prompt = [result[@"prompt"] isKindOfClass:NSString.class] ? result[@"prompt"] : cleanText;
            NSArray *imageDataURLs = nil;
            if (hasImages) {
                imageDataURLs = CompressImagesFromPaths(imagePaths);
                if (!imageDataURLs.count) {
                    return @"未能读取或压缩所选图片，请确认图片格式有效后重试。";
                }
            }
            return CallDeepSeekAPI(cfg, prompt, imageDataURLs);
        }
        return result[@"reply"] ?: result[@"error"] ?: @"配置校验失败。";
    }

    NSString *path = (@{@"config@airbanner7": @"/var/mobile/Library/AirBanner7/config.json",
                        @"config@airvoice7": @"/var/mobile/Library/AirVoice7/config.json"})[account];
    if (!path) return nil;

    BOOL fileErr = NO;
    NSString *current = EnsureAndReadFile(path, nil, 0644, &fileErr);
    if (fileErr) return @"配置文件不存在或无法读取。";
    if (!current) return @"无法读取配置。";

    pthread_mutex_lock(&gJsMutex);
    NSDictionary *result = [[js[@"configCommand"] callWithArguments:@[account, text, current]] toDictionary];
    pthread_mutex_unlock(&gJsMutex);

    if (!result[@"write"]) return result[@"reply"] ?: result[@"error"] ?: @"配置校验失败。";
    NSData *next = [result[@"write"] dataUsingEncoding:NSUTF8StringEncoding];
    if (!next.length || next.length > MAX_FRAME) return @"配置过大，未修改。";
    pthread_mutex_lock(&gFileMutex);
    BOOL ok = AtomicWriteDataLocked(path, next, 0600);
    pthread_mutex_unlock(&gFileMutex);
    return ok ? @"收到！" : @"保存失败。";
}

int main(void) {
    @autoreleasepool {
        JSContext *js = [JSContext new];
        static const unsigned char source[] = {
#include "config.inc"
        };
        [js evaluateScript:[NSString stringWithUTF8String:(const char *)source]];
        if (js.exception) return 1;
        int token, request;
        if (notify_register_check(APP_NOTIFY_PREFIX ".state", &token) != NOTIFY_STATUS_OK) return 1;
        __block BOOL active = [[NSString stringWithContentsOfFile:STATE encoding:NSUTF8StringEncoding error:nil] boolValue];
        notify_set_state(token, active);
        notify_post(APP_NOTIFY_PREFIX ".state");
        dispatch_queue_t queue = dispatch_queue_create(APP_NOTIFY_PREFIX ".state", DISPATCH_QUEUE_SERIAL);
        if (notify_register_dispatch(APP_NOTIFY_PREFIX ".toggle", &request, queue, ^(int t) {
            @autoreleasepool {
                (void)t;
                BOOL next = !active;
                if (![(next ? @"1" : @"0") writeToFile:STATE atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                    NSLog(@"AirImessage7 state write failed");
                    return;
                }
                active = next;
                notify_set_state(token, active);
                notify_post(APP_NOTIFY_PREFIX ".state");
            }
        }) != NOTIFY_STATUS_OK) return 1;

        umask(0077);
        int server = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = CONFIG_SOCKET};
        unlink(CONFIG_SOCKET);
        if (server < 0 || bind(server, (struct sockaddr *)&address, sizeof(address)) || listen(server, 16)) return 1;

        dispatch_queue_t workerQueue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        for (;;) @autoreleasepool {
            int fd = accept(server, NULL, NULL);
            if (fd < 0) { if (errno == EINTR) continue; return 1; }
            SetTimeouts(fd);
            uid_t uid;
            gid_t gid;
            if (getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()) {
                dispatch_async(workerQueue, ^{
                    @autoreleasepool {
                        NSString *reply = HandleCommand(ReadFrame(fd), js, fd);
                        if (reply) {
                            SendFrame(fd, [reply dataUsingEncoding:NSUTF8StringEncoding]);
                        }
                        close(fd);
                    }
                });
            } else {
                close(fd);
            }
        }
    }
}

#import "AirTextKitHooks.h"
#import "AirRichTextRenderer.h"
#import "AirMathAttachment.h"
#import "AirMathDrawing.h"
#include "air_math_layout_core.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <substrate.h>
#include <dlfcn.h>
#include <math.h>
#include <string.h>

@interface NSObject (AirTextKitPrivate)
- (id)textView;
- (NSAttributedString *)attributedText;
- (void)setAttributedText:(NSAttributedString *)attributedText;
- (void)setContainsHyperlink:(BOOL)containsHyperlink;
- (double)textViewWidthForWidth:(double)width;
- (void)configureForMessagePart:(id)part;
- (void)prepareForDisplay;
- (void)prepareForReuse;
- (CGSize)sizeThatFits:(CGSize)size textAlignmentInsets:(UIEdgeInsets *)insets;
- (CGSize)sizeThatFits:(CGSize)size textAlignmentInsets:(UIEdgeInsets *)insets isSingleLine:(BOOL *)isSingleLine;
- (id)delegate;
- (id)parentMessage;
- (id)conversation;
- (id)chat;
- (NSString *)chatIdentifier;
- (NSString *)address;
- (id)sender;
- (NSString *)rawAddress;
- (NSString *)originalAddress;
- (NSArray *)recipients;
- (NSArray *)participants;
- (NSString *)ID;
- (NSAttributedString *)text;
- (void)setText:(NSAttributedString *)text;
- (id)pasteboardItems;
- (id)compositionRepresentation;
- (void)balloonView:(id)balloonView copy:(id)sender;
@end

static const char kAirOriginalAttrTextKey = 0;
static const char kAirProtectedConfigKey = 0;
static const char kAirChatIdentifierKey = 0;
static const char kAirOutgoingFlagKey = 0;
static const char kAirMeasuredSizeKey = 0;
static const char kAirMeasuredTargetWidthKey = 0;

static Class gCKTextBalloonViewClass = Nil;
static Class gCKBalloonTextViewClass = Nil;
static Class gCKTextMessagePartClass = Nil;
static Class gCKTranscriptCVCClass = Nil;

static AirTextKitHooksStats gHookStats = {0};
static NSMutableArray *gHookInstallRecords = nil;

static BOOL AirIsMobileSMSProcess(void) {
    static BOOL isSMS = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSString *procName = [[NSProcessInfo processInfo] processName] ?: @"";
        isSMS = ([bundleId isEqualToString:@"com.apple.MobileSMS"] ||
                 [procName isEqualToString:@"MobileSMS"]);
    });
    return isSMS;
}

static void AirRecordHookStatus(Class cls, SEL sel, const char *encoding, BOOL installed, const char *reason) {
    if (!gHookInstallRecords) {
        gHookInstallRecords = [[NSMutableArray alloc] init];
    }
    NSString *entry = [NSString stringWithFormat:@"%@ %@ [%s] -> %@ (%s)",
                       cls ? NSStringFromClass(cls) : @"(nil)",
                       sel ? NSStringFromSelector(sel) : @"(nil)",
                       encoding ? encoding : "missing",
                       installed ? @"OK" : @"SKIP",
                       reason ? reason : ""];
    [gHookInstallRecords addObject:entry];
    AirRichTextDiagLog(AIR_LOG_TAG_RICHTEXT, @"hook %@", entry);
}

static BOOL AirCheckTypeToken(const char *actual, const char *expectedPrefix) {
    if (!actual || !expectedPrefix) return NO;
    if (strcmp(expectedPrefix, "B") == 0) {
        return actual[0] == 'B' || actual[0] == 'c';
    }
    if (strcmp(expectedPrefix, "^B") == 0) {
        return actual[0] == '^' && (actual[1] == 'B' || actual[1] == 'c');
    }
    if (strcmp(expectedPrefix, "CGSize") == 0) {
        return actual[0] == '{' && strncmp(actual, "{CGSize=", 8) == 0;
    }
    if (strcmp(expectedPrefix, "^UIEdgeInsets") == 0) {
        return actual[0] == '^' && strncmp(actual, "^{UIEdgeInsets=", 15) == 0;
    }
    if (strcmp(expectedPrefix, "v") == 0 ||
        strcmp(expectedPrefix, "@") == 0 ||
        strcmp(expectedPrefix, ":") == 0) {
        return actual[0] == expectedPrefix[0];
    }
    return strncmp(actual, expectedPrefix, strlen(expectedPrefix)) == 0;
}

static BOOL AirInstallCheckedHook(Class cls,
                                  SEL sel,
                                  IMP hookImp,
                                  IMP *origOut,
                                  const char *retExpected,
                                  const char *const *argExpected,
                                  unsigned int extraArgCount) {
    if (!cls || !sel || !hookImp || !origOut) {
        AirRecordHookStatus(cls, sel, NULL, NO, "null-param");
        return NO;
    }
    if (*origOut != NULL) {
        return YES;
    }
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        AirRecordHookStatus(cls, sel, NULL, NO, "missing-method");
        return NO;
    }
    const char *encoding = method_getTypeEncoding(m);
    unsigned int numArgs = method_getNumberOfArguments(m);
    if (numArgs != extraArgCount + 2u) {
        AirRecordHookStatus(cls, sel, encoding, NO, "arg-count-mismatch");
        return NO;
    }
    char retBuf[128] = {0};
    method_getReturnType(m, retBuf, sizeof(retBuf));
    if (!AirCheckTypeToken(retBuf, retExpected)) {
        AirRecordHookStatus(cls, sel, encoding, NO, "return-type-mismatch");
        return NO;
    }
    for (unsigned int i = 0; i < extraArgCount; i++) {
        char argBuf[128] = {0};
        method_getArgumentType(m, i + 2u, argBuf, sizeof(argBuf));
        if (!AirCheckTypeToken(argBuf, argExpected[i])) {
            AirRecordHookStatus(cls, sel, encoding, NO, "arg-type-mismatch");
            return NO;
        }
    }
    MSHookMessageEx(cls, sel, hookImp, origOut);
    BOOL ok = (*origOut != NULL);
    AirRecordHookStatus(cls, sel, encoding, ok, ok ? "arm64-abi-verified" : "hook-failed");
    return ok;
}

static BOOL AirStringMatchesProtectedAccount(NSString *candidate) {
    if (![candidate isKindOfClass:[NSString class]] || candidate.length == 0) {
        return NO;
    }
    return AirRichTextIsProtectedConfigAccount(candidate);
}

static BOOL AirInvokeBoolSelector(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return NO;
    BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))[target methodForSelector:sel];
    return fn ? (fn(target, sel) ? YES : NO) : NO;
}

static NSString *AirExtractChatIdentifierFromMessage(id msg, BOOL *outProtected, BOOL *outHasOutgoing, BOOL *outOutgoing) {
    if (!msg) return nil;
    NSString *firstId = nil;

    SEL outgoingSel = NSSelectorFromString(@"isOutgoing");
    if ([msg respondsToSelector:outgoingSel]) {
        if (outHasOutgoing) *outHasOutgoing = YES;
        if (outOutgoing) *outOutgoing = AirInvokeBoolSelector(msg, outgoingSel);
    }

    if ([msg respondsToSelector:@selector(address)]) {
        NSString *addr = [msg address];
        if ([addr isKindOfClass:[NSString class]] && addr.length > 0) {
            if (!firstId) firstId = addr;
            if (AirStringMatchesProtectedAccount(addr) && outProtected) *outProtected = YES;
        }
    }
    if ([msg respondsToSelector:@selector(sender)]) {
        id senderObj = [msg sender];
        if ([senderObj respondsToSelector:@selector(rawAddress)]) {
            NSString *raw = [senderObj rawAddress];
            if ([raw isKindOfClass:[NSString class]] && raw.length > 0) {
                if (!firstId) firstId = raw;
                if (AirStringMatchesProtectedAccount(raw) && outProtected) *outProtected = YES;
            }
        }
        if ([senderObj respondsToSelector:@selector(originalAddress)]) {
            NSString *origAddr = [senderObj originalAddress];
            if ([origAddr isKindOfClass:[NSString class]] && origAddr.length > 0) {
                if (!firstId) firstId = origAddr;
                if (AirStringMatchesProtectedAccount(origAddr) && outProtected) *outProtected = YES;
            }
        }
    }
    if ([msg respondsToSelector:@selector(recipients)]) {
        NSArray *recips = [msg recipients];
        if ([recips isKindOfClass:[NSArray class]]) {
            for (id r in recips) {
                if ([r isKindOfClass:[NSString class]]) {
                    if (!firstId) firstId = (NSString *)r;
                    if (AirStringMatchesProtectedAccount((NSString *)r) && outProtected) *outProtected = YES;
                } else {
                    if ([r respondsToSelector:@selector(rawAddress)]) {
                        NSString *raw = [r rawAddress];
                        if (!firstId) firstId = raw;
                        if (AirStringMatchesProtectedAccount(raw) && outProtected) *outProtected = YES;
                    }
                    if ([r respondsToSelector:@selector(originalAddress)]) {
                        NSString *origAddr = [r originalAddress];
                        if (!firstId) firstId = origAddr;
                        if (AirStringMatchesProtectedAccount(origAddr) && outProtected) *outProtected = YES;
                    }
                }
            }
        }
    }
    if ([msg respondsToSelector:@selector(conversation)]) {
        id conv = [msg conversation];
        if (conv && [conv respondsToSelector:@selector(chat)]) {
            id chat = [conv chat];
            if (chat && [chat respondsToSelector:@selector(chatIdentifier)]) {
                NSString *cid = [chat chatIdentifier];
                if ([cid isKindOfClass:[NSString class]] && cid.length > 0) {
                    if (!firstId) firstId = cid;
                    if (AirStringMatchesProtectedAccount(cid) && outProtected) *outProtected = YES;
                }
            }
            if (chat && [chat respondsToSelector:@selector(participants)]) {
                NSArray *parts = [chat participants];
                if ([parts isKindOfClass:[NSArray class]]) {
                    for (id p in parts) {
                        if ([p respondsToSelector:@selector(ID)]) {
                            NSString *pid = [p ID];
                            if (!firstId) firstId = pid;
                            if (AirStringMatchesProtectedAccount(pid) && outProtected) *outProtected = YES;
                        }
                    }
                }
            }
        }
    }
    return firstId;
}

static UITextView *AirBalloonTextViewForObject(id view) {
    if (!view) return nil;
    if (gCKBalloonTextViewClass && [view isKindOfClass:gCKBalloonTextViewClass]) {
        return (UITextView *)view;
    }
    if ([view respondsToSelector:@selector(textView)]) {
        id tv = [view textView];
        if ([tv isKindOfClass:[UITextView class]]) {
            return (UITextView *)tv;
        }
    }
    return nil;
}

static void AirBindBalloonLayoutManager(id view, BOOL enabled) {
    UITextView *tv = AirBalloonTextViewForObject(view);
    if (!tv || ![tv respondsToSelector:@selector(layoutManager)]) return;
    NSLayoutManager *lm = tv.layoutManager;
    if (![lm isKindOfClass:[NSLayoutManager class]]) return;
    AirMathDrawingEnsureHookForLayoutManager(lm);
    AirMathDrawingMarkLayoutManagerEnabled(lm, enabled);
}

static void AirClearBalloonLayoutManagerState(id view) {
    UITextView *tv = AirBalloonTextViewForObject(view);
    if (!tv || ![tv respondsToSelector:@selector(layoutManager)]) return;
    NSLayoutManager *lm = tv.layoutManager;
    if (![lm isKindOfClass:[NSLayoutManager class]]) return;
    AirMathDrawingClearLayoutManagerState(lm);
}

static BOOL AirResolveBalloonMetadata(id view, NSString **outChatId, BOOL *outIsOutgoing) {
    BOOL isProtected = NO;
    BOOL outgoing = NO;
    BOOL hasOutgoing = NO;
    NSString *chatId = nil;

    NSNumber *protNum = objc_getAssociatedObject(view, &kAirProtectedConfigKey);
    if ([protNum isKindOfClass:[NSNumber class]]) {
        isProtected = [protNum boolValue];
    }
    NSString *storedChat = objc_getAssociatedObject(view, &kAirChatIdentifierKey);
    if ([storedChat isKindOfClass:[NSString class]] && storedChat.length > 0) {
        chatId = storedChat;
        if (AirStringMatchesProtectedAccount(chatId)) {
            isProtected = YES;
        }
    }
    NSNumber *outNum = objc_getAssociatedObject(view, &kAirOutgoingFlagKey);
    if ([outNum isKindOfClass:[NSNumber class]]) {
        outgoing = [outNum boolValue];
        hasOutgoing = YES;
    }

    if (!isProtected || !chatId) {
        id balloon = view;
        if (gCKBalloonTextViewClass && [view isKindOfClass:gCKBalloonTextViewClass] && [view isKindOfClass:[UIView class]]) {
            for (UIView *sv = [(UIView *)view superview]; sv != nil; sv = sv.superview) {
                if (gCKTextBalloonViewClass && [sv isKindOfClass:gCKTextBalloonViewClass]) {
                    balloon = sv;
                    break;
                }
            }
        }
        if (balloon != view) {
            NSNumber *bProt = objc_getAssociatedObject(balloon, &kAirProtectedConfigKey);
            if ([bProt boolValue]) isProtected = YES;
            NSString *bChat = objc_getAssociatedObject(balloon, &kAirChatIdentifierKey);
            if (!chatId && [bChat isKindOfClass:[NSString class]]) {
                chatId = bChat;
                if (AirStringMatchesProtectedAccount(chatId)) isProtected = YES;
            }
            NSNumber *bOut = objc_getAssociatedObject(balloon, &kAirOutgoingFlagKey);
            if (!hasOutgoing && [bOut isKindOfClass:[NSNumber class]]) {
                outgoing = [bOut boolValue];
                hasOutgoing = YES;
            }
        }

        if ([balloon respondsToSelector:@selector(delegate)]) {
            id del = [balloon delegate];
            if (del && [del respondsToSelector:@selector(conversation)]) {
                id conv = [del conversation];
                if (conv && [conv respondsToSelector:@selector(chat)]) {
                    id chat = [conv chat];
                    if (chat && [chat respondsToSelector:@selector(chatIdentifier)]) {
                        id rawCid = [chat chatIdentifier];
                        if ([rawCid isKindOfClass:[NSString class]] && [(NSString *)rawCid length] > 0) {
                            NSString *cid = (NSString *)rawCid;
                            if (!chatId) chatId = cid;
                            if (AirStringMatchesProtectedAccount(cid)) isProtected = YES;
                        }
                    }
                }
            }
        }
    }

    if (!hasOutgoing) {
        SEL oriSel = NSSelectorFromString(@"orientation");
        for (id cur = view; cur != nil; cur = ([cur isKindOfClass:[UIView class]] ? [(UIView *)cur superview] : nil)) {
            if ([cur respondsToSelector:oriSel]) {
                outgoing = AirInvokeBoolSelector(cur, oriSel);
                hasOutgoing = YES;
                break;
            }
        }
    }

    if (outChatId) *outChatId = chatId;
    if (outIsOutgoing) *outIsOutgoing = outgoing;
    return isProtected;
}

static id AirAttrAtZero(NSAttributedString *attrStr, NSString *attrName) {
    if (![attrStr isKindOfClass:[NSAttributedString class]] || attrStr.length == 0 || !attrName) {
        return nil;
    }
    return [attrStr attribute:attrName atIndex:0 effectiveRange:NULL];
}

static CGFloat gLastKnownScreenBucketWidth = 0.0;
static BOOL gInSizeThatFits = NO;

static CGFloat AirComputeAvailableTextWidth(id view, CGFloat proposedOuterWidth, BOOL isDirectTextView) {
    UITextView *tv = AirBalloonTextViewForObject(view);
    CGFloat w = proposedOuterWidth;

    if (!isDirectTextView) {
        if (w <= 1.0 && [view isKindOfClass:[UIView class]]) {
            w = [(UIView *)view bounds].size.width;
        }
        if (w > 1.0 && [view respondsToSelector:@selector(textViewWidthForWidth:)]) {
            double (*fn)(id, SEL, double) = (double (*)(id, SEL, double))[view methodForSelector:@selector(textViewWidthForWidth:)];
            double tvWidth = fn ? fn(view, @selector(textViewWidthForWidth:), (double)w) : (double)w;
            if (tvWidth > 1.0) {
                w = (CGFloat)tvWidth;
            }
        }
    } else if (w <= 1.0 && tv) {
        w = tv.bounds.size.width;
    }

    if (w <= 1.0) {
        /* kAirMeasuredTargetWidthKey already stores quantized inner availableWidth (post-inset). */
        NSNumber *prevInner = objc_getAssociatedObject(view, &kAirMeasuredTargetWidthKey);
        if ([prevInner isKindOfClass:[NSNumber class]] && [prevInner doubleValue] > 40.0) {
            return (CGFloat)air_richtext_quantize_width([prevInner doubleValue]);
        }
        if (gLastKnownScreenBucketWidth > 40.0) {
            return gLastKnownScreenBucketWidth;
        }
        return (CGFloat)air_richtext_quantize_width(AIR_MATH_DEFAULT_MAX_WIDTH);
    }

    if (tv) {
        UIEdgeInsets inset = tv.textContainerInset;
        CGFloat pad = tv.textContainer ? tv.textContainer.lineFragmentPadding : 0.0;
        CGFloat inner = w - inset.left - inset.right - (pad * 2.0);
        if (inner > 40.0) {
            w = inner;
        }
    }

    CGFloat bucket = (w > 40.0)
        ? (CGFloat)air_richtext_quantize_width((double)w)
        : (CGFloat)air_richtext_quantize_width(AIR_MATH_DEFAULT_MAX_WIDTH);
    if (bucket > 40.0) {
        gLastKnownScreenBucketWidth = bucket;
    }
    return bucket;
}

static NSAttributedString *AirOriginalAttributedTextForView(id view, NSAttributedString *candidate) {
    NSAttributedString *stored = objc_getAssociatedObject(view, &kAirOriginalAttrTextKey);
    if ([stored isKindOfClass:[NSAttributedString class]]) {
        return stored;
    }
    if ([candidate isKindOfClass:[NSAttributedString class]] && candidate.length > 0) {
        if (AirAttrAtZero(candidate, kAirRichTextRenderedAttributeName) == nil) {
            return candidate;
        }
        NSString *source = AirAttrAtZero(candidate, kAirRichTextSourceTextAttributeName);
        if ([source isKindOfClass:[NSString class]]) {
            NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
            UIFont *f = AirAttrAtZero(candidate, NSFontAttributeName);
            UIColor *c = AirAttrAtZero(candidate, NSForegroundColorAttributeName);
            if (f) attrs[NSFontAttributeName] = f;
            if (c) attrs[NSForegroundColorAttributeName] = c;
            return [[NSAttributedString alloc] initWithString:source attributes:attrs];
        }
    }
    return candidate;
}

static NSAttributedString *AirRenderForView(id view,
                                            NSAttributedString *incoming,
                                            CGFloat availableWidth,
                                            BOOL forceWidthRefresh) {
    if (!AirIsMobileSMSProcess() || !AirRichTextIsEnabled()) {
        return incoming;
    }
    if (![incoming isKindOfClass:[NSAttributedString class]] || incoming.length == 0) {
        return incoming;
    }

    NSString *chatId = nil;
    BOOL isOutgoing = NO;
    BOOL isProtected = AirResolveBalloonMetadata(view, &chatId, &isOutgoing);
    if (isProtected) {
        gHookStats.configAccountBypassHits++;
        AirBindBalloonLayoutManager(view, NO);
        NSAttributedString *origAttr = AirOriginalAttributedTextForView(view, incoming);
        return origAttr ?: incoming;
    }

    AirBindBalloonLayoutManager(view, YES);

    if (!forceWidthRefresh &&
        [[AirRichTextRenderer sharedRenderer] isAlreadyRendered:incoming forAvailableWidth:availableWidth]) {
        return incoming;
    }

    NSAttributedString *rawAttr = AirOriginalAttributedTextForView(view, incoming);
    if (![rawAttr isKindOfClass:[NSAttributedString class]] || rawAttr.length == 0) {
        return incoming;
    }

    if (AirAttrAtZero(incoming, kAirRichTextRenderedAttributeName) == nil) {
        NSAttributedString *rawCopy = [incoming copy];
        objc_setAssociatedObject(view, &kAirOriginalAttrTextKey, rawCopy, OBJC_ASSOCIATION_COPY_NONATOMIC);
        UITextView *tv = AirBalloonTextViewForObject(view);
        if (tv && tv != view) {
            objc_setAssociatedObject(tv, &kAirOriginalAttrTextKey, rawCopy, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        rawAttr = rawCopy;
    }

    UITextView *tv = AirBalloonTextViewForObject(view);
    UIFont *baseFont = AirAttrAtZero(rawAttr, NSFontAttributeName);
    if (![baseFont isKindOfClass:[UIFont class]] && tv && [tv.font isKindOfClass:[UIFont class]]) {
        baseFont = tv.font;
    }
    if (![baseFont isKindOfClass:[UIFont class]]) {
        baseFont = [UIFont systemFontOfSize:16.0f];
    }

    UIColor *baseColor = AirAttrAtZero(rawAttr, NSForegroundColorAttributeName);
    if (![baseColor isKindOfClass:[UIColor class]] && tv && [tv.textColor isKindOfClass:[UIColor class]]) {
        baseColor = tv.textColor;
    }
    if (![baseColor isKindOfClass:[UIColor class]]) {
        baseColor = nil;
    }

    AirRichTextRenderContext *ctx = [AirRichTextRenderContext contextWithBaseFont:baseFont
                                                                          textColor:baseColor
                                                                           outgoing:isOutgoing
                                                                     availableWidth:availableWidth
                                                                     chatIdentifier:chatId];

    NSAttributedString *rendered = [[AirRichTextRenderer sharedRenderer] renderAttributedString:rawAttr context:ctx];
    if (![rendered isKindOfClass:[NSAttributedString class]] || rendered.length == 0) {
        return rawAttr;
    }
    return rendered;
}

static void (*orig_CKTextBalloonView_configureForMessagePart)(id, SEL, id) = NULL;
static void (*orig_CKTextBalloonView_setAttributedText)(id, SEL, id) = NULL;
static void (*orig_CKTextBalloonView_prepareForDisplay)(id, SEL) = NULL;
static void (*orig_CKTextBalloonView_prepareForReuse)(id, SEL) = NULL;
static CGSize (*orig_CKTextBalloonView_sizeThatFitsInsets)(id, SEL, CGSize, UIEdgeInsets *) = NULL;

static void (*orig_CKBalloonTextView_setAttributedText)(id, SEL, id) = NULL;
static CGSize (*orig_CKBalloonTextView_sizeThatFitsInsetsSingle)(id, SEL, CGSize, UIEdgeInsets *, BOOL *) = NULL;

static id (*orig_CKTextMessagePart_pasteboardItems)(id, SEL) = NULL;
static id (*orig_CKTextMessagePart_compositionRepresentation)(id, SEL) = NULL;
static void (*orig_CKTranscriptCVC_balloonViewCopy)(id, SEL, id, id) = NULL;

static void AirClearBalloonAssociatedState(id view) {
    if (!view) return;
    objc_setAssociatedObject(view, &kAirOriginalAttrTextKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(view, &kAirProtectedConfigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kAirChatIdentifierKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(view, &kAirOutgoingFlagKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kAirMeasuredSizeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kAirMeasuredTargetWidthKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void AirApplyRenderedToTextBalloon(id self, NSAttributedString *rendered, BOOL allowHyperlinkMutation) {
    if (!rendered) return;
    if (allowHyperlinkMutation && !gInSizeThatFits && [self respondsToSelector:@selector(setContainsHyperlink:)]) {
        BOOL hasLink = [[AirRichTextRenderer sharedRenderer] attributedStringContainsHyperlink:rendered];
        if (hasLink) {
            [self setContainsHyperlink:YES];
        }
    }
    if (orig_CKTextBalloonView_setAttributedText) {
        orig_CKTextBalloonView_setAttributedText(self, @selector(setAttributedText:), rendered);
    }
}

static void hook_CKTextBalloonView_configureForMessagePart(id self, SEL _cmd, id part) {
    if (!AirIsMobileSMSProcess() || (gCKTextBalloonViewClass && ![self isKindOfClass:gCKTextBalloonViewClass])) {
        if (orig_CKTextBalloonView_configureForMessagePart) {
            orig_CKTextBalloonView_configureForMessagePart(self, _cmd, part);
        }
        return;
    }

    @try {
        AirClearBalloonAssociatedState(self);
        UITextView *tv = AirBalloonTextViewForObject(self);
        if (tv && tv != self) {
            AirClearBalloonAssociatedState(tv);
        }

        BOOL isProtected = NO;
        BOOL hasOutgoing = NO;
        BOOL isOutgoing = NO;
        NSString *chatId = nil;

        if (part) {
            SEL outgoingSel = NSSelectorFromString(@"isOutgoing");
            if ([part respondsToSelector:outgoingSel]) {
                hasOutgoing = YES;
                isOutgoing = AirInvokeBoolSelector(part, outgoingSel);
            }
            if ([part respondsToSelector:@selector(parentMessage)]) {
                id parentMsg = [part parentMessage];
                chatId = AirExtractChatIdentifierFromMessage(parentMsg, &isProtected, &hasOutgoing, &isOutgoing);
            }
        }

        objc_setAssociatedObject(self, &kAirProtectedConfigKey, @(isProtected), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (chatId) {
            objc_setAssociatedObject(self, &kAirChatIdentifierKey, chatId, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        if (hasOutgoing) {
            objc_setAssociatedObject(self, &kAirOutgoingFlagKey, @(isOutgoing), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (tv && tv != self) {
            objc_setAssociatedObject(tv, &kAirProtectedConfigKey, @(isProtected), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (chatId) {
                objc_setAssociatedObject(tv, &kAirChatIdentifierKey, chatId, OBJC_ASSOCIATION_COPY_NONATOMIC);
            }
            if (hasOutgoing) {
                objc_setAssociatedObject(tv, &kAirOutgoingFlagKey, @(isOutgoing), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }

        AirBindBalloonLayoutManager(self, !isProtected);
    } @catch (NSException *ex) {
        AirRichTextLogException("CKTextBalloonView.configureForMessagePart:", ex);
    }

    if (orig_CKTextBalloonView_configureForMessagePart) {
        orig_CKTextBalloonView_configureForMessagePart(self, _cmd, part);
    }
}

static void AirConfigureTextViewForRichText(id view, NSAttributedString *attr) {
    if (![NSThread isMainThread] ||
        ![attr isKindOfClass:[NSAttributedString class]] ||
        attr.length == 0) {
        return;
    }
    if (AirAttrAtZero(attr, kAirRichTextRenderedAttributeName) == nil) {
        return;
    }
    UITextView *tv = AirBalloonTextViewForObject(view);
    if (!tv) {
        return;
    }
    if (tv.clipsToBounds) {
        tv.clipsToBounds = NO;
    }
    for (UIView *sub in tv.subviews) {
        if ([NSStringFromClass([sub class]) rangeOfString:@"TextContainer"].location != NSNotFound && sub.clipsToBounds) {
            sub.clipsToBounds = NO;
        }
    }
}

static void hook_CKTextBalloonView_setAttributedText(id self, SEL _cmd, id attributedText) {
    if (!AirIsMobileSMSProcess() || (gCKTextBalloonViewClass && ![self isKindOfClass:gCKTextBalloonViewClass])) {
        if (orig_CKTextBalloonView_setAttributedText) {
            orig_CKTextBalloonView_setAttributedText(self, _cmd, attributedText);
        }
        return;
    }

    NSAttributedString *input = nil;
    NSAttributedString *rendered = nil;
    @try {
        gHookStats.textBalloonSetAttrHits++;
        input = [attributedText isKindOfClass:[NSAttributedString class]]
            ? (NSAttributedString *)attributedText
            : nil;
        CGFloat availW = AirComputeAvailableTextWidth(self, 0.0, NO);
        rendered = AirRenderForView(self, input, availW, NO);

        if (!gInSizeThatFits && rendered && [self respondsToSelector:@selector(setContainsHyperlink:)]) {
            if ([[AirRichTextRenderer sharedRenderer] attributedStringContainsHyperlink:rendered]) {
                [self setContainsHyperlink:YES];
            }
        }
    } @catch (NSException *ex) {
        AirRichTextLogException("CKTextBalloonView.setAttributedText:", ex);
        rendered = nil;
    }

    if (orig_CKTextBalloonView_setAttributedText) {
        orig_CKTextBalloonView_setAttributedText(self, _cmd, rendered ?: attributedText);
    }
    @try {
        AirConfigureTextViewForRichText(self, rendered ?: input);
    } @catch (NSException *ex) {
        AirRichTextLogException("CKTextBalloonView.setAttributedText:post", ex);
    }
}

static BOOL AirAttributedStringNeedsWidthRefresh(NSAttributedString *cur, CGFloat availW) {
    if (![cur isKindOfClass:[NSAttributedString class]] || cur.length == 0) {
        return NO;
    }
    id renderedFlag = AirAttrAtZero(cur, kAirRichTextRenderedAttributeName);
    if (!renderedFlag) {
        return YES;
    }
    NSNumber *renderedWObj = AirAttrAtZero(cur, kAirRichTextAvailableWidthAttributeName);
    double renderedBucket = [renderedWObj isKindOfClass:[NSNumber class]]
        ? air_richtext_quantize_width([renderedWObj doubleValue])
        : 0.0;
    double availBucket = air_richtext_quantize_width((double)availW);
    if (renderedBucket <= 1.0) {
        return YES;
    }
    if (availBucket > renderedBucket + 1.0) {
        return YES;
    }
    __block BOOL exceedsWidth = NO;
    [cur enumerateAttribute:NSAttachmentAttributeName
                    inRange:NSMakeRange(0, cur.length)
                    options:0
                 usingBlock:^(id val, NSRange r, BOOL *stop) {
        (void)r;
        if ([val isKindOfClass:[AirMathAttachment class]]) {
            if ([(AirMathAttachment *)val mathWidth] > availW + 1.0) {
                exceedsWidth = YES;
                *stop = YES;
            }
        }
    }];
    return exceedsWidth;
}

static void hook_CKTextBalloonView_prepareForDisplay(id self, SEL _cmd) {
    NSAttributedString *activeAttr = nil;
    if (AirIsMobileSMSProcess() && (!gCKTextBalloonViewClass || [self isKindOfClass:gCKTextBalloonViewClass])) {
        @try {
            CGFloat boundsW = [self isKindOfClass:[UIView class]] ? [(UIView *)self bounds].size.width : 0.0;
            NSValue *prevSizeVal = objc_getAssociatedObject(self, &kAirMeasuredSizeKey);
            BOOL matchesMeasuredWidth = NO;
            if ([prevSizeVal isKindOfClass:[NSValue class]] && boundsW > 1.0) {
                CGSize prevSize = [prevSizeVal CGSizeValue];
                if (fabs(prevSize.width - boundsW) <= 2.5) {
                    matchesMeasuredWidth = YES;
                }
            }

            if ([self respondsToSelector:@selector(attributedText)]) {
                id rawCur = [self attributedText];
                if ([rawCur isKindOfClass:[NSAttributedString class]]) {
                    activeAttr = (NSAttributedString *)rawCur;
                }
            }

            if (!matchesMeasuredWidth && activeAttr) {
                CGFloat availW = AirComputeAvailableTextWidth(self, boundsW, NO);
                if (AirAttributedStringNeedsWidthRefresh(activeAttr, availW)) {
                    NSAttributedString *rendered = AirRenderForView(self, activeAttr, availW, YES);
                    if ([rendered isKindOfClass:[NSAttributedString class]] &&
                        rendered != activeAttr &&
                        ![rendered isEqualToAttributedString:activeAttr]) {
                        AirApplyRenderedToTextBalloon(self, rendered, NO);
                        activeAttr = rendered;
                    }
                } else {
                    NSString *chatId = nil;
                    BOOL isProt = AirResolveBalloonMetadata(self, &chatId, NULL);
                    AirBindBalloonLayoutManager(self, !isProt);
                }
            } else {
                NSString *chatId = nil;
                BOOL isProt = AirResolveBalloonMetadata(self, &chatId, NULL);
                AirBindBalloonLayoutManager(self, !isProt);
            }
        } @catch (NSException *ex) {
            AirRichTextLogException("CKTextBalloonView.prepareForDisplay", ex);
        }
    }

    if (orig_CKTextBalloonView_prepareForDisplay) {
        orig_CKTextBalloonView_prepareForDisplay(self, _cmd);
    }
    if (activeAttr) {
        @try {
            AirConfigureTextViewForRichText(self, activeAttr);
        } @catch (NSException *ex) {
            AirRichTextLogException("CKTextBalloonView.prepareForDisplay:post", ex);
        }
    }
}

static void AirAdjustTopAlignmentInsetIfNeeded(id view,
                                               NSAttributedString *attr,
                                               UIEdgeInsets *insets) {
    if (!insets || ![attr isKindOfClass:[NSAttributedString class]] || attr.length == 0) {
        return;
    }
    if (AirAttrAtZero(attr, kAirRichTextRenderedAttributeName) == nil) {
        return;
    }
    NSString *str = attr.string;
    if (!str || str.length == 0) {
        return;
    }
    NSRange nlRange = [str rangeOfString:@"\n"];
    NSUInteger firstLineLen = (nlRange.location != NSNotFound) ? nlRange.location : attr.length;
    if (firstLineLen == 0) {
        return;
    }
    NSRange firstLineRange = NSMakeRange(0, firstLineLen);

    double baseFontSize = 16.0;
    id storedBaseFont = AirAttrAtZero(attr, @"AirImessage7RichTextBaseFont");
    if ([storedBaseFont isKindOfClass:[UIFont class]] && [(UIFont *)storedBaseFont pointSize] > 0.0) {
        baseFontSize = (double)[(UIFont *)storedBaseFont pointSize];
    } else {
        NSAttributedString *origAttr = AirOriginalAttributedTextForView(view, attr);
        id origFont = AirAttrAtZero(origAttr, NSFontAttributeName);
        if ([origFont isKindOfClass:[UIFont class]] && [(UIFont *)origFont pointSize] > 0.0) {
            baseFontSize = (double)[(UIFont *)origFont pointSize];
        }
    }

    __block double maxFirstLineFontSize = 0.0;
    __block BOOL firstLineHasMath = NO;
    [attr enumerateAttribute:NSFontAttributeName
                     inRange:firstLineRange
                     options:0
                  usingBlock:^(id val, NSRange r, BOOL *stop) {
        (void)r;
        (void)stop;
        if ([val isKindOfClass:[UIFont class]]) {
            double sz = (double)[(UIFont *)val pointSize];
            if (isfinite(sz) && sz > maxFirstLineFontSize) {
                maxFirstLineFontSize = sz;
            }
        }
    }];
    [attr enumerateAttribute:NSAttachmentAttributeName
                     inRange:firstLineRange
                     options:0
                  usingBlock:^(id val, NSRange r, BOOL *stop) {
        (void)r;
        if ([val isKindOfClass:[AirMathAttachment class]]) {
            firstLineHasMath = YES;
            *stop = YES;
        }
    }];

    double origTop = (double)insets->top;
    double adjustedTop = air_richtext_adjust_top_alignment_inset(origTop,
                                                                 true,
                                                                 maxFirstLineFontSize,
                                                                 baseFontSize,
                                                                 firstLineHasMath ? true : false);
    if (fabs(adjustedTop - origTop) > 1e-4) {
        insets->top = (CGFloat)adjustedTop;
        AirRichTextDiagLog(AIR_LOG_TAG_BALLOON_MEASURE,
                           @"%@ clamp topInset %.2f -> %.2f (firstFont=%.1f baseFont=%.1f firstMath=%d)",
                           NSStringFromClass([view class]),
                           origTop,
                           adjustedTop,
                           maxFirstLineFontSize,
                           baseFontSize,
                           firstLineHasMath ? 1 : 0);
    }
}

static void hook_CKTextBalloonView_prepareForReuse(id self, SEL _cmd) {
    if (AirIsMobileSMSProcess() && (!gCKTextBalloonViewClass || [self isKindOfClass:gCKTextBalloonViewClass])) {
        @try {
            gHookStats.prepareForReuseHits++;
            AirClearBalloonAssociatedState(self);
            AirClearBalloonLayoutManagerState(self);
            UITextView *tv = AirBalloonTextViewForObject(self);
            if (tv && tv != self) {
                AirClearBalloonAssociatedState(tv);
                AirClearBalloonLayoutManagerState(tv);
                if ([NSThread isMainThread]) {
                    tv.clipsToBounds = YES;
                }
            }
        } @catch (NSException *ex) {
            AirRichTextLogException("CKTextBalloonView.prepareForReuse", ex);
        }
    }
    if (orig_CKTextBalloonView_prepareForReuse) {
        orig_CKTextBalloonView_prepareForReuse(self, _cmd);
    }
}

static CGSize hook_CKTextBalloonView_sizeThatFitsInsets(id self, SEL _cmd, CGSize size, UIEdgeInsets *insets) {
    if (!AirIsMobileSMSProcess() || (gCKTextBalloonViewClass && ![self isKindOfClass:gCKTextBalloonViewClass])) {
        return orig_CKTextBalloonView_sizeThatFitsInsets
            ? orig_CKTextBalloonView_sizeThatFitsInsets(self, _cmd, size, insets)
            : CGSizeZero;
    }

    if (gInSizeThatFits) {
        return orig_CKTextBalloonView_sizeThatFitsInsets
            ? orig_CKTextBalloonView_sizeThatFitsInsets(self, _cmd, size, insets)
            : CGSizeZero;
    }

    gInSizeThatFits = YES;
    CGSize outSize = CGSizeZero;
    @try {
        gHookStats.textBalloonMeasureHits++;
        CGFloat availW = AirComputeAvailableTextWidth(self, size.width, NO);
        id rawCur = [self respondsToSelector:@selector(attributedText)] ? [self attributedText] : nil;
        NSAttributedString *cur = [rawCur isKindOfClass:[NSAttributedString class]] ? (NSAttributedString *)rawCur : nil;
        NSAttributedString *rendered = AirRenderForView(self, cur, availW, NO);
        if ([rendered isKindOfClass:[NSAttributedString class]] &&
            rendered != cur &&
            (!cur || ![rendered isEqualToAttributedString:cur])) {
            AirApplyRenderedToTextBalloon(self, rendered, NO);
        }

        outSize = orig_CKTextBalloonView_sizeThatFitsInsets
            ? orig_CKTextBalloonView_sizeThatFitsInsets(self, _cmd, size, insets)
            : CGSizeZero;

        NSAttributedString *finalAttr = rendered ?: cur;
        AirAdjustTopAlignmentInsetIfNeeded(self, finalAttr, insets);

        objc_setAssociatedObject(self, &kAirMeasuredTargetWidthKey, @(availW), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, &kAirMeasuredSizeKey, [NSValue valueWithCGSize:outSize], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UITextView *tv = AirBalloonTextViewForObject(self);
        if (tv && tv != self) {
            objc_setAssociatedObject(tv, &kAirMeasuredTargetWidthKey, @(availW), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        UIEdgeInsets resolvedInsets = insets ? *insets : UIEdgeInsetsZero;
        AirRichTextDiagLog(AIR_LOG_TAG_BALLOON_MEASURE,
                           @"%@ sizeThatFits max=(%.1f,%.1f) availW=%.1f -> out=(%.1f,%.1f) insets=(%.1f,%.1f,%.1f,%.1f)",
                           NSStringFromClass([self class]),
                           (double)size.width, (double)size.height, (double)availW,
                           (double)outSize.width, (double)outSize.height,
                           (double)resolvedInsets.top, (double)resolvedInsets.left,
                           (double)resolvedInsets.bottom, (double)resolvedInsets.right);
    } @catch (NSException *ex) {
        AirRichTextLogException("CKTextBalloonView.sizeThatFits:textAlignmentInsets:", ex);
        outSize = orig_CKTextBalloonView_sizeThatFitsInsets
            ? orig_CKTextBalloonView_sizeThatFitsInsets(self, _cmd, size, insets)
            : CGSizeZero;
    } @finally {
        gInSizeThatFits = NO;
    }
    return outSize;
}

static void hook_CKBalloonTextView_setAttributedText(id self, SEL _cmd, id attributedText) {
    if (!AirIsMobileSMSProcess() || (gCKBalloonTextViewClass && ![self isKindOfClass:gCKBalloonTextViewClass])) {
        if (orig_CKBalloonTextView_setAttributedText) {
            orig_CKBalloonTextView_setAttributedText(self, _cmd, attributedText);
        }
        return;
    }

    NSAttributedString *input = nil;
    NSAttributedString *rendered = nil;
    BOOL handledFast = NO;
    @try {
        gHookStats.balloonTextViewSetAttrHits++;
        input = [attributedText isKindOfClass:[NSAttributedString class]]
            ? (NSAttributedString *)attributedText
            : nil;

        NSString *chatId = nil;
        BOOL isOutgoing = NO;
        BOOL isProtected = AirResolveBalloonMetadata(self, &chatId, &isOutgoing);
        if (!isProtected && AirAttrAtZero(input, kAirRichTextRenderedAttributeName) != nil) {
            AirBindBalloonLayoutManager(self, AirRichTextIsEnabled());
            rendered = input;
            handledFast = YES;
        } else {
            CGFloat availW = AirComputeAvailableTextWidth(self, 0.0, YES);
            rendered = AirRenderForView(self, input, availW, NO);
        }
    } @catch (NSException *ex) {
        AirRichTextLogException("CKBalloonTextView.setAttributedText:", ex);
        rendered = nil;
        handledFast = NO;
    }

    if (orig_CKBalloonTextView_setAttributedText) {
        orig_CKBalloonTextView_setAttributedText(self, _cmd, rendered ?: attributedText);
    }
    @try {
        AirConfigureTextViewForRichText(self, handledFast ? input : (rendered ?: input));
    } @catch (NSException *ex) {
        AirRichTextLogException("CKBalloonTextView.setAttributedText:post", ex);
    }
}

static CGSize hook_CKBalloonTextView_sizeThatFitsInsetsSingle(id self,
                                                              SEL _cmd,
                                                              CGSize size,
                                                              UIEdgeInsets *insets,
                                                              BOOL *isSingleLine) {
    if (!AirIsMobileSMSProcess() || (gCKBalloonTextViewClass && ![self isKindOfClass:gCKBalloonTextViewClass])) {
        return orig_CKBalloonTextView_sizeThatFitsInsetsSingle
            ? orig_CKBalloonTextView_sizeThatFitsInsetsSingle(self, _cmd, size, insets, isSingleLine)
            : CGSizeZero;
    }

    BOOL wasInSizeThatFits = gInSizeThatFits;
    gInSizeThatFits = YES;
    CGSize outSize = CGSizeZero;
    @try {
        gHookStats.balloonTextViewMeasureHits++;
        CGFloat availW = AirComputeAvailableTextWidth(self, size.width, YES);
        id rawCur = [self respondsToSelector:@selector(attributedText)] ? [self attributedText] : nil;
        NSAttributedString *cur = [rawCur isKindOfClass:[NSAttributedString class]] ? (NSAttributedString *)rawCur : nil;
        NSAttributedString *rendered = wasInSizeThatFits ? cur : AirRenderForView(self, cur, availW, NO);
        if (!wasInSizeThatFits &&
            [rendered isKindOfClass:[NSAttributedString class]] &&
            rendered != cur &&
            (!cur || ![rendered isEqualToAttributedString:cur]) &&
            orig_CKBalloonTextView_setAttributedText) {
            orig_CKBalloonTextView_setAttributedText(self, @selector(setAttributedText:), rendered);
        }

        outSize = orig_CKBalloonTextView_sizeThatFitsInsetsSingle
            ? orig_CKBalloonTextView_sizeThatFitsInsetsSingle(self, _cmd, size, insets, isSingleLine)
            : CGSizeZero;

        NSAttributedString *finalAttr = rendered ?: cur;
        AirAdjustTopAlignmentInsetIfNeeded(self, finalAttr, insets);

        objc_setAssociatedObject(self, &kAirMeasuredTargetWidthKey, @(availW), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AirRichTextDiagLog(AIR_LOG_TAG_BALLOON_MEASURE,
                           @"%@ sizeThatFitsSingle max=(%.1f,%.1f) availW=%.1f -> out=(%.1f,%.1f) single=%d",
                           NSStringFromClass([self class]),
                           (double)size.width, (double)size.height, (double)availW,
                           (double)outSize.width, (double)outSize.height,
                           isSingleLine ? (int)(*isSingleLine) : -1);
    } @catch (NSException *ex) {
        AirRichTextLogException("CKBalloonTextView.sizeThatFits:textAlignmentInsets:isSingleLine:", ex);
        outSize = orig_CKBalloonTextView_sizeThatFitsInsetsSingle
            ? orig_CKBalloonTextView_sizeThatFitsInsetsSingle(self, _cmd, size, insets, isSingleLine)
            : CGSizeZero;
    } @finally {
        gInSizeThatFits = wasInSizeThatFits;
    }
    return outSize;
}

static NSString *AirRestoredPlainTextFromMessagePart(id part, NSAttributedString *candidate) {
    NSAttributedString *src = nil;
    if ([candidate isKindOfClass:[NSAttributedString class]]) {
        src = candidate;
    } else if ([part respondsToSelector:@selector(text)]) {
        id t = [part text];
        if ([t isKindOfClass:[NSAttributedString class]]) src = (NSAttributedString *)t;
    }
    if (!src) return nil;
    NSString *restored = [[AirRichTextRenderer sharedRenderer] originalPlainTextFromAttributedString:src];
    if ([restored isKindOfClass:[NSString class]] && restored.length > 0 &&
        [restored rangeOfString:@"\uFFFC"].location == NSNotFound) {
        return restored;
    }
    if ([part respondsToSelector:@selector(text)]) {
        id raw = [part text];
        if ([raw isKindOfClass:[NSAttributedString class]]) {
            NSString *rawStr = [(NSAttributedString *)raw string];
            if ([rawStr rangeOfString:@"\uFFFC"].location == NSNotFound) {
                return rawStr;
            }
        }
    }
    return restored;
}

static id hook_CKTextMessagePart_pasteboardItems(id self, SEL _cmd) {
    id result = orig_CKTextMessagePart_pasteboardItems ? orig_CKTextMessagePart_pasteboardItems(self, _cmd) : nil;
    if (!AirIsMobileSMSProcess() || ![result isKindOfClass:[NSArray class]]) {
        return result;
    }

    @try {
        NSString *restored = AirRestoredPlainTextFromMessagePart(self, nil);
        if (!restored) return result;

        BOOL modified = NO;
        NSMutableArray *cleanItems = [NSMutableArray arrayWithCapacity:[(NSArray *)result count]];
        for (id item in (NSArray *)result) {
            if ([item isKindOfClass:[NSString class]] && [(NSString *)item rangeOfString:@"\uFFFC"].location != NSNotFound) {
                [cleanItems addObject:restored];
                modified = YES;
            } else if ([item isKindOfClass:[NSAttributedString class]] &&
                       [[(NSAttributedString *)item string] rangeOfString:@"\uFFFC"].location != NSNotFound) {
                [cleanItems addObject:[[NSAttributedString alloc] initWithString:restored]];
                modified = YES;
            } else if ([item isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *mutDict = [(NSDictionary *)item mutableCopy];
                BOOL dictChanged = NO;
                for (id key in [(NSDictionary *)item allKeys]) {
                    id val = ((NSDictionary *)item)[key];
                    if ([val isKindOfClass:[NSString class]] && [(NSString *)val rangeOfString:@"\uFFFC"].location != NSNotFound) {
                        mutDict[key] = restored;
                        dictChanged = YES;
                    } else if ([val isKindOfClass:[NSData class]]) {
                        NSString *s = [[NSString alloc] initWithData:(NSData *)val encoding:NSUTF8StringEncoding];
                        if (s && [s rangeOfString:@"\uFFFC"].location != NSNotFound) {
                            NSData *cleanData = [restored dataUsingEncoding:NSUTF8StringEncoding];
                            if (cleanData) {
                                mutDict[key] = cleanData;
                                dictChanged = YES;
                            }
                        }
                    }
                }
                if (dictChanged) modified = YES;
                [cleanItems addObject:dictChanged ? [mutDict copy] : item];
            } else {
                [cleanItems addObject:item];
            }
        }

        if (modified) {
            gHookStats.copyRestoreHits++;
            return [cleanItems copy];
        }
    } @catch (NSException *ex) {
        AirRichTextLogException("CKTextMessagePart.pasteboardItems", ex);
    }
    return result;
}

static id hook_CKTextMessagePart_compositionRepresentation(id self, SEL _cmd) {
    id comp = orig_CKTextMessagePart_compositionRepresentation
        ? orig_CKTextMessagePart_compositionRepresentation(self, _cmd)
        : nil;
    if (!AirIsMobileSMSProcess() || !comp) return comp;

    @try {
        if ([comp respondsToSelector:@selector(text)] && [comp respondsToSelector:@selector(setText:)]) {
            id compText = [comp text];
            if ([compText isKindOfClass:[NSAttributedString class]]) {
                NSAttributedString *attr = (NSAttributedString *)compText;
                if (attr.length > 0 &&
                    (AirAttrAtZero(attr, kAirRichTextRenderedAttributeName) != nil ||
                     [attr.string rangeOfString:@"\uFFFC"].location != NSNotFound)) {
                    NSString *restored = AirRestoredPlainTextFromMessagePart(self, attr);
                    if (restored) {
                        [comp setText:[[NSAttributedString alloc] initWithString:restored]];
                        gHookStats.copyRestoreHits++;
                    }
                }
            }
        }
    } @catch (NSException *ex) {
        AirRichTextLogException("CKTextMessagePart.compositionRepresentation", ex);
    }
    return comp;
}

static void hook_CKTranscriptCVC_balloonViewCopy(id self, SEL _cmd, id balloonView, id sender) {
    NSString *candidateOriginal = nil;
    if (AirIsMobileSMSProcess() && balloonView) {
        @try {
            NSAttributedString *stored = objc_getAssociatedObject(balloonView, &kAirOriginalAttrTextKey);
            if ([stored isKindOfClass:[NSAttributedString class]]) {
                candidateOriginal = stored.string;
            } else if ([balloonView respondsToSelector:@selector(attributedText)]) {
                NSAttributedString *cur = [balloonView attributedText];
                if ([cur isKindOfClass:[NSAttributedString class]]) {
                    candidateOriginal = [[AirRichTextRenderer sharedRenderer] originalPlainTextFromAttributedString:cur];
                }
            }
        } @catch (NSException *ex) {
            AirRichTextLogException("CKTranscriptCVC.balloonView:copy:pre", ex);
        }
    }

    if (orig_CKTranscriptCVC_balloonViewCopy) {
        orig_CKTranscriptCVC_balloonViewCopy(self, _cmd, balloonView, sender);
    }

    if (AirIsMobileSMSProcess() && candidateOriginal.length > 0) {
        @try {
            UIPasteboard *pb = [UIPasteboard generalPasteboard];
            NSString *pbStr = pb.string;
            if (pbStr && [pbStr rangeOfString:@"\uFFFC"].location != NSNotFound &&
                [candidateOriginal rangeOfString:@"\uFFFC"].location == NSNotFound) {
                pb.string = candidateOriginal;
                gHookStats.copyRestoreHits++;
            }
        } @catch (NSException *ex) {
            AirRichTextLogException("CKTranscriptCVC.balloonView:copy:post", ex);
        }
    }
}

void AirTextKitHooksInstallIfNeeded(void) {
    if (!AirIsMobileSMSProcess()) {
        return;
    }

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/ChatKit.framework/ChatKit", RTLD_LAZY);
        gHookStats.isMobileSMS = YES;

        gCKTextBalloonViewClass = objc_getClass("CKTextBalloonView");
        gCKBalloonTextViewClass = objc_getClass("CKBalloonTextView");
        gCKTextMessagePartClass = objc_getClass("CKTextMessagePart");
        gCKTranscriptCVCClass = objc_getClass("CKTranscriptCollectionViewController");

        const char *const oneObjArg[] = {"@"};
        const char *const balloonMeasureArgs[] = {"CGSize", "^UIEdgeInsets"};
        const char *const textViewMeasureArgs[] = {"CGSize", "^UIEdgeInsets", "^B"};
        const char *const copyArgs[] = {"@", "@"};

        BOOL anyInstalled = NO;

        if (gCKTextBalloonViewClass) {
            anyInstalled |= AirInstallCheckedHook(gCKTextBalloonViewClass,
                                                  NSSelectorFromString(@"configureForMessagePart:"),
                                                  (IMP)hook_CKTextBalloonView_configureForMessagePart,
                                                  (IMP *)&orig_CKTextBalloonView_configureForMessagePart,
                                                  "v", oneObjArg, 1);
            anyInstalled |= AirInstallCheckedHook(gCKTextBalloonViewClass,
                                                  @selector(setAttributedText:),
                                                  (IMP)hook_CKTextBalloonView_setAttributedText,
                                                  (IMP *)&orig_CKTextBalloonView_setAttributedText,
                                                  "v", oneObjArg, 1);
            anyInstalled |= AirInstallCheckedHook(gCKTextBalloonViewClass,
                                                  NSSelectorFromString(@"prepareForDisplay"),
                                                  (IMP)hook_CKTextBalloonView_prepareForDisplay,
                                                  (IMP *)&orig_CKTextBalloonView_prepareForDisplay,
                                                  "v", NULL, 0);
            anyInstalled |= AirInstallCheckedHook(gCKTextBalloonViewClass,
                                                  NSSelectorFromString(@"prepareForReuse"),
                                                  (IMP)hook_CKTextBalloonView_prepareForReuse,
                                                  (IMP *)&orig_CKTextBalloonView_prepareForReuse,
                                                  "v", NULL, 0);
            anyInstalled |= AirInstallCheckedHook(gCKTextBalloonViewClass,
                                                  NSSelectorFromString(@"sizeThatFits:textAlignmentInsets:"),
                                                  (IMP)hook_CKTextBalloonView_sizeThatFitsInsets,
                                                  (IMP *)&orig_CKTextBalloonView_sizeThatFitsInsets,
                                                  "CGSize", balloonMeasureArgs, 2);
        }

        if (gCKBalloonTextViewClass) {
            anyInstalled |= AirInstallCheckedHook(gCKBalloonTextViewClass,
                                                  @selector(setAttributedText:),
                                                  (IMP)hook_CKBalloonTextView_setAttributedText,
                                                  (IMP *)&orig_CKBalloonTextView_setAttributedText,
                                                  "v", oneObjArg, 1);
            anyInstalled |= AirInstallCheckedHook(gCKBalloonTextViewClass,
                                                  NSSelectorFromString(@"sizeThatFits:textAlignmentInsets:isSingleLine:"),
                                                  (IMP)hook_CKBalloonTextView_sizeThatFitsInsetsSingle,
                                                  (IMP *)&orig_CKBalloonTextView_sizeThatFitsInsetsSingle,
                                                  "CGSize", textViewMeasureArgs, 3);
        }

        if (gCKTextMessagePartClass) {
            AirInstallCheckedHook(gCKTextMessagePartClass,
                                  NSSelectorFromString(@"pasteboardItems"),
                                  (IMP)hook_CKTextMessagePart_pasteboardItems,
                                  (IMP *)&orig_CKTextMessagePart_pasteboardItems,
                                  "@", NULL, 0);
            AirInstallCheckedHook(gCKTextMessagePartClass,
                                  NSSelectorFromString(@"compositionRepresentation"),
                                  (IMP)hook_CKTextMessagePart_compositionRepresentation,
                                  (IMP *)&orig_CKTextMessagePart_compositionRepresentation,
                                  "@", NULL, 0);
        }

        if (gCKTranscriptCVCClass) {
            AirInstallCheckedHook(gCKTranscriptCVCClass,
                                  NSSelectorFromString(@"balloonView:copy:"),
                                  (IMP)hook_CKTranscriptCVC_balloonViewCopy,
                                  (IMP *)&orig_CKTranscriptCVC_balloonViewCopy,
                                  "v", copyArgs, 2);
        }

        gHookStats.installed = anyInstalled;
    });
}

AirTextKitHooksStats AirTextKitHooksGetStats(void) {
    return gHookStats;
}

NSString *AirTextKitHooksRunRuntimeSelfCheck(void) {
    AirTextKitHooksInstallIfNeeded();
    AirMathDrawingStats drawStats = AirMathDrawingGetStats();

    NSMutableString *report = [NSMutableString string];
    [report appendFormat:@"[RichText] SelfCheck: isMobileSMS=%d installed=%d enabled=%d\n",
     (int)AirIsMobileSMSProcess(), (int)gHookStats.installed, (int)AirRichTextIsEnabled()];
    [report appendFormat:@"[RichText] Classes: CKTextBalloonView=%@ CKBalloonTextView=%@ CKTextMessagePart=%@ NSLayoutManager=%@\n",
     gCKTextBalloonViewClass ? NSStringFromClass(gCKTextBalloonViewClass) : @"missing",
     gCKBalloonTextViewClass ? NSStringFromClass(gCKBalloonTextViewClass) : @"missing",
     gCKTextMessagePartClass ? NSStringFromClass(gCKTextMessagePartClass) : @"missing",
     NSStringFromClass([NSLayoutManager class])];
    [report appendFormat:@"[BalloonMeasure] Hits: balloonSet=%lu balloonMeasure=%lu tvSet=%lu tvMeasure=%lu reuse=%lu copyRestore=%lu configBypass=%lu\n",
     (unsigned long)gHookStats.textBalloonSetAttrHits,
     (unsigned long)gHookStats.textBalloonMeasureHits,
     (unsigned long)gHookStats.balloonTextViewSetAttrHits,
     (unsigned long)gHookStats.balloonTextViewMeasureHits,
     (unsigned long)gHookStats.prepareForReuseHits,
     (unsigned long)gHookStats.copyRestoreHits,
     (unsigned long)gHookStats.configAccountBypassHits];
    [report appendFormat:@"[MathDraw] Stats: draws=%lu attachments=%lu nilCtx=%lu subHooks=%lu\n",
     (unsigned long)drawStats.drawCalls,
     (unsigned long)drawStats.mathAttachmentsDrawn,
     (unsigned long)drawStats.skippedNilContext,
     (unsigned long)drawStats.subclassHooksInstalled];

    if (gHookInstallRecords.count > 0) {
        [report appendString:@"[RichText] MethodEncodings:\n"];
        for (NSString *rec in gHookInstallRecords) {
            [report appendFormat:@"  %@\n", rec];
        }
    }
    return [report copy];
}

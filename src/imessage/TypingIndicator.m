#import "Hooks.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include "typing_core.h"
#include "message_core.h"

// ChatKit is loaded dynamically by MobileSMS. No sender state is sent over IMCore.
@interface NSObject (AirChatKit)
- (id)conversation;
- (id)chat;
- (id)chatIdentifier;
- (id)entryView;
- (id)collectionViewController;
- (id)collectionView;
- (id)guid;
- (id)plainBody;
- (id)fileTransferGUIDs;
- (id)IMMessage;
- (id)_newInitialTypingIndicatorChatItem;
- (id)message;
- (BOOL)isTypingMessage;
- (BOOL)isFromMe;
- (BOOL)_chatSupportsTypingIndicators;
- (BOOL)isIgnoringTypingUpdates;
- (id)incomingTypingMessage;
- (void)setIncomingTypingMessage:(id)message;
- (BOOL)_handleTypingIndicationMessage:(id)message;
- (void)refreshTranscriptWithAnimation:(BOOL)animated;
@end

@interface CALayer (AirTypingLayer)
+ (CGSize)defaultSize;
- (void)startGrowAnimation;
- (void)startPulseAnimation;
- (void)startShrinkAnimation;
- (void)stopAnimation;
@end

// All lifecycle mutations run on the main queue. A delayed callback owns only its ticket.
static __weak UIViewController *screen;
static __weak UICollectionView *expandedTranscript;
static id owner;
static id ownerChat, ownedMessage;
static CALayer *indicator;
static NSMutableSet *guids;
static TypingState state;
static CFTimeInterval began;
static CGFloat appliedExtraBottom = 0.0;
static CGFloat expectedExpandedInsetBottom = 0.0;
static CGFloat expectedExpandedIndicatorBottom = 0.0;
static void Finish(NSString *reason);
static void ReleaseMessage(BOOL allowRefresh);
static UICollectionView *Transcript(void);

static void ExpandTranscriptForLayerHeight(CGFloat layerHeight) {
    if (appliedExtraBottom > 0.0) return;
    UICollectionView *cv = Transcript();
    if (!cv || !cv.window) return;
    CGFloat extraBottom = layerHeight + 16.0;
    UIEdgeInsets contentInset = cv.contentInset;
    UIEdgeInsets indicatorInset = cv.scrollIndicatorInsets;
    CGPoint offset = cv.contentOffset;
    TypingScrollState next = typing_scroll_expand(cv.contentSize.height,
                                                  cv.bounds.size.height,
                                                  contentInset.top,
                                                  contentInset.bottom,
                                                  offset.y,
                                                  extraBottom,
                                                  appliedExtraBottom);
    if (next.appliedExtra <= 0.0) return;
    appliedExtraBottom = (CGFloat)next.appliedExtra;
    expandedTranscript = cv;

    UIEdgeInsets newContentInset = contentInset;
    newContentInset.bottom = (CGFloat)next.insetBottom;
    UIEdgeInsets newIndicatorInset = indicatorInset;
    newIndicatorInset.bottom = indicatorInset.bottom + appliedExtraBottom;
    expectedExpandedInsetBottom = newContentInset.bottom;
    expectedExpandedIndicatorBottom = newIndicatorInset.bottom;
    CGPoint newOffset = CGPointMake(offset.x, (CGFloat)next.contentOffsetY);

    [UIView animateWithDuration:0.25
                          delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        cv.contentInset = newContentInset;
        cv.scrollIndicatorInsets = newIndicatorInset;
        cv.contentOffset = newOffset;
    } completion:nil];
}

static void RestoreTranscriptInset(BOOL animated) {
    if (appliedExtraBottom <= 0.0) {
        expandedTranscript = nil;
        expectedExpandedInsetBottom = 0.0;
        expectedExpandedIndicatorBottom = 0.0;
        return;
    }
    CGFloat extra = appliedExtraBottom;
    CGFloat expectedContentBottom = expectedExpandedInsetBottom;
    CGFloat expectedIndBottom = expectedExpandedIndicatorBottom;
    appliedExtraBottom = 0.0;
    expectedExpandedInsetBottom = 0.0;
    expectedExpandedIndicatorBottom = 0.0;
    UICollectionView *cv = expandedTranscript ?: Transcript();
    expandedTranscript = nil;
    if (!cv || !cv.window) return;

    UIEdgeInsets contentInset = cv.contentInset;
    UIEdgeInsets indicatorInset = cv.scrollIndicatorInsets;
    CGPoint offset = cv.contentOffset;
    BOOL contentInsetUnchanged = (fabs((double)(contentInset.bottom - expectedContentBottom)) <= 1.5);
    BOOL indicatorInsetUnchanged = (fabs((double)(indicatorInset.bottom - expectedIndBottom)) <= 1.5);
    CGFloat effectiveExtra = contentInsetUnchanged ? extra : 0.0;

    TypingScrollState restored = typing_scroll_restore(cv.contentSize.height,
                                                       cv.bounds.size.height,
                                                       contentInset.top,
                                                       contentInset.bottom,
                                                       offset.y,
                                                       effectiveExtra);
    UIEdgeInsets newContentInset = contentInset;
    newContentInset.bottom = (CGFloat)restored.insetBottom;
    UIEdgeInsets newIndicatorInset = indicatorInset;
    if (indicatorInsetUnchanged) {
        newIndicatorInset.bottom = (indicatorInset.bottom > extra) ? (indicatorInset.bottom - extra) : 0.0;
    }
    CGPoint newOffset = CGPointMake(offset.x, (CGFloat)restored.contentOffsetY);

    void (^applyBlock)(void) = ^{
        cv.contentInset = newContentInset;
        cv.scrollIndicatorInsets = newIndicatorInset;
        cv.contentOffset = newOffset;
    };
    if (animated) {
        [UIView animateWithDuration:0.25
                              delay:0.0
                            options:(UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:applyBlock
                         completion:nil];
    } else {
        applyBlock();
    }
}

static id Current(void) {
    if (!screen.isViewLoaded || !screen.view.window || ![screen respondsToSelector:@selector(conversation)]) return nil;
    return [screen conversation];
}

static id Chat(id conversation) {
    return [conversation respondsToSelector:@selector(chat)] ? [conversation chat] : nil;
}

static NSString *Guid(id object) {
    id guid = [object respondsToSelector:@selector(guid)] ? [object guid] : nil;
    return [guid isKindOfClass:NSString.class] && [guid length] ? guid : nil;
}

static BOOL SameChat(id a, id b) {
    return a && b && typing_same_chat(a == b, Guid(a).UTF8String, Guid(b).UTF8String);
}

// ChatKit may rebuild its conversation wrapper while applying the local receipt.
static BOOL Reconcile(void) {
    if (state.phase == TypingIdle) return NO;
    if (!IsBridgeEnabledNow()) { Finish(@"disabled"); return NO; }
    id current = Current();
    id chat = Chat(current);
    if (!SameChat(chat, ownerChat)) {
        Finish(chat ? @"chat changed" : @"transcript hidden");
        return NO;
    }
    if (current != owner || chat != ownerChat) {
        ReleaseMessage(NO);
        owner = current;
        ownerChat = chat;
        MsgHookLog(@"typing: rebound same chat");
    }
    return YES;
}

static void Refresh(void) {
    if (owner && Current() == owner && [screen respondsToSelector:@selector(refreshTranscriptWithAnimation:)])
        [screen refreshTranscriptWithAnimation:YES];
}

static void ReleaseMessage(BOOL allowRefresh) {
    id message = ownedMessage;
    ownedMessage = nil;
    if (message && [owner incomingTypingMessage] == message) {
        [owner setIncomingTypingMessage:nil];
        if (allowRefresh) {
            Refresh();
        }
    }
}

static void Finish(NSString *reason) {
    if (state.phase == TypingIdle) {
        RestoreTranscriptInset(NO);
        return;
    }
    TypingPhase phase = state.phase;
    state.phase = TypingIdle;
    BOOL syncNoAnim = ([reason isEqualToString:@"chat changed"] ||
                       [reason isEqualToString:@"transcript hidden"] ||
                       [reason isEqualToString:@"new chat send"] ||
                       [reason isEqualToString:@"peer content"] ||
                       !screen.isViewLoaded ||
                       !screen.view.window);
    RestoreTranscriptInset(!syncNoAnim);
    ReleaseMessage(!syncNoAnim);
    if ([indicator respondsToSelector:@selector(stopAnimation)]) [indicator stopAnimation];
    [indicator removeFromSuperlayer];
    indicator = nil;
    MsgHookLog([NSString stringWithFormat:@"typing end: %@ phase=%u elapsed=%.0fms", reason,
                (unsigned)phase, (CACurrentMediaTime() - began) * 1000]);
    for (NSString *guid in guids) notify_post(TypingDone(guid).UTF8String);
    guids = nil;
    owner = nil;
    ownerChat = nil;
}

void CancelTyping(void) { Finish(@"disabled"); }

static UICollectionView *Transcript(void) {
    id vc = [screen respondsToSelector:@selector(collectionViewController)] ? [screen collectionViewController] : nil;
    id list = [vc respondsToSelector:@selector(collectionView)] ? [vc collectionView] : nil;
    return [list isKindOfClass:UICollectionView.class] ? list : nil;
}

static BOOL HasVisibleCell(void) {
    Class cellClass = NSClassFromString(@"CKTranscriptTypingIndicatorCell");
    for (UICollectionViewCell *cell in Transcript().visibleCells)
        if ([cell isKindOfClass:cellClass] && cell.window && !cell.hidden && cell.alpha > 0) return YES;
    return NO;
}

static void PositionLayer(void) {
    UIView *view = screen.view;
    if (!view || !view.window) return;
    UIView *entry = [screen respondsToSelector:@selector(entryView)] ? [screen entryView] : nil;
    CGFloat bottom = CGRectGetMaxY(view.bounds) - 48;
    if ([entry isKindOfClass:UIView.class] && entry.window && !entry.hidden)
        bottom = CGRectGetMinY([entry convertRect:entry.bounds toView:view]);
    CGSize size = indicator.bounds.size;
    if (bottom < size.height + 8 || bottom > CGRectGetMaxY(view.bounds))
        bottom = CGRectGetMaxY(view.bounds) - 48;

    CGFloat centerY = bottom - 8 - size.height / 2;
    UICollectionView *cv = Transcript();
    if (cv && cv.window && cv.contentSize.height > 0) {
        CGPoint contentEnd = [cv convertPoint:CGPointMake(0, cv.contentSize.height) toView:view];
        CGFloat belowLastY = contentEnd.y + 8 + size.height / 2;
        CGFloat minVisibleY = CGRectGetMinY([cv convertRect:cv.bounds toView:view]) + cv.contentInset.top + 8 + size.height / 2;
        if (belowLastY >= minVisibleY && belowLastY < centerY) {
            centerY = belowLastY;
        }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    indicator.position = CGPointMake(12 + size.width / 2, centerY);
    [CATransaction commit];
}

static BOOL DisplayNativeLayer(void) {
    Class cls = NSClassFromString(@"CKTypingIndicatorLayer");
    if (![cls isSubclassOfClass:CALayer.class]) return NO;
    CALayer *layer = [[cls alloc] init];
    if (![layer respondsToSelector:@selector(startPulseAnimation)]) return NO;
    CGSize size = [cls respondsToSelector:@selector(defaultSize)] ? [cls defaultSize] : layer.bounds.size;
    if (!(size.width > 0 && size.height > 0)) size = CGSizeMake(62, 36);
    layer.bounds = (CGRect){CGPointZero, size};
    layer.zPosition = 1;
    indicator = layer;
    PositionLayer();
    [screen.view.layer addSublayer:layer];
    BOOL attached = (layer.superlayer == screen.view.layer && !layer.hidden);
    if (attached) {
        ExpandTranscriptForLayerHeight(size.height);
    }
    if ([layer respondsToSelector:@selector(startGrowAnimation)]) [layer startGrowAnimation];
    [layer startPulseAnimation];
    return attached;
}

static BOOL HasOtherTyping(void) {
    id incoming = [owner respondsToSelector:@selector(incomingTypingMessage)] ? [owner incomingTypingMessage] : nil;
    return incoming && incoming != ownedMessage;
}

static void TryConversation(void) {
    BOOL supported = [owner respondsToSelector:@selector(_chatSupportsTypingIndicators)] && [owner _chatSupportsTypingIndicators];
    BOOL ignoring = [owner respondsToSelector:@selector(isIgnoringTypingUpdates)] && [owner isIgnoringTypingUpdates];
    MsgHookLog([NSString stringWithFormat:@"typing support=%d ignoring=%d", supported, ignoring]);
    if (!supported || ignoring || ![owner respondsToSelector:@selector(incomingTypingMessage)] ||
        ![owner respondsToSelector:@selector(setIncomingTypingMessage:)] ||
        ![ownerChat respondsToSelector:@selector(_newInitialTypingIndicatorChatItem)]) return;

    // Borrow only a native typing message. Never append a chat item or fabricate flags.
    id item = [ownerChat _newInitialTypingIndicatorChatItem];
    id msg = [item respondsToSelector:@selector(message)] ? [item message] : nil;
    if (![msg respondsToSelector:@selector(isTypingMessage)] || ![msg isTypingMessage] ||
        ![msg respondsToSelector:@selector(isFromMe)] || [msg isFromMe]) {
        MsgHookLog(@"typing: no usable incoming IMMessage");
        return;
    }
    ownedMessage = msg;
    if ([owner respondsToSelector:@selector(_handleTypingIndicationMessage:)])
        [owner _handleTypingIndicationMessage:msg];
    if (![owner incomingTypingMessage]) [owner setIncomingTypingMessage:msg];
    if ([owner incomingTypingMessage] == msg) {
        MsgHookLog(@"typing: conversation accepted");
        Refresh();
    }
}

static void CheckDisplay(unsigned ticket) {
    if (ticket != state.generation || state.phase != TypingChecking) return;
    if (!Reconcile()) return;
    if (HasVisibleCell()) {
        if (!typing_move(&state, ticket, TypingChecking, TypingCell)) return;
        MsgHookLog(@"typing: native cell visible");
    } else {
        ReleaseMessage(YES);
        if (ticket != state.generation || state.phase != TypingChecking) return;
        if (!Reconcile()) return;
        // A delayed ChatKit update may have arrived during ReleaseMessage.
        if (HasVisibleCell()) {
            if (!typing_move(&state, ticket, TypingChecking, TypingCell)) return;
            MsgHookLog(@"typing: native cell visible after refresh");
        } else {
            if (!DisplayNativeLayer()) { Finish(@"native layer unavailable"); return; }
            if (!typing_move(&state, ticket, TypingChecking, TypingLayer)) return;
            MsgHookLog([NSString stringWithFormat:@"typing: native layer attached frame=%@",
                        NSStringFromCGRect(indicator.frame)]);
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, typing_duration_ns(arc4random_uniform(1500))),
                   dispatch_get_main_queue(), ^{
        if (ticket != state.generation || state.phase == TypingIdle) return;
        if (!Reconcile()) return;
        if (!typing_move(&state, ticket, TypingLayer, TypingShrinking) &&
            !typing_move(&state, ticket, TypingCell, TypingShrinking)) return;
        if (indicator) {
            [CATransaction begin];
            [CATransaction setCompletionBlock:^{
                if (ticket == state.generation && state.phase == TypingShrinking) {
                    Finish(@"completed");
                }
            }];
            if ([indicator respondsToSelector:@selector(startShrinkAnimation)]) {
                [indicator startShrinkAnimation];
            }
            [CATransaction setDisableActions:YES];
            indicator.opacity = 0.0f;
            [CATransaction commit];
        }
        RestoreTranscriptInset(YES);
        ReleaseMessage(YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 260 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (ticket == state.generation && state.phase == TypingShrinking) Finish(@"completed");
        });
    });
}

static void Sent(id chat, id message, SEL selector, Class source) {
    if (!IsBridgeEnabledNow()) return;
    NSString *outerGuid = [Guid(message) copy];
    if ([message respondsToSelector:@selector(IMMessage)]) message = [message IMMessage] ?: message;
    if ([message respondsToSelector:@selector(isTypingMessage)] && [message isTypingMessage]) return;
    NSString *guid = [Guid(message) copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        static NSMutableDictionary *counts;
        if (!counts) counts = [NSMutableDictionary dictionary];
        NSString *key = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(source), NSStringFromSelector(selector)];
        counts[key] = @([counts[key] unsignedIntegerValue] + 1);
        MsgHookLog([NSString stringWithFormat:@"typing send: %@ hit=%@", key, counts[key]]);
        id conversation = Current();
        if (!SameChat(Chat(conversation), chat) || !IsBridgeEnabledNow()) {
            MsgHookLog(@"typing: no matching visible conversation");
            return;
        }
        if (state.phase != TypingIdle && !SameChat(ownerChat, chat)) Finish(@"new chat send");
        if (state.phase == TypingShrinking) Finish(@"new send during shrink");
        BOOL start = state.phase == TypingIdle;
        unsigned ticket = typing_begin(&state);
        if (start) {
            began = CACurrentMediaTime();
            owner = conversation;
            ownerChat = Chat(conversation);
            MsgHookLog(@"typing: waiting 750ms");
            guids = [NSMutableSet set];
        }
        if (guid) [guids addObject:guid];
        if (outerGuid) [guids addObject:outerGuid];
        if (!start) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 750 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (!typing_move(&state, ticket, TypingWaiting, TypingChecking)) return;
            if (!Reconcile()) return;
            // An incomingTypingMessage can survive without any visible cell.
            // Preserve it but still check for a real on-screen indicator.
            if (!HasOtherTyping() && !HasVisibleCell()) TryConversation();
            else MsgHookLog(@"typing: checking existing system indicator");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                CheckDisplay(ticket);
            });
        });
    });
}

static void (*appeared)(id,SEL,BOOL), (*gone)(id,SEL,BOOL), (*layout)(id,SEL);
static void (*changed)(id,SEL,id), (*sendIM)(id,SEL,id), (*sendAdjusted)(id,SEL,id,BOOL);
static void (*sendCK)(id,SEL,id,BOOL), (*sendService)(id,SEL,id,id,BOOL);
static BOOL (*incoming)(id,SEL,id);

static void CheckScreenChange(void) {
    if (state.phase == TypingIdle) return;
    unsigned ticket = state.generation;
    // Allow setConversation:nil followed by a replacement on this run loop.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ticket != state.generation || state.phase == TypingIdle) return;
        if (!Current() && state.phase == TypingWaiting) return; // recheck at 750 ms
        if (Reconcile() && indicator && indicator.superlayer != screen.view.layer) {
            PositionLayer();
            [screen.view.layer addSublayer:indicator];
        }
    });
}

static void NotifyDeepSeekConversationIfNeeded(id conversation) {
    if (!IsBridgeEnabledNow() || !conversation) return;
    id chat = Chat(conversation);
    NSString *ident = nil;
    if (chat && [chat respondsToSelector:@selector(chatIdentifier)]) {
        id cid = [chat chatIdentifier];
        if ([cid isKindOfClass:NSString.class] && [cid length] > 0) ident = cid;
    }
    if (!ident) ident = Guid(chat);
    if (!ident.length) return;
    if (imb_is_deepseek_account(ident.UTF8String, '-') && !imb_has_deepseek_init_sent(NULL)) {
        notify_post(APP_NOTIFY_PREFIX ".deepseek.init");
    }
}

static void Appeared(id self, SEL cmd, BOOL animated) {
    appeared(self,cmd,animated);
    screen = self;
    CheckScreenChange();
    NotifyDeepSeekConversationIfNeeded(Current());
}
static void Gone(id self, SEL cmd, BOOL animated) {
    if (screen == self) { screen = nil; CheckScreenChange(); }
    gone(self,cmd,animated);
}
static void Layout(id self, SEL cmd) {
    layout(self,cmd);
    if (screen == self && indicator) PositionLayer();
}
static void Changed(id self, SEL cmd, id next) {
    if (state.phase != TypingIdle && next != nil && !SameChat(Chat(next), ownerChat)) {
        Finish(@"chat changed");
    }
    changed(self,cmd,next);
    NotifyDeepSeekConversationIfNeeded(next);
    if ([self isViewLoaded] && [self view].window) {
        screen = self;
        CheckScreenChange();
    }
}

static BOOL HasContent(id message) {
    id body = [message respondsToSelector:@selector(plainBody)] ? [message plainBody] : nil;
    if ([body isKindOfClass:NSString.class] && [body length]) return YES;
    id text = [message respondsToSelector:@selector(text)] ? [message text] : nil;
    if (([text isKindOfClass:NSString.class] || [text isKindOfClass:NSAttributedString.class]) && [text length]) return YES;
    id files = [message respondsToSelector:@selector(fileTransferGUIDs)] ? [message fileTransferGUIDs] : nil;
    return [files isKindOfClass:NSArray.class] && [files count];
}

static void InspectIncoming(id chat, id item) {
    if (state.phase == TypingIdle) return;
    id message = [item respondsToSelector:@selector(IMMessage)] ? [item IMMessage] : item;
    NSString *guid = Guid(message), *outerGuid = Guid(item);
    BOOL known = [message respondsToSelector:@selector(isFromMe)];
    BOOL local = known && [message isFromMe];
    BOOL typing = [message respondsToSelector:@selector(isTypingMessage)] && [message isTypingMessage];
    BOOL echo = (guid && [guids containsObject:guid]) || (outerGuid && [guids containsObject:outerGuid]);
    TypingEvent event = typing_classify(SameChat(chat, ownerChat), message && message == ownedMessage,
                                        echo, known, local, typing, HasContent(message));
    if (event == TypingIgnoreUnrelated) return;
    if (event == TypingPeerMessage) Finish(@"peer content");
    else MsgHookLog([NSString stringWithFormat:@"typing: ignored callback class=%@ fromMe=%d guidMatch=%d typing=%d",
                     NSStringFromClass([message class]), known ? (int)local : -1, echo, typing]);
}

static BOOL Incoming(id self, SEL cmd, id message) {
    // An off-main callback must never cancel a later send in the same chat.
    if ([NSThread isMainThread]) InspectIncoming(self, message);
    else {
        CFTimeInterval received = CACurrentMediaTime();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (received >= began) InspectIncoming(self, message);
        });
    }
    return incoming(self,cmd,message);
}
static void (*sendTranscript)(id,SEL,id);
static void SendTranscript(id self, SEL cmd, id msg) {
    sendTranscript(self,cmd,msg);
    UIViewController *controller = self;
    if (![NSThread isMainThread] || !controller.isViewLoaded || !controller.view.window) return;
    screen = controller;
    Sent(Chat(Current()),msg,cmd,[self class]);
}
static void SendIM(id self, SEL cmd, id msg) {
    sendIM(self,cmd,msg);
    Sent(self,msg,cmd,[self class]);
}
static void SendAdjusted(id self, SEL cmd, id msg, BOOL adjusting) {
    sendAdjusted(self,cmd,msg,adjusting);
    Sent(self,msg,cmd,[self class]);
}
static void SendCK(id self, SEL cmd, id msg, BOOL compose) {
    sendCK(self,cmd,msg,compose);
    Sent(Chat(self),msg,cmd,[self class]);
}
static void SendService(id self, SEL cmd, id msg, id service, BOOL compose) {
    sendService(self,cmd,msg,service,compose);
    Sent(Chat(self),msg,cmd,[self class]);
}

#define HOOK(cls,name,fn,old,sig) InstallChecked(cls, NSSelectorFromString(@name), (IMP)fn, (IMP *)&old, sig)
void InstallTypingHooks(void) {
    Class vc = NSClassFromString(@"CKTranscriptController");
    Class ck = NSClassFromString(@"CKConversation");
    Class chat = NSClassFromString(@"IMChat");
    HOOK(vc,"sendMessage:",SendTranscript,sendTranscript,"v@");
    HOOK(vc,"viewDidAppear:",Appeared,appeared,"vB");
    HOOK(vc,"viewDidDisappear:",Gone,gone,"vB");
    HOOK(vc,"viewDidLayoutSubviews",Layout,layout,"v");
    HOOK(vc,"setConversation:",Changed,changed,"v@");
    HOOK(ck,"sendMessage:newComposition:",SendCK,sendCK,"v@B");
    HOOK(ck,"sendMessage:onService:newComposition:",SendService,sendService,"v@@B");
    HOOK(chat,"sendMessage:",SendIM,sendIM,"v@");
    HOOK(chat,"_sendMessage:adjustingSender:",SendAdjusted,sendAdjusted,"v@B");
    HOOK(chat,"_handleIncomingMessage:",Incoming,incoming,"B@");
}

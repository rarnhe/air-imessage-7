#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <substrate.h>
#include <notify.h>
#include <dlfcn.h>
#include <sys/socket.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "message_core.h"
#import "../ConfigChannel.h"
#import "../richtext/AirRichTextRenderer.h"
#import "../richtext/AirTextKitHooks.h"

#import "Hooks.h"
static const char *kNotifyState = APP_NOTIFY_PREFIX ".state";
static const char *kNotifyDeepSeekInit = APP_NOTIFY_PREFIX ".deepseek.init";
static int gStateToken = NOTIFY_TOKEN_INVALID;
static int gStateWatch = NOTIFY_TOKEN_INVALID;
static int gDeepSeekInitWatch = NOTIFY_TOKEN_INVALID;
static __weak id gActiveSession = nil;
static pthread_mutex_t gDeepSeekInitLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gDeepSeekInitInFlight = NO;
static BOOL gDeepSeekInitCompleted = NO;

void MsgHookLog(NSString *msg) {
    if (!msg) return;
    const char *dir = imb_get_bridge_dir();
    NSString *logPath = [NSString stringWithFormat:@"%s/" APP_DAEMON_NAME ".log", dir];
    FILE *fp = fopen([logPath UTF8String], "a");
    if (!fp) return;
    time_t now = time(NULL);
    struct tm tmBuf;
    localtime_r(&now, &tmBuf);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmBuf);
    NSString *proc = [[NSProcessInfo processInfo] processName] ?: @"unknown";
    fprintf(fp, "%s [airimessage7:MessageHook:%s] %s\n", ts, [proc UTF8String], [msg UTF8String] ?: "");
    fclose(fp);
}

BOOL IsBridgeEnabledNow(void) {
    uint64_t state = 0;
    if (gStateToken != NOTIFY_TOKEN_INVALID && notify_get_state(gStateToken, &state) == NOTIFY_STATUS_OK && state)
        return YES;
    return imb_read_bridge_state_from_dir(NULL) != 0;
}

@interface NSObject (AirImessage7Private)
- (NSString *)serviceName;
- (id)service;
- (NSString *)name;
- (NSString *)internalName;
- (NSString *)uniqueID;
- (NSString *)guid;
- (NSString *)chatIdentifier;
- (NSArray *)participants;
- (NSString *)ID;
- (NSString *)sender;
- (NSAttributedString *)body;
- (NSString *)plainBody;
- (NSString *)text;
- (unsigned long long)flags;
- (void)setSender:(NSString *)sender;
- (void)setHandle:(NSString *)handle;
- (void)setAccount:(NSString *)account;
- (void)setAccountID:(NSString *)accountID;
- (void)setService:(NSString *)service;
- (void)setBody:(NSAttributedString *)body;
- (void)setPlainBody:(NSString *)plainBody;
- (void)setTime:(NSDate *)time;
- (void)setTimeDelivered:(NSDate *)timeDelivered;
- (void)setGuid:(NSString *)guid;
- (void)setFlags:(unsigned long long)flags;
- (void)setIsFromMe:(BOOL)isFromMe;
- (void)setIsFinished:(BOOL)isFinished;
- (void)setIsSent:(BOOL)isSent;
- (void)setIsDelivered:(BOOL)isDelivered;
- (void)setErrorCode:(unsigned int)errorCode;
- (void)setRoomName:(NSString *)roomName;
- (void)didSendMessage:(id)message forChat:(id)chat style:(unsigned char)style;
- (void)didReceiveMessage:(id)message forChat:(id)chat style:(unsigned char)style;
- (void)notifyDidSendMessageID:(NSString *)messageID;
- (void)didReceiveMessageDeliveryReceiptForMessageID:(NSString *)messageID date:(NSDate *)date;
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion;
- (id)delegate;
- (id)firstRunDelegate;
- (id)navigationController;
- (NSArray *)activeAccounts;
- (NSArray *)accounts;
- (NSArray *)accountsForService:(id)service;
- (NSArray *)activeSessions;
- (id)anySessionForServiceName:(NSString *)serviceName;
- (id)sessionForAccount:(id)account;
- (BOOL)isAccountActive:(id)account;
- (NSString *)accountID;
- (id)session;
- (void)createSessionIfNecessary;
- (void)activateAccount:(NSString *)accountID;
+ (id)sharedAccountController;
- (NSArray *)fileTransferGUIDs;
- (id)transferForGUID:(NSString *)guid;
- (void)endTransfer:(NSString *)guid;
- (NSString *)localPath;
- (NSURL *)localURL;
- (NSString *)filename;
- (NSString *)mimeType;
- (void)setTransferState:(NSInteger)state;
@end

static BOOL IsIMessageServiceObject(id obj) {
    if (!obj) return YES;
    NSString *svcName = nil;
    if ([obj respondsToSelector:@selector(serviceName)]) {
        svcName = [obj serviceName];
    } else if ([obj respondsToSelector:@selector(service)]) {
        id svc = [obj service];
        if ([svc isKindOfClass:[NSString class]]) {
            svcName = (NSString *)svc;
        } else if ([svc respondsToSelector:@selector(internalName)]) {
            svcName = [svc internalName];
        } else if ([svc respondsToSelector:@selector(name)]) {
            svcName = [svc name];
        }
    } else if ([obj respondsToSelector:@selector(internalName)]) {
        svcName = [obj internalName];
    } else if ([obj respondsToSelector:@selector(name)]) {
        svcName = [obj name];
    }
    if (!svcName || svcName.length == 0) {
        NSString *clsName = NSStringFromClass([obj class]);
        if (clsName && [clsName rangeOfString:@"Madrid" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
        return YES;
    }
    return imb_is_imessage_service_name([svcName UTF8String]) ? YES : NO;
}

static void EvalCurrentAccountState(BOOL origConn, BOOL origAct, int origReg, int origLogin,
                                    imb_account_effective_state_t *outState) {
    imb_account_raw_state_t raw;
    raw.bridge_enabled = IsBridgeEnabledNow();
    raw.orig_connected = origConn;
    raw.orig_active = origAct;
    raw.orig_reg_status = origReg;
    raw.orig_login_status = origLogin;
    imb_eval_account_state(&raw, outState);
}

/* ==================== Stage 1: IMAccount / IMDAccount / CNFRegWizardController ==================== */

static BOOL (*orig_IMAccount_isConnected)(id, SEL) = NULL;
static BOOL (*orig_IMAccount_isActive)(id, SEL) = NULL;
static BOOL (*orig_IMAccount_isRegistered)(id, SEL) = NULL;
static BOOL (*orig_IMAccount_isOperational)(id, SEL) = NULL;
static long long (*orig_IMAccount_registrationStatus)(id, SEL) = NULL;
static long long (*orig_IMAccount_loginStatus)(id, SEL) = NULL;
static BOOL (*orig_IMAccount_hasCapability)(id, SEL, unsigned long long) = NULL;
static BOOL (*orig_IMAccount_canSendMessages)(id, SEL) = NULL;

static BOOL hook_IMAccount_isConnected(id self, SEL _cmd) {
    BOOL orig = orig_IMAccount_isConnected ? orig_IMAccount_isConnected(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    imb_account_effective_state_t st;
    EvalCurrentAccountState(orig, orig, 0, 0, &st);
    return st.is_connected;
}

static BOOL hook_IMAccount_isActive(id self, SEL _cmd) {
    BOOL orig = orig_IMAccount_isActive ? orig_IMAccount_isActive(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    imb_account_effective_state_t st;
    EvalCurrentAccountState(orig, orig, 0, 0, &st);
    return st.is_active;
}

static BOOL hook_IMAccount_isRegistered(id self, SEL _cmd) {
    BOOL orig = orig_IMAccount_isRegistered ? orig_IMAccount_isRegistered(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMAccount_isOperational(id self, SEL _cmd) {
    BOOL orig = orig_IMAccount_isOperational ? orig_IMAccount_isOperational(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static long long hook_IMAccount_registrationStatus(id self, SEL _cmd) {
    long long orig = orig_IMAccount_registrationStatus ? orig_IMAccount_registrationStatus(self, _cmd) : 0;
    if (!IsIMessageServiceObject(self)) return orig;
    imb_account_effective_state_t st;
    EvalCurrentAccountState(NO, NO, (int)orig, 0, &st);
    return (long long)st.registration_status;
}

static long long hook_IMAccount_loginStatus(id self, SEL _cmd) {
    long long orig = orig_IMAccount_loginStatus ? orig_IMAccount_loginStatus(self, _cmd) : 0;
    if (!IsIMessageServiceObject(self)) return orig;
    imb_account_effective_state_t st;
    EvalCurrentAccountState(NO, NO, 0, (int)orig, &st);
    return (long long)st.login_status;
}

static BOOL hook_IMAccount_hasCapability(id self, SEL _cmd, unsigned long long cap) {
    BOOL orig = orig_IMAccount_hasCapability ? orig_IMAccount_hasCapability(self, _cmd, cap) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    if (IsBridgeEnabledNow() && imb_should_spoof_capability(true, "iMessage")) {
        return YES;
    }
    return orig;
}

static BOOL hook_IMAccount_canSendMessages(id self, SEL _cmd) {
    BOOL orig = orig_IMAccount_canSendMessages ? orig_IMAccount_canSendMessages(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL (*orig_IMDAccount_isConnected)(id, SEL) = NULL;
static BOOL (*orig_IMDAccount_isActive)(id, SEL) = NULL;
static BOOL (*orig_IMDAccount_isRegistered)(id, SEL) = NULL;
static BOOL (*orig_IMDAccount_isDisabled)(id, SEL) = NULL;
static BOOL (*orig_IMDAccount_canSend)(id, SEL) = NULL;
static long long (*orig_IMDAccount_registrationStatus)(id, SEL) = NULL;
static long long (*orig_IMDAccount_loginStatus)(id, SEL) = NULL;
static id (*orig_IMDAccount_registrationAlertInfo)(id, SEL) = NULL;
static long long (*orig_IMDAccount_registrationError)(id, SEL) = NULL;
static void (*orig_IMDAccount_setRegistrationStatus)(id, SEL, long long, long long, id) = NULL;

static BOOL hook_IMDAccount_isConnected(id self, SEL _cmd) {
    BOOL orig = orig_IMDAccount_isConnected ? orig_IMDAccount_isConnected(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMDAccount_isActive(id self, SEL _cmd) {
    BOOL orig = orig_IMDAccount_isActive ? orig_IMDAccount_isActive(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMDAccount_isRegistered(id self, SEL _cmd) {
    BOOL orig = orig_IMDAccount_isRegistered ? orig_IMDAccount_isRegistered(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMDAccount_isDisabled(id self, SEL _cmd) {
    BOOL orig = orig_IMDAccount_isDisabled ? orig_IMDAccount_isDisabled(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? NO : orig;
}

static BOOL hook_IMDAccount_canSend(id self, SEL _cmd) {
    BOOL orig = orig_IMDAccount_canSend ? orig_IMDAccount_canSend(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static long long hook_IMDAccount_registrationStatus(id self, SEL _cmd) {
    long long orig = orig_IMDAccount_registrationStatus ? orig_IMDAccount_registrationStatus(self, _cmd) : 0;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? IMB_REG_STATUS_REGISTERED : orig;
}

static long long hook_IMDAccount_loginStatus(id self, SEL _cmd) {
    long long orig = orig_IMDAccount_loginStatus ? orig_IMDAccount_loginStatus(self, _cmd) : 0;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? IMB_LOGIN_STATUS_LOGGED_IN : orig;
}

static id hook_IMDAccount_registrationAlertInfo(id self, SEL _cmd) {
    if (IsIMessageServiceObject(self) && IsBridgeEnabledNow()) {
        return nil;
    }
    return orig_IMDAccount_registrationAlertInfo ? orig_IMDAccount_registrationAlertInfo(self, _cmd) : nil;
}

static long long hook_IMDAccount_registrationError(id self, SEL _cmd) {
    if (IsIMessageServiceObject(self) && IsBridgeEnabledNow()) {
        return 0;
    }
    return orig_IMDAccount_registrationError ? orig_IMDAccount_registrationError(self, _cmd) : 0;
}

static void hook_IMDAccount_setRegistrationStatus(id self, SEL _cmd, long long status, long long error, id alertInfo) {
    if (IsIMessageServiceObject(self) && IsBridgeEnabledNow()) {
        if (orig_IMDAccount_setRegistrationStatus) {
            orig_IMDAccount_setRegistrationStatus(self, _cmd, IMB_REG_STATUS_REGISTERED, 0, nil);
        }
        return;
    }
    if (orig_IMDAccount_setRegistrationStatus) {
        orig_IMDAccount_setRegistrationStatus(self, _cmd, status, error, alertInfo);
    }
}

static BOOL gIsMobileSMS = NO;

/* ==================== Stage 1A: Reachability, Accounts & Send Enablement ==================== */

static BOOL (*orig_IMAccount_isUsableForSending)(id, SEL) = NULL;
static BOOL hook_IMAccount_isUsableForSending(id self, SEL _cmd) {
    BOOL orig = orig_IMAccount_isUsableForSending ? orig_IMAccount_isUsableForSending(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL (*orig_IMServiceImpl_isEnabled)(id, SEL) = NULL;
static BOOL (*orig_IMServiceImpl_ckIsMadridEnabled)(id, SEL) = NULL;
static BOOL (*orig_IMServiceImpl_ckIsIMessage)(id, SEL) = NULL;
static BOOL (*orig_IMServiceImpl_ckIsSMS)(id, SEL) = NULL;
static BOOL (*orig_IMServiceImpl_ckDisplayColor)(id, SEL) = NULL;
static BOOL (*orig_IMServiceImpl_canSendToRecipients)(id, SEL, id, id, BOOL) = NULL;
static BOOL (*orig_IMServiceImpl_canSendParts)(id, SEL, id, id, id, id __autoreleasing *) = NULL;

static BOOL hook_IMServiceImpl_isEnabled(id self, SEL _cmd) {
    BOOL orig = orig_IMServiceImpl_isEnabled ? orig_IMServiceImpl_isEnabled(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMServiceImpl_ckIsMadridEnabled(id self, SEL _cmd) {
    BOOL orig = orig_IMServiceImpl_ckIsMadridEnabled ? orig_IMServiceImpl_ckIsMadridEnabled(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMServiceImpl_ckIsIMessage(id self, SEL _cmd) {
    BOOL orig = orig_IMServiceImpl_ckIsIMessage ? orig_IMServiceImpl_ckIsIMessage(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMServiceImpl_ckIsSMS(id self, SEL _cmd) {
    BOOL orig = orig_IMServiceImpl_ckIsSMS ? orig_IMServiceImpl_ckIsSMS(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? NO : orig;
}

static BOOL hook_IMServiceImpl_ckDisplayColor(id self, SEL _cmd) {
    BOOL orig = orig_IMServiceImpl_ckDisplayColor ? orig_IMServiceImpl_ckDisplayColor(self, _cmd) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMServiceImpl_canSendToRecipients(id self, SEL _cmd, id recipients, id attachments, BOOL alert) {
    BOOL orig = orig_IMServiceImpl_canSendToRecipients
        ? orig_IMServiceImpl_canSendToRecipients(self, _cmd, recipients, attachments, alert) : NO;
    if (!IsIMessageServiceObject(self)) return orig;
    return IsBridgeEnabledNow() ? YES : orig;
}

static BOOL hook_IMServiceImpl_canSendParts(id self, SEL _cmd, id parts, id subject, id conv, id __autoreleasing *err) {
    if (IsIMessageServiceObject(self) && IsBridgeEnabledNow()) {
        if (err) *err = nil;
        return YES;
    }
    return orig_IMServiceImpl_canSendParts
        ? orig_IMServiceImpl_canSendParts(self, _cmd, parts, subject, conv, err) : NO;
}

static BOOL (*orig_CKMadridService_ckIsMadridEnabled)(id, SEL) = NULL;
static BOOL (*orig_CKMadridService_canSendToRecipients)(id, SEL, id, id, BOOL) = NULL;
static BOOL (*orig_CKMadridService_canSendParts)(id, SEL, id, id, id, id __autoreleasing *) = NULL;

static BOOL hook_CKMadridService_ckIsMadridEnabled(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CKMadridService_ckIsMadridEnabled ? orig_CKMadridService_ckIsMadridEnabled(self, _cmd) : NO;
}

static BOOL hook_CKMadridService_canSendToRecipients(id self, SEL _cmd, id recipients, id attachments, BOOL alert) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CKMadridService_canSendToRecipients
        ? orig_CKMadridService_canSendToRecipients(self, _cmd, recipients, attachments, alert) : NO;
}

static BOOL hook_CKMadridService_canSendParts(id self, SEL _cmd, id parts, id subject, id conv, id __autoreleasing *err) {
    if (IsBridgeEnabledNow()) {
        if (err) *err = nil;
        return YES;
    }
    return orig_CKMadridService_canSendParts
        ? orig_CKMadridService_canSendParts(self, _cmd, parts, subject, conv, err) : NO;
}

static BOOL (*orig_IMAccountController_canSendMessage)(id, SEL) = NULL;
static id (*orig_IMAccountController_activeIMessageAccount)(id, SEL) = NULL;
static id (*orig_IMAccountController_bestAccountForService)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_bestOperationalAccountForService)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_bestActiveAccountForService)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_bestConnectedAccountForService)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_bestOpAccountForSending)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_activeAccountsForService)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_operationalAccountsForService)(id, SEL, id) = NULL;
static id (*orig_IMAccountController_connectedAccountsForService)(id, SEL, id) = NULL;
static BOOL (*orig_IMAccountController_accountActive)(id, SEL, id) = NULL;
static BOOL (*orig_IMAccountController_accountConnected)(id, SEL, id) = NULL;

static id FindFallbackIMessageAccountInController(id controller, id service) {
    if (!controller) return nil;
    if (service && [controller respondsToSelector:@selector(accountsForService:)]) {
        NSArray *svcAccounts = [controller accountsForService:service];
        if ([svcAccounts isKindOfClass:[NSArray class]] && svcAccounts.count > 0) {
            return svcAccounts[0];
        }
    }
    if ([controller respondsToSelector:@selector(accounts)]) {
        NSArray *allAccounts = [controller accounts];
        if ([allAccounts isKindOfClass:[NSArray class]]) {
            for (id acct in allAccounts) {
                if (IsIMessageServiceObject(acct)) {
                    return acct;
                }
            }
        }
    }
    return nil;
}

static NSArray *FindFallbackIMessageAccountsArrayInController(id controller, id service) {
    if (!controller) return nil;
    if (service && [controller respondsToSelector:@selector(accountsForService:)]) {
        NSArray *svcAccounts = [controller accountsForService:service];
        if ([svcAccounts isKindOfClass:[NSArray class]] && svcAccounts.count > 0) {
            return svcAccounts;
        }
    }
    id single = FindFallbackIMessageAccountInController(controller, service);
    return single ? @[single] : nil;
}

static BOOL hook_IMAccountController_canSendMessage(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_IMAccountController_canSendMessage ? orig_IMAccountController_canSendMessage(self, _cmd) : NO;
}

static id hook_IMAccountController_activeIMessageAccount(id self, SEL _cmd) {
    id orig = orig_IMAccountController_activeIMessageAccount ? orig_IMAccountController_activeIMessageAccount(self, _cmd) : nil;
    if (orig || !IsBridgeEnabledNow()) return orig;
    return FindFallbackIMessageAccountInController(self, nil);
}

static id hook_IMAccountController_bestAccountForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_bestAccountForService ? orig_IMAccountController_bestAccountForService(self, _cmd, service) : nil;
    if (orig || !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) return orig;
    return FindFallbackIMessageAccountInController(self, service);
}

static id hook_IMAccountController_bestOperationalAccountForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_bestOperationalAccountForService
        ? orig_IMAccountController_bestOperationalAccountForService(self, _cmd, service) : nil;
    if (orig || !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) return orig;
    return FindFallbackIMessageAccountInController(self, service);
}

static id hook_IMAccountController_bestActiveAccountForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_bestActiveAccountForService
        ? orig_IMAccountController_bestActiveAccountForService(self, _cmd, service) : nil;
    if (orig || !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) return orig;
    return FindFallbackIMessageAccountInController(self, service);
}

static id hook_IMAccountController_bestConnectedAccountForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_bestConnectedAccountForService
        ? orig_IMAccountController_bestConnectedAccountForService(self, _cmd, service) : nil;
    if (orig || !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) return orig;
    return FindFallbackIMessageAccountInController(self, service);
}

static id hook_IMAccountController_bestOpAccountForSending(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_bestOpAccountForSending
        ? orig_IMAccountController_bestOpAccountForSending(self, _cmd, service) : nil;
    if (orig || !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) return orig;
    return FindFallbackIMessageAccountInController(self, service);
}

static id hook_IMAccountController_activeAccountsForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_activeAccountsForService
        ? orig_IMAccountController_activeAccountsForService(self, _cmd, service) : nil;
    if (([orig isKindOfClass:[NSArray class]] && [(NSArray *)orig count] > 0) ||
        !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) {
        return orig;
    }
    return FindFallbackIMessageAccountsArrayInController(self, service) ?: orig;
}

static id hook_IMAccountController_operationalAccountsForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_operationalAccountsForService
        ? orig_IMAccountController_operationalAccountsForService(self, _cmd, service) : nil;
    if (([orig isKindOfClass:[NSArray class]] && [(NSArray *)orig count] > 0) ||
        !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) {
        return orig;
    }
    return FindFallbackIMessageAccountsArrayInController(self, service) ?: orig;
}

static id hook_IMAccountController_connectedAccountsForService(id self, SEL _cmd, id service) {
    id orig = orig_IMAccountController_connectedAccountsForService
        ? orig_IMAccountController_connectedAccountsForService(self, _cmd, service) : nil;
    if (([orig isKindOfClass:[NSArray class]] && [(NSArray *)orig count] > 0) ||
        !IsBridgeEnabledNow() || !IsIMessageServiceObject(service)) {
        return orig;
    }
    return FindFallbackIMessageAccountsArrayInController(self, service) ?: orig;
}

static BOOL hook_IMAccountController_accountActive(id self, SEL _cmd, id account) {
    if (IsBridgeEnabledNow() && account && IsIMessageServiceObject(account)) return YES;
    return orig_IMAccountController_accountActive
        ? orig_IMAccountController_accountActive(self, _cmd, account) : NO;
}

static BOOL hook_IMAccountController_accountConnected(id self, SEL _cmd, id account) {
    if (IsBridgeEnabledNow() && account && IsIMessageServiceObject(account)) return YES;
    return orig_IMAccountController_accountConnected
        ? orig_IMAccountController_accountConnected(self, _cmd, account) : NO;
}

static BOOL (*orig_IDSIDQuery_refreshDestinations)(id, SEL, id, id, id, id, id) = NULL;
static BOOL (*orig_IDSIDQuery_currentDestinations)(id, SEL, id, id, id, id, id) = NULL;
static BOOL (*orig_IDSIDQuery_requestDestinations)(id, SEL, id, id, id, id, id) = NULL;
static BOOL (*orig_IDSIDQuery_refreshDestination)(id, SEL, id, id, id, id, id) = NULL;
static BOOL (*orig_IDSIDQuery_currentDestination)(id, SEL, id, id, id, id, id) = NULL;
static BOOL (*orig_IDSIDQuery_requestDestination)(id, SEL, id, id, id, id, id) = NULL;
static long long (*orig_IDSIDQuery_cachedStatus)(id, SEL, id, id, id) = NULL;

static BOOL IsIDSServiceIMessage(id service) {
    if (!service) return YES;
    if ([service isKindOfClass:[NSString class]]) {
        return imb_is_imessage_service_name([(NSString *)service UTF8String]) ? YES : NO;
    }
    return IsIMessageServiceObject(service);
}

static void MaybePostDeepSeekInitFromRecipientObj(id recipientObj) {
    if (!gIsMobileSMS || !IsBridgeEnabledNow() || !recipientObj) return;
    NSString *ident = nil;
    if ([recipientObj isKindOfClass:[NSString class]]) {
        ident = (NSString *)recipientObj;
    } else if ([recipientObj respondsToSelector:@selector(ID)]) {
        id raw = [recipientObj ID];
        if ([raw isKindOfClass:[NSString class]]) ident = (NSString *)raw;
    } else if ([recipientObj respondsToSelector:@selector(chatIdentifier)]) {
        id raw = [recipientObj chatIdentifier];
        if ([raw isKindOfClass:[NSString class]]) ident = (NSString *)raw;
    }
    if (!ident.length) return;
    if (!imb_is_deepseek_account(ident.UTF8String, '-')) return;
    if (imb_has_deepseek_init_sent(NULL)) return;
    static time_t sLastPost = 0;
    time_t now = time(NULL);
    if (now - sLastPost < 2) return;
    sLastPost = now;
    notify_post(kNotifyDeepSeekInit);
}

static void MaybePostDeepSeekInitFromRecipients(id recipients) {
    if (!gIsMobileSMS || !IsBridgeEnabledNow() || !recipients) return;
    if ([recipients conformsToProtocol:@protocol(NSFastEnumeration)]) {
        for (id r in recipients) {
            MaybePostDeepSeekInitFromRecipientObj(r);
        }
    } else {
        MaybePostDeepSeekInitFromRecipientObj(recipients);
    }
}

static BOOL HandleIDSPluralStatusQuery(id destinations, id service, id queue, id completionBlock) {
    if (!IsBridgeEnabledNow() || !IsIDSServiceIMessage(service)) {
        return NO;
    }
    MaybePostDeepSeekInitFromRecipients(destinations);
    NSMutableDictionary *statusDict = [NSMutableDictionary dictionary];
    if ([destinations conformsToProtocol:@protocol(NSFastEnumeration)]) {
        for (id dest in destinations) {
            if (dest) {
                statusDict[dest] = @(IMB_IDS_STATUS_VALID);
            }
        }
    }
    if (completionBlock) {
        void (^cb)(NSDictionary *) = [completionBlock copy];
        dispatch_queue_t q = queue ? (dispatch_queue_t)queue : dispatch_get_main_queue();
        dispatch_async(q, ^{
            if (cb) cb(statusDict);
        });
    }
    return YES;
}

static BOOL HandleIDSSingularStatusQuery(id destination, id service, id queue, id completionBlock) {
    if (!IsBridgeEnabledNow() || !IsIDSServiceIMessage(service)) {
        return NO;
    }
    MaybePostDeepSeekInitFromRecipientObj(destination);
    if (completionBlock) {
        void (^cb)(long long) = [completionBlock copy];
        dispatch_queue_t q = queue ? (dispatch_queue_t)queue : dispatch_get_main_queue();
        dispatch_async(q, ^{
            if (cb) cb((long long)IMB_IDS_STATUS_VALID);
        });
    }
    return YES;
}

static BOOL hook_IDSIDQuery_refreshDestinations(id self, SEL _cmd, id destinations, id service, id listenerID, id queue, id completionBlock) {
    if (HandleIDSPluralStatusQuery(destinations, service, queue, completionBlock)) {
        return YES;
    }
    return orig_IDSIDQuery_refreshDestinations
        ? orig_IDSIDQuery_refreshDestinations(self, _cmd, destinations, service, listenerID, queue, completionBlock) : NO;
}

static BOOL hook_IDSIDQuery_currentDestinations(id self, SEL _cmd, id destinations, id service, id listenerID, id queue, id completionBlock) {
    if (HandleIDSPluralStatusQuery(destinations, service, queue, completionBlock)) {
        return YES;
    }
    return orig_IDSIDQuery_currentDestinations
        ? orig_IDSIDQuery_currentDestinations(self, _cmd, destinations, service, listenerID, queue, completionBlock) : NO;
}

static BOOL hook_IDSIDQuery_requestDestinations(id self, SEL _cmd, id destinations, id service, id listenerID, id queue, id completionBlock) {
    if (HandleIDSPluralStatusQuery(destinations, service, queue, completionBlock)) {
        return YES;
    }
    return orig_IDSIDQuery_requestDestinations
        ? orig_IDSIDQuery_requestDestinations(self, _cmd, destinations, service, listenerID, queue, completionBlock) : NO;
}

static BOOL hook_IDSIDQuery_refreshDestination(id self, SEL _cmd, id destination, id service, id listenerID, id queue, id completionBlock) {
    if (HandleIDSSingularStatusQuery(destination, service, queue, completionBlock)) {
        return YES;
    }
    return orig_IDSIDQuery_refreshDestination
        ? orig_IDSIDQuery_refreshDestination(self, _cmd, destination, service, listenerID, queue, completionBlock) : NO;
}

static BOOL hook_IDSIDQuery_currentDestination(id self, SEL _cmd, id destination, id service, id listenerID, id queue, id completionBlock) {
    if (HandleIDSSingularStatusQuery(destination, service, queue, completionBlock)) {
        return YES;
    }
    return orig_IDSIDQuery_currentDestination
        ? orig_IDSIDQuery_currentDestination(self, _cmd, destination, service, listenerID, queue, completionBlock) : NO;
}

static BOOL hook_IDSIDQuery_requestDestination(id self, SEL _cmd, id destination, id service, id listenerID, id queue, id completionBlock) {
    if (HandleIDSSingularStatusQuery(destination, service, queue, completionBlock)) {
        return YES;
    }
    return orig_IDSIDQuery_requestDestination
        ? orig_IDSIDQuery_requestDestination(self, _cmd, destination, service, listenerID, queue, completionBlock) : NO;
}

static long long hook_IDSIDQuery_cachedStatus(id self, SEL _cmd, id destination, id service, id listenerID) {
    if (IsBridgeEnabledNow() && IsIDSServiceIMessage(service)) {
        return (long long)IMB_IDS_STATUS_VALID;
    }
    return orig_IDSIDQuery_cachedStatus
        ? orig_IDSIDQuery_cachedStatus(self, _cmd, destination, service, listenerID) : 0;
}

static long long (*orig_IMIDStatus_statusForIDOnService)(id, SEL, id, id) = NULL;
static long long hook_IMIDStatus_statusForIDOnService(id self, SEL _cmd, id identifier, id service) {
    if (IsBridgeEnabledNow() && IsIMessageServiceObject(service)) {
        return (long long)IMB_IDS_STATUS_VALID;
    }
    return orig_IMIDStatus_statusForIDOnService
        ? orig_IMIDStatus_statusForIDOnService(self, _cmd, identifier, service) : 0;
}

static BOOL (*orig_CKConversation_canSendToRecipients)(id, SEL, id, id, BOOL) = NULL;
static BOOL (*orig_CKConversation_canSendToRecipientsUnable)(id, SEL, id, id, BOOL) = NULL;
static BOOL (*orig_CKConversation_iMsgCanSendToRecipients)(id, SEL, id, id, BOOL) = NULL;
static BOOL (*orig_CKConversation_canSendToRecipientsMadrid)(id, SEL, id, id, BOOL, BOOL) = NULL;
static BOOL (*orig_CKConversation_canSendWithError)(id, SEL, signed char *) = NULL;
static BOOL (*orig_CKConversation_canSendComposition)(id, SEL, id, id __autoreleasing *) = NULL;
static BOOL (*orig_CKConversation_canSendParts)(id, SEL, id, id, id __autoreleasing *) = NULL;
static BOOL (*orig_CKConversation_canSendPartsOnSvc)(id, SEL, id, id, id, id __autoreleasing *) = NULL;
static id (*orig_CKConversation_preferredSvcWithCanSend)(id, SEL, signed char *, signed char *) = NULL;
static id (*orig_CKConversation_preferredSvcCheckWithServer)(id, SEL, BOOL, signed char *, signed char *) = NULL;
static BOOL (*orig_CKConversation_chatHasValidAccount)(id, SEL, id, id) = NULL;
static BOOL (*orig_CKConversation_accountIsOperational)(id, SEL, id, id) = NULL;
static BOOL (*orig_CKConversation_outgoingBubbleColor)(id, SEL) = NULL;
static BOOL (*orig_CKConversation_buttonColor)(id, SEL) = NULL;
static BOOL (*orig_CKConversation_isMadrid)(id, SEL) = NULL;

static id ResolveIMessageServiceFallback(void) {
    Class svcCls = objc_getClass("IMServiceImpl");
    if (!svcCls) return nil;
    SEL iMsgSel = NSSelectorFromString(@"iMessageService");
    if ([svcCls respondsToSelector:iMsgSel]) {
        id svc = ((id (*)(id, SEL))[svcCls methodForSelector:iMsgSel])(svcCls, iMsgSel);
        if (svc) return svc;
    }
    SEL byIntSel = NSSelectorFromString(@"serviceWithInternalName:");
    if ([svcCls respondsToSelector:byIntSel]) {
        id svc = ((id (*)(id, SEL, id))[svcCls methodForSelector:byIntSel])(svcCls, byIntSel, @"Madrid");
        if (svc) return svc;
    }
    SEL byNameSel = NSSelectorFromString(@"serviceWithName:");
    if ([svcCls respondsToSelector:byNameSel]) {
        id svc = ((id (*)(id, SEL, id))[svcCls methodForSelector:byNameSel])(svcCls, byNameSel, @"iMessage");
        if (svc) return svc;
    }
    return nil;
}

static BOOL hook_CKConversation_canSendToRecipients(id self, SEL _cmd, id recipients, id attachments, BOOL alert) {
    if (IsBridgeEnabledNow()) {
        MaybePostDeepSeekInitFromRecipients(recipients);
        return YES;
    }
    return orig_CKConversation_canSendToRecipients
        ? orig_CKConversation_canSendToRecipients(self, _cmd, recipients, attachments, alert) : NO;
}

static BOOL hook_CKConversation_canSendToRecipientsUnable(id self, SEL _cmd, id recipients, id attachments, BOOL alert) {
    if (IsBridgeEnabledNow()) {
        MaybePostDeepSeekInitFromRecipients(recipients);
        return YES;
    }
    return orig_CKConversation_canSendToRecipientsUnable
        ? orig_CKConversation_canSendToRecipientsUnable(self, _cmd, recipients, attachments, alert) : NO;
}

static BOOL hook_CKConversation_iMsgCanSendToRecipients(id self, SEL _cmd, id recipients, id attachments, BOOL alert) {
    if (IsBridgeEnabledNow()) {
        MaybePostDeepSeekInitFromRecipients(recipients);
        return YES;
    }
    return orig_CKConversation_iMsgCanSendToRecipients
        ? orig_CKConversation_iMsgCanSendToRecipients(self, _cmd, recipients, attachments, alert) : NO;
}

static BOOL hook_CKConversation_canSendToRecipientsMadrid(id self, SEL _cmd, id recipients, id attachments, BOOL alert, BOOL isMadrid) {
    if (IsBridgeEnabledNow()) {
        MaybePostDeepSeekInitFromRecipients(recipients);
        return YES;
    }
    return orig_CKConversation_canSendToRecipientsMadrid
        ? orig_CKConversation_canSendToRecipientsMadrid(self, _cmd, recipients, attachments, alert, isMadrid) : NO;
}

static BOOL hook_CKConversation_canSendWithError(id self, SEL _cmd, signed char *error) {
    if (IsBridgeEnabledNow()) {
        if (error) *error = 0;
        return YES;
    }
    return orig_CKConversation_canSendWithError ? orig_CKConversation_canSendWithError(self, _cmd, error) : NO;
}

static BOOL hook_CKConversation_canSendComposition(id self, SEL _cmd, id comp, id __autoreleasing *error) {
    if (IsBridgeEnabledNow()) {
        if (error) *error = nil;
        return YES;
    }
    return orig_CKConversation_canSendComposition
        ? orig_CKConversation_canSendComposition(self, _cmd, comp, error) : NO;
}

static BOOL hook_CKConversation_canSendParts(id self, SEL _cmd, id parts, id subject, id __autoreleasing *error) {
    if (IsBridgeEnabledNow()) {
        if (error) *error = nil;
        return YES;
    }
    return orig_CKConversation_canSendParts
        ? orig_CKConversation_canSendParts(self, _cmd, parts, subject, error) : NO;
}

static BOOL hook_CKConversation_canSendPartsOnSvc(id self, SEL _cmd, id parts, id subject, id service, id __autoreleasing *error) {
    if (IsBridgeEnabledNow() && IsIMessageServiceObject(service)) {
        if (error) *error = nil;
        return YES;
    }
    return orig_CKConversation_canSendPartsOnSvc
        ? orig_CKConversation_canSendPartsOnSvc(self, _cmd, parts, subject, service, error) : NO;
}

static id hook_CKConversation_preferredSvcWithCanSend(id self, SEL _cmd, signed char *canSend, signed char *error) {
    id orig = orig_CKConversation_preferredSvcWithCanSend
        ? orig_CKConversation_preferredSvcWithCanSend(self, _cmd, canSend, error) : nil;
    if (IsBridgeEnabledNow()) {
        if (canSend) *canSend = 1;
        if (error) *error = 0;
        if (!orig) {
            orig = ResolveIMessageServiceFallback();
        }
    }
    return orig;
}

static id hook_CKConversation_preferredSvcCheckWithServer(id self, SEL _cmd, BOOL checkServer, signed char *canSend, signed char *error) {
    id orig = orig_CKConversation_preferredSvcCheckWithServer
        ? orig_CKConversation_preferredSvcCheckWithServer(self, _cmd, checkServer, canSend, error) : nil;
    if (IsBridgeEnabledNow()) {
        if (canSend) *canSend = 1;
        if (error) *error = 0;
        if (!orig) {
            orig = ResolveIMessageServiceFallback();
        }
    }
    return orig;
}

static BOOL hook_CKConversation_chatHasValidAccount(id self, SEL _cmd, id chat, id service) {
    if (IsBridgeEnabledNow() && IsIMessageServiceObject(service)) return YES;
    return orig_CKConversation_chatHasValidAccount
        ? orig_CKConversation_chatHasValidAccount(self, _cmd, chat, service) : NO;
}

static BOOL hook_CKConversation_accountIsOperational(id self, SEL _cmd, id account, id service) {
    if (IsBridgeEnabledNow() && IsIMessageServiceObject(service)) return YES;
    return orig_CKConversation_accountIsOperational
        ? orig_CKConversation_accountIsOperational(self, _cmd, account, service) : NO;
}

static BOOL hook_CKConversation_outgoingBubbleColor(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CKConversation_outgoingBubbleColor
        ? orig_CKConversation_outgoingBubbleColor(self, _cmd) : NO;
}

static BOOL hook_CKConversation_buttonColor(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CKConversation_buttonColor
        ? orig_CKConversation_buttonColor(self, _cmd) : NO;
}

static BOOL hook_CKConversation_isMadrid(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CKConversation_isMadrid ? orig_CKConversation_isMadrid(self, _cmd) : NO;
}

static BOOL (*orig_CKMessageEntryView_shouldDisableSendButton)(id, SEL) = NULL;
static BOOL (*orig_CKMessageEntryView_privShouldDisableSendButton)(id, SEL) = NULL;

static BOOL hook_CKMessageEntryView_shouldDisableSendButton(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CKMessageEntryView_shouldDisableSendButton
        ? orig_CKMessageEntryView_shouldDisableSendButton(self, _cmd) : NO;
}

static BOOL hook_CKMessageEntryView_privShouldDisableSendButton(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CKMessageEntryView_privShouldDisableSendButton
        ? orig_CKMessageEntryView_privShouldDisableSendButton(self, _cmd) : NO;
}

static BOOL (*orig_IMChat_canSendMessage)(id, SEL, id) = NULL;
static BOOL (*orig_IMChat_canSendTransfer)(id, SEL, id) = NULL;
static BOOL hook_IMChat_canSendMessage(id self, SEL _cmd, id message) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_IMChat_canSendMessage ? orig_IMChat_canSendMessage(self, _cmd, message) : NO;
}

static BOOL hook_IMChat_canSendTransfer(id self, SEL _cmd, id transfer) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_IMChat_canSendTransfer ? orig_IMChat_canSendTransfer(self, _cmd, transfer) : NO;
}

/* Stage 1C rich text & vector math rendering is modularized under src/richtext/ */


/* ==================== Stage 1B: Zero-Flash Setup/Location Wizard Suppression ==================== */

static BOOL IsRegistrationClassName(NSString *clsName) {
    if (!clsName || clsName.length == 0) return NO;
    return ([clsName rangeOfString:@"CNFReg"].location != NSNotFound ||
            [clsName rangeOfString:@"CKRegistration"].location != NSNotFound);
}

static BOOL IsRegistrationViewController(id vc) {
    if (!vc) return NO;
    if (IsRegistrationClassName(NSStringFromClass([vc class]))) {
        return YES;
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *nav = (UINavigationController *)vc;
        if (nav.topViewController && IsRegistrationClassName(NSStringFromClass([nav.topViewController class]))) {
            return YES;
        }
        for (UIViewController *child in nav.viewControllers) {
            if (IsRegistrationClassName(NSStringFromClass([child class]))) {
                return YES;
            }
        }
    }
    return NO;
}

static void NotifyDelegateFirstRunFinished(id vc) {
    if (!vc) return;
    SEL finishSel = NSSelectorFromString(@"firstRunControllerDidFinish:finished:");
    id del = [vc respondsToSelector:@selector(delegate)] ? [vc delegate] : nil;
    if (del && [del respondsToSelector:finishSel]) {
        ((void (*)(id, SEL, id, BOOL))[del methodForSelector:finishSel])(del, finishSel, vc, YES);
    }
    id frDel = [vc respondsToSelector:@selector(firstRunDelegate)] ? [vc firstRunDelegate] : nil;
    if (frDel && frDel != del && [frDel respondsToSelector:finishSel]) {
        ((void (*)(id, SEL, id, BOOL))[frDel methodForSelector:finishSel])(frDel, finishSel, vc, YES);
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *child in [(UINavigationController *)vc viewControllers]) {
            id cDel = [child respondsToSelector:@selector(delegate)] ? [child delegate] : nil;
            if (cDel && [cDel respondsToSelector:finishSel]) {
                ((void (*)(id, SEL, id, BOOL))[cDel methodForSelector:finishSel])(cDel, finishSel, child, YES);
            }
        }
    }
}

static void (*orig_UIViewController_presentViewController)(id, SEL, id, BOOL, void (^)(void)) = NULL;
static void (*orig_UIViewController_presentModalViewController)(id, SEL, id, BOOL) = NULL;
static void (*orig_UINavigationController_pushViewController)(id, SEL, id, BOOL) = NULL;
static void (*orig_UINavigationController_setViewControllers)(id, SEL, id, BOOL) = NULL;

static void hook_UIViewController_presentViewController(id self, SEL _cmd, id vc, BOOL animated, void (^completion)(void)) {
    if (gIsMobileSMS && IsBridgeEnabledNow() && IsRegistrationViewController(vc)) {
        MsgHookLog([NSString stringWithFormat:@"Blocked pre-presentation of registration VC: %@", NSStringFromClass([vc class])]);
        NotifyDelegateFirstRunFinished(vc);
        if (completion) {
            completion();
        }
        return;
    }
    if (orig_UIViewController_presentViewController) {
        orig_UIViewController_presentViewController(self, _cmd, vc, animated, completion);
    }
}

static void hook_UIViewController_presentModalViewController(id self, SEL _cmd, id vc, BOOL animated) {
    if (gIsMobileSMS && IsBridgeEnabledNow() && IsRegistrationViewController(vc)) {
        MsgHookLog([NSString stringWithFormat:@"Blocked pre-presentation of modal registration VC: %@", NSStringFromClass([vc class])]);
        NotifyDelegateFirstRunFinished(vc);
        return;
    }
    if (orig_UIViewController_presentModalViewController) {
        orig_UIViewController_presentModalViewController(self, _cmd, vc, animated);
    }
}

static void hook_UINavigationController_pushViewController(id self, SEL _cmd, id vc, BOOL animated) {
    if (gIsMobileSMS && IsBridgeEnabledNow() && IsRegistrationViewController(vc) && !IsRegistrationViewController(self)) {
        MsgHookLog([NSString stringWithFormat:@"Blocked navigation push of registration VC: %@", NSStringFromClass([vc class])]);
        NotifyDelegateFirstRunFinished(vc);
        return;
    }
    if (orig_UINavigationController_pushViewController) {
        orig_UINavigationController_pushViewController(self, _cmd, vc, animated);
    }
}

static void hook_UINavigationController_setViewControllers(id self, SEL _cmd, id viewControllers, BOOL animated) {
    if (gIsMobileSMS && IsBridgeEnabledNow() && !IsRegistrationViewController(self) && [viewControllers isKindOfClass:[NSArray class]]) {
        NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:[(NSArray *)viewControllers count]];
        BOOL droppedAny = NO;
        for (id item in (NSArray *)viewControllers) {
            if (IsRegistrationViewController(item)) {
                droppedAny = YES;
                NotifyDelegateFirstRunFinished(item);
            } else {
                [filtered addObject:item];
            }
        }
        if (droppedAny) {
            MsgHookLog(@"Filtered registration VC(s) from setViewControllers:animated:");
            if (filtered.count == 0) {
                return;
            }
            if (orig_UINavigationController_setViewControllers) {
                orig_UINavigationController_setViewControllers(self, _cmd, filtered, animated);
            }
            return;
        }
    }
    if (orig_UINavigationController_setViewControllers) {
        orig_UINavigationController_setViewControllers(self, _cmd, viewControllers, animated);
    }
}

static BOOL (*orig_CNFRegWizard_clsShouldShowFirstRun)(id, SEL) = NULL;
static BOOL (*orig_CNFRegWizard_clsShouldShowFirstRunArg)(id, SEL, id) = NULL;
static BOOL (*orig_CNFRegWizard_instShouldShowFirstRun)(id, SEL) = NULL;
static BOOL (*orig_CNFRegWizard_instShouldShowFirstRunArg)(id, SEL, id) = NULL;
static void (*orig_CNFRegWizard_viewWillAppear)(id, SEL, BOOL) = NULL;
static void (*orig_CNFRegWizard_viewDidAppear)(id, SEL, BOOL) = NULL;

static BOOL hook_CNFRegWizard_clsShouldShowFirstRun(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CNFRegWizard_clsShouldShowFirstRun ? orig_CNFRegWizard_clsShouldShowFirstRun(self, _cmd) : YES;
}

static BOOL hook_CNFRegWizard_clsShouldShowFirstRunArg(id self, SEL _cmd, id arg) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CNFRegWizard_clsShouldShowFirstRunArg ? orig_CNFRegWizard_clsShouldShowFirstRunArg(self, _cmd, arg) : YES;
}

static BOOL hook_CNFRegWizard_instShouldShowFirstRun(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CNFRegWizard_instShouldShowFirstRun ? orig_CNFRegWizard_instShouldShowFirstRun(self, _cmd) : YES;
}

static BOOL hook_CNFRegWizard_instShouldShowFirstRunArg(id self, SEL _cmd, id arg) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CNFRegWizard_instShouldShowFirstRunArg ? orig_CNFRegWizard_instShouldShowFirstRunArg(self, _cmd, arg) : YES;
}

static void hook_CNFRegWizard_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (IsBridgeEnabledNow()) {
        NotifyDelegateFirstRunFinished(self);
        if ([self respondsToSelector:@selector(dismissViewControllerAnimated:completion:)]) {
            [self dismissViewControllerAnimated:NO completion:nil];
        }
        return;
    }
    if (orig_CNFRegWizard_viewWillAppear) {
        orig_CNFRegWizard_viewWillAppear(self, _cmd, animated);
    }
}

static void hook_CNFRegWizard_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_CNFRegWizard_viewDidAppear) {
        orig_CNFRegWizard_viewDidAppear(self, _cmd, animated);
    }
    if (IsBridgeEnabledNow()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NotifyDelegateFirstRunFinished(self);
            if ([self respondsToSelector:@selector(dismissViewControllerAnimated:completion:)]) {
                [self dismissViewControllerAnimated:NO completion:nil];
            }
        });
    }
}

static BOOL (*orig_CNFRegController_isServiceSupported)(id, SEL) = NULL;
static BOOL (*orig_CNFRegController_isServiceEnabled)(id, SEL) = NULL;
static BOOL (*orig_CNFRegController_isConnected)(id, SEL) = NULL;
static BOOL (*orig_CNFRegController_serviceReady)(id, SEL) = NULL;
static BOOL (*orig_CNFRegController_hasFailedLogin)(id, SEL) = NULL;
static BOOL (*orig_CNFRegController_shouldShowAlertForError)(id, SEL, id) = NULL;

static BOOL hook_CNFRegController_isServiceSupported(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CNFRegController_isServiceSupported ? orig_CNFRegController_isServiceSupported(self, _cmd) : NO;
}

static BOOL hook_CNFRegController_isServiceEnabled(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CNFRegController_isServiceEnabled ? orig_CNFRegController_isServiceEnabled(self, _cmd) : NO;
}

static BOOL hook_CNFRegController_isConnected(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CNFRegController_isConnected ? orig_CNFRegController_isConnected(self, _cmd) : NO;
}

static BOOL hook_CNFRegController_serviceReady(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return YES;
    return orig_CNFRegController_serviceReady ? orig_CNFRegController_serviceReady(self, _cmd) : NO;
}

static BOOL hook_CNFRegController_hasFailedLogin(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CNFRegController_hasFailedLogin ? orig_CNFRegController_hasFailedLogin(self, _cmd) : NO;
}

static BOOL hook_CNFRegController_shouldShowAlertForError(id self, SEL _cmd, id error) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CNFRegController_shouldShowAlertForError
        ? orig_CNFRegController_shouldShowAlertForError(self, _cmd, error) : NO;
}

static void (*orig_SMSApp_showRegWizard)(id, SEL) = NULL;
static void (*orig_SMSApp_showRegWizardArg)(id, SEL, id) = NULL;
static void (*orig_SMSApp_privShowRegWizard)(id, SEL) = NULL;
static void (*orig_SMSApp_presentRegWizard)(id, SEL) = NULL;
static BOOL (*orig_SMSApp_shouldShowRegWizard)(id, SEL) = NULL;
static BOOL (*orig_SMSApp_privShouldShowRegWizard)(id, SEL) = NULL;

static void (*orig_CKMessages_showRegWizard)(id, SEL) = NULL;
static void (*orig_CKMessages_showRegWizardArg)(id, SEL, id) = NULL;
static void (*orig_CKMessages_privShowRegWizard)(id, SEL) = NULL;
static void (*orig_CKMessages_presentRegWizard)(id, SEL) = NULL;
static BOOL (*orig_CKMessages_shouldShowRegWizard)(id, SEL) = NULL;
static BOOL (*orig_CKMessages_privShouldShowRegWizard)(id, SEL) = NULL;

static void hook_SMSApp_showRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return;
    if (orig_SMSApp_showRegWizard) orig_SMSApp_showRegWizard(self, _cmd);
}
static void hook_SMSApp_showRegWizardArg(id self, SEL _cmd, id arg) {
    if (IsBridgeEnabledNow()) return;
    if (orig_SMSApp_showRegWizardArg) orig_SMSApp_showRegWizardArg(self, _cmd, arg);
}
static void hook_SMSApp_privShowRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return;
    if (orig_SMSApp_privShowRegWizard) orig_SMSApp_privShowRegWizard(self, _cmd);
}
static void hook_SMSApp_presentRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return;
    if (orig_SMSApp_presentRegWizard) orig_SMSApp_presentRegWizard(self, _cmd);
}
static BOOL hook_SMSApp_shouldShowRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_SMSApp_shouldShowRegWizard ? orig_SMSApp_shouldShowRegWizard(self, _cmd) : NO;
}
static BOOL hook_SMSApp_privShouldShowRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_SMSApp_privShouldShowRegWizard ? orig_SMSApp_privShouldShowRegWizard(self, _cmd) : NO;
}

static void hook_CKMessages_showRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return;
    if (orig_CKMessages_showRegWizard) orig_CKMessages_showRegWizard(self, _cmd);
}
static void hook_CKMessages_showRegWizardArg(id self, SEL _cmd, id arg) {
    if (IsBridgeEnabledNow()) return;
    if (orig_CKMessages_showRegWizardArg) orig_CKMessages_showRegWizardArg(self, _cmd, arg);
}
static void hook_CKMessages_privShowRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return;
    if (orig_CKMessages_privShowRegWizard) orig_CKMessages_privShowRegWizard(self, _cmd);
}
static void hook_CKMessages_presentRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return;
    if (orig_CKMessages_presentRegWizard) orig_CKMessages_presentRegWizard(self, _cmd);
}
static BOOL hook_CKMessages_shouldShowRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CKMessages_shouldShowRegWizard ? orig_CKMessages_shouldShowRegWizard(self, _cmd) : NO;
}
static BOOL hook_CKMessages_privShouldShowRegWizard(id self, SEL _cmd) {
    if (IsBridgeEnabledNow()) return NO;
    return orig_CKMessages_privShouldShowRegWizard ? orig_CKMessages_privShouldShowRegWizard(self, _cmd) : NO;
}

/* ==================== Stage 2: IMDServiceSession Uplink Intercept ==================== */

typedef void (*IMDServiceSessionSendFn)(id, SEL, id, id, unsigned char);
typedef void (*IMDServiceSessionSendAcctFn)(id, SEL, id, id, unsigned char, id);
typedef void (*IMDServiceSessionProcessFn)(id, SEL, id, id, unsigned char, id);

#define MAX_HOOKED_SESSION_CLASSES 16
#define RECENT_GUID_CACHE_CAP 16
typedef struct {
    Class cls;
    IMDServiceSessionSendFn orig_send;
    IMDServiceSessionSendAcctFn orig_send_acct;
    IMDServiceSessionProcessFn orig_process;
} SessionHookSlot;

static SessionHookSlot gSessionHooks[MAX_HOOKED_SESSION_CLASSES];
static int gSessionHookCount = 0;
static pthread_mutex_t gSessionHookLock = PTHREAD_MUTEX_INITIALIZER;

static char gRecentInterceptedGuids[RECENT_GUID_CACHE_CAP][64];
static int gRecentGuidCursor = 0;
static pthread_mutex_t gRecentGuidLock = PTHREAD_MUTEX_INITIALIZER;

static BOOL CheckAndMarkInterceptedGuid(const char *guid) {
    if (!guid || guid[0] == '\0') {
        return NO;
    }
    pthread_mutex_lock(&gRecentGuidLock);
    for (int i = 0; i < RECENT_GUID_CACHE_CAP; i++) {
        if (gRecentInterceptedGuids[i][0] != '\0' &&
            strncmp(gRecentInterceptedGuids[i], guid, sizeof(gRecentInterceptedGuids[i])) == 0) {
            pthread_mutex_unlock(&gRecentGuidLock);
            return YES;
        }
    }
    snprintf(gRecentInterceptedGuids[gRecentGuidCursor], sizeof(gRecentInterceptedGuids[gRecentGuidCursor]), "%s", guid);
    gRecentGuidCursor = (gRecentGuidCursor + 1) % RECENT_GUID_CACHE_CAP;
    pthread_mutex_unlock(&gRecentGuidLock);
    return NO;
}

static BOOL IsGuidRecentlyIntercepted(const char *guid) {
    if (!guid || guid[0] == '\0') {
        return NO;
    }
    pthread_mutex_lock(&gRecentGuidLock);
    for (int i = 0; i < RECENT_GUID_CACHE_CAP; i++) {
        if (gRecentInterceptedGuids[i][0] != '\0' &&
            strncmp(gRecentInterceptedGuids[i], guid, sizeof(gRecentInterceptedGuids[i])) == 0) {
            pthread_mutex_unlock(&gRecentGuidLock);
            return YES;
        }
    }
    pthread_mutex_unlock(&gRecentGuidLock);
    return NO;
}

static IMDServiceSessionSendFn LookupOrigSend(id selfObj) {
    Class c = object_getClass(selfObj);
    pthread_mutex_lock(&gSessionHookLock);
    while (c) {
        for (int i = 0; i < gSessionHookCount; i++) {
            if (gSessionHooks[i].cls == c && gSessionHooks[i].orig_send != NULL) {
                IMDServiceSessionSendFn fn = gSessionHooks[i].orig_send;
                pthread_mutex_unlock(&gSessionHookLock);
                return fn;
            }
        }
        c = class_getSuperclass(c);
    }
    pthread_mutex_unlock(&gSessionHookLock);
    return NULL;
}

static IMDServiceSessionSendAcctFn LookupOrigSendAcct(id selfObj) {
    Class c = object_getClass(selfObj);
    pthread_mutex_lock(&gSessionHookLock);
    while (c) {
        for (int i = 0; i < gSessionHookCount; i++) {
            if (gSessionHooks[i].cls == c && gSessionHooks[i].orig_send_acct != NULL) {
                IMDServiceSessionSendAcctFn fn = gSessionHooks[i].orig_send_acct;
                pthread_mutex_unlock(&gSessionHookLock);
                return fn;
            }
        }
        c = class_getSuperclass(c);
    }
    pthread_mutex_unlock(&gSessionHookLock);
    return NULL;
}

static IMDServiceSessionProcessFn LookupOrigProcess(id selfObj) {
    Class c = object_getClass(selfObj);
    pthread_mutex_lock(&gSessionHookLock);
    while (c) {
        for (int i = 0; i < gSessionHookCount; i++) {
            if (gSessionHooks[i].cls == c && gSessionHooks[i].orig_process != NULL) {
                IMDServiceSessionProcessFn fn = gSessionHooks[i].orig_process;
                pthread_mutex_unlock(&gSessionHookLock);
                return fn;
            }
        }
        c = class_getSuperclass(c);
    }
    pthread_mutex_unlock(&gSessionHookLock);
    return NULL;
}

static NSString *ExtractChatIdentifier(id chat) {
    if (!chat) return @"";
    if ([chat isKindOfClass:[NSString class]]) {
        return (NSString *)chat;
    }
    if ([chat respondsToSelector:@selector(chatIdentifier)]) {
        NSString *cid = [chat chatIdentifier];
        if ([cid isKindOfClass:[NSString class]] && cid.length > 0) return cid;
    }
    if ([chat respondsToSelector:@selector(guid)]) {
        NSString *g = [chat guid];
        if ([g isKindOfClass:[NSString class]] && g.length > 0) return g;
    }
    if ([chat respondsToSelector:@selector(participants)]) {
        NSArray *parts = [chat participants];
        if ([parts isKindOfClass:[NSArray class]] && parts.count == 1) {
            id p = parts[0];
            if ([p isKindOfClass:[NSString class]]) return (NSString *)p;
            if ([p respondsToSelector:@selector(ID)]) {
                NSString *pid = [p ID];
                if ([pid isKindOfClass:[NSString class]]) return pid;
            }
        }
    }
    return [chat description] ?: @"";
}

static NSString *ExtractMessageText(id message) {
    if (!message) return @"";
    if ([message isKindOfClass:[NSString class]]) {
        return (NSString *)message;
    }
    if ([message respondsToSelector:@selector(plainBody)]) {
        NSString *pb = [message plainBody];
        if ([pb isKindOfClass:[NSString class]] && pb.length > 0) return pb;
    }
    if ([message respondsToSelector:@selector(body)]) {
        id b = [message body];
        if ([b isKindOfClass:[NSAttributedString class]]) {
            NSString *s = [(NSAttributedString *)b string];
            if (s.length > 0) return s;
        } else if ([b isKindOfClass:[NSString class]]) {
            return (NSString *)b;
        }
    }
    if ([message respondsToSelector:@selector(text)]) {
        id t = [message text];
        if ([t isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)t string];
        if ([t isKindOfClass:[NSString class]]) return (NSString *)t;
    }
    return @"";
}

static NSString *ExtractMessageGuid(id message) {
    if (message && [message respondsToSelector:@selector(guid)]) {
        NSString *g = [message guid];
        if ([g isKindOfClass:[NSString class]] && g.length > 0) return g;
    }
    static char guidKey;
    @synchronized (message) {
        NSString *guid = objc_getAssociatedObject(message, &guidKey);
        if (!guid) {
            guid = [[NSUUID UUID] UUIDString];
            objc_setAssociatedObject(message, &guidKey, guid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return guid;
    }
}

static void InjectReply(id session, NSString *sender, NSString *text, unsigned char style);
static void TriggerDeepSeekInitialMessageIfNeeded(id preferredSession);

static dispatch_queue_t GetConfigCommandQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("airimessage7.commands", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static dispatch_queue_t GetDeepSeekCommandQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("airimessage7.deepseek", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static NSString *SendConfigSocketRequest(NSDictionary *payload, int timeoutSec) {
    if (!payload) return nil;
    NSData *request = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!request) return nil;
    NSString *reply = nil;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd >= 0) {
        SetTimeoutsSeconds(fd, timeoutSec);
        struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = CONFIG_SOCKET};
        if (!connect(fd, (struct sockaddr *)&address, sizeof(address)) && SendFrame(fd, request)) {
            NSData *data = ReadFrame(fd);
            if (data) reply = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }
        close(fd);
    }
    return reply;
}

static void MarkDeepSeekInitCompleted(void) {
    (void)imb_mark_deepseek_init_sent(NULL);
    pthread_mutex_lock(&gDeepSeekInitLock);
    gDeepSeekInitCompleted = YES;
    pthread_mutex_unlock(&gDeepSeekInitLock);
}

static NSArray *ExtractMessageTransferGUIDs(id message) {
    if (!message) return @[];
    NSMutableArray *guids = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    @try {
        if ([message respondsToSelector:@selector(fileTransferGUIDs)]) {
            id rawGuids = [message fileTransferGUIDs];
            if ([rawGuids isKindOfClass:[NSArray class]]) {
                for (id g in (NSArray *)rawGuids) {
                    if ([g isKindOfClass:[NSString class]] && [(NSString *)g length] > 0 && ![seen containsObject:g]) {
                        [seen addObject:g];
                        [guids addObject:g];
                    }
                }
            }
        }
        if ([message respondsToSelector:@selector(body)]) {
            id b = [message body];
            if ([b isKindOfClass:[NSAttributedString class]] && [(NSAttributedString *)b length] > 0) {
                NSAttributedString *attr = (NSAttributedString *)b;
                [attr enumerateAttribute:@"__kIMFileTransferGUIDAttributeName"
                                 inRange:NSMakeRange(0, attr.length)
                                 options:0
                              usingBlock:^(id val, NSRange range, BOOL *stop) {
                    (void)range;
                    (void)stop;
                    if ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0 && ![seen containsObject:val]) {
                        [seen addObject:val];
                        [guids addObject:val];
                    }
                }];
            }
        }
    } @catch (NSException *ex) {
        MsgHookLog([NSString stringWithFormat:@"[imagent] ExtractMessageTransferGUIDs exc=%@", ex.name ?: @""]);
    }
    return [guids copy];
}

static NSString *ExpandMobilePath(NSString *rawPath) {
    if (![rawPath isKindOfClass:[NSString class]]) return nil;
    NSString *trimmed = [rawPath stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return nil;

    if ([trimmed hasPrefix:@"file://"]) {
        NSURL *url = [NSURL URLWithString:trimmed];
        NSString *uPath = url.path;
        if (uPath.length > 0) {
            trimmed = uPath;
        } else {
            NSString *stripped = [trimmed substringFromIndex:7];
            trimmed = [stripped stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: stripped;
        }
    }

    if ([trimmed isEqualToString:@"~"]) {
        return @"/var/mobile";
    }
    if ([trimmed hasPrefix:@"~/"]) {
        NSString *mobilePath = [@"/var/mobile/" stringByAppendingString:[trimmed substringFromIndex:2]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:mobilePath]) {
            return [mobilePath stringByStandardizingPath];
        }
        NSString *tildeExpanded = [trimmed stringByExpandingTildeInPath];
        if (tildeExpanded.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:tildeExpanded]) {
            return [tildeExpanded stringByStandardizingPath];
        }
        return [mobilePath stringByStandardizingPath];
    }
    return [trimmed stringByStandardizingPath];
}

static BOOL FileHasImageMagicBytes(NSString *path) {
    if (!path.length) return NO;
    FILE *fp = fopen(path.fileSystemRepresentation, "rb");
    if (!fp) return NO;
    unsigned char hdr[12] = {0};
    size_t n = fread(hdr, 1, sizeof(hdr), fp);
    fclose(fp);
    if (n < 4) return NO;
    /* JPEG: FF D8 FF */
    if (hdr[0] == 0xFF && hdr[1] == 0xD8 && hdr[2] == 0xFF) return YES;
    /* PNG: 89 50 4E 47 */
    if (hdr[0] == 0x89 && hdr[1] == 0x50 && hdr[2] == 0x4E && hdr[3] == 0x47) return YES;
    /* GIF: GIF8 */
    if (hdr[0] == 'G' && hdr[1] == 'I' && hdr[2] == 'F' && hdr[3] == '8') return YES;
    /* BMP: BM */
    if (hdr[0] == 'B' && hdr[1] == 'M') return YES;
    /* TIFF: II*\0 or MM\0* */
    if ((hdr[0] == 'I' && hdr[1] == 'I' && hdr[2] == 0x2A && hdr[3] == 0x00) ||
        (hdr[0] == 'M' && hdr[1] == 'M' && hdr[2] == 0x00 && hdr[3] == 0x2A)) return YES;
    /* WebP: RIFF....WEBP */
    if (n >= 12 &&
        hdr[0] == 'R' && hdr[1] == 'I' && hdr[2] == 'F' && hdr[3] == 'F' &&
        hdr[8] == 'W' && hdr[9] == 'E' && hdr[10] == 'B' && hdr[11] == 'P') return YES;
    return NO;
}

static NSString *SafeTransferKVCString(id transfer, NSString *key) {
    if (!transfer || !key.length) return nil;
    @try {
        id v = [transfer valueForKey:key];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
            return (NSString *)v;
        }
        if ([v isKindOfClass:[NSURL class]]) {
            NSString *p = [(NSURL *)v path];
            if (p.length > 0) return p;
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    return nil;
}

static BOOL IsLikelyImageTransferPath(NSString *path, id transfer) {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return NO;
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] || isDir) {
        return NO;
    }
    if (transfer && [transfer respondsToSelector:@selector(mimeType)]) {
        id mime = [transfer mimeType];
        if ([mime isKindOfClass:[NSString class]] &&
            [[(NSString *)mime lowercaseString] hasPrefix:@"image/"]) {
            return YES;
        }
    }
    if (transfer && [transfer respondsToSelector:@selector(type)]) {
        SEL typeSel = @selector(type);
        id (*typeImp)(id, SEL) = (id (*)(id, SEL))[transfer methodForSelector:typeSel];
        id uti = typeImp ? typeImp(transfer, typeSel) : nil;
        if ([uti isKindOfClass:[NSString class]]) {
            NSString *lowUti = [(NSString *)uti lowercaseString];
            if ([lowUti rangeOfString:@"image"].location != NSNotFound ||
                [lowUti rangeOfString:@"jpeg"].location != NSNotFound ||
                [lowUti rangeOfString:@"png"].location != NSNotFound ||
                [lowUti rangeOfString:@"gif"].location != NSNotFound ||
                [lowUti rangeOfString:@"tiff"].location != NSNotFound ||
                [lowUti rangeOfString:@"heic"].location != NSNotFound ||
                [lowUti rangeOfString:@"webp"].location != NSNotFound) {
                return YES;
            }
        }
    }
    NSString *ext = [[path pathExtension] lowercaseString];
    static NSSet *sImageExts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sImageExts = [NSSet setWithObjects:@"jpg", @"jpeg", @"png", @"gif", @"bmp", @"tif", @"tiff", @"webp", @"heic", @"heif", nil];
    });
    if (ext.length > 0 && [sImageExts containsObject:ext]) {
        return YES;
    }
    return FileHasImageMagicBytes(path);
}

static NSArray *ExtractMessageImagePaths(id message, NSArray **outTransferGUIDs) {
    NSArray *guids = ExtractMessageTransferGUIDs(message);
    if (outTransferGUIDs) {
        *outTransferGUIDs = guids;
    }
    if (guids.count == 0) {
        return @[];
    }
    NSMutableArray *paths = [NSMutableArray array];
    NSMutableSet *seenPaths = [NSMutableSet set];
    BOOL firstDiagLogged = NO;
    BOOL firstHasLocalPath = NO;
    BOOL firstHasLocalURL = NO;
    BOOL firstHasFilename = NO;
    BOOL firstExists = NO;

    @try {
        Class centerCls = objc_getClass("IMDFileTransferCenter");
        id center = (centerCls && [centerCls respondsToSelector:@selector(sharedInstance)])
            ? [centerCls performSelector:@selector(sharedInstance)]
            : nil;
        if (!center || ![center respondsToSelector:@selector(transferForGUID:)]) {
            MsgHookLog([NSString stringWithFormat:@"[imagent] Transfer extract: guids=%lu paths=0 (no center)",
                        (unsigned long)guids.count]);
            return @[];
        }
        for (NSString *guid in guids) {
            if (paths.count >= 4) break;
            id transfer = [center transferForGUID:guid];
            if (!transfer) continue;

            NSMutableArray *candidates = [NSMutableArray arrayWithCapacity:5];
            if ([transfer respondsToSelector:@selector(localPath)]) {
                id lp = [transfer localPath];
                if ([lp isKindOfClass:[NSString class]] && [(NSString *)lp length] > 0) {
                    if (!firstDiagLogged) firstHasLocalPath = YES;
                    [candidates addObject:lp];
                }
            }
            if ([transfer respondsToSelector:@selector(localURL)]) {
                id url = [transfer localURL];
                if ([url isKindOfClass:[NSURL class]]) {
                    NSString *up = [(NSURL *)url path];
                    if (up.length > 0) {
                        if (!firstDiagLogged) firstHasLocalURL = YES;
                        [candidates addObject:up];
                    }
                }
            }
            if ([transfer respondsToSelector:@selector(filename)]) {
                id fn = [transfer filename];
                if ([fn isKindOfClass:[NSString class]] && [(NSString *)fn length] > 0) {
                    if (!firstDiagLogged) firstHasFilename = YES;
                    [candidates addObject:fn];
                }
            }
            NSString *kvcLocal = SafeTransferKVCString(transfer, @"localPath");
            if (kvcLocal.length > 0) {
                if (!firstDiagLogged) firstHasLocalPath = YES;
                [candidates addObject:kvcLocal];
            }
            NSString *kvcFn = SafeTransferKVCString(transfer, @"filename");
            if (kvcFn.length > 0) {
                if (!firstDiagLogged) firstHasFilename = YES;
                [candidates addObject:kvcFn];
            }

            NSString *resolved = nil;
            for (NSString *rawCand in candidates) {
                NSString *expanded = ExpandMobilePath(rawCand);
                if (!expanded.length) continue;
                BOOL isDir = NO;
                BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:expanded isDirectory:&isDir] && !isDir;
                if (!firstDiagLogged && exists) firstExists = YES;
                if (exists && IsLikelyImageTransferPath(expanded, transfer)) {
                    resolved = expanded;
                    break;
                }
            }
            firstDiagLogged = YES;

            if (resolved.length > 0 && ![seenPaths containsObject:resolved]) {
                [seenPaths addObject:resolved];
                [paths addObject:resolved];
            }
        }
    } @catch (NSException *ex) {
        MsgHookLog([NSString stringWithFormat:@"[imagent] ExtractMessageImagePaths exc=%@", ex.name ?: @""]);
    }

    if (paths.count == 0) {
        MsgHookLog([NSString stringWithFormat:@"[imagent] Transfer extract: guids=%lu paths=0 hasLocalPath=%d hasLocalURL=%d hasFilename=%d exists=%d",
                    (unsigned long)guids.count,
                    firstHasLocalPath ? 1 : 0,
                    firstHasLocalURL ? 1 : 0,
                    firstHasFilename ? 1 : 0,
                    firstExists ? 1 : 0]);
    } else {
        MsgHookLog([NSString stringWithFormat:@"[imagent] Transfer extract: guids=%lu paths=%lu",
                    (unsigned long)guids.count,
                    (unsigned long)paths.count]);
    }
    return [paths copy];
}

static NSString *CleanOutgoingTextForIPC(NSString *rawText) {
    if (![rawText isKindOfClass:[NSString class]] || rawText.length == 0) {
        return @"";
    }
    NSString *noObj = [rawText stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""];
    return [noObj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

static void MarkMessageTransfersFinishedLocally(NSArray *transferGUIDs) {
    if (![transferGUIDs isKindOfClass:[NSArray class]] || transferGUIDs.count == 0) {
        return;
    }
    @try {
        Class centerCls = objc_getClass("IMDFileTransferCenter");
        id center = (centerCls && [centerCls respondsToSelector:@selector(sharedInstance)])
            ? [centerCls performSelector:@selector(sharedInstance)]
            : nil;
        if (!center) return;
        for (NSString *guid in transferGUIDs) {
            if (![guid isKindOfClass:[NSString class]] || guid.length == 0) continue;
            id transfer = [center respondsToSelector:@selector(transferForGUID:)]
                ? [center transferForGUID:guid]
                : nil;
            if (transfer && [transfer respondsToSelector:@selector(setTransferState:)]) {
                [transfer setTransferState:5];
            }
            if ([center respondsToSelector:@selector(endTransfer:)]) {
                [center endTransfer:guid];
            }
        }
    } @catch (NSException *ex) {
        MsgHookLog([NSString stringWithFormat:@"[imagent] MarkMessageTransfersFinishedLocally exc=%@", ex.name ?: @""]);
    }
}

static void QueueConfig(id session,
                        NSString *sender,
                        NSString *text,
                        NSArray *imagePaths,
                        NSString *guid,
                        unsigned char style) {
    // Keep requests in send order per channel without letting DeepSeek network calls block config/test.
    BOOL isDeepSeek = imb_is_deepseek_account(sender.UTF8String, '-') ? YES : NO;
    BOOL isTest = imb_is_test_account(sender.UTF8String, '-') ? YES : NO;
    int timeoutSec = imb_account_ipc_timeout_sec(sender.UTF8String);
    dispatch_queue_t targetQueue = isDeepSeek ? GetDeepSeekCommandQueue() : GetConfigCommandQueue();
    NSArray *safeImagePaths = ([imagePaths isKindOfClass:[NSArray class]] && imagePaths.count > 0)
        ? [imagePaths copy]
        : nil;
    NSString *safeText = isDeepSeek ? CleanOutgoingTextForIPC(text) : ([text isKindOfClass:[NSString class]] ? text : @"");

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int token = NOTIFY_TOKEN_INVALID;
    notify_register_dispatch(TypingDone(guid).UTF8String, &token, dispatch_get_main_queue(),
                             ^(int t){ (void)t; dispatch_semaphore_signal(done); });
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC);
    dispatch_async(targetQueue, ^{
        // MobileSMS may have exited or used a different GUID. Never block imagent's main thread.
        long timedOut = dispatch_semaphore_wait(done, deadline);
        MsgHookLog(timedOut ? @"reply: typing timeout" : @"reply: typing ended");
        if (token != NOTIFY_TOKEN_INVALID) notify_cancel(token);
        if (!IsBridgeEnabledNow()) return;
        NSMutableDictionary *payload = [NSMutableDictionary dictionaryWithCapacity:3];
        payload[@"account"] = sender;
        payload[@"text"] = safeText;
        if (isDeepSeek && safeImagePaths.count > 0) {
            payload[@"imagePaths"] = safeImagePaths;
            MsgHookLog([NSString stringWithFormat:@"[imagent] Forwarding %lu image(s) to daemon for %@",
                        (unsigned long)safeImagePaths.count, sender]);
        }
        NSString *reply = SendConfigSocketRequest(payload, timeoutSec);
        if (isDeepSeek && reply.length > 0) {
            MarkDeepSeekInitCompleted();
        }
        NSString *fallback = isDeepSeek
            ? @"DeepSeek 服务暂不可用或请求超时，请稍后重试。"
            : (isTest ? @"无法读取测试文件，请稍后重试。" : @"无法确认配置状态，请重新查询。");
        InjectReply(session, sender, reply ?: fallback, style);
    });
}

static BOOL HasRealLoggedInIMessageAccount(void) {
    Class acctCtrlClass = objc_getClass("IMDAccountController");
    if (!acctCtrlClass || ![acctCtrlClass respondsToSelector:@selector(sharedInstance)]) {
        return NO;
    }
    id acctCtrl = [acctCtrlClass performSelector:@selector(sharedInstance)];
    if (!acctCtrl || ![acctCtrl respondsToSelector:@selector(accounts)]) {
        return NO;
    }
    NSArray *accounts = [acctCtrl accounts];
    if (![accounts isKindOfClass:[NSArray class]]) {
        return NO;
    }
    for (id acct in accounts) {
        if (!IsIMessageServiceObject(acct)) continue;
        SEL loginSel = @selector(loginStatus);
        SEL regSel = @selector(registrationStatus);
        long long rawLogin = orig_IMDAccount_loginStatus
            ? orig_IMDAccount_loginStatus(acct, loginSel)
            : ([acct respondsToSelector:loginSel]
               ? (long long)((unsigned int (*)(id, SEL))[acct methodForSelector:loginSel])(acct, loginSel)
               : 0);
        long long rawReg = orig_IMDAccount_registrationStatus
            ? orig_IMDAccount_registrationStatus(acct, regSel)
            : ([acct respondsToSelector:regSel]
               ? (long long)((int (*)(id, SEL))[acct methodForSelector:regSel])(acct, regSel)
               : 0);
        if (rawLogin == IMB_LOGIN_STATUS_LOGGED_IN && rawReg == IMB_REG_STATUS_REGISTERED) {
            return YES;
        }
    }
    return NO;
}

static BOOL TryInterceptOutgoing(id session, id message, id chat, unsigned char style) {
    gActiveSession = session;

    NSString *chatIdent = ExtractChatIdentifier(chat);
    NSString *msgText = ExtractMessageText(message);
    NSString *msgGuid = ExtractMessageGuid(message);
    NSArray *transferGUIDs = nil;
    NSArray *imagePaths = ExtractMessageImagePaths(message, &transferGUIDs);
    BOOL rawHasObjPlaceholder = ([msgText rangeOfString:@"\uFFFC"].location != NSNotFound);
    BOOL hasAttachments = (imagePaths.count > 0 || transferGUIDs.count > 0 || rawHasObjPlaceholder);
    BOOL hasRealAcct = HasRealLoggedInIMessageAccount();

    if (!imb_should_intercept_outgoing_with_attachments(IsBridgeEnabledNow(),
                                                        hasRealAcct ? true : false,
                                                        [chatIdent UTF8String],
                                                        [chatIdent UTF8String],
                                                        [msgText UTF8String],
                                                        hasAttachments ? true : false)) {
        return NO;
    }

    if (CheckAndMarkInterceptedGuid([msgGuid UTF8String])) {
        MsgHookLog([NSString stringWithFormat:@"[imagent] Deduplicated outgoing message (chat=%@, guid=%@)", chatIdent, msgGuid]);
        return YES;
    }

    /* Mark message locally sent & delivered without hitting Apple servers */
    unsigned long long curFlags = [message respondsToSelector:@selector(flags)] ? [message flags] : 0ULL;
    unsigned long long nextFlags = imb_compute_outgoing_delivered_flags(curFlags);
    if ([message respondsToSelector:@selector(setFlags:)]) {
        [message setFlags:nextFlags];
    }
    if ([message respondsToSelector:@selector(setIsFromMe:)]) {
        [message setIsFromMe:YES];
    }
    if ([message respondsToSelector:@selector(setIsFinished:)]) {
        [message setIsFinished:YES];
    }
    if ([message respondsToSelector:@selector(setIsSent:)]) {
        [message setIsSent:YES];
    }
    if ([message respondsToSelector:@selector(setIsDelivered:)]) {
        [message setIsDelivered:YES];
    }
    if ([message respondsToSelector:@selector(setErrorCode:)]) {
        [message setErrorCode:0];
    }
    if ([message respondsToSelector:@selector(setTimeDelivered:)]) {
        [message setTimeDelivered:[NSDate date]];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (transferGUIDs.count > 0) {
            MarkMessageTransfersFinishedLocally(transferGUIDs);
        }
        if ([session respondsToSelector:@selector(didSendMessage:forChat:style:)]) {
            [session didSendMessage:message forChat:chat style:style];
        }
        if (msgGuid.length > 0 && [session respondsToSelector:@selector(notifyDidSendMessageID:)]) {
            [session notifyDidSendMessageID:msgGuid];
        }
        if (msgGuid.length > 0 && [session respondsToSelector:@selector(didReceiveMessageDeliveryReceiptForMessageID:date:)]) {
            [session didReceiveMessageDeliveryReceiptForMessageID:msgGuid date:[NSDate date]];
        }
        MsgHookLog([NSString stringWithFormat:@"[imagent] Marked outgoing message sent+delivered (chat=%@, guid=%@, images=%lu)",
                    chatIdent, msgGuid, (unsigned long)imagePaths.count]);
    });

    const char *account = imb_config_account(chatIdent.UTF8String, style);
    if (account && strlen(chatIdent.UTF8String) == [chatIdent lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) {
        NSString *acctStr = [NSString stringWithUTF8String:account];
        BOOL isDeepSeek = imb_is_deepseek_account(account, '-') ? YES : NO;
        if (isDeepSeek && hasAttachments && imagePaths.count == 0) {
            /* Never forward bare U+FFFC attachment placeholder to DeepSeek API */
            dispatch_async(GetDeepSeekCommandQueue(), ^{
                if (!IsBridgeEnabledNow()) return;
                InjectReply(session,
                            acctStr,
                            @"未能读取到图片附件文件，请检查 airimessage7d.log 中的 Transfer extract 日志。",
                            style);
            });
            return YES;
        }
        NSString *ipcText = (isDeepSeek || hasAttachments) ? CleanOutgoingTextForIPC(msgText) : msgText;
        QueueConfig(session, acctStr, ipcText, imagePaths, msgGuid, style);
    }
    return YES;
}

static void hook_IMDServiceSession_sendMessage(id self, SEL _cmd, id message, id chat, unsigned char style) {
    NSString *chatIdent = ExtractChatIdentifier(chat);
    NSString *msgGuid = ExtractMessageGuid(message);
    MsgHookLog([NSString stringWithFormat:@"[imagent] sendMessage chat=%@ guid=%@", chatIdent, msgGuid]);
    if (TryInterceptOutgoing(self, message, chat, style)) {
        return;
    }
    IMDServiceSessionSendFn orig = LookupOrigSend(self);
    if (orig) {
        orig(self, _cmd, message, chat, style);
    }
}

static void hook_IMDServiceSession_sendMessageAccount(id self, SEL _cmd, id message, id chat, unsigned char style, id account) {
    (void)account;
    NSString *chatIdent = ExtractChatIdentifier(chat);
    NSString *msgGuid = ExtractMessageGuid(message);
    MsgHookLog([NSString stringWithFormat:@"[imagent] sendMessageAccount chat=%@ guid=%@", chatIdent, msgGuid]);
    if (TryInterceptOutgoing(self, message, chat, style)) {
        return;
    }
    IMDServiceSessionSendAcctFn orig = LookupOrigSendAcct(self);
    if (orig) {
        orig(self, _cmd, message, chat, style, account);
    }
}

static void hook_IMDServiceSession_processMessageForSending(id self, SEL _cmd, id message, id chat, unsigned char style, id completionBlock) {
    NSString *chatIdent = ExtractChatIdentifier(chat);
    NSString *msgText = ExtractMessageText(message);
    NSString *msgGuid = ExtractMessageGuid(message);
    NSArray *transferGUIDs = nil;
    NSArray *imagePaths = ExtractMessageImagePaths(message, &transferGUIDs);
    BOOL rawHasObjPlaceholder = ([msgText rangeOfString:@"\uFFFC"].location != NSNotFound);
    BOOL hasAttachments = (imagePaths.count > 0 || transferGUIDs.count > 0 || rawHasObjPlaceholder);
    MsgHookLog([NSString stringWithFormat:@"[imagent] processMessageForSending chat=%@ guid=%@ hasBlock=%d images=%lu",
                chatIdent, msgGuid, completionBlock ? 1 : 0, (unsigned long)imagePaths.count]);

    IMDServiceSessionProcessFn orig = LookupOrigProcess(self);
    if (orig) {
        orig(self, _cmd, message, chat, style, completionBlock);
    } else {
        (void)TryInterceptOutgoing(self, message, chat, style);
        return;
    }

    BOOL hasRealAcct = HasRealLoggedInIMessageAccount();
    if (imb_should_intercept_outgoing_with_attachments(IsBridgeEnabledNow(),
                                                       hasRealAcct ? true : false,
                                                       [chatIdent UTF8String],
                                                       [chatIdent UTF8String],
                                                       [msgText UTF8String],
                                                       hasAttachments ? true : false)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!IsGuidRecentlyIntercepted([msgGuid UTF8String])) {
                MsgHookLog([NSString stringWithFormat:@"[imagent] processMessageForSending fallback intercept (chat=%@, guid=%@)",
                            chatIdent, msgGuid]);
                (void)TryInterceptOutgoing(self, message, chat, style);
            }
        });
    }
}

static void HookServiceSessionClassIfNeeded(Class cls) {
    if (!cls) return;
    Class baseCls = objc_getClass("IMDServiceSession");
    if (!baseCls) return;

    /* Verify cls is IMDServiceSession or a subclass */
    BOOL isSessionCls = NO;
    for (Class cur = cls; cur != Nil; cur = class_getSuperclass(cur)) {
        if (cur == baseCls) {
            isSessionCls = YES;
            break;
        }
    }
    if (!isSessionCls) return;

    pthread_mutex_lock(&gSessionHookLock);
    for (int i = 0; i < gSessionHookCount; i++) {
        if (gSessionHooks[i].cls == cls) {
            pthread_mutex_unlock(&gSessionHookLock);
            return;
        }
    }
    if (gSessionHookCount >= MAX_HOOKED_SESSION_CLASSES) {
        pthread_mutex_unlock(&gSessionHookLock);
        return;
    }

    int slotIdx = gSessionHookCount++;
    gSessionHooks[slotIdx].cls = cls;
    gSessionHooks[slotIdx].orig_send = NULL;
    gSessionHooks[slotIdx].orig_send_acct = NULL;
    gSessionHooks[slotIdx].orig_process = NULL;
    pthread_mutex_unlock(&gSessionHookLock);

    SEL sendSel = @selector(sendMessage:toChat:style:);
    SEL sendAcctSel = @selector(sendMessage:toChat:style:account:);
    SEL processSel = NSSelectorFromString(@"processMessageForSending:toChat:style:completionBlock:");
    Class superCls = class_getSuperclass(cls);

    Method mSend = class_getInstanceMethod(cls, sendSel);
    Method superSend = superCls ? class_getInstanceMethod(superCls, sendSel) : NULL;
    if (mSend && mSend != superSend && method_getImplementation(mSend) != (IMP)hook_IMDServiceSession_sendMessage) {
        IMP origImp = NULL;
        MSHookMessageEx(cls, sendSel, (IMP)hook_IMDServiceSession_sendMessage, &origImp);
        pthread_mutex_lock(&gSessionHookLock);
        gSessionHooks[slotIdx].orig_send = (IMDServiceSessionSendFn)origImp;
        pthread_mutex_unlock(&gSessionHookLock);
    }

    Method mSendAcct = class_getInstanceMethod(cls, sendAcctSel);
    Method superSendAcct = superCls ? class_getInstanceMethod(superCls, sendAcctSel) : NULL;
    if (mSendAcct && mSendAcct != superSendAcct && method_getImplementation(mSendAcct) != (IMP)hook_IMDServiceSession_sendMessageAccount) {
        IMP origImp = NULL;
        MSHookMessageEx(cls, sendAcctSel, (IMP)hook_IMDServiceSession_sendMessageAccount, &origImp);
        pthread_mutex_lock(&gSessionHookLock);
        gSessionHooks[slotIdx].orig_send_acct = (IMDServiceSessionSendAcctFn)origImp;
        pthread_mutex_unlock(&gSessionHookLock);
    }

    Method mProc = class_getInstanceMethod(cls, processSel);
    Method superProc = superCls ? class_getInstanceMethod(superCls, processSel) : NULL;
    if (mProc && mProc != superProc && method_getImplementation(mProc) != (IMP)hook_IMDServiceSession_processMessageForSending) {
        IMP origImp = NULL;
        MSHookMessageEx(cls, processSel, (IMP)hook_IMDServiceSession_processMessageForSending, &origImp);
        pthread_mutex_lock(&gSessionHookLock);
        gSessionHooks[slotIdx].orig_process = (IMDServiceSessionProcessFn)origImp;
        pthread_mutex_unlock(&gSessionHookLock);
    }
}

/* ==================== Stage 3: imagent Downlink FZMessage Injection ==================== */

static void HookAllLoadedSessionSubclasses(void) {
    Class baseCls = objc_getClass("IMDServiceSession");
    if (!baseCls) return;
    HookServiceSessionClassIfNeeded(baseCls);

    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)numClasses);
    if (!classes) return;
    int actual = objc_getClassList(classes, numClasses);
    for (int i = 0; i < actual; i++) {
        HookServiceSessionClassIfNeeded(classes[i]);
    }
    free(classes);
}

static void (*orig_IMDServiceSession_sessionDidBecomeActive)(id, SEL) = NULL;
static void hook_IMDServiceSession_sessionDidBecomeActive(id self, SEL _cmd) {
    HookServiceSessionClassIfNeeded(object_getClass(self));
    gActiveSession = self;
    if (orig_IMDServiceSession_sessionDidBecomeActive) {
        orig_IMDServiceSession_sessionDidBecomeActive(self, _cmd);
    }
    if (IsBridgeEnabledNow()) {
        TriggerDeepSeekInitialMessageIfNeeded(self);
    }
}

static BOOL gInSessionLookup = NO;
static id FindActiveIMessageSession(void);

static BOOL IsIMessageAccountIdentifier(id acctCtrl, id accountOrID) {
    if (!accountOrID) {
        return YES;
    }
    if ([accountOrID isKindOfClass:[NSString class]]) {
        NSString *aid = (NSString *)accountOrID;
        if (imb_is_imessage_service_name([aid UTF8String])) {
            return YES;
        }
        if (acctCtrl && [acctCtrl respondsToSelector:@selector(accounts)]) {
            NSArray *accounts = [acctCtrl accounts];
            if ([accounts isKindOfClass:[NSArray class]]) {
                for (id acct in accounts) {
                    if ([acct respondsToSelector:@selector(accountID)] &&
                        [[acct accountID] isEqualToString:aid]) {
                        return IsIMessageServiceObject(acct);
                    }
                }
            }
        }
        return NO;
    }
    return IsIMessageServiceObject(accountOrID);
}

static id (*orig_IMDAccountController_sessionForAccount)(id, SEL, id) = NULL;
static id (*orig_IMDAccountController_anySessionForServiceName)(id, SEL, id) = NULL;
static BOOL (*orig_IMDAccountController_isAccountActive)(id, SEL, id) = NULL;

static id hook_IMDAccountController_sessionForAccount(id self, SEL _cmd, id accountID) {
    id orig = orig_IMDAccountController_sessionForAccount
        ? orig_IMDAccountController_sessionForAccount(self, _cmd, accountID) : nil;
    if (orig) {
        HookServiceSessionClassIfNeeded(object_getClass(orig));
        return orig;
    }
    if (!gInSessionLookup && IsBridgeEnabledNow() && IsIMessageAccountIdentifier(self, accountID)) {
        id found = FindActiveIMessageSession();
        if (found) {
            return found;
        }
    }
    return nil;
}

static id hook_IMDAccountController_anySessionForServiceName(id self, SEL _cmd, id serviceName) {
    id orig = orig_IMDAccountController_anySessionForServiceName
        ? orig_IMDAccountController_anySessionForServiceName(self, _cmd, serviceName) : nil;
    if (orig) {
        HookServiceSessionClassIfNeeded(object_getClass(orig));
        return orig;
    }
    if (!gInSessionLookup && IsBridgeEnabledNow() &&
        (!serviceName || ([serviceName isKindOfClass:[NSString class]] &&
                          imb_is_imessage_service_name([(NSString *)serviceName UTF8String])))) {
        id found = FindActiveIMessageSession();
        if (found) {
            return found;
        }
    }
    return nil;
}

static BOOL hook_IMDAccountController_isAccountActive(id self, SEL _cmd, id accountID) {
    BOOL orig = orig_IMDAccountController_isAccountActive
        ? orig_IMDAccountController_isAccountActive(self, _cmd, accountID) : NO;
    if (orig) return YES;
    if (IsBridgeEnabledNow() && IsIMessageAccountIdentifier(self, accountID)) {
        return YES;
    }
    return NO;
}

static id FindActiveIMessageSessionInternal(void) {
    static BOOL sLoggedFirstDiscovery = NO;
    if (gActiveSession) {
        HookServiceSessionClassIfNeeded(object_getClass(gActiveSession));
        return gActiveSession;
    }

    Class acctCtrlClass = objc_getClass("IMDAccountController");
    Class svcCtrlClass = objc_getClass("IMDServiceController");
    id acctCtrl = nil;
    if (acctCtrlClass) {
        if ([acctCtrlClass respondsToSelector:@selector(sharedAccountController)]) {
            acctCtrl = [acctCtrlClass sharedAccountController];
        } else if ([acctCtrlClass respondsToSelector:@selector(sharedInstance)]) {
            acctCtrl = [acctCtrlClass performSelector:@selector(sharedInstance)];
        }
    }
    id svcCtrl = (svcCtrlClass && [svcCtrlClass respondsToSelector:@selector(sharedInstance)])
        ? [svcCtrlClass performSelector:@selector(sharedInstance)] : nil;

    NSArray *activeSessions = (acctCtrl && [acctCtrl respondsToSelector:@selector(activeSessions)])
        ? [acctCtrl activeSessions] : nil;
    NSArray *accounts = (acctCtrl && [acctCtrl respondsToSelector:@selector(accounts)])
        ? [acctCtrl accounts] : nil;

    /* 2. Check [acctCtrl activeSessions] */
    if ([activeSessions isKindOfClass:[NSArray class]]) {
        for (id sess in activeSessions) {
            if (!IsIMessageServiceObject(sess)) continue;
            HookServiceSessionClassIfNeeded(object_getClass(sess));
            gActiveSession = sess;
            if (!sLoggedFirstDiscovery) {
                sLoggedFirstDiscovery = YES;
                MsgHookLog([NSString stringWithFormat:@"FindActiveIMessageSession: found via activeSessions (count=%lu, accounts=%lu, sess=%p)",
                            (unsigned long)activeSessions.count, (unsigned long)accounts.count, sess]);
            }
            return sess;
        }
    }

    /* 3. Check [acctCtrl anySessionForServiceName:@"iMessage"] / @"Madrid" */
    if (acctCtrl && [acctCtrl respondsToSelector:@selector(anySessionForServiceName:)]) {
        for (NSString *svcName in @[@"iMessage", @"Madrid"]) {
            id sess = [acctCtrl anySessionForServiceName:svcName];
            if (sess) {
                HookServiceSessionClassIfNeeded(object_getClass(sess));
                gActiveSession = sess;
                if (!sLoggedFirstDiscovery) {
                    sLoggedFirstDiscovery = YES;
                    MsgHookLog([NSString stringWithFormat:@"FindActiveIMessageSession: found via anySessionForServiceName(%@) (accounts=%lu, sess=%p)",
                                svcName, (unsigned long)accounts.count, sess]);
                }
                return sess;
            }
        }
    }

    /* Collect candidate iMessage IMDAccount objects from accounts + accountsForService: */
    NSMutableArray *candidateAccounts = [NSMutableArray array];
    if ([accounts isKindOfClass:[NSArray class]]) {
        for (id acct in accounts) {
            if (acct && ![candidateAccounts containsObject:acct]) {
                [candidateAccounts addObject:acct];
            }
        }
    }
    if (svcCtrl && [svcCtrl respondsToSelector:@selector(allServices)] &&
        acctCtrl && [acctCtrl respondsToSelector:@selector(accountsForService:)]) {
        NSArray *services = [svcCtrl performSelector:@selector(allServices)];
        if ([services isKindOfClass:[NSArray class]]) {
            for (id svc in services) {
                if (!IsIMessageServiceObject(svc)) continue;
                NSArray *svcAccts = [acctCtrl accountsForService:svc];
                if ([svcAccts isKindOfClass:[NSArray class]]) {
                    for (id acct in svcAccts) {
                        if (acct && ![candidateAccounts containsObject:acct]) {
                            [candidateAccounts addObject:acct];
                        }
                    }
                }
            }
        }
    }

    /* 4. Check [acctCtrl sessionForAccount:accountID] & [acct session], waking if nil */
    NSMutableString *diag = [NSMutableString stringWithFormat:@"accounts=%lu activeSessions=%lu",
                             (unsigned long)candidateAccounts.count,
                             (unsigned long)([activeSessions isKindOfClass:[NSArray class]] ? activeSessions.count : 0)];

    for (id acct in candidateAccounts) {
        if (!IsIMessageServiceObject(acct)) continue;
        NSString *acctID = [acct respondsToSelector:@selector(accountID)] ? [acct accountID] : nil;
        NSString *svcName = [acct respondsToSelector:@selector(serviceName)] ? [acct serviceName] : nil;
        id sess = nil;

        if (acctID.length > 0 && acctCtrl && [acctCtrl respondsToSelector:@selector(sessionForAccount:)]) {
            sess = [acctCtrl sessionForAccount:acctID];
        }
        if (!sess && [acct respondsToSelector:@selector(session)]) {
            sess = [acct session];
        }
        if (!sess) {
            if ([acct respondsToSelector:@selector(createSessionIfNecessary)]) {
                [acct createSessionIfNecessary];
            }
            if (acctID.length > 0 && acctCtrl && [acctCtrl respondsToSelector:@selector(activateAccount:)]) {
                [acctCtrl activateAccount:acctID];
            }
            if ([acct respondsToSelector:@selector(session)]) {
                sess = [acct session];
            }
            if (!sess && acctID.length > 0 && acctCtrl && [acctCtrl respondsToSelector:@selector(sessionForAccount:)]) {
                sess = [acctCtrl sessionForAccount:acctID];
            }
            if (!sess && acctCtrl && [acctCtrl respondsToSelector:@selector(anySessionForServiceName:)]) {
                sess = [acctCtrl anySessionForServiceName:@"iMessage"]
                    ?: [acctCtrl anySessionForServiceName:@"Madrid"];
            }
        }
        [diag appendFormat:@" | acct(%@, svc=%@, sess=%p)", acctID ?: @"?", svcName ?: @"?", sess];
        if (sess) {
            HookServiceSessionClassIfNeeded(object_getClass(sess));
            gActiveSession = sess;
            if (!sLoggedFirstDiscovery) {
                sLoggedFirstDiscovery = YES;
                MsgHookLog([NSString stringWithFormat:@"FindActiveIMessageSession: discovered (%@)", diag]);
            }
            return sess;
        }
    }

    MsgHookLog([NSString stringWithFormat:@"FindActiveIMessageSession: STILL NIL (%@)", diag]);
    return nil;
}

static id FindActiveIMessageSession(void) {
    BOOL prev = gInSessionLookup;
    gInSessionLookup = YES;
    id sess = FindActiveIMessageSessionInternal();
    gInSessionLookup = prev;
    return sess;
}

static void InjectReply(id session, NSString *sender, NSString *text, unsigned char style) {
    NSString *guid = [[NSUUID UUID] UUIDString];
    uint64_t flags = IMB_FZ_FLAG_INCOMING_DEFAULT;
    NSDate *msgDate = [NSDate date];
    dispatch_async(dispatch_get_main_queue(), ^{
        dlopen("/System/Library/PrivateFrameworks/IMFoundation.framework/IMFoundation", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/IMDaemonCore.framework/IMDaemonCore", RTLD_LAZY);

        Class fzClass = objc_getClass("FZMessage");
        if (!IsBridgeEnabledNow()) return;
        if (!fzClass || !session) {
            MsgHookLog([NSString stringWithFormat:@"Downlink drop: fzClass=%p session=%p", fzClass, session]);
            return;
        }

        id msg = [[fzClass alloc] init];
        if (!msg) return;

        NSAttributedString *attrBody = [[NSAttributedString alloc] initWithString:text];
        if ([msg respondsToSelector:@selector(setSender:)]) [msg setSender:sender];
        if ([msg respondsToSelector:@selector(setHandle:)]) [msg setHandle:sender];
        if ([msg respondsToSelector:@selector(setService:)]) [msg setService:@"iMessage"];
        if ([msg respondsToSelector:@selector(setBody:)]) [msg setBody:attrBody];
        if ([msg respondsToSelector:@selector(setPlainBody:)]) [msg setPlainBody:text];
        if ([msg respondsToSelector:@selector(setTime:)]) [msg setTime:msgDate];
        if ([msg respondsToSelector:@selector(setGuid:)]) [msg setGuid:guid];
        if ([msg respondsToSelector:@selector(setFlags:)]) [msg setFlags:(unsigned long long)flags];
        if ([msg respondsToSelector:@selector(setIsFromMe:)]) [msg setIsFromMe:NO];
        if ([msg respondsToSelector:@selector(setIsFinished:)]) [msg setIsFinished:YES];
        if ([msg respondsToSelector:@selector(setIsDelivered:)]) [msg setIsDelivered:YES];

        if ([session respondsToSelector:@selector(didReceiveMessage:forChat:style:)]) {
            [session didReceiveMessage:msg forChat:sender style:style];
        } else {
            MsgHookLog(@"Active IMDServiceSession missing didReceiveMessage:forChat:style:");
        }
    });
}

static void TriggerDeepSeekInitialMessageIfNeeded(id preferredSession) {
    if (gIsMobileSMS || !IsBridgeEnabledNow()) return;

    pthread_mutex_lock(&gDeepSeekInitLock);
    if (gDeepSeekInitCompleted || gDeepSeekInitInFlight) {
        pthread_mutex_unlock(&gDeepSeekInitLock);
        return;
    }
    if (imb_has_deepseek_init_sent(NULL)) {
        gDeepSeekInitCompleted = YES;
        pthread_mutex_unlock(&gDeepSeekInitLock);
        return;
    }
    gDeepSeekInitInFlight = YES;
    pthread_mutex_unlock(&gDeepSeekInitLock);

    dispatch_async(dispatch_get_main_queue(), ^{
        id session = preferredSession ?: FindActiveIMessageSession();
        if (!session || !IsBridgeEnabledNow()) {
            pthread_mutex_lock(&gDeepSeekInitLock);
            gDeepSeekInitInFlight = NO;
            pthread_mutex_unlock(&gDeepSeekInitLock);
            return;
        }
        dispatch_async(GetDeepSeekCommandQueue(), ^{
            if (!IsBridgeEnabledNow()) {
                pthread_mutex_lock(&gDeepSeekInitLock);
                gDeepSeekInitInFlight = NO;
                pthread_mutex_unlock(&gDeepSeekInitLock);
                return;
            }
            NSDictionary *payload = @{
                @"account": @"deepseek@airimessage7",
                @"action": @"init",
                @"text": @"init"
            };
            NSString *reply = SendConfigSocketRequest(payload, 5);
            const char *utf8 = reply.length > 0 ? reply.UTF8String : NULL;
            if (utf8 && air_is_pure_json_object_text(utf8, strlen(utf8))) {
                BOOL marked = imb_mark_deepseek_init_sent(NULL) ? YES : NO;
                pthread_mutex_lock(&gDeepSeekInitLock);
                gDeepSeekInitCompleted = YES;
                gDeepSeekInitInFlight = NO;
                pthread_mutex_unlock(&gDeepSeekInitLock);
                MsgHookLog([NSString stringWithFormat:@"[imagent] Injecting DeepSeek init config len=%lu marked=%d",
                            (unsigned long)reply.length, marked ? 1 : 0]);
                InjectReply(session, @"deepseek@airimessage7", reply, '-');
            } else {
                pthread_mutex_lock(&gDeepSeekInitLock);
                gDeepSeekInitInFlight = NO;
                pthread_mutex_unlock(&gDeepSeekInitLock);
                MsgHookLog(@"[imagent] DeepSeek init fetch unavailable; will retry on next activation");
            }
        });
    });
}

static void InstallHookIfPresent(Class cls, SEL sel, IMP hookImp, IMP *origOut) {
    if (!cls || !sel || !hookImp) return;
    if (class_getInstanceMethod(cls, sel)) {
        MSHookMessageEx(cls, sel, hookImp, origOut);
    }
}

static void InstallClassHookIfPresent(Class cls, SEL sel, IMP hookImp, IMP *origOut) {
    if (!cls || !sel || !hookImp) return;
    if (class_getClassMethod(cls, sel)) {
        Class meta = object_getClass(cls);
        if (meta) {
            MSHookMessageEx(meta, sel, hookImp, origOut);
        }
    }
}

__attribute__((constructor))
static void AirImessage7Init(void) {
    NSString *procName = [[NSProcessInfo processInfo] processName] ?: @"";
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    BOOL isMobileSMS = ([bundleId isEqualToString:@"com.apple.MobileSMS"] ||
                        [procName isEqualToString:@"MobileSMS"]);
    BOOL isImagent = [procName isEqualToString:@"imagent"];

    if (!isMobileSMS && !isImagent) {
        return;
    }
    gIsMobileSMS = isMobileSMS;

    notify_register_check(kNotifyState, &gStateToken);
    notify_register_dispatch(kNotifyState, &gStateWatch, dispatch_get_main_queue(), ^(int token) {
        (void)token;
        BOOL enabled = IsBridgeEnabledNow();
        if (gIsMobileSMS && !enabled) {
            CancelTyping();
            [[AirRichTextRenderer sharedRenderer] purgeCaches];
        }
        if (!gIsMobileSMS && enabled) {
            HookAllLoadedSessionSubclasses();
            id sess = FindActiveIMessageSession();
            TriggerDeepSeekInitialMessageIfNeeded(sess);
        }
    });

    dlopen("/System/Library/PrivateFrameworks/IMFoundation.framework/IMFoundation", RTLD_LAZY);
    dlopen("/System/Library/PrivateFrameworks/IMCore.framework/IMCore", RTLD_LAZY);
    dlopen("/System/Library/PrivateFrameworks/IDS.framework/IDS", RTLD_LAZY);

    Class imAccountCls = objc_getClass("IMAccount");
    if (imAccountCls) {
        InstallHookIfPresent(imAccountCls, @selector(isConnected), (IMP)hook_IMAccount_isConnected, (IMP *)&orig_IMAccount_isConnected);
        InstallHookIfPresent(imAccountCls, @selector(isActive), (IMP)hook_IMAccount_isActive, (IMP *)&orig_IMAccount_isActive);
        InstallHookIfPresent(imAccountCls, @selector(isRegistered), (IMP)hook_IMAccount_isRegistered, (IMP *)&orig_IMAccount_isRegistered);
        InstallHookIfPresent(imAccountCls, @selector(isOperational), (IMP)hook_IMAccount_isOperational, (IMP *)&orig_IMAccount_isOperational);
        InstallHookIfPresent(imAccountCls, @selector(registrationStatus), (IMP)hook_IMAccount_registrationStatus, (IMP *)&orig_IMAccount_registrationStatus);
        InstallHookIfPresent(imAccountCls, @selector(loginStatus), (IMP)hook_IMAccount_loginStatus, (IMP *)&orig_IMAccount_loginStatus);
        InstallHookIfPresent(imAccountCls, @selector(hasCapability:), (IMP)hook_IMAccount_hasCapability, (IMP *)&orig_IMAccount_hasCapability);
        InstallHookIfPresent(imAccountCls, @selector(canSendMessages), (IMP)hook_IMAccount_canSendMessages, (IMP *)&orig_IMAccount_canSendMessages);
        InstallHookIfPresent(imAccountCls, NSSelectorFromString(@"_isUsableForSending"), (IMP)hook_IMAccount_isUsableForSending, (IMP *)&orig_IMAccount_isUsableForSending);
    }

    Class imAcctCtrlCls = objc_getClass("IMAccountController");
    if (imAcctCtrlCls) {
        InstallHookIfPresent(imAcctCtrlCls, @selector(canSendMessage),
                             (IMP)hook_IMAccountController_canSendMessage, (IMP *)&orig_IMAccountController_canSendMessage);
        InstallHookIfPresent(imAcctCtrlCls, @selector(activeIMessageAccount),
                             (IMP)hook_IMAccountController_activeIMessageAccount, (IMP *)&orig_IMAccountController_activeIMessageAccount);
        InstallHookIfPresent(imAcctCtrlCls, @selector(bestAccountForService:),
                             (IMP)hook_IMAccountController_bestAccountForService, (IMP *)&orig_IMAccountController_bestAccountForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"bestOperationalAccountForService:"),
                             (IMP)hook_IMAccountController_bestOperationalAccountForService, (IMP *)&orig_IMAccountController_bestOperationalAccountForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"bestActiveAccountForService:"),
                             (IMP)hook_IMAccountController_bestActiveAccountForService, (IMP *)&orig_IMAccountController_bestActiveAccountForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"bestConnectedAccountForService:"),
                             (IMP)hook_IMAccountController_bestConnectedAccountForService, (IMP *)&orig_IMAccountController_bestConnectedAccountForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"_bestOperationalAccountForSendingForService:"),
                             (IMP)hook_IMAccountController_bestOpAccountForSending, (IMP *)&orig_IMAccountController_bestOpAccountForSending);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"activeAccountsForService:"),
                             (IMP)hook_IMAccountController_activeAccountsForService, (IMP *)&orig_IMAccountController_activeAccountsForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"operationalAccountsForService:"),
                             (IMP)hook_IMAccountController_operationalAccountsForService, (IMP *)&orig_IMAccountController_operationalAccountsForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"connectedAccountsForService:"),
                             (IMP)hook_IMAccountController_connectedAccountsForService, (IMP *)&orig_IMAccountController_connectedAccountsForService);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"accountActive:"),
                             (IMP)hook_IMAccountController_accountActive, (IMP *)&orig_IMAccountController_accountActive);
        InstallHookIfPresent(imAcctCtrlCls, NSSelectorFromString(@"accountConnected:"),
                             (IMP)hook_IMAccountController_accountConnected, (IMP *)&orig_IMAccountController_accountConnected);
    }

    Class imServiceCls = objc_getClass("IMServiceImpl");
    if (imServiceCls) {
        InstallHookIfPresent(imServiceCls, @selector(isEnabled),
                             (IMP)hook_IMServiceImpl_isEnabled, (IMP *)&orig_IMServiceImpl_isEnabled);
        InstallHookIfPresent(imServiceCls, NSSelectorFromString(@"__ck_isMadridEnabled"),
                             (IMP)hook_IMServiceImpl_ckIsMadridEnabled, (IMP *)&orig_IMServiceImpl_ckIsMadridEnabled);
        InstallHookIfPresent(imServiceCls, NSSelectorFromString(@"__ck_isiMessage"),
                             (IMP)hook_IMServiceImpl_ckIsIMessage, (IMP *)&orig_IMServiceImpl_ckIsIMessage);
        InstallHookIfPresent(imServiceCls, NSSelectorFromString(@"__ck_isSMS"),
                             (IMP)hook_IMServiceImpl_ckIsSMS, (IMP *)&orig_IMServiceImpl_ckIsSMS);
        InstallHookIfPresent(imServiceCls, NSSelectorFromString(@"__ck_displayColor"),
                             (IMP)hook_IMServiceImpl_ckDisplayColor, (IMP *)&orig_IMServiceImpl_ckDisplayColor);
        InstallHookIfPresent(imServiceCls, NSSelectorFromString(@"canSendToRecipients:withAttachments:alertIfNotAvailable:"),
                             (IMP)hook_IMServiceImpl_canSendToRecipients, (IMP *)&orig_IMServiceImpl_canSendToRecipients);
        InstallHookIfPresent(imServiceCls, NSSelectorFromString(@"canSendMessageWithParts:subject:onConversation:error:"),
                             (IMP)hook_IMServiceImpl_canSendParts, (IMP *)&orig_IMServiceImpl_canSendParts);
    }

    Class idsQueryCls = objc_getClass("IDSIDQueryController");
    if (idsQueryCls) {
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"refreshIDStatusForDestinations:service:listenerID:queue:completionBlock:"),
                             (IMP)hook_IDSIDQuery_refreshDestinations, (IMP *)&orig_IDSIDQuery_refreshDestinations);
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"currentIDStatusForDestinations:service:listenerID:queue:completionBlock:"),
                             (IMP)hook_IDSIDQuery_currentDestinations, (IMP *)&orig_IDSIDQuery_currentDestinations);
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"requestIDStatusForDestinations:service:listenerID:queue:completionBlock:"),
                             (IMP)hook_IDSIDQuery_requestDestinations, (IMP *)&orig_IDSIDQuery_requestDestinations);
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"refreshIDStatusForDestination:service:listenerID:queue:completionBlock:"),
                             (IMP)hook_IDSIDQuery_refreshDestination, (IMP *)&orig_IDSIDQuery_refreshDestination);
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"currentIDStatusForDestination:service:listenerID:queue:completionBlock:"),
                             (IMP)hook_IDSIDQuery_currentDestination, (IMP *)&orig_IDSIDQuery_currentDestination);
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"requestIDStatusForDestination:service:listenerID:queue:completionBlock:"),
                             (IMP)hook_IDSIDQuery_requestDestination, (IMP *)&orig_IDSIDQuery_requestDestination);
        InstallHookIfPresent(idsQueryCls, NSSelectorFromString(@"_currentCachedIDStatusForDestination:service:listenerID:"),
                             (IMP)hook_IDSIDQuery_cachedStatus, (IMP *)&orig_IDSIDQuery_cachedStatus);
    }

    Class imIdStatusCls = objc_getClass("IMIDStatusController");
    if (imIdStatusCls) {
        InstallHookIfPresent(imIdStatusCls, NSSelectorFromString(@"statusForID:onService:"),
                             (IMP)hook_IMIDStatus_statusForIDOnService, (IMP *)&orig_IMIDStatus_statusForIDOnService);
    }

    Class imChatCls = objc_getClass("IMChat");
    if (imChatCls) {
        InstallHookIfPresent(imChatCls, NSSelectorFromString(@"canSendMessage:"),
                             (IMP)hook_IMChat_canSendMessage, (IMP *)&orig_IMChat_canSendMessage);
        InstallHookIfPresent(imChatCls, NSSelectorFromString(@"canSendTransfer:"),
                             (IMP)hook_IMChat_canSendTransfer, (IMP *)&orig_IMChat_canSendTransfer);
    }

    if (isMobileSMS) {
        dlopen("/System/Library/PrivateFrameworks/ChatKit.framework/ChatKit", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/CommunicationsSetupUI.framework/CommunicationsSetupUI", RTLD_LAZY);

        InstallTypingHooks();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            InstallTypingHooks();
        });

        Class madridSvcCls = objc_getClass("CKMadridService");
        if (madridSvcCls) {
            InstallHookIfPresent(madridSvcCls, NSSelectorFromString(@"__ck_isMadridEnabled"),
                                 (IMP)hook_CKMadridService_ckIsMadridEnabled, (IMP *)&orig_CKMadridService_ckIsMadridEnabled);
            InstallHookIfPresent(madridSvcCls, NSSelectorFromString(@"canSendToRecipients:withAttachments:alertIfNotAvailable:"),
                                 (IMP)hook_CKMadridService_canSendToRecipients, (IMP *)&orig_CKMadridService_canSendToRecipients);
            InstallHookIfPresent(madridSvcCls, NSSelectorFromString(@"canSendMessageWithParts:subject:onConversation:error:"),
                                 (IMP)hook_CKMadridService_canSendParts, (IMP *)&orig_CKMadridService_canSendParts);
        }

        Class ckConvCls = objc_getClass("CKConversation");
        if (ckConvCls) {
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendToRecipients:withAttachments:alertIfNotAvailable:"),
                                 (IMP)hook_CKConversation_canSendToRecipients, (IMP *)&orig_CKConversation_canSendToRecipients);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendToRecipients:withAttachments:alertIfUnable:"),
                                 (IMP)hook_CKConversation_canSendToRecipientsUnable, (IMP *)&orig_CKConversation_canSendToRecipientsUnable);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"_iMessage_canSendToRecipients:withAttachments:alertIfUnable:"),
                                 (IMP)hook_CKConversation_iMsgCanSendToRecipients, (IMP *)&orig_CKConversation_iMsgCanSendToRecipients);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendToRecipients:withAttachments:alertIfNotAvailable:isMadrid:"),
                                 (IMP)hook_CKConversation_canSendToRecipientsMadrid, (IMP *)&orig_CKConversation_canSendToRecipientsMadrid);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendWithError:"),
                                 (IMP)hook_CKConversation_canSendWithError, (IMP *)&orig_CKConversation_canSendWithError);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendMessageComposition:error:"),
                                 (IMP)hook_CKConversation_canSendComposition, (IMP *)&orig_CKConversation_canSendComposition);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendMessageWithParts:subject:error:"),
                                 (IMP)hook_CKConversation_canSendParts, (IMP *)&orig_CKConversation_canSendParts);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"canSendMessageWithParts:subject:onService:error:"),
                                 (IMP)hook_CKConversation_canSendPartsOnSvc, (IMP *)&orig_CKConversation_canSendPartsOnSvc);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"preferredServiceWithCanSend:error:"),
                                 (IMP)hook_CKConversation_preferredSvcWithCanSend, (IMP *)&orig_CKConversation_preferredSvcWithCanSend);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"_preferredServiceCheckWithServer:canSend:error:"),
                                 (IMP)hook_CKConversation_preferredSvcCheckWithServer, (IMP *)&orig_CKConversation_preferredSvcCheckWithServer);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"_chatHasValidAccount:forService:"),
                                 (IMP)hook_CKConversation_chatHasValidAccount, (IMP *)&orig_CKConversation_chatHasValidAccount);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"_accountIsOperational:forService:"),
                                 (IMP)hook_CKConversation_accountIsOperational, (IMP *)&orig_CKConversation_accountIsOperational);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"outgoingBubbleColor"),
                                 (IMP)hook_CKConversation_outgoingBubbleColor, (IMP *)&orig_CKConversation_outgoingBubbleColor);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"buttonColor"),
                                 (IMP)hook_CKConversation_buttonColor, (IMP *)&orig_CKConversation_buttonColor);
            InstallHookIfPresent(ckConvCls, NSSelectorFromString(@"isMadrid"),
                                 (IMP)hook_CKConversation_isMadrid, (IMP *)&orig_CKConversation_isMadrid);
        }

        Class ckEntryCls = objc_getClass("CKMessageEntryView");
        if (ckEntryCls) {
            InstallHookIfPresent(ckEntryCls, NSSelectorFromString(@"shouldDisableSendButton"),
                                 (IMP)hook_CKMessageEntryView_shouldDisableSendButton, (IMP *)&orig_CKMessageEntryView_shouldDisableSendButton);
            InstallHookIfPresent(ckEntryCls, NSSelectorFromString(@"_shouldDisableSendButton"),
                                 (IMP)hook_CKMessageEntryView_privShouldDisableSendButton, (IMP *)&orig_CKMessageEntryView_privShouldDisableSendButton);
        }

        [AirRichTextRenderer initializeForMobileSMSIfNeeded];

        /* Pre-presentation blocking for CNFReg* / CKRegistration* (zero-frame flash) */
        Class uiVcCls = objc_getClass("UIViewController");
        if (uiVcCls) {
            InstallHookIfPresent(uiVcCls, @selector(presentViewController:animated:completion:),
                                 (IMP)hook_UIViewController_presentViewController, (IMP *)&orig_UIViewController_presentViewController);
            InstallHookIfPresent(uiVcCls, @selector(presentModalViewController:animated:),
                                 (IMP)hook_UIViewController_presentModalViewController, (IMP *)&orig_UIViewController_presentModalViewController);
        }

        Class uiNavCls = objc_getClass("UINavigationController");
        if (uiNavCls) {
            InstallHookIfPresent(uiNavCls, @selector(pushViewController:animated:),
                                 (IMP)hook_UINavigationController_pushViewController, (IMP *)&orig_UINavigationController_pushViewController);
            InstallHookIfPresent(uiNavCls, @selector(setViewControllers:animated:),
                                 (IMP)hook_UINavigationController_setViewControllers, (IMP *)&orig_UINavigationController_setViewControllers);
        }

        Class wizardCls = objc_getClass("CNFRegWizardController");
        if (wizardCls) {
            InstallClassHookIfPresent(wizardCls, @selector(shouldShowFirstRunController),
                                      (IMP)hook_CNFRegWizard_clsShouldShowFirstRun, (IMP *)&orig_CNFRegWizard_clsShouldShowFirstRun);
            InstallClassHookIfPresent(wizardCls, @selector(shouldShowFirstRunController:),
                                      (IMP)hook_CNFRegWizard_clsShouldShowFirstRunArg, (IMP *)&orig_CNFRegWizard_clsShouldShowFirstRunArg);
            InstallHookIfPresent(wizardCls, @selector(shouldShowFirstRunController),
                                 (IMP)hook_CNFRegWizard_instShouldShowFirstRun, (IMP *)&orig_CNFRegWizard_instShouldShowFirstRun);
            InstallHookIfPresent(wizardCls, @selector(shouldShowFirstRunController:),
                                 (IMP)hook_CNFRegWizard_instShouldShowFirstRunArg, (IMP *)&orig_CNFRegWizard_instShouldShowFirstRunArg);
            InstallHookIfPresent(wizardCls, @selector(viewWillAppear:),
                                 (IMP)hook_CNFRegWizard_viewWillAppear, (IMP *)&orig_CNFRegWizard_viewWillAppear);
            InstallHookIfPresent(wizardCls, @selector(viewDidAppear:),
                                 (IMP)hook_CNFRegWizard_viewDidAppear, (IMP *)&orig_CNFRegWizard_viewDidAppear);
        }

        Class regCtrlCls = objc_getClass("CNFRegController");
        if (regCtrlCls) {
            InstallHookIfPresent(regCtrlCls, @selector(isServiceSupported),
                                 (IMP)hook_CNFRegController_isServiceSupported, (IMP *)&orig_CNFRegController_isServiceSupported);
            InstallHookIfPresent(regCtrlCls, @selector(isServiceEnabled),
                                 (IMP)hook_CNFRegController_isServiceEnabled, (IMP *)&orig_CNFRegController_isServiceEnabled);
            InstallHookIfPresent(regCtrlCls, @selector(isConnected),
                                 (IMP)hook_CNFRegController_isConnected, (IMP *)&orig_CNFRegController_isConnected);
            InstallHookIfPresent(regCtrlCls, @selector(serviceReady),
                                 (IMP)hook_CNFRegController_serviceReady, (IMP *)&orig_CNFRegController_serviceReady);
            InstallHookIfPresent(regCtrlCls, @selector(hasFailedLogin),
                                 (IMP)hook_CNFRegController_hasFailedLogin, (IMP *)&orig_CNFRegController_hasFailedLogin);
            InstallHookIfPresent(regCtrlCls, NSSelectorFromString(@"shouldShowAlertForError:"),
                                 (IMP)hook_CNFRegController_shouldShowAlertForError, (IMP *)&orig_CNFRegController_shouldShowAlertForError);
        }

        Class smsAppCls = objc_getClass("SMSApplication");
        if (smsAppCls) {
            InstallHookIfPresent(smsAppCls, NSSelectorFromString(@"showRegistrationWizard"),
                                 (IMP)hook_SMSApp_showRegWizard, (IMP *)&orig_SMSApp_showRegWizard);
            InstallHookIfPresent(smsAppCls, NSSelectorFromString(@"showRegistrationWizard:"),
                                 (IMP)hook_SMSApp_showRegWizardArg, (IMP *)&orig_SMSApp_showRegWizardArg);
            InstallHookIfPresent(smsAppCls, NSSelectorFromString(@"_showRegistrationWizard"),
                                 (IMP)hook_SMSApp_privShowRegWizard, (IMP *)&orig_SMSApp_privShowRegWizard);
            InstallHookIfPresent(smsAppCls, NSSelectorFromString(@"presentRegistrationWizard"),
                                 (IMP)hook_SMSApp_presentRegWizard, (IMP *)&orig_SMSApp_presentRegWizard);
            InstallHookIfPresent(smsAppCls, NSSelectorFromString(@"shouldShowRegistrationWizard"),
                                 (IMP)hook_SMSApp_shouldShowRegWizard, (IMP *)&orig_SMSApp_shouldShowRegWizard);
            InstallHookIfPresent(smsAppCls, NSSelectorFromString(@"_shouldShowRegistrationWizard"),
                                 (IMP)hook_SMSApp_privShouldShowRegWizard, (IMP *)&orig_SMSApp_privShouldShowRegWizard);
        }

        Class ckMsgCtrlCls = objc_getClass("CKMessagesController");
        if (ckMsgCtrlCls) {
            InstallHookIfPresent(ckMsgCtrlCls, NSSelectorFromString(@"showRegistrationWizard"),
                                 (IMP)hook_CKMessages_showRegWizard, (IMP *)&orig_CKMessages_showRegWizard);
            InstallHookIfPresent(ckMsgCtrlCls, NSSelectorFromString(@"showRegistrationWizard:"),
                                 (IMP)hook_CKMessages_showRegWizardArg, (IMP *)&orig_CKMessages_showRegWizardArg);
            InstallHookIfPresent(ckMsgCtrlCls, NSSelectorFromString(@"_showRegistrationWizard"),
                                 (IMP)hook_CKMessages_privShowRegWizard, (IMP *)&orig_CKMessages_privShowRegWizard);
            InstallHookIfPresent(ckMsgCtrlCls, NSSelectorFromString(@"presentRegistrationWizard"),
                                 (IMP)hook_CKMessages_presentRegWizard, (IMP *)&orig_CKMessages_presentRegWizard);
            InstallHookIfPresent(ckMsgCtrlCls, NSSelectorFromString(@"shouldShowRegistrationWizard"),
                                 (IMP)hook_CKMessages_shouldShowRegWizard, (IMP *)&orig_CKMessages_shouldShowRegWizard);
            InstallHookIfPresent(ckMsgCtrlCls, NSSelectorFromString(@"_shouldShowRegistrationWizard"),
                                 (IMP)hook_CKMessages_privShouldShowRegWizard, (IMP *)&orig_CKMessages_privShouldShowRegWizard);
        }
    }

    if (isImagent) {
        dlopen("/System/Library/PrivateFrameworks/IMDaemonCore.framework/IMDaemonCore", RTLD_LAZY);

        Class imdAccountCls = objc_getClass("IMDAccount");
        if (imdAccountCls) {
            InstallHookIfPresent(imdAccountCls, @selector(isConnected), (IMP)hook_IMDAccount_isConnected, (IMP *)&orig_IMDAccount_isConnected);
            InstallHookIfPresent(imdAccountCls, @selector(isActive), (IMP)hook_IMDAccount_isActive, (IMP *)&orig_IMDAccount_isActive);
            InstallHookIfPresent(imdAccountCls, @selector(isRegistered), (IMP)hook_IMDAccount_isRegistered, (IMP *)&orig_IMDAccount_isRegistered);
            InstallHookIfPresent(imdAccountCls, @selector(isDisabled), (IMP)hook_IMDAccount_isDisabled, (IMP *)&orig_IMDAccount_isDisabled);
            InstallHookIfPresent(imdAccountCls, @selector(canSend), (IMP)hook_IMDAccount_canSend, (IMP *)&orig_IMDAccount_canSend);
            InstallHookIfPresent(imdAccountCls, @selector(registrationStatus), (IMP)hook_IMDAccount_registrationStatus, (IMP *)&orig_IMDAccount_registrationStatus);
            InstallHookIfPresent(imdAccountCls, @selector(loginStatus), (IMP)hook_IMDAccount_loginStatus, (IMP *)&orig_IMDAccount_loginStatus);
            InstallHookIfPresent(imdAccountCls, NSSelectorFromString(@"registrationAlertInfo"),
                                 (IMP)hook_IMDAccount_registrationAlertInfo, (IMP *)&orig_IMDAccount_registrationAlertInfo);
            InstallHookIfPresent(imdAccountCls, NSSelectorFromString(@"registrationError"),
                                 (IMP)hook_IMDAccount_registrationError, (IMP *)&orig_IMDAccount_registrationError);
            InstallHookIfPresent(imdAccountCls, NSSelectorFromString(@"setRegistrationStatus:error:alertInfo:"),
                                 (IMP)hook_IMDAccount_setRegistrationStatus, (IMP *)&orig_IMDAccount_setRegistrationStatus);
        }

        Class imdAcctCtrlCls = objc_getClass("IMDAccountController");
        if (imdAcctCtrlCls) {
            InstallHookIfPresent(imdAcctCtrlCls, NSSelectorFromString(@"sessionForAccount:"),
                                 (IMP)hook_IMDAccountController_sessionForAccount, (IMP *)&orig_IMDAccountController_sessionForAccount);
            InstallHookIfPresent(imdAcctCtrlCls, NSSelectorFromString(@"anySessionForServiceName:"),
                                 (IMP)hook_IMDAccountController_anySessionForServiceName, (IMP *)&orig_IMDAccountController_anySessionForServiceName);
            InstallHookIfPresent(imdAcctCtrlCls, NSSelectorFromString(@"isAccountActive:"),
                                 (IMP)hook_IMDAccountController_isAccountActive, (IMP *)&orig_IMDAccountController_isAccountActive);
        }

        HookAllLoadedSessionSubclasses();
        Class sessionCls = objc_getClass("IMDServiceSession");
        if (sessionCls) {
            InstallHookIfPresent(sessionCls, @selector(sessionDidBecomeActive),
                                 (IMP)hook_IMDServiceSession_sessionDidBecomeActive,
                                 (IMP *)&orig_IMDServiceSession_sessionDidBecomeActive);
        }

        [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification *note) {
            NSArray *loaded = note.userInfo[NSLoadedClasses];
            if ([loaded isKindOfClass:[NSArray class]]) {
                for (id nameObj in loaded) {
                    if ([nameObj isKindOfClass:[NSString class]]) {
                        Class loadedCls = NSClassFromString((NSString *)nameObj);
                        HookServiceSessionClassIfNeeded(loadedCls);
                    }
                }
            }
            HookAllLoadedSessionSubclasses();
        }];

        notify_register_dispatch(kNotifyDeepSeekInit, &gDeepSeekInitWatch, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            if (IsBridgeEnabledNow()) {
                TriggerDeepSeekInitialMessageIfNeeded(nil);
            }
        });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            HookAllLoadedSessionSubclasses();
            if (IsBridgeEnabledNow()) {
                id sess = FindActiveIMessageSession();
                TriggerDeepSeekInitialMessageIfNeeded(sess);
            }
        });

    }
}

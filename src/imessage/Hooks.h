#pragma once
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <substrate.h>
#include <notify.h>
#include <string.h>
#include "../Manifest.h"

void MsgHookLog(NSString *msg);
BOOL IsBridgeEnabledNow(void);
void InstallTypingHooks(void);
void CancelTyping(void);
static inline NSString *TypingDone(NSString *guid) {
    return [@APP_NOTIFY_PREFIX ".done." stringByAppendingString:guid];
}

// Match the ABI before installing private selectors. B and c both encode BOOL.
static inline void InstallChecked(Class cls, SEL sel, IMP hook, IMP *original, const char *signature) {
    if (*original) return;
    Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
    BOOL valid = method && method_getNumberOfArguments(method) == strlen(signature) + 1;
    for (unsigned i = 0; valid && signature[i]; ++i) {
        char type[64] = {0};
        if (!i) method_getReturnType(method, type, sizeof(type));
        else method_getArgumentType(method, i + 1, type, sizeof(type));
        valid = type[0] == signature[i] || (signature[i] == 'B' && type[0] == 'c') ||
                (signature[i] == 'i' && type[0] == 'I');
    }
    if (valid) MSHookMessageEx(cls, sel, hook, original);
    MsgHookLog([NSString stringWithFormat:@"hook %@ %@ %s %@", NSStringFromClass(cls),
                NSStringFromSelector(sel), method ? method_getTypeEncoding(method) : "missing",
                *original ? @"installed" : @"skipped"]);
}

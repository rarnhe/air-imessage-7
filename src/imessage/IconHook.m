#import "Hooks.h"
#include <dlfcn.h>

static NSString *const kBundleID = @APP_BUNDLE_ID;
static const char *kNotifyToggle = APP_NOTIFY_PREFIX ".toggle";
static const char *kNotifyStateSync = APP_NOTIFY_PREFIX ".state";
static int gToggleWatchToken = NOTIFY_TOKEN_INVALID;
static BOOL gEnabled = NO;
static CFAbsoluteTime gLastToggleAt = 0;

static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocation)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocationContext)(id, SEL, int, id) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;
static void (*orig_SBIconController_launchIcon)(id, SEL, id) = NULL;
static void (*orig_SBUIController_activateApplicationAnimated)(id, SEL, id) = NULL;
@interface NSObject (TargetSpringBoardPrivate)
+ (instancetype)sharedInstance;
- (id)model;
- (BOOL)isEditing;
- (id)icon;
- (void)setHighlighted:(BOOL)highlighted;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (id)applicationIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (NSString *)bundleIdentifier;
- (NSString *)displayIdentifier;
- (void)reloadIconImage;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
@end

static BOOL ReadDiskState(void) {
    return [[NSString stringWithContentsOfFile:@APP_RUNTIME_DIR "/state" encoding:NSUTF8StringEncoding error:nil] boolValue];
}

static BOOL IsTargetIcon(id icon) {
    if (!icon) return NO;
    if ([icon respondsToSelector:@selector(applicationBundleID)]) {
        NSString *bid = [icon applicationBundleID];
        if (bid && [bid isEqualToString:kBundleID]) return YES;
    }
    if ([icon respondsToSelector:@selector(leafIdentifier)]) {
        NSString *leaf = [icon leafIdentifier];
        if (leaf && [leaf isEqualToString:kBundleID]) return YES;
    }
    return NO;
}

static BOOL IsTargetApplication(id app) {
    if (!app) return NO;
    if ([app respondsToSelector:@selector(bundleIdentifier)]) {
        NSString *bid = [app bundleIdentifier];
        if (bid && [bid isEqualToString:kBundleID]) return YES;
    }
    if ([app respondsToSelector:@selector(displayIdentifier)]) {
        NSString *did = [app displayIdentifier];
        if (did && [did isEqualToString:kBundleID]) return YES;
    }
    return NO;
}

static NSString *ResolveTargetAppBundlePath(id icon) {
    if (icon) {
        SEL appSel = NSSelectorFromString(@"application");
        if ([icon respondsToSelector:appSel]) {
            id app = ((id (*)(id, SEL))[icon methodForSelector:appSel])(icon, appSel);
            if (app) {
                SEL pathSel = NSSelectorFromString(@"path");
                if ([app respondsToSelector:pathSel]) {
                    id p = ((id (*)(id, SEL))[app methodForSelector:pathSel])(app, pathSel);
                    if ([p isKindOfClass:[NSString class]] && ((NSString *)p).length > 0) {
                        return (NSString *)p;
                    }
                }
                SEL bundleSel = NSSelectorFromString(@"bundle");
                if ([app respondsToSelector:bundleSel]) {
                    id b = ((id (*)(id, SEL))[app methodForSelector:bundleSel])(app, bundleSel);
                    if ([b isKindOfClass:[NSBundle class]] && ((NSBundle *)b).bundlePath.length > 0) {
                        return ((NSBundle *)b).bundlePath;
                    }
                }
            }
        }
    }
    dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
    Class proxyCls = objc_getClass("LSApplicationProxy");
    SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxyCls && [proxyCls respondsToSelector:proxySel]) {
        id proxy = ((id (*)(id, SEL, id))[proxyCls methodForSelector:proxySel])(proxyCls, proxySel, kBundleID);
        SEL urlSel = NSSelectorFromString(@"bundleURL");
        if (proxy && [proxy respondsToSelector:urlSel]) {
            NSURL *u = ((id (*)(id, SEL))[proxy methodForSelector:urlSel])(proxy, urlSel);
            if ([u isKindOfClass:[NSURL class]] && u.path.length > 0) {
                return u.path;
            }
        }
    }
    // iOS 7 user apps live in UUID containers. Only scan if both icon APIs failed.
    static NSString *cachedPath;
    if (cachedPath && [[NSFileManager defaultManager] fileExistsAtPath:cachedPath]) return cachedPath;
    NSString *root = @"/var/mobile/Applications";
    for (NSString *uuid in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:nil]) {
        NSString *app = [[root stringByAppendingPathComponent:uuid] stringByAppendingPathComponent:@APP_EXECUTABLE ".app"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]];
        if ([info[@"CFBundleIdentifier"] isEqualToString:kBundleID]) { cachedPath = [app copy]; return app; }
    }
    return nil;
}

static UIImage *LoadMaskedIconImage(id icon, BOOL isOn, UIImage *origImg) {
    NSArray *candidates = isOn
        ? @[@"Icon-On-76@2x.png", @"Icon-On-76.png", @"Icon-On-60@2x.png"]
        : @[@"Icon-76@2x.png", @"Icon-76.png", @"Icon-60@2x.png"];

    NSString *bundlePath = ResolveTargetAppBundlePath(icon);
    if (!bundlePath.length) { MsgHookLog(@"icon bundle unavailable"); return origImg; }
    UIImage *customImg = nil;
    for (NSString *name in candidates) {
        NSString *fullPath = [bundlePath stringByAppendingPathComponent:name];
        customImg = [UIImage imageWithContentsOfFile:fullPath];
        if (customImg) break;
    }

    MsgHookLog(customImg ? (isOn ? @"icon loaded on" : @"icon loaded off") : @"icon PNG unavailable");
    if (!customImg) return origImg;
    if (!origImg || origImg.size.width <= 0 || origImg.size.height <= 0) return customImg;

    UIGraphicsBeginImageContextWithOptions(origImg.size, NO, origImg.scale);
    CGRect rect = CGRectMake(0, 0, origImg.size.width, origImg.size.height);
    [customImg drawInRect:rect];
    [origImg drawInRect:rect blendMode:kCGBlendModeDestinationIn alpha:1.0];
    UIImage *masked = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return masked ?: customImg;
}

static void ReloadIconObject(id icon) {
    if (!icon) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([icon respondsToSelector:@selector(reloadIconImagePurgingImageCache:)]) {
            [icon reloadIconImagePurgingImageCache:YES];
        } else if ([icon respondsToSelector:@selector(reloadIconImage)]) {
            [icon reloadIconImage];
        }
    });
}

static void ReloadTargetIconFromModel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class icClass = objc_getClass("SBIconController");
        if (!icClass || ![icClass respondsToSelector:@selector(sharedInstance)]) return;
        id controller = [icClass sharedInstance];
        if (!controller || ![controller respondsToSelector:@selector(model)]) return;
        id model = [controller model];
        if (!model) return;

        id icon = nil;
        if ([model respondsToSelector:@selector(expectedIconForDisplayIdentifier:)]) {
            icon = [model expectedIconForDisplayIdentifier:kBundleID];
        }
        if (!icon && [model respondsToSelector:@selector(applicationIconForDisplayIdentifier:)]) {
            icon = [model applicationIconForDisplayIdentifier:kBundleID];
        }
        if (icon) {
            MsgHookLog(@"icon cache refresh");
            ReloadIconObject(icon);
        }
    });
}

static void HandleTargetToggle(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastToggleAt < 0.25) {
        return;
    }
    gLastToggleAt = now;

    MsgHookLog([NSString stringWithFormat:@"icon tap blocked, toggle status=%u", notify_post(kNotifyToggle)]);
}

/* ==================== Icon & Launch Hooks (No-UI Toggle) ==================== */

static UIImage *hook_SBApplicationIcon_generateIconImage(id self, SEL _cmd, int type) {
    UIImage *orig = orig_SBApplicationIcon_generateIconImage
        ? orig_SBApplicationIcon_generateIconImage(self, _cmd, type)
        : nil;
    if (!IsTargetIcon(self)) {
        return orig;
    }
    return LoadMaskedIconImage(self, gEnabled, orig);
}

static void hook_SBApplicationIcon_launchFromLocation(id self, SEL _cmd, int location) {
    if (IsTargetIcon(self)) {
        HandleTargetToggle();
        return;
    }
    if (orig_SBApplicationIcon_launchFromLocation) {
        orig_SBApplicationIcon_launchFromLocation(self, _cmd, location);
    }
}

static void hook_SBApplicationIcon_launchFromLocationContext(id self, SEL _cmd, int location, id context) {
    if (IsTargetIcon(self)) {
        HandleTargetToggle();
        return;
    }
    if (orig_SBApplicationIcon_launchFromLocationContext) {
        orig_SBApplicationIcon_launchFromLocationContext(self, _cmd, location, context);
    }
}

static void hook_SBIconController_iconTapped(id self, SEL _cmd, id iconView) {
    BOOL editing = [self respondsToSelector:@selector(isEditing)] && [self isEditing];
    if (!editing && iconView && [iconView respondsToSelector:@selector(icon)]) {
        id icon = [iconView icon];
        if (IsTargetIcon(icon)) {
            if ([iconView respondsToSelector:@selector(setHighlighted:)]) {
                [iconView setHighlighted:NO];
            }
            HandleTargetToggle();
            return;
        }
    }
    if (orig_SBIconController_iconTapped) {
        orig_SBIconController_iconTapped(self, _cmd, iconView);
    }
}

static void hook_SBIconController_launchIcon(id self, SEL _cmd, id icon) {
    if (IsTargetIcon(icon)) {
        HandleTargetToggle();
        return;
    }
    if (orig_SBIconController_launchIcon) {
        orig_SBIconController_launchIcon(self, _cmd, icon);
    }
}

static void hook_SBUIController_activateApplicationAnimated(id self, SEL _cmd, id app) {
    if (IsTargetApplication(app)) {
        HandleTargetToggle();
        return;
    }
    if (orig_SBUIController_activateApplicationAnimated) {
        orig_SBUIController_activateApplicationAnimated(self, _cmd, app);
    }
}
__attribute__((constructor))
static void InstallIconHooks(void) {
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    if (!bundleId || ![bundleId isEqualToString:@"com.apple.springboard"]) {
        return;
    }

    gEnabled = ReadDiskState();
    notify_register_dispatch(kNotifyStateSync, &gToggleWatchToken, dispatch_get_main_queue(), ^(int token) {
        BOOL enabled = ReadDiskState();
        if (enabled == gEnabled) return;
        gEnabled = enabled;
        ReloadTargetIconFromModel();
    });

    /* Icon & App Launch Hooks */
    Class iconClass = objc_getClass("SBApplicationIcon");
    if (iconClass) {
        InstallChecked(iconClass, @selector(generateIconImage:),
                             (IMP)hook_SBApplicationIcon_generateIconImage, (IMP *)&orig_SBApplicationIcon_generateIconImage, "@i");
        InstallChecked(iconClass, @selector(launchFromLocation:),
                             (IMP)hook_SBApplicationIcon_launchFromLocation, (IMP *)&orig_SBApplicationIcon_launchFromLocation, "vi");
        InstallChecked(iconClass, @selector(launchFromLocation:context:),
                             (IMP)hook_SBApplicationIcon_launchFromLocationContext, (IMP *)&orig_SBApplicationIcon_launchFromLocationContext, "vi@");
    }

    Class iconControllerClass = objc_getClass("SBIconController");
    if (iconControllerClass) {
        InstallChecked(iconControllerClass, @selector(iconTapped:),
                             (IMP)hook_SBIconController_iconTapped, (IMP *)&orig_SBIconController_iconTapped, "v@");
        InstallChecked(iconControllerClass, @selector(_launchIcon:),
                             (IMP)hook_SBIconController_launchIcon, (IMP *)&orig_SBIconController_launchIcon, "v@");
    }

    Class uiControllerClass = objc_getClass("SBUIController");
    if (uiControllerClass) {
        InstallChecked(uiControllerClass, @selector(activateApplicationAnimated:),
                             (IMP)hook_SBUIController_activateApplicationAnimated, (IMP *)&orig_SBUIController_activateApplicationAnimated, "v@");
    }

    ReloadTargetIconFromModel();
}

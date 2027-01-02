#ifndef AIRIMESSAGE7_TEXTKIT_HOOKS_H
#define AIRIMESSAGE7_TEXTKIT_HOOKS_H

#import "AirRichTextTypes.h"

typedef struct {
    BOOL installed;
    BOOL isMobileSMS;
    NSUInteger textBalloonSetAttrHits;
    NSUInteger textBalloonMeasureHits;
    NSUInteger balloonTextViewSetAttrHits;
    NSUInteger balloonTextViewMeasureHits;
    NSUInteger prepareForReuseHits;
    NSUInteger copyRestoreHits;
    NSUInteger configAccountBypassHits;
} AirTextKitHooksStats;

/*
 * Installs ChatKit + TextKit hooks strictly inside MobileSMS.
 * Safe to call multiple times (idempotent); no-op in SpringBoard and imagent.
 */
void AirTextKitHooksInstallIfNeeded(void);

AirTextKitHooksStats AirTextKitHooksGetStats(void);

/* Runtime self-check summary for on-device verification logs */
NSString *AirTextKitHooksRunRuntimeSelfCheck(void);

#endif /* AIRIMESSAGE7_TEXTKIT_HOOKS_H */

#ifndef AIRIMESSAGE7_MATH_DRAWING_H
#define AIRIMESSAGE7_MATH_DRAWING_H

#import "AirRichTextTypes.h"

typedef struct {
    NSUInteger drawCalls;
    NSUInteger mathAttachmentsDrawn;
    NSUInteger skippedNilContext;
    NSUInteger subclassHooksInstalled;
} AirMathDrawingStats;

/*
 * Installs MobileSMS-only NSLayoutManager vector math drawing hooks.
 * Safe to call repeatedly; no-op outside MobileSMS.
 */
void AirMathDrawingInstallHooks(void);

/*
 * Ensures the runtime class of a balloon's NSLayoutManager is hooked if it
 * overrides drawGlyphsForGlyphRange:atPoint: in a private subclass.
 */
void AirMathDrawingEnsureHookForLayoutManager(NSLayoutManager *layoutManager);

/*
 * Marks an NSLayoutManager as explicitly enabled or disabled (e.g. protected config
 * conversations). Unset layout managers are allowed by default inside MobileSMS so
 * shared/lazy TextKit layout managers still render AirMathAttachment vector glyphs;
 * layout managers without AirMathAttachment exit in O(1).
 */
void AirMathDrawingMarkLayoutManagerEnabled(NSLayoutManager *layoutManager, BOOL enabled);
void AirMathDrawingClearLayoutManagerState(NSLayoutManager *layoutManager);
BOOL AirMathDrawingIsLayoutManagerEnabled(NSLayoutManager *layoutManager);

AirMathDrawingStats AirMathDrawingGetStats(void);

#endif /* AIRIMESSAGE7_MATH_DRAWING_H */

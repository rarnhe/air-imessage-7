#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

typedef enum { TypingIdle, TypingWaiting, TypingChecking, TypingCell, TypingLayer, TypingShrinking } TypingPhase;
typedef struct {
    TypingPhase phase;
    unsigned generation;
} TypingState;

static inline unsigned typing_begin(TypingState *s) {
    if (s->phase == TypingIdle) {
        s->phase = TypingWaiting;
        ++s->generation;
    }
    return s->generation;
}

static inline bool typing_move(TypingState *s, unsigned ticket, TypingPhase from, TypingPhase to) {
    if (ticket != s->generation || s->phase != from) return false;
    s->phase = to;
    return true;
}

static inline int64_t typing_duration_ns(unsigned jitter_ms) {
    return (3000LL + jitter_ms % 1500) * 1000000LL;
}

typedef enum {
    TypingIgnoreUnrelated, TypingIgnoreEcho, TypingIgnoreStatus, TypingPeerMessage
} TypingEvent;

// IMChat also delivers local echoes, status changes and typing events through
// _handleIncomingMessage:. Only positive evidence of peer content ends a run.
static inline TypingEvent typing_classify(bool sameChat, bool ownItem, bool sameGuid,
                                         bool directionKnown, bool fromMe, bool typing,
                                         bool hasContent) {
    if (!sameChat) return TypingIgnoreUnrelated;
    if (ownItem || sameGuid || fromMe) return TypingIgnoreEcho;
    if (!directionKnown || typing || !hasContent) return TypingIgnoreStatus;
    return TypingPeerMessage;
}

static inline bool typing_same_chat(bool identical, const char *a, const char *b) {
    return identical || (a && b && *a && strcmp(a, b) == 0);
}

typedef struct {
    double insetBottom;
    double contentOffsetY;
    double appliedExtra;
} TypingScrollState;

static inline double typing_max_d(double a, double b) {
    return a > b ? a : b;
}

static inline double typing_clamp_d(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline bool typing_finite_d(double v) {
    return (v == v) && ((v - v) == 0.0);
}

static inline double typing_scroll_bottom_y(double contentHeight,
                                            double boundsHeight,
                                            double insetTop,
                                            double insetBottom) {
    double minY = -insetTop;
    double maxY = contentHeight + insetBottom - boundsHeight;
    return maxY > minY ? maxY : minY;
}

static inline TypingScrollState typing_scroll_expand(double contentHeight,
                                                     double boundsHeight,
                                                     double insetTop,
                                                     double insetBottom,
                                                     double contentOffsetY,
                                                     double extraHeight,
                                                     double alreadyAppliedExtra) {
    double safeContentH = (typing_finite_d(contentHeight) && contentHeight > 0.0) ? contentHeight : 0.0;
    double safeBoundsH = (typing_finite_d(boundsHeight) && boundsHeight > 0.0) ? boundsHeight : 0.0;
    double safeInsetTop = typing_finite_d(insetTop) ? insetTop : 0.0;
    double safeInsetBottom = (typing_finite_d(insetBottom) && insetBottom > 0.0) ? insetBottom : 0.0;
    double safeOffsetY = typing_finite_d(contentOffsetY) ? contentOffsetY : -safeInsetTop;
    double safeAlready = (typing_finite_d(alreadyAppliedExtra) && alreadyAppliedExtra > 0.0) ? alreadyAppliedExtra : 0.0;
    double safeExtra = (typing_finite_d(extraHeight) && extraHeight > 0.0) ? extraHeight : 0.0;

    if (safeAlready > 0.0) {
        double bottomY = typing_scroll_bottom_y(safeContentH, safeBoundsH, safeInsetTop, safeInsetBottom);
        TypingScrollState st = {
            safeInsetBottom,
            bottomY,
            safeAlready
        };
        return st;
    }

    if (safeExtra <= 0.0) {
        double minY = -safeInsetTop;
        double maxY = typing_scroll_bottom_y(safeContentH, safeBoundsH, safeInsetTop, safeInsetBottom);
        TypingScrollState st = {
            safeInsetBottom,
            typing_clamp_d(safeOffsetY, minY, maxY),
            0.0
        };
        return st;
    }

    double newInsetBottom = safeInsetBottom + safeExtra;
    double targetBottomY = typing_scroll_bottom_y(safeContentH, safeBoundsH, safeInsetTop, newInsetBottom);
    TypingScrollState st = {
        newInsetBottom,
        targetBottomY,
        safeExtra
    };
    return st;
}

static inline TypingScrollState typing_scroll_restore(double contentHeight,
                                                      double boundsHeight,
                                                      double insetTop,
                                                      double insetBottom,
                                                      double contentOffsetY,
                                                      double appliedExtra) {
    double safeContentH = (typing_finite_d(contentHeight) && contentHeight > 0.0) ? contentHeight : 0.0;
    double safeBoundsH = (typing_finite_d(boundsHeight) && boundsHeight > 0.0) ? boundsHeight : 0.0;
    double safeInsetTop = typing_finite_d(insetTop) ? insetTop : 0.0;
    double safeInsetBottom = (typing_finite_d(insetBottom) && insetBottom > 0.0) ? insetBottom : 0.0;
    double safeOffsetY = typing_finite_d(contentOffsetY) ? contentOffsetY : -safeInsetTop;
    double safeApplied = (typing_finite_d(appliedExtra) && appliedExtra > 0.0) ? appliedExtra : 0.0;

    double restoredInsetBottom = typing_max_d(0.0, safeInsetBottom - safeApplied);
    double minY = -safeInsetTop;
    double maxY = typing_scroll_bottom_y(safeContentH, safeBoundsH, safeInsetTop, restoredInsetBottom);
    double restoredOffsetY = typing_clamp_d(safeOffsetY, minY, maxY);
    TypingScrollState st = {
        restoredInsetBottom,
        restoredOffsetY,
        0.0
    };
    return st;
}


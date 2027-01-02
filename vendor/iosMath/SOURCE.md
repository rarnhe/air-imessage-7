# iosMath Upstream Provenance & iOS 7 Porting Notes

## Upstream Source

- **Repository**: `https://github.com/kostub/iosMath`
- **Pinned Version / Tag**: `2.5.0`
- **Pinned Commit SHA**: `838cddc01fdd67efd530f8bb67959ad2715f9b06`
- **License**: MIT License (see `vendor/iosMath/LICENSE`)

## Included Files

Only the core LaTeX parsing, math typesetting, font metrics, vector display list, and Latin Modern Math font/metrics data are vendored. Demo apps, Swift sources, `MTMathUILabel`, macOS AppKit helpers, unit test bundles, CocoaPods/SPM manifests, and Python scripts (`math_table_to_plist.py`) are strictly excluded.

### Objective-C Core Sources (10 `.m` compilation units)
- `lib/MTMathAtomFactory.h`, `lib/MTMathAtomFactory.m`
- `lib/MTMathList.h`, `lib/MTMathList.m`
- `lib/MTMathListBuilder.h`, `lib/MTMathListBuilder.m`
- `lib/MTUnicode.h`, `lib/MTUnicode.m`
- `render/MTConfig.h`
- `render/MTFont.h`, `render/MTFont.m`
- `render/MTFontManager.h`, `render/MTFontManager.m`
- `render/MTMathListDisplay.h`, `render/MTMathListDisplay.m`
- `render/UIColor+HexString.h`, `render/UIColor+HexString.m`
- `render/internal/MTFont+Internal.h`
- `render/internal/MTFontMathTable.h`, `render/internal/MTFontMathTable.m`
- `render/internal/MTMathListDisplayInternal.h`
- `render/internal/MTTypesetter.h`, `render/internal/MTTypesetter.m`

### Font & OpenType Math Metrics Data
- `fonts/latinmodern-math.otf` (733,736 bytes, OpenType font data, Latin Modern Math v1.959)
- `fonts/latinmodern-math.plist` (309,222 bytes, OpenType MATH table metrics, plist schema `version = 1.4`)
- `fonts/GUST-FONT-LICENSE.txt` (GUST Font License / LPPL)
- `fonts/README-Latin-Modern-Math.txt`

## iOS 7.0 / SDK 11.4 / `arm64` Compatibility Audit & Porting Patches

All patches below are minimal, targeted changes required for iOS 7.0 `arm64` cross-compilation under Theos (SDK 11.4) and safe in-process execution inside `MobileSMS`:

1. **Standard `#import` instead of Clang `@import` (`-fno-modules` & modulemap-free compatibility)**
   - **Files**: `lib/MTMathList.h`, `lib/MTMathListBuilder.h`, `render/MTConfig.h`, `render/MTFont.h`, `render/MTFontManager.h`, `render/MTMathListDisplay.h`, `render/internal/MTTypesetter.h`, `render/internal/MTFontMathTable.h`.
   - **Reason**: Eliminates dependency on `module.modulemap` (which caused duplicate declaration errors when compiled with `-fmodules` alongside direct header search paths) and ensures compatibility with `-fno-modules` compiler invocations. Replaced `@import` with `#import <Foundation/Foundation.h>`, `#import <CoreGraphics/CoreGraphics.h>`, `#import <CoreText/CoreText.h>`, `#import <QuartzCore/QuartzCore.h>`, and `#import <UIKit/UIKit.h>`.

2. **iOS 7.0 `NSValue` API Compatibility (`render/MTMathListDisplay.m`)**
   - **Change**: Replaced `[v getValue:&p size:sizeof(p)]` (introduced in iOS 11.0; causes `unrecognized selector` crash on iOS 7.0) with `objCType` verification (`strcmp(v.objCType, @encode(CGPoint)) == 0`) followed by `[v getValue:&p]` (available since iOS 2.0).

3. **Removal of Bitmap Debug Helper & Pure `CGContext` Vector Drawing (`render/MTMathListDisplay.h`, `render/MTMathListDisplay.m`)**
   - **Change**: Removed `-[MTDisplay debugQuickLookObject]` (`UIGraphicsBeginImageContext` / `UIImage`) so `vendor/iosMath/` contains zero bitmap/image rendering code paths.
   - **Change**: Replaced `[self.textColor setFill]`, `[self.textColor setStroke]`, and `MTBezierPath` (`UIBezierPath`) inside `MTFractionDisplay`, `MTRadicalDisplay`, `MTGlyphDisplay`, `MTGlyphConstructionDisplay`, `MTLineDisplay`, `MTRuleDisplay`, `MTGlyphRunDisplay`, and `MTMathBoxDisplay` `-draw:` with direct CoreGraphics `CGContextSetFillColorWithColor` / `CGContextSetStrokeColorWithColor` / `CGContextMoveToPoint` / `CGContextAddLineToPoint` / `CGContextStrokePath` calls targeting the passed `CGContextRef`. This guarantees drawing works directly on any valid `CGContextRef` without depending on UIKit's implicit `UIGraphicsGetCurrentContext()` stack.

4. **Crash-Safe `-fno-objc-exceptions` Compatibility**
   - **Files**: `lib/MTMathList.m`, `lib/MTMathListBuilder.m`, `render/internal/MTFontMathTable.m`, `render/internal/MTTypesetter.m`.
   - **Reason**: `AirImessage7.dylib` compiles with `-fno-objc-exceptions` and executes inside `MobileSMS`, where uncaught `NSException` throws would crash the Messages app.
   - **Changes**:
     - `MTMathListBuilder.m`: Refactored `buildInternal:stopChar:` to delegate to `buildInternalBody:stopChar:` so `_recursionDepth--` executes deterministically without `@try/@finally`.
     - `MTTypesetter.m`: Removed `@try/@finally` in `changeFont()` and `makeTable:` (freeing heap buffers deterministically on return) and returned the original character on unknown `MTFontStyle` instead of `@throw`.
     - `MTFontMathTable.m`: Changed `validateGlyphAssemblies` to return `BOOL` and `initWithFont:mathTable:` to return `nil` instead of `@throw` on invalid plist version or degenerate extender advance.
     - `MTMathList.m`: Replaced `InvalidMethod` / invalid-atom `@throw` guards with safe `return nil` / `return` no-ops.

5. **Process-Local Filesystem Font Directory Loading (`render/MTFont.h/.m`, `render/MTFontManager.h/.m`)**
   - **Change**: Added `+[MTFont setFontDirectory:]`, `+[MTFont fontDirectory]`, `-[MTFont initFontWithFilePath:mathTablePath:size:]`, and `-[MTFontManager setFontDirectory:]` / `-[MTFontManager fontDirectory]`.
   - **Reason**: In a MobileSubstrate tweak injected into `MobileSMS`, `[NSBundle mainBundle]` and `[NSBundle bundleForClass:]` resolve to `MobileSMS.app`, which does not contain math fonts. `AirMathRenderer` configures `MTFontManager` to load `latinmodern-math.otf` and `latinmodern-math.plist` directly from `/var/mobile/Library/AirImessage7/fonts/` via `CGDataProviderCreateWithFilename` -> `CGFontCreateWithDataProvider` -> `CTFontCreateWithGraphicsFont`, without touching `MobileSMS`'s `mainBundle` or registering system-wide fonts.

6. **Strict `-Wall -Wextra -Werror` Sign-Compare Fixes**
   - **Files**: `lib/MTMathAtomFactory.m`, `lib/MTMathList.m`, `lib/MTMathListBuilder.m`, `render/internal/MTTypesetter.m`.
   - **Change**: Updated loop indices and bounds comparisons between signed `int`/`NSInteger` and unsigned `NSUInteger` (`NSArray.count`) to eliminate all `-Wsign-compare` warnings.

## Compiler & Framework Requirements

- **Minimum Deployment Target**: iOS 7.0 (`arm64`, SDK `11.4`)
- **Required Header Search Paths**:
  - `-Ivendor/iosMath`
  - `-Ivendor/iosMath/lib`
  - `-Ivendor/iosMath/render`
  - `-Ivendor/iosMath/render/internal`
- **Compatible Compiler Flags**:
  - `-fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations` (matches existing `src/imessage/Makefile`, compiles cleanly with `-Wall -Wextra -Werror`).
- **Required Frameworks**:
  - `Foundation`, `UIKit`, `CoreGraphics`, `CoreText`, `QuartzCore` (already linked or added via `FRAMEWORKS`; **zero `Carbon.framework`**).
- **Verified CoreText APIs (all available since iOS 3.2–6.0)**:
  - `CGDataProviderCreateWithFilename`, `CGFontCreateWithDataProvider`, `CTFontCreateWithGraphicsFont`, `CTFontCreateUIFontForLanguage`, `CTFontCreateCopyWithSymbolicTraits`, `CTFontDrawGlyphs`, `CTFontGetAdvancesForGlyphs`, `CTFontGetBoundingRectsForGlyphs`, `CTFontGetGlyphsForCharacters`, `CTFontGetUnitsPerEm`, `CTLineCreateWithAttributedString`, `CTLineDraw`, `CTLineGetBoundsWithOptions` (iOS 6.0+), `CTLineGetTypographicBounds`.

## Font & Metrics Matching Verification

- `latinmodern-math.otf` (Latin Modern Math v1.959) and `latinmodern-math.plist` (version `1.4`) originate from the same `kostub/iosMath` `2.5.0` release (`838cddc01fdd67efd530f8bb67959ad2715f9b06`).
- `MTFontMathTable` requires `version == "1.4"` (verified present in `latinmodern-math.plist`) and validates `v_variants` / `h_variants` / `v_assembly` / `h_assembly` glyph names against `CGFontGetGlyphWithGlyphName` at runtime.
- Font files must be installed by the DEB package to `/var/mobile/Library/AirImessage7/fonts/latinmodern-math.otf` and `/var/mobile/Library/AirImessage7/fonts/latinmodern-math.plist` with mode `0644` (`root:wheel` or readable by `mobile`), and must NOT be packaged into the IPA `mainBundle`.

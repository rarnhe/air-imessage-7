//
//  MTFont.h
//  iosMath
//
//  Created by Kostub Deshmukh on 5/18/16.
//
//  This software may be modified and distributed under the terms of the
//  MIT license. See the LICENSE file for details.
//

#import <CoreText/CoreText.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

/** MTFont wraps the inconvenient distinction between CTFont and CGFont as well
 as the data loaded from the math table.
 */
NS_ASSUME_NONNULL_BEGIN

@interface MTFont : NSObject

/** Configures an explicit filesystem directory containing <name>.otf and <name>.plist
    (bypassing mainBundle/bundleForClass lookup). */
+ (void)setFontDirectory:(nullable NSString *)directory;
+ (nullable NSString *)fontDirectory;

/** Directly loads an OpenType math font and metrics plist from explicit filesystem paths. */
- (nullable instancetype)initFontWithFilePath:(NSString *)fontPath
                                mathTablePath:(NSString *)mathTablePath
                                         size:(CGFloat)size;

/** Returns a copy of this font but with a different size. */
- (MTFont *) copyFontWithSize:(CGFloat) size;

/** The size of this font in points. */
@property (nonatomic, readonly) CGFloat fontSize;

@end

NS_ASSUME_NONNULL_END

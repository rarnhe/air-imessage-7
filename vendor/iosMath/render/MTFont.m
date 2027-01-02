//
//  MTFont.m
//  iosMath
//
//  Created by Kostub Deshmukh on 5/18/16.
//
//  This software may be modified and distributed under the terms of the
//  MIT license. See the LICENSE file for details.
//

#import "MTFont.h"
#import "MTFont+Internal.h"

@interface MTFont ()

@property (nonatomic, assign) CGFontRef defaultCGFont;
@property (nonatomic, assign) CTFontRef ctFont;
@property (nonatomic, strong) MTFontMathTable* mathTable;
@property (nonatomic, strong) NSDictionary* rawMathTable;

@end

@implementation MTFont

static NSString *gMTFontDirectory = nil;

+ (void)setFontDirectory:(nullable NSString *)directory
{
    @synchronized (self) {
        gMTFontDirectory = [directory copy];
    }
}

+ (nullable NSString *)fontDirectory
{
    @synchronized (self) {
        return gMTFontDirectory;
    }
}

- (nullable instancetype)initFontWithFilePath:(NSString *)fontPath
                                mathTablePath:(NSString *)mathTablePath
                                         size:(CGFloat)size
{
    self = [super init];
    if (self != nil) {
        // CTFontCreateWithName does not load the complete math font, it only has about half the glyphs of the full math font.
        // In particular it does not have the math italic characters which breaks our variable rendering.
        // So we first load a CGFont from the file and then convert it to a CTFont.
        if (fontPath.length == 0 || mathTablePath.length == 0) {
            return nil;
        }
        CGDataProviderRef fontDataProvider = CGDataProviderCreateWithFilename(fontPath.UTF8String);
        if (!fontDataProvider) { return nil; }
        _defaultCGFont = CGFontCreateWithDataProvider(fontDataProvider);
        CFRelease(fontDataProvider);
        if (!_defaultCGFont) { return nil; }

        _ctFont = CTFontCreateWithGraphicsFont(self.defaultCGFont, size, nil, nil);
        if (!_ctFont) { return nil; }

        NSDictionary* dict = [NSDictionary dictionaryWithContentsOfFile:mathTablePath];
        if (![dict isKindOfClass:[NSDictionary class]]) { return nil; }
        self.rawMathTable = dict;
        self.mathTable = [[MTFontMathTable alloc] initWithFont:self mathTable:_rawMathTable];
        if (!self.mathTable) { return nil; }
    }
    return self;
}

- (instancetype)initFontWithName:(NSString *)name size:(CGFloat)size
{
    NSString *fontDir = [MTFont fontDirectory];
    NSString *fontPath = nil;
    NSString *mathTablePlist = nil;
    if (fontDir.length > 0) {
        fontPath = [fontDir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"otf"]];
        mathTablePlist = [fontDir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"plist"]];
    } else {
        NSBundle* bundle = [MTFont fontBundle];
        fontPath = [bundle pathForResource:name ofType:@"otf" inDirectory:@"fonts"];
        mathTablePlist = [bundle pathForResource:name ofType:@"plist" inDirectory:@"fonts"];
    }
    return [self initFontWithFilePath:fontPath mathTablePath:mathTablePlist size:size];
}

- (void)setDefaultCGFont:(CGFontRef)defaultCGFont
{
    if (_defaultCGFont != nil) {
        CFRelease(_defaultCGFont);
    }
    if (defaultCGFont != nil) {
        CFRetain(defaultCGFont);
    }
    _defaultCGFont = defaultCGFont;
}

- (void)setCtFont:(CTFontRef)ctFont {
    if (_ctFont != nil) {
        CFRelease(_ctFont);
    }
    if (ctFont != nil) {
        CFRetain(ctFont);
    }
    _ctFont = ctFont;
}

+ (NSBundle*) fontBundle
{
    // SwiftPM exposes processed resources via the generated module bundle.
#if SWIFT_PACKAGE
    return SWIFTPM_MODULE_BUNDLE;
#else
    // For Xcode builds: fonts are added directly to the app/test bundle.
    return [NSBundle bundleForClass:[self class]];
#endif
}

- (MTFont *)copyFontWithSize:(CGFloat)size
{
    MTFont* copyFont = [[[self class] alloc] init];
    copyFont.defaultCGFont = self.defaultCGFont;
    CTFontRef newCtFont = CTFontCreateWithGraphicsFont(self.defaultCGFont, size, nil, nil);
    copyFont.ctFont = newCtFont;
    copyFont.rawMathTable = self.rawMathTable;
    copyFont.mathTable = [[MTFontMathTable alloc] initWithFont:copyFont mathTable:copyFont.rawMathTable];
    CFRelease(newCtFont);
    return copyFont;
}

-(NSString*) getGlyphName:(CGGlyph) glyph
{
    NSString* name = CFBridgingRelease(CGFontCopyGlyphNameForGlyph(self.defaultCGFont, glyph));
    return name;
}

- (CGGlyph)getGlyphWithName:(NSString *)glyphName
{
    return CGFontGetGlyphWithGlyphName(self.defaultCGFont, (__bridge CFStringRef) glyphName);
}

- (CGFloat)fontSize
{
    return CTFontGetSize(self.ctFont);
}

- (void)dealloc
{
    self.defaultCGFont=nil;
    self.ctFont=nil;
}
@end

include ../manifest.mk
TARGET := iphone:clang:$(SDK_VERSION):$(MIN_IOS)
ARCHS := $(APP_ARCHS)

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = $(TWEAK_ID)
$(TWEAK_ID)_FILES = \
	message_core.c \
	MessageHook.m \
	IconHook.m \
	TypingIndicator.m \
	../richtext/air_markdown_core.c \
	../richtext/air_math_layout_core.c \
	../richtext/AirMarkdownParser.m \
	../richtext/AirMathAttachment.m \
	../richtext/AirMathDrawing.m \
	../richtext/AirMathRenderer.m \
	../richtext/AirRichTextCache.m \
	../richtext/AirRichTextRenderer.m \
	../richtext/AirTextKitHooks.m \
	../../vendor/md4c/md4c.c \
	../../vendor/md4c/entity.c \
	../../vendor/iosMath/lib/MTMathAtomFactory.m \
	../../vendor/iosMath/lib/MTMathList.m \
	../../vendor/iosMath/lib/MTMathListBuilder.m \
	../../vendor/iosMath/lib/MTUnicode.m \
	../../vendor/iosMath/render/MTFont.m \
	../../vendor/iosMath/render/MTFontManager.m \
	../../vendor/iosMath/render/MTMathListDisplay.m \
	../../vendor/iosMath/render/UIColor+HexString.m \
	../../vendor/iosMath/render/internal/MTFontMathTable.m \
	../../vendor/iosMath/render/internal/MTTypesetter.m
$(TWEAK_ID)_FRAMEWORKS = Foundation UIKit CoreGraphics CoreText QuartzCore
$(TWEAK_ID)_CFLAGS = -fobjc-arc -fobjc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations -I../richtext -I../../vendor/md4c -I../../vendor/iosMath -I../../vendor/iosMath/lib -I../../vendor/iosMath/render -I../../vendor/iosMath/render/internal
$(TWEAK_ID)_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

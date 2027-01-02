include ../manifest.mk
TARGET := iphone:clang:$(SDK_VERSION):$(MIN_IOS)
ARCHS := $(APP_ARCHS)

include $(THEOS)/makefiles/common.mk

TOOL_NAME = $(DAEMON_NAME)
$(DAEMON_NAME)_FILES = main.m
$(DAEMON_NAME)_FRAMEWORKS = Foundation JavaScriptCore ImageIO CoreGraphics MobileCoreServices
$(DAEMON_NAME)_CFLAGS = -I. -fno-exceptions -Wno-expansion-to-defined -Wno-deprecated-declarations
$(DAEMON_NAME)_OBJCFLAGS = -fobjc-arc -fno-objc-exceptions -fno-threadsafe-statics
$(DAEMON_NAME)_CODESIGN_FLAGS = -Sentitlements.plist
$(DAEMON_NAME)_INSTALL_PATH = /usr/local/bin

include $(THEOS_MAKE_PATH)/tool.mk

ifeq ($(AIRIMESSAGE7_IN_SANDBOX),1)
include manifest.mk
TARGET := iphone:clang:$(SDK_VERSION):$(MIN_IOS)
ARCHS := $(APP_ARCHS)
FINALPACKAGE := 1
PACKAGE_VERSION := $(APP_VERSION)

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = $(APP_NAME)
$(APP_NAME)_FILES = main.m
$(APP_NAME)_FRAMEWORKS = Foundation
$(APP_NAME)_CFLAGS = -fobjc-arc -fobjc-exceptions -fno-exceptions -fno-threadsafe-statics -Wno-expansion-to-defined -Wno-deprecated-declarations

SUBPROJECTS += daemon imessage

include $(THEOS_MAKE_PATH)/application.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

after-stage::
	mkdir -p "$(THEOS_STAGING_DIR)/Library/LaunchDaemons"
	cp -f "$(THEOS_PROJECT_DIR)/$(DAEMON_LABEL).plist" "$(THEOS_STAGING_DIR)/Library/LaunchDaemons/$(DAEMON_LABEL).plist"
	chmod 0644 "$(THEOS_STAGING_DIR)/Library/LaunchDaemons/$(DAEMON_LABEL).plist"
else
.PHONY: all package stage clean

all package stage:
	@bash "$(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../scripts/build.sh)"

clean:
	@rm -rf /tmp/airimessage7-build /tmp/imagent-build "$(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../dist)"
endif

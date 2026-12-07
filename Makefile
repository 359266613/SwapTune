DEBUG = 0
FINALPACKAGE = 1

# Share the SDK and deployment targets with the PreferenceBundle.
include AxsSwapTuneBuild.mk
include $(THEOS)/makefiles/common.mk

TOOL_NAME = swaptune
swaptune_FILES = Sources/Tool/AxsSwapTuneMain.m $(wildcard Sources/ST*.m)
swaptune_CFLAGS = -fobjc-arc -I./Sources
swaptune_FRAMEWORKS = Foundation
swaptune_CODESIGN_FLAGS = -S$(THEOS_PROJECT_DIR)/AxsSwapTuneTool.entitlements
swaptune_INSTALL_PATH = /usr/bin

include $(THEOS_MAKE_PATH)/tool.mk

SUBPROJECTS += AxsSwapTunePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk

# dpkg refuses 644 maintainer scripts. Windows checkouts record them without
# the execute bit, so set it on both the source and the staged control copy.
before-package::
	@chmod 755 "$(THEOS_PROJECT_DIR)/layout/DEBIAN/postinst" "$(THEOS_PROJECT_DIR)/layout/DEBIAN/prerm" 2>/dev/null || true
	@chmod 755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst" "$(THEOS_STAGING_DIR)/DEBIAN/prerm" 2>/dev/null || true

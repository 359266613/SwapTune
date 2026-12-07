DEBUG = 0
FINALPACKAGE = 1

# Share the SDK and deployment targets with the PreferenceBundle.
include AxsSwapTuneBuild.mk
include $(THEOS)/makefiles/common.mk

TOOL_NAME = swaptune
swaptune_FILES = Sources/Tool/AxsSwapTuneMain.c
swaptune_CFLAGS = -I./Sources
swaptune_INSTALL_PATH = /usr/bin

include $(THEOS_MAKE_PATH)/tool.mk

SUBPROJECTS += AxsSwapTunePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk

#include ../AxsSwapTuneBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsSwapTunePrefs
AxsSwapTunePrefs_FILES = $(wildcard *.m)
AxsSwapTunePrefs_CFLAGS = -fobjc-arc -I../Sources
AxsSwapTunePrefs_FRAMEWORKS = UIKit Foundation
AxsSwapTunePrefs_PRIVATE_FRAMEWORKS = Preferences
AxsSwapTunePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

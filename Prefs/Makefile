ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MiniStagePrefs

MiniStagePrefs_FILES = MWRootListController.m MWAppPickerController.m
MiniStagePrefs_FRAMEWORKS = UIKit
MiniStagePrefs_INSTALL_PATH = /Library/PreferenceBundles
MiniStagePrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-arc-performSelector-leaks
MiniStagePrefs_LDFLAGS += -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk

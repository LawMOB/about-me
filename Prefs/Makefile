ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MilkyWayRebornPrefs

MilkyWayRebornPrefs_FILES = MWRootListController.m MWAppPickerController.m
MilkyWayRebornPrefs_FRAMEWORKS = UIKit
MilkyWayRebornPrefs_PRIVATE_FRAMEWORKS = Preferences
MilkyWayRebornPrefs_INSTALL_PATH = /Library/PreferenceBundles
MilkyWayRebornPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/bundle.mk

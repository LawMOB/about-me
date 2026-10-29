ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MilkyWayMacOS

MilkyWayMacOS_FILES = Tweak.x MWBackgrounderManager.m MWSceneHelper.m MWPassthroughWindow.m MWWindowView.m MWThemeManager.m MWDock.m MWPrefs.m MWSidebar.m
MilkyWayMacOS_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
MilkyWayMacOS_FRAMEWORKS = UIKit CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk

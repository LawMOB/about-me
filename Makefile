ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MilkyWayMacOS

MilkyWayMacOS_FILES = Tweak.x MWBackgrounderManager.m MWSceneHelper.m MWPassthroughWindow.m MWWindowView.m MWThemeManager.m MWDock.m
MilkyWayMacOS_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
MilkyWayMacOS_FRAMEWORKS = UIKit CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

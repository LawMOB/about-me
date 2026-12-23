ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MiniStage MiniStageYouTube

MiniStage_FILES = Tweak.x MWBackgrounderManager.m MWSceneHelper.m MWSceneGeometry.m MWPassthroughWindow.m MWWindowView.m MWThemeManager.m MWDock.m MWPrefs.m MWSidebar.m
MiniStage_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-arc-performSelector-leaks
MiniStage_FRAMEWORKS = UIKit CoreGraphics QuartzCore

MiniStageYouTube_FILES = MiniStageYouTube.x
MiniStageYouTube_CFLAGS = -fobjc-arc
MiniStageYouTube_FRAMEWORKS = UIKit

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += Prefs
include $(THEOS_MAKE_PATH)/aggregate.mk

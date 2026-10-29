ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MilkyWayMacOS

MilkyWayMacOS_FILES = $(wildcard *.x *.xm *.m *.mm)
MilkyWayMacOS_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
MilkyWayMacOS_FRAMEWORKS = UIKit CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

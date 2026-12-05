# Needs a recent Theos with rootless support (Dopamine = rootless).
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = Spotify

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SpotifyCarPlayProbe
SpotifyCarPlayProbe_FILES = Tweak.x
# Diagnostic only; no OS-version spoofing in this source.
SpotifyCarPlayProbe_CFLAGS = -fobjc-arc
SpotifyCarPlayProbe_FRAMEWORKS = UIKit CarPlay

include $(THEOS_MAKE_PATH)/tweak.mk

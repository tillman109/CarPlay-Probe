# Needs a recent Theos with rootless support (Dopamine = rootless).
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = Spotify

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SpotifyCarPlayProbe
SpotifyCarPlayProbe_FILES = Tweak.x
# Default = probe only. Build with `make SPOOF=1` to also spoof iOS 26.x for Spotify's own code.
SpotifyCarPlayProbe_CFLAGS = -fobjc-arc -DSPOOF=$(or $(SPOOF),0)
SpotifyCarPlayProbe_FRAMEWORKS = UIKit CarPlay

include $(THEOS_MAKE_PATH)/tweak.mk

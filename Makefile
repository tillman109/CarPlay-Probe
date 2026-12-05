# Build using the RootHide fork of Theos for Dopamine RootHide.
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide
INSTALL_TARGET_PROCESSES = Spotify

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SpotifyCarPlayProbe SpotifyCarPlayRendererProbe
SpotifyCarPlayProbe_FILES = Tweak.x
# Diagnostic only; no OS-version spoofing in this source.
SpotifyCarPlayProbe_CFLAGS = -fobjc-arc
SpotifyCarPlayProbe_FRAMEWORKS = UIKit CarPlay

SpotifyCarPlayRendererProbe_FILES = RendererProbe.m
SpotifyCarPlayRendererProbe_CFLAGS = -fobjc-arc
SpotifyCarPlayRendererProbe_FRAMEWORKS = Foundation UIKit QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

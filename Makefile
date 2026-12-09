export ARCHS = arm64 arm64e
export TARGET = iphone:clang:14.0:14.0
export PACKAGE_VERSION = 1.0.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GuanghuanPiP
GuanghuanPiP_FILES = Tweak.xm
GuanghuanPiP_FRAMEWORKS = UIKit AVFoundation AVKit
GuanghuanPiP_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 LNVideo"
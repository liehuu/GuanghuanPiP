export ARCHS = arm64e
export TARGET = iphone:clang:14.0:14.0
export PACKAGE_VERSION = 1.0.1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GuanghuanPiP
GuanghuanPiP_FILES = Tweak.xm
GuanghuanPiP_FRAMEWORKS = UIKit AVFoundation AVKit
GuanghuanPiP_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk

# ★★★ 1.0.4 修「装了但 dylib 没加载」的一个可疑点：
#   Theos 在 stage 阶段会把根目录的 <Tweak>.plist **转成 binary plist**。
#   而 CydiaSubstrate / ellekit 的 filter plist 解析器是 openstep 文本格式
#   （`{ Filter = { ... }; }`），读 binary 会静默失配 → 注入判定不通过。
#   → 在 stage 之后、打包之前，用根目录的 openstep 原件覆盖回去。
#   注意顺序：stage 先跑（Theos 会转 binary），after-stage 后跑（我们还原）。
after-stage::
	cp -f GuanghuanPiP.plist \
	      .theos/_/Library/MobileSubstrate/DynamicLibraries/GuanghuanPiP.plist
	chmod 644 .theos/_/Library/MobileSubstrate/DynamicLibraries/GuanghuanPiP.plist
	@echo "after-stage: filter plist restored to openstep"
	head -c 40 .theos/_/Library/MobileSubstrate/DynamicLibraries/GuanghuanPiP.plist; echo

after-install::
	install.exec "killall -9 LNVideo"
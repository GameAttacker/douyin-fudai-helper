# 抖音福袋助手 V2 —— 状态机引擎 + 原版 UI(独立包名,可与原版共存测试)
#
# 无根方案构建:
#   make clean package THEOS_PACKAGE_SCHEME=rootless
# 传统有根方案构建:
#   make clean package
#
# 目标进程:抖音 40.2.0/40.7.0 (com.ss.iphone.ugc.Aweme), 主二进制 AwemeCore.framework
# 部署目标降到 iOS 14:插件用到的 cornerCurve/SF Symbols/windowScene 均为 iOS 13+ API,
# 原 15.0 会让 dylib 的 minos=15,在 iOS 14 设备上被 dyld 拒绝加载(表现为插件不生效/闪退)。
TARGET = iphone:clang:latest:14.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FudaiHelperV2

FudaiHelperV2_FILES = src/Tweak.x \
                    src/FudaiConfig.m \
                    src/FudaiScan.m \
                    src/FudaiScan+V2.m \
                    src/FudaiProbe.m \
                    src/FudaiEngine.m \
                    src/FudaiUI.m \
                    src/FudaiPanel.m

FUDAI_VERSION := $(shell grep '^Version:' control | awk '{print $$2}')
FUDAI_BUILD_TIME := $(shell TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M')

FudaiHelperV2_CFLAGS = -fobjc-arc -Isrc -Wno-deprecated-declarations \
    -DFUDAI_VERSION='"$(FUDAI_VERSION)"' \
    -DFUDAI_BUILD_TIME='"$(FUDAI_BUILD_TIME)"'

FudaiHelperV2_FRAMEWORKS = UIKit Foundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

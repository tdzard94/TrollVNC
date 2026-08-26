export PACKAGE_VERSION := 2.5
#export THEOS_PACKAGE_SCHEME = roothide

ifeq ($(THEOS_DEVICE_SIMULATOR),1)
ARCHS := arm64 x86_64
TARGET := simulator:clang:latest:15.0
iPHONE_SIMULATOR_ROOT := $(shell devkit/sim-root.sh)
else
# Only arm64 - static libs don't have arm64e slices
ARCHS := arm64
ifeq ($(THEOS_PACKAGE_SCHEME),)
TARGET := iphone:clang:15.6:14.0
else
TARGET := iphone:clang:15.6:15.0
endif
endif

THEOS_DEVICE_IP = 127.0.0.1
THEOS_DEVICE_PORT=2222

GO_EASY_ON_ME := 1

include $(THEOS)/makefiles/common.mk

TOOL_NAME += trollvncserver
TOOL_NAME += trollvnc

trollvncserver_USE_MODULES := 0

trollvncserver_FILES += src/trollvncserver.mm
trollvncserver_FILES += src/BulletinManager.mm
trollvncserver_FILES += src/ClipboardManager.mm
trollvncserver_FILES += src/ScreenCapturer.mm
trollvncserver_FILES += src/STHIDEventGenerator.mm
trollvncserver_FILES += src/OhMyJetsam.mm

# OpenCV template matching (device only — libopencv2.a has no simulator slices)
ifeq ($(THEOS_DEVICE_SIMULATOR),)
trollvncserver_FILES += src/SFImageMatcher.mm
trollvncserver_CFLAGS += -DTV_HAVE_OPENCV=1 -I$(THEOS)/include/opencv2
trollvncserver_LDFLAGS += -L$(THEOS)/vendor/lib -lopencv2
# libopencv2.a references Swift force-load anchor symbols; link the real
# swiftCompatibility libs from the active toolchain to satisfy them.
SWIFT_COMPAT_DIR := $(shell xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos
trollvncserver_LDFLAGS += -L$(SWIFT_COMPAT_DIR) -lswiftCompatibility50 -lswiftCompatibility51 -lswiftCompatibilityDynamicReplacements
endif

trollvncserver_CFLAGS += -fobjc-arc
trollvncserver_CFLAGS += -Wno-unknown-warning-option
trollvncserver_CFLAGS += -Wno-unused-but-set-variable
ifeq ($(THEOS_DEVICE_SIMULATOR),)
trollvncserver_CFLAGS += -march=armv8-a+crc
endif
trollvncserver_CCFLAGS += -std=c++20

trollvncserver_CFLAGS += -DPACKAGE_VERSION=\"$(PACKAGE_VERSION)\"
ifeq ($(THEOS_PACKAGE_SCHEME),)
trollvncserver_CFLAGS += -DTHEOS_PACKAGE_SCHEME=\"legacy\"
else
trollvncserver_CFLAGS += -DTHEOS_PACKAGE_SCHEME=\"$(THEOS_PACKAGE_SCHEME)\"
endif

ifeq ($(THEBOOTSTRAP),1)
trollvncserver_CFLAGS += -DTHEBOOTSTRAP=1
endif

trollvncserver_CFLAGS += -Iinclude-spi
ifeq ($(THEOS_DEVICE_SIMULATOR),1)
trollvncserver_CFLAGS += -Iinclude-simulator
trollvncserver_LDFLAGS += -Llib-simulator
trollvncserver_LDFLAGS += -FPrivateFrameworks
else
trollvncserver_CFLAGS += -Iinclude
trollvncserver_LDFLAGS += -Llib
endif

ifeq ($(THEOS_DEVICE_SIMULATOR),1)
trollvncserver_LIBRARIES += vncserver
trollvncserver_LIBRARIES += z
else
trollvncserver_LIBRARIES += crypto
trollvncserver_LIBRARIES += lzo2
trollvncserver_LIBRARIES += turbojpeg
trollvncserver_LIBRARIES += png16
trollvncserver_LIBRARIES += sasl2
trollvncserver_LIBRARIES += ssl
trollvncserver_LIBRARIES += vncserver
trollvncserver_LIBRARIES += z
endif

trollvncserver_FRAMEWORKS += Accelerate
trollvncserver_FRAMEWORKS += CoreGraphics
trollvncserver_FRAMEWORKS += CoreMedia
trollvncserver_FRAMEWORKS += CoreVideo
trollvncserver_FRAMEWORKS += Foundation
trollvncserver_FRAMEWORKS += ImageIO
trollvncserver_FRAMEWORKS += IOKit
trollvncserver_FRAMEWORKS += IOSurface
trollvncserver_FRAMEWORKS += MobileCoreServices
trollvncserver_FRAMEWORKS += QuartzCore
trollvncserver_FRAMEWORKS += UIKit
trollvncserver_FRAMEWORKS += UserNotifications
trollvncserver_FRAMEWORKS += Vision

trollvncserver_PRIVATE_FRAMEWORKS += FrontBoardServices

ifeq ($(THEOS_DEVICE_SIMULATOR),)
trollvncserver_PRIVATE_FRAMEWORKS += Preferences
endif

ifeq ($(THEOS_DEVICE_SIMULATOR),1)
trollvncserver_CODESIGN_FLAGS += -f -s - --entitlements src/trollvncserver-simulator.entitlements
else
trollvncserver_CODESIGN_FLAGS += -Ssrc/trollvncserver.entitlements
endif

# ==================== trollvnc (CLI automation tool) ====================

trollvnc_USE_MODULES := 0

trollvnc_FILES += src/trollvnc.mm
trollvnc_FILES += src/ScreenCapturer.mm
trollvnc_FILES += src/STHIDEventGenerator.mm
trollvnc_FILES += src/UnixSocketServer.mm

trollvnc_CFLAGS += -fobjc-arc
trollvnc_CFLAGS += -Wno-unknown-warning-option
trollvnc_CFLAGS += -Wno-unused-but-set-variable
ifeq ($(THEOS_DEVICE_SIMULATOR),)
trollvnc_CFLAGS += -march=armv8-a+crc
endif
trollvnc_CCFLAGS += -std=c++20

trollvnc_CFLAGS += -DPACKAGE_VERSION=\"$(PACKAGE_VERSION)\"

trollvnc_CFLAGS += -Iinclude-spi
ifeq ($(THEOS_DEVICE_SIMULATOR),1)
trollvnc_CFLAGS += -Iinclude-simulator
else
trollvnc_CFLAGS += -Iinclude
endif

trollvnc_FRAMEWORKS += Accelerate
trollvnc_FRAMEWORKS += CoreGraphics
trollvnc_FRAMEWORKS += CoreMedia
trollvnc_FRAMEWORKS += CoreVideo
trollvnc_FRAMEWORKS += Foundation
trollvnc_FRAMEWORKS += ImageIO
trollvnc_FRAMEWORKS += IOKit
trollvnc_FRAMEWORKS += IOSurface
trollvnc_FRAMEWORKS += MobileCoreServices
trollvnc_FRAMEWORKS += QuartzCore
trollvnc_FRAMEWORKS += UIKit
trollvnc_FRAMEWORKS += Vision

trollvnc_PRIVATE_FRAMEWORKS += FrontBoardServices
trollvnc_PRIVATE_FRAMEWORKS += SpringBoardServices

ifeq ($(THEOS_DEVICE_SIMULATOR),1)
trollvnc_CODESIGN_FLAGS += -f -s - --entitlements src/trollvncserver-simulator.entitlements
else
trollvnc_CODESIGN_FLAGS += -Ssrc/trollvncserver.entitlements
endif

# ==================== trollvncmanager (bootstrap only) ====================

ifeq ($(THEBOOTSTRAP),1)
TOOL_NAME += trollvncmanager

trollvncmanager_FILES += src/trollvncmanager.mm
trollvncmanager_FILES += src/TRWatchDog.mm
trollvncmanager_FILES += src/TaskProcess+ObjC.swift
trollvncmanager_FILES += src/OhMyJetsam.mm

trollvncmanager_CFLAGS += -fobjc-arc
trollvncmanager_CFLAGS += -Iinclude-spi

trollvncmanager_SWIFTFLAGS += -disable-implicit-string-processing-module-import

trollvncmanager_FRAMEWORKS += Foundation
trollvncmanager_CODESIGN_FLAGS += -Ssrc/trollvncmanager.entitlements
endif

include $(THEOS_MAKE_PATH)/tool.mk

# Removed PreferenceBundles - settings are now in ShadowHelpers
# SUBPROJECTS += prefs/TrollVNCPrefs

ifeq ($(THEBOOTSTRAP),1)
SUBPROJECTS += app/TrollVNC
endif

include $(THEOS_MAKE_PATH)/aggregate.mk

export THEOS_PACKAGE_SCHEME
export THEOS_STAGING_DIR
before-package::
	@devkit/before-package.sh

export THEOS_STAGING_DIR
after-package::
	@devkit/after-package.sh

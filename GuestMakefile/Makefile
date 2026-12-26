ifneq ($(filter install,$(MAKECMDGOALS)),)
# Guest installation means populating RootFS, never Theos package/device install.
# Dispatch before including Theos so its double-colon install hooks cannot run.
# Delegate any other goals together, once, and finish them before packing (-j too).
LC32_GUEST_PREINSTALL_GOALS := $(filter-out install,$(MAKECMDGOALS))
.PHONY: install $(LC32_GUEST_PREINSTALL_GOALS)
install: $(LC32_GUEST_PREINSTALL_GOALS)
	./pack-ramdisk.sh

ifneq ($(strip $(LC32_GUEST_PREINSTALL_GOALS)),)
.PHONY: lc32-before-pack-ramdisk
$(LC32_GUEST_PREINSTALL_GOALS): lc32-before-pack-ramdisk
lc32-before-pack-ramdisk:
	+$(MAKE) -f "$(firstword $(MAKEFILE_LIST))" $(LC32_GUEST_PREINSTALL_GOALS)
endif
else

ARCHS := armv7s
TARGET := iphone:clang:16.5:10.3
FINALPACKAGE = 1
STRIP = 0
# Theos otherwise pairs STRIP=0 with -O0. Preserve symbols without shipping
# every guest shim and forwarding path as an unoptimized debug build.
OPTFLAG = -O2
.DEFAULT_GOAL := all
GO_EASY_ON_ME = 1
# High-volume Objective-C send tracing is compiled out unless explicitly enabled.
LC32_OBJC_TRACE ?= 0
LC32_UIKIT_COMPATIBILITY ?= 1

# Theos normally serializes product targets and only parallelizes source files
# within one framework.  Let the top-level guest build fan independent
# frameworks out through GNU Make's shared jobserver; instance submakes retain
# Theos's normal phase ordering.
ifeq ($(THEOS_CURRENT_INSTANCE),)
_THEOS_MAKE_PARALLEL := yes
endif

include guest-sdk.mk

MANUAL_FRAMEWORKS_ROOT := ../GuestFrameworks
GENERATED_FRAMEWORKS_ROOT := $(MANUAL_FRAMEWORKS_ROOT)/.generated
GENERATED_FRAMEWORKS_STAMP := $(GENERATED_FRAMEWORKS_ROOT)/.complete

ifeq ($(strip $(MAKECMDGOALS)),)
LC32_REQUIRE_GENERATED_FRAMEWORKS := 1
else ifneq ($(strip $(filter-out clean generate-shims sdk libiconv mbedtls libxpc,$(MAKECMDGOALS))),)
LC32_REQUIRE_GENERATED_FRAMEWORKS := 1
endif

ifeq ($(LC32_REQUIRE_GENERATED_FRAMEWORKS),1)
ifeq ($(wildcard $(GENERATED_FRAMEWORKS_STAMP)),)
$(error Generated guest shims are missing; run gmake -C GuestMakefile generate-shims)
endif
endif

include ../module-cache.mk

ADDITIONAL_CFLAGS = \
  -DLC32_OBJC_TRACE=$(LC32_OBJC_TRACE) \
  -I$(abspath ../include) \
  -I$(MANUAL_FRAMEWORKS_ROOT) \
  -Wno-deprecated-module-dot-map \
  -F$(ISYSROOT)/System/Library/Frameworks/AVFoundation.framework/Frameworks
ADDITIONAL_LDFLAGS = -fno-autolink -F$(THEOS_OBJ_DIR) $(LC32_GUEST_LINKER_FLAGS)
include $(THEOS)/makefiles/common.mk

LC32_LIBICONV_COMMIT := 6bcfda8c4720659e855c04ce72a8335fb4a67b0b
LC32_LIBICONV_ARCHIVE ?= \
  $(LC32_GUEST_SDK_REPO_ROOT)/tmp/libiconv-$(LC32_LIBICONV_COMMIT).tar.gz
LC32_LIBICONV_URL ?= \
  https://github.com/apple-oss-distributions/libiconv/archive/$(LC32_LIBICONV_COMMIT).tar.gz
LC32_LIBICONV_SHA256 ?= \
  22adfd2a93219669384a0cf603a6a738118015bf2e8d7fb09796ff8eafb192e6
LC32_LIBICONV_OUTPUT := \
  $(THEOS_OBJ_DIR)/$(if $(THEOS_CURRENT_ARCH),,$(firstword $(ARCHS))/)libiconv.2.dylib
LC32_LIBICONV_CHARSET_ALIAS := $(dir $(LC32_LIBICONV_OUTPUT))charset.alias
LC32_LIBICONV_LICENSE := $(dir $(LC32_LIBICONV_OUTPUT))libiconv.LICENSE
LC32_LIBICONV_PRODUCTS := $(LC32_LIBICONV_OUTPUT) \
  $(LC32_LIBICONV_CHARSET_ALIAS) $(LC32_LIBICONV_LICENSE)
LC32_LIBICONV_CONFIG := $(dir $(LC32_LIBICONV_OUTPUT)).libiconv-config

LC32_MBEDTLS_VERSION := 3.6.8
LC32_MBEDTLS_ARCHIVE ?= \
  $(LC32_GUEST_SDK_REPO_ROOT)/tmp/mbedtls-$(LC32_MBEDTLS_VERSION).tar.bz2
LC32_MBEDTLS_URL ?= \
  https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$(LC32_MBEDTLS_VERSION)/mbedtls-$(LC32_MBEDTLS_VERSION).tar.bz2
LC32_MBEDTLS_SHA256 ?= \
  bc54b818e87f49c0b3281dd85d24adaede0e63b4e822e3fbd49c005a38b9595b
LC32_MBEDTLS_OUTPUT := \
  $(THEOS_OBJ_DIR)/$(if $(THEOS_CURRENT_ARCH),,$(firstword $(ARCHS))/)libmbedtls_lc32.a
LC32_MBEDTLS_INCLUDE_DIR := $(dir $(LC32_MBEDTLS_OUTPUT))mbedtls-include
LC32_MBEDTLS_LICENSE := $(dir $(LC32_MBEDTLS_OUTPUT))mbedtls.LICENSE
LC32_MBEDTLS_PRODUCTS := $(LC32_MBEDTLS_OUTPUT) $(LC32_MBEDTLS_LICENSE)
LC32_MBEDTLS_CONFIG := $(dir $(LC32_MBEDTLS_OUTPUT)).mbedtls-config

LC32_LIBXPC_COMMIT := a6e5bb26db30cbdfb48c034e7f170bd69475cfa0
LC32_LIBXPC_ARCHIVE ?= \
  $(LC32_GUEST_SDK_REPO_ROOT)/tmp/nextbsd-userland-$(LC32_LIBXPC_COMMIT).tar.gz
LC32_LIBXPC_URL ?= \
  https://github.com/NextBSD/nextbsd-userland/archive/$(LC32_LIBXPC_COMMIT).tar.gz
LC32_LIBXPC_SHA256 ?=
LC32_LIBXPC_OUTPUT := \
  $(THEOS_OBJ_DIR)/$(if $(THEOS_CURRENT_ARCH),,$(firstword $(ARCHS))/)libxpc.dylib
LC32_LIBXPC_LICENSE := $(dir $(LC32_LIBXPC_OUTPUT))libxpc.LICENSE
LC32_LIBXPC_PRODUCTS := $(LC32_LIBXPC_OUTPUT) $(LC32_LIBXPC_LICENSE)
LC32_LIBXPC_CONFIG := $(dir $(LC32_LIBXPC_OUTPUT)).libxpc-config

# THEOS_INSTANCE_NAME is not referenced by the SDK modules. Excluding it from
# their context hash lets every guest framework share the same MRC/ARC PCMs.
LC32_SHARE_GUEST_MODULE_CACHE ?= 1
ifeq ($(LC32_SHARE_GUEST_MODULE_CACHE),1)
MODULESFLAGS += -fmodules-ignore-macro=THEOS_INSTANCE_NAME
endif

BOOTSTRAP_FRAMEWORKS := LC32 AudioToolbox CoreFoundation CoreGraphics CoreText CFNetwork Foundation
manual_framework_dirs = $(patsubst %/,%,$(wildcard $(MANUAL_FRAMEWORKS_ROOT)/*/))
generated_framework_dirs = $(patsubst %/,%,$(wildcard $(GENERATED_FRAMEWORKS_ROOT)/*/))
MANUAL_FRAMEWORKS := $(notdir $(call manual_framework_dirs))
GENERATED_FRAMEWORKS := $(notdir $(call generated_framework_dirs))
GUEST_FRAMEWORKS := $(sort $(MANUAL_FRAMEWORKS) $(GENERATED_FRAMEWORKS))
FRAMEWORK_NAME = $(BOOTSTRAP_FRAMEWORKS) $(filter-out $(BOOTSTRAP_FRAMEWORKS),$(GUEST_FRAMEWORKS))

framework_source_dirs = $(wildcard \
  $(MANUAL_FRAMEWORKS_ROOT)/$(1) \
  $(GENERATED_FRAMEWORKS_ROOT)/$(1))
framework_sources = $(shell find $(call framework_source_dirs,$(1)) \
  \( -iname \*.m -o -iname \*.s \))

# Common variables
$(THEOS_CURRENT_INSTANCE)_FILES = $(call framework_sources,$(THEOS_CURRENT_INSTANCE))
$(THEOS_CURRENT_INSTANCE)_INSTALL_PATH = /System/Library/Frameworks
$(THEOS_CURRENT_INSTANCE)_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0
ifneq ($(THEOS_CURRENT_INSTANCE),LC32)
$(THEOS_CURRENT_INSTANCE)_FRAMEWORKS = LC32
endif

# TODO: symlink instead
#AVFAudio_INSTALL_PATH = /System/Library/Frameworks/AVFoundation.framework/Frameworks
FileProvider_INSTALL_PATH = /System/Library/PrivateFrameworks

LC32_LIBRARIES = objc.A

Accelerate_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 4.0.0

AVFoundation_FRAMEWORKS = LC32 QuartzCore
AVFoundation_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureDevice.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureSession.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureDeviceInput.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureOutput.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureVideoDataOutput.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureStillImageOutput.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureMetadataOutput.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AVFoundation/AVCaptureVideoPreviewLayer.m, \
  $(call framework_sources,AVFoundation))
AVFoundation_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 2.0.0 \
  -Wl,-reexport_library,$(THEOS_OBJ_DIR)/AVFAudio.framework/AVFAudio

CoreFoundation_FRAMEWORKS = LC32
CoreFoundation_LDFLAGS = \
  -compatibility_version 478.23.0 \
  -current_version 478.23.0 -fno-autolink \
  -Wl,-reexport_library,$(ISYSROOT)/usr/lib/libobjc.A.tbd

Foundation_FRAMEWORKS = LC32
Foundation_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Foundation/NSThread.m, \
  $(call framework_sources,Foundation))
Foundation_LDFLAGS = \
  -compatibility_version 678.24.0 \
  -current_version 678.24.0 \
  -Wl,-reexport_library,$(THEOS_OBJ_DIR)/CoreFoundation.framework/CoreFoundation \
  -Wl,-reexport_library,$(THEOS_OBJ_DIR)/CFNetwork.framework/CFNetwork

AudioToolbox_FRAMEWORKS = LC32
AudioToolbox_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

AudioUnit_FRAMEWORKS = LC32 AudioToolbox
AudioUnit_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0 \
  -Wl,-reexport_library,$(THEOS_OBJ_DIR)/AudioToolbox.framework/AudioToolbox

CFNetwork_FRAMEWORKS = LC32
CFNetwork_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

CoreGraphics_FRAMEWORKS = LC32
CoreGraphics_LDFLAGS = \
  -compatibility_version 359.4.0 \
  -current_version 359.4.0

ImageIO_FRAMEWORKS = LC32 CoreFoundation
ImageIO_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 0

IOKit_FRAMEWORKS = LC32 CoreFoundation
IOKit_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 275.0.0 \
  -Wl,-install_name,/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit

CoreText_FRAMEWORKS = LC32
CoreText_LDFLAGS = \
  -compatibility_version 359.4.0 \
  -current_version 359.4.0

CoreVideo_FRAMEWORKS = LC32 CoreFoundation
CoreVideo_LDFLAGS = \
  -compatibility_version 1.2.0 \
  -current_version 1.5.0

OpenGLES_FRAMEWORKS = LC32
OpenGLES_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

QuartzCore_FRAMEWORKS = LC32 CoreGraphics
QuartzCore_LDFLAGS = \
  -compatibility_version 1.6.0 \
  -current_version 1.6.0

# UIKit needs ARC for weak properties
UIKit_CFLAGS = -fobjc-arc -DLC32_UIKIT_COMPATIBILITY=$(LC32_UIKIT_COMPATIBILITY)
UIKit_FRAMEWORKS = LC32
UIKit_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

# Publish host settings only after UIKit has built successfully. Preserve the
# header timestamp when unchanged so incremental host builds stay incremental.
after-UIKit-all::
	@set -e; \
	header="$(THEOS_PROJECT_DIR)/.theos/override.h"; \
	mkdir -p "$$(dirname "$$header")"; \
	contents=$$(printf '%s\n' '// Generated by the guest UIKit build. Do not edit.' \
		'#pragma once' '#undef LC32_UIKIT_COMPATIBILITY' \
		'#define LC32_UIKIT_COMPATIBILITY $(LC32_UIKIT_COMPATIBILITY)'); \
	if ! printf '%s\n' "$$contents" | cmp -s - "$$header"; then \
		printf '%s\n' "$$contents" > "$$header"; \
	fi

# Compatibility policy creators deliberately return NULL when unavailable.
Security_CFLAGS = -Wno-nonnull \
  -DMBEDTLS_CONFIG_FILE='"lc32_mbedtls_config.h"' \
  -I$(abspath $(MANUAL_FRAMEWORKS_ROOT)/Security) \
  -I$(LC32_MBEDTLS_INCLUDE_DIR)
Security_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0 \
  $(LC32_MBEDTLS_OUTPUT) \
  -Wl,-dead_strip \
  -Wl,-unexported_symbol,_mbedtls_* \
  -Wl,-unexported_symbol,_psa_*

# Forwarded GameKit properties are absent from class_copyMethodList captures.
# Missing bridges must not silently turn into guest-only synthesized storage.
GameKit_CFLAGS = -Xclang -disable-objc-default-synthesize-properties \
  -Werror=objc-property-implementation
GameKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/GameKit/GKSession.m \
  $(GENERATED_FRAMEWORKS_ROOT)/GameKit/GKPeerPickerController.m, \
  $(call framework_sources,GameKit))

# Legacy removed frameworks implemented as guest-only compatibility shims.
iAd_FRAMEWORKS = LC32 UIKit CoreGraphics Foundation
iAd_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/iAd/ADBannerView.m \
  $(GENERATED_FRAMEWORKS_ROOT)/iAd/ADInterstitialAd.m, \
  $(call framework_sources,iAd))

Twitter_FRAMEWORKS = LC32 UIKit Foundation
Twitter_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Twitter/TWTweetComposeViewController.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Twitter/TWRequest.m, \
  $(call framework_sources,Twitter))

# TCC-safe and removed legacy frameworks implemented as guest-only shims.
CoreBluetooth_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreBluetooth/CBManager.m \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreBluetooth/CBCentralManager.m \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreBluetooth/CBPeripheralManager.m, \
  $(call framework_sources,CoreBluetooth))

AssetsLibrary_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/AssetsLibrary/ALAssetsLibrary.m, \
  $(call framework_sources,AssetsLibrary))

EventKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/EventKit/EKEventStore.m, \
  $(call framework_sources,EventKit))

AddressBookUI_FRAMEWORKS = LC32 UIKit Foundation
AddressBookUI_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/AddressBookUI/ABPeoplePickerNavigationController.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AddressBookUI/ABPersonViewController.m \
  $(GENERATED_FRAMEWORKS_ROOT)/AddressBookUI/ABNewPersonViewController.m, \
  $(call framework_sources,AddressBookUI))

Social_FRAMEWORKS = LC32 UIKit Foundation
Social_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Social/SLComposeViewController.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Social/SLRequest.m, \
  $(call framework_sources,Social))

NewsstandKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/NewsstandKit/NKLibrary.m \
  $(GENERATED_FRAMEWORKS_ROOT)/NewsstandKit/NKIssue.m \
  $(GENERATED_FRAMEWORKS_ROOT)/NewsstandKit/NKAssetDownload.m, \
  $(call framework_sources,NewsstandKit))

ExternalAccessory_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/ExternalAccessory/EAAccessoryManager.m, \
  $(call framework_sources,ExternalAccessory))

VideoToolbox_FRAMEWORKS = LC32 CoreFoundation
VideoToolbox_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

MediaAccessibility_FRAMEWORKS = LC32 CoreFoundation
MediaAccessibility_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

MediaToolbox_FRAMEWORKS = LC32 CoreFoundation
MediaToolbox_LDFLAGS = \
  -compatibility_version 1.0.0 \
  -current_version 1.0.0

Contacts_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Contacts/CNContactStore.m, \
  $(call framework_sources,Contacts))

CoreMotion_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreMotion/CMPedometer.m \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreMotion/CMMotionActivityManager.m \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreMotion/CMStepCounter.m \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreMotion/CMAltimeter.m, \
  $(call framework_sources,CoreMotion))

MultipeerConnectivity_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/MultipeerConnectivity/MCNearbyServiceAdvertiser.m \
  $(GENERATED_FRAMEWORKS_ROOT)/MultipeerConnectivity/MCNearbyServiceBrowser.m \
  $(GENERATED_FRAMEWORKS_ROOT)/MultipeerConnectivity/MCAdvertiserAssistant.m, \
  $(call framework_sources,MultipeerConnectivity))

MediaPlayer_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/MediaPlayer/MPMediaLibrary.m \
  $(GENERATED_FRAMEWORKS_ROOT)/MediaPlayer/MPMediaQuery.m \
  $(GENERATED_FRAMEWORKS_ROOT)/MediaPlayer/MPMediaPickerController.m, \
  $(call framework_sources,MediaPlayer))

MessageUI_FRAMEWORKS = LC32 UIKit Foundation
MessageUI_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/MessageUI/MFMailComposeViewController.m \
  $(GENERATED_FRAMEWORKS_ROOT)/MessageUI/MFMessageComposeViewController.m, \
  $(call framework_sources,MessageUI))

CoreLocation_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/CoreLocation/CLLocationManager.m, \
  $(call framework_sources,CoreLocation))

Photos_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHPhotoLibrary.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHObject.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHCollection.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHAsset.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHAssetCollection.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHCollectionList.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHImageManager.m \
  $(GENERATED_FRAMEWORKS_ROOT)/Photos/PHCachingImageManager.m, \
  $(call framework_sources,Photos))

HomeKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/HomeKit/HMHomeManager.m, \
  $(call framework_sources,HomeKit))

HealthKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/HealthKit/HKHealthStore.m, \
  $(call framework_sources,HealthKit))

Speech_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Speech/SFSpeechRecognizer.m, \
  $(call framework_sources,Speech))

Intents_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Intents/INPreferences.m, \
  $(call framework_sources,Intents))

Accounts_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/Accounts/ACAccountStore.m, \
  $(call framework_sources,Accounts))

ReplayKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/ReplayKit/RPScreenRecorder.m, \
  $(call framework_sources,ReplayKit))

# These SDK headers require ARC for weak Objective-C properties.
MapKit_CFLAGS = -fobjc-arc
StoreKit_FRAMEWORKS = LC32 UIKit Foundation
StoreKit_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/StoreKit/SKStoreProductViewController.m, \
  $(call framework_sources,StoreKit))
StoreKit_CFLAGS = -fobjc-arc
../GuestFrameworks/StoreKit/SKRequest+LC32Delegate.m_CFLAGS = -fno-objc-arc
WatchKit_CFLAGS = -fobjc-arc
WebKit_CFLAGS = -fobjc-arc

# Advertising identifiers are intentionally unavailable on current iOS.
# Keep the old API usable without forwarding it to a host selector that has
# been removed from recent simulator runtimes.
AdSupport_FILES = $(filter-out \
  $(GENERATED_FRAMEWORKS_ROOT)/AdSupport/ASIdentifierManager.m, \
  $(call framework_sources,AdSupport))

.PHONY: generate-shims
generate-shims:
	./generate-shims.sh

.PHONY: libiconv lc32-libiconv-config-force
libiconv: $(LC32_LIBICONV_PRODUCTS)

$(LC32_LIBICONV_CONFIG): lc32-libiconv-config-force
	@set -e; \
	guest_linker=$$(xcrun --find ld); \
	mkdir -p "$(@D)"; \
	tmp="$@.$$$$"; \
	{ \
		printf '%s\n' "commit=$(LC32_LIBICONV_COMMIT)"; \
		printf '%s\n' "archive=$(LC32_LIBICONV_ARCHIVE)"; \
		printf '%s\n' "url=$(LC32_LIBICONV_URL)"; \
		printf '%s\n' "sha256=$(LC32_LIBICONV_SHA256)"; \
		printf '%s\n' "sdk=$(abspath $(ISYSROOT))"; \
		cksum "$$guest_linker" "$(LC32_GUEST_LINKER_WRAPPER)" "$(LC32_GUEST_THUMB_FIXUPS)"; \
	} > "$$tmp"; \
	if [ -f "$@" ] && cmp -s "$$tmp" "$@"; then \
		rm -f "$$tmp"; \
	else \
		mv -f "$$tmp" "$@"; \
	fi

$(LC32_LIBICONV_PRODUCTS) &: build-libiconv.sh guest-sdk.mk \
  $(LC32_GUEST_SDK_DEPENDENCY) $(LC32_LIBICONV_CONFIG)
	@LC32_GUEST_SDK="$(ISYSROOT)" \
	LC32_LIBICONV_COMMIT="$(LC32_LIBICONV_COMMIT)" \
	LC32_LIBICONV_ARCHIVE="$(LC32_LIBICONV_ARCHIVE)" \
	LC32_LIBICONV_URL="$(LC32_LIBICONV_URL)" \
	LC32_LIBICONV_SHA256="$(LC32_LIBICONV_SHA256)" \
	LC32_LIBICONV_OUTPUT="$(LC32_LIBICONV_OUTPUT)" \
	"$(CURDIR)/build-libiconv.sh"

.PHONY: mbedtls lc32-mbedtls-config-force
mbedtls: $(LC32_MBEDTLS_PRODUCTS)

$(LC32_MBEDTLS_CONFIG): lc32-mbedtls-config-force
	@set -e; \
	mkdir -p "$(@D)"; \
	tmp="$@.$$$$"; \
	{ \
		printf '%s\n' "version=$(LC32_MBEDTLS_VERSION)"; \
		printf '%s\n' "archive=$(LC32_MBEDTLS_ARCHIVE)"; \
		printf '%s\n' "url=$(LC32_MBEDTLS_URL)"; \
		printf '%s\n' "sha256=$(LC32_MBEDTLS_SHA256)"; \
		printf '%s\n' "sdk=$(abspath $(ISYSROOT))"; \
		cksum "$(CURDIR)/build-mbedtls.sh" \
			"$(abspath $(MANUAL_FRAMEWORKS_ROOT)/Security/lc32_mbedtls_config.h)"; \
	} > "$$tmp"; \
	if [ -f "$@" ] && cmp -s "$$tmp" "$@"; then \
		rm -f "$$tmp"; \
	else \
		mv -f "$$tmp" "$@"; \
	fi

$(LC32_MBEDTLS_PRODUCTS) &: build-mbedtls.sh guest-sdk.mk \
  $(MANUAL_FRAMEWORKS_ROOT)/Security/lc32_mbedtls_config.h \
  $(LC32_GUEST_SDK_DEPENDENCY) $(LC32_MBEDTLS_CONFIG)
	@LC32_GUEST_SDK="$(ISYSROOT)" \
	LC32_MBEDTLS_VERSION="$(LC32_MBEDTLS_VERSION)" \
	LC32_MBEDTLS_ARCHIVE="$(LC32_MBEDTLS_ARCHIVE)" \
	LC32_MBEDTLS_URL="$(LC32_MBEDTLS_URL)" \
	LC32_MBEDTLS_SHA256="$(LC32_MBEDTLS_SHA256)" \
	LC32_MBEDTLS_OUTPUT="$(LC32_MBEDTLS_OUTPUT)" \
	/bin/sh "$(CURDIR)/build-mbedtls.sh"

.PHONY: libxpc lc32-libxpc-config-force
libxpc: $(LC32_LIBXPC_PRODUCTS)

$(LC32_LIBXPC_CONFIG): lc32-libxpc-config-force
	@set -e; \
	mkdir -p "$(@D)"; \
	tmp="$@.$$$$"; \
	{ \
		printf '%s\n' "commit=$(LC32_LIBXPC_COMMIT)"; \
		printf '%s\n' "archive=$(LC32_LIBXPC_ARCHIVE)"; \
		printf '%s\n' "url=$(LC32_LIBXPC_URL)"; \
		printf '%s\n' "sha256=$(LC32_LIBXPC_SHA256)"; \
		printf '%s\n' "sdk=$(abspath $(ISYSROOT))"; \
		cksum "$(CURDIR)/build-libxpc.sh" \
			"$(abspath ../GuestLibraries/xpc/xpc_ios10_compat.m)" \
			"$(abspath ../GuestLibraries/xpc/compat/sys/sbuf.h)" \
			"$(abspath ../GuestLibraries/xpc/compat/kenv.h)" \
			"$(abspath ../GuestLibraries/xpc/compat/machine/atomic.h)" \
			"$(abspath ../GuestLibraries/xpc/compat/sys/endian.h)"; \
	} > "$$tmp"; \
	if [ -f "$@" ] && cmp -s "$$tmp" "$@"; then \
		rm -f "$$tmp"; \
	else \
		mv -f "$$tmp" "$@"; \
	fi

$(LC32_LIBXPC_PRODUCTS) &: build-libxpc.sh guest-sdk.mk \
  ../GuestLibraries/xpc/xpc_ios10_compat.m \
  ../GuestLibraries/xpc/compat/sys/sbuf.h \
  ../GuestLibraries/xpc/compat/kenv.h \
  ../GuestLibraries/xpc/compat/machine/atomic.h \
  ../GuestLibraries/xpc/compat/sys/endian.h \
  $(LC32_GUEST_SDK_DEPENDENCY) $(LC32_LIBXPC_CONFIG)
	@LC32_GUEST_SDK="$(ISYSROOT)" \
	LC32_LIBXPC_COMMIT="$(LC32_LIBXPC_COMMIT)" \
	LC32_LIBXPC_ARCHIVE="$(LC32_LIBXPC_ARCHIVE)" \
	LC32_LIBXPC_URL="$(LC32_LIBXPC_URL)" \
	LC32_LIBXPC_SHA256="$(LC32_LIBXPC_SHA256)" \
	LC32_LIBXPC_OUTPUT="$(LC32_LIBXPC_OUTPUT)" \
	/bin/sh "$(CURDIR)/build-libxpc.sh"

include $(THEOS_MAKE_PATH)/framework.mk
include guest-build-config.mk

# Theos can fan framework builds out from internal-all, and its convenience
# targets bypass before-all. Gate both paths so no compiler observes a partial
# or missing SDK, including when parallel building is explicitly enabled.
GUEST_FRAMEWORK_BUILD_TARGETS := $(FRAMEWORK_NAME:=.all.framework.variables)
before-all:: $(LC32_LIBICONV_PRODUCTS) $(LC32_MBEDTLS_PRODUCTS)
$(FRAMEWORK_NAME) $(GUEST_FRAMEWORK_BUILD_TARGETS): | $(_THEOS_BUILD_SESSION_FILE)
ifneq ($(strip $(LC32_GUEST_SDK_DEPENDENCY)),)
before-all:: $(LC32_GUEST_SDK_DEPENDENCY)
$(FRAMEWORK_NAME) $(GUEST_FRAMEWORK_BUILD_TARGETS): | $(LC32_GUEST_SDK_DEPENDENCY)
endif

# Preserve Theos's before/internal/after ordering at the top level while the
# framework prerequisites of internal-all run concurrently.  Every guest
# framework links LC32, and the additional guest-framework links below consume
# binaries produced by this same build, so encode those ordering constraints.
ifeq ($(THEOS_CURRENT_INSTANCE),)
.NOTPARALLEL: all clean clean-packages stage package install uninstall do commands
$(filter-out LC32,$(FRAMEWORK_NAME)): | LC32
$(filter-out LC32.all.framework.variables,$(GUEST_FRAMEWORK_BUILD_TARGETS)): | \
  LC32.all.framework.variables
Foundation: | CoreFoundation CFNetwork
Foundation.all.framework.variables: | \
  CoreFoundation.all.framework.variables CFNetwork.all.framework.variables
AVFoundation: | AVFAudio QuartzCore
AVFoundation.all.framework.variables: | \
  AVFAudio.all.framework.variables QuartzCore.all.framework.variables
AudioUnit: | AudioToolbox
AudioUnit.all.framework.variables: | AudioToolbox.all.framework.variables
VideoToolbox: | CoreFoundation
VideoToolbox.all.framework.variables: | CoreFoundation.all.framework.variables
MediaAccessibility: | CoreFoundation
MediaAccessibility.all.framework.variables: | CoreFoundation.all.framework.variables
MediaToolbox: | CoreFoundation
MediaToolbox.all.framework.variables: | CoreFoundation.all.framework.variables
CoreVideo: | CoreFoundation
CoreVideo.all.framework.variables: | CoreFoundation.all.framework.variables
ImageIO: | CoreFoundation
ImageIO.all.framework.variables: | CoreFoundation.all.framework.variables
IOKit: | CoreFoundation
IOKit.all.framework.variables: | CoreFoundation.all.framework.variables
Security: | $(LC32_MBEDTLS_PRODUCTS)
Security.all.framework.variables: | $(LC32_MBEDTLS_PRODUCTS)
iAd: | UIKit CoreGraphics Foundation
iAd.all.framework.variables: | \
  UIKit.all.framework.variables CoreGraphics.all.framework.variables \
  Foundation.all.framework.variables
Twitter: | UIKit Foundation
Twitter.all.framework.variables: | \
  UIKit.all.framework.variables Foundation.all.framework.variables
AddressBookUI: | UIKit Foundation
AddressBookUI.all.framework.variables: | \
  UIKit.all.framework.variables Foundation.all.framework.variables
Social: | UIKit Foundation
Social.all.framework.variables: | \
  UIKit.all.framework.variables Foundation.all.framework.variables
StoreKit: | UIKit Foundation
StoreKit.all.framework.variables: | \
  UIKit.all.framework.variables Foundation.all.framework.variables
MessageUI: | UIKit Foundation
MessageUI.all.framework.variables: | \
  UIKit.all.framework.variables Foundation.all.framework.variables
endif

# Exclude linking against CoreFoundation and Foundation for themselves
ifeq ($(THEOS_CURRENT_INSTANCE), $(filter $(THEOS_CURRENT_INSTANCE), CoreFoundation Foundation))
ifeq ($(_THEOS_CURRENT_OPERATION), compile)
  _THEOS_INTERNAL_LDFLAGS := $(subst -framework Foundation -framework CoreFoundation,,$(_THEOS_INTERNAL_LDFLAGS))
  _THEOS_INTERNAL_LDFLAGS := $(subst -lobjc,,$(_THEOS_INTERNAL_LDFLAGS))
endif
endif

endif # install dispatcher

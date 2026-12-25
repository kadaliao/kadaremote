# KadaRemote 的常用命令。需要 Xcode 27 和 xcodegen（brew install xcodegen），Android 版只需要 JDK 和 Android SDK。
SIGN ?= Developer ID Application
PROJECT = KadaRemote.xcodeproj
# SwiftTerm 编译时用插件记下自己的版本，Xcode 会要求确认，这里跳过。
XCB = xcodebuild -project $(PROJECT) -quiet -skipPackagePluginValidation

GRADLE = Apps/Android/gradlew -p Apps/Android --console=plain

.PHONY: gen test mac ios android android-install android-test host ui-test release clean

gen:            ## 由 project.yml 生成 Xcode 工程
	xcodegen generate --quiet

test:           ## 核心逻辑的单元测试
	cd Packages/KadaKit && swift test

mac: gen        ## Mac App，放到 build/KadaRemote.app。没有 Developer ID 证书时加 SIGN=-
	$(XCB) -scheme KadaRemote-Mac -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build/ddm-release KADA_SIGN="$(SIGN)" build
	rm -rf build/KadaRemote.app
	ditto build/ddm-release/Build/Products/Release/KadaRemote.app build/KadaRemote.app
	codesign --verify --strict --deep build/KadaRemote.app

ios: gen        ## 装到连着的 iPhone：make ios DEVICE=<设备 UDID>
	$(XCB) -scheme KadaRemote-iOS -configuration Release -destination 'id=$(DEVICE)' -derivedDataPath build/dd-device -allowProvisioningUpdates build
	xcrun devicectl device install app --device $(DEVICE) build/dd-device/Build/Products/Release-iphoneos/KadaRemote.app

android:        ## Android 安装包，放到 build/KadaRemote.apk
	$(GRADLE) :app:assembleRelease
	mkdir -p build
	cp Apps/Android/app/build/outputs/apk/release/app-release.apk build/KadaRemote.apk

android-install: android  ## 装到连着的 Android 手机
	adb install -r build/KadaRemote.apk

android-test: host  ## Android 版的单元测试，再对着一个演练模式的被控端走一遍
	$(GRADLE) :core:test
	scripts/android-host-test.sh

host:           ## 命令行工具，不开界面也能当被控端
	cd Packages/KadaKit && swift build -c release --product kadactl --scratch-path .build-release

ui-test: gen host  ## 模拟器里走一遍：make ui-test SIM=<模拟器 UDID>
	$(XCB) build-for-testing -scheme KadaRemote-iOS -destination 'id=$(SIM)' -derivedDataPath build/dd
	scripts/ui-test.sh $(SIM) $(CURDIR)/build/shots

release:        ## 签名、公证、打包到 build/release
	scripts/release.sh

clean:
	rm -rf build Packages/KadaKit/.build Packages/KadaKit/.build-release $(PROJECT)

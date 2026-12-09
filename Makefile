.PHONY: all generate test bench build-cli build-direct build-mas dmg clean

all: test build-direct build-mas

generate:
	xcodegen generate

test:
	swift test -c release

bench:
	swift test -c release --filter PerformanceBenchmarkTests

build-cli:
	swift build -c release --product ef

build-direct: generate
	xcodebuild -project EveryFile.xcodeproj -scheme EveryFileDirect -configuration Release -derivedDataPath .build/dd-direct CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES build

build-mas: generate
	xcodebuild -project EveryFile.xcodeproj -scheme EveryFileMAS -configuration Release -derivedDataPath .build/dd-mas CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES build

dmg:
	bash packaging/build-dmg.sh 1.0.0

clean:
	rm -rf .build dist EveryFile.xcodeproj

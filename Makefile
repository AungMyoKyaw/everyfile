.PHONY: all generate test bench build-cli build dmg clean

all: test build

generate:
	xcodegen generate

test:
	swift test -c release

bench:
	swift test -c release --filter PerformanceBenchmarkTests

build-cli:
	swift build -c release --product ef

build: generate
	xcodebuild -project EveryFile.xcodeproj -scheme EveryFile -configuration Release -derivedDataPath .build/dd-release CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES build

dmg:
	bash packaging/build-dmg.sh 1.0.0

clean:
	rm -rf .build dist EveryFile.xcodeproj

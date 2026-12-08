scheme := "Omarchik"

# Resolves the newest available iPhone simulator automatically so local iOS 26.x
# runtimes and GitHub Actions xcode-27 runners both work without hardcoding one device name.
destination := `python3 -c 'import json, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
iphones = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for device in devices:
        if device.get("isAvailable") and device.get("name", "").startswith("iPhone"):
            iphones.append((runtime, device["name"], device["udid"]))
if not iphones:
    sys.exit("No available iPhone simulator found")
iphones.sort(reverse=True)
print(f"platform=iOS Simulator,id={iphones[0][2]}")'`

default:
    @just --list

build:
    xcodebuild build -scheme {{scheme}} -destination '{{destination}}' -quiet CODE_SIGNING_ALLOWED=NO

test:
    xcodebuild test -scheme {{scheme}} -destination '{{destination}}' -quiet CODE_SIGNING_ALLOWED=NO

ipa:
    xcodebuild archive -scheme {{scheme}} -configuration Release -destination 'generic/platform=iOS' -archivePath build/Omarchik.xcarchive -quiet CODE_SIGNING_ALLOWED=NO
    rm -rf build/Payload build/Omarchik.ipa
    cp -R "build/Omarchik.xcarchive/Products/Applications" build/Payload
    cd build && zip -qry Omarchik.ipa Payload

lint:
    swiftlint lint --strict

format:
    swift format --recursive --in-place Omarchik OmarchikTests

format-check:
    swift format lint --recursive --strict Omarchik OmarchikTests

clean:
    xcodebuild clean -scheme {{scheme}}
    rm -rf DerivedData build

destinations:
    xcodebuild -scheme {{scheme}} -showdestinations

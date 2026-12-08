set lazy

scheme := "Omarchik"

# Picks an available iPhone simulator on the newest installed iOS 26.0+ runtime
# (preferring an already-booted simulator on that runtime, then reverse device name).
# Evaluated lazily so device archives (`just ipa`) and lint/format recipes never
# invoke `xcrun`. Override explicitly with `just destination='...' build`.
destination := `python3 -c 'import json, re, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
iphones = []
for runtime, devices in data.get("devices", {}).items():
    m = re.search(r"iOS-(\d+)-(\d+)(?:-(\d+))?$", runtime)
    if not m:
        continue
    version = (int(m.group(1)), int(m.group(2)), int(m.group(3) or 0))
    if version < (26, 0, 0):
        continue
    for device in devices:
        if not device.get("isAvailable"):
            continue
        dtype = device.get("deviceTypeIdentifier", "")
        name = device.get("name", "")
        if "SimDeviceType.iPhone" in dtype or (not dtype and name.startswith("iPhone")):
            iphones.append((version, device.get("state") == "Booted", name, device["udid"]))
if not iphones:
    sys.exit("No available iOS 26.0+ iPhone simulator found. Install an iOS 26+ Simulator runtime in Xcode -> Settings -> Components.")
iphones.sort(reverse=True)
print(f"platform=iOS Simulator,id={iphones[0][3]}")'`

default:
    @just --list

build:
    xcodebuild build -scheme {{scheme}} -derivedDataPath DerivedData -destination '{{destination}}' -quiet CODE_SIGNING_ALLOWED=NO

test:
    xcodebuild test -scheme {{scheme}} -derivedDataPath DerivedData -destination '{{destination}}' -quiet CODE_SIGNING_ALLOWED=NO

ipa:
    rm -rf build/Omarchik.xcarchive build/Payload build/Omarchik.ipa
    xcodebuild archive -scheme {{scheme}} -configuration Release -derivedDataPath DerivedData -destination 'generic/platform=iOS' -archivePath build/Omarchik.xcarchive -quiet CODE_SIGNING_ALLOWED=NO
    test -x "build/Omarchik.xcarchive/Products/Applications/Omarchik.app/Omarchik"
    cp -R "build/Omarchik.xcarchive/Products/Applications" build/Payload
    cd build && zip -qry Omarchik.ipa Payload

lint:
    swiftlint lint --strict

format:
    swift format --recursive --in-place Omarchik OmarchikTests

format-check:
    swift format lint --recursive --strict Omarchik OmarchikTests

clean:
    rm -rf DerivedData build

destinations:
    xcodebuild -scheme {{scheme}} -showdestinations

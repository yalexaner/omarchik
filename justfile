set lazy

scheme := "Omarchik"

# Picks an available iPhone simulator on the newest installed iOS runtime
# (sorted by runtime, then device name). Evaluated lazily so Ubuntu CI (`just lint`)
# and device archives (`just ipa`) never invoke `xcrun`.
destination := `python3 -c 'import json, re, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
iphones = []
for runtime, devices in data.get("devices", {}).items():
    m = re.search(r"iOS-(\d+)-(\d+)(?:-(\d+))?$", runtime)
    if not m:
        continue
    version = tuple(int(p) for p in m.groups() if p is not None)
    for device in devices:
        if device.get("isAvailable") and device.get("name", "").startswith("iPhone"):
            iphones.append((version, device["name"], device["udid"]))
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
    rm -rf build/Omarchik.xcarchive build/Payload build/Omarchik.ipa
    xcodebuild archive -scheme {{scheme}} -configuration Release -destination 'generic/platform=iOS' -archivePath build/Omarchik.xcarchive -quiet CODE_SIGNING_ALLOWED=NO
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

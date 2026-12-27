#!/bin/bash
# Runs the real app in the simulator against a fake camera and takes screenshots.
set -eo pipefail
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
F="-DOSX -O2 -std=c++17 -fno-strict-aliasing -w -IVendor/udt4 -ICore"
clang++ $F ci/fake_camera.cpp Vendor/udt4/*.cpp -o fake_camera & P1=$!
clang++ $F ci/core_test.cpp Core/osmo_core.cpp Vendor/udt4/*.cpp -o core_test & P2=$!
wait $P1; wait $P2
./fake_camera 29000 ci/test.h264 4 > fake.log 2>&1 & CAM=$!
trap 'kill $CAM 2>/dev/null || true' EXIT
sleep 1
./core_test 127.0.0.1 29000 6

xcodebuild -project OsmoLive.xcodeproj -scheme OsmoLive -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO build > sim_build.log 2>&1 \
  || { grep -E "error:" sim_build.log | sort -u; tail -40 sim_build.log; exit 1; }
ID=$(xcrun simctl list devices available -j | python3 -c "import json,sys; d=json.load(sys.stdin)['devices']; print([x['udid'] for k,v in d.items() if 'iOS' in k for x in v if 'iPhone' in x['name'] and 'Pro' in x['name']][-1])")
xcrun simctl boot "$ID" || true
xcrun simctl bootstatus "$ID"
xcrun simctl install "$ID" build/Build/Products/Debug-iphonesimulator/OsmoLive.app
mkdir -p shots
shot() {
  local name=$1 wait=$2; shift 2
  xcrun simctl launch --terminate-running-process "$ID" local.osmolive.app "$@"
  sleep "$wait"
  xcrun simctl io "$ID" screenshot "shots/$name.png"
}
shot wide 12 -host 127.0.0.1 -port 29000
shot vertical 8 -host 127.0.0.1 -port 29000 -vertical YES
shot rotated 8 -host 127.0.0.1 -port 29000 -turns 1
shot nowifi 4 -host 10.99.99.3
cat fake.log

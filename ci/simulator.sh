#!/bin/bash
# Runs the real app in the simulator against a fake camera and takes screenshots.
set -eo pipefail
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
F="-DOSX -O2 -std=c++17 -fno-strict-aliasing -w -IVendor/udt4 -ICore"
clang++ $F ci/fake_camera.cpp Vendor/udt4/*.cpp -o fake_camera & P1=$!
clang++ $F ci/core_test.cpp Core/osmo_core.cpp Vendor/udt4/*.cpp -o core_test & P2=$!
clang++ -O2 -std=c++17 -Wall -ICore ci/control_test.cpp Core/osmo_control.cpp -o control_test & P3=$!
wait $P1; wait $P2; wait $P3
./fake_camera 29000 ci/test.h264 4 > fake.log 2>&1 & CAM=$!
python3 -u ci/fake_handle.py 25678 > handle.log 2>&1 & H1=$!
python3 -u ci/fake_handle.py 25679 -820 > handle_vertical.log 2>&1 & H2=$!
python3 -u ci/fake_handle.py 25680 > handle_test.log 2>&1 & H3=$!
trap 'kill $CAM $H1 $H2 $H3 2>/dev/null || true' EXIT
sleep 1
./core_test 127.0.0.1 29000 6
./control_test 25680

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
NET="-host 127.0.0.1 -port 29000 -ctlhost 127.0.0.1 -ctlport"
# Without Photos access the app keeps the proxy in Documents, where it can be checked.
xcrun simctl privacy "$ID" revoke photos-add local.osmolive.app || true
xcrun simctl privacy "$ID" revoke photos local.osmolive.app || true
shot 1_main 12 $NET 25678
shot 2_wide 7 $NET 25678 -vertical NO -zone Fără -histogram YES
shot 3_osmo_vertical 7 $NET 25679 -zone TikTok -panel exposure -tab shutter
shot 4_falsecolor 7 $NET 25678 -falseColor YES -histogram YES -panel monitor
shot 5_lut_zebra 7 $NET 25678 -lut Alb-negru -zebra 70 -panel format
shot 6_joystick 7 $NET 25678 -panel gimbal -tab stick
shot 6_follow 7 $NET 25678 -panel gimbal -tab follow
shot 6_path 7 $NET 25678 -panel gimbal -tab path
shot 6_color 7 $NET 25678 -panel color -tab wb
shot 6_track 7 $NET 25678 -panel gimbal -tab track
shot 6_presets 7 $NET 25678 -panel presets
shot 7_nowifi 4 -host 10.99.99.3 -ctlhost 10.99.99.2
echo "== self test"
xcrun simctl launch --terminate-running-process --console-pty "$ID" local.osmolive.app $NET 25678 -selftest YES > selftest.log 2>&1 & ST=$!
sleep 54
xcrun simctl io "$ID" screenshot shots/8_selftest.png
xcrun simctl terminate "$ID" local.osmolive.app || true
wait $ST || true
grep -E "SELFTEST|SELFVIDEO|SELFTRACK" selftest.log || { echo "self test did not finish"; tail -30 selftest.log; }
DOCS=$(xcrun simctl get_app_container "$ID" local.osmolive.app data)/Documents
ls -l "$DOCS" | tee -a selftest.log
for f in "$DOCS"/proxy_*.mp4; do [ -f "$f" ] && cp "$f" shots/proxy.mp4; done
echo "== commands received"; grep -vE "^cmd (11|19|1f|2b|29|2d|2f|69|43) " handle.log
grep -q "SELFTEST iso=5 shutter=50 wb=6/56 fmt=4K 25 color=23 rec=false follow=20/3/5" selftest.log
grep -q "SELFTRACK ok" selftest.log
grep -q "cmd 02 01 -> 00" handle.log && grep -q "cmd 02 00 -> 00" handle.log

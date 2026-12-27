#!/bin/bash
# Builds an unsigned IPA for Sideloadly.
set -eo pipefail
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
xcodebuild -version
xcodebuild -project OsmoLive.xcodeproj -scheme OsmoLive -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO build > ipa_build.log 2>&1 \
  || { grep -E "error:" ipa_build.log | sort -u; tail -40 ipa_build.log; exit 1; }
grep -E "warning:.*|BUILD" ipa_build.log | grep -E "/App/|/Core/|BUILD" | sort -u || true
rm -rf Payload && mkdir Payload
cp -R build/Build/Products/Release-iphoneos/OsmoLive.app Payload/
rm -f OsmoLive.ipa && zip -qry OsmoLive.ipa Payload
ls -l OsmoLive.ipa

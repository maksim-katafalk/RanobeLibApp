#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app=build/Payload/RanobeLib.app
widget="$app/PlugIns/RanobeLibProgress.appex"
mkdir -p "$app/PlugIns" build/Progress.xcodeproj
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -DROUTE_TESTS Routes.swift CoverCache.swift ReaderData.swift -o build/RouteChecks
build/RouteChecks
xcrun --sdk macosx swiftc -parse-as-library -DCONNECTIVITY_TESTS Connectivity.swift -o build/ConnectivityChecks
xcrun --sdk macosx swiftc -parse-as-library -DGOOGLE_CLIENT_TESTS GoogleClient.swift -o build/GoogleClientChecks
build/GoogleClientChecks
build/ConnectivityChecks
# Test the production data types without pulling iOS views into the macOS binary.
{
  echo 'import Foundation'
  sed -n '/^typealias Object/,/^}/p' Account.swift
  sed -n '/^struct Book:/,/^}/p' RanobeLib.swift
  sed -n '/^struct Mark:/,/^}/p' RanobeLib.swift
  sed -n '/^struct BookmarkRecord {/,/^}/p' RanobeLib.swift
  sed -n '/^struct Visit:/,/^}/p' Progress.swift
  sed -n '/^struct Followed:/,/^}/p' Background.swift
} > build/SyncTypes.swift
xcrun --sdk macosx swiftc -parse-as-library -DSYNC_TESTS build/SyncTypes.swift ReaderData.swift ActivityData.swift SyncModel.swift LocalRecords.swift -o build/SyncChecks
build/SyncChecks
cp ProgressProject.pbxproj build/Progress.xcodeproj/project.pbxproj
xcrun --sdk macosx swiftc -parse-as-library -DLOG_TESTS EventLog.swift -o build/LogChecks
build/LogChecks
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -DSWIPE_TESTS SwipeTrace.swift -o build/SwipeChecks
build/SwipeChecks
xcrun --sdk macosx swiftc -parse-as-library -DBATCH_TESTS BatchProgress.swift -o build/BatchChecks
build/BatchChecks
xcrun --sdk macosx swiftc -parse-as-library -DICON_BUILD AppIcons.swift Island.swift -o build/IconTool
xcrun --sdk macosx swiftc -parse-as-library -DLOGIN_TESTS LoginRoute.swift -o build/LoginRouteChecks
build/LoginRouteChecks
xcrun --sdk macosx swiftc -parse-as-library -DREADER_TESTS ReaderData.swift -o build/ReaderChecks
build/ReaderChecks
xcrun --sdk macosx swiftc -parse-as-library -DNEWS_TESTS ReaderData.swift NewsData.swift -o build/NewsChecks
build/NewsChecks
xcrun --sdk macosx swiftc -parse-as-library -DPROFILE_TESTS ReaderData.swift ProfileForm.swift -o build/ProfileChecks
build/ProfileChecks
xcrun --sdk macosx swiftc -parse-as-library -DSEARCH_TESTS SearchData.swift -o build/SearchChecks
build/SearchChecks
xcrun --sdk macosx swiftc -parse-as-library -DACTIVITY_TESTS ActivityData.swift -o build/ActivityChecks
build/ActivityChecks
xcrun --sdk macosx swiftc -parse-as-library -DOCR_TESTS CreditOCR.swift ReaderData.swift -o build/CreditChecks
build/CreditChecks
# Isolated regression probes on the macOS runner. Never shipped in the iOS target.
sed '/^#if SYNC_TESTS/,$d' SyncModel.swift > build/ProbeSync.swift
sed '/^#if BATCH_TESTS/,$d' BatchProgress.swift > build/ProbeBatch.swift
sed '/^#if SWIPE_TESTS/,$d' SwipeTrace.swift > build/ProbeTrace.swift
{
  echo 'import SwiftUI'
  sed -n '/^struct Chapter {/,/^}/p' RanobeLib.swift
  sed -n '/^struct SavedChapter:/,/^}/p' Background.swift
  sed -n '/^struct DownloadBatch:/,/^}/p' Downloads.swift
  sed -n '/^@MainActor final class ProgressWriter/,$p' Progress.swift
} > build/ProbeTypes.swift
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -DSYNC_TESTS build/SyncTypes.swift ReaderData.swift ActivityData.swift -DREGRESSION_TESTS LocalRecords.swift build/Probe*.swift RegressionChecks.swift -o build/RegressionProbes
build/RegressionProbes
# Run the production bookmark sequence against an in-memory transport.
{
  echo 'import SwiftUI'
  echo '@MainActor extension Service {'
  sed -n '/^    func bookmark(_ book:/,/^    }/p; /^    func mark(_ book:/,/^    }/p; /^    private func reserveBookmark(_ book:/,/^    }/p; /^    func update(_ book:/,/^    }/p' RanobeLib.swift
  echo '}'
} > build/ServiceSubset.swift
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -DSYNC_TESTS -DRECOVERY_TESTS build/SyncTypes.swift ReaderData.swift ActivityData.swift LocalRecords.swift build/Probe*.swift build/ServiceSubset.swift RecoveryChecks.swift -o build/RecoveryProbes
build/RecoveryProbes
# Exercise the real queue, delegates and storage on macOS with synthetic responses.
{
  echo 'import SwiftUI'
  echo 'import ImageIO'
  sed -n '/^typealias Object/,/^}/p' Account.swift
  sed -n '/^struct Book:/,/^}/p; /^struct Mark:/,/^}/p' RanobeLib.swift
  sed -n '/^struct SavedChapter:/,/^}/p; /^final class Transfer:/,/^}/p; /^@MainActor final class Shelf:/,/^}/p' Background.swift |
    sed -e 's@static let root = URL.applicationSupportDirectory.*@static let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)@' \
        -e '/config.sessionSendsLaunchEvents/d' \
        -e 's@config.urlCache = nil@config.urlCache = nil; config.protocolClasses = [PageFixture.self]@' \
        -e 's@r.httpShouldHandleCookies = false@r.httpShouldHandleCookies = false; r.setValue(direct ? "direct" : "system",forHTTPHeaderField:"X-Fixture")@'
} > build/TransferTypes.swift
grep -q 'URL.temporaryDirectory' build/TransferTypes.swift
grep -q 'config.protocolClasses' build/TransferTypes.swift
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 -parse-as-library -DTRANSFER_TESTS build/TransferTypes.swift ReaderData.swift LocalRecords.swift Routes.swift BatchProgress.swift PageStream.swift DirectRuntime.swift TransferChecks.swift -o build/TransferProbes
build/TransferProbes
xcrun --sdk macosx swiftc -parse-as-library -DOLED_TESTS OLEDKeyboard.swift -o build/OLEDChecks
build/OLEDChecks
# Hosted workflows may run the simulator checks in a separate job.
if [[ "${RUNNER_ENVIRONMENT:-}" = github-hosted && "${NAVIGATION_CHECKS:-inline}" != separate ]]; then
  python3 NavigationProbe.py
fi
echo 'Compiling RanobeLib for iOS arm64'
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
ios=(xcrun --sdk iphoneos swiftc -sdk "$sdk" -swift-version 5 -parse-as-library -target arm64-apple-ios18.0 -O)
"${ios[@]}" *.swift -o "$app/RanobeLib"
cat > "$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleExecutable</key><string>RanobeLib</string>
<key>CADisableMinimumFrameDurationOnPhone</key><true/>
<key>CFBundleDisplayName</key><string>RanobeLib</string>
<key>CFBundleName</key><string>RanobeLib</string>
<key>CFBundleIdentifier</key><string>io.github.maksim-katafalk.RanobeLibApp</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>${GITHUB_RUN_NUMBER:-1}.${GITHUB_RUN_ATTEMPT:-1}</string>
<key>LSRequiresIPhoneOS</key><true/>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>MinimumOSVersion</key><string>18.0</string>
<key>UIBackgroundModes</key><array><string>fetch</string><string>processing</string></array>
<key>BGTaskSchedulerPermittedIdentifiers</key><array><string>io.github.maksim-katafalk.RanobeLibApp.updates</string><string>io.github.maksim-katafalk.RanobeLibApp.statistics</string><string>io.github.maksim-katafalk.RanobeLibApp.direct</string></array>
<key>NSSupportsLiveActivities</key><true/>
<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key><array><string>ranobelibapp</string></array></dict></array>
<key>UIApplicationShortcutItems</key><array>
<dict>
<key>UIApplicationShortcutItemType</key><string>reader.downloads</string>
<key>UIApplicationShortcutItemTitle</key><string>Загрузки</string>
<key>UIApplicationShortcutItemIconSymbolName</key><string>arrow.down.circle</string>
</dict>
<dict>
<key>UIApplicationShortcutItemType</key><string>reader.search</string>
<key>UIApplicationShortcutItemTitle</key><string>Поиск</string>
<key>UIApplicationShortcutItemIconSymbolName</key><string>magnifyingglass</string>
</dict>
<dict>
<key>UIApplicationShortcutItemType</key><string>reader.library</string>
<key>UIApplicationShortcutItemTitle</key><string>Библиотека</string>
<key>UIApplicationShortcutItemIconSymbolName</key><string>books.vertical</string>
</dict>
<dict>
<key>UIApplicationShortcutItemType</key><string>reader.history</string>
<key>UIApplicationShortcutItemTitle</key><string>История</string>
<key>UIApplicationShortcutItemIconSymbolName</key><string>clock</string>
</dict>
</array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
<key>CFBundleIconFiles</key><array><string>Icon60</string><string>Icon40</string><string>Icon29</string><string>Icon20</string></array>
</dict></plist>
EOF
# Optionally bundle the project's public iOS OAuth client ID and its callback scheme.
# Existing installs without a configured client can still use the separate setup screen.
python3 - "$app/Info.plist" <<'PYPLIST'
import os, pathlib, plistlib, re, sys
p = pathlib.Path(sys.argv[1])
config = pathlib.Path('GoogleClientID.txt')
client = (os.environ.get('GOOGLE_IOS_CLIENT_ID') or (config.read_text() if config.exists() else '')).strip()
if client:
    if len(client) > 256 or not re.fullmatch(r'[0-9]+-[A-Za-z0-9_-]+[.]apps[.]googleusercontent[.]com', client):
        raise SystemExit('Invalid public iOS OAuth client ID')
    with p.open('rb') as f: content = plistlib.load(f)
    content['GIDClientID'] = client
    content['CFBundleURLTypes'].append({'CFBundleURLSchemes': ['.'.join(reversed(client.split('.')))]})
    with p.open('wb') as f: plistlib.dump(content, f)
    print('Google iOS OAuth configuration included')
PYPLIST
cat > build/Progress.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleExecutable</key><string>RanobeLibProgress</string>
<key>CFBundleDisplayName</key><string>RanobeLib</string>
<key>CFBundleName</key><string>RanobeLibProgress</string>
<key>CFBundleIdentifier</key><string>io.github.maksim-katafalk.RanobeLibApp.Progress</string>
<key>CFBundlePackageType</key><string>XPC!</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>${GITHUB_RUN_NUMBER:-1}.${GITHUB_RUN_ATTEMPT:-1}</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
<key>MinimumOSVersion</key><string>18.0</string>
<key>NSExtension</key><dict><key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string></dict>
</dict></plist>
EOF
xcodebuild -quiet -project build/Progress.xcodeproj -target RanobeLibProgress -configuration Release \
  -sdk iphoneos -arch arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CONFIGURATION_BUILD_DIR="$PWD/build/products" OBJROOT="$PWD/build/objects" build
ditto build/products/RanobeLibProgress.appex "$widget"
build/IconTool "$app" build/Icons.xcassets
xcrun --sdk iphoneos actool build/Icons.xcassets --compile "$app" \
  --platform iphoneos --minimum-deployment-target 18.0 --target-device iphone --target-device ipad \
  --app-icon AppIcon --alternate-app-icon MonoDark --alternate-app-icon Paper \
  --alternate-app-icon Ember --alternate-app-icon Sun --alternate-app-icon Classic \
  --standalone-icon-behavior all --output-partial-info-plist build/IconInfo.plist \
  --output-format human-readable-text --warnings --notices
python3 - "$app" <<'PYICON'
from pathlib import Path
import plistlib,sys,struct
app = Path(sys.argv[1])
info = plistlib.loads((app/"Info.plist").read_bytes())
catalog = plistlib.loads(Path("build/IconInfo.plist").read_bytes())["CFBundleIcons"]
assert (app/"Assets.car").stat().st_size > 0
assert catalog["CFBundlePrimaryIcon"]["CFBundleIconName"] == "AppIcon"
assert set(catalog["CFBundleAlternateIcons"]) == set(info["CFBundleIcons"]["CFBundleAlternateIcons"])
for platform in ("CFBundleIcons","CFBundleIcons~ipad"):
    group = info[platform]
    entries = group["CFBundleAlternateIcons"]
    assert set(entries) == {"MonoDark","Paper","Ember","Sun","Classic"}
    sizes = (["60"] if platform=="CFBundleIcons" else ["60","76","83.5"]) + ["40","29","20"]
    for key,entry in {**entries,"Icon":group["CFBundlePrimaryIcon"]}.items():
        assert entry["CFBundleIconFiles"] == [key + size for size in sizes]
        generated = catalog["CFBundlePrimaryIcon"] if key == "Icon" else catalog["CFBundleAlternateIcons"][key]
        assert entry["CFBundleIconName"] == generated["CFBundleIconName"]
        for suffix,pixels in (("20",20),("20@2x",40),("20@3x",60),("29",29),("29@2x",58),("29@3x",87),
                              ("40",40),("40@2x",80),("40@3x",120),("60",60),("60@2x",120),("60@3x",180),("76",76),("76@2x",152),("83.5@2x",167)):
            data = (app/(key+suffix+".png")).read_bytes()
            assert struct.unpack_from(">II",data,16)==(pixels,pixels)
    print("System icons verified",platform)
PYICON
for key in Icon Noir Paper Ember Sun Classic; do
  base="$key"
  if [ "$key" = Noir ]; then base=MonoDark; fi
  cmp "$app/${base}60@3x.png" "$app/Preview-$key.png"
done
test "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$widget/Info.plist")" = com.apple.widgetkit-extension
test "$(plutil -extract CFBundleVersion raw "$app/Info.plist")" = "$(plutil -extract CFBundleVersion raw "$widget/Info.plist")"
echo 'Widget and preview checks passed'
plutil -lint "$app/Info.plist" "$widget/Info.plist"
test -x "$widget/RanobeLibProgress"
xcrun lipo "$widget/RanobeLibProgress" -verify_arch arm64
codesign --remove-signature "$widget/RanobeLibProgress" || true
test -x "$app/RanobeLib"
xcrun lipo "$app/RanobeLib" -verify_arch arm64
codesign --remove-signature "$app/RanobeLib" || true
cd build
zip -qr RanobeLib.ipa Payload
unzip -t RanobeLib.ipa
shasum -a 256 RanobeLib.ipa > SHA256.txt
cat SHA256.txt

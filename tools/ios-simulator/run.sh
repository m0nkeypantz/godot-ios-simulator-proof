#!/usr/bin/env bash
# An account-free simulator build using the game's pre-exported iOS PCK and project settings.
set -euo pipefail
input=$(cd "$1" && pwd)
mkdir -p "$2"
proof=$(cd "$2" && pwd)
build=$(mktemp -d)
exec 3>&1
exec >"$proof/build.log" 2>&1
trap 'echo "Simulator step failed at line $LINENO. See the encrypted diagnostic log." >&3' ERR

echo "Installing Godot 4.7 and the iOS template" >&3
release=https://github.com/godotengine/godot-builds/releases/download/4.7-stable
cd "$build"
curl --fail --location --silent --show-error --retry 3 "$release/Godot_v4.7-stable_macos.universal.zip" -o editor.zip
curl --fail --location --silent --show-error --retry 3 "$release/Godot_v4.7-stable_export_templates.tpz" -o templates.tpz
echo 'a6708c336f690e0dd8abd3d587d661707f4f33ed436946a3ec000d2fb497fd6c  editor.zip' | shasum -a 256 -c -
echo '9714459dc071907c0f3d5f17d608faf69e7cda21331fc5d39c4503ffa4e99eec  templates.tpz' | shasum -a 256 -c -
ditto -x -k editor.zip "$build/editor"
template_dir="$HOME/Library/Application Support/Godot/export_templates/4.7.stable"
mkdir -p "$template_dir" xcode
unzip -p templates.tpz templates/ios.zip >"$template_dir/ios.zip"
godot="$build/editor/Godot.app/Contents/MacOS/Godot"
if [[ -d /Applications/Xcode_26.2.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode_26.2.app/Contents/Developer
fi
"$godot" --version
xcodebuild -version
"$godot" --headless --path "$input/wrapper" --import
"$godot" --headless --path "$input/wrapper" --export-debug 'iOS Simulator' "$build/xcode/Game.ipa"
test -s "$build/xcode/Game.pck"
cp "$input/Game.pck" "$build/xcode/Game.pck"

echo "Building the simulator app" >&3
# The 4.7 XCFramework metadata also lists arm64 for Simulator, but its actual library is x86_64.
sim_arch=$(uname -m)
sim_lib=$(find "$build/xcode" -path '*simulator/libgodot.a' -type f -print)
xcrun lipo "$sim_lib" -verify_arch "$sim_arch"
xcrun simctl list devices available -j > devices.json
python3 - "$(xcrun --sdk iphonesimulator --show-sdk-version)" <<'PY' > device-choice
import json, re, sys
sdk = tuple(map(int, sys.argv[1].split('.')[:2]))
devices = json.load(open('devices.json'))['devices']
candidates = []
for runtime, models in devices.items():
    if '.iOS-' not in runtime:
        continue
    version = tuple(map(int, re.findall(r'\d+', runtime.split('iOS-')[-1])[:2]))
    if version > sdk:
        continue
    for device in models:
        name = device['name']
        if name.startswith('iPhone') and device['isAvailable']:
            candidates.append((version, name.endswith(' Pro'), runtime, name, device['deviceTypeIdentifier']))
if not candidates:
    raise SystemExit('Xcode has no installed iPhone simulator runtime.')
_, _, runtime, name, kind = max(candidates)
print(runtime, kind, name, sep='\t')
PY
IFS=$'\t' read -r runtime kind model <device-choice
udid=$(xcrun simctl create "Godot proof $(uuidgen)" "$kind" "$runtime")
fixture_pid=''
recorder_pid=''
cleanup() {
  if [[ -n "$recorder_pid" ]]; then kill -INT "$recorder_pid" 2>/dev/null || true; wait "$recorder_pid" || true; fi
  if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; fi
  xcrun simctl shutdown "$udid" || true
  xcrun simctl delete "$udid" || true
}
trap cleanup EXIT
xcrun simctl boot "$udid"
# Xcode can hide Intel simulated phones from the generated scheme's destination list.
# Cross-build for the simulator SDK, then address the fresh device directly with simctl.
xcodebuild -project xcode/Game.xcodeproj -scheme Game -configuration Debug -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$build/derived" \
  ARCHS="$sim_arch" VALID_ARCHS="$sim_arch" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM= build
app="$build/derived/Build/Products/Debug-iphonesimulator/Game.app"
bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
test -n "$bundle"
cmp "$input/Game.pck" "$app/Game.pck"
ditto -c -k --keepParent "$app" "$proof/Game-simulator.app.zip"
echo "Compiled the simulator app and verified the embedded game pack" >&3
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$app"
data=$(xcrun simctl get_app_container "$udid" "$bundle" data)
python3 "$input/fixture_server.py" --ios >"$proof/fixture.log" 2>&1 &
fixture_pid=$!
curl --fail --silent --retry 5 --retry-connrefused http://127.0.0.1:19847/api/health >/dev/null
echo "Launching the game and waiting for the gameplay checks" >&3
xcrun simctl io "$udid" recordVideo --codec=h264 "$proof/gameplay.mp4" &
recorder_pid=$!
SIMCTL_CHILD_ML_SIMULATOR_PROOF=1 xcrun simctl launch --stdout="$proof/game.stdout" --stderr="$proof/game.stderr" "$udid" "$bundle"
report=''
for ((second=0; second<150; second++)); do
  report=$(find "$data" -type f -path '*/simulator-proof/result.json' -print)
  [[ -n "$report" ]] && break
  sleep 1
done
xcrun simctl io "$udid" screenshot "$proof/iphone.png"
kill -INT "$recorder_pid"
wait "$recorder_pid" || true
recorder_pid=''
test -s "$proof/gameplay.mp4"
if [[ -z "$report" ]]; then
  xcrun simctl spawn "$udid" log show --last 3m --predicate 'process == "Game"' >"$proof/simulator-game.log" || true
  exit 1
fi
cp -R "$(dirname "$report")" "$proof/game"
python3 - "$proof/game/result.json" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
if report.get('os') != 'iOS' or report.get('passed') is not True:
    raise SystemExit('The game did not pass its checks on iOS.')
PY
if grep -E 'SCRIPT ERROR:|Parse Error:' "$proof/game.stdout" "$proof/game.stderr"; then exit 1; fi
python3 - "$model" "$runtime" "$proof/simulator.json" <<'PY'
import json, subprocess, sys
model, runtime, target = sys.argv[1:]
with open(target, 'w') as f:
    json.dump({'device': model, 'runtime': runtime,
               'xcode': subprocess.check_output(['xcodebuild', '-version'], text=True).strip()}, f, indent=2)
PY
echo "Simulator gameplay checks passed" >&3

#!/usr/bin/env bash
set -Eeuo pipefail
phase=$1
input=$(cd "$2" && pwd)
mkdir -p "$3"
proof=$(cd "$3" && pwd)
build="${RUNNER_TEMP:?}/native-build"
mkdir -p "$build"
cd "$build"
exec 3>&1
exec >>"$proof/build.log" 2>&1
trap 'echo "Simulator step failed at line $LINENO. See encrypted diagnostics." >&3' ERR
if [[ -d /Applications/Xcode_26.2.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode_26.2.app/Contents/Developer
fi


export_phase() {
  echo "Installing Godot 4.7 and the iOS template" >&3
  release=https://github.com/godotengine/godot-builds/releases/download/4.7-stable
  curl --fail --location --silent --show-error --retry 3 "$release/Godot_v4.7-stable_macos.universal.zip" -o editor.zip
  curl --fail --location --silent --show-error --retry 3 "$release/Godot_v4.7-stable_export_templates.tpz" -o templates.tpz
  echo 'a6708c336f690e0dd8abd3d587d661707f4f33ed436946a3ec000d2fb497fd6c  editor.zip' | shasum -a 256 -c -
  echo '9714459dc071907c0f3d5f17d608faf69e7cda21331fc5d39c4503ffa4e99eec  templates.tpz' | shasum -a 256 -c -
  ditto -x -k editor.zip "$build/editor"
  template_dir="$HOME/Library/Application Support/Godot/export_templates/4.7.stable"
  mkdir -p "$template_dir" xcode
  unzip -p templates.tpz templates/ios.zip >"$template_dir/ios.zip"
  godot="$build/editor/Godot.app/Contents/MacOS/Godot"
  "$godot" --version
  xcodebuild -version
  "$godot" --headless --path "$input/wrapper" --import
  if [[ "${APPLE_BUILD_TARGET:-simulator}" == iphone ]]; then
    "$godot" --headless --path "$input/wrapper" --export-release 'iPhone Device' "$build/xcode/Game.ipa"
  else
    "$godot" --headless --path "$input/wrapper" --export-debug 'iOS Simulator' "$build/xcode/Game.ipa"
  fi
  test -s "$build/xcode/Game.pck"
  cp "$input/Game.pck" "$build/xcode/Game.pck"
  # Verify both launch images in the exported native asset catalog against the preset.
  python3 - "$input/wrapper" "$build/xcode" <<'PY'
import configparser, json, pathlib, subprocess, sys, tempfile
wrapper, xcode = map(pathlib.Path, sys.argv[1:])
preset = configparser.ConfigParser(interpolation=None)
preset.read(wrapper / 'export_presets.cfg')
for density in ('2x', '3x'):
    key = 'storyboard/custom_image@' + density
    value = preset['preset.0.options'].get(key, '""')
    resource = json.loads(value)
    if not resource:
        continue
    assert resource.startswith('res://')
    expected = wrapper / resource[6:]
    exported, = xcode.glob('*/Images.xcassets/SplashImage.imageset/splash@' + density + '.png')
    with tempfile.TemporaryDirectory() as temp:
        bitmaps = []
        for source in (expected, exported):
            target = pathlib.Path(temp) / (str(len(bitmaps)) + '.bmp')
            subprocess.run(['sips', '-s', 'format', 'bmp', str(source), '--out', str(target)], check=True, stdout=subprocess.DEVNULL)
            bitmaps.append(target.read_bytes())
        assert bitmaps[0] == bitmaps[1], 'Native launch image differs from preset at ' + density
PY
}

device_phase() {
  xcodebuild -project xcode/Game.xcodeproj -scheme Game -configuration Release -sdk iphoneos \
    -destination 'generic/platform=iOS' -derivedDataPath "$build/derived-device" ARCHS=arm64 \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build
  app="$build/derived-device/Build/Products/Release-iphoneos/Game.app"
  executable=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$app/Info.plist")
  xcrun lipo "$app/$executable" -verify_arch arm64
  test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleSupportedPlatforms:0' "$app/Info.plist")" = iPhoneOS
  cmp "$input/Game.pck" "$app/Game.pck"
  xcrun vtool -show-build "$app/$executable" >"$proof/device-platform.txt"
  xcrun --sdk iphoneos assetutil --info "$app/Assets.car" >"$proof/device-assets.json"
  mkdir -p "$build/device-package/Payload"
  ditto "$app" "$build/device-package/Payload/Game.app"
  (cd "$build/device-package" && /usr/bin/zip -q -r -y "$proof/Device.ipa" Payload)
  unzip -tq "$proof/Device.ipa"
  echo "Device IPA compiled and packaged for local signing" >&3
}

boot_phase() {
  xcrun simctl list devices available -j > devices.json
  python3 - "$(xcrun --sdk iphonesimulator --show-sdk-version)" <<'PY' > device-choice
import json, os, re, sys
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
            if os.environ.get('NOTCHED_LAYOUT') == '1' and not re.fullmatch(r'iPhone (?:1[4-9]|[2-9][0-9]) Pro', name):
                continue
            candidates.append((name.startswith('iPhone SE'), version == (18, 5), version, runtime, name, device['deviceTypeIdentifier']))
if not candidates:
    raise SystemExit('Xcode has no installed iPhone simulator runtime.')
_, _, _, runtime, name, kind = max(candidates)
print(runtime, kind, name, sep='\t')
PY
  IFS=$'\t' read -r runtime kind model <device-choice
  udid=$(xcrun simctl create "Godot proof $(uuidgen)" "$kind" "$runtime")
  printf '%s\n' "$udid" > device-id
  xcrun simctl bootstatus "$udid" -b
  python3 - "$model" "$runtime" "$proof/simulator.json" <<'PY'
import json, subprocess, sys
model, runtime, target = sys.argv[1:]
try:
    xcode = subprocess.check_output(['xcodebuild', '-version'], text=True, timeout=25).strip()
except (subprocess.TimeoutExpired, subprocess.CalledProcessError):
    xcode = 'version query unavailable'
with open(target, 'w') as f:
    json.dump({'device': model, 'runtime': runtime, 'xcode': xcode}, f, indent=2)
PY
}

compile_phase() {
  sim_arch=$(uname -m)
  sim_lib=$(find "$build/xcode" -path '*simulator/libgodot.a' -type f -print)
  xcrun lipo "$sim_lib" -verify_arch "$sim_arch"
  xcodebuild -project xcode/Game.xcodeproj -scheme Game -configuration Debug -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$build/derived" \
    ARCHS="$sim_arch" VALID_ARCHS="$sim_arch" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM= build
  app="$build/derived/Build/Products/Debug-iphonesimulator/Game.app"
  bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
  test -n "$bundle"
  cmp "$input/Game.pck" "$app/Game.pck"
  ditto -c -k --keepParent "$app" "$proof/Game-simulator.app.zip"
  echo "Compiled the simulator app and verified the embedded game pack" >&3
}

bundle_phase() {
  products="$build/derived/Build/Products/Debug-iphonesimulator"
  mkdir -p "$products"
  ditto -x -k "$RUNNER_TEMP/native-cache/Game-simulator.app.zip" "$products"
  app="$products/Game.app"
  python3 - "$app/Info.plist" "$input/wrapper/export_presets.cfg" "$input/wrapper/project.godot" <<'PY'
import configparser, plistlib, re, sys
info = plistlib.load(open(sys.argv[1], 'rb'))
cfg = configparser.ConfigParser(interpolation=None)
cfg.read(sys.argv[2])
opts = cfg['preset.0.options']
version = re.search(r'^config/version="([^"]+)"', open(sys.argv[3]).read(), re.M).group(1)
assert 'iPhoneSimulator' in info['CFBundleSupportedPlatforms']
assert info['CFBundleIdentifier'] == opts['application/bundle_identifier'].strip('"')
assert info['CFBundleShortVersionString'] == version
assert info['NSCameraUsageDescription'] == opts['privacy/camera_usage_description'].strip('"')
PY
  xcrun lipo "$app/Game" -verify_arch "$(uname -m)"
  cp "$input/Game.pck" "$app/Game.pck"
  cmp "$input/Game.pck" "$app/Game.pck"
  ditto -c -k --keepParent "$app" "$proof/Game-simulator.app.zip"
  printf '%s\n' "${NATIVE_BUILD_RUN:?}" > "$proof/native-build-run.txt"
}

play_phase() {
  udid=$(cat device-id)
  app="$build/derived/Build/Products/Debug-iphonesimulator/Game.app"
  bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
  fixture_pid=''
  cleanup() {
    if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; fi
  }
  trap cleanup EXIT
  xcrun simctl install "$udid" "$app"
  data=$(xcrun simctl get_app_container "$udid" "$bundle" data)
  python3 "$input/fixture_server.py" --ios >"$proof/fixture.log" 2>&1 &
  fixture_pid=$!
  curl --fail --silent --retry 5 --retry-connrefused http://127.0.0.1:19847/api/health >/dev/null
  echo "Launching the game and waiting for the gameplay checks" >&3
  gameplay_timeout=600
  if [[ -f "$input/gameplay-timeout.txt" ]]; then
    requested_timeout=$(cat "$input/gameplay-timeout.txt")
    requested_timeout=${requested_timeout%$'\r'}
    if [[ ! "$requested_timeout" =~ ^[1-9][0-9]{2,3}$ ]] || ((requested_timeout < 600 || requested_timeout > 1500)); then
      echo 'Gameplay timeout must be between 600 and 1500 seconds.' >&2
      return 1
    fi
    gameplay_timeout=$requested_timeout
  fi
  # Screenshot-only diagnostic retry. Do not attach a recorder before launch.
  SIMCTL_CHILD_ML_SIMULATOR_PROOF=1 SIMCTL_CHILD_ML_NOTCHED_LAYOUT="${NOTCHED_LAYOUT:-0}" python3 - "$proof" "$udid" "$bundle" <<'PY'
import subprocess, sys
proof, udid, bundle = sys.argv[1:]
launch = ['xcrun', 'simctl', 'launch', f'--stdout={proof}/game.stdout',
          f'--stderr={proof}/game.stderr', udid, bundle, '--', '--server=http://127.0.0.1:19847']
for attempt in (1, 2):
    print(f'Simulator launch attempt {attempt}', flush=True)
    try:
        subprocess.run(launch, check=True, timeout=120)
        break
    except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
        print(f'Simulator launch did not settle: {type(error).__name__}', file=sys.stderr, flush=True)
        if attempt == 2:
            raise SystemExit(1)
        try:
            subprocess.run(['xcrun', 'simctl', 'terminate', udid, bundle], timeout=25)
        except subprocess.TimeoutExpired:
            pass
PY
  report=''
  deadline=$((SECONDS + gameplay_timeout))
  while ((SECONDS < deadline)); do
    report=$(find "$data" -type f -path '*/simulator-proof/result.json' -print)
    [[ -n "$report" ]] && break
    sleep 1
  done
  partial=$(find "$data" -type d -name simulator-proof -print)
  if [[ -n "$partial" ]]; then cp -R "$partial" "$proof/game"; fi
  find "$data" -type f -name godot.log -exec cp '{}' "$proof/godot.log" \;
  xcrun simctl io "$udid" screenshot "$proof/iphone.png"
  test -n "$report"
  python3 - "$proof/game/result.json" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
if report.get('os') != 'iOS' or report.get('passed') is not True:
    raise SystemExit('The game did not pass its checks on iOS.')
PY
  if grep -E 'SCRIPT ERROR:|Parse Error:' "$proof/game.stdout" "$proof/game.stderr"; then exit 1; fi
  echo "Simulator gameplay checks passed" >&3
}

case "$phase" in
  export) export_phase ;;
  boot) boot_phase ;;
  compile) compile_phase ;;
  bundle) bundle_phase ;;
  device) device_phase ;;
  play) play_phase ;;
  *) echo "Unknown simulator phase" >&2; exit 2 ;;
esac

#!/bin/bash
# Takes the README screenshots on an iPhone Pro simulator and, when Xcode has one, the
# foldable iPhone Duo. Needs the Debug simulator build in build/ and the demo server on :8787.
set -euo pipefail
APP=pw.napps.JellyPlayer
BUNDLE=build/Build/Products/Debug-iphonesimulator/JellyPlayer.app
SERVER=http://127.0.0.1:8787
OUT=docs/screenshots
mkdir -p "$OUT"

# iOS runtimes, newest first. Some are made for one device (e.g. "iOS-27-2-iPhone19-4"),
# so make_device tries each until the device type is accepted.
RUNTIMES=$(xcrun simctl list runtimes -j | jq -r '[.runtimes[] | select(.isAvailable and .platform == "iOS")]
  | sort_by(.version | [scan("[0-9]+") | tonumber]) | reverse | .[].identifier')
echo "Runtimes: $RUNTIMES"

# Creates a fresh simulator of the newest device type whose name matches $1 and prints its UDID.
make_device() {
  local type rt udid
  type=$(xcrun simctl list devicetypes -j | jq -r --arg re "$1" '[.devicetypes[] | select(.name | test($re))]
    | sort_by(.name | [scan("[0-9]+") | tonumber]) | last | .identifier // empty')
  [ -n "$type" ] || return 1
  for rt in $RUNTIMES; do
    if udid=$(xcrun simctl create "shots-$RANDOM" "$type" "$rt" 2>/dev/null); then
      echo "Device: $type on $rt" >&2
      echo "$udid"; return 0
    fi
  done
  return 1
}

boot() {
  xcrun simctl boot "$1"
  xcrun simctl bootstatus "$1"
  xcrun simctl status_bar "$1" override --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
  xcrun simctl install "$1" "$BUNDLE"
}

shot() { xcrun simctl io "$1" screenshot --type=png "$OUT/$2.png"; echo "Saved $OUT/$2.png"; }

run_app() { # udid, extra launch args...
  local udid=$1; shift
  xcrun simctl terminate "$udid" $APP 2>/dev/null || true
  xcrun simctl launch "$udid" $APP -screenshotServer $SERVER "$@"
}

# ---- iPhone Pro: portrait light/dark, settings, landscape ----
PHONE=$(make_device '^iPhone [0-9]+ Pro$')
boot "$PHONE"
xcrun simctl ui "$PHONE" appearance light
run_app "$PHONE"; sleep 15; shot "$PHONE" player-light
xcrun simctl ui "$PHONE" appearance dark; sleep 4; shot "$PHONE" player-dark
xcrun simctl ui "$PHONE" appearance light
run_app "$PHONE" -screenshotSettings YES; sleep 12; shot "$PHONE" settings
run_app "$PHONE" -screenshotLandscape YES; sleep 12; shot "$PHONE" landscape
xcrun simctl ui "$PHONE" appearance dark
run_app "$PHONE" -screenshotLandscape YES; sleep 12; shot "$PHONE" landscape-dark
xcrun simctl shutdown "$PHONE"

# ---- iPhone Duo (foldable), if this Xcode has it ----
# The Duo simulator has two screens: the big inner one (LCD-1) and the outer cover screen (LCD).
# Powering one off and the other on is how it's folded and unfolded from the command line.
duo_shot() { xcrun simctl io "$DUO" screenshot --type=png --display="$2" "$OUT/$1.png"; echo "Saved $OUT/$1.png"; }
screen() { xcrun simctl io "$DUO" screenConfig --display="$1" power "$2"; }
duo_shots() {
  xcrun simctl io "$DUO" enumerate | grep -iE "screen|display|name|size|LCD" | head -40 || true
  # Unfolded: inner screen on, cover screen off.
  screen LCD-1 on; screen LCD off; sleep 3
  xcrun simctl ui "$DUO" appearance light
  run_app "$DUO"; sleep 15; duo_shot duo LCD-1
  xcrun simctl ui "$DUO" appearance dark; sleep 4; duo_shot duo-dark LCD-1
  # Folded: cover screen only.
  screen LCD on; screen LCD-1 off; sleep 6
  xcrun simctl ui "$DUO" appearance light; sleep 4; duo_shot duo-folded LCD
}
if DUO=$(make_device 'Duo'); then
  boot "$DUO"
  duo_shots || echo "::warning::iPhone Duo screenshots failed"
  xcrun simctl shutdown "$DUO" || true
else
  echo "::warning::No iPhone Duo simulator in this Xcode; skipping Duo screenshots"
fi
ls -la "$OUT"

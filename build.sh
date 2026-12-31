#!/bin/zsh
# Builds DualAudio and signs it. usage: ./build.sh [test]
# The menu app and the sender are signed with the "DualAudio Local Signing" identity when it exists
# (tools/make-signing-identity.sh creates it), so macOS keeps the permissions across rebuilds. Without it they are
# signed ad hoc and macOS asks again after every build.
cd "${0:A:h}"
IDENTITY="DualAudio Local Signing"
security find-identity -v -p codesigning | grep -q "$IDENTITY" || { echo "no \"$IDENTITY\" identity: signing ad hoc"; IDENTITY="-"; }
# MODULE_CACHE: a writable module cache directory, for sandboxed shells
CACHE=()
[[ -n "$MODULE_CACHE" ]] && CACHE=(-module-cache-path "$MODULE_CACHE")

set -e
mkdir -p DualAudio.app/Contents/MacOS DualAudioSpeaker.app/Contents/MacOS     # not in the repository
swiftc -O "${CACHE[@]}" Limiter.swift Calibration.swift Levels.swift Leveler.swift RestoreState.swift CaptureGate.swift CallDetector.swift CaptureWatchdog.swift MiniPresence.swift JitterBuffer.swift sender/tap.swift sender/main.swift -o DualAudioSender
# What runs on the second Mac is built for both processor kinds and for older systems than this one
universal() {       # universal <output> <source>...
  local out=$1; shift
  for arch in arm64 x86_64; do
    swiftc -O "${CACHE[@]}" -target $arch-apple-macos13.0 "$@" -o "$out.$arch"
  done
  lipo -create "$out.arm64" "$out.x86_64" -output "$out"
  rm "$out.arm64" "$out.x86_64"
}
universal DualAudioReceiver JitterBuffer.swift CallDetector.swift receiver/main.swift
swiftc -O "${CACHE[@]}" Calibration.swift Leveler.swift Levels.swift tools/calibrate/main.swift -o DualAudioCalibrate
swiftc -O "${CACHE[@]}" menubar.swift -o DualAudio.app/Contents/MacOS/DualAudio
universal DualAudioSpeaker.app/Contents/MacOS/DualAudioSpeaker speaker-menu.swift
codesign --force --sign - DualAudioSpeaker.app       # the button on the second Mac; `dualaudio.sh install-mini` puts it there
codesign --force --sign "$IDENTITY" DualAudioSender
codesign --force --sign "$IDENTITY" DualAudioCalibrate
codesign --force --sign "$IDENTITY" DualAudio.app
codesign --force --sign - DualAudioReceiver        # runs on the Mac mini, which does not know the identity
codesign --verify --verbose DualAudio.app 2>&1 | tail -1
codesign -dv DualAudio.app 2>&1 | grep -E "Authority|Signature" | head -2

if [[ "$1" == test ]]; then
  setopt pipefail               # a failed test must fail the script, not be hidden behind tail
  swiftc -O "${CACHE[@]}" JitterBuffer.swift Limiter.swift Calibration.swift Levels.swift Leveler.swift RestoreState.swift CaptureGate.swift CallDetector.swift CaptureWatchdog.swift MiniPresence.swift sender/tap.swift tests/main.swift -o "${TMPDIR:-/tmp}/audiotests"
  "${TMPDIR:-/tmp}/audiotests" | tail -3
fi

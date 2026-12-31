#!/bin/zsh
# One-time setup, run on the Mac that plays the sound (the main one).
# usage: ./setup.sh user@second-mac.local
# On the second Mac turn on Remote Login first: System Settings, General, Sharing.
set -e
cd "${0:A:h}"
target=$1
[[ "$target" == *@* ]] || { echo "usage: ./setup.sh user@second-mac.local"; exit 1; }

autoload -Uz is-at-least
is-at-least 14.2 "$(sw_vers -productVersion)" || { echo "macOS 14.2 or later is needed on this Mac"; exit 1; }
xcrun --find swiftc >/dev/null 2>&1 || { echo "Install the Command Line Tools first: xcode-select --install"; exit 1; }

key="$HOME/.ssh/id_dualaudio"
mkdir -p -m 700 "$HOME/.ssh"
[[ -f "$key" ]] || ssh-keygen -q -t ed25519 -N "" -C dualaudio -f "$key"
if ! ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=5 -i "$key" "$target" true 2>/dev/null; then
  echo "Copying the key to $target: it asks for that Mac's password once"
  ssh-copy-id -i "$key.pub" "$target"
fi

mkdir -p "$HOME/.dualaudio"
printf 'mini=%s\nport=5004\n' "$target" > "$HOME/.dualaudio/config"

# A fixed signing identity keeps the permissions across rebuilds. Without it macOS asks again after every build
./tools/make-signing-identity.sh || echo "No signing identity: building without it"
./build.sh
./dualaudio.sh install-mini ||
  echo "The button did not start: log in on the second Mac's screen, then run ./dualaudio.sh install-mini"

echo
echo "Done. Open DualAudio.app in this folder, switch it on and allow System Audio Recording."

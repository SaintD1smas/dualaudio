#!/bin/zsh
# DualAudio controller: MacBook (sender) + Mac mini (receiver) over Wi-Fi/LAN.
# The second Mac is named in ~/.dualaudio/config (mini=user@host, port=5004); setup.sh writes it.
# usage: dualaudio.sh on|off|install-mini|status|set <key> <value>|latency safe|fast|restore|calibrate [apply]|log
#        dualaudio.sh language [uk|en]
# keys: mini_db, local_db (per-device trim, dB, make the two Macs equally loud), boost_db (common gain 0..12 dB,
# limiter-protected), local_delay_ms, autolevel (0|1, automatic loudness leveling), latency (safe|fast),
# capture (auto|always: auto lets the capture sleep in silence, so meeting detectors do not see a call),
# route (native|blackhole: how the MacBook's sound is taken; native leaves the system's outputs alone).
# Hardware volume is pinned at 1.0 on both Macs; levels are digital.
DIR="${0:A:h}"
CTRL_DIR="$HOME/.dualaudio"
CONFIG="$CTRL_DIR/config"
MINI=$(sed -n 's/^mini=//p' "$CONFIG" 2>/dev/null)
PORT=$(sed -n 's/^port=//p' "$CONFIG" 2>/dev/null)
PORT=${PORT:-5004}
KEY="$HOME/.ssh/id_dualaudio"
CTRL="$CTRL_DIR/control"            # read by the sender every 0.25 s
mkdir -p "$CTRL_DIR"

# One SSH connection stays open for a minute and is reused: the menu asks for the status every few seconds,
# and a new login each time is slow and fills the mini's logs. ServerAlive: after a sleep of either Mac the kept
# connection is dead, and without it every command, and the panel with it, hung on it for minutes.
SSH_OPTS=(-o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=5
          -o ControlMaster=auto -o "ControlPath=$CTRL_DIR/ssh-%C" -o ControlPersist=60
          -o ServerAliveInterval=3 -o ServerAliveCountMax=2 -i "$KEY")
SSH=(ssh "${SSH_OPTS[@]}" "$MINI")
SCP=(scp -q "${SSH_OPTS[@]}")

[[ -f "$CTRL" ]] || printf "profile=2\nmini_db=0\nlocal_db=0\nboost_db=0\nlocal_delay_ms=155\nautolevel=0\nlatency=safe\ncapture=auto\nroute=native\nmini_ceiling_db=-6\nlocal_ceiling_db=-3\nmini_on=1\npause_calls=1\n" > "$CTRL"
# Profile 2: hardware volume is pinned at 1.0 on both Macs and every level is digital. Older files held trims
# that made up for the hardware caps (0.9 / 0.85), so they are reset to level (the by-ear balance was equal
# once the caps are counted). The delay is kept.
if ! grep -q '^profile=2' "$CTRL"; then
  old_delay=$(grep '^local_delay_ms=' "$CTRL" | cut -d= -f2)
  printf "profile=2\nmini_db=0\nlocal_db=0\nboost_db=0\nlocal_delay_ms=%s\nautolevel=0\nlatency=safe\ncapture=auto\nroute=native\nmini_ceiling_db=-6\nlocal_ceiling_db=-3\nmini_on=1\npause_calls=1\n" "${old_delay:-155}" > "$CTRL"
fi

typeset -A cfg
read_cfg() {
  cfg=()
  while IFS='=' read -r k v; do [[ -n "$k" ]] && cfg[$k]=$v; done < "$CTRL"
}
write_cfg() {
  printf "profile=2\nmini_db=%s\nlocal_db=%s\nboost_db=%s\nlocal_delay_ms=%s\nautolevel=%s\nlatency=%s\ncapture=%s\nroute=%s\nmini_ceiling_db=%s\nlocal_ceiling_db=%s\nmini_on=%s\npause_calls=%s\n" \
    "${cfg[mini_db]:-0}" "${cfg[local_db]:-0}" "${cfg[boost_db]:-0}" "${cfg[local_delay_ms]:-155}" \
    "${cfg[autolevel]:-0}" "${cfg[latency]:-safe}" "${cfg[capture]:-auto}" "${cfg[route]:-native}" "${cfg[mini_ceiling_db]:--6}" "${cfg[local_ceiling_db]:--3}" "${cfg[mini_on]:-1}" "${cfg[pause_calls]:-1}" > "$CTRL.tmp" && mv "$CTRL.tmp" "$CTRL"
}

# The sender needs the second Mac's address in numbers; the config may name it (mac-mini.local, or an ssh alias)
mini_ip() {
  local host=$(ssh -G "$MINI" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')
  [[ "$host" == <->.<->.<->.<-> ]] && { print -r -- "$host"; return }
  dscacheutil -q host -a name "$host" | awk '$1 == "ip_address:" { print $2; exit }'
}

# Waits until the sender has exited (it puts the MacBook's sound back on its way out); kills it if it hangs
stop_sender() {
  rm -f "$CTRL_DIR/keep"      # first: supervise.sh must not start it again
  pkill -TERM -x DualAudioSender 2>/dev/null
  for i in {1..30}; do pgrep -x DualAudioSender >/dev/null || return 0; sleep 0.1; done
  pkill -KILL -x DualAudioSender 2>/dev/null
  sleep 0.2
}
stop_receiver() {
  "${SSH[@]}" "killall -TERM DualAudioReceiver 2>/dev/null; sleep 1; killall -9 DualAudioReceiver 2>/dev/null; true"
}

# Starts the receiver on the mini (it must have been copied there)
start_receiver() {
  read_cfg
  # The mini's jitter buffer: 150 ms rides out Wi-Fi stalls (measured: pings to the mini reach ~100 ms when AWDL is
  # active and Screen Sharing is running; 120 ms ran dry about once a minute); 30 ms is for a wired mini only
  case "${cfg[latency]}" in
    fast) TARGET_MS=${TARGET_MS:-30} ;;
    *) TARGET_MS=${TARGET_MS:-150} ;;
  esac
  "${SSH[@]}" "cd ~/.dualaudio-mini || exit; mv -f receiver.log receiver.log.1 2>/dev/null; nohup ./DualAudioReceiver $PORT $TARGET_MS >receiver.log 2>&1 </dev/null &"
  # Keep the Mac mini awake while the receiver runs (caffeinate ends with the receiver); its screen may sleep
  "${SSH[@]}" 'sleep 1; nohup caffeinate -i -w $(pgrep -n -x DualAudioReceiver) >/dev/null 2>&1 </dev/null &'
}

# The language picked in the panel, passed on to the Mac mini, whose menu bar icon follows it
send_language() {
  local code=$(cat "$CTRL_DIR/language" 2>/dev/null)
  [[ "$code" == (uk|en) && -n "$MINI" ]] || return 0
  "${SSH[@]}" "mkdir -p ~/.dualaudio-mini && echo $code > ~/.dualaudio-mini/language"
}

# One on or off at a time: two overlapping starts left two senders running, each capturing the other's sound.
# `latency` is not locked: it runs `on` itself
if [[ "$1" == (on|off|revive) ]]; then
  zmodload zsh/system
  : >> "$CTRL_DIR/lock"
  if ! zsystem flock -t 60 "$CTRL_DIR/lock"; then
    [[ "$1" == revive ]] && exit 0
    echo "Dual Audio: warning, another on or off is still running"
  fi
fi

case "$1" in
on)
  [[ -n "$MINI" ]] || { echo "Dual Audio: FAILED, no second Mac set up: run ./setup.sh user@host"; exit 1; }
  MINI_IP=$(mini_ip)
  [[ -n "$MINI_IP" ]] || { echo "Dual Audio: FAILED, cannot find the address of $MINI"; exit 1; }
  # Leave microphone input alone so Handy can dictate into either local apps or Screen Sharing.
  rm -f "$CTRL_DIR/test"
  # Copied first, so that a failed copy leaves a running system alone; into the user's own folder, not /tmp, where
  # another account on the mini could have put a file of the same name. Beside the old file, then moved over it:
  # macOS may kill a program whose file was overwritten in place
  "${SSH[@]}" 'mkdir -p ~/.dualaudio-mini' &&
    "${SCP[@]}" "$DIR/DualAudioReceiver" "${MINI}:.dualaudio-mini/DualAudioReceiver.new" ||
    { echo "Dual Audio: FAILED, cannot copy the receiver to $MINI"; exit 1; }
  send_language
  stop_sender
  stop_receiver
  "${SSH[@]}" 'mv -f ~/.dualaudio-mini/DualAudioReceiver.new ~/.dualaudio-mini/DualAudioReceiver'
  start_receiver

  # The last run's log stays as sender.log.1: after a problem the log of the run that had it is still there
  [[ -s "$CTRL_DIR/sender.log" ]] && mv -f "$CTRL_DIR/sender.log" "$CTRL_DIR/sender.log.1"
  # The sender switches the system output to BlackHole itself and restores it on exit
  # supervise.sh runs it, starts it again if it dies (the log says how it died), and keeps this Mac awake while it runs
  : > "$CTRL_DIR/sender.log"
  print -r -- "$$.$RANDOM" > "$CTRL_DIR/keep"
  # setsid: a session of its own, so whatever cleans up after the caller (panel, terminal) does not take it along
  nohup perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or die' \
    "$DIR/supervise.sh" "$CTRL_DIR/keep" "$(<"$CTRL_DIR/keep")" "$DIR/DualAudioSender" "$MINI_IP" "$PORT" "$CTRL" >>"$CTRL_DIR/sender.log" 2>&1 </dev/null &

  # The sender prints its banner when it is really running; if it quits instead (for example without the
  # System Audio Recording permission), say so and make sure the MacBook has its sound back
  started=0
  for i in {1..40}; do
    sleep 0.25
    grep -q '^DualAudioSender:' "$CTRL_DIR/sender.log" && { started=1; break; }
    (( i < 6 )) || pgrep -x DualAudioSender >/dev/null || break     # it comes up through supervise.sh: give it 1.5 s
  done
  if (( ! started )); then
    stop_sender                 # also tells supervise.sh not to try again
    echo "Dual Audio: FAILED, the sender did not start:"
    tail -3 "$CTRL_DIR/sender.log"
    "$DIR/DualAudioSender" --restore
    exit 1
  fi
  "${SSH[@]}" 'pgrep -x DualAudioReceiver >/dev/null' || echo "Dual Audio: warning, the receiver on the mini is not running"
  echo "Dual Audio: ON (mini buffer ${TARGET_MS} ms)"
  ;;

off)
  rm -f "$CTRL_DIR/test"
  stop_sender
  # A sender that died without cleaning up leaves the silent BlackHole as the output: put it back
  "$DIR/DualAudioSender" --restore >/dev/null
  stop_receiver
  echo "Dual Audio: OFF"
  ;;

restore)
  "$DIR/DualAudioSender" --restore
  ;;

revive)
  # From the sender, when the mini has not answered for a while: after a restart there the receiver is gone
  [[ -n "$MINI" && -f "$CTRL_DIR/keep" ]] || exit 0               # switched off meanwhile
  [[ $("${SSH[@]}" 'pgrep -x DualAudioReceiver >/dev/null || echo gone' 2>/dev/null) == gone ]] || exit 0
  start_receiver
  echo "Dual Audio: the receiver on the mini was gone, started again"
  ;;

language)
  if [[ -n "$2" ]]; then
    [[ "$2" == (uk|en) ]] || { echo "usage: dualaudio.sh language uk|en"; exit 1; }
    print -r -- "$2" > "$CTRL_DIR/language"
  fi
  send_language
  ;;

install-mini)
  # The button in the second Mac's menu bar (speaker-menu.swift)
  send_language
  "${SSH[@]}" 'mkdir -p ~/Applications; pkill -x DualAudioSpeaker; rm -rf ~/Applications/DualAudioSpeaker.app' &&
    "${SCP[@]}" -r "$DIR/DualAudioSpeaker.app" "${MINI}:Applications/" &&
    "${SSH[@]}" 'open ~/Applications/DualAudioSpeaker.app' &&
    echo "Dual Audio: the button is in the menu bar of the second Mac"
  ;;

calibrate)
  # Plays a test sequence on both Macs and measures it with the MacBook's microphone (about 20 s): the delay between
  # the Macs, their levels and whether the mini's sound comes back as an echo. Plain `calibrate` only prints the
  # numbers; `calibrate apply` also sets local_delay_ms so the two Macs line up at the microphone (the levels are
  # reported, not changed: the mini is usually farther away, so its level at the microphone is not the level you want).
  pgrep -x DualAudioSender >/dev/null || { echo "ok=0"; echo "code=notOn"; echo "reason=Switch DualAudio on first"; exit 1; }
  # Anything playing now would drown the test. The meter (written four times a second) says what the MacBook plays
  # now; without a fresh meter the sender's last statistics line says what it hears (-120 dB: silence)
  heard=""
  if [[ -f "$CTRL_DIR/meter" ]] && (( $(date +%s) - $(stat -f %m "$CTRL_DIR/meter") < 3 )); then
    heard=$(sed -n 's/^peak_local_db=//p' "$CTRL_DIR/meter")
  else
    heard=$(grep -E '^sent=' "$CTRL_DIR/sender.log" | tail -1 | sed -E 's/.*captured=([-0-9.]+) dB.*/\1/')
  fi
  if [[ -n "$heard" ]] && awk -v v="$heard" 'BEGIN { exit !(v > -90) }'; then
    echo "ok=0"; echo "code=playing"; echo "reason=Something is playing. Pause it, wait 10 seconds and try again"
    exit 1
  fi
  out=$("$DIR/DualAudioCalibrate" "$CTRL_DIR"); rc=$?
  print -r -- "$out"
  [[ "$2" == apply && $rc -eq 0 ]] || exit $rc
  delay=$(print -r -- "$out" | sed -n 's/^delay_offset_ms=//p')
  # An echo or room noise can fake a large offset; only believable ones are applied
  if awk -v d="$delay" 'BEGIN { exit !(d > 80 || d < -80) }'; then
    echo "applied=none"; echo "code=offset"; echo "reason=An offset of $delay ms is too large to be believed"
    exit 3
  fi
  read_cfg
  cfg[local_delay_ms]=$(awk -v o="${cfg[local_delay_ms]:-155}" -v d="$delay" 'BEGIN { v = int(o + d + (d >= 0 ? 0.5 : -0.5)); if (v < 0) v = 0; if (v > 400) v = 400; print v }')
  write_cfg
  echo "applied_local_delay_ms=${cfg[local_delay_ms]}"
  ;;

status)
  sender=$(pgrep -x DualAudioSender >/dev/null && echo running || echo stopped)
  # One SSH round trip: the receiver's state, whether the button on the mini switched it off, whether another output
  # is chosen there, whether a call is on there, the last counters in its log
  remote=("${(@f)$("${SSH[@]}" 'pgrep -x DualAudioReceiver >/dev/null && echo running || echo stopped; test -f ~/.dualaudio-mini/off && echo 1 || echo 0; test -f ~/.dualaudio-mini/aside && echo 1 || echo 0; test -f ~/.dualaudio-mini/call && echo 1 || echo 0; grep "^packets=" ~/.dualaudio-mini/receiver.log | tail -1' 2>/dev/null)}")
  receiver=$remote[1]
  paused=$remote[2]
  aside=$remote[3]
  mini_call=$remote[4]
  last=$remote[5]
  # The log line reports the speakers' mute state (speakers_mute=0 means not muted) and the glitch counters
  flag=$(print -r -- "$last" | grep -o 'speakers_mute=[0-9]*' | cut -d= -f2)
  underruns=$(print -r -- "$last" | grep -o 'underruns=[0-9]*' | cut -d= -f2)
  late=$(print -r -- "$last" | grep -o 'late=[0-9]*' | cut -d= -f2)
  case "$flag" in
    0) muted=false ;;
    "") muted=unknown ;;
    *) muted=true ;;
  esac
  # A state file without a running sender means it died without restoring the MacBook's output
  leftover=false
  [[ -f "$CTRL_DIR/state" && $sender == stopped ]] && leftover=true
  persistent=""
  call=0
  elsewhere=0
  holder=""
  if [[ -f "$CTRL_DIR/meter" && $sender == running ]] && (( $(date +%s) - $(stat -f %m "$CTRL_DIR/meter") < 4 )); then
    persistent=$(sed -n 's/^persistent=//p' "$CTRL_DIR/meter" | tr -d ' ')
    call=$(sed -n 's/^call=//p' "$CTRL_DIR/meter" | tr -d ' ')
    elsewhere=$(sed -n 's/^elsewhere=//p' "$CTRL_DIR/meter" | tr -d ' ')
    # names with commas and spaces would break the key=value line: ', ' becomes '+'
    holder=$(sed -n 's/^holder=//p' "$CTRL_DIR/meter" | sed 's/, /+/g' | tr -d ' ')
  fi
  echo "sender=$sender mini_receiver=${receiver:-unreachable} mini_paused=${paused:-0} mini_aside=${aside:-0} mini_call=${mini_call:-0} mini_muted=$muted mini_underruns=$underruns mini_late=$late leftover=$leftover persistent=$persistent call=${call:-0} elsewhere=${elsewhere:-0} holder=$holder"
  cat "$CTRL"
  ;;

set)
  # A latency mode changes the buffers on both Macs together, so it has its own command
  [[ "$2" == latency ]] && exec "$0" latency "$3"
  read_cfg
  if [[ "$2" == route ]]; then
    # native: the MacBook's own volume keys, nothing about the system's outputs changed. blackhole: the older way
    # (BlackHole as the silent default output). Takes effect at the next start.
    [[ "$3" == native || "$3" == blackhole ]] || { echo "usage: dualaudio.sh set route native|blackhole"; exit 1; }
    cfg[route]=$3
    write_cfg
    cat "$CTRL"
    exit 0
  fi
  if [[ "$2" == capture ]]; then
    # auto: capture only while something plays (meeting detectors then do not take DualAudio for a call);
    # always: capture all the time (the very start of every sound is kept)
    [[ "$3" == auto || "$3" == always ]] || { echo "usage: dualaudio.sh set capture auto|always"; exit 1; }
    cfg[capture]=$3
    write_cfg
    cat "$CTRL"
    exit 0
  fi
  # The sender has a limiter, so levels can go above 0 dB. Keep each key in the range the sender accepts.
  case "$2" in
    boost_db) lo=0; hi=12 ;;
    mini_db|local_db) lo=-40; hi=12 ;;
    local_delay_ms) lo=0; hi=1000 ;;
    autolevel) lo=0; hi=1 ;;
    mini_ceiling_db|local_ceiling_db) lo=-24; hi=0 ;;
    mini_on|pause_calls) lo=0; hi=1 ;;
    *) echo "unknown key: $2 (mini_db, local_db, boost_db, local_delay_ms, autolevel, latency, capture, route, mini_ceiling_db, local_ceiling_db, mini_on, pause_calls)"; exit 1 ;;
  esac
  # awk reads a word as 0 and compares it as a string: "abc" or "3dB" ended up as the maximum
  [[ "$3" =~ '^[-+]?[0-9]*[.]?[0-9]+$' ]] || { echo "not a number: $3"; exit 1; }
  [[ "$2" == local_delay_ms ]] && whole=1 || whole=0
  cfg[$2]=$(awk -v v="$3" -v lo="$lo" -v hi="$hi" -v whole="$whole" 'BEGIN { v += 0; if (whole) v = int(v + 0.5); if (v < lo) v = lo; if (v > hi) v = hi; print v }')
  write_cfg
  cat "$CTRL"
  ;;

latency)
  # safe: the mini buffers 150 ms and the MacBook waits 155 ms, which survives Wi-Fi stalls but puts the sound
  #       about 190 ms behind the picture in video. fast: 30 ms / 35 ms, for a mini on Ethernet (fine-tune the
  #       delay by ear afterwards).
  case "$2" in
    safe) base=155 ;;
    fast) base=35 ;;
    *) echo "usage: dualaudio.sh latency safe|fast"; exit 1 ;;
  esac
  read_cfg
  # What the calibration (or the ear) added to the old mode's delay belongs to the room and stays
  [[ "${cfg[latency]:-safe}" == fast ]] && old_base=35 || old_base=155
  cfg[local_delay_ms]=$(awk -v d="${cfg[local_delay_ms]:-$old_base}" -v o="$old_base" -v b="$base" 'BEGIN { v = b + d - o; print (v < 0 ? 0 : v) }')
  cfg[latency]=$2
  write_cfg
  cat "$CTRL"
  # The receiver reads its buffer size at start, so a running system is restarted
  if pgrep -x DualAudioSender >/dev/null; then "$0" on; fi
  ;;

log)
  echo "== sender =="; tail -4 "$CTRL_DIR/sender.log" 2>/dev/null
  echo "== mini receiver =="; "${SSH[@]}" 'tail -4 ~/.dualaudio-mini/receiver.log' 2>/dev/null
  ;;

*)
  echo "usage: dualaudio.sh on|off|install-mini|status|set <key> <value>|latency safe|fast|restore|calibrate [apply]|log"
  exit 1
  ;;
esac

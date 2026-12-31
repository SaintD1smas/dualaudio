#!/bin/zsh
# Runs the sender and starts it again if it dies (on 29.12 it vanished with no trace and stayed off for 19 hours).
# usage: supervise.sh <keep-file> <token> <command> [args...]
# It stops when the command exits by itself with status 0 (switched off: SIGTERM, SIGINT), or when the keep file
# no longer holds the token (dualaudio.sh removes it before every stop, so `off` is never fought).
keep=$1 token=$2
shift 2
trap '' HUP
setopt no_bg_nice          # zsh lowers the priority of background jobs: once (dualaudio.sh did) is enough

wanted() { [[ "$(cat "$keep" 2>/dev/null)" == "$token" ]] }
say() { print -r -- "$(date +%H:%M:%S) $1" }

deaths=()
while wanted; do
  "$@" &
  pid=$!
  wanted || kill $pid 2>/dev/null     # switched off between the check and the start
  # On mains power, keeps this Mac from idle sleep while the sender runs (its screen may sleep); ends with it.
  # On battery it sleeps as usual: DualAudio must not drain it in silence
  caffeinate -s -w $pid >/dev/null 2>&1 &
  wait $pid
  code=$?
  (( code == 0 )) && break
  wanted || break
  # 128 + the signal that killed it, or the exit code. Five deaths in 10 minutes: something is broken, stop trying
  now=$(date +%s)
  recent=($now)
  for t in $deaths; do (( now - t < 600 )) && recent+=$t; done
  deaths=($recent)
  if (( ${#deaths} >= 5 )); then
    say "the sender died (exit $code) for the 5th time in 10 minutes: giving up"
    break
  fi
  say "the sender died (exit $code): starting it again"
  sleep 2
done

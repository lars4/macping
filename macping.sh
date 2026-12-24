#!/bin/bash
# macping - ask your Mac over Telegram whether it is online and plugged in.
#
# Answers messages from ONE Telegram chat (CHAT_ID):
#   /status (or any text)  power, battery, CPU and RAM compared with your normal range
#   /history               last 24 hours, last 7 days and recent events
#   /location              position via CoreLocation (Wi-Fi), IP geolocation as fallback
#   /watch, /stop          guard mode: regular pings, unplug alert and alarm
#   /help                  list of commands
#
# Config: ~/.macping/config containing BOT_TOKEN=... and CHAT_ID=...
# Optional: HEARTBEAT_URL=... and HEARTBEAT_KEY=... (see "Silence alarm" in the README)
#
# Four processes share the work, so a slow network never delays the alarm:
#   main     receives and answers messages, one at a time
#   sampler  measures CPU, RAM and battery and keeps the history
#   watcher  checks the power source every second, rings the alarm
#   sender   delivers alerts and pings, and retries until they have arrived
# With HEARTBEAT_URL set there is a fifth one:
#   heart    checks in with your server every minute while watch mode is on
#
# Written for the bash 3.2 and awk that ship with macOS.

export LC_ALL=C
umask 077

DIR="$HOME/.macping"
CONFIG="${MACPING_CONFIG:-$DIR/config}"
API_BASE="${MACPING_API:-https://api.telegram.org}"

# Settings
INTERVAL="${INTERVAL:-30}"                # seconds between CPU/RAM samples
WINDOW="${WINDOW:-600}"                   # "now" = average of this many seconds (10 min)
USUAL_DAYS="${USUAL_DAYS:-7}"             # days that define your normal range
USUAL_MIN="${USUAL_MIN:-36}"              # 10-min blocks needed before judging (6 h)
KEEP_DAYS="${KEEP_DAYS:-30}"              # days of history to keep
GAP="${GAP:-150}"                         # no sample for this long = asleep or off
WATCH_INTERVAL="${WATCH_INTERVAL:-300}"   # watch-mode ping interval in seconds (5 min)
WATCH_KEEP_AWAKE="${WATCH_KEEP_AWAKE:-1}" # 1 = no idle sleep while watch mode is on
POLL="${POLL:-1}"                         # seconds between power source checks
LOW_BATTERY="${LOW_BATTERY-20 10}"        # warn at these battery levels (%), empty = never
HEART_EVERY="${HEART_EVERY:-60}"          # seconds between check-ins with your server
ALIVE_MAX="${ALIVE_MAX:-900}"             # alert when a watched program is silent this long (15 min)

# Alarm (rings while unplugged in watch mode; volume rises step by step)
ALARM_SOUND="${ALARM_SOUND:-/System/Library/Sounds/Sosumi.aiff}"
ALARM_START="${ALARM_START:-10}"                 # volume (%) during the first step
ALARM_STEP="${ALARM_STEP:-10}"                   # volume increase (%) per step
ALARM_STEP_SECONDS="${ALARM_STEP_SECONDS:-30}"   # length of one step in seconds
ALARM_MAX="${ALARM_MAX:-100}"                    # volume cap (%)

# Files
STATE="$DIR/msg_ids"             # messages to delete when the next one arrives
SAMPLES="$DIR/samples"           # recent samples:  epoch cpu ram battery on_ac
HISTORY="$DIR/history"           # 10-min blocks:   epoch cpu cpu_max ram ram_max battery n
EVENTS="$DIR/events"             # start end type   (unplug plug sleep off stopped net)
LAST_SEEN="$DIR/last_seen"       # epoch of the last sample, to notice gaps
OUTBOX="$DIR/outbox"             # alerts that still have to be delivered
CHAT_LOCK="$DIR/chat.lock"       # only one process at a time changes the chat
PID_FILE="$DIR/pid"
WATCH_FILE="$DIR/watch"          # exists while watch mode is on (holds the start time)
BEAT_FILE="$DIR/beat"            # epoch of the last watch-mode message
LOW_FILE="$DIR/low"              # lowest battery level already warned about
HEART_FILE="$DIR/heart"          # epoch of the last check-in your server has confirmed
ALIVE_DIR="$DIR/alive"           # one file per watched program, touched by that program
LOC_APP="$DIR/MacPingLoc.app"
AUDIO_OUT="$DIR/audio-out"       # CoreAudio helper: forces the built-in speakers
ALARM_FLAG="$DIR/alarm"          # exists while the alarm runs (holds the loop's PID)
ALARM_VOL_SAVE="$DIR/alarm.vol"  # your volume/mute state, restored afterwards
ALARM_AUDIO_SAVE="$DIR/alarm.audio"  # previous output device, restored afterwards
BLOCK=600                        # length of one history block in seconds

# ----------------------------------------------------------------- Helpers --

now() { date +%s; }

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >&2; }

# Log a recurring problem only when it changes, so err.log stays readable.
LAST_LOG=""
log_once() { [ "$*" = "$LAST_LOG" ] || log "$*"; LAST_LOG="$*"; }

is_num() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }

# First line of a file if it is a number, otherwise $2.
read_num() {
  local v=""
  [ -f "$1" ] && read -r v < "$1"
  if is_num "$v"; then echo "$v"; else echo "$2"; fi
}

# put FILE TEXT: replace a file in one step, so readers never see half of it.
put() { printf '%s\n' "$2" > "$1.$ROLE.new" && mv -f "$1.$ROLE.new" "$1"; }

# 8100 -> "2 h 15 min"
dur() {
  local s=$1
  if   [ "$s" -lt 60 ];    then echo "$s s"
  elif [ "$s" -lt 3600 ];  then echo "$(( s / 60 )) min"
  elif [ "$s" -lt 86400 ]; then echo "$(( s / 3600 )) h $(( s % 3600 / 60 )) min"
  else echo "$(( s / 86400 )) d $(( s % 86400 / 3600 )) h"
  fi
}

# Epoch -> "14:02" (today) or "22 Dec 14:02"
when() {
  if [ "$(date -r "$1" +%Y%m%d)" = "$(date +%Y%m%d)" ]; then date -r "$1" +%H:%M
  else date -r "$1" '+%d %b %H:%M'; fi
}

# Is PID $1 alive and does its command line contain $2? (PIDs get reused.)
pid_is() {
  is_num "$1" || return 1
  case "$(ps -o command= -p "$1" 2>/dev/null)" in *"$2"*) return 0 ;; esac
  return 1
}

# Stop a process of ours and what it is running. The parent goes first, so it
# cannot start anything new or complain about its child.
stop_tree() {
  local kids
  kids=$(pgrep -P "$1")
  # shellcheck disable=SC2086
  kill "$1" $kids 2>/dev/null
}

# ---------------------------------------------------------------- Telegram --

# tg METHOD [curl args]: raw API call. The URL goes in through stdin, because
# command-line arguments (and with them the token) are visible to every user.
tg() {
  local method=$1; shift
  printf 'url = "%s/bot%s/%s"\n' "$API_BASE" "$BOT_TOKEN" "$method" |
    curl -K - -s --connect-timeout 10 --max-time 15 "$@"
}

# Sort an answer: 0 = ok, 1 = temporary (retry later), 2 = Telegram refused it.
verdict() {
  case "$1" in
    '{"ok":true'*)                                     return 0 ;;
    *'"error_code":429'*|*'"error_code":5'[0-9][0-9]*) return 1 ;;
    '{"ok":false'*)                                    return 2 ;;
    *)                                                 return 1 ;;  # offline, hotel Wi-Fi page ...
  esac
}

describe() { echo "$1" | sed -E 's/.*"description":"([^"]*)".*/\1/' | cut -c1-200; }

# call METHOD [curl args]: API call with up to three attempts. Answer in $BODY.
call() {
  local try rc
  for try in 1 2 3; do
    BODY=$(tg "$@")
    verdict "$BODY"; rc=$?
    [ $rc -eq 1 ] || break
    [ "$try" -lt 3 ] && sleep $(( try * 2 ))
  done
  [ $rc -eq 2 ] && log_once "Telegram refused $1: $(describe "$BODY")"
  return $rc
}

chat_lock() {
  local n=0
  until mkdir "$CHAT_LOCK" 2>/dev/null; do
    n=$(( n + 1 ))
    [ $n -gt 900 ] && { log "chat lock was stuck, taking it over"; return; }
    sleep 0.2
  done
}
chat_unlock() { rmdir "$CHAT_LOCK" 2>/dev/null; }

# Remember a message so it is removed when the next one arrives.
track() { is_num "$1" && echo "$1" >> "$STATE"; }

track_sent() { track "$(echo "$BODY" | grep -o '"message_id":[0-9]*' | head -1 | cut -d: -f2)"; }

# Delete messages. An ID is only forgotten once Telegram has dealt with it.
forget() {
  local ids id rc
  ids=$(echo "$*" | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -un | tail -100)
  [ -n "$ids" ] || return 0
  call deleteMessages -d "chat_id=$CHAT_ID" -d "message_ids=[$(echo "$ids" | paste -sd, -)]"; rc=$?
  if [ $rc -eq 2 ]; then      # one bad ID can block the whole list: go one by one
    for id in $ids; do call deleteMessage -d "chat_id=$CHAT_ID" -d "message_id=$id"; done
    rc=0
  fi
  [ $rc -eq 0 ] || return 1
  put "$STATE.del" "$ids"
  grep -vxF -f "$STATE.del" "$STATE" > "$STATE.new"
  mv -f "$STATE.new" "$STATE"
  rm -f "$STATE.del"
}

REQUEST_ID=""    # the message being answered

# post TEXT [LAT LON [ACCURACY]]: send a new message, THEN delete the old ones.
# If sending fails, the chat keeps what it had. Returns like call().
post() {
  local old rc
  chat_lock
  # Your message goes away together with the old answers.
  track "$REQUEST_ID"; REQUEST_ID=""
  old=$(tail -100 "$STATE" 2>/dev/null | tr '\n' ' ')
  call sendMessage -d "chat_id=$CHAT_ID" -d "disable_web_page_preview=true" --data-urlencode "text=$1"; rc=$?
  if [ $rc -eq 0 ]; then
    track_sent
    if [ -n "$3" ]; then
      call sendLocation -d "chat_id=$CHAT_ID" -d "latitude=$2" -d "longitude=$3" \
        ${4:+-d "horizontal_accuracy=$4"} && track_sent
    fi
    forget "$old"
  fi
  chat_unlock
  return $rc
}

# alert TEXT: hand a message to the sender, which delivers it as soon as
# Telegram can be reached. Never blocks. $ROLE keeps the file names unique.
ALERT_NO=0
alert() {
  local f
  ALERT_NO=$(( ALERT_NO + 1 ))
  f="$(now).$(printf '%04d' "$ALERT_NO").$ROLE"
  printf '%s\n' "$1" > "$OUTBOX/.$f" && mv -f "$OUTBOX/.$f" "$OUTBOX/$f"
}

# ------------------------------------------------------------ Measurements --

power_src() { pmset -g batt | head -1 | sed -E "s/.*'(.*)'.*/\1/"; }

battery_line() { pmset -g batt | sed -n 2p | sed -E 's/.*id=[0-9]*[)][[:space:]]*//'; }

# "<cpu %> <ram %>", or nothing if a value cannot be read or is implausible.
# CPU = 100 - idle over a real 1 s interval (second sample of top).
# RAM = app memory + wired + compressed, as Activity Monitor's "Memory Used".
reading() {
  local idle total
  idle=$(top -l 2 -n 0 -s 1 2>/dev/null | grep '^CPU usage' | tail -1 |
         sed -nE 's/.* ([0-9.]+)% idle.*/\1/p')
  total=$(sysctl -n hw.memsize 2>/dev/null)
  vm_stat 2>/dev/null | awk -v idle="$idle" -v total="$total" '
    NR==1 { for (i=1; i<NF; i++) if ($i=="of") ps=$(i+1)+0 }
    { v=$NF+0 }
    /^Pages active/                 { act=v }
    /^Anonymous pages/              { anon=v }
    /^Pages purgeable/              { purge=v }
    /^Pages wired down/             { wired=v }
    /^Pages occupied by compressor/ { comp=v }
    END {
      if (idle=="" || total+0<=0 || ps<=0 || wired<=0) exit
      app = (anon>0) ? anon-purge : act
      cpu = 100-idle; ram = (app+wired+comp)*ps*100/total
      if (cpu<0 || cpu>100 || ram<=0) exit
      if (ram>100) ram=100
      printf "%.1f %.1f\n", cpu, ram
    }'
}

boot_time() { sysctl -n kern.boottime 2>/dev/null | sed -nE 's/.*[{ ]sec = ([0-9]+).*/\1/p'; }

add_event() { echo "$1 $2 $3" >> "$EVENTS"; }

# Condense finished 10-min blocks from the samples into the history. Works from
# the files alone, so a restart in between loses nothing.
rollup() {
  local t=$1 last new
  last=$(tail -1 "$HISTORY" 2>/dev/null | cut -d' ' -f1)
  new=$(awk -v b=$BLOCK -v last="${last:-0}" -v now="$t" '
    NF==5 {
      k = int($1/b)*b
      if (k<=last || k+b>now) next
      n[k]++; c[k]+=$2; r[k]+=$3; bat[k]=$4
      if ($2>cm[k]) cm[k]=$2
      if ($3>rm[k]) rm[k]=$3
    }
    END { for (k in n) printf "%d %.1f %.1f %.1f %.1f %s %d\n", k, c[k]/n[k], cm[k], r[k]/n[k], rm[k], bat[k], n[k] }
  ' "$SAMPLES" 2>/dev/null | sort -n)
  [ -n "$new" ] || return 0
  echo "$new" >> "$HISTORY"
  awk -v c=$(( t - KEEP_DAYS * 86400 )) '$1>=c' "$HISTORY" > "$HISTORY.new" && mv -f "$HISTORY.new" "$HISTORY"
  awk -v c=$(( t - 7200 )) 'NF==5 && $1>=c' "$SAMPLES" > "$SAMPLES.new" && mv -f "$SAMPLES.new" "$SAMPLES"
}

# battery_warning PERCENT ON_AC: one message per level while unplugged. Plugging in
# starts over; the file makes sure that a restart does not repeat a warning.
battery_warning() {
  local told level hit=""
  is_num "$1" || return 0
  if [ "$2" = 1 ]; then rm -f "$LOW_FILE"; return 0; fi
  told=$(read_num "$LOW_FILE" 101)
  for level in $LOW_BATTERY; do
    if [ "$1" -le "$level" ] && [ "$level" -lt "$told" ]; then hit=$level; told=$level; fi
  done
  [ -n "$hit" ] || return 0
  put "$LOW_FILE" "$hit"
  alert "🪫 Battery at $1%, and the Mac is not plugged in"
}

# Other programs can be watched too: each one touches a file in $ALIVE_DIR regularly.
# The file's name is what you see in Telegram, its first line says "ok" or "problem".
# Delete the file to stop watching.

mtime() { stat -f %m "$1" 2>/dev/null; }

# alive_check NOW AWAKE_SINCE: one message when a program falls silent or reports a
# problem, one when it is back. Time asleep does not count: nothing can run then.
alive_check() {
  local f name beat since word told
  for f in "$ALIVE_DIR"/*; do
    [ -f "$f" ] || continue
    name=${f##*/}
    beat=$(mtime "$f"); is_num "$beat" || continue
    word=""; read -r word < "$f"
    told=""; [ -f "$ALIVE_DIR/.told.$name" ] && read -r told < "$ALIVE_DIR/.told.$name"
    since=$beat; [ "$2" -gt "$since" ] && since=$2
    if [ $(( $1 - since )) -gt "$ALIVE_MAX" ]; then
      [ "$told" = silent ] && continue
      echo silent > "$ALIVE_DIR/.told.$name"
      alert "⚠️ $name: no sign of life since $(when "$beat")"
    elif [ $(( $1 - beat )) -gt "$ALIVE_MAX" ]; then
      continue     # just woke up, give it time
    elif [ "$word" = problem ]; then
      [ "$told" = problem ] && continue
      echo problem > "$ALIVE_DIR/.told.$name"
      alert "⚠️ $name is running but reports a problem"
    elif [ -n "$told" ]; then
      rm -f "$ALIVE_DIR/.told.$name"
      alert "✅ $name is working again"
    fi
  done
  for f in "$ALIVE_DIR"/.told.*; do
    [ -f "$f" ] && [ ! -f "$ALIVE_DIR/${f##*/.told.}" ] && rm -f "$f"
  done
  return 0
}

# One line per watched program for /status.
alive_lines() {
  local f beat word
  for f in "$ALIVE_DIR"/*; do
    [ -f "$f" ] || continue
    beat=$(mtime "$f"); is_num "$beat" || continue
    word=""; read -r word < "$f"
    if   [ $(( $(now) - beat )) -gt "$ALIVE_MAX" ]; then echo "⚠️ ${f##*/}: silent since $(when "$beat")"
    elif [ "$word" = problem ]; then echo "⚠️ ${f##*/}: reports a problem"
    else echo "🟢 ${f##*/} is working"; fi
  done
}

sampler_loop() {
  ROLE=sampler
  local t prev r pct ac kind first=1 failed=0 awake
  awake=$(now)
  while kill -0 "$MAIN" 2>/dev/null; do
    r=$(reading)
    t=$(now)
    # A hole since the last sample means the Mac was asleep, off, or macping stopped.
    prev=$(read_num "$LAST_SEEN" "$t")
    if [ $(( t - prev )) -gt "$GAP" ]; then
      awake=$t
      if   [ "$(boot_time)" -gt "$prev" ] 2>/dev/null; then kind=off
      elif [ -n "$first" ]; then kind=stopped
      else kind=sleep; fi
      add_event "$prev" "$t" "$kind"
      if [ -f "$WATCH_FILE" ] && [ -z "$first" ]; then
        alert "💤 The Mac was asleep $(when "$prev")–$(when "$t"), nothing was watched during that time"
      fi
    fi
    first=""
    put "$LAST_SEEN" "$t"
    pct=$(battery_line | grep -o '^[0-9]*%' | tr -d '%')
    if [ "$(power_src)" = "AC Power" ]; then ac=1; else ac=0; fi
    battery_warning "$pct" "$ac"
    alive_check "$t" "$awake"
    if [ -n "$r" ]; then
      failed=0
      echo "$t $r ${pct:--} $ac" >> "$SAMPLES"
    else
      failed=$(( failed + 1 ))
      [ $failed -eq 5 ] && log "CPU/RAM cannot be read (top or vm_stat gave no usable output)"
    fi
    rollup "$t"
    sleep "$INTERVAL"
  done
}

# ------------------------------------------------------------------ Status --

# metric NAME COLUMN CURRENT: current value, verdict, normal range, last 24 h.
metric() {
  local name=$1 col=$2 cur=$3 t range day
  t=$(now)
  # Normal range = the middle 80 % of all blocks of the last days.
  range=$(awk -v c=$(( t - USUAL_DAYS * 86400 )) -v f="$col" '$1>=c {print $f}' "$HISTORY" 2>/dev/null |
    sort -n | awk -v cur="$cur" -v min="$USUAL_MIN" '
      { v[NR]=$1 }
      END {
        if (NR<min) { printf "learning %d", NR; exit }
        lo=v[int((NR-1)*0.1)+1]; hi=v[int((NR-1)*0.9)+1]; mid=v[int((NR-1)*0.5)+1]
        # Outside the range AND clearly away from the middle, so noise is not news.
        if      (cur>hi && cur-mid>=5) s="▲ higher than usual"
        else if (cur<lo && mid-cur>=5) s="▼ lower than usual"
        else s="● normal"
        printf "%s|%.0f–%.0f%%", s, lo, hi
      }')
  # Average and highest single sample of the last 24 h, including the running block.
  day=$( { awk -v c=$(( t - 86400 )) -v f="$col" '$1>=c {print $1, $f, $(f+1), $7}' "$HISTORY" 2>/dev/null
           awk -v c=$(( t / BLOCK * BLOCK )) -v f=$(( col / 2 + 1 )) 'NF==5 && $1>=c {print $1, $f, $f, 1}' "$SAMPLES" 2>/dev/null
         } | awk '{ s+=$2*$4; n+=$4; if ($3+0>m+0) { m=$3; at=$1 } } END { if (n) printf "%.0f %.0f %d", s/n, m, at }')
  case "$range" in
    learning*)
      printf '%s %.0f%%\n' "$name" "$cur"
      echo "   still learning what is normal, ready in about $(dur $(( (USUAL_MIN - ${range#learning }) * BLOCK )))" ;;
    *)
      printf '%s %.0f%% %s\n' "$name" "$cur" "${range%%|*}"
      echo "   usually ${range#*|}" ;;
  esac
  if [ -n "$day" ]; then
    # shellcheck disable=SC2086
    set -- $day
    echo "   last 24 h: average $1%, peak $2% ($(when "$3"))"
  fi
}

# CPU and RAM block: average of the last 10 minutes, put into perspective.
usage() {
  local t cur span cpu ram out
  t=$(now)
  cur=$(awk -v c=$(( t - WINDOW )) -v iv="$INTERVAL" '
    NF==5 && $1>=c { n++; a+=$2; b+=$3 }
    END { if (n) printf "%.1f %.1f %d", a/n, b/n, int(n*(iv+3)/60+0.5) }' "$SAMPLES" 2>/dev/null)
  if [ -n "$cur" ]; then
    read -r cpu ram span <<< "$cur"
    [ "$span" -lt 1 ] && span=1
    [ "$span" -gt $(( WINDOW / 60 )) ] && span=$(( WINDOW / 60 ))
    echo "📊 Average of the last $span min"
  else                       # just woken up or started: measure right now
    cur=$(reading)
    [ -n "$cur" ] || { echo "📊 CPU/RAM could not be read just now"; return; }
    read -r cpu ram <<< "$cur"
    echo "📊 Right now (Mac just woke up or started)"
  fi
  out=$(metric CPU 2 "$cpu"); echo "$out"
  case "$out" in
    *'▲'*) ps -A -c -r -o pcpu= -o comm= 2>/dev/null | head -1 |
             awk '{ p=$1; $1=""; if (p>=5) printf "   busiest app:%s (%.0f%% of one core)\n", $0, p }' ;;
  esac
  metric RAM 4 "$ram"
}

# power_since plug|unplug: how long this power state has lasted, if known.
power_since() {
  local at end kind
  read -r at end kind <<< "$(awk '$3=="plug" || $3=="unplug"' "$EVENTS" 2>/dev/null | tail -1)"
  [ "$kind" = "$1" ] && echo " since $(when "$at") ($(dur $(( $(now) - end ))))"
}

status() {
  local batt boot t asleep
  t=$(now)
  echo "✅ Online · $(date '+%d %b %H:%M:%S')"
  if [ "$(power_src)" = "AC Power" ]; then echo "🔌 On AC power$(power_since plug)"
  else echo "🔋 NOT on AC power$(power_since unplug)"; fi
  # "82%; discharging; 3:10 remaining present: true" -> "82%, discharging, 3:10 left"
  batt=$(battery_line | sed -E 's/ present:.*//; s/;? *\(no estimate\)//; s/; 0:00 remaining//; s/ remaining/ left/; s/; */, /g')
  [ -n "$batt" ] && echo "Battery $batt"
  alive_lines
  echo
  usage
  echo
  boot=$(boot_time)
  is_num "$boot" && echo "⏱ Up $(dur $(( t - boot )))"
  asleep=$(awk -v c=$(( t - 86400 )) '($3=="sleep"||$3=="off"||$3=="stopped") && $2>=c {
      d += $2 - (($1<c) ? c : $1) } END { if (d) print d }' "$EVENTS" 2>/dev/null)
  [ -n "$asleep" ] && echo "💤 No data for $(dur "$asleep") of the last 24 h (asleep or off)"
  return 0
}

# ----------------------------------------------------------------- History --

# spark COLUMN: one bar per hour for the last 24 h, "·" = no data.
spark() {
  awk -v from=$(( $(now) - 86400 )) -v f="$1" '
    BEGIN { split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", bar, " ") }
    $1>=from && $f!="-" { h=int(($1-from)/3600); if (h>23) h=23; s[h]+=$f; n[h]++ }
    END {
      for (h=0; h<24; h++) if (n[h]) { v=s[h]/n[h]; if (!any || v<lo) lo=v; if (!any || v>hi) hi=v; any=1 }
      if (!any) { print "no data yet"; exit }
      for (h=0; h<24; h++) {
        if (!n[h]) { out=out "·"; continue }
        out=out bar[(hi-lo<1) ? 1 : 1+int((s[h]/n[h]-lo)/(hi-lo)*7+0.5)]
      }
      printf "%s %.0f–%.0f%%", out, lo, hi
    }' "$HISTORY" 2>/dev/null || echo "no data yet"
}

# Events of the last 7 days. macOS wakes up briefly during a long sleep; those
# pieces are merged into one line.
recent_events() {
  local s e k
  awk -v c=$(( $(now) - 604800 )) '
    $2<c { next }
    $3=="sleep" { if (ps!="" && $1-pe<300) { pe=$2; next }
                  if (ps!="") print ps, pe, "sleep"; ps=$1; pe=$2; next }
    { print }
    END { if (ps!="") print ps, pe, "sleep" }' "$EVENTS" 2>/dev/null | sort -n | tail -12 |
  while read -r s e k; do
    case "$k" in
      unplug)  echo "$(when "$s") 🔋 unplugged" ;;
      plug)    echo "$(when "$s") 🔌 plugged in" ;;
      sleep)   echo "$(when "$s") 💤 asleep for $(dur $(( e - s )))" ;;
      off)     echo "$(when "$s") ⏻ off or restarted, $(dur $(( e - s )))" ;;
      stopped) echo "$(when "$s") ⏸ macping not running, $(dur $(( e - s )))" ;;
      net)     echo "$(when "$s") 📡 no internet for $(dur $(( e - s )))" ;;
    esac
  done
}

history_text() {
  local t today i from line events h m s
  t=$(now)
  echo "📈 Last 24 hours, one bar per hour, newest on the right"
  echo "CPU $(spark 2)"
  echo "RAM $(spark 4)"
  [ "$(tail -1 "$HISTORY" 2>/dev/null | cut -d' ' -f6)" = "-" ] || echo "Battery $(spark 6)"
  echo "(· = asleep, off or no data)"
  echo
  echo "🗓 Last 7 days"
  read -r h m s <<< "$(date '+%H %M %S')"
  today=$(( t - 10#$h * 3600 - 10#$m * 60 - 10#$s ))
  for i in 0 1 2 3 4 5 6; do
    from=$(( today - i * 86400 ))
    line=$(awk -v a="$from" -v b=$(( from + 86400 )) -v bl=$BLOCK '
      $1>=a && $1<b { w+=$7; c+=$2*$7; r+=$4*$7; n++; if ($3+0>m+0) m=$3 }
      END { if (n) printf "CPU %.0f%% (peak %.0f%%) · RAM %.0f%% · awake %.0f h", c/w, m, r/w, n*bl/3600 }' "$HISTORY" 2>/dev/null)
    [ -n "$line" ] && echo "$(date -r $(( from + 43200 )) '+%a %d'): $line"
  done
  echo
  echo "🔔 Events"
  events=$(recent_events)
  echo "${events:-none in the last 7 days}"
}

# ------------------------------------------------------------------- Alarm --

set_volume() { osascript -e "set volume output volume $1 without output muted" >/dev/null 2>&1; }

alarm_running() { [ -f "$ALARM_FLAG" ] && kill -0 "$(read_num "$ALARM_FLAG" x)" 2>/dev/null; }

force_speakers() {
  "$AUDIO_OUT" set "$1" 2>/dev/null
  "$AUDIO_OUT" source "$1" ispk 2>/dev/null   # speakers, not the headphone jack
}

# Start the alarm: 10 % for 30 s, then 20 % for 30 s, 30 % ... up to ALARM_MAX.
# It always rings through the built-in speakers (if the audio-out helper exists),
# even when headphones are connected.
alarm_on() {
  local builtin="" orig=""
  alarm_running && return 0
  if [ -x "$AUDIO_OUT" ]; then
    builtin=$("$AUDIO_OUT" builtin 2>/dev/null)
    if [ -n "$builtin" ]; then
      orig=$("$AUDIO_OUT" get 2>/dev/null)
      [ -f "$ALARM_AUDIO_SAVE" ] ||
        echo "$orig $builtin $("$AUDIO_OUT" source "$builtin" 2>/dev/null)" > "$ALARM_AUDIO_SAVE"
      force_speakers "$builtin"
    fi
  fi
  # Remember the current volume/mute state so alarm_off can restore it.
  [ -f "$ALARM_VOL_SAVE" ] ||
    osascript -e 'set v to get volume settings' \
              -e 'return (output volume of v as text) & " " & (output muted of v as text)' \
              > "$ALARM_VOL_SAVE" 2>/dev/null
  : > "$ALARM_FLAG"
  (
    t0=$(now)
    # Ends when the flag is removed or macping itself is gone.
    while [ -f "$ALARM_FLAG" ] && kill -0 "$MAIN" 2>/dev/null; do
      lvl=$(( ALARM_START + ALARM_STEP * ( ( $(now) - t0 ) / ALARM_STEP_SECONDS ) ))
      [ "$lvl" -gt "$ALARM_MAX" ] && lvl=$ALARM_MAX
      [ -n "$builtin" ] && force_speakers "$builtin"   # win it back if headphones reconnect
      set_volume "$lvl"
      afplay "$ALARM_SOUND" 2>/dev/null || sleep 1
    done
  ) &
  echo $! > "$ALARM_FLAG"
  disown $! 2>/dev/null
}

# Stop the alarm (if any) and restore volume and output. Safe to call anytime.
alarm_off() {
  local pid vol muted orig builtin src n=0
  if [ -f "$ALARM_FLAG" ]; then
    pid=$(read_num "$ALARM_FLAG" "")
    rm -f "$ALARM_FLAG"
    # After a crash or reboot the number may belong to another program: check.
    if pid_is "$pid" macping.sh; then
      stop_tree "$pid"
      while kill -0 "$pid" 2>/dev/null && [ $n -lt 20 ]; do sleep 0.1; n=$(( n + 1 )); done
    fi
  fi
  if [ -f "$ALARM_VOL_SAVE" ]; then
    read -r vol muted < "$ALARM_VOL_SAVE"
    is_num "$vol" && set_volume "$vol"
    [ "$muted" = "true" ] && osascript -e 'set volume with output muted' >/dev/null 2>&1
    rm -f "$ALARM_VOL_SAVE"
  fi
  if [ -f "$ALARM_AUDIO_SAVE" ]; then   # give the output back to the headphones
    read -r orig builtin src < "$ALARM_AUDIO_SAVE"
    if [ -x "$AUDIO_OUT" ]; then
      [ -n "$src" ] && "$AUDIO_OUT" source "$builtin" "$src" 2>/dev/null
      [ -n "$orig" ] && "$AUDIO_OUT" set "$orig" 2>/dev/null
    fi
    rm -f "$ALARM_AUDIO_SAVE"
  fi
  return 0
}

# -------------------------------------------------------------- Watch mode --
#
# /watch  -> a ping every WATCH_INTERVAL seconds plus an instant alert and a
#            rising alarm when the charger is unplugged, until you plug in again
#            or send /stop. The mode survives a restart of macping or the Mac.

# "Watching since 14:00 · unplugged 2× (last 14:32)"
watch_summary() {
  local from n last
  from=$(read_num "$WATCH_FILE" "$(now)")
  read -r n last <<< "$(awk -v f="$from" '$3=="unplug" && $1>=f { n++; l=$1 } END { if (n) print n, l }' "$EVENTS" 2>/dev/null)"
  if [ -n "$n" ]; then echo "Watching since $(when "$from") · unplugged $n× (last $(when "$last"))"
  else echo "Watching since $(when "$from") · never unplugged"; fi
}

# State of the silence alarm, or nothing if none is configured.
heart_line() {
  local ok t
  [ -n "$HEARTBEAT_URL" ] || return 0
  t=$(now); ok=$(read_num "$HEART_FILE" 0)
  if [ $(( t - ok )) -le $(( HEART_EVERY * 3 )) ]; then
    echo "🛰 Silence alarm armed, last check-in $(when "$ok")"
  elif [ $(( t - $(read_num "$WATCH_FILE" "$t") )) -lt 60 ]; then
    echo "🛰 Silence alarm is being armed"
  elif [ "$ok" -gt 0 ]; then
    echo "⚠️ Silence alarm: your server has not confirmed a check-in since $(when "$ok")"
  else
    echo "⚠️ Silence alarm NOT armed: your server does not accept the check-ins (see err.log)"
  fi
}

watch_on() {
  local extra="" heart
  [ -s "$WATCH_FILE" ] || put "$WATCH_FILE" "$(now)"
  put "$BEAT_FILE" "$(now)"
  [ "$(power_src)" = "AC Power" ] || extra="
⚠️ The Mac is on battery right now. The alarm is armed once you plug it in."
  heart=$(heart_line)
  [ -n "$heart" ] && extra="$extra
$heart"
  post "👁 Watch mode ON: ping every $(dur "$WATCH_INTERVAL"), alert and alarm if unplugged. End with /stop$extra

$(status)"
}

OFF_SUMMARY=""
watch_off() {
  local rc
  if [ -f "$WATCH_FILE" ]; then     # on a retry the file is already gone
    OFF_SUMMARY="Watch mode OFF ($(watch_summary | sed 's/^Watching/on/'))"
    rm -f "$WATCH_FILE"
  fi
  alarm_off
  post "👁 ${OFF_SUMMARY:-Watch mode was not on}

$(status)"; rc=$?
  [ $rc -eq 1 ] || OFF_SUMMARY=""
  return $rc
}

# Power source check every POLL seconds. Touches neither network nor chat, so
# the alarm starts within about a second whatever the connection is doing.
watcher_loop() {
  ROLE=watcher
  local src last=$1 caff=""
  while kill -0 "$MAIN" 2>/dev/null; do
    src=$(power_src)
    if [ -n "$src" ]; then     # empty = pmset hiccup, skip this round
      if [ "$src" != "$last" ]; then
        if [ "$src" = "AC Power" ]; then
          add_event "$(now)" "$(now)" plug
          alarm_off
          [ -f "$WATCH_FILE" ] && alert "🔌 Plugged in again, alarm silenced"
        elif [ "$last" = "AC Power" ]; then
          [ -f "$WATCH_FILE" ] && alarm_on
          add_event "$(now)" "$(now)" unplug
          [ -f "$WATCH_FILE" ] && alert "🚨 ALERT: Mac was UNPLUGGED! 🔊 Alarm ringing, getting louder. Plug in or /stop to silence."
        fi
        last=$src
      fi
      [ -f "$WATCH_FILE" ] || alarm_off   # the alarm never outlives watch mode
    fi
    # Keep the Mac from dozing off while it is on guard (the display may sleep).
    if [ -f "$WATCH_FILE" ] && [ "$WATCH_KEEP_AWAKE" = 1 ]; then
      kill -0 "${caff:-x}" 2>/dev/null || { caffeinate -i -w "$MAIN" & caff=$!; disown $caff 2>/dev/null; }
    elif [ -n "$caff" ]; then
      kill "$caff" 2>/dev/null; caff=""
    fi
    sleep "$POLL"
  done
}

# check_in on|off ac|battery: tell your server that the Mac is still there. Only an
# "ok" counts, so a hotel login page is not mistaken for your server.
check_in() {
  local answer pct
  pct=$(battery_line | grep -o '^[0-9]*%' | tr -d '%')
  answer=$(printf 'url = "%s"\ndata = "key=%s"\n' "$HEARTBEAT_URL" "$HEARTBEAT_KEY" |
    curl -K - -s --connect-timeout 10 --max-time 20 \
      -d "watch=$1" -d "power=$2" -d "battery=$pct" -d "t=$(now)")
  [ "$answer" = "ok" ] && return 0
  [ -n "$answer" ] && log_once "your server refused the check-in: $(echo "$answer" | head -1 | cut -c1-100)"
  return 1
}

# While watch mode is on: check in every minute, and at once when the power source
# changes. When it ends: say so once, and repeat until the server has confirmed it,
# because otherwise the silence would look like a theft.
heart_loop() {
  ROLE=heart
  local t watch power sent="" last=0
  while kill -0 "$MAIN" 2>/dev/null; do
    t=$(now); power=ac
    if [ -f "$WATCH_FILE" ]; then
      watch=on
      [ "$(power_src)" = "AC Power" ] || power=battery
    else watch=off; fi
    if [ "$watch $power" != "$sent" ] || { [ $watch = on ] && [ $(( t - last )) -ge "$HEART_EVERY" ]; }; then
      if check_in $watch $power; then
        sent="$watch $power"; last=$t
        if [ $watch = on ]; then put "$HEART_FILE" "$t"; else rm -f "$HEART_FILE"; fi
      else sleep 8; fi
    fi
    sleep 2
  done
}

MENU='commands=[{"command":"status","description":"Power, battery, CPU and RAM"},{"command":"history","description":"Last 24 hours, 7 days and events"},{"command":"location","description":"Where is the Mac?"},{"command":"watch","description":"Guard mode: pings, unplug alert, alarm"},{"command":"stop","description":"End guard mode and alarm"},{"command":"help","description":"All commands"}]'

# Delivers waiting alerts and the regular watch-mode ping. A file leaves the
# outbox only after Telegram has accepted the message.
sender_loop() {
  ROLE=sender
  local files f n text at rc t pause heart menu=""
  while kill -0 "$MAIN" 2>/dev/null; do
    pause=1; text=""
    t=$(now)
    files=$(ls "$OUTBOX" 2>/dev/null | sort | tail -200)
    if [ -n "$files" ]; then
      n=$(echo "$files" | wc -l | tr -d ' ')
      at=$(echo "$files" | head -1 | cut -d. -f1)
      if [ "$n" -eq 1 ] && [ $(( t - at )) -lt 60 ]; then
        text=$(cat "$OUTBOX/$files")
      else
        text="📨 What happened in the meantime:"
        for f in $(echo "$files" | tail -15); do
          text="$text
$(when "${f%%.*}") $(cat "$OUTBOX/$f")"
        done
      fi
    elif [ -f "$WATCH_FILE" ] && [ $(( t - $(read_num "$BEAT_FILE" 0) )) -ge "$WATCH_INTERVAL" ]; then
      if alarm_running; then text="🚨 Still on battery, 🔊 alarm ringing"; else text="💓 Still alive"; fi
    fi
    if [ -n "$text" ]; then
      if [ -f "$WATCH_FILE" ]; then
        text="$text
👁 $(watch_summary)"
        heart=$(heart_line)
        [ -n "$heart" ] && text="$text
$heart"
      fi
      post "$text

$(status)"; rc=$?
      if [ $rc -eq 1 ]; then pause=5            # not delivered: keep it, try again
      else
        for f in $files; do rm -f "${OUTBOX:?}/${f:?}"; done
        put "$BEAT_FILE" "$(now)"
      fi
    elif [ -z "$menu" ]; then                   # the command menu in Telegram
      call setMyCommands --data-urlencode "$MENU"
      menu=1
    fi
    sleep $pause
  done
}

# ---------------------------------------------------------------- Location --

json_str() { echo "$1" | grep -o "\"$2\": *\"[^\"]*\"" | head -1 | cut -d'"' -f4; }

# Precise position via the CoreLocation helper app; otherwise coarse position
# from the public IP (city level, no permissions needed).
location() {
  local out="$DIR/loc.txt" r="" note="" j loc lat lon acc
  if [ -d "$LOC_APP" ]; then
    rm -f "$out"
    open -g -n -W -a "$LOC_APP" --args "$out" 2>/dev/null
    r=$(cat "$out" 2>/dev/null); rm -f "$out"
    case "$r" in
      ERR*|"") note="⚠️ Wi-Fi location failed (${r:-no response}), using the IP address instead
" ;;
      *) read -r lat lon acc <<< "$r"
         post "📍 Location via Wi-Fi (±${acc} m) · $(date '+%d %b %H:%M:%S')
https://maps.google.com/?q=${lat},${lon}" "$lat" "$lon" "$acc"
         return ;;
    esac
  fi
  j=$(curl -s --max-time 15 https://ipinfo.io/json)
  loc=$(json_str "$j" loc)
  if [ -z "$loc" ]; then post "${note}❌ Could not determine location"; return; fi
  lat=${loc%,*}; lon=${loc#*,}
  post "${note}📍 $(json_str "$j" city), $(json_str "$j" region) (approximate, via IP) · $(date '+%d %b %H:%M:%S')
IP: $(json_str "$j" ip)
Provider: $(json_str "$j" org)
https://maps.google.com/?q=${lat},${lon}" "$lat" "$lon"
}

# -------------------------------------------------------------------- Main --

HELP="🤖 macping
/status  power, battery, CPU and RAM compared with your normal range
/history  last 24 hours, last 7 days and events
/location  where the Mac is
/watch  guard mode: regular pings, alert and alarm when unplugged
/stop  end guard mode and silence the alarm
Any other text also returns the status."

# handle TEXT SENT_AT: answer one message. Returns like post().
handle() {
  local late=""
  # Explain late answers (the Mac was asleep or offline when you wrote).
  if is_num "$2" && [ $(( $(now) - $2 )) -gt 120 ]; then
    late="↩️ Reply to your message from $(when "$2")
"
  fi
  case "$1" in
    /location*|location) location ;;
    /watch*)             watch_on ;;
    /stop*)              watch_off ;;
    /history*|history)   post "$late$(history_text)" ;;
    /help*|/start*)      post "$HELP" ;;
    *)                   post "$late$(status)" ;;
  esac
}

# Start the helpers, and start one again should it ever die.
start_children() {
  if ! kill -0 "${SAMPLER:-x}" 2>/dev/null; then
    [ -n "$SAMPLER" ] && log "sampler had stopped, restarting it"
    sampler_loop & SAMPLER=$!
  fi
  if ! kill -0 "${WATCHER:-x}" 2>/dev/null; then
    [ -n "$WATCHER" ] && log "watcher had stopped, restarting it"
    watcher_loop "$(power_src)" & WATCHER=$!
  fi
  if ! kill -0 "${SENDER:-x}" 2>/dev/null; then
    [ -n "$SENDER" ] && { log "sender had stopped, restarting it"; chat_unlock; }
    sender_loop & SENDER=$!
  fi
  if [ -n "$HEARTBEAT_URL" ] && ! kill -0 "${HEART:-x}" 2>/dev/null; then
    [ -n "$HEART" ] && log "heart had stopped, restarting it"
    heart_loop & HEART=$!
  fi
}

shut_down() {
  local p
  trap - EXIT TERM INT HUP
  exec 2>/dev/null        # no "Terminated" lines in err.log for a normal stop
  for p in $POLLER $SAMPLER $WATCHER $SENDER $HEART; do stop_tree "$p"; done
  alarm_off
  chat_unlock
  rm -f "$PID_FILE" "$DIR/poll"
  exit 0
}

# Read one value from the config. Tolerates quotes, spaces and Windows line ends.
config_value() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=//p" "$CONFIG" | tail -1 | tr -d "\"' \t\r"; }

ROLE=main
MAIN=$$
mkdir -p "$DIR" "$OUTBOX" "$ALIVE_DIR" || exit 1
[ -r "$CONFIG" ] || { log "cannot read $CONFIG"; exit 1; }
BOT_TOKEN=$(config_value BOT_TOKEN)
CHAT_ID=$(config_value CHAT_ID)
HEARTBEAT_URL=$(config_value HEARTBEAT_URL)
HEARTBEAT_KEY=$(config_value HEARTBEAT_KEY)
if [ -z "$BOT_TOKEN" ] || [ -z "$CHAT_ID" ]; then log "BOT_TOKEN or CHAT_ID missing in $CONFIG"; exit 1; fi

# Two copies would steal each other's messages.
other=$(read_num "$PID_FILE" "")
if [ "$other" != "$$" ] && pid_is "$other" macping.sh; then
  log "already running as process $other, not starting a second copy"; exit 1
fi
echo $$ > "$PID_FILE"
trap shut_down EXIT TERM INT HUP

# Tidy up after the previous run. Nothing else is running yet, so this is safe.
chat_unlock
alarm_off
if [ -f "$EVENTS" ]; then
  awk -v c=$(( $(now) - KEEP_DAYS * 86400 )) 'NF==3 && $2>=c' "$EVENTS" > "$EVENTS.new" && mv -f "$EVENTS.new" "$EVENTS"
fi
if [ -f "$DIR/err.log" ] && [ "$(wc -c < "$DIR/err.log")" -gt 200000 ]; then
  tail -200 "$DIR/err.log" > "$DIR/err.log.new" && cat "$DIR/err.log.new" > "$DIR/err.log"
  rm -f "$DIR/err.log.new"
fi

# Did the power source change while macping was not running?
src=$(power_src)
case "$(tail -1 "$SAMPLES" 2>/dev/null | awk 'NF==5 {print $5}')" in
  1) [ "$src" = "AC Power" ] || add_event "$(now)" "$(now)" unplug ;;
  0) [ "$src" = "AC Power" ] && add_event "$(now)" "$(now)" plug ;;
esac

t=$(now)
seen=$(read_num "$LAST_SEEN" "$t")
hello="🔄 macping started"
[ $(( t - seen )) -gt "$GAP" ] && hello="$hello. No data $(when "$seen")–$(when "$t") ($(dur $(( t - seen ))))"
if [ -f "$WATCH_FILE" ]; then
  [ -s "$WATCH_FILE" ] || put "$WATCH_FILE" "$t"
  if [ "$src" != "AC Power" ]; then
    alarm_on
    hello="🚨 Watch mode is on and the Mac is on battery! 🔊 Alarm ringing. Plug in or /stop to silence. ($hello)"
  else
    hello="$hello, watch mode is still on"
  fi
fi
alert "$hello"

SAMPLER=""; WATCHER=""; SENDER=""; HEART=""; POLLER=""
offset=""        # confirms the last handled message, then no longer needed
tries=0
net_down=""      # epoch of the first failed poll
pause=5
while :; do
  start_children
  t0=$(now)
  # In the background plus wait, so a stop signal is handled at once instead of
  # after the long poll. One message per call keeps commands apart and in order.
  tg getUpdates --max-time 45 -d timeout=30 -d limit=1 -d 'allowed_updates=["message"]' \
    ${offset:+-d "offset=$offset"} > "$DIR/poll" &
  POLLER=$!
  wait $POLLER; POLLER=""
  BODY=$(cat "$DIR/poll")
  verdict "$BODY"; rc=$?
  t=$(now)
  # Slept during this poll: earlier failures then say nothing about the network.
  [ $(( t - t0 )) -gt "$GAP" ] && net_down=""

  if [ $rc -ne 0 ]; then
    if [ $rc -eq 2 ]; then
      log_once "Telegram refused getUpdates: $(describe "$BODY")"; pause=30
    elif [ -z "$BODY" ] && [ -z "$net_down" ]; then
      net_down=$t
    fi
    sleep "$pause" & wait $!
    pause=$(( pause * 2 )); [ $pause -gt 30 ] && pause=30
    continue
  fi
  pause=5
  if [ -n "$net_down" ]; then
    if [ $(( t - net_down )) -gt 120 ]; then
      add_event "$net_down" "$t" net
      [ -f "$WATCH_FILE" ] && alert "📡 Back online after $(dur $(( t - net_down ))) without internet"
    fi
    net_down=""
  fi

  offset=""      # Telegram has stored the confirmation; it survives a restart
  update=$(echo "$BODY" | grep -o '"update_id":[0-9]*' | head -1 | cut -d: -f2)
  [ -n "$update" ] || continue
  chat=$(echo "$BODY" | grep -oE '"chat":\{"id":-?[0-9]+' | head -1 | sed 's/.*://')
  if [ "$chat" != "$CHAT_ID" ]; then
    [ -n "$chat" ] && log_once "ignored a message from another chat"
    offset=$(( update + 1 )); continue
  fi
  text=$(echo "$BODY" | grep -o '"text":"[^"]*"' | tail -1 | cut -d'"' -f4 | tr '[:upper:]' '[:lower:]')
  sent_at=$(echo "$BODY" | grep -o '"date":[0-9]*' | head -1 | cut -d: -f2)
  id=$(echo "$BODY" | grep -o '"message_id":[0-9]*' | head -1 | cut -d: -f2)
  [ $tries -eq 0 ] && REQUEST_ID=$id

  handle "$text" "$sent_at"; rc=$?
  tries=$(( tries + 1 ))
  # Not confirmed = Telegram hands it out again, so no command gets lost.
  if [ $rc -eq 1 ] && [ $tries -lt 20 ]; then sleep 5 & wait $!
  else offset=$(( update + 1 )); tries=0; fi
done

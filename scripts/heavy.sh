#!/usr/bin/env bash
# heavy — cap how many expensive builds run at once, machine-wide.
#
#   heavy <cmd...>         take a build slot, wait in line if all are busy
#   heavy --low <cmd...>   background QoS, no slot (long-lived dev servers)
#   heavy --status         which slots are busy and with what
#
# The pool has a fixed base width and a soft ceiling. When every lane is taken
# but the CPU has averaged under HEAVY_CPU_CEIL over a whole HEAVY_GROW_WINDOW, a
# busy pool is not a busy machine, so one extra lane opens — one per clean
# window, up to HEAVY_MAX_SLOTS, past which the queue is hard.
#
# That window is a fact about the machine, not about the run asking. Slot
# holders append CPU samples to a shared history, so an arrival reads the last
# HEAVY_GROW_WINDOW seconds and decides at once instead of standing in line to
# re-observe an idleness that already happened.
#
# macOS ships no flock(1); /usr/bin/lockf is the system equivalent, and Linux
# uses flock(1) the same way. Either holds one file, so N concurrent slots are N
# lock files tried round-robin. Slots are shared by every language and project: a
# Rust build and a Go build compete for the same slots instead of fighting for
# cores.
#
# CPU is not the only thing a build eats. On a memory-capped host (a container
# with a cgroup limit) two big compiles can fit the cores and still push the
# box into swap thrash, so a lane is only grown while HEAVY_MEM_FLOOR_MB of
# memory is still available, and no lane at all — base included — is taken
# while less than HEAVY_MEM_BASE_FLOOR_MB is. Lanes grow one at a time
# machine-wide: a build's memory peaks well after it starts, so the next
# grant waits a full window for the previous one to show its real footprint.
# The base floor yields once every lane has sat idle for HEAVY_MEM_STARVE: memory
# held by idle sessions and caches must not shut the queue for good.
#
# Lanes are shared fairly between sessions: one that already holds
# HEAVY_OWNER_MAX lanes takes no further one while another session is waiting.
# With nobody else in line it may use the whole pool.
set -uo pipefail

# Machine-local defaults (a 16 GB laptop may want a single slot where the shipped
# default is 2). Only these knobs are read from the file; HEAVY_CONFIG itself is
# not, since it already picked the file.
CONFIG_VARS='HEAVY_SLOTS HEAVY_TIMEOUT HEAVY_STATE_DIR HEAVY_LOG
HEAVY_MAX_SLOTS HEAVY_GROW_WINDOW HEAVY_CPU_CEIL HEAVY_MEM_FLOOR_MB
HEAVY_MEM_BASE_FLOOR_MB HEAVY_MEM_STARVE HEAVY_GOGC HEAVY_GOMEMLIMIT
HEAVY_LEFTOVER_WAIT HEAVY_OWNER_MAX'
CONFIG="${HEAVY_CONFIG:-$HOME/.config/heavy/config.sh}"
if [ -f "$CONFIG" ]; then
  # Read in a subshell: a config that aborts (unset var under set -u, a stray
  # `exit`) must not take heavy down with it. The guard rewrites every build into
  # a backgrounded `heavy bash -c ...`, so dying here would turn a typo in the
  # config into a silent no-op that still reports success.
  cfg_values=$(
    set +u
    for v in $CONFIG_VARS; do unset "$v"; done  # only file-set values come back
    # shellcheck disable=SC1090
    . "$CONFIG" >/dev/null 2>&1 || exit 1
    for v in $CONFIG_VARS; do
      eval "val=\${$v:-}"
      [ -n "$val" ] && printf '%s=%s\n' "$v" "$val"
    done
    exit 0
  ) || [ "${1:-}" = "__exec" ] ||  # the inner re-entry would repeat the warning
    printf '[heavy] %s okunamadi, varsayilanlar kullaniliyor\n' "$CONFIG" >&2
  # An env var on the call always wins; the file only fills in what is unset.
  while IFS='=' read -r key val; do
    [ -n "$key" ] || continue
    eval "cur=\${$key:-}"
    [ -n "$cur" ] || eval "$key=\$val"
  done <<EOF
$cfg_values
EOF
fi

STATE_DIR="${HEAVY_STATE_DIR:-$HOME/.cache}"
LOCK_FILE="$STATE_DIR/heavy-build.lock"
HOLDER_FILE="$STATE_DIR/heavy-build.current"
WAIT_FILE="$STATE_DIR/heavy-build.waiting"
CPU_FILE="$STATE_DIR/heavy-build.cpu"
GROW_FILE="$STATE_DIR/heavy-build.grow"   # epoch of the last lane grant, machine-wide
WAIT_TIMEOUT="${HEAVY_TIMEOUT:-1200}"
SLOTS="${HEAVY_SLOTS:-2}"
MAX_SLOTS="${HEAVY_MAX_SLOTS:-4}"    # hard ceiling for the side lanes
GROW_WINDOW="${HEAVY_GROW_WINDOW:-30}"  # seconds of idle CPU that buy one lane
CPU_CEIL="${HEAVY_CPU_CEIL:-90}"     # busy percent that counts as bottlenecked
MEM_FLOOR="${HEAVY_MEM_FLOOR_MB:-0}" # MB that must stay available to grow; 0 = off
MEM_BASE_FLOOR="${HEAVY_MEM_BASE_FLOOR_MB:-0}" # MB that must be available to take any lane; 0 = off
MEM_STARVE="${HEAVY_MEM_STARVE:-300}" # seconds after which an all-idle pool ignores the base floor; 0 = never
LEFTOVER_WAIT="${HEAVY_LEFTOVER_WAIT:-3600}" # max seconds a slot waits for work its command left running; 0 = off

OWNER_MAX="${HEAVY_OWNER_MAX:-2}"    # lanes one session may hold while others wait; 0 = off
# Who is asking. $TMUX names the tmux session, so an agent and the teammates in
# its other panes count as one; without tmux the Claude session id does. Empty
# (a plain terminal) is never capped.
OWNER="${TMUX:-${CLAUDE_CODE_SESSION_ID:-}}"

# A non-numeric or sub-minimum value would leave the round-robin loop with
# nothing to try, so the command would never run.
num_or() {  # $1 = value, $2 = fallback, $3 = minimum
  case "$1" in
    ''|*[!0-9]*) printf '%s' "$2"; return ;;
  esac
  [ "$1" -lt "$3" ] && { printf '%s' "$2"; return; }
  printf '%s' "$1"
}
SLOTS=$(num_or "$SLOTS" 1 1)
MAX_SLOTS=$(num_or "$MAX_SLOTS" 4 1)
GROW_WINDOW=$(num_or "$GROW_WINDOW" 30 1)
CPU_CEIL=$(num_or "$CPU_CEIL" 90 1)
MEM_FLOOR=$(num_or "$MEM_FLOOR" 0 0)
MEM_BASE_FLOOR=$(num_or "$MEM_BASE_FLOOR" 0 0)
MEM_STARVE=$(num_or "$MEM_STARVE" 300 0)
LEFTOVER_WAIT=$(num_or "$LEFTOVER_WAIT" 3600 0)
OWNER_MAX=$(num_or "$OWNER_MAX" 2 0)
# A ceiling under the base would shrink the pool instead of extending it.
[ "$MAX_SLOTS" -lt "$SLOTS" ] && MAX_SLOTS=$SLOTS
# How wide this run currently believes the pool is; grows, never shrinks.
SLOT_LIMIT=$SLOTS
POLL_INTERVAL=2

# lockf exits 75 (EX_TEMPFAIL) when it cannot take the lock. A wrapped command
# may legitimately exit 75 too, so __exec remaps that to 175 and the caller maps
# it back — otherwise a command exiting 75 would look like a busy slot and be
# retried, running it twice.
RC_LOCK_BUSY=75
RC_CMD_75=175

# Non-blocking "take this lock file, run the command while holding it", exiting
# RC_LOCK_BUSY when the file is already held. flock's -E makes its conflict code
# match lockf's, so callers see one contract on both systems. -o keeps the lock
# fd out of the command: otherwise anything the build leaves behind (the CPU
# sampler's last sleep, a stray daemon) holds the slot after the build is done.
if command -v lockf >/dev/null 2>&1; then
  LOCKER=lockf
elif command -v flock >/dev/null 2>&1; then
  LOCKER=flock
else
  LOCKER=
fi
try_lock() {  # $1 = lock file, $2.. = command
  f=$1
  shift
  case $LOCKER in
    lockf) lockf -kst 0 "$f" "$@" ;;
    flock) flock -n -o -E "$RC_LOCK_BUSY" "$f" "$@" ;;
  esac
}

mkdir -p "$STATE_DIR"

usage() {
  cat >&2 <<'EOF'
kullanim:
  heavy <komut...>         bos bir derleme slotu al, hepsi doluysa sirada bekle
  heavy --queue <komut...> slot bekle ama tavan dolunca yine de calistir
  heavy --low <komut...>   slot almadan arka plan QoS'unda calistir
  heavy --status           slotlar dolu mu + kuyrukta kim bekliyor
  heavy --stats            kosu logunun ozeti (bekleme orani, load, mod dagilimi)
ortam:
  HEAVY_SLOTS       taban slot sayisi (varsayilan 2)
  HEAVY_MAX_SLOTS   ek slotlarla cikilabilecek tavan (varsayilan 4)
  HEAVY_GROW_WINDOW ek slot icin gereken bos-CPU suresi, saniye (varsayilan 30)
  HEAVY_CPU_CEIL    penceredeki CPU ortalamasi bu yuzdenin ustundeyse darbogaz sayilir (varsayilan 90)
  HEAVY_MEM_FLOOR_MB ek slot icin bos kalmasi gereken bellek, MB (varsayilan 0 = kapali)
  HEAVY_MEM_BASE_FLOOR_MB herhangi bir slot (taban dahil) icin gereken bos bellek, MB (varsayilan 0 = kapali)
  HEAVY_MEM_STARVE  hicbir slot dolu degilken bu kadar saniye bekleyen is bellek esigine bakmadan taban slotu alir (varsayilan 300, 0 = kapali)
  HEAVY_GOGC        slottaki komuta GOGC olarak verilir (Go derleyici bellegi; bos = dokunma)
  HEAVY_GOMEMLIMIT  slottaki komuta GOMEMLIMIT olarak verilir (ornek 3GiB; bos = dokunma)
  HEAVY_LEFTOVER_WAIT komut bittikten sonra arka plana biraktigi isler CPU harcadikca slotun tutulacagi en uzun sure, saniye (varsayilan 3600, 0 = kapali)
  HEAVY_OWNER_MAX   baska oturum beklerken bir oturumun tutabilecegi slot (varsayilan 2, 0 = kapali)
  HEAVY_TIMEOUT     bekleme tavani, saniye (varsayilan 1200)
  HEAVY_STATE_DIR   kilit + holder dosyalarinin dizini (varsayilan ~/.cache)
  HEAVY_CONFIG      makine-lokal ayar dosyasi (varsayilan ~/.config/heavy/config.sh)
  HEAVY_LOG         kosu logu dosyasi (varsayilan <state>/heavy-build.log, off ile kapali)
EOF
}

LOG_FILE="${HEAVY_LOG:-$STATE_DIR/heavy-build.log}"

# Redact anything that looks like a secret before it lands in a file that
# outlives the run — commands routinely carry API keys inline.
redact() {
  sed -E 's/([A-Za-z_]*(KEY|TOKEN|SECRET|PASSWORD|PASS)=)[^[:space:]]*/\1***/g'
}

# One line per slotted run: how long it queued, how long it ran, and what the
# machine looked like meanwhile. This is the evidence for whether a dynamic slot
# count would have paid off and where its threshold should sit — guessing at one
# without this data is how you get a rule that fires on the wrong signal.
log_run() {
  # $1 = mode, $2 = queued seconds, $3 = ran seconds, $4 = exit code, $5.. = command
  [ "$LOG_FILE" = off ] && return 0
  mode=$1 queued=$2 ran=$3 rc=$4
  shift 4
  # Create it private before the first append: a plain >> would make it 0644 for
  # as long as it takes to reach the chmod, and the lines carry command text.
  [ -f "$LOG_FILE" ] || (umask 077; : >> "$LOG_FILE") 2>/dev/null
  loadnow=$( { sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg 2>/dev/null; } |
    tr -d '{}' | awk '{print $1","$2}')
  printf '%s\tmode=%s\tslots=%s\tqueued=%ss\tran=%ss\trc=%s\tload=%s\tcwd=%s\tcmd=%s\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S')" "$mode" "${SLOT_LIMIT:-$SLOTS}" "$queued" "$ran" "$rc" \
    "${loadnow:-?}" "$PWD" "$(printf '%s' "$*" | tr '\n' ' ' | cut -c1-200)" \
    | redact >> "$LOG_FILE" 2>/dev/null
  # Keep the tail rather than growing without bound; this is sampling data, not
  # an audit trail. Rotation runs under its own lock so two concurrent heavy
  # runs cannot shred the file; whoever loses the lock just skips this round.
  # Lines appended between the tail and the mv are lost, which is acceptable
  # for sampling and why the threshold is far above a normal day's volume.
  if [ "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -gt 524288 ] &&
     [ -n "$LOCKER" ]; then
    try_lock "$LOG_FILE.rotate" sh -c '
      tmp=$1.$$.tmp
      tail -n 2000 "$1" > "$tmp" 2>/dev/null && chmod 600 "$tmp" && mv "$tmp" "$1"
    ' sh "$LOG_FILE" 2>/dev/null
  fi
}

# Run a command in the foreground of this process tree while still being able to
# log afterwards. `exec` would be simpler but leaves nothing to log from; a bare
# background job would detach stdin (POSIX redirects async jobs to /dev/null,
# which breaks `git commit -F -`) and would not pass signals on, orphaning a
# build when the wrapper is killed.
run_and_log() {
  # $1 = mode, $2 = seconds already spent queueing, $3.. = command
  mode=$1 queued=$2
  shift 2
  started=$SECONDS
  exec 3<&0
  "$@" <&3 &
  child=$!
  exec 3<&-
  trap 'kill -TERM "$child" 2>/dev/null' INT TERM
  wait "$child"
  rc=$?
  trap - INT TERM
  log_run "$mode" "$queued" "$((SECONDS - started))" "$rc" "$@"
  exit $rc
}

slot_is_free() {
  try_lock "$LOCK_FILE.$1" true 2>/dev/null
}

# No lane at all is held, base or side.
pool_idle() {
  for i in $(seq 1 "$MAX_SLOTS"); do
    slot_is_free "$i" || return 1
  done
}

# Read pid= and owner= of a holder/waiter file into f_pid and f_owner. Both come
# before cmd=, whose value may span lines, so reading stops there. Builtins only:
# every waiter does this on every poll.
read_entry() {
  f_pid='' f_owner=''
  while IFS= read -r line; do
    case $line in
      pid=*) f_pid=${line#pid=} ;;
      owner=*) f_owner=${line#owner=} ;;
      cmd=*) break ;;
    esac
  done 2>/dev/null < "$1"
}

# Count the lanes owner $1 holds into owned. A killed run leaves its file behind,
# so only live pids count.
count_owned() {
  owned=0
  for f in "$HOLDER_FILE".*; do
    [ -f "$f" ] || continue
    read_entry "$f"
    [ "$f_owner" = "$1" ] && [ -n "$f_pid" ] && kill -0 "$f_pid" 2>/dev/null &&
      owned=$((owned + 1))
  done
}

# Should this run leave a free lane to somebody else? Only when its session is at
# the cap and another session that is not has a live run in line; two sessions
# both at the cap never hold each other up.
must_yield() {
  [ "$OWNER_MAX" -gt 0 ] && [ -n "$OWNER" ] || return 1
  count_owned "$OWNER"
  [ "$owned" -ge "$OWNER_MAX" ] || return 1
  for w in "$WAIT_FILE".*; do
    [ -f "$w" ] || continue
    read_entry "$w"
    [ -n "$f_owner" ] && [ "$f_owner" != "$OWNER" ] || continue
    [ -n "$f_pid" ] && kill -0 "$f_pid" 2>/dev/null || continue
    count_owned "$f_owner"
    [ "$owned" -lt "$OWNER_MAX" ] && return 0
  done
  return 1
}

# Busy CPU percent averaged over $1 seconds, empty when it cannot be read.
# The measuring interval doubles as the poll sleep, so sampling costs no extra
# wall-clock while queued. macOS: iostat, where idle is always the fourth field
# from the end — the three load averages trail it — whatever the disk count on
# the line. Linux inside a CPU-capped cgroup: the cgroup's own usage against its
# quota, since the host's /proc/stat would look idle while the quota is spent.
# Plain Linux: two reads of the aggregate /proc/stat line; guest time is already
# inside user/nice, so only fields 2-9 are summed.
cpu_busy() {
  if [ -r /sys/fs/cgroup/cpu.stat ] && [ -r /sys/fs/cgroup/cpu.max ]; then
    read -r quota period < /sys/fs/cgroup/cpu.max
    if [ "$quota" != max ] && [ "${period:-0}" -gt 0 ]; then
      u0=$(awk '/^usage_usec/ { print $2 }' /sys/fs/cgroup/cpu.stat)
      sleep "$1"
      u1=$(awk '/^usage_usec/ { print $2 }' /sys/fs/cgroup/cpu.stat)
      # quota/period cores for $1 seconds = quota * $1 * 1e6 / period usec
      awk -v d="$((u1 - u0))" -v cap="$((quota * $1 * 1000000 / period))" \
        'BEGIN { if (cap > 0) { b = 100 * d / cap; printf "%d", (b > 100 ? 100 : b) } }'
      return
    fi
  fi
  if [ -r /proc/stat ]; then
    a=$(head -1 /proc/stat)
    sleep "$1"
    b=$(head -1 /proc/stat)
    printf '%s\n%s\n' "$a" "$b" | awk '
      { idle[NR] = $5 + $6; tot[NR] = 0; for (i = 2; i <= 9 && i <= NF; i++) tot[NR] += $i }
      END { d = tot[2] - tot[1]; if (d > 0) printf "%d", 100 * (d - (idle[2] - idle[1])) / d }'
    return
  fi
  iostat -c 2 -w "$1" 2>/dev/null |
    awk 'END { if (NF > 4 && $(NF-3) ~ /^[0-9.]+$/) printf "%d", 100 - $(NF-3) }'
}

cpu_sampling_ok() {
  [ -r /proc/stat ] || command -v iostat >/dev/null 2>&1
}

# MB of memory still available to new work, empty when it cannot be read. Inside
# a cgroup with a limit the limit is what counts, not the host's free memory —
# and the lower of memory.high and memory.max: past memory.high the kernel
# throttles and reclaims, which is where the thrash starts, not at the hard max.
# memory.current includes page cache and slab; their reclaimable part is
# counted as available, close to how the kernel's MemAvailable estimates it.
mem_available_mb() {
  if [ -r /sys/fs/cgroup/memory.max ] && [ -r /sys/fs/cgroup/memory.current ]; then
    limit=
    for f in /sys/fs/cgroup/memory.high /sys/fs/cgroup/memory.max; do
      v=$(cat "$f" 2>/dev/null)
      case "$v" in ''|max|*[!0-9]*) continue ;; esac
      if [ -z "$limit" ] || [ "$v" -lt "$limit" ]; then limit=$v; fi
    done
    if [ -n "$limit" ]; then
      # Charged but reclaimable on demand: idle page cache, half of the active
      # page cache (the kernel demotes it under pressure, but part of it is a
      # working set that would refault) and reclaimable slab.
      cache=$(awk '/^(inactive_file|slab_reclaimable) / { s += $2 }
        /^active_file / { s += $2 / 2 } END { printf "%d", s }' /sys/fs/cgroup/memory.stat 2>/dev/null)
      echo $(( (limit - $(cat /sys/fs/cgroup/memory.current) + ${cache:-0}) / 1048576 ))
      return
    fi
  fi
  awk '/^MemAvailable:/ { printf "%d", $2 / 1024 }' /proc/meminfo 2>/dev/null
}

# Is at least $1 MB available? A floor of 0 is off. Unknown counts as enough:
# the floor guards hosts that can measure it, it is not a reason to stall.
mem_ok() {
  [ "$1" -gt 0 ] || return 0
  avail=$(mem_available_mb)
  [ -z "$avail" ] || [ "$avail" -ge "$1" ]
}

# Seconds since any run on this machine was last granted a side lane.
since_last_grow() {
  last=$(cat "$GROW_FILE" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  echo $(( $(date +%s) - last ))
}

# Take one sample and append it to the shared history. Lines are short and
# opened O_APPEND, so concurrent samplers interleave safely rather than needing
# a lock; a duplicate second costs nothing since the reader only asks whether
# any sample in the window was over the ceiling.
cpu_sample_append() {
  busy=$(cpu_busy "$1")
  [ -n "$busy" ] || return 1
  [ -f "$CPU_FILE" ] || (umask 077; : >> "$CPU_FILE") 2>/dev/null
  printf '%s %s\n' "$(date +%s)" "$busy" >> "$CPU_FILE" 2>/dev/null
  # Bounded by rewrite rather than by rotation: the file is tiny and only the
  # recent tail is ever read. Trim by age, never by line count: every waiter
  # samples too, so with a long queue a fixed number of lines covers less than
  # the window and the verdict stays `thin` exactly when a lane is needed most.
  # One line per second is enough, and keeping the highest preserves `busy`.
  # The file is shared, so a run with a short window still keeps 300 s for the
  # others; awk does the arithmetic because the shell reads 08 as octal.
  if [ "$(wc -l < "$CPU_FILE" 2>/dev/null || echo 0)" -gt 400 ]; then
    tmp="$CPU_FILE.$$.tmp"
    if awk -v now="$(date +%s)" -v win="$GROW_WINDOW" '
        BEGIN { keep = win * 2; if (keep < 300) keep = 300; min = now - keep }
        ($1 + 0) >= min && (!($1 in top) || ($2 + 0) > top[$1]) { top[$1] = $2 + 0 }
        END { for (t in top) print t, top[t] }' "$CPU_FILE" 2>/dev/null |
        sort -n > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
      chmod 600 "$tmp" 2>/dev/null
      mv "$tmp" "$CPU_FILE" 2>/dev/null || rm -f "$tmp"
    else
      rm -f "$tmp"
    fi
  fi
}

# What the shared history says about the last $1 seconds:
#   clean  window fully covered, fresh, no gaps, average under the ceiling
#   busy   average at or over the ceiling, over the window or its last seconds
# The average, not the peak: a short job spikes every core for a second or two,
# and with a busy queue one such spike per window would shut the side lanes on a
# machine that is idle the rest of the time. Averaged per second (highest sample
# of each), so the number of concurrent samplers does not weight the result.
# The last seconds are judged on their own too: builds that have just saturated
# the CPU would otherwise hide behind the idle part of the window.
#   thin   not enough history to judge — absent, stale, short or holed
# `thin` is deliberately not `clean`: missing evidence is not evidence of an
# idle machine, so a run that finds it falls back to filling the window itself.
cpu_window_verdict() {
  [ -f "$CPU_FILE" ] || { printf thin; return; }
  awk -v now="$(date +%s)" -v win="$1" -v ceil="$CPU_CEIL" \
      -v gap="$((POLL_INTERVAL * 3))" '
    ($1 + 0) >= now - win {
      t = $1 + 0
      n++
      if (!(t in top)) { secs++; top[t] = 0 }
      if (($2 + 0) > top[t]) { sum += $2 - top[t]; top[t] = $2 + 0 }
      if (t > newest) newest = t
      if (!oldest || t < oldest) oldest = t
      if (prev && t - prev > gap) holes = 1
      prev = t
    }
    END {
      if (secs && sum / secs >= ceil) { print "busy"; exit }
      for (s in top) if (s + 0 >= now - gap) { rn++; rsum += top[s] }
      if (rn && rsum / rn >= ceil)    { print "busy"; exit }
      if (!n || now - newest > gap)   { print "thin"; exit }
      if (oldest > now - win + gap)   { print "thin"; exit }
      if (holes)                      { print "thin"; exit }
      print "clean"
    }' "$CPU_FILE" 2>/dev/null || printf thin
}

# Pids of every process still carrying this slot's tag. The tag is an env var
# set only on the slotted command, so it marks exactly what that command and its
# descendants started — including work it pushed into the background with `&`,
# which outlives the command and would otherwise run with the slot released.
tagged_pids() {  # $1 = tag value
  if [ -d /proc/self ]; then
    grep -lsaF "HEAVY_SLOT_TAG=$1" /proc/[0-9]*/environ 2>/dev/null |
      sed 's#^/proc/##; s#/environ$##'
  else
    # ps -E prints each process's environment after its command line. The full
    # "HEAVY_SLOT_TAG=<tag>" string is assembled inside awk: in awk's arguments
    # or environment it would make awk match itself.
    ps -E -ax -ww -o pid=,command= 2>/dev/null |
      T=$1 awk 'index($0, "HEAVY_SLOT_TAG=" ENVIRON["T"]) { print $1 }'
  fi
}

# "pid cpu_seconds" per pid. ps prints [DD-][HH:]MM:SS[.ss] on both systems.
cpu_times() {  # $@ = pids
  ps -o pid=,time= -p "$(printf '%s\n' "$@" | paste -sd, -)" 2>/dev/null | awk '
    { t = $2; d = 0
      if (index(t, "-")) { split(t, dd, "-"); d = dd[1]; t = dd[2] }
      n = split(t, f, ":"); s = 0
      for (i = 1; i <= n; i++) s = s * 60 + f[i]
      printf "%s %.2f\n", $1, s + d * 86400 }'
}

# Keep the slot while the command's leftovers are still working. Leftovers that
# sit idle (a build daemon kept warm for the next run) must not pin the slot, so
# the wait ends once they have spent under 5% of a core for three polls in a
# row — CPU is summed per pid, so processes exiting mid-build do not read as a
# drop. LEFTOVER_WAIT caps the whole wait.
wait_leftovers() {  # $1 = tag value, $2 = slot
  [ "$LEFTOVER_WAIT" -gt 0 ] || return 0
  deadline=$((SECONDS + LEFTOVER_WAIT))
  prev= idle=0 told=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    pids=$(tagged_pids "$1")
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086
    cur=$(cpu_times $pids)
    [ -n "$cur" ] || return 0         # all of them exited since the scan
    if [ -n "$prev" ]; then
      # Processes new since the last poll count with all of their CPU time.
      busy=$(printf '%s\n--\n%s\n' "$prev" "$cur" | awk -v d="$POLL_INTERVAL" '
        $1 == "--" { second = 1; next }
        !second { p[$1] = $2; next }
        { used += ($1 in p) ? $2 - p[$1] : $2 }
        END { print (used >= 0.05 * d) ? 1 : 0 }')
      if [ "$busy" = 1 ]; then idle=0; else idle=$((idle + 1)); fi
      [ "$idle" -ge 3 ] && return 0
    fi
    if [ "$told" -eq 0 ]; then
      printf '[heavy] komut bitti ama arka planda biraktigi %s surec calisiyor; slot %s onlar bitene kadar tutuluyor\n' \
        "$(printf '%s\n' "$pids" | wc -l | tr -d ' ')" "$2" >&2
      printf 'leftover=komut bitti, arka plandaki surecleri bekleniyor\n' >> "$HOLDER_FILE.$2"
      told=1
    fi
    prev=$cur
    sleep "$POLL_INTERVAL"
  done
}

holder_line() {
  sed -n 's/^cmd=//p' "$HOLDER_FILE.$1" 2>/dev/null | head -1
}

case "${1:-}" in
  --status)
    # Lanes above the base only exist while something holds them, but they are
    # listed either way: a run that grew into slot 3 is invisible otherwise.
    for i in $(seq 1 "$MAX_SLOTS"); do
      if [ "$i" -le "$SLOTS" ]; then kind=taban; else kind=ek; fi
      if slot_is_free "$i"; then
        printf 'slot %s/%s (%s): bos\n' "$i" "$MAX_SLOTS" "$kind"
      else
        printf 'slot %s/%s (%s): dolu\n' "$i" "$MAX_SLOTS" "$kind"
        [ -f "$HOLDER_FILE.$i" ] && grep -v '^owner=' "$HOLDER_FILE.$i" | sed 's/^/  /'
      fi
    done
    now=$(date +%s)
    queued=0
    # Waiters register themselves before sleeping. A killed waiter leaves its
    # file behind, so anything whose pid is gone is swept here rather than
    # reported as an eternal queue entry.
    for f in "$WAIT_FILE".*; do
      [ -f "$f" ] || continue
      wpid=${f##*.}
      if ! kill -0 "$wpid" 2>/dev/null; then
        rm -f "$f"
        continue
      fi
      queued=$((queued + 1))
      since=$(sed -n 's/^since=//p' "$f")
      printf 'sirada %s: %ss bekliyor (%s)\n' \
        "$queued" "$((now - ${since:-now}))" "$(sed -n 's/^mode=//p' "$f")"
      grep -v -e '^since=' -e '^mode=' -e '^owner=' "$f" | sed 's/^/  /'
    done
    [ "$queued" -eq 0 ] && printf 'sirada: bos\n'
    avail=$(mem_available_mb)
    [ -n "$avail" ] && printf 'bos bellek: %sMB (taban esigi %sMB, ek slot esigi %sMB)\n' \
      "$avail" "$MEM_BASE_FLOOR" "$MEM_FLOOR"
    exit 0
    ;;
  --stats)
    # Summarise the run log: this is what a dynamic slot count would have to
    # justify itself against — how much time is actually lost queueing, and at
    # what load.
    [ -f "$LOG_FILE" ] || { printf 'log yok: %s\n' "$LOG_FILE"; exit 0; }
    awk -F'\t' '
      { delete f                      # else a short line inherits the last record
        for (i = 1; i <= NF; i++) {
          p = index($i, "=")          # split() would cut a value at its first =
          if (p) f[substr($i, 1, p - 1)] = substr($i, p + 1)
        }
        if (!("queued" in f)) next
        runs++
        q = f["queued"]; sub(/s$/, "", q); q += 0   # force numeric compare
        r = f["ran"];    sub(/s$/, "", r); r += 0
        totq += q; totr += r
        if (f["load"] ~ /^[0-9]/) { split(f["load"], l, ","); totl += l[1]; loadn++ }
        if (q > maxq) { maxq = q; maxcmd = f["cmd"] }
        if (q > 0) waited++
        mode[f["mode"]]++
      }
      END {
        if (!runs) { print "log bos"; exit }
        printf "kosu:             %d\n", runs
        printf "kuyrukta bekledi: %d (%.0f%%)\n", waited, waited * 100 / runs
        printf "toplam bekleme:   %ds (ort %.1fs/kosu)\n", totq, totq / runs
        printf "toplam calisma:   %ds (ort %.1fs/kosu)\n", totr, totr / runs
        printf "bekleme/calisma:  %.1f%%\n", (totr ? totq * 100 / totr : 0)
        if (loadn) printf "ort load (1dk):   %.2f (%d kayit)\n", totl / loadn, loadn
        else       printf "ort load (1dk):   olculemedi\n"
        printf "en uzun bekleme:  %ds -- %s\n", maxq, substr(maxcmd, 1, 80)
        printf "mod dagilimi:    "
        for (m in mode) printf " %s=%d", m, mode[m]
        printf "\n"
      }' "$LOG_FILE"
    exit 0
    ;;
  --low)
    shift
    [ $# -gt 0 ] || { usage; exit 64; }
    if [ -x /usr/sbin/taskpolicy ]; then
      exec /usr/sbin/taskpolicy -b "$@"
    fi
    if command -v ionice >/dev/null 2>&1; then
      exec nice -n 10 ionice -c 3 "$@"
    fi
    exec nice -n 10 "$@"
    ;;
  --queue)
    # Wait for a slot like a normal run, but never skip the command: when the
    # ceiling is hit, run it unslotted. For work that must not be blocked by a
    # long build (a commit and its pre-commit hooks) yet should not race it either.
    shift
    [ $# -gt 0 ] || { usage; exit 64; }
    QUEUE_FALLBACK=1
    MODE=queue
    ;;
  __exec)
    # Internal: runs with the slot's lock already held by the parent locker.
    shift
    slot="$1"
    shift
    # The slot is ours now, so drop the parent's queue entry — otherwise the
    # same run would be listed as both running and waiting.
    [ -n "${HEAVY_WAITER:-}" ] && rm -f "$HEAVY_WAITER"
    printf 'pid=%s\nowner=%s\nstarted=%s\ncwd=%s\ncmd=%s\n' \
      "$$" "$OWNER" "$(date '+%Y-%m-%d %H:%M:%S')" "$PWD" "$*" | redact > "$HOLDER_FILE.$slot"
    # Keep the shared window fed for as long as this lane is held. A full pool
    # always implies at least one holder, so the history exists exactly when
    # somebody needs to judge it. Duplicate samplers are harmless.
    #
    # The loop runs until the trap kills it: a failed sample costs one reading,
    # never the sampler. Letting a transient sampling hiccup end it would leave
    # this lane held for the rest of a long build while the window it was
    # supposed to fill goes thin, quietly freezing growth for everybody else.
    sampler=
    if [ "${HEAVY_NO_SAMPLER:-0}" != 1 ] && cpu_sampling_ok; then
      ( while :; do cpu_sample_append "$POLL_INTERVAL" || sleep "$POLL_INTERVAL"; done ) &
      sampler=$!
    fi
    trap 'rm -f "$HOLDER_FILE.$slot"; [ -n "$sampler" ] && kill "$sampler" 2>/dev/null' EXIT
    export HEAVY_SLOT_HELD=1
    # Go's compiler is a Go program: a lower GOGC trades build time for a lower
    # peak heap, which is what decides whether a huge package fits next to the
    # others. A value the caller set on the command itself always wins.
    [ -n "${HEAVY_GOGC:-}" ] && [ -z "${GOGC:-}" ] && export GOGC="$HEAVY_GOGC"
    [ -n "${HEAVY_GOMEMLIMIT:-}" ] && [ -z "${GOMEMLIMIT:-}" ] && export GOMEMLIMIT="$HEAVY_GOMEMLIMIT"
    # One lane is one heavy process: `pnpm -r check` would otherwise run every
    # workspace package's check side by side inside a single slot. pnpm reads
    # pnpm_config_* (not npm_config_*); a value the caller set wins.
    [ -z "${pnpm_config_workspace_concurrency:-}" ] && export pnpm_config_workspace_concurrency=1
    # Tag only the command, not the sampler or this shell, so the leftover scan
    # sees just what the command started. The trailing "x" keeps one tag from
    # being a prefix of another.
    tag="s${slot}p$$t$(date +%s)x"
    HEAVY_SLOT_TAG=$tag "$@"
    rc=$?
    wait_leftovers "$tag" "$slot"
    [ $rc -eq $RC_LOCK_BUSY ] && rc=$RC_CMD_75
    exit $rc
    ;;
  -h|--help|"")
    usage
    exit 64
    ;;
esac

if [ "${HEAVY_SLOT_HELD:-0}" = 1 ]; then
  # Already running inside a slot (a wrapped command that calls `heavy` again).
  # Queueing here would wait for a slot this very process tree is holding —
  # deadlock on a single-slot machine. Reuse the slot instead.
  run_and_log nested 0 "$@"
fi

if [ -z "$LOCKER" ]; then
  # Neither lockf nor flock: degrade to running unserialized rather than failing.
  exec "$@"
fi

announced=0
mem_announced=0
starve_announced=0
SECONDS=0

while :; do
  # Below the base floor no lane is taken at all, the base one included: a slot
  # that is free while memory is not would start a build straight into thrash.
  mem_low=0
  mem_ok "$MEM_BASE_FLOOR" || mem_low=1
  # The floor guards against stacking builds, not against memory held by
  # everything else. With every lane idle and the wait past MEM_STARVE, the
  # base lane is granted anyway: otherwise idle sessions and caches alone keep
  # the queue shut until every waiter times out.
  if [ "$mem_low" = 1 ] && [ "$MEM_STARVE" -gt 0 ] && [ "$SECONDS" -ge "$MEM_STARVE" ] && pool_idle; then
    mem_low=0
    [ "$starve_announced" -eq 0 ] &&
      printf '[heavy] bellek esigin altinda ama %ss boyunca hicbir slot dolu degil, taban slot veriliyor\n' \
        "$MEM_STARVE" >&2
    starve_announced=1
  fi
  # At its share while others wait: neither take a lane nor grow one this round.
  yielding=0
  must_yield && yielding=1
  [ "$mem_low" = 1 ] || [ "$yielding" = 1 ] || for i in $(seq 1 "$SLOT_LIMIT"); do
    queued=$SECONDS
    HEAVY_WAITER="$WAIT_FILE.$$" try_lock "$LOCK_FILE.$i" "$0" __exec "$i" "$@"
    rc=$?
    # Runs that only started because a lane was granted are tagged, so --stats
    # can show what the growth actually bought.
    runmode="${MODE:-slot}"
    [ "$i" -gt "$SLOTS" ] && runmode="$runmode-grown"
    case $rc in
      $RC_LOCK_BUSY) ;;              # slot busy, try the next one
      $RC_CMD_75)
        log_run "$runmode" "$queued" "$((SECONDS - queued))" 75 "$@"
        exit 75 ;;                   # the command itself exited 75
      *)
        log_run "$runmode" "$queued" "$((SECONDS - queued))" "$rc" "$@"
        exit $rc ;;
    esac
  done

  if [ "$SECONDS" -ge "$WAIT_TIMEOUT" ]; then
    if [ "${QUEUE_FALLBACK:-0}" -eq 1 ]; then
      printf '[heavy] %ss icinde slot acilmadi, komut slotsuz calistiriliyor\n' "$WAIT_TIMEOUT" >&2
      rm -f "$WAIT_FILE.$$"
      run_and_log queue-fallback "$SECONDS" "$@"
    fi
    # The whole command was wrapped, so none of it ran — file edits chained
    # before the build included. Say so plainly: a caller that only sees a
    # failed build would assume its earlier steps went through.
    printf '[heavy] %ss icinde slot acilmadi, komut CALISTIRILMADI: hicbir adimi (dosya duzenlemeleri dahil) uygulanmadi; ayni komutu tekrar calistir\n' "$WAIT_TIMEOUT" >&2
    log_run timeout "$SECONDS" 0 75 "$@"
    exit 75
  fi

  # Side lane. Every lane is taken, but a busy pool is not a busy machine. The
  # verdict comes from history the holders already recorded, so an arrival that
  # finds the machine idle grows and runs *now* — waiting out a second window
  # would only re-measure an idleness that has already been measured.
  #
  # Gradualism lives in the shared grant file, not in the wait: a lane is free the
  # instant the window reads clean, but any further lane — for this run or any
  # other — costs GROW_WINDOW of wall clock after the previous grant, so the
  # memory reading behind the next one already includes the last build's peak.
  # The file is claimed under a lock so two waiters cannot both grow at once.
  # At MAX_SLOTS the queue is hard.
  # A grant opens the first free side lane, not merely this run's next index: a
  # lane another run grew into is already taken, and spending a window on it
  # would stall this run for nothing.
  next_free=
  if [ "$mem_low" = 0 ] && [ "$yielding" = 0 ] && [ "$SLOT_LIMIT" -lt "$MAX_SLOTS" ]; then
    for i in $(seq $((SLOT_LIMIT + 1)) "$MAX_SLOTS"); do
      if slot_is_free "$i"; then next_free=$i; break; fi
    done
  fi
  if [ -n "$next_free" ] &&
     [ "$(since_last_grow)" -ge "$GROW_WINDOW" ] &&
     [ "$(cpu_window_verdict "$GROW_WINDOW")" = clean ] && mem_ok "$MEM_FLOOR" &&
     try_lock "$GROW_FILE.lock" "$BASH" -c '
       last=$(cat "$1" 2>/dev/null); case "$last" in ""|*[!0-9]*) last=0 ;; esac
       now=$(date +%s); [ $((now - last)) -ge "$2" ] || exit 1
       echo "$now" > "$1"' _ "$GROW_FILE" "$GROW_WINDOW" 2>/dev/null; then
    SLOT_LIMIT=$next_free
    printf '[heavy] CPU ortalamasi son %ss boyunca %%%s altinda, ek slot: %s/%s\n' \
      "$GROW_WINDOW" "$CPU_CEIL" "$SLOT_LIMIT" "$MAX_SLOTS" >&2
    continue                          # retry the wider pool at once, no sleep
  fi

  if [ "$mem_low" = 1 ] && [ "$mem_announced" -eq 0 ]; then
    printf '[heavy] bos bellek %sMB < %sMB, bellek acilana kadar bekleniyor\n' \
      "$(mem_available_mb)" "$MEM_BASE_FLOOR" >&2
    mem_announced=1
  fi

  if [ "$announced" -eq 0 ]; then
    # Register in the queue so `heavy --status` can show who is waiting on what.
    printf 'pid=%s\nowner=%s\nsince=%s\nmode=%s\ncwd=%s\ncmd=%s\n' \
      "$$" "$OWNER" "$(date +%s)" \
      "$([ "${QUEUE_FALLBACK:-0}" -eq 1 ] && echo queue || echo slot)" \
      "$PWD" "$*" | redact > "$WAIT_FILE.$$"
    # EXIT does the cleanup; INT/TERM must also *stop* the wait loop. A handler
    # that only deletes the file would return into the loop and keep waiting,
    # invisible to --status but still ready to run the build.
    trap 'rm -f "$WAIT_FILE.$$"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [ "$yielding" = 1 ]; then
      printf '[heavy] bu oturum zaten %s slot tutuyor ve baska oturumlar sirada, oncelik onlarda\n' \
        "$OWNER_MAX" >&2
    elif [ "$mem_low" = 0 ]; then
      printf '[heavy] %s slotun hepsi dolu:\n' "$SLOT_LIMIT" >&2
      for i in $(seq 1 "$SLOT_LIMIT"); do
        printf '[heavy]   slot %s: %s\n' "$i" "$(holder_line "$i")" >&2
      done
    fi
    printf '[heavy] sirada bekleniyor (tavan %ss)...\n' "$WAIT_TIMEOUT" >&2
    announced=1
  fi

  # No lane this round. Sampling doubles as the poll sleep and feeds the shared
  # window, so a `thin` history fills itself in — after GROW_WINDOW of quiet
  # this run's own samples are what turn the verdict clean. A `busy` verdict
  # clears the same way: the offending sample ages out of the window.
  if [ "$SLOT_LIMIT" -lt "$MAX_SLOTS" ]; then
    cpu_sample_append "$POLL_INTERVAL" || sleep "$POLL_INTERVAL"
  else
    sleep "$POLL_INTERVAL"
  fi
done

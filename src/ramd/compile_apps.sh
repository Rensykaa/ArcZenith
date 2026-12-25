#!/system/bin/sh
# ArcZenith: per-app compile worker (fork feature, same Apache-2.0 license as AZenith)
# Reads compile_mode per package from azenithApplist.json and runs
# "cmd package compile" only while charging, idle and screen off.
# Manual run (ignores idle/charging checks): sh compile_apps.sh now
# Log: /data/local/tmp/vixun/compile/compile.log

APPLIST=${APPLIST:-/data/adb/.config/AZenith/gamelist/azenithApplist.json}
D=${D:-/data/local/tmp/vixun}
BAT=${BAT:-/sys/class/power_supply/battery}
DF_PATH=${DF_PATH:-/data}
MIN_BAT=${MIN_BAT:-30}
MAX_TEMP=${MAX_TEMP:-400}
MIN_FREE_MB=${MIN_FREE_MB:-1500}
BUSY_WAIT=${BUSY_WAIT:-600}
IDLE_WAIT=${IDLE_WAIT:-1800}
S=$D/compile
LOG=$S/compile.log
DONE=$S/done
FAILED=$S/failed
PIDF=$S/worker.pid
PENDING=$S/pending.tmp
MODE=$1

mkdir -p "$S" 2>/dev/null
touch "$DONE" "$FAILED" 2>/dev/null

log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

# single instance (loop mode only)
if [ "$MODE" != "now" ]; then
    _op=$(cat "$PIDF" 2>/dev/null)
    if [ -n "$_op" ] && [ "$_op" != "$$" ] && grep -q compile_apps "/proc/$_op/cmdline" 2>/dev/null; then
        exit 0
    fi
    echo "$$" > "$PIDF"
fi

rotate_log() {
    [ -f "$LOG" ] || return 0
    _sz=$(wc -c < "$LOG" 2>/dev/null)
    _sz=$((_sz + 0))
    if [ "$_sz" -gt 102400 ]; then
        tail -n 200 "$LOG" > "$LOG.t" 2>/dev/null && mv "$LOG.t" "$LOG"
    fi
}

# prints "<package> <mode>" for every package whose compile_mode is not default
list_pending() {
    awk '
        # top-level keys: 2 or 4 spaces (daemon writes 2, manager 4)
        /^(  |    )"[^"]+": *\{/ { s = $0; sub(/^ +"/, "", s); sub(/".*/, "", s); pkg = s; next }
        /^(    |        )"compile_mode": *"/ {
            m = $0; sub(/^ +"compile_mode": *"/, "", m); sub(/".*/, "", m)
            if (pkg != "" && (m == "verify" || m == "speed-profile" || m == "speed" || m == "reset")) print pkg, m
        }
    ' "$APPLIST" 2>/dev/null
}

ready() {
    [ "$MODE" = "now" ] && return 0
    WHY=""
    _st=$(cat "$BAT/status" 2>/dev/null)
    case "$_st" in
        Charging|Full) ;;
        *) WHY="battery status=${_st:-?}"; return 1 ;;
    esac
    _cap=$(cat "$BAT/capacity" 2>/dev/null)
    [ "${_cap:-0}" -ge "$MIN_BAT" ] || { WHY="battery ${_cap:-?}% < ${MIN_BAT}%"; return 1; }
    _tmp=$(cat "$BAT/temp" 2>/dev/null)
    [ "${_tmp:-999}" -lt "$MAX_TEMP" ] || { WHY="temp ${_tmp:-?} >= ${MAX_TEMP}"; return 1; }
    _free=$(df -k "$DF_PATH" 2>/dev/null | awk 'NR > 1 { v = int($4 / 1024) } END { print v + 0 }')
    [ "${_free:-0}" -ge "$MIN_FREE_MB" ] || { WHY="free ${_free:-?}MB < ${MIN_FREE_MB}MB"; return 1; }
    _w=$(dumpsys power 2>/dev/null | grep -m1 -o 'mWakefulness=[A-Za-z]*')
    case "$_w" in
        mWakefulness=Asleep|mWakefulness=Dozing) return 0 ;;
        *) WHY="screen ${_w:-unknown}"; return 1 ;;
    esac
}

pkg_ver() { dumpsys package "$1" 2>/dev/null | grep -m1 -o 'versionCode=[0-9]*' | cut -d= -f2; }

mark_done() { # pkg mode ver
    awk -v p="$1" '$1 != p' "$DONE" > "$DONE.t" 2>/dev/null && mv "$DONE.t" "$DONE"
    echo "$1 $2 $3" >> "$DONE"
}

run_one() { # pkg mode ver
    if [ "$2" = "reset" ]; then
        _out=$(cmd package compile --reset "$1" 2>&1)
    else
        _out=$(cmd package compile -m "$2" -f -p PRIORITY_BACKGROUND "$1" 2>&1)
    fi
    case "$_out" in
        *Success*)
            mark_done "$1" "$2" "$3"
            log "OK $1 mode=$2 ver=$3"
            ;;
        *)
            echo "$1 $2 $3" >> "$FAILED"
            log "FAIL $1 mode=$2 ver=$3: $(echo "$_out" | head -n 1 | cut -c1-120)"
            ;;
    esac
}

pass() {
    WORK_LEFT=0
    rotate_log
    list_pending > "$PENDING"
    while read -r _pkg _mode; do
        [ -n "$_pkg" ] || continue
        _ver=$(pkg_ver "$_pkg")
        if [ -z "$_ver" ]; then
            [ "$MODE" = "now" ] && log "SKIP $_pkg not installed"
            continue
        fi
        grep -qxF "$_pkg $_mode $_ver" "$DONE" 2>/dev/null && continue
        grep -qxF "$_pkg $_mode $_ver" "$FAILED" 2>/dev/null && continue
        if ready; then
            run_one "$_pkg" "$_mode" "$_ver"
        else
            WORK_LEFT=1
            _wn=$(date +%s)
            if [ $((_wn - ${LAST_WHY:-0})) -ge 1800 ]; then LAST_WHY=$_wn; log "WAIT $_pkg: $WHY"; fi
            break
        fi
    done < "$PENDING"
    rm -f "$PENDING"
}

if [ "$MODE" = "now" ]; then
    pass
    exit 0
fi

while :; do
    [ -s "$APPLIST" ] && pass
    if [ "$WORK_LEFT" = "1" ]; then sleep "$BUSY_WAIT"; else sleep "$IDLE_WAIT"; fi
done

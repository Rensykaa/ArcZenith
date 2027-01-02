#!/system/bin/sh
# Copyright 2026 Rensykaa
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ArcZenith - Adaptive RAM daemon (runs as root)
# Modified by: Rensykaa (fork) - pushed notification tag/title under the AZenith name
# usage: ram_daemon.sh stop|info|sessions [N]|fstrim|prio add|rm|list [pkg]|restrict add|rm|list [pkg]
# The daemon loop lives in ramd_rs/ (binary ram_daemon_rs).
# Game RAM Guard (formerly "game mode"; RAM/priority only, no CPU/GPU): gamelist.txt + $D/gamelist + AZenith azenithApplist.json -> one soft sweep, no routine kill while playing; off: $D/no_gamemode
# Sessions/learning/heat (game_stats.sh): $D/game_sessions.log, $D/game_learn (per-game sweep aggressiveness), battery-temp aware | off: $D/no_learn, $D/no_heat_aware, $D/no_heat_notify | thresholds: $D/heat.cfg
# Kill-regret (regret.sh): an app reopened <90 s after the daemon killed it ranks lower; 3 regrets/24 h = skipped by the normal kill pass | off: $D/no_regret
# ZRAM-aware (zram_aware.sh): swap usage steers trim/kill levels and the game sweep target; off: $D/no_zram_aware | thresholds: $D/zram_thr.cfg (ZR_SAT/ZR_LOW/ZR_COMPACT)
# whitelist: $D/ram_whitelist | off flags: $D/no_usap, $D/no_fstrim | fstrim hours: $D/fstrim_hours (1-48, default 3)

case "$0" in */*) _bd0=${0%/*} ;; *) _bd0=. ;; esac
. "$_bd0/common.sh"
. "$_bd0/zram_aware.sh"
. "$_bd0/game_stats.sh"
. "$_bd0/regret.sh"
PIDF=$D/ramd.pid
LOG=$D/ramd.log
WL=$D/ram_whitelist
PRIOF=$D/app_priority
RESF=$D/app_restrict
mkdir -p "$D"

BASE_INT=5; FAST_INT=5; GAME_INT=6; OFF_INT=60; LOG_MAX=65536
PROCD=/proc
case "$0" in */*) _bd=${0%/*} ;; *) _bd=. ;; esac
GL_BASE="$_bd/gamelist.txt"; GAME_SWEEP_AVAIL=55
# Game safe: a known game (gamelist.txt / AZenith list) is never picked by the kill pass, even in background (floating window, app switch). off: $D/no_game_safe
GAME_SAFE=1; [ -f "$D/no_game_safe" ] && GAME_SAFE=0
AZ_PROF=/data/adb/.config/AZenith/API/current_profile
AZ_GL=/data/adb/.config/AZenith/gamelist/azenithApplist.json; AZ_STAMP=$D/az_gamelist.cache
TRIM_GAP=300
TOPCS=${TOPCS:-/dev/cpuset/top-app/cgroup.procs}
_ps=$(getconf PAGESIZE 2>/dev/null); case "$_ps" in ''|*[!0-9]*) _ps=4096 ;; esac; PAGE_KB=$((_ps / 1024))
_fh=$(cat "$D/fstrim_hours" 2>/dev/null); case "$_fh" in ''|*[!0-9]*) _fh=3 ;; esac
[ "$_fh" -ge 1 ] && [ "$_fh" -le 48 ] || _fh=3
FSTRIM_GAP=$((_fh * 3600)); FSTRIM_F="$D/fstrim_last"
MEM_MB=$(awk '/^MemTotal/{printf "%d", $2/1024}' /proc/meminfo)
SWAP_KB=$(awk '/^SwapTotal/{print $2}' /proc/meminfo)
if [ -f "$D/ram_tier" ]; then TIER=$(cat "$D/ram_tier")
elif [ "$MEM_MB" -lt 3000 ]; then TIER=3
elif [ "$MEM_MB" -lt 4300 ]; then TIER=4
elif [ "$MEM_MB" -lt 6200 ]; then TIER=6
elif [ "$MEM_MB" -lt 8300 ]; then TIER=8
else TIER=12; fi

case "$TIER" in
    3)  LV1_AVAIL=35; LV2_AVAIL=22; OFF_AVAIL=45; LV1_PSI=2; LV2_PSI=8;  COOLDOWN=30; CACHED_ADJ=800  ;;
    4)  LV1_AVAIL=32; LV2_AVAIL=20; OFF_AVAIL=42; LV1_PSI=3; LV2_PSI=10; COOLDOWN=40; CACHED_ADJ=800  ;;
    6)  LV1_AVAIL=28; LV2_AVAIL=16; OFF_AVAIL=38; LV1_PSI=3; LV2_PSI=10; COOLDOWN=45; CACHED_ADJ=900  ;;
    8)  LV1_AVAIL=24; LV2_AVAIL=13; OFF_AVAIL=34; LV1_PSI=4; LV2_PSI=12; COOLDOWN=60; CACHED_ADJ=900  ;;
    *)  LV1_AVAIL=18; LV2_AVAIL=9;  OFF_AVAIL=28; LV1_PSI=5; LV2_PSI=15; COOLDOWN=90; CACHED_ADJ=900  ;;
esac
case "$TIER" in
    3) MEMFACTOR=LOW;      MAXCACHED=16; REORANK=1 ;;
    4) MEMFACTOR=LOW;      MAXCACHED=20; REORANK=1 ;;
    6) MEMFACTOR=LOW;      MAXCACHED=24; REORANK=1 ;;
    8) MEMFACTOR="";       MAXCACHED=32; REORANK=0 ;;
    *) MEMFACTOR="";       MAXCACHED=48; REORANK=0 ;;
esac
case "$TIER" in
    3) USAP_MAX=2; USAP_MIN=1; USAP_THR=1; USAP_DLY=4000 ;;
    4) USAP_MAX=3; USAP_MIN=1; USAP_THR=1; USAP_DLY=3000 ;;
    6) USAP_MAX=4; USAP_MIN=2; USAP_THR=2; USAP_DLY=2500 ;;
    8) USAP_MAX=6; USAP_MIN=2; USAP_THR=3; USAP_DLY=2000 ;;
    *) USAP_MAX=8; USAP_MIN=3; USAP_THR=4; USAP_DLY=1500 ;;
esac
SDK=$(getprop ro.build.version.sdk)

if [ -z "$SWAP_KB" ] || [ "$SWAP_KB" -eq 0 ]; then
    NOSWAP=1
    LV1_AVAIL=$((LV1_AVAIL + 4)); LV2_AVAIL=$((LV2_AVAIL + 3)); OFF_AVAIL=$((OFF_AVAIL + 3))
else
    NOSWAP=0
fi
DEEP_AVAIL=$((LV2_AVAIL / 2))
load_zr_cfg

revert_usap() {
    for k in usap_pool_enabled usap_pool_size_max usap_pool_size_min usap_refill_threshold usap_pool_refill_delay_ms; do
        device_config delete runtime_native "$k" >/dev/null 2>&1
    done
}
apply_usap() {
    if [ "${SDK:-0}" -ge 29 ] && [ ! -f "$D/no_usap" ]; then
        device_config put runtime_native usap_pool_size_max "$USAP_MAX" >/dev/null 2>&1
        device_config put runtime_native usap_pool_size_min "$USAP_MIN" >/dev/null 2>&1
        device_config put runtime_native usap_refill_threshold "$USAP_THR" >/dev/null 2>&1
        device_config put runtime_native usap_pool_refill_delay_ms "$USAP_DLY" >/dev/null 2>&1
        device_config put runtime_native usap_pool_enabled true >/dev/null 2>&1
    else revert_usap; fi
}
apply_am() {
    apply_usap
    if [ -n "$MEMFACTOR" ]; then am memory-factor set "$MEMFACTOR" >/dev/null 2>&1
    else am memory-factor reset >/dev/null 2>&1; fi
    device_config put activity_manager max_cached_processes "$MAXCACHED" >/dev/null 2>&1
    device_config put activity_manager max_empty_app_processes "$((MAXCACHED / 2))" >/dev/null 2>&1
    if [ "$REORANK" = 1 ]; then device_config put activity_manager use_oom_re_ranking true >/dev/null 2>&1
    else device_config delete activity_manager use_oom_re_ranking >/dev/null 2>&1; fi
    if [ -f "$D/lmkd_tune" ] && ! zram_mod_on; then
        device_config put lmkd_native use_minfree_levels true >/dev/null 2>&1
        device_config put lmkd_native thrashing_limit_critical 60 >/dev/null 2>&1
    else
        device_config delete lmkd_native use_minfree_levels >/dev/null 2>&1
        device_config delete lmkd_native thrashing_limit_critical >/dev/null 2>&1
    fi
    if [ "$NOSWAP" = 0 ]; then device_config put activity_manager use_compaction true >/dev/null 2>&1
    else device_config delete activity_manager use_compaction >/dev/null 2>&1; fi
}
revert_am() {
    revert_usap
    for k in max_cached_processes max_empty_app_processes use_oom_re_ranking use_compaction; do
        device_config delete activity_manager "$k" >/dev/null 2>&1
    done
    device_config delete lmkd_native use_minfree_levels >/dev/null 2>&1
    device_config delete lmkd_native thrashing_limit_critical >/dev/null 2>&1
    am memory-factor reset >/dev/null 2>&1
}

load_games() {
    GAMES="
$({ cat "$GL_BASE"; echo; cat "$D/gamelist"; } 2>/dev/null | tr -d '\r')
"
    PRIOS="
$(grep -hv '^#' "$PRIOF" 2>/dev/null | tr -d '\r')
"
    WLS="
$(grep -hv '^#' "$WL" 2>/dev/null | tr -d '\r')
"
}
# cheap change check: true when the AZenith list is new and newer than the stamp (missing file = no)
az_gl_changed() { [ -f "$AZ_GL" ] && { [ ! -f "$AZ_STAMP" ] || [ "$AZ_GL" -nt "$AZ_STAMP" ]; }; }
# AZenith game list (azenithApplist.json): top-level keys only (2 or 4 spaces, "pkg": {), own newline list like
# $GAMES. Parsed only when the file is newer than the stamp; missing/empty/minified = empty list. Cheap when unchanged.
load_az_games() {
    if ! [ -f "$AZ_GL" ]; then rm -f "$AZ_STAMP"           # list gone (uninstalled): drop the cache, $GAMES alone
    elif az_gl_changed; then
        if sed -nE 's/^( {2}| {4})"([^"]*)": *\{.*/\2/p' "$AZ_GL" 2>/dev/null | grep -v '^com\.example\.' | tr -d '\r' > "$AZ_STAMP.tmp"; then
            mv "$AZ_STAMP.tmp" "$AZ_STAMP"
        else
            : > "$AZ_STAMP"; rm -f "$AZ_STAMP.tmp"          # unreadable file: empty list, retried on next change
        fi
    fi
    AZ_GAMES="
$(cat "$AZ_STAMP" 2>/dev/null)
"
}

nice_of() { _st=$(cat "/proc/$1/stat" 2>/dev/null) || return 1; _st=${_st##*) }; set -- $_st; echo "${17}"; }
set_nice() {
    [ "$IS_ROOT" = 1 ] || return 0
    for _rp in $(pidof "$1" 2>/dev/null); do
        _cur=$(nice_of "$_rp"); case "$_cur" in ''|*[!0-9-]*) continue ;; esac
        [ "$_cur" = "$2" ] && continue
        renice -n $(( $2 - _cur )) -p "$_rp" >/dev/null 2>&1 </dev/null
        [ "$(nice_of "$_rp")" = "$2" ] || echo "renice:$1" >> "$D/denied.log"
    done
}
prio_on() {
    set_nice "$1" -4
    cmd activity set-standby-bucket "$1" active >/dev/null 2>&1 </dev/null
    cmd appops set "$1" RUN_IN_BACKGROUND allow >/dev/null 2>&1 </dev/null
    cmd appops set "$1" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1 </dev/null
    cmd activity set-bg-restriction-level --user 0 "$1" unrestricted >/dev/null 2>&1 </dev/null
    cmd deviceidle whitelist +"$1" >/dev/null 2>&1 </dev/null
}
prio_off() {
    set_nice "$1" 0

    cmd activity set-standby-bucket "$1" working_set >/dev/null 2>&1 </dev/null
    cmd appops set "$1" RUN_IN_BACKGROUND default >/dev/null 2>&1 </dev/null
    cmd appops set "$1" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1 </dev/null
    cmd activity set-bg-restriction-level --user 0 "$1" adaptive >/dev/null 2>&1 </dev/null
    cmd deviceidle whitelist -"$1" >/dev/null 2>&1 </dev/null
}
prio_each() {
    for _l in $(grep -hv '^#' "$PRIOF" 2>/dev/null | tr -d '\r'); do "$1" "$_l"; done
}

restrict_on() {
    cmd appops set "$1" RUN_ANY_IN_BACKGROUND ignore >/dev/null 2>&1 </dev/null
    cmd appops set "$1" RUN_IN_BACKGROUND ignore >/dev/null 2>&1 </dev/null
    cmd activity set-standby-bucket "$1" restricted >/dev/null 2>&1 </dev/null
    cmd activity set-bg-restriction-level --user 0 "$1" restricted >/dev/null 2>&1 </dev/null
}
restrict_off() {
    cmd appops set "$1" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1 </dev/null
    cmd appops set "$1" RUN_IN_BACKGROUND default >/dev/null 2>&1 </dev/null
    cmd activity set-standby-bucket "$1" working_set >/dev/null 2>&1 </dev/null
    cmd activity set-bg-restriction-level --user 0 "$1" adaptive >/dev/null 2>&1 </dev/null
}
restrict_each() {
    for _l in $(grep -hv '^#' "$RESF" 2>/dev/null | tr -d '\r'); do
        if [ "$1" = restrict_on ]; then
            case "$PRIOS" in *"
$_l
"*) continue ;; esac
            [ "$_l" = "$GAMING" ] && continue
        fi
        "$1" "$_l"
    done
}

gm_on() {
    [ -f "$D/opt_game_mode" ] || return 0
    [ -f "$D/game_mode_orig" ] && gm_off
    _o=$(cmd game mode "$1" 2>/dev/null </dev/null | tr 'A-Z' 'a-z' | grep -oE 'standard|performance|battery|custom' | head -n1)
    [ "$_o" = performance ] && return 0
    case "$_o" in standard|battery) ;; *) _o=standard ;; esac
    echo "$1|$_o" > "$D/game_mode_orig"
    cmd game set --mode performance "$1" >/dev/null 2>&1 </dev/null || { rm -f "$D/game_mode_orig"; log "game_mode: set failed $1"; }
}
gm_off() {
    [ -f "$D/game_mode_orig" ] || return 0
    IFS='|' read -r _gmp _gmm < "$D/game_mode_orig"
    [ -n "$_gmp" ] && cmd game set --mode "${_gmm:-standard}" "$_gmp" >/dev/null 2>&1 </dev/null
    rm -f "$D/game_mode_orig"
}

# Root: game process gets a negative oom_score_adj = lmkd never kills it. -750 is distinct from AMS values
# (persistent -800/-900), so detection can recognise it. AMS overwrites the value on every state change
# (floating window, home, ...), so it is re-applied from the loop. Off: touch $D/no_oom_protect
OOM_PROT=-750
oom_protect() {
    [ "$IS_ROOT" = 1 ] && [ ! -f "$D/no_oom_protect" ] || return 0
    for _op in $(pidof "$1" 2>/dev/null); do
        read -r _oa 2>/dev/null < "$PROCD/$_op/oom_score_adj" || continue
        if [ "$_oa" -gt "$OOM_PROT" ] 2>/dev/null; then
            echo "$_oa" > "$D/oom_orig.$_op"     # value AMS wrote: oom_unprotect puts exactly this back
            echo "$OOM_PROT" > "$PROCD/$_op/oom_score_adj" 2>/dev/null
        fi
    done
    return 0
}
oom_unprotect() { # value left behind by us -> neutral previous-app level; AMS corrects it on its next update
    [ -n "$1" ] || return 0
    for _op in $(pidof "$1" 2>/dev/null); do
        read -r _oa 2>/dev/null < "$PROCD/$_op/oom_score_adj" || continue
        [ "$_oa" = "$OOM_PROT" ] || continue
        _ov=$(cat "$D/oom_orig.$_op" 2>/dev/null)
        # unknown: 200 (perceptible). Never 700 = previous-app level: lmkd kills it first and AMS may not rewrite it
        case "$_ov" in ''|*[!0-9]*) _ov=200 ;; esac
        echo "$_ov" > "$PROCD/$_op/oom_score_adj" 2>/dev/null
        rm -f "$D/oom_orig.$_op"
    done
    return 0
}
# game still on screen without being the focused app (floating window, split-screen, PiP): adj <= 100 (visible)
game_alive() {
    for _gp in $(pidof "$1" 2>/dev/null); do
        read -r _ga 2>/dev/null < "$PROCD/$_gp/oom_score_adj" || continue
        [ "$_ga" -le 100 ] 2>/dev/null && return 0
    done
    return 1
}
boost_game() {
    prio_on "$1"
    gm_on "$1"
    echo "$1" > "$D/game_boosted"
}
unboost_game() {
    gm_off
    _bp=$(cat "$D/game_boosted" 2>/dev/null)
    oom_unprotect "$_bp"
    [ -n "$_bp" ] || return 0
    case "$PRIOS" in *"
$_bp
"*) rm -f "$D/game_boosted"; return 0 ;; esac
    prio_off "$_bp"
    grep -qxF "$_bp" "$RESF" 2>/dev/null && restrict_on "$_bp"
    rm -f "$D/game_boosted"
}

GAO_BK="$D/orig_appops_game"; GAO_PID=""
game_appops_on() {
    [ -s "$D/appops_game.cfg" ] && [ ! -f "$D/no_game_appops" ] || return 0
    ( AO_BK="$GAO_BK" AO_SKIP="$1" AO_MAX=10 sh "$_bd/appops_apply.sh" "$D/appops_game.cfg" "$D/appops_game.log" game ) >/dev/null 2>&1 &
    GAO_PID=$!
}
game_appops_off() {
    [ -f "$GAO_BK" ] || [ -n "$GAO_PID" ] || return 0
    _gp=$GAO_PID; GAO_PID=""
    _gr() {
        _n=0; while [ -n "$_gp" ] && kill -0 "$_gp" 2>/dev/null && [ "$_n" -lt 40 ]; do sleep 1; _n=$((_n + 1)); done
        sh "$_bd/appops_apply.sh" restore "$GAO_BK"
    }
    if [ "$1" = sync ]; then _gr >/dev/null 2>&1; else ( _gr ) >/dev/null 2>&1 & fi
}

log() {
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt $LOG_MAX ]; then
        tail -n 200 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
    echo "$(date +%H:%M:%S) $*" >> "$LOG"
}

run_fstrim() {
    _t0=$(date +%s)
    sm fstrim > "$D/fstrim.out" 2>&1 </dev/null; _rc=$?
    if [ "$_rc" != 0 ] && [ "$IS_ROOT" = 1 ]; then
        fstrim -v /data > "$D/fstrim.out" 2>&1 </dev/null; _rc=$?
    fi
    _fo=$(head -c 200 "$D/fstrim.out" 2>/dev/null | tr '\n' ' ')
    log "fstrim rc=$_rc $(( $(date +%s) - _t0 ))s ${_fo}"
}
FSTRIM_PID=""
maybe_fstrim() {
    [ -f "$D/no_fstrim" ] && return 0
    [ $((now - FSTRIM_LAST)) -ge "$FSTRIM_GAP" ] || return 0
    _fl=$(cat "$FSTRIM_F" 2>/dev/null); case "$_fl" in ''|*[!0-9]*) _fl=0 ;; esac
    if [ "$_fl" -gt "$FSTRIM_LAST" ] && [ "$_fl" -le "$now" ]; then FSTRIM_LAST=$_fl; return 0; fi
    [ -n "$FSTRIM_PID" ] && kill -0 "$FSTRIM_PID" 2>/dev/null && return 0
    FSTRIM_LAST=$now; echo "$now" > "$FSTRIM_F"
    run_fstrim &
    FSTRIM_PID=$!
}

daemon_pid() {
    _dp=$(cat "$PIDF" 2>/dev/null)
    [ -n "$_dp" ] && tr '\0' ' ' 2>/dev/null < "/proc/$_dp/cmdline" | grep -q ram_daemon && echo "$_dp"
}

[ "$1" = stop ] && { _sp=$(daemon_pid); [ -n "$_sp" ] && kill "$_sp" 2>/dev/null; rm -f "$PIDF"; load_games; unboost_game; game_appops_off sync; prio_each prio_off; restrict_each restrict_off; revert_am; exit 0; }

read_avail() {
    _t=0; _a=0
    while read -r _k _v _; do
        case "$_k" in MemTotal:) _t=$_v ;; MemAvailable:) _a=$_v; break ;; esac
    done < /proc/meminfo
    if [ "$_t" -gt 0 ] 2>/dev/null; then AVAIL=$((_a * 100 / _t)); else AVAIL=100; fi
}
read_psi() {
    PSI=0
    [ -r /proc/pressure/memory ] || return 0
    _a=""; read -r _k _a _ 2>/dev/null < /proc/pressure/memory
    _v=${_a#avg10=}
    case "$_v" in ''|*[!0-9.]*) return 0 ;; esac
    _i=${_v%%.*}; _f=${_v#*.}; [ "$_f" = "$_v" ] && _f=0
    PSI=$((_i * 10 + ${_f%"${_f#?}"}))
}
avail_pct() { read_avail; echo "$AVAIL"; }

pick_game() {
    GAME_PKG=""
    for _n in $FG_TOP; do
        case "$GAMES" in *"
$_n
"*) GAME_PKG=$_n; break ;; esac
    done
    return 0
}
fg_top_fast() {
    [ -r "$TOPCS" ] || return 1
    FG_TOP=" "
    while read -r _tp; do
        read -r _adj 2>/dev/null < "$PROCD/$_tp/oom_score_adj" || continue
        case "$_adj" in 0|"$OOM_PROT") ;; *) continue ;; esac
        _n=""; read -r _n 2>/dev/null < "$PROCD/$_tp/cmdline"
        _n=${_n%%[!a-zA-Z0-9_.]*}
        case "$_n" in *.*) FG_TOP="$FG_TOP$_n " ;; esac
    done < "$TOPCS"
    [ "$FG_TOP" = " " ] && return 1
    pick_game
}
FULL_TICK=""; CAND_KEY=""
ensure_full() { [ "$FULL_TICK" = "$now" ] || fg_scan; }
fg_scan() {
    FG_PKGS=" "; FG_TOP=" "; GAME_PKG=""; _cs_ok=0
    for _p in "$PROCD"/[0-9]*; do
        read -r _adj 2>/dev/null < "$_p/oom_score_adj" || continue
        case "$_adj" in 0|"$OOM_PROT") ;; *) continue ;; esac
        _n=""; read -r _n 2>/dev/null < "$_p/cmdline"
        _n=${_n%%[!a-zA-Z0-9_.]*}
        case "$_n" in ''|*.*) ;; *) continue ;; esac
        [ -n "$_n" ] || continue
        FG_PKGS="$FG_PKGS$_n "
        _cs=""; read -r _cs 2>/dev/null < "$_p/cpuset"
        if [ -n "$_cs" ]; then
            _cs_ok=1
            case "$_cs" in */top-app*) FG_TOP="$FG_TOP$_n " ;; esac
        fi
    done
    [ "$_cs_ok" = 0 ] && FG_TOP=$FG_PKGS
    pick_game
    FULL_TICK=$now
}

protected() {
    case "$1" in
        android|com.android.systemui|com.android.phone|com.android.settings|com.android.providers*|\
        com.google.android.gms*|com.google.android.gsf*|*inputmethod*|*keyboard*|*launcher*|*Launcher*|\
        *dialer*|*telecom*|*axeron*|*shizuku*|zx.azenith*) return 0 ;;
    esac
    case "$1" in
        com.topjohnwu.magisk*|*magisk*|*kernelsu*|*ksunext*|*sukisu*|*apatch*|*lsposed*|*shizuku*|*dhizuku*|\
        com.rosan.*|com.termux*|*brevent*|com.android.shell) return 0 ;;
    esac
    if [ "$2" = 1 ]; then
        case "$1" in com.android.*|com.mediatek*|com.qualcomm*|com.transsion.*|com.google.android.ext*|\
        com.google.android.permissioncontroller|com.google.android.packageinstaller) return 0 ;; esac
    fi
    if [ "$GAME_SAFE" = 1 ]; then
        case "$GAMES$AZ_GAMES" in *"
$1
"*) return 0 ;; esac
    fi
    case "$FG_PKGS" in *" $1 "*) return 0 ;; esac
    case "$PRIOS" in *"
$1
"*) return 0 ;; esac
    case "$WLS" in *"
$1
"*) return 0 ;; esac
    case "$REGS" in *"
$1
"*) [ "$2" = 1 ] || return 0 ;; esac
    return 1
}

build_cands() {
    [ "$CAND_KEY" = "$1/$2/$now" ] && return 0
    CAND_KEY="$1/$2/$now"
    : > "$D/cand.tmp"
    for _p in "$PROCD"/[0-9]*; do
        read -r _adj 2>/dev/null < "$_p/oom_score_adj" || continue
        [ "$_adj" -ge "$1" ] 2>/dev/null || continue
        if [ "$_adj" -ge 600 ] && [ "$_adj" -lt 700 ]; then continue; fi
        _n=""; read -r _n 2>/dev/null < "$_p/cmdline"
        _n=${_n%%[!a-zA-Z0-9_.:]*}
        case "$_n" in ''|*[!a-zA-Z0-9_.:]*) continue ;; esac
        _pk=${_n%%:*}
        case "$_pk" in *.*) ;; *) continue ;; esac
        protected "$_pk" "$2" && continue
        _rss=0; _rp=0
        read -r _ _rp _ 2>/dev/null < "$_p/statm" && _rss=$((_rp * PAGE_KB))
        echo "${_p##*/} $_n $_pk $_rss" >> "$D/cand.tmp"
    done
}

rank_cands() {
    [ -s "$RGF" ] || echo "0 #v1" > "$RGF"
    awk -v now="$now" '
        FNR==1 { fi++ }
        fi==1 { if ($2 !~ /^[-#]/) { if (!($2 in last) || $1 > last[$2]) last[$2]=$1; cnt[$2]++ } next }
        fi==2 { if ($2 !~ /^#/ && now - $1 < 86400) rg[$2]++; next }
        { rss[$3] += $4 }
        END { for (p in rss) { idle = (p in last) ? (now - last[p]) / 60 : 720; if (idle < 0) idle = 0
              printf "%d %s %d\n", rss[p] * (1 + idle / 30) / (1 + cnt[p] / 5 + 2 * rg[p]), p, rss[p] } }
    ' "$D/usage.log" "$RGF" "$D/cand.tmp" | sort -rn > "$D/rank.tmp"
}

kill_until() {
    _kn=0; _dead=0; : > "$D/last_kill"
    while read -r _s _pk _rss; do
        [ "$_kn" -ge "$2" ] && break
        am kill --user 0 "$_pk" >/dev/null 2>&1 </dev/null
        regret_note_kill "$_pk"
        _kn=$((_kn + 1))
        echo "$_pk($((_rss / 1024))M)" >> "$D/last_kill"
        sleep 0.4
        pidof "$_pk" >/dev/null 2>&1 || _dead=$((_dead + 1))
        read_avail
        [ "$AVAIL" -ge "$1" ] && break
    done < "$D/rank.tmp"
    KILLED=$_kn; DEAD=$_dead
    [ "$_kn" -gt 0 ] && CAND_KEY=""
}
reclaim() {
    build_cands "$2" "$3"
    rank_cands
    kill_until "$1" "$4"
}

trim_top() {
    TRIMN=0
    sort -k4,4 -rn "$D/cand.tmp" > "$D/trim.tmp"
    while read -r _pid _name _pk _rss; do
        [ "$TRIMN" -ge "$1" ] && break
        case "$TRIMMED" in *" $_name "*) continue ;; esac
        am send-trim-memory --user 0 "$_pid" COMPLETE >/dev/null 2>&1 </dev/null
        TRIMMED="$TRIMMED$_name "
        TRIMN=$((TRIMN + 1))
    done < "$D/trim.tmp"
}
TRIMMED=" "; COMPACTED=" "

deep_clean() {
    sync
    [ "$NOSWAP" = 0 ] && [ "${HEAT:-0}" = 0 ] && cmd activity compact system >/dev/null 2>&1 </dev/null
}

# Compress the biggest cached apps (cmd activity compact full: anon + file pages) instead of killing them.
# Only with swap, zram still roomy (ZU < ZR_COMPACT), not hot, apps >= 40 MB; same app at most once per TRIM_GAP.
# Needs $D/cand.tmp (build_cands) first and sets AVAIL afterwards. off: touch $D/no_compact_top
compact_top() {
    CT_N=0
    [ "$NOSWAP" = 0 ] && [ "$ZR_AWARE" = 1 ] && [ ! -f "$D/no_compact_top" ] && [ "${HEAT:-0}" = 0 ] || return 0
    [ "${ZU:-100}" -lt "${ZR_COMPACT:-0}" ] 2>/dev/null || return 0
    _cb=$AVAIL; _cn=""
    sort -k4,4 -rn "$D/cand.tmp" > "$D/ctop.tmp"
    while read -r _pid _name _pk _rss; do
        [ "$CT_N" -ge "$1" ] && break
        [ "${_rss:-0}" -ge 40960 ] 2>/dev/null || break
        case "$COMPACTED" in *" $_name "*) continue ;; esac
        cmd activity compact full "$_pid" >/dev/null 2>&1 </dev/null
        COMPACTED="$COMPACTED$_name "
        _cn="$_cn$_pk($((_rss / 1024))M) "
        CT_N=$((CT_N + 1))
    done < "$D/ctop.tmp"
    [ "$CT_N" -gt 0 ] || return 0
    sleep 1; read_avail
    log "compact n=$CT_N avail ${_cb}%->${AVAIL}% [$_cn]"
}

grep -q '^0 #v2' "$D/usage.log" 2>/dev/null || printf '0 -\n0 #v2\n' > "$D/usage.log"

if [ "$1" = sessions ]; then
    sessions_report "$2"
    exit 0
fi

if [ "$1" = info ]; then
    read_avail; read_psi; load_games; fg_scan
    _fl=$(cat "$FSTRIM_F" 2>/dev/null); case "$_fl" in ''|*[!0-9]*) _fla=never ;; *) _fla="$(( ($(date +%s) - _fl) / 60 ))m ago" ;; esac
    echo "mem=${MEM_MB}MB tier=${TIER}GB noswap=${NOSWAP} memfactor=${MEMFACTOR:-default} maxcached=${MAXCACHED} rerank=${REORANK} usap=$([ -f "$D/no_usap" ] && echo off || echo "${USAP_MIN}-${USAP_MAX}/${USAP_THR}/${USAP_DLY}ms")"
    echo "lmkd_tune=$([ -f "$D/lmkd_tune" ] && { zram_mod_on && echo skipped-zram || echo on; } || echo off) prio=$(grep -hv "^#" "$PRIOF" 2>/dev/null | grep -c .) restrict=$(grep -hv "^#" "$RESF" 2>/dev/null | grep -c .) oom_prot=$([ "$IS_ROOT" = 1 ] && [ ! -f "$D/no_oom_protect" ] && echo on || echo off) game_guard=$([ -f "$D/no_gamemode" ] && echo off || echo on)/$(grep -c . "$GL_BASE" 2>/dev/null)games"
    echo "lv1=${LV1_AVAIL}% lv2=${LV2_AVAIL}% deep<${DEEP_AVAIL}% off=${OFF_AVAIL}% psi=${LV1_PSI}/${LV2_PSI} cd=${COOLDOWN}s adj>=${CACHED_ADJ} fstrim=$([ -f "$D/no_fstrim" ] && echo off || echo "${_fh}h last=${_fla}")"
    echo "live: avail=${AVAIL}% psi_avg10=$((PSI / 10)).$((PSI % 10)) top=[${FG_TOP# }] all_adj0=[${FG_PKGS# }]"
    zram_info
    heat_info
    regret_info
    exit 0
fi

if [ "$1" = prio ]; then
    case "$2" in
        add)
            case "$3" in ''|*[!a-zA-Z0-9_.]*) echo "invalid package"; exit 1 ;; esac
            pm path "$3" >/dev/null 2>&1 || { echo "not installed: $3"; exit 1; }
            if grep -qxF "$3" "$RESF" 2>/dev/null; then
                restrict_off "$3"; grep -vxF "$3" "$RESF" > "$RESF.tmp"; mv "$RESF.tmp" "$RESF"
                echo "(removed from restrict list)"
            fi
            grep -qxF "$3" "$PRIOF" 2>/dev/null || echo "$3" >> "$PRIOF"
            prio_on "$3"; echo "priority ON: $3" ;;
        rm)
            case "$3" in ''|*[!a-zA-Z0-9_.]*) echo "invalid package"; exit 1 ;; esac
            prio_off "$3"
            [ -f "$PRIOF" ] && { grep -vxF "$3" "$PRIOF" > "$PRIOF.tmp"; mv "$PRIOF.tmp" "$PRIOF"; }
            echo "priority OFF: $3" ;;
        *) cat "$PRIOF" 2>/dev/null ;;
    esac
    exit 0
fi

if [ "$1" = restrict ]; then
    load_games; FG_PKGS=" "
    case "$2" in
        add)
            case "$3" in ''|*[!a-zA-Z0-9_.]*) echo "invalid package"; exit 1 ;; esac
            pm path "$3" >/dev/null 2>&1 || { echo "not installed: $3"; exit 1; }
            case "$PRIOS" in *"
$3
"*) echo "refused: $3 is in the priority list (prio rm $3 first)"; exit 1 ;; esac
            if protected "$3" 1; then echo "refused: $3 is protected (system / manager / launcher / whitelist)"; exit 1; fi
            grep -qxF "$3" "$RESF" 2>/dev/null || echo "$3" >> "$RESF"
            restrict_on "$3"; echo "restricted: $3" ;;
        rm)
            case "$3" in ''|*[!a-zA-Z0-9_.]*) echo "invalid package"; exit 1 ;; esac
            restrict_off "$3"
            [ -f "$RESF" ] && { grep -vxF "$3" "$RESF" > "$RESF.tmp"; mv "$RESF.tmp" "$RESF"; }
            echo "unrestricted: $3" ;;
        *) cat "$RESF" 2>/dev/null ;;
    esac
    exit 0
fi

if [ "$1" = fstrim ]; then
    date +%s > "$FSTRIM_F"; run_fstrim
    echo "fstrim rc=$_rc ${_fo}"; exit 0
fi

echo "usage: ram_daemon.sh stop|info|sessions [N]|fstrim|prio add|rm|list [pkg]|restrict add|rm|list [pkg]"
echo "the daemon itself is ram_daemon_rs"
exit 1

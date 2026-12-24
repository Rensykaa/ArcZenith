#!/system/bin/sh
#
# Copyright (C) 2026 Rensykaa
# Licensed under the Apache License, Version 2.0 (the "License"); see the LICENSE file of this project.
#
# gms_bg.sh - two standalone toggles, each held as long as it is on:
#   gmsbg   : background limits for Google Play services and Play Store
#   gmsdeep : aggressive (appops, settings, Doze timers, analytics components)
#   sh gms_bg.sh          run the watcher (single instance)
#   sh gms_bg.sh stop     stop the watcher and undo both
#   sh gms_bg.sh restore  undo both (watcher keeps running)
# Every change is written to a state file BEFORE it is made. State and a copy of this
# script live in $G, outside the folders uninstall removes, so it can be undone later.

G=${G:-/data/adb/gmsbg}
D=${D:-/data/local/tmp/vixun}
FT=${FT:-/data/adb/.config/AZenith/fork_toggles}
POLL=${POLL:-5}
GMS=com.google.android.gms
PKGS="$GMS com.android.vending"
CHAT="com.whatsapp com.whatsapp.w4b org.telegram.messenger com.discord"
ST_B=$G/basic.state
ST_D=$G/deep.state
PIDF=$G/gmsbg.pid
LOG=$G/gmsbg.log
mkdir -p "$G" 2>/dev/null

BASIC_OPS="RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND"
DEEP_OPS="COARSE_LOCATION FINE_LOCATION MONITOR_LOCATION MONITOR_HIGH_POWER_LOCATION
ACTIVITY_RECOGNITION BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE NEARBY_WIFI_DEVICES
BODY_SENSORS READ_WRITE_HEALTH_DATA RECORD_AUDIO READ_CLIPBOARD WRITE_CLIPBOARD WAKE_LOCK
SCHEDULE_EXACT_ALARM START_FOREGROUND INSTANT_APP_START_FOREGROUND FOREGROUND_SERVICE_SPECIAL_USE
RUN_USER_INITIATED_JOBS GET_USAGE_STATS LOADER_USAGE_STATS GET_ACCOUNTS QUERY_ALL_PACKAGES
READ_DEVICE_IDENTIFIERS ACCESS_RESTRICTED_SETTINGS AUTO_REVOKE_PERMISSIONS_IF_UNUSED
SYSTEM_EXEMPT_FROM_HIBERNATION SYSTEM_EXEMPT_FROM_POWER_RESTRICTIONS"
DEEP_SETTINGS="global:google_core_control global:hotword_detection_enabled
secure:adaptive_connectivity_enabled secure:assistant secure:smartspace
secure:systemui.google.opa_enabled system:gearhead:driving_mode_settings_enabled"
IDLE_KEYS="light_after_inactive_to=0 light_idle_to=3600000 light_max_idle_to=43200000
inactive_to=30000 sensing_to=0 locating_to=0 motion_inactive_to=0 idle_after_inactive_to=0
idle_to=21600000 max_idle_to=43200000"
COMPS="analytics.AnalyticsJobService analytics.CampaignTrackingService analytics.AnalyticsReceiver
analytics.CampaignTrackingReceiver measurement.AppMeasurementService measurement.AppMeasurementJobService
measurement.AppMeasurementReceiver measurement.AppMeasurementInstallReferrerReceiver
measurement.AppMeasurementContentProvider"

log() {
    echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"
    if [ "$(wc -c < "$LOG" 2>/dev/null)" -gt 65536 ]; then
        tail -n 100 "$LOG" > "$LOG.t" && mv "$LOG.t" "$LOG"
    fi
}

booted() { [ "$(getprop sys.boot_completed)" = 1 ]; }

# want <key>: fork_toggles first (survives prop rollbacks), prop as fallback
want() {
    _v=$(sed -n "s/^$1=//p" "$FT" 2>/dev/null | tail -n 1)
    [ -n "$_v" ] || _v=$(getprop "persist.sys.azenithconf.$1")
    [ "$_v" = 1 ]
}

cur_mode() {
    _o=$(cmd appops get "$1" "$2" 2>/dev/null) || return 1
    _r=$(echo "$_o" | sed -n "s/^$2: *\([a-z_]*\).*/\1/p" | head -n 1)
    if [ -z "$_r" ]; then
        case "$_o" in *"No operations"*) _r=default ;; *) return 1 ;; esac
    fi
    echo "$_r"
}

# in_wl <system|user> <pkg>
in_wl() { cmd deviceidle whitelist 2>/dev/null | grep -qE "^$1(-excidle)?,$2,"; }

# set_op <state> <pkg> <op>
set_op() {
    _m=$(cur_mode "$2" "$3") || return 0
    [ "$_m" = ignore ] && return 0
    echo "op $2 $3 $_m" >> "$1"
    cmd appops set "$2" "$3" ignore >/dev/null 2>&1 || log "warn: $3 of $2 not set"
}

apply_basic() {
    [ -f "$ST_B" ] && return 0
    : > "$ST_B"
    for _pk in $CHAT; do
        pm path "$_pk" >/dev/null 2>&1 || continue
        in_wl user "$_pk" && continue
        echo "uwl $_pk" >> "$ST_B"
        dumpsys deviceidle whitelist "+$_pk" >/dev/null 2>&1
    done
    for _pk in $PKGS; do
        if in_wl system "$_pk"; then
            echo "wl $_pk" >> "$ST_B"
            dumpsys deviceidle sys-whitelist "-$_pk" >/dev/null 2>&1
        fi
        for _op in $BASIC_OPS; do set_op "$ST_B" "$_pk" "$_op"; done
        _b=$(am get-standby-bucket --user 0 "$_pk" 2>/dev/null)
        case "$_b" in
            ''|*[!0-9]*) ;;
            *) echo "bucket $_pk $_b" >> "$ST_B"
               am set-standby-bucket --user 0 "$_pk" restricted >/dev/null 2>&1 ;;
        esac
        _l=$(am get-bg-restriction-level --user 0 "$_pk" 2>/dev/null)
        case "$_l" in
            unrestricted|exempted|adaptive_bucket|restricted_bucket|background_restricted)
                echo "level $_pk $_l" >> "$ST_B"
                am set-bg-restriction-level --user 0 "$_pk" background_restricted >/dev/null 2>&1 ;;
        esac
        echo "inactive $_pk" >> "$ST_B"
        am set-inactive --user 0 "$_pk" true >/dev/null 2>&1
        _u=$(pm list packages -U "$_pk" 2>/dev/null | sed -n "s/^package:$_pk uid:\([0-9]*\).*/\1/p" | head -n 1)
        if [ -n "$_u" ] && ! cmd netpolicy list restrict-background-blacklist 2>/dev/null | grep -qw "$_u"; then
            echo "net $_u" >> "$ST_B"
            cmd netpolicy add restrict-background-blacklist "$_u" >/dev/null 2>&1
        fi
    done
    _v=$(settings get global gms_checkin_timeout_min 2>/dev/null)
    echo "set global gms_checkin_timeout_min ${_v:-null}" >> "$ST_B"
    settings put global gms_checkin_timeout_min 120 >/dev/null 2>&1
    log "basic on: $(wc -l < "$ST_B" | tr -d ' ') changes"
}

apply_deep() {
    [ -f "$ST_D" ] && return 0
    : > "$ST_D"
    for _op in $DEEP_OPS; do set_op "$ST_D" "$GMS" "$_op"; done
    for _s in $DEEP_SETTINGS; do
        _ns=${_s%%:*}; _k=${_s#*:}
        _v=$(settings get "$_ns" "$_k" 2>/dev/null)
        echo "set $_ns $_k ${_v:-null}" >> "$ST_D"
        settings put "$_ns" "$_k" 0 >/dev/null 2>&1
    done
    for _kv in $IDLE_KEYS; do
        _k=${_kv%%=*}
        _v=$(device_config get device_idle "$_k" 2>/dev/null)
        echo "dc device_idle $_k ${_v:-null}" >> "$ST_D"
        device_config put device_idle "$_k" "${_kv#*=}" >/dev/null 2>&1
    done
    for _c in $COMPS; do
        _cn="$GMS/$GMS.$_c"
        pm disable --user 0 "$_cn" >/dev/null 2>&1 && echo "comp $_cn" >> "$ST_D"
    done
    log "deep on: $(wc -l < "$ST_D" | tr -d ' ') changes"
}

# ask Play services to reopen its push (FCM) connection so held messages arrive
reconnect() {
    am broadcast -a com.google.android.intent.action.GTALK_HEARTBEAT >/dev/null 2>&1
    am broadcast -a com.google.android.intent.action.MCS_HEARTBEAT >/dev/null 2>&1
}

# undo <state file>: put back everything listed, keep the file if anything failed
undo() {
    [ -f "$1" ] || return 0
    booted || { log "undo postponed: boot not completed"; return 1; }
    _fail=0
    while read -r _t _a _b _c; do
        case "$_t" in
            uwl) dumpsys deviceidle whitelist "-$_a" </dev/null >/dev/null 2>&1 || _fail=1 ;;
            wl) dumpsys deviceidle sys-whitelist "+$_a" </dev/null >/dev/null 2>&1 || _fail=1 ;;
            op) cmd appops set "$_a" "$_b" "$_c" </dev/null >/dev/null 2>&1 || _fail=1 ;;
            # 5 = exempted: comes back by itself with the whitelist
            bucket) [ "$_b" = 5 ] && _b=10
                    am set-standby-bucket --user 0 "$_a" "$_b" </dev/null >/dev/null 2>&1 || log "warn: bucket of $_a" ;;
            level) am set-bg-restriction-level --user 0 "$_a" "$_b" </dev/null >/dev/null 2>&1 || log "warn: level of $_a" ;;
            inactive) am set-inactive --user 0 "$_a" false </dev/null >/dev/null 2>&1 ;;
            net) cmd netpolicy remove restrict-background-blacklist "$_a" </dev/null >/dev/null 2>&1 || _fail=1 ;;
            set) if [ "$_c" = null ]; then settings delete "$_a" "$_b" </dev/null >/dev/null 2>&1 || _fail=1
                 else settings put "$_a" "$_b" "$_c" </dev/null >/dev/null 2>&1 || _fail=1; fi ;;
            dc) if [ "$_c" = null ]; then device_config delete "$_a" "$_b" </dev/null >/dev/null 2>&1 || _fail=1
                else device_config put "$_a" "$_b" "$_c" </dev/null >/dev/null 2>&1 || _fail=1; fi ;;
            comp) pm default-state --user 0 "$_a" </dev/null >/dev/null 2>&1 || _fail=1 ;;
            *) ;;
        esac
    done < "$1"
    if [ "$_fail" != 0 ]; then log "undo failed, will retry: $1"; return 1; fi
    rm -f "$1"
    reconnect
    log "undone: $1"
}

# state left by the first version (one word = old RUN_IN_BACKGROUND mode)
migrate() {
    [ -f "$D/gmsbg.orig" ] || return 0
    read -r _m < "$D/gmsbg.orig"
    cmd appops set "$GMS" RUN_IN_BACKGROUND "${_m:-default}" >/dev/null 2>&1 && rm -f "$D/gmsbg.orig"
}

alive() {
    [ -r "/proc/$1/cmdline" ] && tr '\0' ' ' < "/proc/$1/cmdline" | grep -q gms_bg.sh
}

run() {
    if [ -f "$PIDF" ]; then
        read -r _o < "$PIDF" 2>/dev/null
        [ -n "$_o" ] && [ "$_o" != "$$" ] && alive "$_o" && exit 0
    fi
    echo $$ > "$PIDF"
    [ "$0" -ef "$G/gms_bg.sh" ] || cp "$0" "$G/gms_bg.sh" 2>/dev/null
    until booted; do sleep 2; done
    migrate
    undo "$ST_B"
    undo "$ST_D"
    _tick=0
    while :; do
        if want gmsbg; then apply_basic; else undo "$ST_B"; fi
        if want gmsdeep; then apply_deep; else undo "$ST_D"; fi
        # heartbeat about every 5 minutes while anything is held
        _tick=$((_tick + 1))
        if [ "$_tick" -ge 60 ]; then
            _tick=0
            if [ -f "$ST_B" ] || [ -f "$ST_D" ]; then reconnect; fi
        fi
        sleep "$POLL"
    done
}

undo_all() {
    _r=0
    undo "$ST_B" || _r=1
    undo "$ST_D" || _r=1
    return $_r
}

stop() {
    if [ -f "$PIDF" ]; then
        read -r _o < "$PIDF" 2>/dev/null
        [ -n "$_o" ] && [ "$_o" != "$$" ] && alive "$_o" && kill "$_o" 2>/dev/null
        rm -f "$PIDF"
    fi
    undo_all
}

case "$1" in
    stop) stop ;;
    restore) undo_all ;;
    *) run ;;
esac

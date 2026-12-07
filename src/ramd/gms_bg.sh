#!/system/bin/sh
#
# Copyright (C) 2026 Rensykaa
# Licensed under the Apache License, Version 2.0 (the "License"); see the LICENSE file of this project.
#
# gms_bg.sh - while ArcZenith runs the Performance profile (current_profile = 1) and the gmsbg toggle is on,
# set RUN_IN_BACKGROUND of Google Play services to "ignore"; put the original mode back otherwise.
#   sh gms_bg.sh          run the watcher (single instance)
#   sh gms_bg.sh stop     stop the watcher and put the original mode back
#   sh gms_bg.sh restore  put the original mode back (watcher keeps running)
# The original mode is kept in $D/gmsbg.orig only while the restriction is held, so a crash or reboot
# in the middle of a session is undone when the watcher starts again.

D=${D:-/data/local/tmp/vixun}
PROF=${PROF:-/data/adb/.config/AZenith/API/current_profile}
FT=${FT:-/data/adb/.config/AZenith/fork_toggles}
POLL=${POLL:-5}
PKG=com.google.android.gms
OP=RUN_IN_BACKGROUND
ST=$D/gmsbg.orig
PIDF=$D/gmsbg.pid
LOG=$D/gmsbg.log
mkdir -p "$D" 2>/dev/null

log() {
    echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"
    if [ "$(wc -c < "$LOG" 2>/dev/null)" -gt 65536 ]; then
        tail -n 100 "$LOG" > "$LOG.t" && mv "$LOG.t" "$LOG"
    fi
}

# toggle: the fork_toggles mirror first (survives prop rollbacks), prop as fallback
want() {
    _v=$(sed -n 's/^gmsbg=//p' "$FT" 2>/dev/null | tail -n 1)
    [ -n "$_v" ] || _v=$(getprop persist.sys.azenithconf.gmsbg)
    [ "$_v" = 1 ]
}

in_perf() {
    _p=""
    [ -f "$PROF" ] && read -r _p _ < "$PROF" 2>/dev/null
    [ "$_p" = 1 ]
}

cur_mode() {
    cmd appops get "$PKG" "$OP" 2>/dev/null | sed -n "s/^$OP: *\([a-z_]*\).*/\1/p" | head -n 1
}

apply() {
    [ -f "$ST" ] && return 0
    _m=$(cur_mode)
    if [ -z "$_m" ]; then
        log "skip: cannot read $OP mode of $PKG"
        return 1
    fi
    echo "$_m" > "$ST"
    cmd appops set "$PKG" "$OP" ignore 2>/dev/null
    log "restricted $PKG $OP (was $_m)"
}

restore() {
    [ -f "$ST" ] || return 0
    read -r _m < "$ST" 2>/dev/null
    case "$_m" in
        ignore|deny|foreground|errored) ;;
        *) _m=default ;;
    esac
    if cmd appops set "$PKG" "$OP" "$_m" 2>/dev/null; then
        rm -f "$ST"
        log "restored $PKG $OP -> $_m"
    else
        log "restore failed, will retry"
    fi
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
    restore
    while :; do
        if want && in_perf; then apply; else restore; fi
        sleep "$POLL"
    done
}

stop() {
    if [ -f "$PIDF" ]; then
        read -r _o < "$PIDF" 2>/dev/null
        [ -n "$_o" ] && [ "$_o" != "$$" ] && alive "$_o" && kill "$_o" 2>/dev/null
        rm -f "$PIDF"
    fi
    restore
}

case "$1" in
    stop) stop ;;
    restore) restore ;;
    *) run ;;
esac

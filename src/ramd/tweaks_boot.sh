#!/system/bin/sh

# Copyright 2024 Dcx400
# Modified by: Rensykaa (fork) - AZenith boot port of the Transsion toggles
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

# Boot layer for three preference toggles (persist.sys.azenithconf.<key>):
#   sysperf     -> xos_tweak.sh (without its telemetry section) + non-duplicate keys of transsion.prop
#   telemetry   -> telemetry.txt section
#   taskprofile -> profile.sh
# Every XOS part is Transsion-only; elsewhere the script exits before touching anything.
# NOT touched here on purpose: debug.sf timing/phase-offset keys, governor, GPU, thermal.
# Keys AZenith already attributes itself (prefs.rs / system.prop) are skipped when read from the sources.
# Revert: a toggle explicitly set to 0 puts back what it changed (Settings and device_config originals are
# backed up before the first change); runtime props and task profiles vanish with the reboot by themselves.
# Opt-out: $D/no_tweaks_boot (everything) | $D/no_sysperf | $D/no_telemetry | $D/no_taskprofile
# usage: tweaks_boot.sh [sysperf|telemetry|taskprofile|optin|restore]   (no argument = every toggle)
case "$0" in */*) _bd=${0%/*} ;; *) _bd=. ;; esac
. "$_bd/common.sh"

LOG="$D/tweaks_boot.log"
log() { echo "$(date +%H:%M:%S) $*" >> "$LOG"; }

[ -f "$D/no_tweaks_boot" ] && { log "opt-out"; exit 0; }

is_transsion() {
    [ -n "$(getprop ro.tranos.type)$(getprop ro.tranos.version)" ]
}

# Keys AZenith sets itself (prefs.rs apply_surfaceflinger / -logd, system.prop): never re-apply from the sources
AZENITH_OWN_KEYS=" debug.sf.predict_hwc_composition_strategy debug.hwui.filter_test_overhead debug.hwui.show_layers_updates debug.hwui.capture_skp_enabled debug.hwui.trace_gpu_resources debug.hwui.skia_tracing_enabled debug.hwui.nv_profiling debug.hwui.skia_use_perfetto_track_events "
# debug.sf.* keys owned by the SF timing layer: a plain setprop here is both late and out of scope
NEVER_SF_KEYS_RE='^debug\.sf\.(hint_margin_us|cached_set_max_defer_render_attmpts|phase_offset_threshold_for_next_vsync_ns|enable_advanced_sf_phase_offset|use_phase_offsets_as_durations|disable_hwc_vds)$'

applied="$D/sysperf.applied"
tapplied="$D/telemetry.applied"
# what sysperf changes outside the runtime props (ns:key), used by apply and revert
SP_SETTINGS="global:activity_starts_logging_enabled global:ambient_low_bit_enabled global:ambient_low_bit_enabled_dev global:audio_low_latency global:game_mode_game_env global:mobile_data_low_latency global:tran_dual_mic_support global:transsion_game_accleration system:background_power_saving_enable system:os_action_quick_start"
SP_DC="systemui:enable_hw_accelerated_canvas package_native_code:optimizable_apps"

# enabled <key>: true when the toggle is 1, or unset/empty (backward compatible default)
enabled() { case "$(getprop persist.sys.azenithconf.$1)" in ''|1) return 0 ;; esac; return 1; }
# off <key>: true only when the toggle is explicitly 0 (unset is NOT off)
off() { [ "$(getprop persist.sys.azenithconf.$1)" = 0 ]; }

# ---------------------------- backup / revert helpers ----------------------------
# dc_put <ns> <key> <value>: save the original device_config value once ("null" = key did not exist), then put
dc_put() {
    _f="$D/orig_dc/$1.$2"; mkdir -p "$D/orig_dc" 2>/dev/null
    if [ ! -f "$_f" ]; then
        _v=$(device_config get "$1" "$2" 2>/dev/null </dev/null)
        echo "${_v:-null}" > "$_f"
    fi
    device_config put "$1" "$2" "$3" </dev/null
}
# dc_restore <ns> <key>: put the saved value back; no backup (older build) or "null" = delete the key
dc_restore() {
    _f="$D/orig_dc/$1.$2"
    if [ -f "$_f" ]; then _v=$(cat "$_f"); rm -f "$_f"; else _v=null; fi
    if [ "$_v" = null ] || [ -z "$_v" ]; then device_config delete "$1" "$2" </dev/null; else device_config put "$1" "$2" "$_v" </dev/null; fi
}
# sp_restore_setting <ns> <key>: put one backed-up Settings value back (bk_put layout), drop its backup
sp_restore_setting() {
    _f="$D/orig/$1.$2"
    [ -f "$_f" ] || { log "revert: no backup for $1 $2, left as is"; return 0; }
    _v=$(cat "$_f")
    if [ "$_v" = null ] || [ -z "$_v" ]; then settings delete "$1" "$2" </dev/null; else settings put "$1" "$2" "$_v" </dev/null; fi
    rm -f "$_f"
}

revert_sysperf() {
    [ -f "$applied" ] || return 0      # nothing applied by this toggle: touch nothing
    for _p in $SP_SETTINGS; do sp_restore_setting "${_p%%:*}" "${_p#*:}" >/dev/null 2>&1; done
    for _p in $SP_DC; do dc_restore "${_p%%:*}" "${_p#*:}" >/dev/null 2>&1; done
    rm -f "$applied"
    log "revert: sysperf settings and device_config restored"
}

revert_telemetry() {
    if [ -f "$tapplied" ]; then
        while read -r _ns _k; do
            [ -n "$_k" ] || continue
            dc_restore "$_ns" "$_k" >/dev/null 2>&1
        done < "$tapplied"
        rm -f "$tapplied"
        log "revert: telemetry device_config restored"
    elif grep -q "telemetry: .* applied" "$LOG" 2>/dev/null && [ -f "$_bd/telemetry.txt" ]; then
        # applied by an older build: no saved originals, so the keys are deleted (back to the default)
        while read -r _ns _k _v; do
            case "$_ns" in ''|'#'*) continue ;; esac
            [ -n "$_v" ] || continue
            dc_restore "$_ns" "$_k" >/dev/null 2>&1
        done < "$_bd/telemetry.txt"
        log "revert: telemetry keys deleted (no saved originals)"
    fi
}

# ---------------------------- optin ----------------------------
# Wave-2 opt-in toggles: persist.sys.azenithconf.<key> 1/0 -> $D/opt_<flag>,
# the flag files the original mapping.sh optin_apply consumes. Unset prop:
# flag left alone (manual opt-ins from old installs keep working).
OPTIN_FLAGS="hdroff:opt_hdr_off hapticoff:opt_haptic_off screensaveroff:opt_screensaver_off blescanoff:opt_ble_scan_off gearhead:opt_debloat_gearhead"
optin() {
    is_transsion || { log "optin: not a Transsion device, skipped"; return 0; }
    for _pair in $OPTIN_FLAGS; do
        _k=${_pair%%:*}; _f=${_pair#*:}
        case "$(getprop "persist.sys.azenithconf.$_k")" in
            1) touch "$D/$_f" ;;
            0) rm -f "$D/$_f" ;;
        esac
    done
    log "optin: flags synced"

    # Main thread must never wait: the original module applied the flags from service.sh
    # after sys.boot_completed=1 + sleep 20.1. Same here, in a background subshell.
    (
        _w=0
        until [ "$(getprop sys.boot_completed)" = "1" ]; do
            [ "$_w" -ge 180 ] && { log "optin: boot_completed after 180s, give up"; exit 0; }
            sleep 2
            _w=$((_w + 2))
        done
        sleep 20
        # optin_apply ends with facemoji_apply, which is NOT opt-in: a no_facemoji_disable marker
        # makes that call a no-op unless debloat is exactly 1. The marker is removed again.
        _fmtouch=""
        if [ ! -f "$D/no_facemoji_disable" ] && [ "$(getprop persist.sys.azenithconf.debloat)" != 1 ]; then
            touch "$D/no_facemoji_disable"; _fmtouch=1
        fi
        . "$_bd/common.sh"      # sets $D and $vixun; mapping.sh reads $vixun and needs sp/bk_put
        . "$_bd/mapping.sh"     # defines optin_apply; its own sourcing line is a no-op once sp exists
        optin_apply
        [ -n "$_fmtouch" ] && rm -f "$D/no_facemoji_disable"
        log "optin: applied"
    ) >/dev/null 2>&1 &
}

# ---------------------------- sysperf ----------------------------
# Transsion-only: xos_tweak.sh is written against XOS settings/device_config keys.
sysperf() {
    [ -f "$D/no_sysperf" ] && return 0
    is_transsion || { log "sysperf: not a Transsion device, skipped"; return 0; }

    rm -f "$applied"
    {
        setprop debug.hwui.use_gpu_pixel_buffers true
        setprop debug.hwui.use_buffer_age true
        setprop debug.hwui.use_partial_updates true
        setprop debug.hwui.skip_empty_damage true
        setprop debug.hwui.use_hint_manager true
        setprop debug.hwui.show_dirty_regions false
        setprop debug.hwui.profile false
        setprop debug.hwui.overdraw false
        setprop debug.hwui.show_non_rect_clip hide
        setprop debug.hwui.webview_overlays_enabled false
        setprop debug.hwui.skip_eglmanager_telemetry true
        setprop debug.hwui.memory_dump_disable true
        setprop debug.adpf_cts_verbose_logging false
        setprop debug.adpf.use_report_actual_duration false
    } >/dev/null 2>&1
    for _k in debug.hwui.use_gpu_pixel_buffers debug.hwui.use_buffer_age debug.hwui.use_partial_updates \
              debug.hwui.skip_empty_damage debug.hwui.use_hint_manager debug.hwui.show_dirty_regions \
              debug.hwui.profile debug.hwui.overdraw debug.hwui.show_non_rect_clip \
              debug.hwui.webview_overlays_enabled debug.hwui.skip_eglmanager_telemetry \
              debug.hwui.memory_dump_disable debug.adpf_cts_verbose_logging debug.adpf.use_report_actual_duration
    do echo "prop $_k" >> "$applied"; done

    # Settings (originals backed up by common.sh, put back when the toggle is turned off or on uninstall)
    {
        bk_put global activity_starts_logging_enabled 0
        bk_put global ambient_low_bit_enabled 1
        bk_put global ambient_low_bit_enabled_dev 1
        bk_put global audio_low_latency 1
        bk_put global game_mode_game_env 1
        bk_put global mobile_data_low_latency 1
        bk_put global tran_dual_mic_support 1
        bk_put global transsion_game_accleration 1
        bk_put system background_power_saving_enable 0
        bk_put system os_action_quick_start 1
    } >/dev/null 2>&1
    for _s in "global activity_starts_logging_enabled" "global ambient_low_bit_enabled" \
              "global ambient_low_bit_enabled_dev" "global audio_low_latency" "global game_mode_game_env" \
              "global mobile_data_low_latency" "global tran_dual_mic_support" "global transsion_game_accleration" \
              "system background_power_saving_enable" "system os_action_quick_start"
    do echo "setting $_s" >> "$applied"; done

    {
        dc_put systemui enable_hw_accelerated_canvas true
        dc_put package_native_code optimizable_apps true
    } >/dev/null 2>&1
    echo "device_config systemui enable_hw_accelerated_canvas" >> "$applied"
    echo "device_config package_native_code optimizable_apps" >> "$applied"

    # transsion.prop: only the keys neither this script nor AZenith already sets
    _tp="$_bd/transsion.prop"
    if [ -f "$_tp" ]; then
        while IFS= read -r _line; do
            case "$_line" in ''|'#'*) continue ;; esac
            _k=${_line%%=*}; _v=${_line#*=}
            [ "$_k" = "$_line" ] && continue
            case "$_k" in *[!A-Za-z0-9._-]*) continue ;; esac
            case "$AZENITH_OWN_KEYS" in *" $_k "*) continue ;; esac
            grep -qxF "prop $_k" "$applied" 2>/dev/null && continue
            printf '%s' "$_k" | grep -qE "$NEVER_SF_KEYS_RE" && continue
            resetprop "$_k" "$_v" >/dev/null 2>&1 || continue
            echo "prop $_k" >> "$applied"
        done < "$_tp"
    fi

    log "sysperf: $(wc -l < "$applied" 2>/dev/null | tr -d ' ') entries applied"
}

# ---------------------------- telemetry ----------------------------
# device_config keys from telemetry.txt (the section xos_tweak.sh applies).
telemetry() {
    [ -f "$D/no_telemetry" ] && return 0
    is_transsion || [ "$(getprop persist.sys.azenithconf.telemetry)" = 1 ] || { log "telemetry: off on non-Transsion, skipped"; return 0; }
    _tl="$_bd/telemetry.txt"
    [ -f "$_tl" ] || { log "telemetry: telemetry.txt missing"; return 0; }
    n=0
    : > "$tapplied"
    while read -r _ns _k _v; do
        case "$_ns" in ''|'#'*) continue ;; esac
        [ -n "$_v" ] || continue
        if dc_put "$_ns" "$_k" "$_v" >/dev/null 2>&1; then
            n=$((n + 1)); echo "$_ns $_k" >> "$tapplied"
        fi
    done < "$_tl"
    log "telemetry: $n device_config keys applied"
}

# ---------------------------- taskprofile ----------------------------
# profile.sh pushes the vendor logger threads into SCHED_SP_BACKGROUND / CPUSET_SP_RESTRICTED.
# settaskprofile needs uid 0; as shell the helper exits 0 without doing anything.
# Not persistent: a reboot with the toggle off is the revert.
taskprofile() {
    [ -f "$D/no_taskprofile" ] && return 0
    is_transsion || [ "$(getprop persist.sys.azenithconf.taskprofile)" = 1 ] || { log "taskprofile: off on non-Transsion, skipped"; return 0; }
    [ "$IS_ROOT" = 1 ] || { log "taskprofile: root only, skipped"; return 0; }
    [ -f "$_bd/profile.sh" ] || { log "taskprofile: profile.sh missing"; return 0; }
    sh "$_bd/profile.sh" >/dev/null 2>&1
    log "taskprofile: applied"
}

# uninstall / cleanup: undo sysperf and telemetry right now, whatever the props say
restore() {
    revert_sysperf
    revert_telemetry
    log "restore: done"
}

case "$1" in
    restore) restore ;;
    sysperf) if enabled sysperf; then sysperf; elif off sysperf; then revert_sysperf; fi ;;
    telemetry) if enabled telemetry; then telemetry; elif off telemetry; then revert_telemetry; fi ;;
    taskprofile) enabled taskprofile && taskprofile ;;
    '')
        optin
        if enabled sysperf; then sysperf; elif off sysperf; then revert_sysperf; fi
        if enabled telemetry; then telemetry; elif off telemetry; then revert_telemetry; fi
        enabled taskprofile && taskprofile
        ;;
    *) echo "usage: tweaks_boot.sh [sysperf|telemetry|taskprofile|optin|restore]" ;;
esac
exit 0

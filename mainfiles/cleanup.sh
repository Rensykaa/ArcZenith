#!/system/bin/sh

#
# Copyright (C) 2026-2027 Zexshia
# Modified by: Rensykaa (fork) - ramd Phase 1 teardown
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

gms_undo() {
    [ -f /data/adb/gmsbg/gms_bg.sh ] || return 0
    until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
    sh /data/adb/gmsbg/gms_bg.sh stop >/dev/null 2>&1 && rm -rf /data/adb/gmsbg
}

cleanup_modules() {

    resetprop | awk -F'[][]' '/persist\.sys\.azenith/ {print $2}' | while read -r prop; do
        resetprop --delete "$prop"
    done

    for prop in sys.azenith.state sys.azenith.service sys.azenith.litemode; do
        resetprop --delete "$prop" 2>/dev/null
    done

    for prop in \
        persist.sys.rynx.learning_enabled \
        persist.sys.rynx.thermalcore-bigdata.path \
        persist.sys.rynx.thermal_path \
        persist.sys.rynx.actuator \
        persist.sys.rynx.thermalcore-debug \
        persist.sys.rianixia.learning_enabled \
        persist.sys.rianixia.thermalcore-bigdata.path; do
        resetprop --delete "$prop"
    done

    # Wait for PackageManager before uninstalling
    until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
    pm uninstall zx.azenith >/dev/null 2>&1

    # Stop RAM daemon and drop its state
    if [ -f "/data/local/tmp/vixun/ramd.pid" ]; then
        kill "$(cat /data/local/tmp/vixun/ramd.pid)" 2>/dev/null
    fi
    # Debloat marker/log: a reinstall must not inherit the "already done" state
    rm -f "/data/local/tmp/vixun/debloat.done" "/data/local/tmp/vixun/debloat.log"
    # Opt-in toggles (Tweaks) and what facemoji_apply disabled: put the Settings originals back,
    # re-enable the packages, drop the HDR override. Must run before $vixun is removed.
    if [ -f "/data/adb/modules/AZenith/ramd/mapping.sh" ]; then
        # Put back what the Tweaks toggles changed (Settings/device_config originals, debloated packages)
        for _s in tweaks_boot.sh debloat_boot.sh; do
            [ -f "/data/adb/modules/AZenith/ramd/$_s" ] && sh "/data/adb/modules/AZenith/ramd/$_s" restore >/dev/null 2>&1
        done
        sh "/data/adb/modules/AZenith/ramd/mapping.sh" restore_optin >/dev/null 2>&1
    fi
    # Google Play services tweaks: undo everything
    gms_undo
    rm -f /data/adb/.config/AZenith/fork_toggles
    rm -rf "/data/local/tmp/vixun"

    rm -rf \
        "/data/adb/.config/AZenith" \
        "/data/AZenith" \
        "/data/data/zx.azenith" \
        "/data/local/tmp/azenith_screenrec" \
        "/data/local/tmp/azenith_gamelist"

    for dir in "/data/adb/ap/bin" "/data/adb/ksu/bin"; do
        rm -rf "$dir/zx"
        [ -d "$dir" ] && find "$dir" -name "sys.azenith-*" -exec rm -f {} +
    done
}

if [ -f /data/adb/modules/AZenith/disable ]; then
    gms_undo
    [ -f /data/adb/modules/AZenith/module.prop.orig ] && \
        cp -f /data/adb/modules/AZenith/module.prop.orig /data/adb/modules/AZenith/module.prop
    rm -f /data/adb/service.d/.azenith_cleanup.sh
elif [ ! -d /data/adb/modules/AZenith ]; then
    cleanup_modules
    rm -f /data/adb/service.d/.azenith_cleanup.sh
fi

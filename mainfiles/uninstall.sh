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

q() {
    pkill -9 -f "$1"
}

resetprop | awk -F'[][]' '/persist\.sys\.azenith/ {print $2}' | while read -r prop; do
    resetprop -p --delete "$prop"
done

for prop in sys.azenith.state sys.azenith.service sys.azenith.litemode; do
    resetprop --delete "$prop" 2>/dev/null
done

for prop in persist.sys.rynx.learning_enabled persist.sys.rynx.thermalcore-bigdata.path; do
    resetprop -p --delete "$prop"
done

rm -rf \
    "/data/adb/.config/AZenith" \
    "/data/AZenith" \
    "/data/data/zx.azenith"
: > "/data/adb/modules/AZenith/remove"

q sys.azenith-rianixiathermalcore
q sys.azenith-service
q sys.azenith-appmonitoring
q sys.azenith-fpsclient

# Stop RAM daemon and drop its state
RAMD="/data/adb/modules/AZenith/ramd/ram_daemon.sh"
if [ -f "$RAMD" ]; then
    sh "$RAMD" stop 2>/dev/null
elif [ -f "/data/local/tmp/vixun/ramd.pid" ]; then
    kill "$(cat /data/local/tmp/vixun/ramd.pid)" 2>/dev/null
fi
# Put back what the Tweaks toggles changed (Settings/device_config originals, debloated packages)
for _s in tweaks_boot.sh debloat_boot.sh; do
    [ -f "/data/adb/modules/AZenith/ramd/$_s" ] && sh "/data/adb/modules/AZenith/ramd/$_s" restore >/dev/null 2>&1
done
# Debloat marker/log: a reinstall must not inherit the "already done" state
rm -f "/data/local/tmp/vixun/debloat.done" "/data/local/tmp/vixun/debloat.log"
# Opt-in toggles (Tweaks) and what facemoji_apply disabled: put the Settings originals back,
# re-enable the packages, drop the HDR override. Must run before $vixun is removed.
if [ -f "/data/adb/modules/AZenith/ramd/mapping.sh" ]; then
    sh "/data/adb/modules/AZenith/ramd/mapping.sh" restore_optin >/dev/null 2>&1
fi
# Google Play services background limit (gmsbg): stop its watcher, put the appops mode back
if [ -f "/data/adb/modules/AZenith/ramd/gms_bg.sh" ]; then
    sh "/data/adb/modules/AZenith/ramd/gms_bg.sh" stop >/dev/null 2>&1
fi
rm -f /data/adb/.config/AZenith/fork_toggles
rm -rf "/data/local/tmp/vixun"

pm uninstall zx.azenith >/dev/null 2>&1 &

for dir in "/data/adb/ap/bin" "/data/adb/ksu/bin"; do
    [ -d "$dir/zx" ] && rm -rf "$dir/zx"
done

for dir in "/data/adb/ap/bin" "/data/adb/ksu/bin"; do
    [ -d "$dir" ] && find "$dir" -name "sys.azenith-*" -exec rm -f {} +
done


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
# devinfo.sh : detect the device and print its info.
case "$0" in */*) _bd=${0%/*} ;; *) _bd=. ;; esac
. "$_bd/common.sh"
detect_device
echo "Device : $DEV_NAME"
echo "SoC    : $DEV_SOC   RAM: ${DEV_RAM_MB}MB   CPU cores: $DEV_CORES"
echo "Display: max ${DEV_MAXHZ:-?}Hz"
echo "Tier   : $(tier_label "$DEV_TIER") (from $DEV_TIER_SRC)"
exit 0

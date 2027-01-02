//! Tier thresholds, flags, config files and package lists.
use crate::sys;
use std::collections::HashSet;

pub const D: &str = "/data/local/tmp/vixun";
pub const AZ_PROF: &str = "/data/adb/.config/AZenith/API/current_profile";
pub const AZ_GL: &str = "/data/adb/.config/AZenith/gamelist/azenithApplist.json";
pub const BATT_T: &str = "/sys/class/power_supply/battery/temp";

pub fn path(name: &str) -> String {
    format!("{D}/{name}")
}

pub fn flag(name: &str) -> bool {
    sys::exists(&path(name))
}

pub struct Tier {
    pub gb: i64,
    pub lv1: i64,
    pub lv2: i64,
    pub off: i64,
    pub sweep: i64,
    pub lv1_psi: i64,
    pub lv2_psi: i64,
    pub cooldown: i64,
    pub cached_adj: i64,
    pub memfactor: &'static str,
    pub max_cached: i64,
    pub rerank: bool,
    pub usap: [i64; 4], // max, min, threshold, delay ms
}

impl Tier {
    pub fn load() -> Tier {
        let mb = sys::mem_mb();
        let forced: Option<i64> = sys::read(&path("ram_tier")).trim().parse().ok();
        let gb = forced.unwrap_or(match mb {
            m if m < 3000 => 3,
            m if m < 4300 => 4,
            m if m < 6200 => 6,
            m if m < 8300 => 8,
            _ => 12,
        });
        let (lv1, lv2, off, lv1_psi, lv2_psi, cooldown, cached_adj) = match gb {
            3 => (35, 22, 45, 2, 8, 30, 800),
            4 => (32, 20, 42, 3, 10, 40, 800),
            6 => (28, 16, 38, 3, 10, 45, 900),
            8 => (24, 13, 34, 4, 12, 60, 900),
            _ => (18, 9, 28, 5, 15, 90, 900),
        };
        let (memfactor, max_cached, rerank) = match gb {
            3 => ("LOW", 16, true),
            4 => ("LOW", 20, true),
            6 => ("LOW", 24, true),
            8 => ("", 32, false),
            _ => ("", 48, false),
        };
        let usap = match gb {
            3 => [2, 1, 1, 4000],
            4 => [3, 1, 1, 3000],
            6 => [4, 2, 2, 2500],
            8 => [6, 2, 3, 2000],
            _ => [8, 3, 4, 1500],
        };
        // avail% a game should start with
        let sweep = match gb {
            3 => 45,
            4 => 50,
            _ => 55,
        };
        Tier { gb, sweep, lv1, lv2, off,
 lv1_psi, lv2_psi, cooldown, cached_adj, memfactor, max_cached, rerank, usap }
    }
}

/// Reads `KEY=number` lines, accepting values inside [lo, hi].
pub fn cfg_value(file: &str, key: &str, lo: i64, hi: i64, default: i64) -> i64 {
    file.lines()
        .find_map(|l| l.strip_prefix(key)?.strip_prefix('='))
        .and_then(|v| v.trim().parse::<i64>().ok())
        .filter(|v| (lo..=hi).contains(v))
        .unwrap_or(default)
}

pub struct Zram {
    pub aware: bool,
    pub sat: i64,
    pub low: i64,
    pub compact: i64,
}

impl Zram {
    pub fn load() -> Zram {
        let f = sys::read(&path("zram_thr.cfg"));
        let mut sat = cfg_value(&f, "ZR_SAT", 0, 100, 85);
        let mut low = cfg_value(&f, "ZR_LOW", 0, 100, 40);
        if low >= sat {
            (sat, low) = (85, 40);
        }
        Zram { aware: !flag("no_zram_aware"), sat, low, compact: cfg_value(&f, "ZR_COMPACT", 0, 100, 70) }
    }
}

pub fn zram_mod_on() -> bool {
    let m = "/data/adb/modules/zram";
    sys::exists(m) && !sys::exists(&format!("{m}/disable")) && !sys::exists(&format!("{m}/remove"))
}

pub struct HeatCfg {
    pub aware: bool,
    pub warm: i64,
    pub hot: i64,
}

impl HeatCfg {
    pub fn load() -> HeatCfg {
        let f = sys::read(&path("heat.cfg"));
        let mut warm = cfg_value(&f, "HEAT_WARM", 25, 60, 40);
        let mut hot = cfg_value(&f, "HEAT_HOT", 25, 60, 43);
        if warm >= hot {
            (warm, hot) = (40, 43);
        }
        HeatCfg { aware: !flag("no_heat_aware") && std::fs::File::open(BATT_T).is_ok(), warm, hot }
    }
}

/// One package per line, CR stripped; `skip_comments` drops lines starting with '#'.
pub fn list(file: &str, skip_comments: bool) -> HashSet<String> {
    sys::read(file)
        .lines()
        .map(|l| l.trim_end_matches('\r'))
        .filter(|l| !l.is_empty() && !(skip_comments && l.starts_with('#')))
        .map(String::from)
        .collect()
}

/// Top-level keys of azenithApplist.json: 2 or 4 spaces, "pkg": {
pub fn az_games() -> HashSet<String> {
    sys::read(AZ_GL)
        .lines()
        .filter_map(|l| {
            let indent = l.len() - l.trim_start_matches(' ').len();
            if indent != 2 && indent != 4 {
                return None;
            }
            let (key, rest) = l[indent..].strip_prefix('"')?.split_once('"')?;
            let value = rest.strip_prefix(':')?.trim_start_matches(' ');
            (value.starts_with('{') && !key.starts_with("com.example.")).then(|| key.to_string())
        })
        .collect()
}

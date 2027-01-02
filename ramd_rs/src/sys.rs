//! Read-only access to /proc, /sys and the clock.
use std::fs;
use std::time::{SystemTime, UNIX_EPOCH};

pub fn read(path: &str) -> String {
    fs::read(path).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default()
}

pub fn exists(path: &str) -> bool {
    std::path::Path::new(path).exists()
}

pub fn line_count(path: &str) -> usize {
    read(path).lines().count()
}

pub fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

pub fn local_time(epoch: i64) -> libc::tm {
    let t = epoch as libc::time_t;
    // SAFETY: tm is plain data and localtime_r fills it.
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&t, &mut tm);
        tm
    }
}

fn meminfo(key: &str) -> i64 {
    read("/proc/meminfo")
        .lines()
        .find_map(|l| l.strip_prefix(key)?.strip_prefix(':')?.split_whitespace().next()?.parse().ok())
        .unwrap_or(0)
}

pub fn mem_mb() -> i64 {
    meminfo("MemTotal") / 1024
}

pub fn swap_total_kb() -> i64 {
    meminfo("SwapTotal")
}

pub fn avail_pct() -> i64 {
    let total = meminfo("MemTotal");
    if total > 0 { meminfo("MemAvailable") * 100 / total } else { 100 }
}

pub fn swap_used_pct() -> i64 {
    let total = meminfo("SwapTotal");
    if total > 0 { (total - meminfo("SwapFree")) * 100 / total } else { 0 }
}

/// PSI some avg10 in tenths.
pub fn psi() -> i64 {
    let s = read("/proc/pressure/memory");
    let v = s.split_whitespace().nth(1).and_then(|w| w.strip_prefix("avg10=")).unwrap_or("0");
    let (i, f) = v.split_once('.').unwrap_or((v, "0"));
    i.parse::<i64>().unwrap_or(0) * 10 + f.get(..1).and_then(|d| d.parse::<i64>().ok()).unwrap_or(0)
}

pub fn pids() -> Vec<u32> {
    fs::read_dir("/proc")
        .map(|d| d.flatten().filter_map(|e| e.file_name().to_str()?.parse().ok()).collect())
        .unwrap_or_default()
}

pub fn oom_adj(pid: u32) -> Option<i64> {
    read(&format!("/proc/{pid}/oom_score_adj")).trim().parse().ok()
}

/// argv[0] cut at the first character outside [A-Za-z0-9_.] (plus `extra`).
pub fn proc_name(pid: u32, extra: char) -> String {
    let s = read(&format!("/proc/{pid}/cmdline"));
    s.chars().take_while(|&c| c.is_ascii_alphanumeric() || c == '_' || c == '.' || c == extra).collect()
}

pub fn pids_of(name: &str) -> Vec<u32> {
    pids()
        .into_iter()
        .filter(|&p| read(&format!("/proc/{p}/cmdline")).split('\0').next() == Some(name))
        .collect()
}

pub fn rss_kb(pid: u32) -> i64 {
    // SAFETY: sysconf has no preconditions.
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as i64;
    read(&format!("/proc/{pid}/statm"))
        .split_whitespace()
        .nth(1)
        .and_then(|v| v.parse::<i64>().ok())
        .map_or(0, |pages| pages * (page / 1024))
}

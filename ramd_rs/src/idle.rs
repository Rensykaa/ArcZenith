//! Apps not opened for a while: compress after IDLE_COMPACT, kill after IDLE_KILL (minutes).
use crate::cfg::{cfg_value, flag, path};
use crate::{sys, App};
use std::collections::{HashMap, HashSet};

const CHECK_GAP: i64 = 300;
const MAX_COMPACT: usize = 3;
const MAX_KILL: usize = 5;

#[derive(Default)]
pub struct State {
    seen: HashMap<String, i64>,
    // once per app until it is opened again
    compacted: HashSet<String>,
    killed: HashSet<String>,
    last_check: i64,
}

impl App {
    /// Seeds "last seen" from the usage history; unknown apps start counting when first met.
    pub(crate) fn startup_idle(&mut self) {
        for l in sys::read(&path("usage.log")).lines() {
            let mut w = l.split_whitespace();
            if let (Some(Ok(t)), Some(p)) = (w.next().map(str::parse::<i64>), w.next()) {
                if p.contains('.') {
                    let e = self.idle.seen.entry(p.to_string()).or_insert(t);
                    *e = (*e).max(t);
                }
            }
        }
        self.idle.last_check = sys::now();
    }

    /// usage.log only records the moment an app is opened, so refresh while it stays on screen.
    pub(crate) fn idle_touch(&mut self) {
        for p in &self.fg_top {
            let pkg = p.split(':').next().unwrap_or(p);
            self.idle.seen.insert(pkg.to_string(), self.now);
            self.idle.compacted.remove(pkg);
            self.idle.killed.remove(pkg);
        }
    }

    pub(crate) fn idle_pass(&mut self) {
        if self.now - self.idle.last_check < CHECK_GAP || !self.gaming.is_empty() || flag("no_idle_policy") {
            return;
        }
        self.idle.last_check = self.now;
        let f = sys::read(&path("idle.cfg"));
        let compact_s = cfg_value(&f, "IDLE_COMPACT", 5, 720, 30) * 60;
        let kill_s = cfg_value(&f, "IDLE_KILL", 10, 1440, 120) * 60;

        self.ensure_full();
        self.read_zused();
        let can_compact = !self.noswap && self.zr.aware && self.zu < self.zr.compact && self.heat == 0;
        // deep = true keeps vendor and system packages out
        let mut cands = self.build_cands(self.tier.cached_adj, true);
        cands.sort_by_key(|c| -c.rss);

        let mut kill: Vec<String> = Vec::new();
        let mut compact: Vec<String> = Vec::new();
        for c in &cands {
            let idle = self.now - *self.idle.seen.entry(c.pkg.clone()).or_insert(self.now);
            if self.is_regretted(&c.pkg) || self.idle.killed.contains(&c.pkg) {
                continue;
            }
            if idle >= kill_s {
                if kill.len() < MAX_KILL && !kill.contains(&c.pkg) {
                    kill.push(c.pkg.clone());
                }
            } else if idle >= compact_s
                && can_compact
                && c.rss >= 40960
                && !self.idle.compacted.contains(&c.pkg)
                && compact.len() < MAX_COMPACT
            {
                self.fx.run(&["cmd", "activity", "compact", "full", &c.pid.to_string()]);
                compact.push(c.pkg.clone());
            }
        }
        self.idle.compacted.extend(compact.iter().cloned());
        for pkg in &kill {
            self.fx.run(&["am", "kill", "--user", "0", pkg]);
            self.regret_note_kill(pkg);
            self.idle.killed.insert(pkg.clone());
        }
        if !kill.is_empty() || !compact.is_empty() {
            self.fx.log(&format!("IDLE compact=[{}] kill=[{}]", compact.join(" "), kill.join(" ")));
        }
    }
}

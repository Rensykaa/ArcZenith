//! Game mode: boost, entry sweep, oom protection, sessions, learning and heat notice.
use crate::cfg::{flag, path};
use crate::reclaim::fx_prop;
use crate::{fx, sys, App};
use std::process::Child;
use std::thread;

const SWEEP_AVAIL: i64 = 55;
const OOM_PROT: i64 = -750;

#[derive(Default)]
pub struct State {
    appops: Option<Child>,
    pkg: String,
    start: i64,
    min_avail: i64,
    max_zram: i64,
    max_psi: i64,
    emerg: i64,
    max_temp: i64,
    learn: &'static str,
}

impl App {
    pub(crate) fn startup_game(&mut self) {
        if let Ok(dir) = std::fs::read_dir(crate::cfg::D) {
            for e in dir.flatten() {
                if e.file_name().to_string_lossy().starts_with("oom_orig.") {
                    self.fx.remove(&e.path().display().to_string());
                }
            }
        }
        self.unboost_game();
        self.game_appops_off(true);
    }

    pub(crate) fn shutdown_game(&mut self) {
        self.session_end();
        self.unboost_game();
        self.game_appops_off(true);
    }

    fn prio_off(&self, p: &str) {
        self.set_nice(p, 0);
        self.fx.run(&["cmd", "activity", "set-standby-bucket", p, "working_set"]);
        self.fx.run(&["cmd", "appops", "set", p, "RUN_IN_BACKGROUND", "default"]);
        self.fx.run(&["cmd", "appops", "set", p, "RUN_ANY_IN_BACKGROUND", "default"]);
        self.fx.run(&["cmd", "activity", "set-bg-restriction-level", "--user", "0", p, "adaptive"]);
        self.fx.run(&["cmd", "deviceidle", "whitelist", &format!("-{p}")]);
    }

    fn gm_on(&mut self, pkg: &str) {
        if !flag("opt_game_mode") {
            return;
        }
        if flag("game_mode_orig") {
            self.gm_off();
        }
        let out = fx::output(&["cmd", "game", "mode", pkg]).to_lowercase();
        let found = ["standard", "performance", "battery", "custom"]
            .iter()
            .filter_map(|m| out.find(m).map(|i| (i, *m)))
            .min()
            .map_or("", |(_, m)| m);
        if found == "performance" {
            return;
        }
        let orig = if found == "battery" { "battery" } else { "standard" };
        let file = path("game_mode_orig");
        self.fx.write(&file, &format!("{pkg}|{orig}\n"));
        if !self.fx.run(&["cmd", "game", "set", "--mode", "performance", pkg]) {
            self.fx.remove(&file);
            self.fx.log(&format!("game_mode: set failed {pkg}"));
        }
    }

    fn gm_off(&self) {
        let file = path("game_mode_orig");
        if !sys::exists(&file) {
            return;
        }
        let text = sys::read(&file);
        if let Some((pkg, mode)) = text.trim().split_once('|') {
            let mode = if mode.is_empty() { "standard" } else { mode };
            self.fx.run(&["cmd", "game", "set", "--mode", mode, pkg]);
        }
        self.fx.remove(&file);
    }

    /// Negative oom_score_adj = lmkd leaves the game alone. AMS overwrites it, so it is re-applied.
    pub(crate) fn oom_protect(&self, pkg: &str) {
        if !self.root || flag("no_oom_protect") {
            return;
        }
        for pid in sys::pids_of(pkg) {
            if let Some(adj) = sys::oom_adj(pid).filter(|&a| a > OOM_PROT) {
                self.fx.write(&path(&format!("oom_orig.{pid}")), &format!("{adj}\n"));
                self.fx.write(&format!("/proc/{pid}/oom_score_adj"), &format!("{OOM_PROT}\n"));
            }
        }
    }

    fn oom_unprotect(&self, pkg: &str) {
        if pkg.is_empty() {
            return;
        }
        for pid in sys::pids_of(pkg) {
            if sys::oom_adj(pid) != Some(OOM_PROT) {
                continue;
            }
            let file = path(&format!("oom_orig.{pid}"));
            // unknown: 200 (perceptible)
            let orig: u32 = sys::read(&file).trim().parse().unwrap_or(200);
            self.fx.write(&format!("/proc/{pid}/oom_score_adj"), &format!("{orig}\n"));
            self.fx.remove(&file);
        }
    }

    /// Still on screen without focus (floating window, split-screen, PiP).
    pub(crate) fn game_alive(&self, pkg: &str) -> bool {
        sys::pids_of(pkg).into_iter().any(|p| sys::oom_adj(p).is_some_and(|a| a <= 100))
    }

    fn boost_game(&mut self, pkg: &str) {
        self.prio_on(pkg);
        self.gm_on(pkg);
        self.fx.write(&path("game_boosted"), &format!("{pkg}\n"));
    }

    fn unboost_game(&mut self) {
        self.gm_off();
        let file = path("game_boosted");
        let pkg = sys::read(&file).trim().to_string();
        self.oom_unprotect(&pkg);
        if pkg.is_empty() {
            return;
        }
        if !self.prios.contains(&pkg) {
            self.prio_off(&pkg);
            if sys::read(&path("app_restrict")).lines().any(|l| l == pkg) {
                self.restrict_on(&pkg);
            }
        }
        self.fx.remove(&file);
    }

    fn game_appops_on(&mut self, pkg: &str) {
        let cfg = path("appops_game.cfg");
        if std::fs::metadata(&cfg).map_or(true, |m| m.len() == 0) || flag("no_game_appops") {
            return;
        }
        let script = format!("{}/appops_apply.sh", self.dir);
        let backup = path("orig_appops_game");
        self.gs.appops = self.fx.spawn(
            &["sh", &script, &cfg, &path("appops_game.log"), "game"],
            &[("AO_BK", &backup), ("AO_SKIP", pkg), ("AO_MAX", "10")],
        );
    }

    fn game_appops_off(&mut self, sync: bool) {
        let backup = path("orig_appops_game");
        let job = self.gs.appops.take();
        if !sys::exists(&backup) && job.is_none() {
            return;
        }
        let fx = self.fx.clone();
        let script = format!("{}/appops_apply.sh", self.dir);
        let restore = move || {
            if let Some(mut child) = job {
                for _ in 0..40 {
                    if !matches!(child.try_wait(), Ok(None)) {
                        break;
                    }
                    thread::sleep(std::time::Duration::from_secs(1));
                }
            }
            fx.run(&["sh", &script, "restore", &backup]);
        };
        if sync {
            restore();
        } else {
            thread::spawn(restore);
        }
    }

    fn learn_class(&self, pkg: &str) -> &'static str {
        if flag("no_learn") {
            return "new";
        }
        for l in sys::read(&path("game_learn")).lines() {
            let f: Vec<&str> = l.split('|').collect();
            if f.len() >= 5 && f[0] == pkg {
                let v = |i: usize| f[i].parse::<i64>().unwrap_or(0);
                let (n, a, z, e) = (v(1), v(2), v(3), v(4));
                return if n < 3 {
                    "new"
                } else if e >= 25 || a < self.lv2 {
                    "heavy"
                } else if a >= self.lv1 + 10 && z <= self.zr.low && e <= 5 {
                    "light"
                } else {
                    "normal"
                };
            }
        }
        "new"
    }

    fn learn_update(&self, pkg: &str, avail: i64, zram: i64, emerg: i64) {
        let file = path("game_learn");
        let mut found = false;
        let mut out = String::new();
        for l in sys::read(&file).lines() {
            let f: Vec<&str> = l.split('|').collect();
            if f.len() >= 5 && f[0] == pkg {
                found = true;
                let v = |i: usize| f[i].parse::<i64>().unwrap_or(0);
                out.push_str(&format!(
                    "{pkg}|{}|{}|{}|{}\n",
                    (v(1) + 1).min(99), (v(2) * 3 + avail) / 4, (v(3) * 3 + zram) / 4, (v(4) * 3 + emerg) / 4
                ));
            } else {
                out.push_str(l);
                out.push('\n');
            }
        }
        if !found {
            out.push_str(&format!("{pkg}|1|{avail}|{zram}|{emerg}\n"));
        }
        self.fx.replace(&file, &out);
    }

    fn session_start(&mut self, pkg: &str, learn: &'static str) {
        self.gs.pkg = pkg.to_string();
        self.gs.start = sys::now();
        self.gs.min_avail = self.avail;
        self.gs.max_zram = 0;
        self.gs.max_psi = 0;
        self.gs.emerg = 0;
        self.gs.max_temp = self.bt;
        self.gs.learn = learn;
    }

    fn session_end(&mut self) {
        let pkg = std::mem::take(&mut self.gs.pkg);
        let secs = sys::now() - self.gs.start;
        if pkg.is_empty() || secs < 60 {
            return;
        }
        let g = &self.gs;
        let t = sys::local_time(sys::now());
        let line = format!(
            "{}-{:02}-{:02} {:02}:{:02} {pkg} dur={secs}s avail_min={}% zram_max={}% psi_max={}.{} emerg={} temp_max={}.{}C learn={}",
            t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min,
            g.min_avail, g.max_zram, g.max_psi / 10, g.max_psi % 10, g.emerg, g.max_temp / 10, g.max_temp % 10, g.learn
        );
        let summary = format!(
            "SESSION {pkg} {secs}s avail_min={}% zram_max={}% emerg={} temp_max={}.{}C learn={}",
            g.min_avail, g.max_zram, g.emerg, g.max_temp / 10, g.max_temp % 10, g.learn
        );
        let (avail, zram, emerg) = (g.min_avail, g.max_zram, if g.emerg >= 2 { 100 } else { 0 });
        self.fx.append(&path("game_sessions.log"), &line);
        self.fx.trim_file(&path("game_sessions.log"), 150, 100);
        if !flag("no_learn") {
            self.learn_update(&pkg, avail, zram, emerg);
        }
        self.fx.log(&summary);
    }

    /// Per-tick session statistics and the "hot while gaming" notification.
    pub(crate) fn game_tick(&mut self, lvl: i64) {
        if self.gaming.is_empty() {
            return;
        }
        self.gs.min_avail = self.gs.min_avail.min(self.avail);
        self.gs.max_zram = self.gs.max_zram.max(self.zu);
        self.gs.max_psi = self.gs.max_psi.max(self.psi);
        self.gs.emerg += i64::from(lvl == 3);
        self.gs.max_temp = self.gs.max_temp.max(self.bt);
        if self.heat != 2 || self.now - self.heat_note < 900 {
            return;
        }
        self.heat_note = self.now;
        self.fx.log(&format!("HEAT hot while gaming: {}.{}C", self.bt / 10, self.bt % 10));
        if flag("no_heat_notify") {
            return;
        }
        let c = self.bt / 10;
        let locale = fx_prop("persist.sys.locale");
        let text = if locale.starts_with("id") || locale.starts_with("in") {
            format!("Uwaah, baterai udah {c}°C nih saat main game. Istirahat sebentar yuk, biar HP-mu adem lagi ~")
        } else {
            format!("Whoa, battery is at {c}°C while gaming. Take a tiny break so your phone can cool down ~")
        };
        let child = self.fx.spawn(
            &[
                "am", "broadcast", "-a", "zx.azenith.ACTION_MANAGE", "-n",
                "zx.azenith/zx.azenith.receiver.ZenithReceiver", "--es", "notifytitle", "ArcZenith",
                "--es", "notifytext", &text, "--ez", "chrono_bool", "false",
            ],
            &[],
        );
        if let Some(mut child) = child {
            thread::spawn(move || {
                let _ = child.wait();
            });
        }
    }

    pub(crate) fn enter_game(&mut self, pkg: &str, last_kill: &mut i64) {
        if !self.gaming.is_empty() {
            self.session_end();
            self.unboost_game();
            self.game_appops_off(true);
        }
        self.gaming = pkg.to_string();
        self.boost_game(pkg);
        self.oom_protect(pkg);
        self.game_appops_on(pkg);
        self.avail = sys::avail_pct();
        let before = self.avail;
        self.zu = 0;
        let mut target = SWEEP_AVAIL;
        let mut note = String::new();
        if !self.noswap && self.zr.aware {
            self.read_zused();
            // swap still roomy: cached apps can be compressed instead of killed
            if self.zu < self.zr.compact {
                target = SWEEP_AVAIL - 15;
                note = format!(" zram={}%(soft)", self.zu);
            } else {
                note = format!(" zram={}%(full)", self.zu);
            }
        }
        let learn = self.learn_class(pkg);
        match learn {
            "heavy" => target = SWEEP_AVAIL,
            "light" if self.zu < self.zr.compact => target = SWEEP_AVAIL - 25,
            _ => {}
        }
        note.push_str(&format!(" learn={learn}"));
        if self.heat > 0 {
            note.push_str(&format!(" heat={}", self.heat));
        }
        self.session_start(pkg, learn);
        if before >= target {
            self.fx.log(&format!("GAME {pkg}: enter avail={before}% tgt={target}%{note} (no sweep)"));
            return;
        }
        self.trim_and_compact(8, 3);
        let mut killed = Vec::new();
        if self.avail < target {
            killed = self.reclaim(target, self.tier.cached_adj, false, 20);
        }
        if !self.fx.dry {
            // SAFETY: sync has no preconditions.
            unsafe { libc::sync() };
        }
        self.fx.log(&format!(
            "GAME {pkg}: sweep avail {before}%->{}% tgt={target}%{note} killed={} [{} ]",
            self.avail, killed.len(), killed.join(" ")
        ));
        *last_kill = self.now;
    }

    pub(crate) fn exit_game(&mut self) {
        self.session_end();
        self.unboost_game();
        self.game_appops_off(false);
        self.fx.log(&format!("GAME exit {}", self.gaming));
        self.gaming.clear();
    }
}

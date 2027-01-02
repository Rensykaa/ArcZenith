//! Candidate ranking, kill / trim / compact passes, kill-regret, usage log and fstrim.
use crate::cfg::{self, flag, path};
use crate::fx::Fx;
use crate::{nap, sys, App};
use std::collections::{HashMap, HashSet};
use std::thread::{self, JoinHandle};

pub const TRIM_GAP: i64 = 300;
const REGRET_WIN: i64 = 90;
const REGRET_DAY: i64 = 86400;
const REKILL_GAP: i64 = 1800;
const USAGE_HEADER: &str = "0 -\n0 #v2\n";

#[derive(Default)]
pub struct State {
    pub trimmed: HashSet<String>,
    pub compacted: HashSet<String>,
    killed_at: HashMap<String, i64>,
    regretted: HashSet<String>,
    recent: HashMap<String, i64>,
    skipped: usize,
    fstrim_last: i64,
    fstrim_gap: i64,
    fstrim_job: Option<JoinHandle<()>>,
}

pub struct Cand {
    pub(crate) pid: u32,
    name: String,
    pub(crate) pkg: String,
    pub(crate) rss: i64,
}

impl App {
    pub(crate) fn startup_reclaim(&mut self) {
        self.regret_load();
        self.apply_am();
        if !sys::read(&path("usage.log")).lines().any(|l| l.starts_with("0 #v2")) {
            self.fx.write(&path("usage.log"), USAGE_HEADER);
        }
        let hours: i64 = sys::read(&path("fstrim_hours")).trim().parse().ok().filter(|h| (1..=48).contains(h)).unwrap_or(3);
        self.rc.fstrim_gap = hours * 3600;
        let now = sys::now();
        self.rc.fstrim_last = sys::read(&path("fstrim_last")).trim().parse().unwrap_or(now).min(now);
        self.prio_all();
    }

    pub(crate) fn periodic(&mut self) {
        self.apply_am();
        self.prio_all();
        self.fx.trim_file(&path("regret.log"), 200, 100);
    }

    fn device_config(&self, ns: &str, key: &str, value: Option<&str>) {
        match value {
            Some(v) => self.fx.run(&["device_config", "put", ns, key, v]),
            None => self.fx.run(&["device_config", "delete", ns, key]),
        };
    }

    fn apply_am(&self) {
        let sdk: i64 = fx_prop("ro.build.version.sdk").parse().unwrap_or(0);
        let [max, min, thr, delay] = self.tier.usap.map(|v| v.to_string());
        let usap = sdk >= 29 && !flag("no_usap");
        for (key, value) in [
            ("usap_pool_size_max", max.as_str()),
            ("usap_pool_size_min", min.as_str()),
            ("usap_refill_threshold", thr.as_str()),
            ("usap_pool_refill_delay_ms", delay.as_str()),
            ("usap_pool_enabled", "true"),
        ] {
            self.device_config("runtime_native", key, usap.then_some(value));
        }
        if self.tier.memfactor.is_empty() {
            self.fx.run(&["am", "memory-factor", "reset"]);
        } else {
            self.fx.run(&["am", "memory-factor", "set", self.tier.memfactor]);
        }
        let cached = self.tier.max_cached.to_string();
        let empty = (self.tier.max_cached / 2).to_string();
        self.device_config("activity_manager", "max_cached_processes", Some(&cached));
        self.device_config("activity_manager", "max_empty_app_processes", Some(&empty));
        self.device_config("activity_manager", "use_oom_re_ranking", self.tier.rerank.then_some("true"));
        let lmkd = flag("lmkd_tune") && !cfg::zram_mod_on();
        self.device_config("lmkd_native", "use_minfree_levels", lmkd.then_some("true"));
        self.device_config("lmkd_native", "thrashing_limit_critical", lmkd.then_some("60"));
        self.device_config("activity_manager", "use_compaction", (!self.noswap).then_some("true"));
    }

    pub(crate) fn set_nice(&self, pkg: &str, value: i32) {
        if !self.root {
            return;
        }
        for pid in sys::pids_of(pkg) {
            if !self.fx.renice(pid, value) {
                self.fx.append(&path("denied.log"), &format!("renice:{pkg}"));
            }
        }
    }

    pub(crate) fn prio_on(&self, p: &str) {
        self.set_nice(p, -4);
        self.fx.run(&["cmd", "activity", "set-standby-bucket", p, "active"]);
        self.fx.run(&["cmd", "appops", "set", p, "RUN_IN_BACKGROUND", "allow"]);
        self.fx.run(&["cmd", "appops", "set", p, "RUN_ANY_IN_BACKGROUND", "allow"]);
        self.fx.run(&["cmd", "activity", "set-bg-restriction-level", "--user", "0", p, "unrestricted"]);
        self.fx.run(&["cmd", "deviceidle", "whitelist", &format!("+{p}")]);
    }

    pub(crate) fn restrict_on(&self, p: &str) {
        self.fx.run(&["cmd", "appops", "set", p, "RUN_ANY_IN_BACKGROUND", "ignore"]);
        self.fx.run(&["cmd", "appops", "set", p, "RUN_IN_BACKGROUND", "ignore"]);
        self.fx.run(&["cmd", "activity", "set-standby-bucket", p, "restricted"]);
        self.fx.run(&["cmd", "activity", "set-bg-restriction-level", "--user", "0", p, "restricted"]);
    }

    fn prio_all(&self) {
        for p in &self.prios {
            self.prio_on(p);
        }
        for p in cfg::list(&path("app_restrict"), true) {
            if !self.prios.contains(&p) && p != self.gaming {
                self.restrict_on(&p);
            }
        }
    }

    /// `deep` is the emergency pass: system packages stay safe, regret protection is ignored.
    fn protected(&self, p: &str, deep: bool, game_safe: bool) -> bool {
        let exact = [
            "android", "com.android.systemui", "com.android.phone", "com.android.settings", "com.android.shell",
        ];
        let prefix = [
            "com.android.providers", "com.google.android.gms", "com.google.android.gsf", "zx.azenith",
            "com.topjohnwu.magisk", "com.rosan.", "com.termux",
        ];
        let part = [
            "inputmethod", "keyboard", "launcher", "Launcher", "dialer", "telecom", "axeron", "shizuku",
            "magisk", "kernelsu", "ksunext", "sukisu", "apatch", "lsposed", "dhizuku", "brevent",
        ];
        if exact.contains(&p) || prefix.iter().any(|x| p.starts_with(x)) || part.iter().any(|x| p.contains(x)) {
            return true;
        }
        let vendor = [
            "com.android.", "com.mediatek", "com.qualcomm", "com.transsion.", "com.google.android.ext",
        ];
        if deep
            && (vendor.iter().any(|x| p.starts_with(x))
                || p == "com.google.android.permissioncontroller"
                || p == "com.google.android.packageinstaller")
        {
            return true;
        }
        if game_safe && (self.games.contains(p) || self.az_games.contains(p)) {
            return true;
        }
        self.fg_pkgs.iter().any(|x| x == p)
            || self.prios.contains(p)
            || self.wls.contains(p)
            || (!deep && self.rc.regretted.contains(p))
    }

    pub(crate) fn build_cands(&self, min_adj: i64, deep: bool) -> Vec<Cand> {
        let game_safe = !flag("no_game_safe");
        sys::pids()
            .into_iter()
            .filter_map(|pid| {
                let adj = sys::oom_adj(pid)?;
                if adj < min_adj || (600..700).contains(&adj) {
                    return None;
                }
                let name = sys::proc_name(pid, ':');
                let pkg = name.split(':').next().unwrap_or("").to_string();
                if !pkg.contains('.') || self.protected(&pkg, deep, game_safe) {
                    return None;
                }
                Some(Cand { pid, name, pkg, rss: sys::rss_kb(pid) })
            })
            .collect()
    }

    /// Packages ordered by size * idle time, lowered by how often they are used or regretted.
    fn rank(&self, cands: &[Cand]) -> Vec<(String, i64)> {
        let mut used: HashMap<String, (i64, f64)> = HashMap::new();
        for (t, p) in entries(&path("usage.log")) {
            if !p.starts_with('-') && !p.starts_with('#') {
                let e = used.entry(p).or_insert((t, 0.0));
                e.0 = e.0.max(t);
                e.1 += 1.0;
            }
        }
        let mut regrets: HashMap<String, f64> = HashMap::new();
        for (t, p) in entries(&path("regret.log")) {
            if !p.starts_with('#') && self.now - t < REGRET_DAY {
                *regrets.entry(p).or_default() += 1.0;
            }
        }
        let mut rss: HashMap<&str, i64> = HashMap::new();
        for c in cands {
            *rss.entry(&c.pkg).or_default() += c.rss;
        }
        let mut out: Vec<(i64, String, i64)> = rss
            .into_iter()
            .map(|(p, kb)| {
                let (idle, count) = used.get(p).map_or((720.0, 0.0), |&(t, n)| (((self.now - t) as f64 / 60.0).max(0.0), n));
                let regret = regrets.get(p).copied().unwrap_or(0.0);
                let score = kb as f64 * (1.0 + idle / 30.0) / (1.0 + count / 5.0 + 2.0 * regret);
                (score as i64, p.to_string(), kb)
            })
            .collect();
        out.sort_by(|a, b| b.cmp(a));
        out.into_iter().map(|(_, p, kb)| (p, kb)).collect()
    }

    /// Kills until `target`% is available or `max` apps were tried. Returns the "pkg(12M)" list.
    pub(crate) fn reclaim(&mut self, target: i64, min_adj: i64, deep: bool, max: usize, guard: bool) -> Vec<String> {
        let cands = self.build_cands(min_adj, deep);
        let mut killed = Vec::new();
        let mut freed_kb = 0; // dry mode only: estimate of what the kills would free
        self.fx.write(&path("last_kill"), "");
        let (now, guard) = (self.now, guard && !flag("no_rekill_guard"));
        self.rc.recent.retain(|_, at| now - *at < REKILL_GAP);
        for (pkg, kb) in self.rank(&cands) {
            if killed.len() >= max {
                break;
            }
            // came back after a recent kill: killing it again frees nothing for long
            if guard && self.rc.recent.contains_key(&pkg) {
                self.rc.skipped += 1;
                continue;
            }
            self.fx.run(&["am", "kill", "--user", "0", &pkg]);
            self.rc.recent.insert(pkg.clone(), now);
            self.regret_note_kill(&pkg);
            let item = format!("{pkg}({}M)", kb / 1024);
            self.fx.append(&path("last_kill"), &item);
            killed.push(item);
            if self.fx.dry {
                freed_kb += kb;
                self.avail = sys::avail_pct() + freed_kb / 10 / sys::mem_mb().max(1);
            } else {
                std::thread::sleep(std::time::Duration::from_millis(400));
                self.avail = sys::avail_pct();
            }
            if self.avail >= target {
                break;
            }
        }
        if self.fx.dry {
            self.avail = sys::avail_pct();
        }
        killed
    }

    pub(crate) fn trim_top(&mut self, cands: &[Cand], max: usize) -> usize {
        let mut sorted: Vec<&Cand> = cands.iter().collect();
        sorted.sort_by_key(|c| -c.rss);
        let mut n = 0;
        for c in sorted {
            if n >= max {
                break;
            }
            if self.rc.trimmed.contains(&c.name) {
                continue;
            }
            self.fx.run(&["am", "send-trim-memory", "--user", "0", &c.pid.to_string(), "COMPLETE"]);
            self.rc.trimmed.insert(c.name.clone());
            n += 1;
        }
        n
    }

    /// Compress the biggest cached apps instead of killing them.
    pub(crate) fn compact_top(&mut self, cands: &[Cand], max: usize) {
        if self.noswap || !self.zr.aware || flag("no_compact_top") || self.heat != 0 || self.zu >= self.zr.compact {
            return;
        }
        let before = self.avail;
        let mut sorted: Vec<&Cand> = cands.iter().collect();
        sorted.sort_by_key(|c| -c.rss);
        let mut done = String::new();
        let mut n = 0;
        for c in sorted {
            if n >= max || c.rss < 40960 {
                break;
            }
            if self.rc.compacted.contains(&c.name) {
                continue;
            }
            self.fx.run(&["cmd", "activity", "compact", "full", &c.pid.to_string()]);
            self.rc.compacted.insert(c.name.clone());
            done.push_str(&format!("{}({}M) ", c.pkg, c.rss / 1024));
            n += 1;
        }
        if n == 0 {
            return;
        }
        nap(1);
        self.avail = sys::avail_pct();
        self.fx.log(&format!("compact n={n} avail {before}%->{}% [{done}]", self.avail));
    }

    pub(crate) fn trim_and_compact(&mut self, trim: usize, compact: usize) -> usize {
        self.ensure_full();
        let cands = self.build_cands(self.tier.cached_adj, false);
        let n = self.trim_top(&cands, trim);
        if compact > 0 {
            self.compact_top(&cands, compact);
        }
        n
    }

    pub(crate) fn ensure_full(&mut self) {
        if self.full_tick != self.now {
            self.fg_scan();
        }
    }

    /// Level 1/2: trim (and compact at level 1), no kill.
    pub(crate) fn light_pass(&mut self, lvl: i64) {
        let av = self.avail;
        let n = self.trim_and_compact(6, if lvl == 1 { 3 } else { 0 });
        if n > 0 {
            self.fx.log(&format!("L1 avail={av}% psi={} trimmed={n}", self.psi));
        }
    }

    fn deep_clean(&self) {
        if !self.fx.dry {
            // SAFETY: sync has no preconditions.
            unsafe { libc::sync() };
        }
        if !self.noswap && self.heat == 0 {
            self.fx.run(&["cmd", "activity", "compact", "system"]);
        }
    }

    /// Kill pass for level 2/3. Returns the change in available percent.
    pub(crate) fn kill_pass(&mut self, lvl: i64, on: bool, cd_s: i64) -> i64 {
        let av = self.avail;
        let target = if lvl == 3 { self.lv2 } else if on { self.lv1 } else { self.off };
        let mut tag = String::from(if lvl == 3 { "GAME-EMERG" } else { "L2" });
        self.ensure_full();
        self.rc.skipped = 0;
        let first = self.reclaim(target, self.tier.cached_adj, false, 12, true);
        let mut count = first.len();
        let mut names = first.join(" ");
        if self.avail < self.deep {
            let more = self.reclaim(self.lv2, 500, true, 6, false);
            count += more.len();
            names = format!("{names} | deep: {}", more.join(" "));
            tag.push_str("+DEEP");
        }
        if !on && count > 0 {
            self.deep_clean();
        }
        self.avail = sys::avail_pct();
        self.fx.log(&format!(
            "{tag} avail={av}%->{}% psi={} killed={count} skip={} [{names} ] screen={} cd={cd_s}s",
            self.avail, self.psi, self.rc.skipped, u8::from(on)
        ));
        self.avail - av
    }

    pub(crate) fn regret_note_kill(&mut self, pkg: &str) {
        if flag("no_regret") {
            return;
        }
        if self.rc.killed_at.len() > 100 {
            self.rc.killed_at.clear();
        }
        self.rc.killed_at.insert(pkg.to_string(), self.now);
    }

    pub(crate) fn is_regretted(&self, pkg: &str) -> bool {
        self.rc.regretted.contains(pkg)
    }

    fn regret_check(&mut self, pkg: &str) {
        let Some(&at) = self.rc.killed_at.get(pkg) else { return };
        let age = self.now - at;
        if (0..=REGRET_WIN).contains(&age) {
            self.fx.append(&path("regret.log"), &format!("{} {pkg}", self.now));
            self.fx.log(&format!("REGRET {pkg} reopened {age}s after kill"));
        }
    }

    pub(crate) fn regret_load(&mut self) {
        self.rc.regretted.clear();
        if !sys::exists(&path("regret.log")) {
            self.fx.write(&path("regret.log"), "0 #v1\n");
        }
        if flag("no_regret") {
            return;
        }
        let now = sys::now();
        let mut count: HashMap<String, u32> = HashMap::new();
        for (t, p) in entries(&path("regret.log")) {
            if t + REGRET_DAY > now {
                *count.entry(p).or_default() += 1;
            }
        }
        self.rc.regretted = count.into_iter().filter(|&(_, n)| n >= 3).map(|(p, _)| p).collect();
    }

    /// Called when the top-app set changes: regret check plus usage history.
    pub(crate) fn note_foreground(&mut self, prev: &[String]) {
        for p in self.fg_top.clone() {
            if prev.contains(&p) || p.contains("launcher") || p.contains("Launcher") || p == "com.android.systemui" {
                continue;
            }
            self.regret_check(&p);
            self.fx.append(&path("usage.log"), &format!("{} {p}", self.now));
        }
    }

    pub(crate) fn rotate_usage(&self) {
        let file = path("usage.log");
        let text = sys::read(&file);
        let lines: Vec<&str> = text.lines().collect();
        if lines.len() <= 3000 {
            return;
        }
        // keep the "0 #v2" marker, otherwise the next start overwrites the whole history
        let mut out = String::from(USAGE_HEADER);
        for l in &lines[lines.len() - 1500..] {
            out.push_str(l);
            out.push('\n');
        }
        self.fx.replace(&file, &out);
    }

    pub(crate) fn maybe_fstrim(&mut self) {
        if flag("no_fstrim") || self.now - self.rc.fstrim_last < self.rc.fstrim_gap {
            return;
        }
        let file = sys::read(&path("fstrim_last")).trim().parse::<i64>().unwrap_or(0);
        if file > self.rc.fstrim_last && file <= self.now {
            self.rc.fstrim_last = file;
            return;
        }
        if self.rc.fstrim_job.as_ref().is_some_and(|j| !j.is_finished()) {
            return;
        }
        self.rc.fstrim_last = self.now;
        self.fx.write(&path("fstrim_last"), &format!("{}\n", self.now));
        let (fx, root) = (self.fx.clone(), self.root);
        self.rc.fstrim_job = Some(thread::spawn(move || run_fstrim(&fx, root)));
    }
}

fn run_fstrim(fx: &Fx, root: bool) {
    let start = sys::now();
    let mut ok = fx.run(&["sm", "fstrim"]);
    if !ok && root {
        ok = fx.run(&["fstrim", "-v", "/data"]);
    }
    fx.log(&format!("fstrim rc={} {}s", u8::from(!ok), sys::now() - start));
}

pub(crate) fn fx_prop(name: &str) -> String {
    crate::fx::output(&["getprop", name]).trim().to_string()
}

/// "epoch pkg" lines.
fn entries(file: &str) -> Vec<(i64, String)> {
    sys::read(file)
        .lines()
        .filter_map(|l| {
            let mut w = l.split_whitespace();
            Some((w.next()?.parse().ok()?, w.next()?.to_string()))
        })
        .collect()
}

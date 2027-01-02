//! ArcZenith RAM daemon, Rust port of the ram_daemon.sh loop. The shell script stays the
//! reference and keeps serving stop/info/once/clean/prio/restrict and the other subcommands.
mod cfg;
mod fx;
mod game;
mod idle;
mod reclaim;
mod sys;

use cfg::{flag, path, HeatCfg, Tier, Zram, D};
use fx::Fx;
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};

const BASE_INT: i64 = 5;
const FAST_INT: i64 = 5;
const GAME_INT: i64 = 6;
const OFF_INT: i64 = 60;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

fn stopping() -> bool {
    STOP.load(Ordering::SeqCst)
}

/// A single nanosleep so that SIGTERM/SIGINT ends it early.
fn nap(secs: i64) {
    let ts = libc::timespec { tv_sec: secs as _, tv_nsec: 0 };
    // SAFETY: ts outlives the call.
    unsafe { libc::nanosleep(&ts, std::ptr::null_mut()) };
}

pub struct App {
    fx: Fx,
    root: bool,
    dir: String, // folder of the binary: gamelist.txt, ram_daemon.sh, appops_apply.sh
    pidfile: String,
    // thresholds (shifted when swap appears or disappears)
    tier: Tier,
    lv1: i64,
    lv2: i64,
    off: i64,
    deep: i64,
    noswap: bool,
    zr: Zram,
    zu: i64,
    heat_cfg: HeatCfg,
    heat: i64,
    bt: i64,
    heat_note: i64,
    // lists
    games: HashSet<String>,
    az_games: HashSet<String>,
    az_mtime: Option<std::time::SystemTime>,
    prios: HashSet<String>,
    wls: HashSet<String>,
    // foreground
    fg_pkgs: Vec<String>,
    fg_top: Vec<String>,
    game_pkg: String,
    full_tick: i64,
    // loop state
    now: i64,
    avail: i64,
    psi: i64,
    gaming: String,
    rc: reclaim::State,
    gs: game::State,
    idle: idle::State,
}

impl App {
    fn new(dry: bool) -> App {
        let tier = Tier::load();
        let noswap = sys::swap_total_kb() == 0;
        let (mut lv1, mut lv2, mut off) = (tier.lv1, tier.lv2, tier.off);
        if noswap {
            lv1 += 4;
            lv2 += 3;
            off += 3;
        }
        let dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.display().to_string()))
            .unwrap_or_else(|| ".".into());
        let (log, pid) = if dry { ("ramd_rs.log", "ramd_rs.pid") } else { ("ramd.log", "ramd.pid") };
        App {
            fx: Fx { dry, log_path: path(log) },
            // SAFETY: getuid cannot fail.
            root: unsafe { libc::getuid() } == 0,
            dir,
            pidfile: path(pid),
            tier,
            lv1,
            lv2,
            off,
            deep: lv2 / 2,
            noswap,
            zr: Zram::load(),
            zu: 0,
            heat_cfg: HeatCfg::load(),
            heat: 0,
            bt: 0,
            heat_note: 0,
            games: HashSet::new(),
            az_games: HashSet::new(),
            az_mtime: None,
            prios: HashSet::new(),
            wls: HashSet::new(),
            fg_pkgs: Vec::new(),
            fg_top: Vec::new(),
            game_pkg: String::new(),
            full_tick: 0,
            now: sys::now(),
            avail: 100,
            psi: 0,
            gaming: String::new(),
            rc: reclaim::State::default(),
            gs: game::State::default(),
            idle: idle::State::default(),
        }
    }

    fn running_pid(&self) -> bool {
        let pid = sys::read(&self.pidfile);
        let pid = pid.trim();
        !pid.is_empty() && sys::read(&format!("/proc/{pid}/cmdline")).contains("ram_daemon")
    }

    fn zram_wait(&self) {
        if !cfg::zram_mod_on() || self.fx.dry {
            return;
        }
        let uptime: i64 = sys::read("/proc/uptime").split('.').next().and_then(|v| v.parse().ok()).unwrap_or(0);
        let boot = sys::now() - uptime;
        let mut waited = 0;
        while waited < 100 && !stopping() {
            let mtime = std::fs::metadata("/data/adb/zram/zram.log")
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map_or(0, |d| d.as_secs() as i64);
            if mtime >= boot {
                break;
            }
            nap(5);
            waited += 5;
        }
        nap(2);
        self.fx.log(&format!("zram_wait: {waited}s"));
    }

    fn swap_refresh(&mut self) {
        let noswap = sys::swap_total_kb() == 0;
        if noswap == self.noswap {
            return;
        }
        let k = if noswap { 1 } else { -1 };
        self.lv1 += k * 4;
        self.lv2 += k * 3;
        self.off += k * 3;
        self.deep = self.lv2 / 2;
        self.noswap = noswap;
        self.fx.log(&format!("swap changed: NOSWAP={} lv1={} lv2={} off={}", u8::from(noswap), self.lv1, self.lv2, self.off));
    }

    fn read_zused(&mut self) {
        self.zu = if self.noswap { 0 } else { sys::swap_used_pct() };
    }

    fn heat_tick(&mut self) {
        if !self.heat_cfg.aware {
            self.heat = 0;
            return;
        }
        let Ok(mut t) = sys::read(cfg::BATT_T).trim().parse::<i64>() else { return };
        if t < 0 {
            return;
        }
        if t < 100 {
            t *= 10;
        }
        self.bt = t;
        let (w, h) = (self.heat_cfg.warm * 10, self.heat_cfg.hot * 10);
        let mut level = if t >= h { 2 } else if t >= w { 1 } else { 0 };
        if level < self.heat {
            if self.heat == 2 && t >= h - 20 {
                level = 2;
            } else if self.heat == 1 && t >= w - 20 {
                level = 1;
            }
        }
        if level != self.heat {
            self.fx.log(&format!("heat {}->{} temp={}.{}C", self.heat, level, t / 10, t % 10));
            self.heat = level;
        }
    }

    fn load_games(&mut self) {
        self.games = cfg::list(&format!("{}/gamelist.txt", self.dir), false);
        self.games.extend(cfg::list(&path("gamelist"), false));
        self.prios = cfg::list(&path("app_priority"), true);
        self.wls = cfg::list(&path("ram_whitelist"), true);
    }

    fn load_az_games(&mut self) {
        match std::fs::metadata(cfg::AZ_GL).and_then(|m| m.modified()) {
            Ok(t) if Some(t) != self.az_mtime => {
                self.az_mtime = Some(t);
                self.az_games = cfg::az_games();
                let text: String = self.az_games.iter().map(|p| format!("{p}\n")).collect();
                self.fx.replace(&path("az_gamelist.cache"), &text);
            }
            Ok(_) => {}
            Err(_) => {
                self.az_mtime = None;
                self.az_games.clear();
                self.fx.remove(&path("az_gamelist.cache"));
            }
        }
    }

    fn pick_game(&mut self) {
        self.game_pkg = self.fg_top.iter().find(|n| self.games.contains(*n)).cloned().unwrap_or_default();
    }

    /// Foreground from the top-app cpuset only; false when unavailable or empty.
    fn fg_top_fast(&mut self) -> bool {
        let procs = sys::read("/dev/cpuset/top-app/cgroup.procs");
        self.fg_top = procs
            .lines()
            .filter_map(|l| l.trim().parse::<u32>().ok())
            .filter(|&p| matches!(sys::oom_adj(p), Some(0 | -750)))
            .map(|p| sys::proc_name(p, '.'))
            .filter(|n| n.contains('.'))
            .collect();
        if self.fg_top.is_empty() {
            return false;
        }
        self.pick_game();
        true
    }

    fn fg_scan(&mut self) {
        self.fg_pkgs.clear();
        self.fg_top.clear();
        let mut cpuset_seen = false;
        for p in sys::pids() {
            if !matches!(sys::oom_adj(p), Some(0 | -750)) {
                continue;
            }
            let name = sys::proc_name(p, '.');
            if !name.contains('.') {
                continue;
            }
            let cs = sys::read(&format!("/proc/{p}/cpuset"));
            if !cs.is_empty() {
                cpuset_seen = true;
                if cs.contains("/top-app") {
                    self.fg_top.push(name.clone());
                }
            }
            self.fg_pkgs.push(name);
        }
        if !cpuset_seen {
            self.fg_top = self.fg_pkgs.clone();
        }
        self.pick_game();
        self.full_tick = self.now;
    }

    fn level(&mut self, screen_on: bool) -> i64 {
        let (av, psi) = (self.avail, self.psi);
        let mut lvl = if av < self.lv2 || psi >= self.tier.lv2_psi * 10 {
            2
        } else if !screen_on && av < self.off {
            2
        } else if av < self.lv1 || psi >= self.tier.lv1_psi * 10 {
            1
        } else {
            0
        };
        let in_game = !self.gaming.is_empty() && screen_on;
        if in_game {
            lvl = if av < self.lv2 || psi >= 250 { 3 } else { 0 };
        }
        if !self.noswap && self.zr.aware {
            self.read_zused();
            if !in_game {
                if self.zu >= self.zr.sat {
                    lvl = lvl.max(1);
                } else if self.zu <= self.zr.low && lvl == 1 && psi < self.tier.lv2_psi * 10 {
                    lvl = 0;
                }
            }
        }
        lvl
    }

    fn run(&mut self) {
        if self.running_pid() {
            return;
        }
        let _ = std::fs::create_dir_all(D);
        // The dry instance writes only its own pidfile and log.
        let _ = std::fs::write(&self.pidfile, format!("{}\n", std::process::id()));
        // SAFETY: the handler only stores an atomic.
        unsafe {
            libc::signal(libc::SIGTERM, on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t);
            libc::signal(libc::SIGINT, on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t);
        }
        self.zram_wait();
        self.swap_refresh();
        self.load_games();
        self.load_az_games();
        self.startup_reclaim();
        self.startup_game();
        self.startup_idle();
        self.fx.log(&format!(
            "daemon start pid={} impl=rust dry={} tier={}GB lv1={}% lv2={}% deep<{}% off={}% games={}",
            std::process::id(), u8::from(self.fx.dry), self.tier.gb, self.lv1, self.lv2, self.deep, self.off,
            self.games.len()
        ));

        let (mut gl_epoch, mut calm) = (sys::now(), 0i64);
        let mut pr_epoch = gl_epoch;
        let mut last_kill = 0i64;
        let mut cd_s = self.tier.cooldown;
        let (mut l1_epoch, mut l2_hit, mut trim_epoch, mut ul_tick) = (0i64, 0, 0i64, 0);
        let mut prev_fg: Vec<String> = Vec::new();
        let (mut g_cand, mut g_miss, mut prot_epoch) = (String::new(), 0, 0i64);
        let mut pd_last: Option<i64> = None;
        let mut seen = String::new();

        while !stopping() {
            self.now = sys::now();
            self.avail = sys::avail_pct();
            self.psi = sys::psi();
            self.heat_tick();
            if !self.fg_top_fast() {
                self.fg_scan();
            }
            let on = !self.fg_top.is_empty();
            self.idle_touch();
            if self.now - gl_epoch >= 60 {
                gl_epoch = self.now;
                self.load_games();
                self.load_az_games();
                self.swap_refresh();
                self.zr = Zram::load();
                self.heat_cfg = HeatCfg::load();
                self.regret_load();
            }
            if self.now - pr_epoch >= 600 {
                pr_epoch = self.now;
                self.periodic();
            }
            if self.now - trim_epoch >= reclaim::TRIM_GAP {
                trim_epoch = self.now;
                self.rc.trimmed.clear();
                self.rc.compacted.clear();
            }

            // AZenith decision first: profile 1 = game, leaving 1 = game over
            let pd = if sys::exists(cfg::AZ_PROF) && !flag("no_profile_detect") {
                match sys::read(cfg::AZ_PROF).split_whitespace().next() {
                    Some("1") => Some(1),
                    Some("2" | "3") => Some(0),
                    _ => None,
                }
            } else {
                None
            };
            if pd != pd_last {
                g_miss = 0;
                pd_last = pd;
            }
            if self.fg_top != prev_fg {
                self.note_foreground(&prev_fg);
                prev_fg = self.fg_top.clone();
                calm = 0;
                ul_tick += 1;
                if ul_tick >= 200 {
                    ul_tick = 0;
                    self.rotate_usage();
                }
            }

            let game_mode = !flag("no_gamemode");
            // true: keep the current game's protection fresh (every 15 s)
            let mut keep = false;
            if pd == Some(1) && game_mode {
                let top = self.fg_top.iter().find(|n| self.games.contains(*n) || self.az_games.contains(*n)).cloned();
                if !self.gaming.is_empty() {
                    keep = true;
                } else if let Some(pkg) = top {
                    self.enter_game(&pkg, &mut last_kill);
                }
            } else if pd == Some(0) {
                if !self.gaming.is_empty() {
                    if self.game_alive(&self.gaming) {
                        keep = true;
                    } else {
                        g_miss += 1;
                        if g_miss >= 3 {
                            self.exit_game();
                            g_miss = 0;
                        }
                    }
                }
            } else if on && !self.game_pkg.is_empty() && game_mode {
                g_miss = 0;
                let pkg = self.game_pkg.clone();
                if self.gaming != pkg {
                    if g_cand == pkg {
                        self.enter_game(&pkg, &mut last_kill);
                        g_cand.clear();
                    } else {
                        g_cand = pkg;
                    }
                } else {
                    keep = true;
                }
            } else {
                g_cand.clear();
                if !self.gaming.is_empty() {
                    if game_mode && self.game_alive(&self.gaming) {
                        g_miss = 0; // still visible behind a floating window / split / PiP
                        keep = true;
                    } else {
                        g_miss += 1;
                        if g_miss >= 3 {
                            self.exit_game();
                            g_miss = 0;
                        }
                    }
                }
            }
            if keep && self.now - prot_epoch >= 15 {
                prot_epoch = self.now;
                self.oom_protect(&self.gaming);
            }

            self.idle_pass();

            let mut lvl = self.level(on);
            // kill level needs 2 consecutive samples
            if lvl == 2 && self.avail >= self.deep {
                l2_hit += 1;
                if l2_hit < 2 {
                    lvl = 1;
                }
            } else {
                l2_hit = 0;
            }
            self.game_tick(lvl);
            if self.fx.dry {
                let state = format!("DRY state lvl={lvl} screen={} fg=[{}]", u8::from(on), self.fg_top.join(" "));
                if state != seen {
                    self.fx.log(&format!("{state} avail={}% psi={}", self.avail, self.psi));
                    seen = state;
                }
            }

            let mut int = BASE_INT;
            if lvl >= 1 {
                int = FAST_INT;
                calm = 0;
                if lvl < 3 && self.heat < 2 && self.now - l1_epoch >= 20 {
                    l1_epoch = self.now;
                    self.light_pass(lvl);
                }
                let mut wait = cd_s;
                if self.avail < self.deep && wait > 45 {
                    wait = 45;
                }
                if lvl >= 2 && self.now - last_kill >= wait {
                    let gain = self.kill_pass(lvl, on, cd_s);
                    last_kill = self.now;
                    cd_s = if gain < 2 { (cd_s * 2).min(300) } else { self.tier.cooldown };
                }
            } else {
                cd_s = self.tier.cooldown;
                calm += 1;
                if self.avail >= self.lv1 + 15 && self.psi < 5 {
                    if calm >= 24 {
                        int = 15;
                    } else if calm >= 6 {
                        int = 10;
                    }
                }
                if !self.gaming.is_empty() {
                    int = if self.heat == 2 { GAME_INT + 4 } else { GAME_INT };
                }
            }
            if !on && lvl == 0 {
                int = OFF_INT;
                if self.gaming.is_empty() && self.heat == 0 {
                    self.maybe_fstrim();
                }
            }
            if !stopping() {
                nap(int);
            }
        }

        if sys::read(&self.pidfile).trim() == std::process::id().to_string() {
            self.shutdown_game();
            let _ = std::fs::remove_file(&self.pidfile);
        }
    }
}

fn main() {
    let dry = std::env::args().any(|a| a == "--dry");
    App::new(dry).run();
}

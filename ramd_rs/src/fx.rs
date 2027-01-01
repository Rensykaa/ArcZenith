//! Every side effect goes through here. In dry mode nothing is changed, only logged.
use crate::sys;
use std::fs;
use std::io::Write;
use std::path::Path;
use std::process::{Child, Command, Stdio};

const LOG_MAX: u64 = 65536;

#[derive(Clone)]
pub struct Fx {
    pub dry: bool,
    pub log_path: String,
}

impl Fx {
    pub fn log(&self, msg: &str) {
        if fs::metadata(&self.log_path).map(|m| m.len() > LOG_MAX).unwrap_or(false) {
            keep_tail(&self.log_path, 200);
        }
        let t = sys::local_time(sys::now());
        if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&self.log_path) {
            let _ = writeln!(f, "{:02}:{:02}:{:02} {}", t.tm_hour, t.tm_min, t.tm_sec, msg);
        }
    }

    fn skip(&self, what: &str) -> bool {
        if self.dry {
            self.log(&format!("DRY {what}"));
        }
        self.dry
    }

    /// Command with a side effect. Returns true on success (always true in dry mode).
    pub fn run(&self, args: &[&str]) -> bool {
        if self.skip(&args.join(" ")) {
            return true;
        }
        cmd(args).status().map(|s| s.success()).unwrap_or(false)
    }

    pub fn spawn(&self, args: &[&str], env: &[(&str, &str)]) -> Option<Child> {
        if self.skip(&args.join(" ")) {
            return None;
        }
        cmd(args).envs(env.iter().copied()).spawn().ok()
    }

    pub fn write(&self, path: &str, data: &str) {
        if !self.skip(&format!("write {path}")) {
            let _ = fs::write(path, data);
        }
    }

    pub fn append(&self, path: &str, line: &str) {
        if self.skip(&format!("append {path}: {line}")) {
            return;
        }
        if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{line}");
        }
    }

    /// Replace a data file atomically.
    pub fn replace(&self, path: &str, data: &str) {
        if self.skip(&format!("rewrite {path}")) {
            return;
        }
        let tmp = format!("{path}.tmp");
        if fs::write(&tmp, data).is_ok() {
            let _ = fs::rename(&tmp, path);
        }
    }

    pub fn trim_file(&self, path: &str, over: usize, keep: usize) {
        if sys::line_count(path) > over && !self.skip(&format!("trim {path}")) {
            keep_tail(path, keep);
        }
    }

    pub fn remove(&self, path: &str) {
        if Path::new(path).exists() && !self.skip(&format!("rm {path}")) {
            let _ = fs::remove_file(path);
        }
    }

    /// Absolute nice value. Returns false when it did not stick.
    pub fn renice(&self, pid: u32, value: i32) -> bool {
        if self.skip(&format!("renice {value} {pid}")) {
            return true;
        }
        // SAFETY: plain syscalls on a pid number.
        unsafe {
            libc::setpriority(libc::PRIO_PROCESS as _, pid as _, value);
            libc::getpriority(libc::PRIO_PROCESS as _, pid as _) == value
        }
    }
}

fn cmd(args: &[&str]) -> Command {
    let mut c = Command::new(args[0]);
    c.args(&args[1..]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    c
}

/// Read-only command, runs in dry mode too.
pub fn output(args: &[&str]) -> String {
    Command::new(args[0])
        .args(&args[1..])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default()
}

fn keep_tail(path: &str, keep: usize) {
    let s = sys::read(path);
    let lines: Vec<&str> = s.lines().collect();
    let out: String = lines[lines.len().saturating_sub(keep)..].iter().map(|l| format!("{l}\n")).collect();
    let tmp = format!("{path}.tmp");
    if fs::write(&tmp, out).is_ok() {
        let _ = fs::rename(&tmp, path);
    }
}

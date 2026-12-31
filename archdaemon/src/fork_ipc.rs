//! Fork-only RPCs served by `azenith.daemon`. Codes start far above upstream's
//! sequential range. The caller UID is already checked in `binder_ipc` before dispatch.

use std::fs;
use std::sync::Mutex;

pub const TX_FORK_BASE: rsbinder::TransactionCode = rsbinder::FIRST_CALL_TRANSACTION + 1000;
const TX_SET_TOGGLE: rsbinder::TransactionCode = TX_FORK_BASE;

const TOGGLE_FILE: &str = "/data/adb/.config/AZenith/fork_toggles";
const TOGGLE_KEYS: &[&str] = &[
    "ramd", "sysperf", "telemetry", "taskprofile", "debloat", "hdroff", "hapticoff",
    "screensaveroff", "blescanoff", "gearhead", "gmsbg", "gmsdeep",
];
static TOGGLE_LOCK: Mutex<()> = Mutex::new(());

pub fn handle(
    code: rsbinder::TransactionCode,
    reader: &mut rsbinder::Parcel,
    reply: &mut rsbinder::Parcel,
) -> rsbinder::Result<()> {
    match code {
        TX_SET_TOGGLE => {
            let key: String = reader.read()?;
            let value: String = reader.read()?;
            let ok = set_toggle(&key, &value);
            reply.write(&rsbinder::Status::ok())?;
            reply.write(&i32::from(ok))?;
            Ok(())
        }
        _ => Err(rsbinder::StatusCode::UnknownTransaction),
    }
}

fn set_toggle(key: &str, value: &str) -> bool {
    if !TOGGLE_KEYS.contains(&key) || (value != "0" && value != "1") {
        return false;
    }
    let _guard = TOGGLE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let prefix = format!("{key}=");
    let mut out: String = fs::read_to_string(TOGGLE_FILE)
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.starts_with(&prefix))
        .map(|l| format!("{l}\n"))
        .collect();
    out.push_str(&format!("{key}={value}\n"));
    let tmp = format!("{TOGGLE_FILE}.tmp");
    fs::write(&tmp, out).and_then(|()| fs::rename(&tmp, TOGGLE_FILE)).is_ok()
}

//! AirDrop, AirPlay and Sidecar share the Wi-Fi radio through an interface called awdl0. These
//! scripts switch it off in alternating blocks to prove whether it causes lag, or hold it off for a
//! while. Both always switch it back on, and neither installs anything.

fn check(signal: &str) -> Result<String, String> {
    if !signal.starts_with('/') || signal.chars().any(|c| c.is_control()) { return Err("Bad signal folder.".into()); }
    Ok(format!("'{}'", signal.replace('\'', "'\\''")))
}

/// On/off order for the trial: off-on, on-off, ... so a slow drift cancels out.
pub fn trial(tool: &str, pairs: u32, seconds: u32, signal: &str) -> Result<String, String> {
    let d = check(signal)?;
    let order: String = crate::proof::schedule(pairs.clamp(1, 20) as usize).iter().map(|c| if *c == 'A' { "up " } else { "down " }).collect();
    let secs = seconds.clamp(1, 30);
    Ok(format!(
        "(\n  trap '{tool} awdl0 up' EXIT\n  trap 'exit 1' HUP INT TERM\n  for s in {order}; do\n    i=0\n    while [ $i -lt {secs} ]; do\n\
         \x20     [ -e {d}/undo ] && exit 0\n      {tool} awdl0 $s\n      sleep 1\n      i=$((i+1))\n    done\n  done\n) </dev/null >/dev/null 2>&1 &\n"
    ))
}

/// Keep it off until time is up, the person stops it, or Halcyon itself is gone.
pub fn session(tool: &str, minutes: u32, pid: u32, signal: &str) -> Result<String, String> {
    let d = check(signal)?;
    let turns = minutes.clamp(1, 480) * 30;
    Ok(format!(
        "(\n  trap '{tool} awdl0 up' EXIT\n  trap 'exit 1' HUP INT TERM\n  i=0\n  while [ $i -lt {turns} ] && [ ! -e {d}/undo ] && kill -0 {pid} 2>/dev/null; do\n\
         \x20   {tool} awdl0 down\n    sleep 2\n    i=$((i+1))\n  done\n) </dev/null >/dev/null 2>&1 &\n"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf, process::Command, thread::sleep, time::Duration};
    fn lab(n: &str) -> (PathBuf, String) {
        let d = std::env::temp_dir().join(format!("halcyon-air-{n}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("tool"), "#!/bin/sh\necho $2 >> \"$(dirname \"$0\")/log\"\n").unwrap();
        Command::new("chmod").arg("+x").arg(d.join("tool")).status().unwrap();
        (d.clone(), d.join("tool").to_str().unwrap().into())
    }
    fn log(d: &PathBuf) -> Vec<String> { fs::read_to_string(d.join("log")).unwrap_or_default().lines().map(String::from).collect() }
    /// macOS may inspect a brand-new script for a moment before running it.
    fn until(d: &PathBuf, last: &str) -> bool {
        for _ in 0..80 { if log(d).last().is_some_and(|l| l == last) { return true; } sleep(Duration::from_millis(100)); }
        false
    }
    fn sh(s: String) { assert!(Command::new("/bin/sh").arg("-c").arg(s).status().unwrap().success()); }

    #[test]
    fn trial_alternates_and_ends_on() {
        let (d, t) = lab("trial");
        sh(trial(&t, 2, 1, d.to_str().unwrap()).unwrap());
        for _ in 0..120 { if log(&d).len() >= 5 { break; } sleep(Duration::from_millis(100)); }
        assert_eq!(log(&d), ["up", "down", "down", "up", "up"]);
        fs::remove_dir_all(d).unwrap();
    }
    #[test]
    fn session_ends_when_halcyon_dies_or_the_person_stops_it() {
        let (d, t) = lab("dies");
        let mut app = Command::new("sleep").arg("60").spawn().unwrap();
        sh(session(&t, 60, app.id(), d.to_str().unwrap()).unwrap());
        assert!(until(&d, "down"));
        app.kill().unwrap(); app.wait().unwrap();
        assert!(until(&d, "up"), "AirDrop must come back after a crash");
        fs::remove_dir_all(d).unwrap();
        let (d, t) = lab("stop");
        sh(session(&t, 60, std::process::id(), d.to_str().unwrap()).unwrap());
        assert!(until(&d, "down"));
        fs::write(d.join("undo"), "").unwrap();
        assert!(until(&d, "up"));
        fs::remove_dir_all(d).unwrap();
        assert!(trial("/t", 1, 1, "relative").is_err());
    }
}

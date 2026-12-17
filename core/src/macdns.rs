//! Switching this Mac's DNS with a dead-man's switch.
//!
//! One administrator prompt starts one small script. It applies the new servers and stays behind as
//! a guard: unless Halcyon says "keep" in time, it puts the old servers back. That works even if
//! Halcyon crashes or the new servers do not answer. The guard writes no files as root.
use std::net::IpAddr;

fn quote(s: &str) -> String { format!("'{}'", s.replace('\'', "'\\''")) }

fn servers(list: &[String]) -> Result<String, String> {
    if list.is_empty() { return Ok("Empty".into()); } // networksetup's word for "automatic"
    if list.len() > 6 { return Err("Too many servers.".into()); }
    list.iter()
        .map(|s| s.parse::<IpAddr>().map(|i| i.to_string()).map_err(|_| format!("“{s}” is not an IP address.")))
        .collect::<Result<Vec<_>, _>>()
        .map(|v| v.join(" "))
}

/// `signal` is a folder owned by the user; the files `keep` and `undo` inside it are the only input.
pub fn script(tool: &str, service: &str, before: &[String], after: &[String], signal: &str, seconds: u32) -> Result<String, String> {
    if service.is_empty() || service.starts_with('-') || service.chars().any(|c| c.is_control()) { return Err("Unknown network service.".into()); }
    if !signal.starts_with('/') || signal.chars().any(|c| c.is_control()) { return Err("Bad signal folder.".into()); }
    let (old, new) = (servers(before)?, servers(after)?);
    let (t, s, d) = (quote(tool), quote(service), quote(signal));
    let secs = seconds.clamp(2, 300);
    Ok(format!(
        "trap '' HUP\n\
         {t} -setdnsservers {s} {new} || {{ {t} -setdnsservers {s} {old}; exit 3; }}\n\
         (\n  i=0\n  while [ $i -lt {secs} ]; do\n    [ -e {d}/keep ] && exit 0\n    [ -e {d}/undo ] && break\n    sleep 1\n    i=$((i+1))\n  done\n\
         \x20 n=0\n  until {t} -setdnsservers {s} {old} || [ $n -ge 10 ]; do sleep 1; n=$((n+1)); done\n) </dev/null >/dev/null 2>&1 &\n"
    ))
}

/// Plain one-step change, for undoing something that was kept earlier.
pub fn plain(tool: &str, service: &str, to: &[String]) -> Result<String, String> {
    script(tool, service, &[], &[], "/x", 2)?;
    Ok(format!("{} -setdnsservers {} {}", quote(tool), quote(service), servers(to)?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf, process::Command, thread::sleep, time::Duration};

    /// A stand-in for networksetup that records the servers in a file.
    fn lab(name: &str, fail_on: &str) -> (PathBuf, String) {
        let d = std::env::temp_dir().join(format!("halcyon dns's {name} {}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("sig")).unwrap();
        let tool = d.join("tool");
        fs::write(&tool, format!("#!/bin/sh\n[ \"$1\" = -setdnsservers ] || exit 9\n[ \"$2\" = \"Wi-Fi's net\" ] || exit 8\nshift 2\necho \"$*\" >> \"$(dirname \"$0\")/log\"\n[ \"$*\" = \"{fail_on}\" ] && exit 1\necho \"$*\" > \"$(dirname \"$0\")/now\"\n")).unwrap();
        Command::new("chmod").arg("+x").arg(&tool).status().unwrap();
        (d.clone(), tool.to_str().unwrap().into())
    }
    fn go(d: &PathBuf, tool: &str, secs: u32) -> i32 {
        let s = script(tool, "Wi-Fi's net", &["192.168.0.1".into()], &["1.1.1.1".into(), "1.0.0.1".into()], d.join("sig").to_str().unwrap(), secs).unwrap();
        Command::new("/bin/sh").arg("-c").arg(s).status().unwrap().code().unwrap()
    }
    fn now(d: &PathBuf) -> String { fs::read_to_string(d.join("now")).unwrap_or_default().trim().into() }

    #[test]
    fn silence_means_undo() {
        let (d, t) = lab("silence", "-");
        assert_eq!(go(&d, &t, 2), 0);
        assert_eq!(now(&d), "1.1.1.1 1.0.0.1");
        sleep(Duration::from_millis(3500));
        assert_eq!(now(&d), "192.168.0.1", "the app never answered, so the old servers came back");
        fs::remove_dir_all(d).unwrap();
    }
    #[test]
    fn keep_and_undo_are_obeyed() {
        let (d, t) = lab("keep", "-");
        go(&d, &t, 3);
        fs::write(d.join("sig/keep"), "").unwrap();
        sleep(Duration::from_millis(4500));
        assert_eq!(now(&d), "1.1.1.1 1.0.0.1");
        fs::remove_dir_all(d).unwrap();
        let (d, t) = lab("undo", "-");
        go(&d, &t, 60);
        fs::write(d.join("sig/undo"), "").unwrap();
        sleep(Duration::from_millis(1800));
        assert_eq!(now(&d), "192.168.0.1");
        fs::remove_dir_all(d).unwrap();
    }
    #[test]
    fn a_failed_switch_restores_at_once() {
        let (d, t) = lab("fail", "1.1.1.1 1.0.0.1");
        assert_eq!(go(&d, &t, 30), 3);
        assert_eq!(now(&d), "192.168.0.1");
        fs::remove_dir_all(d).unwrap();
    }
    #[test]
    fn hostile_input_is_refused_or_quoted() {
        let ok = ["1.1.1.1".to_string()];
        for bad in ["1.1.1.1; rm -rf /", "$(id)", "example.com", ""] {
            assert!(script("/t", "Wi-Fi", &[], &[bad.into()], "/s", 9).is_err(), "{bad}");
        }
        for bad in ["", "-x", "a\nb"] { assert!(script("/t", bad, &[], &ok, "/s", 9).is_err()); }
        let s = script("/t", "a'; id; '", &[], &ok, "/s", 9).unwrap();
        assert!(s.contains(r"'a'\''; id; '\'''"));
        assert_eq!(plain("/t", "Wi-Fi", &[]).unwrap(), "'/t' -setdnsservers 'Wi-Fi' Empty");
    }
}

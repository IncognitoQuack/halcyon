//! The safe-change engine. One promise: whatever goes wrong, the device ends up with the settings
//! it started with, or with new settings that were checked and kept. Never anything in between.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub type Config = BTreeMap<String, String>;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum State {
    /// Backup saved. The device may or may not have been touched.
    Started,
    /// Measured and kept.
    Kept,
    /// Back to the original.
    Undone,
    /// Someone else changed the settings meanwhile. Halcyon leaves them alone.
    Conflict,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Change { pub id: i64, pub target: String, pub before: Config, pub after: Config, pub state: State }

#[derive(Debug, Clone, PartialEq)]
pub enum Fault { Device(String), Refused(String), Crash }

/// Anything Halcyon can configure: a router, or this Mac's own network settings.
pub trait Device {
    fn name(&self) -> String;
    /// Setting names this device really supports.
    fn can_change(&self) -> Vec<String>;
    fn read(&mut self) -> Result<Config, Fault>;
    fn write(&mut self, c: &Config) -> Result<(), Fault>;
    fn reachable(&mut self) -> bool;
    fn wait(&mut self);
}

pub trait Journal {
    fn begin(&mut self, target: &str, before: &Config, after: &Config) -> Result<i64, Fault>;
    fn finish(&mut self, id: i64, s: State) -> Result<(), Fault>;
    fn unfinished(&mut self) -> Result<Vec<Change>, Fault>;
}

const SECURITY_RANK: [&str; 5] = ["open", "wep", "wpa", "wpa2", "wpa3"];

/// Refuse a change before anything is touched.
pub fn policy(before: &Config, after: &Config, can: &[String]) -> Result<(), String> {
    if before == after { return Err("Nothing would change.".into()); }
    for k in before.keys().chain(after.keys()) {
        let (old, new) = (before.get(k), after.get(k));
        if old == new { continue; }
        if !can.contains(k) { return Err(format!("This device does not offer control of “{k}”.")); }
        let Some(new) = new else { return Err(format!("“{k}” would be removed.")); };
        if k == "security" {
            let rank = |s: &str| SECURITY_RANK.iter().position(|x| *x == s);
            match (old.and_then(|o| rank(o)), rank(new)) {
                (Some(a), Some(b)) if b >= a => {}
                _ => return Err("Halcyon never weakens security.".into()),
            }
        }
        // Losing the name or password would lock people out with no way to undo from here.
        if k == "ssid" || k == "password" { return Err("Halcyon does not change network names or passwords.".into()); }
    }
    Ok(())
}

const TRIES: usize = 5;

fn restore<D: Device + ?Sized>(d: &mut D, before: &Config) -> Result<(), Fault> {
    let mut last = Fault::Device("The device could not be reached.".into());
    for _ in 0..TRIES {
        match d.write(before).and_then(|_| d.read()) {
            Ok(c) if c == *before => return Ok(()),
            Ok(_) => last = Fault::Device("The device did not accept the old settings.".into()),
            Err(Fault::Crash) => return Err(Fault::Crash),
            Err(e) => last = e,
        }
        d.wait();
    }
    Err(last)
}

/// Back up, apply, check the device really took it, let `judge` measure, then keep or undo.
pub fn run<D: Device + ?Sized>(d: &mut D, j: &mut dyn Journal, edits: &Config, judge: &mut dyn FnMut(&mut D) -> bool) -> Result<State, Fault> {
    let before = d.read()?;
    let mut after = before.clone();
    after.extend(edits.clone());
    policy(&before, &after, &d.can_change()).map_err(Fault::Refused)?;
    let id = j.begin(&d.name(), &before, &after)?;

    let mut good = match d.write(&after) { Err(Fault::Crash) => return Err(Fault::Crash), r => r.is_ok() };
    if good {
        let mut up = false;
        for _ in 0..TRIES { if d.reachable() { up = true; break; } d.wait(); }
        // Never trust "OK" from a device: read it back.
        good = up && match d.read() { Err(Fault::Crash) => return Err(Fault::Crash), r => r.is_ok_and(|c| c == after) };
    }
    if good && judge(d) && d.reachable() {
        j.finish(id, State::Kept)?;
        return Ok(State::Kept);
    }
    restore(d, &before)?;
    j.finish(id, State::Undone)?;
    Ok(State::Undone)
}

/// Run at every launch: settle anything a crash, power cut or lost link left half done.
pub fn recover<D: Device + ?Sized>(d: &mut D, j: &mut dyn Journal) -> Result<Vec<State>, Fault> {
    let mut out = vec![];
    let name = d.name();
    for c in j.unfinished()?.into_iter().filter(|c| c.target == name) {
        let now = d.read()?;
        // Each setting must be an old or new value we know. Otherwise a person has been here since.
        let ours = now.len() == c.before.len().max(c.after.len())
            && now.iter().all(|(k, v)| c.before.get(k) == Some(v) || c.after.get(k) == Some(v));
        let s = if now == c.before {
            State::Undone
        } else if ours {
            restore(d, &c.before)?;
            State::Undone
        } else {
            State::Conflict
        };
        j.finish(c.id, s)?;
        out.push(s);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::rc::Rc;

    /// Counts every step the engine takes; the process "dies" at step `die_at`.
    #[derive(Clone)]
    struct Fuse { step: Rc<Cell<usize>>, die_at: usize }
    impl Fuse {
        fn new(die_at: usize) -> Self { Fuse { step: Rc::new(Cell::new(0)), die_at } }
        fn tick(&self) -> Result<(), Fault> {
            self.step.set(self.step.get() + 1);
            if self.step.get() == self.die_at { Err(Fault::Crash) } else { Ok(()) }
        }
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    enum Mishap { None, WriteFails, HalfWrite, SaysOkDoesNothing, DropsLink, DropsLinkForAWhile, RebootsAndForgets, FlakyRestore }

    struct Sim { cfg: Config, stored: Config, mishap: Mishap, writes: usize, offline: usize, fuse: Fuse }
    impl Sim {
        fn new(m: Mishap, fuse: Fuse) -> Self { let c = original(); Sim { cfg: c.clone(), stored: c, mishap: m, writes: 0, offline: 0, fuse } }
        fn down(&self) -> Result<(), Fault> { if self.offline > 0 { Err(Fault::Device("timeout".into())) } else { Ok(()) } }
    }
    impl Device for Sim {
        fn name(&self) -> String { "sim".into() }
        fn can_change(&self) -> Vec<String> { ["channel", "width", "security"].map(String::from).to_vec() }
        fn read(&mut self) -> Result<Config, Fault> { self.fuse.tick()?; self.down()?; Ok(self.cfg.clone()) }
        fn write(&mut self, c: &Config) -> Result<(), Fault> {
            self.fuse.tick()?;
            self.down()?;
            self.writes += 1;
            let first = self.writes == 1;
            match self.mishap {
                Mishap::WriteFails if first => return Err(Fault::Device("500".into())),
                Mishap::HalfWrite if first => { self.cfg.insert("channel".into(), c["channel"].clone()); return Err(Fault::Device("reset".into())); }
                Mishap::SaysOkDoesNothing if first => return Ok(()),
                Mishap::RebootsAndForgets if first => { self.cfg = self.stored.clone(); self.offline = 2; return Ok(()); }
                Mishap::DropsLink if first => self.offline = 7,
                Mishap::DropsLinkForAWhile if first => self.offline = 3,
                Mishap::FlakyRestore if self.writes == 2 || self.writes == 3 => return Err(Fault::Device("busy".into())),
                _ => {}
            }
            self.cfg = c.clone();
            // Dying here means the write landed but nobody heard back.
            self.fuse.tick()
        }
        fn reachable(&mut self) -> bool { self.offline == 0 }
        fn wait(&mut self) { self.offline = self.offline.saturating_sub(1); }
    }

    struct Log { rows: Vec<Change>, fuse: Fuse }
    impl Journal for Log {
        fn begin(&mut self, t: &str, b: &Config, a: &Config) -> Result<i64, Fault> {
            self.fuse.tick()?;
            let id = self.rows.len() as i64;
            self.rows.push(Change { id, target: t.into(), before: b.clone(), after: a.clone(), state: State::Started });
            self.fuse.tick()?;
            Ok(id)
        }
        fn finish(&mut self, id: i64, s: State) -> Result<(), Fault> { self.fuse.tick()?; self.rows[id as usize].state = s; self.fuse.tick() }
        fn unfinished(&mut self) -> Result<Vec<Change>, Fault> { Ok(self.rows.iter().filter(|r| r.state == State::Started).cloned().collect()) }
    }

    fn original() -> Config { [("channel", "149"), ("width", "80"), ("security", "wpa2"), ("ssid", "Home")].map(|(a, b)| (a.into(), b.into())).into() }
    fn edit() -> Config { [("channel", "36"), ("width", "40")].map(|(a, b)| (a.into(), b.into())).into() }
    fn wanted() -> Config { let mut c = original(); c.extend(edit()); c }

    #[test]
    fn every_fault_times_every_crash_point_is_safe() {
        let all = [Mishap::None, Mishap::WriteFails, Mishap::HalfWrite, Mishap::SaysOkDoesNothing, Mishap::DropsLink, Mishap::DropsLinkForAWhile, Mishap::RebootsAndForgets, Mishap::FlakyRestore];
        let mut cases = 0;
        for m in all { for verdict in [true, false] { for die_at in 0..40 {
            let fuse = Fuse::new(die_at);
            let mut d = Sim::new(m, fuse.clone());
            let mut j = Log { rows: vec![], fuse };
            let r = run(&mut d, &mut j, &edit(), &mut |_| verdict);
            // The Mac restarts Halcyon later, when the router is back.
            d.fuse = Fuse::new(usize::MAX);
            j.fuse = d.fuse.clone();
            d.offline = 0;
            recover(&mut d, &mut j).unwrap();
            let tag = format!("{m:?} verdict={verdict} die_at={die_at} -> {r:?}");
            assert!(j.rows.iter().all(|c| c.state != State::Started), "left unfinished: {tag}");
            let kept = j.rows.last().is_some_and(|c| c.state == State::Kept);
            assert_eq!(d.cfg, if kept { wanted() } else { original() }, "{tag}");
            assert!(!kept || verdict, "kept something that measured worse: {tag}");
            if r == Ok(State::Kept) { assert!(kept); }
            cases += 1;
        } } }
        assert_eq!(cases, 8 * 2 * 40);
    }

    #[test]
    fn a_persons_change_is_left_alone() {
        let quiet = Fuse::new(usize::MAX);
        let mut d = Sim::new(Mishap::None, quiet.clone());
        let mut j = Log { rows: vec![], fuse: quiet };
        j.begin("sim", &original(), &wanted()).unwrap();
        d.cfg.insert("channel".into(), "44".into());
        let theirs = d.cfg.clone();
        assert_eq!(recover(&mut d, &mut j).unwrap(), vec![State::Conflict]);
        assert_eq!(d.cfg, theirs);
    }

    #[test]
    fn policy_refuses_first() {
        let can: Vec<String> = ["channel", "security", "ssid"].map(String::from).to_vec();
        let with = |k: &str, v: &str| { let mut c = original(); c.insert(k.into(), v.into()); c };
        assert!(policy(&original(), &with("channel", "36"), &can).is_ok());
        assert!(policy(&original(), &with("security", "wpa3"), &can).is_ok());
        assert!(policy(&original(), &with("security", "wpa"), &can).is_err());
        assert!(policy(&original(), &with("security", "nonsense"), &can).is_err());
        assert!(policy(&original(), &with("ssid", "X"), &can).is_err());
        assert!(policy(&original(), &with("width", "40"), &can).is_err(), "not offered by this device");
        assert!(policy(&original(), &original(), &can).is_err());
        let mut gone = original(); gone.remove("channel");
        assert!(policy(&original(), &gone, &can).is_err());
    }
}

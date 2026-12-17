//! Local history in SQLite. Nothing here ever leaves the Mac.
use crate::change::{Change, Config, Fault, Journal, State};
use rusqlite::{params, Connection, OptionalExtension, Result};
use serde::{Deserialize, Serialize};

pub struct Store { db: Connection }

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Sample { pub t: i64, pub series: String, pub value: f64, #[serde(default = "one")] pub n: i64 }
fn one() -> i64 { 1 }

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Event { pub t: i64, pub kind: String, pub text: String }

pub const FINE_DAYS: i64 = 14;
pub const KEEP_DAYS: i64 = 400;

impl Store {
    pub fn open(path: &str) -> Result<Self> {
        let db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::from_secs(3))?;
        // WAL keeps minute-by-minute history cheap. Changes are flushed separately, see `begin`.
        db.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-512;
             CREATE TABLE IF NOT EXISTS sample(series TEXT NOT NULL, t INTEGER NOT NULL, value REAL NOT NULL, n INTEGER NOT NULL, PRIMARY KEY(series,t)) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS event(id INTEGER PRIMARY KEY, t INTEGER NOT NULL, kind TEXT NOT NULL, text TEXT NOT NULL);
             CREATE INDEX IF NOT EXISTS event_t ON event(t);
             CREATE TABLE IF NOT EXISTS change(id INTEGER PRIMARY KEY, t INTEGER NOT NULL, target TEXT NOT NULL, before TEXT NOT NULL, after TEXT NOT NULL, state TEXT NOT NULL, note TEXT NOT NULL DEFAULT '');
             CREATE TABLE IF NOT EXISTS doc(kind TEXT NOT NULL, id TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY(kind,id)) WITHOUT ROWID;
             PRAGMA user_version=1;",
        )?;
        Ok(Store { db })
    }

    pub fn add_samples(&mut self, s: &[Sample]) -> Result<()> {
        let tx = self.db.transaction()?;
        {
            let mut q = tx.prepare_cached("INSERT OR REPLACE INTO sample(series,t,value,n) VALUES(?,?,?,?)")?;
            for x in s.iter().filter(|x| x.value.is_finite() && x.n > 0) { q.execute(params![x.series, x.t, x.value, x.n])?; }
        }
        tx.commit()
    }

    /// At most `points` weighted averages between two times. Gaps stay gaps.
    pub fn samples(&self, series: &str, from: i64, to: i64, points: i64) -> Result<Vec<Sample>> {
        let step = ((to - from) / points.max(1)).max(1);
        let mut q = self.db.prepare_cached(
            "SELECT ?2 + ((t-?2)/?4)*?4 AS b, SUM(value*n)/SUM(n), SUM(n) FROM sample WHERE series=?1 AND t>=?2 AND t<?3 GROUP BY b ORDER BY b")?;
        let r = q.query_map(params![series, from, to, step], |r| Ok(Sample { t: r.get(0)?, series: series.into(), value: r.get(1)?, n: r.get(2)? }))?;
        r.collect()
    }

    /// Fold old minutes into hours and drop what is beyond keeping. Safe to run any number of times.
    pub fn tidy(&mut self, now: i64) -> Result<()> {
        let fine = (now - FINE_DAYS * 86400) / 3600 * 3600;
        let tx = self.db.transaction()?;
        tx.execute_batch("CREATE TEMP TABLE IF NOT EXISTS fold(series TEXT, t INTEGER, value REAL, n INTEGER); DELETE FROM fold;")?;
        tx.execute("INSERT INTO fold SELECT series, t/3600*3600, SUM(value*n)/SUM(n), SUM(n) FROM sample WHERE t<? GROUP BY series, t/3600", [fine])?;
        tx.execute("DELETE FROM sample WHERE t<?", [fine])?;
        tx.execute("INSERT INTO sample SELECT series,t,value,n FROM fold WHERE t>=?", [now - KEEP_DAYS * 86400])?;
        tx.execute("DELETE FROM event WHERE t<?", [now - KEEP_DAYS * 86400])?;
        tx.commit()
    }

    pub fn add_event(&self, e: &Event) -> Result<()> {
        self.db.execute("INSERT INTO event(t,kind,text) VALUES(?,?,?)", params![e.t, e.kind, e.text]).map(|_| ())
    }
    pub fn events(&self, from: i64, limit: i64) -> Result<Vec<Event>> {
        let mut q = self.db.prepare_cached("SELECT t,kind,text FROM event WHERE t>=? ORDER BY t DESC, id DESC LIMIT ?")?;
        let r = q.query_map([from, limit], |r| Ok(Event { t: r.get(0)?, kind: r.get(1)?, text: r.get(2)? }))?;
        r.collect()
    }

    pub fn put_doc(&self, kind: &str, id: &str, json: &str) -> Result<()> {
        self.db.execute("INSERT OR REPLACE INTO doc VALUES(?,?,?)", [kind, id, json]).map(|_| ())
    }
    pub fn delete_doc(&self, kind: &str, id: &str) -> Result<()> {
        self.db.execute("DELETE FROM doc WHERE kind=? AND id=?", [kind, id]).map(|_| ())
    }
    pub fn docs(&self, kind: &str) -> Result<Vec<(String, String)>> {
        let mut q = self.db.prepare_cached("SELECT id,json FROM doc WHERE kind=? ORDER BY id")?;
        let r = q.query_map([kind], |r| Ok((r.get(0)?, r.get(1)?)))?;
        r.collect()
    }

    pub fn begin_change(&mut self, t: i64, target: &str, before: &Config, after: &Config, note: &str) -> Result<i64> {
        // The backup must be on disk before anything is touched, even if the power fails next.
        self.db.execute_batch("PRAGMA synchronous=FULL;")?;
        let r = self.db.execute(
            "INSERT INTO change(t,target,before,after,state,note) VALUES(?,?,?,?,'started',?)",
            params![t, target, serde_json::to_string(before).unwrap(), serde_json::to_string(after).unwrap(), note]);
        self.db.execute_batch("PRAGMA synchronous=NORMAL;")?;
        r?;
        Ok(self.db.last_insert_rowid())
    }
    pub fn finish_change(&mut self, id: i64, s: State) -> Result<()> {
        let s = serde_json::to_value(s).unwrap();
        self.db.execute("UPDATE change SET state=? WHERE id=?", params![s.as_str(), id]).map(|_| ())
    }
    pub fn changes(&self, only_open: bool) -> Result<Vec<(i64, String, Change)>> {
        let mut q = self.db.prepare_cached("SELECT id,target,before,after,state,t,note FROM change WHERE (?1=0 OR state='started') ORDER BY id DESC LIMIT 200")?;
        let r = q.query_map([only_open as i64], |r| {
            let cfg = |i: usize| -> Result<Config> { Ok(serde_json::from_str(&r.get::<_, String>(i)?).unwrap_or_default()) };
            let state = serde_json::from_value(serde_json::Value::String(r.get(4)?)).unwrap_or(State::Started);
            Ok((r.get(5)?, r.get(6)?, Change { id: r.get(0)?, target: r.get(1)?, before: cfg(2)?, after: cfg(3)?, state }))
        })?;
        r.collect()
    }

    pub fn healthy(&self) -> bool {
        self.db.query_row("PRAGMA quick_check", [], |r| r.get::<_, String>(0)).optional().ok().flatten().as_deref() == Some("ok")
    }
    pub fn erase(&mut self) -> Result<()> {
        // Keep unfinished changes: they are the only way back for a half-done setting.
        self.db.execute_batch("DELETE FROM sample; DELETE FROM event; DELETE FROM doc; DELETE FROM change WHERE state<>'started'; VACUUM;")
    }
}

impl Journal for Store {
    fn begin(&mut self, target: &str, before: &Config, after: &Config) -> std::result::Result<i64, Fault> {
        let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
        self.begin_change(t, target, before, after, "").map_err(|e| Fault::Device(e.to_string()))
    }
    fn finish(&mut self, id: i64, s: State) -> std::result::Result<(), Fault> { self.finish_change(id, s).map_err(|e| Fault::Device(e.to_string())) }
    fn unfinished(&mut self) -> std::result::Result<Vec<Change>, Fault> {
        Ok(self.changes(true).map_err(|e| Fault::Device(e.to_string()))?.into_iter().map(|c| c.2).collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn s(t: i64, v: f64) -> Sample { Sample { t, series: "x".into(), value: v, n: 1 } }

    #[test]
    fn folding_keeps_averages_and_is_repeatable() {
        let mut st = Store::open(":memory:").unwrap();
        let now = 100 * 86400;
        let old: Vec<Sample> = (0..120).map(|i| s(50 * 86400 + i * 60, i as f64)).collect();
        st.add_samples(&old).unwrap();
        st.add_samples(&[s(now - 60, 7.0), s(now - 30, f64::NAN)]).unwrap();
        for _ in 0..3 { st.tidy(now).unwrap(); }
        let h = st.samples("x", 50 * 86400, 50 * 86400 + 7200, 2).unwrap();
        assert_eq!(h.iter().map(|x| (x.value, x.n)).collect::<Vec<_>>(), vec![(29.5, 60), (89.5, 60)]);
        assert_eq!(st.samples("x", now - 3600, now, 1).unwrap()[0].value, 7.0);
        st.tidy(now + 400 * 86400).unwrap();
        assert!(st.samples("x", 0, now - 86400, 10).unwrap().is_empty());
    }

    #[test]
    fn changes_survive_a_restart() {
        let p = std::env::temp_dir().join(format!("halcyon-{}.db", std::process::id()));
        let p = p.to_str().unwrap();
        let a: Config = [("dns".to_string(), "auto".to_string())].into();
        let b: Config = [("dns".to_string(), "1.1.1.1".to_string())].into();
        { Store::open(p).unwrap().begin_change(5, "mac", &a, &b, "n").unwrap(); }
        let mut st = Store::open(p).unwrap();
        let open = st.changes(true).unwrap();
        assert_eq!((open.len(), &open[0].2.before), (1, &a));
        st.erase().unwrap();
        assert_eq!(st.changes(true).unwrap().len(), 1, "erasing history keeps the way back");
        st.finish_change(open[0].2.id, State::Undone).unwrap();
        assert!(st.changes(true).unwrap().is_empty() && st.healthy());
        for x in ["", "-wal", "-shm"] { let _ = std::fs::remove_file(format!("{p}{x}")); }
    }
}

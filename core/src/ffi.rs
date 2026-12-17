//! The bridge to native apps: one call, JSON in, JSON out. Every reply is `{"ok":…}` or `{"error":…}`.
use crate::{airdrop, change, channels, diagnose, macdns, net, proof, stats, store, stutter, survey, vendor};
use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::net::IpAddr;
use std::sync::{atomic::Ordering, Mutex, MutexGuard};
use std::time::Duration;

static STORE: Mutex<Option<store::Store>> = Mutex::new(None);

type R = Result<Value, String>;
fn text(e: impl ToString) -> String { e.to_string() }
fn get<T: DeserializeOwned>(v: &Value) -> Result<T, String> { T::deserialize(v).map_err(text) }
fn field<T: DeserializeOwned>(v: &Value, k: &str) -> Result<T, String> { T::deserialize(v.get(k).unwrap_or(&Value::Null)).map_err(|e| format!("{k}: {e}")) }
fn ms(v: &Value, k: &str, d: u64) -> Duration { Duration::from_millis(v.get(k).and_then(Value::as_u64).unwrap_or(d).min(10_000)) }
fn lock() -> MutexGuard<'static, Option<store::Store>> { STORE.lock().unwrap_or_else(|p| p.into_inner()) }
fn db<T>(f: impl FnOnce(&mut store::Store) -> rusqlite::Result<T>) -> Result<T, String> {
    f(lock().as_mut().ok_or("The history file is not open.")?).map_err(text)
}

pub fn call(method: &str, a: &Value) -> R {
    Ok(match method {
        // Network. None of these hold the store lock, so a slow probe never blocks the app.
        "probe" => json!(net::probe(&field::<Vec<net::Target>>(a, "targets")?, ms(a, "timeout_ms", 1000)).map_err(text)?),
        "tcp" => json!(net::tcp(field::<IpAddr>(a, "ip")?, field(a, "port")?, ms(a, "timeout_ms", 1000))),
        "burst" => json!(net::burst(&field(a, "target")?, field(a, "count")?, ms(a, "interval_ms", 100), ms(a, "timeout_ms", 1000)).map_err(text)?),
        "burst_live" => json!(net::live()),
        "resolve" => json!(net::resolve(field::<IpAddr>(a, "server")?, 53, &field::<String>(a, "name")?, ms(a, "timeout_ms", 1500))),
        "lookup" => json!(match a.get("name").and_then(Value::as_str) { Some(n) => net::system_lookup(n, ms(a, "timeout_ms", 2000)), None => net::fresh_lookup(ms(a, "timeout_ms", 2000)) }),
        "dns_honesty" => json!(net::dns_honesty(field::<IpAddr>(a, "server")?, 53, ms(a, "timeout_ms", 1500))),
        "sweep" => json!(net::sweep(field(a, "ip")?, field(a, "prefix")?, 120).map_err(text)?),
        "usage" => json!({ "bytes": net::BYTES.load(Ordering::Relaxed), "packets": net::PACKETS.load(Ordering::Relaxed) }),

        // Thinking.
        "latency" => json!(stats::latency(&field::<Vec<Option<f64>>>(a, "samples")?)),
        "plan" => json!(channels::plan(&field::<Vec<channels::Network>>(a, "networks")?, field(a, "band")?, field(a, "current")?, &field::<String>(a, "country")?, field(a, "allow_dfs")?, field(a, "calm")?)),
        "diagnose" => json!(diagnose::diagnose(&get(a)?)),
        "schedule" => json!(proof::schedule(field::<usize>(a, "pairs")?.min(100))),
        "judge" => json!(proof::judge(&field::<Vec<f64>>(a, "old")?, &field::<Vec<f64>>(a, "new")?, field(a, "threshold")?, field(a, "lower_is_better")?)),
        "stutter" => json!(stutter::analyse(&field::<Vec<Option<f64>>>(a, "samples")?, field(a, "interval_s")?, &field::<Vec<f64>>(a, "airdrop")?)),
        "survey" => json!(survey::map(&field::<Vec<survey::Point>>(a, "points")?, field(a, "aspect")?, field(a, "nx")?, field(a, "reach")?)),
        "vendors" => json!(vendor::lookup(&std::fs::read_to_string(field::<String>(a, "path")?).map_err(text)?, &field::<Vec<String>>(a, "macs")?)),
        "dns_script" => json!(macdns::script("/usr/sbin/networksetup", &field::<String>(a, "service")?, &field::<Vec<String>>(a, "before")?, &field::<Vec<String>>(a, "after")?, &field::<String>(a, "signal")?, field(a, "seconds")?)?),
        "airdrop_trial" => json!(airdrop::trial("/sbin/ifconfig", field(a, "pairs")?, field(a, "seconds")?, &field::<String>(a, "signal")?)?),
        "airdrop_session" => json!(airdrop::session("/sbin/ifconfig", field(a, "minutes")?, field(a, "pid")?, &field::<String>(a, "signal")?)?),
        "dns_plain" => json!(macdns::plain("/usr/sbin/networksetup", &field::<String>(a, "service")?, &field::<Vec<String>>(a, "to")?)?),

        // Remembering.
        "open" => { let s = store::Store::open(&field::<String>(a, "path")?).map_err(text)?; let h = s.healthy(); *lock() = Some(s); json!(h) }
        "samples_add" => { let s: Vec<store::Sample> = field(a, "samples")?; db(|d| d.add_samples(&s))?; Value::Null }
        "samples" => { let (s, f, t, p): (String, i64, i64, i64) = (field(a, "series")?, field(a, "from")?, field(a, "to")?, field(a, "points")?); json!(db(|d| d.samples(&s, f, t, p))?) }
        "tidy" => { let n: i64 = field(a, "now")?; db(|d| d.tidy(n))?; Value::Null }
        "event_add" => { let e: store::Event = get(a)?; db(|d| d.add_event(&e))?; Value::Null }
        "events" => { let (f, l): (i64, i64) = (field(a, "from")?, field(a, "limit")?); json!(db(|d| d.events(f, l))?) }
        "doc_put" => { let (k, i, j): (String, String, Value) = (field(a, "kind")?, field(a, "id")?, field(a, "json")?); db(|d| d.put_doc(&k, &i, &j.to_string()))?; Value::Null }
        "doc_delete" => { let (k, i): (String, String) = (field(a, "kind")?, field(a, "id")?); db(|d| d.delete_doc(&k, &i))?; Value::Null }
        "docs" => { let k: String = field(a, "kind")?; Value::Array(db(|d| d.docs(&k))?.iter().filter_map(|x| serde_json::from_str(&x.1).ok()).collect()) }
        "change_begin" => {
            let (t, g, b, n): (i64, String, change::Config, change::Config) = (field(a, "t")?, field(a, "target")?, field(a, "before")?, field(a, "after")?);
            let note: String = field(a, "note")?;
            change::policy(&b, &n, &b.keys().chain(n.keys()).cloned().collect::<Vec<_>>())?;
            json!(db(|d| d.begin_change(t, &g, &b, &n, &note))?)
        }
        "change_finish" => { let (i, s): (i64, change::State) = (field(a, "id")?, field(a, "state")?); db(|d| d.finish_change(i, s))?; Value::Null }
        "changes" => { let o: bool = field(a, "open")?; json!(db(|d| d.changes(o))?.iter().map(|(t, note, c)| json!({ "t": t, "note": note, "id": c.id, "target": c.target, "before": c.before, "after": c.after, "state": c.state })).collect::<Vec<_>>()) }
        "erase" => { db(|d| d.erase())?; Value::Null }
        _ => return Err(format!("unknown method {method}")),
    })
}

fn guarded(method: &str, args: &str) -> String {
    let r = std::panic::catch_unwind(|| serde_json::from_str::<Value>(args).map_err(text).and_then(|a| call(method, &a)));
    match r {
        Ok(Ok(v)) => json!({ "ok": v }),
        Ok(Err(e)) => json!({ "error": e }),
        Err(_) => json!({ "error": format!("internal fault in {method}") }),
    }.to_string()
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings. Free the result with `halcyon_free`.
#[no_mangle]
pub unsafe extern "C" fn halcyon_call(method: *const c_char, args: *const c_char) -> *mut c_char {
    let s = |p: *const c_char| if p.is_null() { "" } else { unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("") };
    // JSON escapes NUL, so this cannot fail.
    CString::new(guarded(s(method), s(args))).unwrap_or_default().into_raw()
}

/// # Safety
/// `p` must come from `halcyon_call` and be freed once.
#[no_mangle]
pub unsafe extern "C" fn halcyon_free(p: *mut c_char) { if !p.is_null() { drop(unsafe { CString::from_raw(p) }); } }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bad_calls_are_errors_not_crashes() {
        let mut r = stats::Rng::new(1);
        let methods = ["probe", "burst", "latency", "plan", "diagnose", "judge", "stutter", "survey", "vendors", "dns_script", "open", "samples", "schedule", "nope", ""];
        let bodies = ["", "{}", "[]", "null", "{\"samples\":[null,1e999]}", "{\"samples\":\"x\"}", "{\"points\":[],\"aspect\":0,\"nx\":0,\"reach\":0}", "{\"old\":[],\"new\":[1],\"threshold\":-1,\"lower_is_better\":true}", "{\"samples\":[1,null],\"interval_s\":0,\"airdrop\":[1]}"];
        for _ in 0..2000 {
            let out = guarded(methods[r.below(methods.len())], bodies[r.below(bodies.len())]);
            assert!(!out.contains("internal fault"), "{out}");
            assert!(serde_json::from_str::<Value>(&out).unwrap().is_object());
        }
    }
    #[test]
    fn survey_and_store_through_the_bridge() {
        let v = call("survey", &json!({ "points": [{ "x": 0.5, "y": 0.5, "rssi": -50 }], "aspect": 1.0, "nx": 10, "reach": 0.3 })).unwrap();
        assert_eq!(v["values"].as_array().unwrap().len(), 100);
        call("open", &json!({ "path": ":memory:" })).unwrap();
        let c = json!({ "t": 1, "target": "mac", "before": { "dns": "" }, "after": { "dns": "1.1.1.1" }, "note": "" });
        let id = call("change_begin", &c).unwrap();
        assert_eq!(call("changes", &json!({ "open": true })).unwrap().as_array().unwrap().len(), 1);
        call("change_finish", &json!({ "id": id, "state": "kept" })).unwrap();
        assert_eq!(call("changes", &json!({ "open": true })).unwrap(), json!([]));
    }
}

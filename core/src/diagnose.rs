//! Names the weak link, and scores the connection, from measurements only.
use crate::stats::Latency;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Evidence {
    pub wifi_on: bool,
    pub connected: bool,
    pub wired: bool,
    pub vpn: bool,
    pub captive: bool,
    /// macOS refused local network access, so silence from the router means nothing.
    pub local_blocked: bool,
    /// This Mac is moving a lot of data right now.
    pub busy: bool,
    pub rssi: Option<f64>,
    pub noise: Option<f64>,
    pub crowding: Option<f64>,
    pub router: Option<Latency>,
    pub provider: Option<Latency>,
    pub internet: Option<Latency>,
    pub dns: Option<Latency>,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Health { Good, Fair, Bad, Unknown }

#[derive(Debug, Clone, Serialize)]
pub struct Finding {
    pub id: &'static str,
    pub title: String,
    pub advice: String,
    pub evidence: Vec<String>,
    /// "high", "medium" or "low"
    pub confidence: &'static str,
}

#[derive(Debug, Clone, Serialize)]
pub struct Deduction { pub reason: String, pub points: f64 }

#[derive(Debug, Clone, Serialize)]
pub struct Diagnosis {
    pub headline: String,
    pub detail: String,
    pub score: Option<u32>,
    pub deductions: Vec<Deduction>,
    pub findings: Vec<Finding>,
    pub wifi: Health,
    pub provider: Health,
    pub internet: Health,
    pub names: Health,
}

pub const MIN_SAMPLES: u64 = 6;

fn ready(l: &Option<Latency>) -> Option<&Latency> {
    l.as_ref().filter(|l| l.sent >= MIN_SAMPLES)
}

/// Loss we can be confident about: at least three lost, and the interval excludes 2%.
fn real_loss(l: &Latency) -> bool {
    l.sent - l.received >= 3 && l.loss_low >= 0.02
}

/// Jitter has its own limits. Calls start to break up near 30 ms of it, however low the delay is.
fn grade(l: &Latency, fair: f64, bad: f64) -> Health {
    let m = match l.median { Some(m) => m, None => return Health::Bad };
    let j = l.jitter.unwrap_or(0.0);
    if l.loss >= 0.5 || (real_loss(l) && l.loss > 0.05) || m > bad || j > bad.min(80.0) {
        Health::Bad
    } else if real_loss(l) || m > fair || j > fair.min(30.0) {
        Health::Fair
    } else {
        Health::Good
    }
}

/// These are names nobody has cached, so the service must go and ask. 40 to 210 ms with a wide spread
/// is ordinary (25 such lookups on a healthy line, median 98). Spread is therefore not held against it.
fn grade_names(l: &Latency) -> Health {
    match l.median {
        None => Health::Bad,
        Some(m) if l.loss >= 0.5 || m > 500.0 => Health::Bad,
        Some(m) if real_loss(l) || m > 220.0 => Health::Fair,
        _ => Health::Good,
    }
}

fn describe(l: &Latency) -> String {
    match l.median {
        Some(m) => format!("{:.0} ms typical, {:.0} ms jitter, {} of {} lost", m, l.jitter.unwrap_or(0.0), l.sent - l.received, l.sent),
        None => format!("no reply to {} probes", l.sent),
    }
}

fn ramp(x: f64, from: f64, to: f64, max: f64) -> f64 {
    ((x - from) / (to - from)).clamp(0.0, 1.0) * max
}

pub fn diagnose(e: &Evidence) -> Diagnosis {
    let mut d = Diagnosis {
        headline: String::new(), detail: String::new(), score: None, deductions: vec![], findings: vec![],
        wifi: Health::Unknown, provider: Health::Unknown, internet: Health::Unknown, names: Health::Unknown,
    };
    if !e.wired && !e.wifi_on {
        d.headline = "Wi-Fi is off.".into();
        d.detail = "Turn it on from the menu bar and Halcyon will start measuring.".into();
        return d;
    }
    if !e.wired && !e.connected {
        d.headline = "Not connected to a network.".into();
        d.detail = "Join a network and Halcyon will start measuring.".into();
        return d;
    }
    let net = ready(&e.internet);
    let net_alive = net.is_some_and(|l| l.received > 0);
    // A router that never answers pings while the internet works is simply quiet, not broken.
    let router = ready(&e.router).filter(|l| !e.local_blocked && !(l.received == 0 && net_alive));
    let provider = ready(&e.provider).filter(|l| l.received > 0);
    let dns = ready(&e.dns);
    if net.is_none() && router.is_none() {
        d.headline = "Getting a first reading.".into();
        d.detail = "This takes about half a minute.".into();
        return d;
    }

    if let Some(n) = net { d.internet = grade(n, 80.0, 200.0); }
    // Everything sent to the internet crosses the Wi-Fi first. So if the router looks slower or
    // more lossy than the whole path through it, it is only answering pings lazily.
    let lazy = match (router, net) {
        (Some(r), Some(n)) if n.received > 0 => {
            let slower = match (r.median, n.median) { (Some(a), Some(b)) => a > b * 1.2 + 3.0, _ => true };
            let shakier = r.jitter.unwrap_or(0.0) > n.jitter.unwrap_or(0.0) * 1.5 + 5.0;
            slower || shakier || (real_loss(r) && !real_loss(n))
        }
        _ => false,
    };
    let router = router.filter(|_| !lazy);
    if let Some(r) = router {
        d.wifi = grade(r, 20.0, 60.0);
    } else if lazy && d.internet == Health::Good {
        d.wifi = Health::Good;
    }
    if let Some(p) = provider {
        d.provider = grade(p, 60.0, 150.0);
        // Hops often answer pings lazily. If everything beyond is fine, the hop is fine.
        if d.internet == Health::Good { d.provider = Health::Good; }
    } else if d.internet == Health::Good {
        d.provider = Health::Good;
    }
    if let Some(l) = dns { d.names = grade_names(l); }

    let weak = e.rssi.filter(|_| !e.wired).filter(|r| *r < -70.0);
    let crowded = e.crowding.filter(|c| *c >= 2.5);
    let wifi_bad = matches!(d.wifi, Health::Fair | Health::Bad);
    let net_bad = matches!(d.internet, Health::Fair | Health::Bad);

    if e.captive {
        d.findings.push(Finding { id: "captive", title: "This network wants you to sign in".into(), advice: "Open a browser and complete the sign-in page.".into(), evidence: vec!["Apple's connection check was redirected".into()], confidence: "high" });
    }
    if wifi_bad {
        let r = router.unwrap();
        let mut ev = vec![format!("Router replies: {}", describe(r))];
        if let Some(s) = e.rssi.filter(|_| !e.wired) { ev.push(format!("Signal {s:.0} dBm")); }
        if e.busy {
            d.findings.push(Finding { id: "busy", title: "This Mac is using the connection heavily".into(), advice: "Wait for the transfer to finish, then look again.".into(), evidence: ev, confidence: "medium" });
        } else if weak.is_some() {
            d.findings.push(Finding { id: "weak_signal", title: "The signal is weak where you are".into(), advice: "Move closer to the router, or move the router into the open. The Room Map shows where signal drops.".into(), evidence: ev, confidence: "high" });
        } else if let Some(c) = crowded {
            ev.push(format!("About {c:.1} strong neighbours share your channel"));
            d.findings.push(Finding { id: "crowded", title: "Your channel is crowded".into(), advice: "See Channels for a quieter one.".into(), evidence: ev, confidence: "medium" });
        } else {
            d.findings.push(Finding { id: "local_unknown", title: "Something is slowing the link to your router".into(), advice: "Signal and neighbours look fine, so the cause is not clear yet. Run the Stutter Test to look for a pattern.".into(), evidence: ev, confidence: "low" });
        }
    }
    if net_bad && !wifi_bad && !e.captive {
        let n = net.unwrap();
        let mut ev = vec![format!("Internet: {}", describe(n))];
        if let Some(r) = router { ev.insert(0, format!("Router: {}", describe(r))); }
        let dead = n.received == 0;
        if e.busy && !dead {
            d.findings.push(Finding { id: "busy", title: "This Mac is using the connection heavily".into(), advice: "Wait for the transfer to finish, then look again.".into(), evidence: ev, confidence: "medium" });
        } else if router.is_some() {
            d.findings.push(Finding {
                id: "provider",
                title: if dead { "Your Wi-Fi is fine. The internet connection is down.".into() } else { "Your Wi-Fi is fine. The slowdown is past your router.".into() },
                advice: "Changing Wi-Fi settings will not help. Restart the modem once; if it stays like this, send your provider the report from History.".into(),
                evidence: ev, confidence: if e.vpn { "low" } else { "high" },
            });
        } else {
            d.findings.push(Finding {
                id: "unlocated", title: if dead { "The internet is not answering".into() } else { "The connection is slow, but the cause is not located".into() },
                advice: if e.local_blocked { "Allow Local Network access in System Settings so Halcyon can tell Wi-Fi and provider faults apart.".into() } else { "Your router does not answer probes, so Halcyon cannot tell which side is at fault.".into() },
                evidence: ev, confidence: "low",
            });
        }
    }
    if matches!(d.names, Health::Fair | Health::Bad) && !net_bad && !wifi_bad {
        d.findings.push(Finding { id: "dns", title: "Looking up website names is slow".into(), advice: "Pages will hesitate before loading. DNS Lab can find a faster service.".into(), evidence: vec![format!("Name lookups: {}", describe(dns.unwrap()))], confidence: if dns.unwrap().received >= 10 { "high" } else { "medium" } });
    }
    if let (Some(s), false) = (weak, wifi_bad) {
        d.findings.push(Finding { id: "weak_signal_ok", title: "Signal is weak, but holding".into(), advice: "Fine for now. Calls and large downloads may suffer.".into(), evidence: vec![format!("Signal {s:.0} dBm")], confidence: "medium" });
    }

    let mut cut = |reason: String, points: f64| if points >= 0.5 { d.deductions.push(Deduction { reason, points: points.round() }) };
    if let Some(n) = net {
        if let Some(m) = n.median { cut(format!("Internet delay {m:.0} ms"), ramp(m, 30.0, 200.0, 25.0)); }
        if let Some(j) = n.jitter { cut(format!("Jitter {j:.0} ms"), ramp(j, 5.0, 50.0, 20.0)); }
        if real_loss(n) || n.received == 0 { cut(format!("{:.0}% of probes lost", n.loss * 100.0), ramp(n.loss, 0.0, 0.1, 40.0)); }
    }
    if let Some(r) = router {
        if let Some(m) = r.median { cut(format!("Router delay {m:.0} ms"), ramp(m, 10.0, 80.0, 15.0)); }
        if let Some(j) = r.jitter { cut(format!("Wi-Fi jitter {j:.0} ms"), ramp(j, 8.0, 50.0, 10.0)); }
    }
    if let Some(s) = e.rssi.filter(|_| !e.wired) { cut(format!("Signal {s:.0} dBm"), ramp(-s, 62.0, 85.0, 20.0)); }
    if let Some(m) = dns.and_then(|l| l.median) { cut(format!("Name lookups {m:.0} ms"), ramp(m, 130.0, 500.0, 10.0)); }
    // The verdict and the number must never disagree.
    let so_far: f64 = d.deductions.iter().map(|x| x.points).sum();
    let legs = [d.wifi, d.internet, d.names];
    let least = if legs.contains(&Health::Bad) { 45.0 } else if legs.contains(&Health::Fair) { 15.0 } else { 0.0 };
    if so_far < least {
        d.deductions.push(Deduction { reason: format!("Part of the path is rated {}", if least > 20.0 { "poor" } else { "fair" }), points: least - so_far });
    }
    let total: f64 = d.deductions.iter().map(|x| x.points).sum();
    if let Some(n) = net {
        d.score = Some(if n.received == 0 { 0 } else { (100.0 - total).clamp(1.0, 100.0) as u32 });
    }

    if let Some(f) = d.findings.first() {
        d.headline = if f.title.ends_with('.') { f.title.clone() } else { format!("{}.", f.title) };
        d.detail = f.advice.clone();
    } else if net.is_some() {
        d.headline = "Your connection is calm.".into();
        let gone = net.map_or(0, |n| n.sent - n.received);
        let lost = match gone { 0 => ", and nothing is being lost".to_string(), 1 => ". One probe went missing, which is normal".into(), k => format!(". {k} probes went missing, too few to matter") };
        d.detail = match (router.and_then(|r| r.median), net.and_then(|n| n.median)) {
            (Some(r), Some(n)) => format!("The router answers in {r:.0} ms and the internet in {n:.0} ms{}.", lost),
            (None, Some(n)) => format!("The internet answers in {n:.0} ms{}.", lost),
            _ => String::new(),
        };
    } else {
        d.headline = "Your link to the router is fine.".into();
        d.detail = "Still waiting for readings from the internet.".into();
    }
    d
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stats::latency;

    fn run(ms: f64, jitter: f64, lost: usize) -> Option<Latency> {
        let v: Vec<Option<f64>> = (0..40).map(|i| if i < lost { None } else { Some(ms + if i % 2 == 0 { 0.0 } else { jitter }) }).collect();
        Some(latency(&v))
    }
    fn home() -> Evidence {
        Evidence { wifi_on: true, connected: true, rssi: Some(-52.0), router: run(4.0, 1.0, 0), provider: run(9.0, 1.0, 0), internet: run(15.0, 2.0, 0), dns: run(18.0, 2.0, 0), ..Default::default() }
    }
    fn first(e: &Evidence) -> &'static str { diagnose(e).findings.first().map_or("none", |f| f.id) }

    #[test]
    fn each_fault_is_blamed_on_the_right_thing() {
        assert_eq!(first(&home()), "none");
        assert_eq!(diagnose(&home()).score, Some(100));
        assert_eq!(first(&Evidence { internet: run(15.0, 2.0, 12), ..home() }), "provider");
        assert_eq!(first(&Evidence { internet: run(0.0, 0.0, 40), ..home() }), "provider");
        assert_eq!(first(&Evidence { rssi: Some(-79.0), router: run(70.0, 60.0, 4), internet: run(95.0, 70.0, 5), ..home() }), "weak_signal");
        assert_eq!(first(&Evidence { crowding: Some(4.0), router: run(30.0, 25.0, 0), internet: run(38.0, 26.0, 0), ..home() }), "crowded");
        assert_eq!(first(&Evidence { router: run(30.0, 25.0, 0), internet: run(38.0, 26.0, 0), ..home() }), "local_unknown");
        assert_eq!(first(&Evidence { dns: run(300.0, 5.0, 0), ..home() }), "dns");
        assert_eq!(first(&Evidence { busy: true, router: run(70.0, 30.0, 0), internet: run(120.0, 40.0, 0), ..home() }), "busy");
        assert_eq!(first(&Evidence { captive: true, internet: run(0.0, 0.0, 40), ..home() }), "captive");
    }

    #[test]
    fn silence_is_not_blame() {
        let quiet = Evidence { router: run(0.0, 0.0, 40), ..home() };
        assert_eq!(first(&quiet), "none", "a router that ignores pings is not broken");
        assert_eq!(diagnose(&quiet).wifi, Health::Unknown);
        let blocked = Evidence { local_blocked: true, router: run(0.0, 0.0, 40), internet: run(0.0, 0.0, 40), ..home() };
        assert_eq!(first(&blocked), "unlocated");
        assert_eq!(first(&Evidence { provider: run(300.0, 50.0, 20), ..home() }), "none", "a lazy hop is not a fault");
        assert_eq!(first(&Evidence { internet: run(15.0, 2.0, 1), ..home() }), "none", "one lost packet is not a trend");
    }

    #[test]
    fn jittery_internet_is_never_calm() {
        // Low delay, 40 ms of jitter: a call would stutter.
        let e = Evidence { router: run(6.0, 2.0, 0), internet: run(38.0, 40.0, 0), ..home() };
        let d = diagnose(&e);
        assert_ne!(d.headline, "Your connection is calm.");
        assert_eq!(d.findings[0].id, "provider");
        assert!(d.score.unwrap() <= 85);
    }

    #[test]
    fn ordinary_lookups_are_not_slow_names() {
        // Measured on a healthy line, in ms. This once produced "Looking up website names is slow".
        let real = [43.0, 212.0, 98.0, 58.0, 147.0, 101.0, 90.0, 118.0, 51.0, 106.0].map(Some);
        let e = Evidence { dns: Some(latency(&real)), ..home() };
        assert_eq!(first(&e), "none");
        assert!(diagnose(&e).score.unwrap() >= 95);
    }

    #[test]
    fn a_lazy_router_is_not_bad_wifi() {
        // Seen on a real home router: 3 of 11 pings to the router ignored, none lost to the internet.
        let lossy = latency(&[Some(9.0), None, Some(10.0), None, Some(9.0), None, Some(11.0), Some(9.0), Some(10.0), Some(9.0), Some(9.0)]);
        let e = Evidence { router: Some(lossy), ..home() };
        assert_eq!(first(&e), "none");
        assert_eq!(diagnose(&e).wifi, Health::Good);
        assert_eq!(first(&Evidence { router: run(60.0, 40.0, 0), ..home() }), "none", "slower than the path through it");
        // Real Wi-Fi loss shows on both.
        assert_eq!(first(&Evidence { router: run(20.0, 30.0, 8), internet: run(28.0, 32.0, 9), ..home() }), "local_unknown");
    }

    #[test]
    fn a_problem_always_costs_points() {
        for r in [run(21.0, 5.0, 0), run(30.0, 25.0, 0), run(15.0, 21.0, 0), run(20.0, 5.0, 5)] {
            let e = Evidence { internet: Some(Latency { median: r.as_ref().unwrap().median.map(|m| m + 8.0), ..r.clone().unwrap() }), router: r, ..home() };
            let d = diagnose(&e);
            assert!(d.findings.is_empty() || d.score.unwrap() < 95, "{:?} {:?}", d.headline, d.score);
        }
    }

    #[test]
    fn says_nothing_before_it_knows() {
        let d = diagnose(&Evidence { wifi_on: true, connected: true, ..Default::default() });
        assert!(d.score.is_none() && d.findings.is_empty());
        assert_eq!(diagnose(&Evidence::default()).headline, "Wi-Fi is off.");
        assert_eq!(diagnose(&Evidence { internet: run(0.0, 0.0, 40), ..home() }).score, Some(0));
    }
}

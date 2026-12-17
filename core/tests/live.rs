//! Needs a network. Run with: cargo test --test live -- --ignored --nocapture
use halcyon_core::net::*;
use std::{process::Command, time::Duration};

/// Our ping against the system's own, interleaved so both see the same conditions.
#[test]
#[ignore]
fn agrees_with_system_ping() {
    let t = Target { ip: "1.1.1.1".parse().unwrap(), ttl: None };
    let (mut ours, mut theirs) = (vec![], vec![]);
    for _ in 0..8 {
        ours.extend(burst(&t, 10, Duration::from_millis(100), Duration::from_secs(1)).unwrap().iter().filter_map(|r| r.ms));
        let o = Command::new("/sbin/ping").args(["-c", "10", "-i", "0.1", "1.1.1.1"]).output().unwrap();
        theirs.extend(String::from_utf8_lossy(&o.stdout).lines().filter_map(|l| l.split("time=").nth(1)?.split(' ').next()?.parse::<f64>().ok()));
    }
    let m = |v: &[f64]| halcyon_core::stats::median(v).unwrap();
    println!("halcyon {:.2} ms (n={}), ping {:.2} ms (n={})", m(&ours), ours.len(), m(&theirs), theirs.len());
    assert!((m(&ours) - m(&theirs)).abs() < 2.0);
}

#[test]
#[ignore]
fn path_and_dns() {
    let hop = |ttl| Target { ip: "1.1.1.1".parse().unwrap(), ttl: Some(ttl) };
    let r = probe(&[hop(1), hop(2), Target { ip: "1.1.1.1".parse().unwrap(), ttl: None }], Duration::from_secs(1)).unwrap();
    println!("router {:?} provider {:?} internet {:?}", r[0].ms, r[1].ms, r[2].ms);
    assert!(r[2].ms.is_some());
    let direct = resolve("1.1.1.1".parse().unwrap(), 53, "www.apple.com", Duration::from_secs(2));
    println!("direct dns: {direct:?}");
    assert_eq!(direct.rcode, Some(0));
    println!("{:?}", dns_honesty("1.1.1.1".parse().unwrap(), 53, Duration::from_secs(1)));
    for _ in 0..5 {
        let a = fresh_lookup(Duration::from_secs(2));
        println!("system, uncached: {:?} ms rcode {:?} {:?}", a.ms, a.rcode, a.error);
        assert_eq!(a.rcode, Some(3), "a made-up name must not exist");
    }
    assert!(!system_lookup("www.apple.com", Duration::from_secs(2)).addresses.is_empty());
}

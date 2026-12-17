//! Halcyon's decisions against the rules commonly used by other tools, on simulated homes where the
//! truth is known. The other rules are re-implemented here from their published behaviour.
use halcyon_core::{proof::*, stats::*};

/// "Switch to the resolver with the fastest median" versus a paired, interval-based decision.
#[test]
fn dns_choice() {
    let mut r = Rng::new(5);
    // Halcyon: 6 rounds to pick a challenger, then 14 fresh head-to-head rounds against the current one.
    let (heat, rounds, resolvers, homes) = (6, 20, 18, 1500);
    let (mut usual, mut ours) = ([0u32; 2], [0u32; 2]);
    for (case, gain) in [(0usize, 0.0), (1usize, 12.0)] {
        for _ in 0..homes {
            // Everyone is equally fast, except that in case 1 resolver 7 really is 12 ms faster.
            let mut t = vec![vec![0.0; rounds]; resolvers];
            for k in 0..rounds {
                let evening = 6.0 * r.unit();
                for (i, row) in t.iter_mut().enumerate() {
                    let slow = if r.unit() < 0.1 { 60.0 * r.unit() } else { 0.0 };
                    row[k] = 30.0 + evening + 8.0 * r.unit() + slow - if i == 7 { gain } else { 0.0 };
                }
            }
            let best = (1..resolvers).min_by(|a, b| median(&t[*a]).unwrap().total_cmp(&median(&t[*b]).unwrap())).unwrap();
            usual[case] += (median(&t[best]).unwrap() < median(&t[0]).unwrap()) as u32;
            let pick = (1..resolvers).min_by(|a, b| median(&t[*a][..heat]).unwrap().total_cmp(&median(&t[*b][..heat]).unwrap())).unwrap();
            ours[case] += (judge(&t[0][heat..], &t[pick][heat..], 3.0, true).verdict == Verdict::Better) as u32;
        }
    }
    let pct = |n: u32| 100.0 * n as f64 / homes as f64;
    println!("pointless DNS switches: usual rule {:.1}%, halcyon {:.1}%", pct(usual[0]), pct(ours[0]));
    println!("worthwhile switches found: usual rule {:.1}%, halcyon {:.1}%", pct(usual[1]), pct(ours[1]));
    // The interval is built to be wrong in one direction at most 2.5% of the time.
    assert!(pct(ours[0]) < 2.5 && pct(usual[0]) > 50.0);
    assert!(pct(ours[1]) > 80.0);
}

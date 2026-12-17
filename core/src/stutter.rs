//! Stutter Test: finds lag spikes in a fast run of pings and asks whether they keep a rhythm or
//! follow AirDrop's radio activity. Both questions are answered with permutation tests.
use crate::stats::{self, Rng};
use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct Stutter {
    pub latency: stats::Latency,
    pub threshold: f64,
    pub spikes: usize,
    pub spikes_per_minute: f64,
    pub period_s: Option<f64>,
    pub period_p: Option<f64>,
    pub airdrop_p: Option<f64>,
    pub airdrop_ratio: Option<f64>,
    pub headline: String,
    pub detail: String,
}

const ROUNDS: usize = 400;

/// How well events line up when the series is folded at `period` samples (0..1).
fn concentration(at: &[usize], period: f64) -> f64 {
    let (mut c, mut s) = (0.0, 0.0);
    for &i in at {
        let a = std::f64::consts::TAU * i as f64 / period;
        c += a.cos();
        s += a.sin();
    }
    (c * c + s * s).sqrt() / at.len() as f64
}

fn best_period(at: &[usize], n: usize) -> (f64, f64) {
    // Uniform in frequency, so long and short rhythms get an equal hearing.
    let (lo, hi) = (4.0 / n as f64, 0.25);
    let steps = n * 2;
    let period = |k: usize| 1.0 / (lo + (hi - lo) * k as f64 / steps as f64);
    let c: Vec<f64> = (0..=steps).map(|k| concentration(at, period(k))).collect();
    let top = c.iter().copied().fold(0.0, f64::max);
    // Every fraction of the true period lines up too. Take the longest, then climb to its peak.
    let mut k = c.iter().position(|x| *x >= 0.9 * top).unwrap_or(0);
    while k < steps && c[k + 1] > c[k] { k += 1; }
    (period(k), top)
}

pub fn analyse(samples: &[Option<f64>], interval_s: f64, airdrop: &[f64]) -> Stutter {
    let n = samples.len();
    let lat = stats::latency(samples);
    let got: Vec<f64> = samples.iter().flatten().copied().collect();
    let med = stats::median(&got).unwrap_or(0.0);
    let dev: Vec<f64> = got.iter().map(|x| (x - med).abs()).collect();
    let threshold = med + (6.0 * 1.4826 * stats::median(&dev).unwrap_or(0.0)).max(12.0);
    let hit: Vec<bool> = samples.iter().map(|s| s.map_or(true, |x| x > threshold)).collect();
    // A burst of slow replies is one stutter: count where each begins.
    let starts: Vec<usize> = (0..n).filter(|&i| hit[i] && (i == 0 || !hit[i - 1])).collect();
    let mut rng = Rng::new(11);

    let (mut period_s, mut period_p) = (None, None);
    if starts.len() >= 6 && n >= 60 {
        let (p, c) = best_period(&starts, n);
        let worse = (0..ROUNDS)
            .filter(|_| {
                let fake: Vec<usize> = (0..starts.len()).map(|_| rng.below(n)).collect();
                best_period(&fake, n).1 >= c
            })
            .count();
        let pv = (worse + 1) as f64 / (ROUNDS + 1) as f64;
        period_p = Some(pv);
        if pv < 0.01 { period_s = Some(p * interval_s); }
    }

    let (mut airdrop_p, mut airdrop_ratio) = (None, None);
    let total: f64 = airdrop.iter().sum();
    if airdrop.len() == n && total > 0.0 && starts.len() >= 4 {
        let near = |shift: usize| -> f64 {
            starts.iter().map(|&i| {
                let lo = i.saturating_sub(1);
                (lo..=(i + 1).min(n - 1)).map(|j| airdrop[(j + shift) % n]).fold(0.0, f64::max)
            }).sum::<f64>() / starts.len() as f64
        };
        let seen = near(0);
        // Sliding one series along the other keeps each one's own rhythm intact.
        let shifts: Vec<f64> = (0..ROUNDS).map(|_| near(3 + rng.below(n.saturating_sub(6).max(1)))).collect();
        airdrop_p = Some((shifts.iter().filter(|s| **s >= seen).count() + 1) as f64 / (ROUNDS + 1) as f64);
        airdrop_ratio = stats::mean(&shifts).filter(|m| *m > 0.0).map(|m| seen / m);
    }

    let minutes = n as f64 * interval_s / 60.0;
    let (headline, detail) = if lat.received == 0 {
        ("Your router did not answer.".into(), "Some routers ignore probes, and macOS blocks them without Local Network access. Nothing can be concluded.".into())
    } else if starts.len() < 3 {
        ("No stutter found.".into(), format!("{} replies, typically {:.0} ms. This link is steady enough for games and calls.", lat.received, med))
    } else if airdrop_p.is_some_and(|p| p < 0.01) && airdrop_ratio.is_some_and(|r| r > 1.5) {
        (format!("{} stutters, in step with AirDrop's radio.", starts.len()), "AirDrop, AirPlay and Sidecar borrow your Wi-Fi radio and pause the network. Set AirDrop to No One while you play, then test again to confirm.".into())
    } else if let Some(p) = period_s {
        (format!("{} stutters, one about every {:.1} seconds.", starts.len(), p), "A steady rhythm points to something on a timer, such as background network scans or a device that wakes regularly. Close apps that use location or scan for Wi-Fi and test again.".into())
    } else {
        (format!("{} stutters with no pattern.", starts.len()), "Irregular lag usually comes from interference or other people's traffic. Compare a spot closer to the router.".into())
    };
    Stutter { latency: lat, threshold, spikes: starts.len(), spikes_per_minute: if minutes > 0.0 { starts.len() as f64 / minutes } else { 0.0 }, period_s, period_p, airdrop_p, airdrop_ratio, headline, detail }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn base(r: &mut Rng, n: usize) -> Vec<Option<f64>> { (0..n).map(|_| Some(4.0 + 2.0 * r.unit())).collect() }

    #[test]
    fn finds_a_rhythm() {
        let mut r = Rng::new(1);
        let mut v = base(&mut r, 300);
        for i in (5..300).step_by(20) { v[i] = Some(80.0); }
        let s = analyse(&v, 0.1, &[]);
        assert_eq!(s.spikes, 15);
        // A harmonic would also line up, so accept the period itself only.
        assert!((s.period_s.unwrap() - 2.0).abs() < 0.05, "{:?}", s.period_s);
    }

    #[test]
    fn rarely_invents_a_rhythm_or_a_culprit() {
        let mut r = Rng::new(2);
        let (mut rhythm, mut air) = (0, 0);
        for _ in 0..60 {
            let mut v = base(&mut r, 300);
            for _ in 0..15 { let i = r.below(300); v[i] = Some(90.0); }
            let a: Vec<f64> = (0..300).map(|_| (r.unit() < 0.2) as u8 as f64 * 5.0).collect();
            let s = analyse(&v, 0.1, &a);
            rhythm += s.period_s.is_some() as u32;
            air += s.headline.contains("AirDrop") as u32;
        }
        assert!(rhythm <= 3 && air <= 3, "rhythm {rhythm} airdrop {air}");
    }

    #[test]
    fn links_airdrop_when_it_is_the_cause() {
        let mut r = Rng::new(4);
        let mut v = base(&mut r, 300);
        let mut a = vec![0.0; 300];
        for _ in 0..14 { let i = r.below(300); a[i] = 8.0; v[i] = Some(95.0); }
        assert!(analyse(&v, 0.1, &a).headline.contains("AirDrop"));
    }

    #[test]
    fn edges() {
        assert!(analyse(&[], 0.1, &[]).headline.contains("did not answer"));
        assert!(analyse(&vec![None; 50], 0.1, &[]).headline.contains("did not answer"));
        let mut r = Rng::new(5);
        assert_eq!(analyse(&base(&mut r, 300), 0.1, &[]).headline, "No stutter found.");
    }
}

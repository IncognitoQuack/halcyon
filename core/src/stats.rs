//! Robust statistics. Everything the UI shows as a comparison goes through here.
use serde::{Deserialize, Serialize};

fn sorted(v: &[f64]) -> Vec<f64> {
    let mut s: Vec<f64> = v.iter().copied().filter(|x| x.is_finite()).collect();
    s.sort_by(|a, b| a.total_cmp(b));
    s
}

/// Linear-interpolated quantile. `None` when there is no finite data.
pub fn quantile(v: &[f64], q: f64) -> Option<f64> {
    let s = sorted(v);
    if s.is_empty() {
        return None;
    }
    let pos = q.clamp(0.0, 1.0) * (s.len() - 1) as f64;
    let (lo, hi) = (pos.floor() as usize, pos.ceil() as usize);
    Some(s[lo] + (s[hi] - s[lo]) * (pos - lo as f64))
}

pub fn median(v: &[f64]) -> Option<f64> {
    quantile(v, 0.5)
}

pub fn mean(v: &[f64]) -> Option<f64> {
    let s = sorted(v);
    (!s.is_empty()).then(|| s.iter().sum::<f64>() / s.len() as f64)
}

/// 95% Wilson interval for a proportion. Stays sensible at 0 and 1, unlike the normal interval.
pub fn wilson(hits: u64, n: u64) -> (f64, f64) {
    if n == 0 {
        return (0.0, 1.0);
    }
    let (z, n) = (1.959_964_f64, n as f64);
    let p = (hits as f64 / n).min(1.0);
    let d = 1.0 + z * z / n;
    let c = p + z * z / (2.0 * n);
    let h = z * (p * (1.0 - p) / n + z * z / (4.0 * n * n)).sqrt();
    (((c - h) / d).max(0.0), ((c + h) / d).min(1.0))
}

/// Summary of a run of pings. `None` entries are lost packets.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Latency {
    pub sent: u64,
    pub received: u64,
    pub loss: f64,
    pub loss_low: f64,
    pub loss_high: f64,
    pub median: Option<f64>,
    pub p95: Option<f64>,
    pub min: Option<f64>,
    pub max: Option<f64>,
    /// Mean absolute change between consecutive replies, ms.
    pub jitter: Option<f64>,
}

pub fn latency(samples: &[Option<f64>]) -> Latency {
    let got: Vec<f64> = samples.iter().flatten().copied().collect();
    let sent = samples.len() as u64;
    let lost = sent - got.len() as u64;
    let (loss_low, loss_high) = wilson(lost, sent);
    // Only neighbouring replies count: a gap from a lost packet is not jitter.
    let deltas: Vec<f64> = samples
        .windows(2)
        .filter_map(|w| Some((w[1]? - w[0]?).abs()))
        .collect();
    Latency {
        sent,
        received: got.len() as u64,
        loss: if sent == 0 { 0.0 } else { lost as f64 / sent as f64 },
        loss_low,
        loss_high,
        median: median(&got),
        p95: quantile(&got, 0.95),
        min: quantile(&got, 0.0),
        max: quantile(&got, 1.0),
        jitter: mean(&deltas),
    }
}

/// Null distribution of the Wilcoxon signed-rank statistic, as probabilities.
fn signed_rank_pmf(n: usize) -> Vec<f64> {
    let mut pmf = vec![0.0; n * (n + 1) / 2 + 1];
    pmf[0] = 1.0;
    for r in 1..=n {
        for s in (0..pmf.len()).rev() {
            let up = if s >= r { pmf[s - r] } else { 0.0 };
            pmf[s] = 0.5 * (pmf[s] + up);
        }
    }
    pmf
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PairedEffect {
    pub pairs: usize,
    /// Hodges-Lehmann estimate of the typical paired difference.
    pub effect: f64,
    pub low: f64,
    pub high: f64,
    /// Actual coverage of the interval. Below 0.95 when there are too few pairs.
    pub coverage: f64,
}

/// Distribution-free interval for paired differences (Walsh averages + exact signed-rank).
pub fn paired_effect(diffs: &[f64]) -> Option<PairedEffect> {
    let d = sorted(diffs);
    let n = d.len();
    if n == 0 || n > 200 {
        return None;
    }
    let mut walsh = Vec::with_capacity(n * (n + 1) / 2);
    for i in 0..n {
        for j in i..n {
            walsh.push((d[i] + d[j]) / 2.0);
        }
    }
    walsh.sort_by(|a, b| a.total_cmp(b));
    let pmf = signed_rank_pmf(n);
    // Largest k with P(W < k) <= 2.5%; drop k averages from each end.
    let (mut k, mut cum) = (0usize, 0.0);
    while k < walsh.len() / 2 && cum + pmf[k] <= 0.025 {
        cum += pmf[k];
        k += 1;
    }
    // k == 0: not enough pairs for 95%; report the full range and its honest coverage.
    let (idx, tail) = if k == 0 { (0, pmf[0]) } else { (k - 1, cum) };
    Some(PairedEffect {
        pairs: n,
        effect: median(&walsh)?,
        low: walsh[idx],
        high: walsh[walsh.len() - 1 - idx],
        coverage: 1.0 - 2.0 * tail,
    })
}

/// Small deterministic generator for shuffles and permutation tests.
#[derive(Clone)]
pub struct Rng(u64);
impl Rng {
    pub fn new(seed: u64) -> Self {
        Rng(seed)
    }
    pub fn from_clock() -> Self {
        let t = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(1);
        Rng(t ^ ((std::process::id() as u64) << 32))
    }
    pub fn next(&mut self) -> u64 {
        // SplitMix64
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    pub fn unit(&mut self) -> f64 {
        (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }
    pub fn below(&mut self, n: usize) -> usize {
        ((self.unit() * n as f64) as usize).min(n.saturating_sub(1))
    }
    pub fn shuffle<T>(&mut self, v: &mut [T]) {
        for i in (1..v.len()).rev() {
            v.swap(i, self.below(i + 1));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quantiles_match_known_values() {
        let v = [4.0, 1.0, 3.0, 2.0];
        assert_eq!(median(&v), Some(2.5));
        assert_eq!(quantile(&v, 0.0), Some(1.0));
        assert_eq!(quantile(&v, 1.0), Some(4.0));
        assert_eq!(median(&[]), None);
        assert_eq!(median(&[f64::NAN, 5.0]), Some(5.0));
    }

    #[test]
    fn wilson_reference() {
        // Published example: 10 of 100 -> 0.0552 to 0.1744
        let (l, h) = wilson(10, 100);
        assert!((l - 0.05523).abs() < 1e-4 && (h - 0.17437).abs() < 1e-4, "{l} {h}");
        assert_eq!(wilson(0, 0), (0.0, 1.0));
        assert!(wilson(0, 20).1 > 0.1, "zero losses in 20 is not proof of zero loss");
    }

    #[test]
    fn loss_gap_is_not_jitter() {
        let l = latency(&[Some(10.0), None, Some(50.0), Some(52.0)]);
        assert_eq!((l.sent, l.received), (4, 3));
        assert_eq!(l.jitter, Some(2.0));
        let none = latency(&[None, None]);
        assert_eq!((none.loss, none.median, none.jitter), (1.0, None, None));
        assert_eq!(latency(&[]).loss, 0.0);
    }

    #[test]
    fn signed_rank_matches_brute_force() {
        for n in 1..=10usize {
            let pmf = signed_rank_pmf(n);
            let mut counts = vec![0u32; pmf.len()];
            for mask in 0..(1u32 << n) {
                counts[(0..n).filter(|i| mask >> i & 1 == 1).map(|i| i + 1).sum::<usize>()] += 1;
            }
            for (p, c) in pmf.iter().zip(&counts) {
                assert!((p - *c as f64 / (1u32 << n) as f64).abs() < 1e-12);
            }
        }
    }

    #[test]
    fn interval_covers_the_truth_at_its_stated_rate() {
        let mut r = Rng::new(7);
        for n in [6usize, 8, 12] {
            let (mut hit, trials, mut cov) = (0, 4000, 0.0);
            for _ in 0..trials {
                // Symmetric heavy-tailed noise around a true effect of 3
                let d: Vec<f64> = (0..n).map(|_| 3.0 + (std::f64::consts::PI * (r.unit() - 0.5)).tan()).collect();
                let e = paired_effect(&d).unwrap();
                cov = e.coverage;
                hit += (e.low <= 3.0 && 3.0 <= e.high) as u32;
            }
            let rate = hit as f64 / trials as f64;
            assert!(cov >= 0.95, "n={n} coverage {cov}");
            assert!((rate - cov).abs() < 0.012, "n={n} rate {rate} stated {cov}");
        }
        assert!(paired_effect(&[1.0, 2.0, 3.0]).unwrap().coverage < 0.95);
    }
}

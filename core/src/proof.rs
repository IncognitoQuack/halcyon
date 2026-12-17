//! Proof Mode. Old (A) and new (B) are measured in alternating blocks, because home networks drift.
use crate::stats::{self, PairedEffect};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Verdict { Better, Worse, NoRealDifference, NotSure }

#[derive(Debug, Clone, Serialize)]
pub struct Report {
    pub verdict: Verdict,
    /// New minus old. Negative is an improvement for lower-is-better metrics.
    pub change: Option<PairedEffect>,
    pub old: Option<f64>,
    pub new: Option<f64>,
    /// Differences smaller than this are treated as not noticeable.
    pub threshold: f64,
}

/// Order for `pairs` back-to-back pairs: AB BA AB BA... cancels a steady drift.
pub fn schedule(pairs: usize) -> Vec<char> {
    (0..pairs).flat_map(|i| if i % 2 == 0 { ['A', 'B'] } else { ['B', 'A'] }).collect()
}

/// `old[i]` and `new[i]` were measured next to each other in time.
pub fn judge(old: &[f64], new: &[f64], threshold: f64, lower_is_better: bool) -> Report {
    let diffs: Vec<f64> = old.iter().zip(new).map(|(a, b)| b - a).collect();
    let change = stats::paired_effect(&diffs);
    let verdict = match &change {
        Some(e) if e.coverage >= 0.95 => {
            let up = if lower_is_better { Verdict::Worse } else { Verdict::Better };
            let down = if lower_is_better { Verdict::Better } else { Verdict::Worse };
            if e.low >= -threshold && e.high <= threshold {
                Verdict::NoRealDifference
            } else if e.high < 0.0 && e.effect <= -threshold {
                down
            } else if e.low > 0.0 && e.effect >= threshold {
                up
            } else {
                Verdict::NotSure
            }
        }
        _ => Verdict::NotSure,
    };
    Report { verdict, change, old: stats::median(old), new: stats::median(new), threshold }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stats::Rng;

    /// Simulated evening: latency climbs steadily, with noise. The change itself does `effect`.
    fn trial(r: &mut Rng, effect: f64, pairs: usize) -> (Report, Verdict) {
        let mut t = 0.0;
        let (mut a, mut b) = (vec![], vec![]);
        for arm in schedule(pairs) {
            let v = 20.0 + 1.5 * t + 2.0 * (r.unit() + r.unit() - 1.0) + if arm == 'B' { effect } else { 0.0 };
            if arm == 'A' { a.push(v) } else { b.push(v) }
            t += 1.0;
        }
        // The naive method: all "before", then all "after".
        let mut naive: Vec<f64> = vec![];
        for i in 0..2 * pairs { naive.push(20.0 + 1.5 * i as f64 + 2.0 * (r.unit() + r.unit() - 1.0)); }
        let n = judge(&naive[..pairs], &naive[pairs..], 1.0, true).verdict;
        (judge(&a, &b, 1.0, true), n)
    }

    #[test]
    fn drift_does_not_fool_it() {
        let mut r = Rng::new(3);
        let (mut wrong, mut naive_wrong, mut found) = (0, 0, 0);
        for _ in 0..1000 {
            let (p, n) = trial(&mut r, 0.0, 8);
            wrong += matches!(p.verdict, Verdict::Better | Verdict::Worse) as u32;
            naive_wrong += matches!(n, Verdict::Better | Verdict::Worse) as u32;
            found += (trial(&mut r, -5.0, 8).0.verdict == Verdict::Better) as u32;
        }
        assert!(wrong <= 50, "false claims {wrong}/1000");
        assert!(naive_wrong > 900, "a plain before/after is fooled almost every time: {naive_wrong}");
        assert!(found > 950, "real improvements found {found}/1000");
    }

    #[test]
    fn verdicts() {
        let old = [20.0, 21.0, 19.0, 20.5, 20.2, 19.8];
        let same: Vec<f64> = old.iter().map(|x| x + 0.1).collect();
        assert_eq!(judge(&old, &same, 1.0, true).verdict, Verdict::NoRealDifference);
        let worse: Vec<f64> = old.iter().map(|x| x + 9.0).collect();
        assert_eq!(judge(&old, &worse, 1.0, true).verdict, Verdict::Worse);
        assert_eq!(judge(&old, &worse, 1.0, false).verdict, Verdict::Better);
        assert_eq!(judge(&old[..3], &worse[..3], 1.0, true).verdict, Verdict::NotSure, "three pairs prove nothing");
        assert_eq!(judge(&[], &[], 1.0, true).verdict, Verdict::NotSure);
    }
}

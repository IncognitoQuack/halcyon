//! Per-country radio rules, parsed from the Linux wireless-regdb text database.
use serde::Serialize;

const DB: &str = include_str!("../data/regdb.txt");

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Rule {
    pub low: f64,
    pub high: f64,
    pub max_width: f64,
    pub dfs: bool,
    pub no_ir: bool,
    pub auto_bw: bool,
    pub indoor: bool,
}

fn parse_rule(line: &str) -> Option<Rule> {
    let inner = line.strip_prefix('(')?;
    let (range, rest) = inner.split_once(')')?;
    let (freqs, width) = range.split_once('@')?;
    let (low, high) = freqs.split_once('-')?;
    let has = |f: &str| rest.split(',').any(|p| p.trim() == f);
    Some(Rule {
        low: low.trim().parse().ok()?,
        high: high.trim().parse().ok()?,
        max_width: width.trim().parse().ok()?,
        dfs: has("DFS"),
        no_ir: has("NO-IR"),
        auto_bw: has("AUTO-BW"),
        indoor: has("NO-OUTDOOR"),
    })
}

/// Rules for an ISO country code. Unknown countries return `None`; callers must not guess.
pub fn rules(country: &str) -> Option<Vec<Rule>> {
    let cc = country.trim().to_ascii_uppercase();
    if cc.len() != 2 || !cc.bytes().all(|b| b.is_ascii_alphabetic()) {
        return None;
    }
    let head = format!("country {cc}:");
    let mut lines = DB.lines().skip_while(|l| !l.starts_with(&head));
    lines.next()?;
    Some(
        lines
            .take_while(|l| !l.starts_with("country "))
            .filter_map(|l| parse_rule(l.trim()))
            .collect(),
    )
}

/// May a transmission occupy `low..high` MHz? Returns whether any part needs radar checks (DFS).
pub fn allowed(rules: &[Rule], low: f64, high: f64) -> Option<bool> {
    let width = high - low;
    if let Some(r) = rules.iter().find(|r| !r.no_ir && r.low <= low && high <= r.high) {
        if width <= r.max_width || (r.auto_bw && width <= r.high - r.low) {
            return Some(r.dfs);
        }
    }
    // AUTO-BW lets a wide channel span touching rules that all carry the flag.
    let mut at = low;
    let mut dfs = false;
    while at < high {
        let r = rules.iter().find(|r| r.auto_bw && !r.no_ir && r.low <= at && at < r.high)?;
        dfs |= r.dfs;
        at = r.high;
    }
    Some(dfs)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn india_and_us() {
        let r = rules("in").unwrap();
        assert_eq!(allowed(&r, 5735.0, 5815.0), Some(false), "149 at 80 MHz, no radar check");
        assert_eq!(allowed(&r, 5250.0, 5330.0), Some(true), "52 at 80 MHz needs radar check");
        assert!(allowed(&r, 6425.0, 6505.0).is_none(), "upper 6 GHz is not open in India");
        let us = rules("US").unwrap();
        assert!(allowed(&us, 2472.0, 2492.0).is_none());
        assert!(rules("ZZ").is_none() && rules("").is_none() && rules("U:").is_none());
    }

    #[test]
    fn every_country_parses() {
        let mut n = 0;
        for l in DB.lines().filter(|l| l.starts_with("country ")) {
            let cc = &l[8..10];
            if cc == "00" { continue; }
            let r = rules(cc).unwrap_or_else(|| panic!("{cc}"));
            assert!(!r.is_empty(), "{cc}");
            assert!(r.iter().all(|r| r.low < r.high && r.max_width > 0.0), "{cc}");
            n += 1;
        }
        assert!(n > 150, "{n}");
    }
}

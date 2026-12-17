//! Channel planning from what this Mac can hear. It sees access points, not airtime or other
//! radio noise, so results are called "crowding" and only clear wins are recommended.
use crate::regdb;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Band {
    #[serde(rename = "2.4")]
    B24,
    #[serde(rename = "5")]
    B5,
    #[serde(rename = "6")]
    B6,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Network {
    #[serde(default)]
    pub bssid: Option<String>,
    pub band: Band,
    pub channel: u32,
    pub width: u32,
    pub rssi: f64,
    /// Channel busy share announced by the access point itself (BSS Load), 0..1.
    #[serde(default)]
    pub load: Option<f64>,
    #[serde(default)]
    pub own: bool,
}

pub fn centre(band: Band, ch: u32) -> f64 {
    match band {
        Band::B24 if ch == 14 => 2484.0,
        Band::B24 => 2407.0 + 5.0 * ch as f64,
        Band::B5 => 5000.0 + 5.0 * ch as f64,
        Band::B6 => 5950.0 + 5.0 * ch as f64,
    }
}

/// Frequencies a channel occupies, from its primary 20 MHz channel and width.
pub fn span(band: Band, primary: u32, width: u32) -> (f64, f64) {
    let c = centre(band, primary);
    let w = width.max(20) as f64;
    if width <= 20 {
        return (c - 10.0, c + 10.0);
    }
    match band {
        // The scan does not say whether the second half is above or below. Assume the usual choice.
        Band::B24 => {
            if primary <= 7 { (c - 10.0, c + 30.0) } else { (c - 30.0, c + 10.0) }
        }
        Band::B5 => {
            let base = if primary >= 149 { 5735.0 } else if primary >= 100 { 5490.0 } else { 5170.0 };
            let k = ((c - 10.0 - base) / w).floor();
            (base + k * w, base + (k + 1.0) * w)
        }
        Band::B6 => {
            let base = 5945.0;
            let k = ((c - 10.0 - base) / w).floor();
            (base + k * w, base + (k + 1.0) * w)
        }
    }
}

/// How strongly a neighbour competes: near 1 when loud, near 0 close to the decoding floor.
pub fn strength(rssi: f64) -> f64 {
    1.0 / (1.0 + (-(rssi + 80.0) / 4.0).exp())
}

/// Several network names from one box share its airtime. Count each physical radio once.
pub fn merge_radios(nets: &[Network]) -> Vec<Network> {
    fn key(b: &str) -> Option<[u8; 6]> {
        let mut out = [0u8; 6];
        let mut n = 0;
        for p in b.split(':') {
            *out.get_mut(n)? = u8::from_str_radix(p, 16).ok()?;
            n += 1;
        }
        (n == 6).then_some(out)
    }
    let mut out: Vec<Network> = vec![];
    for n in nets {
        let k = n.bssid.as_deref().and_then(key);
        let same = out.iter_mut().find(|o| {
            o.band == n.band && o.channel == n.channel && (o.rssi - n.rssi).abs() <= 8.0
                && match (k, o.bssid.as_deref().and_then(key)) {
                    // Virtual names differ in the first byte or the last nibble or so.
                    (Some(a), Some(b)) => {
                        a[1..5] == b[1..5] && (a[5] == b[5] || (a[5] as i16 - b[5] as i16).abs() < 16)
                    }
                    _ => false,
                }
        });
        match same {
            Some(o) => {
                o.rssi = o.rssi.max(n.rssi);
                o.own |= n.own;
                o.width = o.width.max(n.width);
                o.load = match (o.load, n.load) { (Some(a), Some(b)) => Some(a.max(b)), (a, b) => a.or(b) };
            }
            None => out.push(n.clone()),
        }
    }
    out
}

/// Expected competition on a channel, in "strong neighbours sharing it".
pub fn crowding(nets: &[Network], band: Band, primary: u32, width: u32) -> f64 {
    let (lo, hi) = span(band, primary, width);
    let pc = centre(band, primary);
    nets.iter()
        .filter(|n| !n.own && n.band == band)
        .map(|n| {
            let (a, b) = span(n.band, n.channel, n.width);
            let shared = (hi.min(b) - lo.max(a)).max(0.0);
            if shared <= 0.0 {
                return 0.0;
            }
            // A busy neighbour costs more than an idle one, when it tells us.
            let activity = n.load.map_or(1.0, |l| 0.4 + 1.2 * l.clamp(0.0, 1.0));
            let s = strength(n.rssi) * activity;
            let aligned = band != Band::B24 || (centre(band, n.channel) - pc).abs() < 1.0;
            if aligned {
                // Takes turns with us if it covers our primary 20 MHz, otherwise only blocks extra width.
                let on_primary = a <= pc - 9.0 && pc + 9.0 <= b;
                s * if on_primary { 1.0 } else { 0.5 * shared / (hi - lo) }
            } else {
                // Partial overlap cannot be decoded as Wi-Fi, so it acts as noise: worse per MHz.
                s * 1.3 * shared / (hi - lo).min(b - a)
            }
        })
        .sum()
}

#[derive(Debug, Clone, Serialize)]
pub struct Option_ {
    pub channel: u32,
    pub width: u32,
    pub crowding: f64,
    pub dfs: bool,
    pub heard: usize,
    pub current: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct Plan {
    pub band: Band,
    pub options: Vec<Option_>,
    pub current: Option<f64>,
    pub suggestion: Option<u32>,
    pub reason: String,
    pub country_known: bool,
    pub radios: usize,
}

pub const MIN_GAIN: f64 = 0.75;
pub const MAX_RATIO: f64 = 0.6;

fn candidates(band: Band, width: u32) -> Vec<u32> {
    match band {
        Band::B24 => vec![1, 6, 11],
        Band::B5 => [36, 40, 44, 48, 52, 56, 60, 64, 100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 144, 149, 153, 157, 161, 165, 169, 173, 177].to_vec(),
        Band::B6 => {
            // Preferred scanning channels, every 80 MHz.
            let _ = width;
            (0..15).map(|i| 5 + 16 * i).collect()
        }
    }
}

pub fn plan(all: &[Network], band: Band, current: Option<(u32, u32)>, country: &str, allow_dfs: bool, calm: bool) -> Plan {
    let nets = merge_radios(all);
    let rules = regdb::rules(country);
    let width = current.map_or(if band == Band::B24 { 20 } else { 80 }, |c| c.1.max(20));
    let mut list = candidates(band, width);
    if let Some((c, _)) = current {
        if !list.contains(&c) {
            list.push(c);
            list.sort_unstable();
        }
    }
    // Channels inside one wide block are the same choice. Keep ours, or else the lowest.
    let mut blocks: Vec<(f64, u32)> = vec![];
    if band != Band::B24 {
        if let Some((c, _)) = current {
            blocks.push((span(band, c, width).0, c));
        }
        for ch in &list {
            let lo = span(band, *ch, width).0;
            if !blocks.iter().any(|b| b.0 == lo) {
                blocks.push((lo, *ch));
            }
        }
        list = blocks.into_iter().map(|b| b.1).collect();
        list.sort_unstable();
    }
    let options: Vec<Option_> = list
        .into_iter()
        .filter_map(|ch| {
            let is_current = current.is_some_and(|c| c.0 == ch);
            let (lo, hi) = span(band, ch, width);
            let dfs = match &rules {
                Some(r) => regdb::allowed(r, lo, hi),
                // Country unknown: only compare channels that are open almost everywhere.
                None => (band == Band::B24 || (band == Band::B5 && hi <= 5250.0)).then_some(false),
            };
            let dfs = match dfs {
                Some(d) => d,
                None if is_current => false,
                None => return None,
            };
            let heard = nets
                .iter()
                .filter(|n| !n.own && n.band == band)
                .filter(|n| { let (a, b) = span(n.band, n.channel, n.width); a < hi && lo < b })
                .count();
            Some(Option_ { channel: ch, width, crowding: crowding(&nets, band, ch, width), dfs, heard, current: is_current })
        })
        .collect();
    let now = options.iter().find(|o| o.current).map(|o| o.crowding);
    let best = options
        .iter()
        .filter(|o| !o.current && (allow_dfs || !o.dfs))
        .min_by(|a, b| a.crowding.total_cmp(&b.crowding));
    let (suggestion, reason) = match (now, best) {
        // Many neighbours can be idle. What the link measures outranks what the scan suggests.
        (Some(n), Some(b)) if calm && n - b.crowding >= MIN_GAIN && b.crowding <= n * MAX_RATIO => {
            (None, format!("Channel {} has fewer neighbours, but your link to the router measures calm right now. Moving would gain little.", b.channel))
        }
        (Some(n), Some(b)) if n - b.crowding >= MIN_GAIN && b.crowding <= n * MAX_RATIO => {
            (Some(b.channel), format!("Channel {} looks clearly quieter from here.", b.channel))
        }
        (Some(_), Some(_)) => (None, "Your channel is already as good as the alternatives, or close enough that moving is not worth it.".into()),
        (None, _) => (None, "Connect on this band to compare your channel with the others.".into()),
        (_, None) => (None, "No other permitted channel to compare.".into()),
    };
    Plan { band, options, current: now, suggestion, reason, country_known: rules.is_some(), radios: nets.iter().filter(|n| n.band == band).count() }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn n(band: Band, channel: u32, width: u32, rssi: f64) -> Network {
        Network { bssid: None, band, channel, width, rssi, load: None, own: false }
    }

    #[test]
    fn spans() {
        assert_eq!(span(Band::B5, 149, 80), (5735.0, 5815.0));
        assert_eq!(span(Band::B5, 161, 80), (5735.0, 5815.0));
        assert_eq!(span(Band::B5, 48, 80), (5170.0, 5250.0));
        assert_eq!(span(Band::B5, 100, 160), (5490.0, 5650.0));
        assert_eq!(span(Band::B24, 6, 20), (2427.0, 2447.0));
        assert_eq!(span(Band::B6, 5, 80), (5945.0, 6025.0));
    }

    #[test]
    fn overlap_rules() {
        let on1 = [n(Band::B24, 1, 20, -50.0)];
        assert!(crowding(&on1, Band::B24, 1, 20) > 0.99);
        assert_eq!(crowding(&on1, Band::B24, 6, 20), 0.0);
        let on3 = [n(Band::B24, 3, 20, -50.0)];
        assert!(crowding(&on3, Band::B24, 1, 20) > 0.5 && crowding(&on3, Band::B24, 6, 20) > 0.2);
        assert!(strength(-92.0) < 0.06 && strength(-50.0) > 0.99);
        // Own access point never counts against itself
        let mut own = n(Band::B5, 149, 80, -40.0);
        own.own = true;
        assert_eq!(crowding(&[own], Band::B5, 149, 80), 0.0);
    }

    #[test]
    fn one_box_counts_once() {
        let mk = |b: &str, ch| Network { bssid: Some(b.into()), ..n(Band::B5, ch, 80, -50.0) };
        assert_eq!(merge_radios(&[mk("84:d8:1b:aa:bb:c0", 36), mk("86:d8:1b:aa:bb:c0", 36), mk("84:d8:1b:aa:bb:c1", 36)]).len(), 1);
        assert_eq!(merge_radios(&[mk("84:d8:1b:aa:bb:c0", 36), mk("84:d8:1b:11:bb:c0", 36)]).len(), 2);
        assert_eq!(merge_radios(&[n(Band::B5, 36, 80, -50.0), n(Band::B5, 36, 80, -50.0)]).len(), 2, "hidden ids are never merged");
    }

    #[test]
    fn recommends_only_clear_wins() {
        let busy: Vec<_> = (0..4).map(|_| n(Band::B24, 6, 20, -55.0)).collect();
        assert!(matches!(plan(&busy, Band::B24, Some((6, 20)), "IN", false, false).suggestion, Some(1 | 11)));
        let calm = plan(&busy, Band::B24, Some((6, 20)), "IN", false, true);
        assert!(calm.suggestion.is_none() && calm.reason.contains("measures calm"));
        let one = vec![n(Band::B24, 6, 20, -84.0)];
        assert_eq!(plan(&one, Band::B24, Some((6, 20)), "IN", false, false).suggestion, None);
        let even: Vec<_> = [1, 6, 11].iter().flat_map(|c| [n(Band::B24, *c, 20, -60.0), n(Band::B24, *c, 20, -60.0)]).collect();
        assert_eq!(plan(&even, Band::B24, Some((6, 20)), "IN", false, false).suggestion, None);
    }

    #[test]
    fn wide_blocks_are_one_choice() {
        let p = plan(&[], Band::B5, Some((157, 80)), "IN", true, false);
        let ch: Vec<u32> = p.options.iter().map(|o| o.channel).collect();
        // 132 at 80 MHz would reach 5730 MHz, past the edge of the Indian radar band.
        assert_eq!(ch, vec![36, 52, 100, 116, 157]);
    }

    #[test]
    fn respects_country_and_radar() {
        let busy: Vec<_> = (0..5).map(|_| n(Band::B5, 149, 80, -50.0)).chain((0..5).map(|_| n(Band::B5, 36, 80, -50.0))).collect();
        let p = plan(&busy, Band::B5, Some((149, 80)), "IN", false, false);
        assert_eq!(p.suggestion, None, "only radar channels are quiet, and those are opt-in");
        let p = plan(&busy, Band::B5, Some((149, 80)), "IN", true, false);
        let s = p.suggestion.unwrap();
        assert!(p.options.iter().find(|o| o.channel == s).unwrap().dfs);
        let u = plan(&busy, Band::B5, Some((149, 80)), "??", true, false);
        assert!(!u.country_known && u.options.iter().all(|o| o.current || o.channel <= 48));
    }
}

//! Who made a network card, from the IEEE registry. The table is read, used and released.
use std::collections::HashMap;

pub fn normal(mac: &str) -> Option<String> {
    // macOS prints "4:d8:1b" for "04:d8:1b".
    let p: Vec<&str> = mac.split([':', '-']).collect();
    if p.len() != 6 || p.iter().any(|x| x.is_empty() || x.len() > 2 || !x.bytes().all(|b| b.is_ascii_hexdigit())) { return None; }
    Some(p.iter().map(|x| format!("{:0>2}", x.to_ascii_uppercase())).collect())
}

/// Randomised addresses say nothing about the maker.
pub fn is_private(hex: &str) -> bool { u8::from_str_radix(&hex[..2], 16).is_ok_and(|b| b & 2 != 0) }

pub fn lookup(table: &str, macs: &[String]) -> HashMap<String, String> {
    let lines: Vec<&str> = table.lines().collect();
    let find = |k: &str| lines.binary_search_by(|l| l.split('\t').next().unwrap_or("").cmp(k)).ok().and_then(|i| lines[i].split('\t').nth(1));
    macs.iter()
        .filter_map(|m| {
            let h = normal(m)?;
            if is_private(&h) { return None; }
            [9, 7, 6].iter().find_map(|n| find(&h[..*n])).map(|v| (m.clone(), v.to_string()))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn longest_prefix_wins() {
        let t = "0055DA\tBig Block\n0055DA1\tSmall Tenant\n84D81B\tTP-Link";
        let r = lookup(t, &["0:55:da:12:0:1".into(), "00:55:da:ff:00:01".into(), "84:d8:1b:00:00:00".into(), "86:d8:1b:00:00:00".into(), "junk".into()]);
        assert_eq!(r["0:55:da:12:0:1"], "Small Tenant");
        assert_eq!(r["00:55:da:ff:00:01"], "Big Block");
        assert_eq!(r.len(), 3);
        assert!(is_private("86D81B000000") && !is_private("84D81B000000"));
    }
}

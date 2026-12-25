//! Fusion appends lease renewals. Only the last declaration of each address
//! is current, and only one current address may belong to the clone.
use crate::{Error, Result, env_or, epoch};
use chrono::NaiveDateTime;
use std::{collections::HashMap, net::Ipv4Addr, ops::RangeInclusive, path::Path};

pub(super) fn lookup(mac: &str, started: u64) -> Result<Ipv4Addr> {
    let config = env_or(
        "EXUVIA_VMWARE_NAT_DHCP_CONFIG",
        "/Library/Preferences/VMware Fusion/vmnet8/dhcpd.conf",
    );
    let leases = env_or(
        "EXUVIA_VMWARE_NAT_LEASES",
        "/var/db/vmware/vmnet-dhcpd-vmnet8.leases",
    );
    let config = super::regular_text(Path::new(&config))?;
    let leases = super::regular_text(Path::new(&leases))?;
    select(&config, &leases, mac, started, epoch())
        .ok_or_else(|| Error::blocked("expected one fresh, active Fusion DHCP lease"))
}

fn uncomment(input: &str) -> String {
    input
        .lines()
        .map(|line| line.split('#').next().unwrap_or_default())
        .collect::<Vec<_>>()
        .join(" ")
}

fn pool(config: &str) -> Option<RangeInclusive<Ipv4Addr>> {
    let text = uncomment(config).replace(';', " ; ");
    let mut words = text.split_whitespace();
    words.find(|&word| word == "range")?;
    let start = words.next()?.parse().ok()?;
    let end = words.next()?.parse().ok()?;
    if words.next()? != ";" || start > end || words.any(|w| w == "range") {
        return None;
    }
    Some(start..=end)
}

fn timestamp(parts: &[&str]) -> Option<u64> {
    let [day, date, time] = parts else {
        return None;
    };
    if !matches!(day.as_bytes(), [b'0'..=b'6']) || date.len() != 10 || time.len() != 8 {
        return None;
    }
    let stamp =
        NaiveDateTime::parse_from_str(&format!("{date} {time}"), "%Y/%m/%d %H:%M:%S").ok()?;
    stamp.and_utc().timestamp().try_into().ok()
}

fn active(body: &str, mac: &str, started: u64, now: u64) -> bool {
    if !body.trim_end().ends_with(';') {
        return false;
    }
    let mut fields = HashMap::new();
    for clause in body.split(';') {
        let mut words = clause.split_whitespace();
        let Some(key) = words.next() else { continue };
        let key = key.to_ascii_lowercase();
        // "next binding state" is a different field from "binding state".
        if matches!(key.as_str(), "hardware" | "starts" | "ends" | "binding")
            && fields.insert(key, words.collect::<Vec<_>>()).is_some()
        {
            return false;
        }
    }
    let field = |key| fields.get(key).map_or(&[][..], Vec::as_slice);
    matches!(field("hardware"), [kind, addr] if kind.eq_ignore_ascii_case("ethernet") && addr.eq_ignore_ascii_case(mac))
        && (!fields.contains_key("binding")
            || matches!(field("binding"), [name, state] if name.eq_ignore_ascii_case("state") && state.eq_ignore_ascii_case("active")))
        && timestamp(field("starts"))
            .is_some_and(|start| start >= started.saturating_sub(5) && start <= now)
        && (matches!(field("ends"), [end] if end.eq_ignore_ascii_case("never"))
            || timestamp(field("ends")).is_some_and(|end| end > now))
}

fn select(config: &str, leases: &str, mac: &str, started: u64, now: u64) -> Option<Ipv4Addr> {
    if started == 0 || !super::mac_valid(mac) {
        return None;
    }
    let range = pool(config)?;
    let records = uncomment(leases);
    let mut latest = HashMap::new();
    for entry in records.split_inclusive('}') {
        let Some((header, body)) = entry.rsplit_once('{') else {
            continue;
        };
        let mut words = header.split_whitespace().rev();
        let address = words.next()?;
        if words.next() == Some("lease") {
            let ip: Ipv4Addr = address.parse().ok()?;
            if range.contains(&ip) {
                latest.insert(ip, body.strip_suffix('}')?);
            }
        }
    }
    let mut matches = latest
        .into_iter()
        .filter(|(_, body)| active(body, mac, started, now));
    let (address, _) = matches.next()?;
    matches.next().is_none().then_some(address)
}

#[cfg(test)]
mod tests {
    use super::*;
    const POOL: &str =
        "# range 1.1.1.1 1.1.1.2;\nsubnet 192.0.2.0 { range 192.0.2.10 192.0.2.24; }";
    const MAC: &str = "00:50:56:aa:bb:cc";
    const RECORD: &str =
        "lease 192.0.2.10 { starts 3 2025/01/01 00:00:00; ends 3 2025/01/01 00:00:20;
                            hardware ethernet 00:50:56:AA:BB:CC; next binding state free; }";
    const START: u64 = 1735689600;

    fn ip(data: &str) -> Option<Ipv4Addr> {
        select(POOL, data, MAC, START, START + 10)
    }

    #[test]
    fn only_latest_lease_for_each_address_is_authoritative() {
        let address = Some(Ipv4Addr::new(192, 0, 2, 10));
        let active = RECORD.replace('}', "binding state active; }");
        let revoked = active.replace("active;", "free;");
        assert_eq!(ip(RECORD), address);
        assert_eq!(ip(&format!("{revoked}\n{active}")), address);
        assert_eq!(ip(&format!("{active}\n{revoked}")), None);
        assert_eq!(
            ip(&format!("{active}{}", RECORD.replace(".10 ", ".11 "))),
            None
        );
        assert_eq!(
            ip(&format!("{active}{}", RECORD.replace(".10 ", ".25 "))),
            address
        );
        assert_eq!(ip(&format!("{active}lease 192.0.2.10 {{ starts ")), None);
        assert_eq!(ip(&active.replace('}', "binding state active; }")), None);
        assert_eq!(ip(&RECORD.replace('}', "binding state; }")), None);
    }

    #[test]
    fn rejects_stale_future_expired_invalid_and_ambiguous_leases() {
        for (old, new) in [
            ("00:00:00", "00:00:11"),
            ("00:00:20", "00:00:10"),
            ("/01/01", "/02/30"),
            (".10 ", ".09 "),
            ("AA:BB:CC", "11:22:33"),
        ] {
            assert_eq!(ip(&RECORD.replace(old, new)), None);
        }
        assert_eq!(select(POOL, RECORD, MAC, START + 6, START + 10), None);
        assert!(select(POOL, RECORD, MAC, START + 5, START + 10).is_some());
        assert_eq!(
            select(&POOL.repeat(2), RECORD, MAC, START, START + 10),
            None
        );
        assert_eq!(select(POOL, RECORD, "not-a-mac", START, START + 10), None);
    }
}

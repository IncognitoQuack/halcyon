//! Small, polite network probes: ICMP echo without admin rights, and plain DNS lookups.
use serde::{Deserialize, Serialize};
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

/// Bytes Halcyon itself has put on the network (IP headers included), shown in the Cost card.
pub static BYTES: AtomicU64 = AtomicU64::new(0);
pub static PACKETS: AtomicU64 = AtomicU64::new(0);

fn account(payload: usize, overhead: usize) {
    BYTES.fetch_add((payload + overhead) as u64, Ordering::Relaxed);
    PACKETS.fetch_add(1, Ordering::Relaxed);
}

#[derive(Debug, Clone, Deserialize)]
pub struct Target {
    pub ip: Ipv4Addr,
    /// Stop the packet after this many hops; the router there answers instead.
    #[serde(default)]
    pub ttl: Option<u8>,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct Reply {
    pub ms: Option<f64>,
    pub from: Option<String>,
    /// "blocked" when macOS refused to send, otherwise the system's message.
    pub error: Option<String>,
}

fn checksum(b: &[u8]) -> u16 {
    let mut s: u32 = b.chunks(2).map(|c| u16::from_be_bytes([c[0], *c.get(1).unwrap_or(&0)]) as u32).sum();
    while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16); }
    !(s as u16)
}

fn echo(id: u16, seq: u16) -> [u8; 16] {
    let mut p = [0u8; 16];
    p[0] = 8;
    p[4..6].copy_from_slice(&id.to_be_bytes());
    p[6..8].copy_from_slice(&seq.to_be_bytes());
    p[8..16].copy_from_slice(b"halcyon.");
    let c = checksum(&p);
    p[2..4].copy_from_slice(&c.to_be_bytes());
    p
}

/// Which of our probes does this packet answer? Returns (sequence, sender).
fn parse_reply(b: &[u8], id: u16) -> Option<(u16, Ipv4Addr)> {
    let ihl = (b.first()? & 15) as usize * 4;
    if b[0] >> 4 != 4 || b.len() < ihl + 8 || ihl < 20 { return None; }
    let from = Ipv4Addr::new(b[12], b[13], b[14], b[15]);
    let icmp = &b[ihl..];
    let own = match icmp[0] {
        0 => icmp,
        // Time exceeded quotes our original packet after its own 8-byte header.
        11 => {
            let q = &icmp[8..];
            let h = (q.first()? & 15) as usize * 4;
            q.get(h..).filter(|x| x.len() >= 8 && x[0] == 8)?
        }
        _ => return None,
    };
    (u16::from_be_bytes([own[4], own[5]]) == id).then(|| (u16::from_be_bytes([own[6], own[7]]), from))
}

struct Icmp { fd: OwnedFd, id: u16 }

impl Icmp {
    fn open() -> io::Result<Self> {
        let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM, libc::IPPROTO_ICMP) };
        if fd < 0 { return Err(io::Error::last_os_error()); }
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        unsafe {
            libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK);
            libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC);
        }
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let id = (crate::stats::Rng::from_clock().next() ^ NEXT.fetch_add(0x9E37, Ordering::Relaxed)) as u16;
        Ok(Icmp { fd, id })
    }

    fn send(&self, t: &Target, seq: u16) -> io::Result<()> {
        let fd = self.fd.as_raw_fd();
        let ttl = t.ttl.unwrap_or(64) as libc::c_int;
        let p = echo(self.id, seq);
        let mut a: libc::sockaddr_in = unsafe { std::mem::zeroed() };
        a.sin_family = libc::AF_INET as _;
        a.sin_addr.s_addr = u32::from_ne_bytes(t.ip.octets());
        let r = unsafe {
            libc::setsockopt(fd, libc::IPPROTO_IP, libc::IP_TTL, &ttl as *const _ as _, 4);
            libc::sendto(fd, p.as_ptr() as _, p.len(), 0, &a as *const _ as _, std::mem::size_of_val(&a) as _)
        };
        if r < 0 { return Err(io::Error::last_os_error()); }
        account(p.len(), 20);
        Ok(())
    }

    /// Wait until `until` for one packet that belongs to us.
    fn receive(&self, until: Instant) -> Option<(u16, Ipv4Addr, Instant)> {
        let mut b = [0u8; 1500];
        loop {
            let left = until.checked_duration_since(Instant::now())?;
            let mut p = libc::pollfd { fd: self.fd.as_raw_fd(), events: libc::POLLIN, revents: 0 };
            // Round up so the last fraction of a millisecond does not spin.
            let r = unsafe { libc::poll(&mut p, 1, left.as_millis() as i32 + 1) };
            if r < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted { return None; }
            if r <= 0 { continue; }
            let n = unsafe { libc::recv(self.fd.as_raw_fd(), b.as_mut_ptr() as _, b.len(), 0) };
            let now = Instant::now();
            if n <= 0 { if p.revents & libc::POLLIN == 0 { return None; } continue; }
            if let Some((seq, from)) = parse_reply(&b[..n as usize], self.id) { return Some((seq, from, now)); }
        }
    }
}

fn explain(e: &io::Error) -> String {
    match e.raw_os_error() {
        // macOS reports a refused Local Network permission as "no route to host".
        Some(libc::EHOSTUNREACH) | Some(libc::EPERM) | Some(libc::EACCES) => "blocked".into(),
        Some(libc::ENETUNREACH) | Some(libc::ENETDOWN) => "offline".into(),
        _ => e.to_string(),
    }
}

/// One packet to each target at the same moment: one wake-up, one answer set.
pub fn probe(targets: &[Target], timeout: Duration) -> io::Result<Vec<Reply>> {
    let s = Icmp::open()?;
    let mut out = vec![Reply::default(); targets.len()];
    let mut sent = vec![None; targets.len()];
    for (i, t) in targets.iter().enumerate() {
        let at = Instant::now();
        match s.send(t, i as u16) {
            Ok(()) => sent[i] = Some(at),
            Err(e) => out[i].error = Some(explain(&e)),
        }
    }
    let until = Instant::now() + timeout;
    let mut open = sent.iter().flatten().count();
    while open > 0 {
        let Some((seq, from, now)) = s.receive(until) else { break };
        let i = seq as usize;
        if let Some(Some(at)) = sent.get(i) {
            if out[i].ms.is_none() {
                out[i].ms = Some((now - *at).as_secs_f64() * 1e3);
                out[i].from = Some(from.to_string());
                open -= 1;
            }
        }
    }
    Ok(out)
}

/// Replies of the burst now running, as (number, ms), so a screen can draw them as they land.
pub static LIVE: std::sync::Mutex<Vec<(u16, f64)>> = std::sync::Mutex::new(Vec::new());
pub fn live() -> Vec<(u16, f64)> { LIVE.lock().unwrap_or_else(|p| p.into_inner()).clone() }

/// A steady run of pings to one address. Replies may overlap the next send.
pub fn burst(t: &Target, count: usize, interval: Duration, timeout: Duration) -> io::Result<Vec<Reply>> {
    let s = Icmp::open()?;
    let count = count.min(3000);
    let mut out = vec![Reply::default(); count];
    let mut sent: Vec<Option<Instant>> = vec![None; count];
    let start = Instant::now();
    LIVE.lock().unwrap_or_else(|p| p.into_inner()).clear();
    let take = |sent: &[Option<Instant>], out: &mut Vec<Reply>, until: Instant| -> bool {
        match s.receive(until) {
            Some((seq, from, now)) => {
                if let Some(Some(at)) = sent.get(seq as usize) {
                    let ms = (now - *at).as_secs_f64() * 1e3;
                    let o = &mut out[seq as usize];
                    if o.ms.is_none() && ms <= timeout.as_secs_f64() * 1e3 {
                        o.ms = Some(ms);
                        o.from = Some(from.to_string());
                        LIVE.lock().unwrap_or_else(|p| p.into_inner()).push((seq, ms));
                    }
                }
                true
            }
            None => false,
        }
    };
    for i in 0..count {
        let due = start + interval * i as u32;
        while take(&sent, &mut out, due) {}
        sent[i] = Some(Instant::now());
        if let Err(e) = s.send(t, i as u16) { sent[i] = None; out[i].error = Some(explain(&e)); }
    }
    let until = Instant::now() + timeout;
    while out.iter().zip(&sent).any(|(o, s)| o.ms.is_none() && s.is_some()) && take(&sent, &mut out, until) {}
    Ok(out)
}

/// Time to open a TCP connection. Used only on networks that drop pings altogether.
pub fn tcp(ip: IpAddr, port: u16, timeout: Duration) -> Reply {
    let at = Instant::now();
    account(40, 40);
    match std::net::TcpStream::connect_timeout(&SocketAddr::new(ip, port), timeout) {
        // A refusal is still an answer: the packet made the round trip.
        Ok(_) => Reply { ms: Some(at.elapsed().as_secs_f64() * 1e3), from: Some(ip.to_string()), error: None },
        Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => Reply { ms: Some(at.elapsed().as_secs_f64() * 1e3), from: Some(ip.to_string()), error: None },
        Err(e) => Reply { error: Some(if e.kind() == io::ErrorKind::TimedOut { "timeout".into() } else { explain(&e) }), ..Default::default() },
    }
}

#[derive(Debug, Clone, Serialize, Default, PartialEq)]
pub struct Answer {
    pub ms: Option<f64>,
    pub rcode: Option<u8>,
    pub addresses: Vec<String>,
    pub error: Option<String>,
}

pub fn dns_query(id: u16, name: &str) -> Option<Vec<u8>> {
    let mut q = Vec::with_capacity(name.len() + 18);
    q.extend(id.to_be_bytes());
    q.extend([1, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    for l in name.trim_end_matches('.').split('.') {
        if l.is_empty() || l.len() > 63 || !l.is_ascii() { return None; }
        q.push(l.len() as u8);
        q.extend(l.as_bytes());
    }
    q.extend([0, 0, 1, 0, 1]);
    (q.len() <= 271).then_some(q)
}

fn skip_name(b: &[u8], mut i: usize) -> Option<usize> {
    loop {
        match *b.get(i)? {
            0 => return Some(i + 1),
            l if l & 0xC0 == 0xC0 => return b.get(i + 1).map(|_| i + 2),
            l if l & 0xC0 == 0 => i += 1 + l as usize,
            _ => return None,
        }
    }
}

/// Returns (rcode, IPv4 addresses) if this is a well-formed answer to query `id`.
pub fn dns_parse(b: &[u8], id: u16) -> Option<(u8, Vec<Ipv4Addr>)> {
    let u16at = |i: usize| Some(u16::from_be_bytes([*b.get(i)?, *b.get(i + 1)?]));
    if u16at(0)? != id || b.get(2)? & 0x80 == 0 { return None; }
    let rcode = b.get(3)? & 15;
    let (qd, an) = (u16at(4)?, u16at(6)?);
    let mut i = 12;
    for _ in 0..qd { i = skip_name(b, i)? + 4; }
    let mut ips = vec![];
    for _ in 0..an {
        i = skip_name(b, i)?;
        let (kind, len) = (u16at(i)?, u16at(i + 8)? as usize);
        let data = b.get(i + 10..i + 10 + len)?;
        if kind == 1 && len == 4 { ips.push(Ipv4Addr::new(data[0], data[1], data[2], data[3])); }
        i += 10 + len;
    }
    Some((rcode, ips))
}

pub fn resolve(server: IpAddr, port: u16, name: &str, timeout: Duration) -> Answer {
    let fail = |e: String| Answer { error: Some(e), ..Default::default() };
    let id = crate::stats::Rng::from_clock().next() as u16;
    let Some(q) = dns_query(id, name) else { return fail("bad name".into()) };
    let run = || -> io::Result<Option<(f64, u8, Vec<Ipv4Addr>)>> {
        let s = UdpSocket::bind(if server.is_ipv4() { "0.0.0.0:0" } else { "[::]:0" })?;
        // Connected: the system drops packets from any other address.
        s.connect(SocketAddr::new(server, port))?;
        let at = Instant::now();
        s.send(&q)?;
        account(q.len(), 28);
        let mut b = [0u8; 4096];
        while let Some(left) = timeout.checked_sub(at.elapsed()).filter(|d| !d.is_zero()) {
            s.set_read_timeout(Some(left))?;
            match s.recv(&mut b) {
                Ok(n) => if let Some((r, ips)) = dns_parse(&b[..n], id) { return Ok(Some((at.elapsed().as_secs_f64() * 1e3, r, ips))); },
                Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => break,
                Err(e) => return Err(e),
            }
        }
        Ok(None)
    };
    match run() {
        Ok(Some((ms, r, ips))) => Answer { ms: Some(ms), rcode: Some(r), addresses: ips.iter().map(|i| i.to_string()).collect(), error: None },
        Ok(None) => fail("timeout".into()),
        Err(e) => fail(explain(&e)),
    }
}

/// Looks a name up the way every app on this Mac does, through mDNSResponder. Security software can
/// block direct DNS from ordinary programs, so this is the number that reflects real browsing.
#[cfg(target_os = "macos")]
pub fn system_lookup(name: &str, timeout: Duration) -> Answer {
    use std::ffi::{c_char, c_void, CString};
    type Cb = extern "C" fn(*mut c_void, u32, u32, i32, *const c_char, u16, u16, u16, *const c_void, u32, *mut c_void);
    extern "C" {
        fn DNSServiceQueryRecord(r: *mut *mut c_void, flags: u32, iface: u32, name: *const c_char, kind: u16, class: u16, cb: Cb, ctx: *mut c_void) -> i32;
        fn DNSServiceRefSockFD(r: *mut c_void) -> i32;
        fn DNSServiceProcessResult(r: *mut c_void) -> i32;
        fn DNSServiceRefDeallocate(r: *mut c_void);
    }
    #[derive(Default)]
    struct Got { code: Option<i32>, ips: Vec<Ipv4Addr> }
    extern "C" fn cb(_: *mut c_void, _: u32, _: u32, err: i32, _: *const c_char, kind: u16, _: u16, len: u16, data: *const c_void, _: u32, ctx: *mut c_void) {
        let g = unsafe { &mut *(ctx as *mut Got) };
        g.code = Some(err);
        if err == 0 && kind == 1 && len == 4 {
            let b = unsafe { std::slice::from_raw_parts(data as *const u8, 4) };
            g.ips.push(Ipv4Addr::new(b[0], b[1], b[2], b[3]));
        }
    }
    const INTERMEDIATES: u32 = 0x1000; // also report "no such name" straight away
    const NO_SUCH_NAME: i32 = -65538;
    const NO_SUCH_RECORD: i32 = -65554;
    let fail = |e: String| Answer { error: Some(e), ..Default::default() };
    let Ok(c) = CString::new(name) else { return fail("bad name".into()) };
    let mut got = Box::<Got>::default();
    let mut r: *mut c_void = std::ptr::null_mut();
    let at = Instant::now();
    let e = unsafe { DNSServiceQueryRecord(&mut r, INTERMEDIATES, 0, c.as_ptr(), 1, 1, cb, &mut *got as *mut Got as *mut c_void) };
    if e != 0 { return fail(format!("system lookup error {e}")); }
    let fd = unsafe { DNSServiceRefSockFD(r) };
    let mut ms = None;
    while got.code.is_none() {
        let Some(left) = timeout.checked_sub(at.elapsed()) else { break };
        let mut p = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        if unsafe { libc::poll(&mut p, 1, left.as_millis() as i32 + 1) } > 0 {
            if unsafe { DNSServiceProcessResult(r) } != 0 { break; }
            ms = Some(at.elapsed().as_secs_f64() * 1e3);
        }
    }
    unsafe { DNSServiceRefDeallocate(r) };
    match got.code {
        Some(0) => Answer { ms, rcode: Some(0), addresses: got.ips.iter().map(|i| i.to_string()).collect(), error: None },
        Some(NO_SUCH_NAME) | Some(NO_SUCH_RECORD) => Answer { ms, rcode: Some(3), ..Default::default() },
        Some(x) => fail(format!("system lookup error {x}")),
        None => fail("timeout".into()),
    }
}

/// A lookup nobody has cached: a random name that does not exist. Never use one fixed domain here:
/// filters can drop a single name while everything else works.
#[cfg(target_os = "macos")]
pub fn fresh_lookup(timeout: Duration) -> Answer {
    let mut r = crate::stats::Rng::from_clock();
    let n: String = (0..16).map(|_| (b'a' + r.below(26) as u8) as char).collect();
    account(100, 0); // sent by macOS on our behalf; close enough for the Cost card
    system_lookup(&format!("{n}.com"), timeout)
}

#[derive(Debug, Clone, Serialize)]
pub struct Honesty {
    /// Something on the path answers DNS for an address where no server exists.
    pub intercepted: bool,
    /// Made-up names get an address instead of "does not exist".
    pub rewrites_missing: bool,
    pub conclusive: bool,
}

/// Is anyone tampering with name lookups between here and the resolver?
pub fn dns_honesty(resolver: IpAddr, port: u16, timeout: Duration) -> Honesty {
    let mut r = crate::stats::Rng::from_clock();
    // 192.0.2.0/24 is reserved for documentation. Nothing lives there, so nothing should reply.
    let nowhere = IpAddr::V4(Ipv4Addr::new(192, 0, 2, 1 + r.below(250) as u8));
    let intercepted = (0..2).any(|_| resolve(nowhere, 53, "www.apple.com", timeout / 2).rcode.is_some());
    let mut made_up = || {
        let n: String = (0..18).map(|_| (b'a' + r.below(26) as u8) as char).collect();
        resolve(resolver, port, &format!("{n}.com"), timeout)
    };
    let a = [made_up(), made_up()];
    Honesty {
        intercepted,
        rewrites_missing: a.iter().all(|x| x.rcode == Some(0) && !x.addresses.is_empty()),
        conclusive: a.iter().any(|x| x.rcode.is_some()),
    }
}

/// Wake a range of local addresses so the system learns who is there. Paced, never wider than /22.
pub fn sweep(base: Ipv4Addr, prefix: u8, per_second: u32) -> io::Result<usize> {
    let prefix = prefix.clamp(22, 30);
    let mask = u32::MAX << (32 - prefix);
    let net = u32::from(base) & mask;
    let s = UdpSocket::bind("0.0.0.0:0")?;
    let gap = Duration::from_secs_f64(1.0 / per_second.clamp(10, 200) as f64);
    let mut n = 0;
    for h in 1..(!mask) {
        // Port 9 is "discard". The packet only exists to make the system ask who owns the address.
        if s.send_to(&[0], SocketAddrV4::new(Ipv4Addr::from(net + h), 9)).is_ok() { account(1, 28); n += 1; }
        std::thread::sleep(gap);
    }
    Ok(n)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stats::Rng;

    #[test]
    fn icmp_wire_format() {
        let p = echo(0x1234, 7);
        assert_eq!(checksum(&p), 0, "a packet with a correct checksum sums to zero");
        let mut ip = vec![0x45u8; 1];
        ip.resize(20, 0);
        ip[12..16].copy_from_slice(&[10, 0, 0, 1]);
        let mut reply = ip.clone();
        let mut e = p; e[0] = 0;
        reply.extend(e);
        assert_eq!(parse_reply(&reply, 0x1234), Some((7, Ipv4Addr::new(10, 0, 0, 1))));
        assert_eq!(parse_reply(&reply, 0x9999), None, "someone else's ping");
        let mut te = ip.clone();
        te.extend([11, 0, 0, 0, 0, 0, 0, 0]);
        te.extend(&ip);
        te.extend(&p[..8]);
        assert_eq!(parse_reply(&te, 0x1234).unwrap().0, 7);
    }

    #[test]
    fn hostile_packets_never_panic() {
        let mut r = Rng::new(8);
        let good = { let mut v = dns_query(5, "example.com").unwrap(); v[2] |= 0x80; v[7] = 1; v.extend([0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 9, 0, 4, 1, 2, 3, 4]); v };
        assert_eq!(dns_parse(&good, 5), Some((0, vec![Ipv4Addr::new(1, 2, 3, 4)])));
        for _ in 0..200_000 {
            let mut b = if r.below(2) == 0 { good.clone() } else { (0..r.below(80)).map(|_| r.next() as u8).collect() };
            for _ in 0..r.below(5) { if !b.is_empty() { let i = r.below(b.len()); b[i] = r.next() as u8; } }
            b.truncate(r.below(b.len() + 1));
            let _ = dns_parse(&b, 5);
            let _ = parse_reply(&b, 5);
        }
    }

    #[test]
    fn bad_names_are_refused() {
        assert!(dns_query(1, "a..b").is_none() && dns_query(1, "").is_none());
        assert!(dns_query(1, &"x".repeat(64)).is_none());
        assert!(dns_query(1, &vec!["abcdefgh"; 40].join(".")).is_none());
    }

    #[test]
    fn tcp_fallback() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let a = l.local_addr().unwrap();
        assert!(tcp(a.ip(), a.port(), Duration::from_secs(1)).ms.is_some());
        drop(l);
        assert!(tcp(a.ip(), a.port(), Duration::from_secs(1)).ms.is_some(), "a refusal proves the path works");
    }

    /// A local fake resolver: checks timing, timeouts and that replies with the wrong id are ignored.
    #[test]
    fn resolver_round_trip() {
        let s = UdpSocket::bind("127.0.0.1:0").unwrap();
        let port = s.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let mut b = [0u8; 512];
            for i in 0..2 {
                let (n, from) = s.recv_from(&mut b).unwrap();
                if i == 1 { continue; }
                let mut v = b[..n].to_vec();
                v[2] |= 0x80; v[7] = 1;
                v.extend([0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 9, 0, 4, 9, 8, 7, 6]);
                let mut forged = v.clone(); forged[0] ^= 0xff; let l = forged.len(); forged[l - 1] = 66;
                s.send_to(&forged, from).unwrap();
                std::thread::sleep(Duration::from_millis(30));
                s.send_to(&v, from).unwrap();
            }
        });
        let lo: IpAddr = "127.0.0.1".parse().unwrap();
        let a = resolve(lo, port, "example.com", Duration::from_millis(500));
        assert_eq!(a.addresses, vec!["9.8.7.6"]);
        assert!((28.0..120.0).contains(&a.ms.unwrap()), "{a:?}");
        let b = resolve(lo, port, "example.com", Duration::from_millis(150));
        assert_eq!(b.error.as_deref(), Some("timeout"));
    }
}

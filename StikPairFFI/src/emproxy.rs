//! Local EMProxy-compatible responder. The published SideStore/em_proxy v0.9.3
//! keys (keys/server_privatekey, keys/client_publickey) are public protocol
//! fixtures, never credentials or an authorization boundary. Localhost only.
//! Never forward to another socket, inspect application payloads or log keys.
use boringtun::{
    noise::{errors::WireGuardError, Tunn, TunnResult as R},
    x25519::{PublicKey, StaticSecret},
};
use std::{
    io::ErrorKind,
    net::{Ipv4Addr, UdpSocket},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const SERVER: [u8; 32] = [
    80, 143, 172, 8, 49, 36, 122, 213, 195, 171, 171, 206, 2, 39, 75, 123, 73, 152, 136, 122, 32,
    50, 29, 83, 3, 108, 224, 220, 42, 165, 196, 64,
];
const CLIENT: [u8; 32] = [
    163, 13, 53, 116, 108, 171, 129, 20, 171, 142, 89, 253, 108, 102, 250, 127, 29, 5, 193, 142,
    87, 41, 37, 76, 77, 170, 10, 67, 97, 131, 74, 67,
];
#[cfg(test)]
const TEST_CLIENT: [u8; 32] = [
    0, 130, 30, 121, 64, 239, 147, 115, 94, 0, 82, 125, 5, 96, 144, 188, 242, 98, 205, 239, 253,
    89, 152, 155, 50, 113, 137, 255, 74, 237, 230, 78,
];
#[cfg(test)]
const TEST_SERVER: [u8; 32] = [
    144, 112, 232, 122, 71, 152, 132, 27, 223, 91, 214, 189, 81, 15, 148, 10, 106, 91, 27, 141,
    183, 121, 232, 211, 141, 200, 214, 248, 52, 254, 36, 93,
];

#[repr(C)]
#[derive(Default, Debug)]
pub struct Stats {
    received: u32,
    sessions: u32,
    tcp: u32,
    udp: u32,
    sent: u32,
    rejected: u32,
    retries: u32,
    failed: u32,
}

struct Worker {
    stop: Arc<AtomicBool>,
    handle: JoinHandle<Stats>,
}
static WORKER: Mutex<Option<Worker>> = Mutex::new(None);
const HOST: (Ipv4Addr, u16) = (Ipv4Addr::LOCALHOST, 51820);

#[no_mangle]
pub extern "C" fn lc_em_start() -> i32 {
    let Ok(mut slot) = WORKER.lock() else {
        return 2;
    };
    if slot.is_some() {
        return 1;
    }
    let socket = match UdpSocket::bind(HOST) {
        Ok(s) => s,
        Err(e) if e.kind() == ErrorKind::AddrInUse => return 1,
        Err(_) => return 2,
    };
    let stop = Arc::new(AtomicBool::new(false));
    let flag = stop.clone();
    if socket
        .set_read_timeout(Some(Duration::from_millis(10)))
        .is_err()
        || socket
            .set_write_timeout(Some(Duration::from_millis(10)))
            .is_err()
    {
        return 2;
    }
    let Ok(handle) = thread::Builder::new()
        .name("LC.EMProxy".into())
        .spawn(move || serve(socket, flag))
    else {
        return 2;
    };
    *slot = Some(Worker { stop, handle });
    0
}

#[no_mangle]
pub extern "C" fn lc_em_stop() -> Stats {
    if let Ok(mut slot) = WORKER.lock() {
        if let Some(worker) = slot.take() {
            worker.stop.store(true, Ordering::Release);
            if let Ok(stats) = worker.handle.join() {
                return stats;
            }
        }
    }
    Stats {
        failed: 1,
        ..Stats::default()
    }
}

// Reverse only the two IPv4 addresses. Their sum in both IP and transport
// checksums stays unchanged. Ports remain in the original order.
fn reflect(p: &mut [u8], s: &mut Stats) -> bool {
    if p.len() < 20 || p[0] >> 4 != 4 || p[12..16] != [10, 7, 0, 10] || p[16..20] != [10, 7, 0, 1] {
        return false;
    }
    match p[9] {
        6 => s.tcp += 1,
        17 => s.udp += 1,
        _ => return false,
    }
    for i in 12..16 {
        p.swap(i, i + 4)
    }
    true
}

fn serve(socket: UdpSocket, stop: Arc<AtomicBool>) -> Stats {
    let mut stats = Stats::default();
    let mut tun = Tunn::new(
        StaticSecret::from(SERVER),
        PublicKey::from(CLIENT),
        None,
        None,
        1,
        None,
    );
    let mut wire = vec![0; 65536];
    let mut plain = vec![0; 65536 + 128];
    let mut reply = vec![0; 65536 + 128];
    let start = Instant::now();
    let mut retry_at = Duration::ZERO;
    while !stop.load(Ordering::Acquire) {
        if start.elapsed() > Duration::from_secs(60) {
            stats.failed = 1;
            break;
        }
        let (len, peer) = match socket.recv_from(&mut wire) {
            Ok(pair) => pair,
            Err(e)
                if matches!(
                    e.kind(),
                    ErrorKind::TimedOut | ErrorKind::WouldBlock | ErrorKind::Interrupted
                ) =>
            {
                continue
            }
            Err(_) => {
                stats.failed = 1;
                break;
            }
        };
        if peer.ip() != Ipv4Addr::LOCALHOST || len == 0 {
            continue;
        }
        stats.received += 1;
        let send = |b: &[u8]| socket.send_to(b, peer).ok() == Some(b.len());
        match tun.decapsulate(Some(peer.ip()), &wire[..len], &mut plain) {
            R::WriteToNetwork(b) => {
                // A verified initiation produces a response. A verified
                // response to our own re-handshake produces a keepalive.
                if (wire[0] == 1 && b.first() == Some(&2))
                    || (wire[0] == 2 && b.first() == Some(&4))
                {
                    stats.sessions += 1
                }
                if !send(b) {
                    stats.failed += 1
                }
                while let R::WriteToNetwork(next) = tun.decapsulate(None, &[], &mut plain) {
                    if !send(next) {
                        stats.failed += 1;
                        break;
                    }
                }
            }
            R::WriteToTunnelV4(p, _) => {
                if !reflect(p, &mut stats) {
                    stats.rejected += 1;
                    continue;
                }
                match tun.encapsulate(p, &mut reply) {
                    R::WriteToNetwork(b) if b.first() == Some(&4) && send(b) => stats.sent += 1,
                    _ => stats.failed += 1,
                }
            }
            // An app handoff can leave the VPN using an obsolete session.
            // Ask the standard library for a fresh handshake, at most once/5s.
            R::Err(WireGuardError::NoCurrentSession | WireGuardError::WrongIndex)
                if start.elapsed() >= retry_at =>
            {
                retry_at = start.elapsed() + Duration::from_secs(5);
                if let R::WriteToNetwork(b) = tun.format_handshake_initiation(&mut reply, true) {
                    if send(b) {
                        stats.retries += 1
                    } else {
                        stats.failed += 1
                    }
                }
            }
            R::Done => {}
            _ => stats.rejected += 1,
        }
    }
    stats
}

#[cfg(test)]
mod tests {
    use super::*;
    fn packet(proto: u8) -> Vec<u8> {
        let mut p = vec![0; 40];
        p[0] = 0x45;
        p[3] = 40;
        p[8] = 64;
        p[9] = proto;
        p[12..20].copy_from_slice(&[10, 7, 0, 10, 10, 7, 0, 1]);
        p[20..24].copy_from_slice(&[0xab, 0xcd, 0x12, 0x34]);
        p
    }
    #[test]
    fn limited_addresses() {
        let mut s = Stats::default();
        for i in [9, 15, 19] {
            let mut p = packet(6);
            p[i] = 0;
            assert!(!reflect(&mut p, &mut s))
        }
        assert_eq!(s.tcp + s.udp, 0);
    }
    #[test]
    fn localhost_roundtrip_and_restart() {
        let busy = UdpSocket::bind(HOST).unwrap();
        assert_eq!(lc_em_start(), 1);
        drop(busy);
        let client = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        client.connect(HOST).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut tun = Tunn::new(
            StaticSecret::from(TEST_CLIENT),
            PublicKey::from(TEST_SERVER),
            None,
            None,
            4,
            None,
        );
        let mut wire = [0; 4096];
        let mut dst = [0; 4096];
        for restart in [false, true] {
            assert_eq!(lc_em_start(), 0);
            assert_eq!(lc_em_start(), 1);
            for proto in [6, 17] {
                let mut p = packet(proto);
                let R::WriteToNetwork(b) = tun.encapsulate(&p, &mut dst) else {
                    panic!()
                };
                client.send(b).unwrap();
                if restart && proto == 6 {
                    let n = client.recv(&mut wire).unwrap();
                    let R::WriteToNetwork(b) = tun.decapsulate(None, &wire[..n], &mut dst) else {
                        panic!()
                    };
                    client.send(b).unwrap();
                    // Responder switches sessions on the initiator’s first keepalive.
                    let n = client.recv(&mut wire).unwrap();
                    assert!(matches!(
                        tun.decapsulate(None, &wire[..n], &mut dst),
                        R::Done
                    ));
                    let R::WriteToNetwork(b) = tun.encapsulate(&p, &mut dst) else {
                        panic!()
                    };
                    client.send(b).unwrap();
                }
                loop {
                    let n = client.recv(&mut wire).unwrap();
                    match tun.decapsulate(None, &wire[..n], &mut dst) {
                        R::WriteToNetwork(b) => {
                            client.send(b).unwrap();
                            while let R::WriteToNetwork(next) = tun.decapsulate(None, &[], &mut dst)
                            {
                                client.send(next).unwrap();
                            }
                        }
                        R::WriteToTunnelV4(data, _) => {
                            p.swap(15, 19);
                            assert_eq!(p, data);
                            break;
                        }
                        R::Done => (),
                        _ => panic!(),
                    }
                }
            }
            let s = lc_em_stop();
            assert_eq!(
                (s.tcp, s.udp, s.sessions, s.sent, s.failed, s.retries),
                (1, 1, 1, 2, 0, u32::from(restart)),
                "{s:?}"
            );
            drop(UdpSocket::bind(HOST).unwrap());
        }
    }
}

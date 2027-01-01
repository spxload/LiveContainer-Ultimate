// Diagnostic only. Use existing authorization, never initiate pairing.
// Keep all service objects and profile payloads inside one short-lived runtime.
use idevice::{
    misagent::MisagentClient,
    remote_pairing::{
        connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
    },
    rsd::RsdHandshake,
    tcp::adapter::Adapter,
};
use std::{
    net::Ipv4Addr,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, UNIX_EPOCH},
};
use tokio::net::TcpStream;

const RECORD: i32 = -1;
const TCP: i32 = -2;
const HELLO: i32 = -3;
const VERIFY: i32 = -4;
const TUNNEL: i32 = -5;
const RSD: i32 = -6;
const SERVICE: i32 = -7;
const COPY: i32 = -8;
const TIMEOUT: i32 = -9;
const INTERNAL: i32 = -10;
const CANCELLED: i32 = -11;

static GENERATION: AtomicU64 = AtomicU64::new(0);
#[no_mangle]
pub extern "C" fn stikpair_profile_generation() -> u64 {
    GENERATION.load(Ordering::SeqCst)
}
#[no_mangle]
pub extern "C" fn stikpair_cancel_profile_check() {
    GENERATION.fetch_add(1, Ordering::SeqCst);
}

// Diagnostic dates only. Never treat embedded XML as proof of signature,
// installation or selection of a particular profile by iOS.
fn metadata(bytes: &[u8]) -> Option<(String, String, i64)> {
    if bytes.len() > 2_097_152 {
        return None;
    }
    let start = bytes.windows(5).position(|w| w == b"<?xml")?;
    let xml = &bytes[start..];
    let end = xml.windows(8).position(|w| w == b"</plist>")? + 8;
    let dict: plist::Dictionary = plist::from_bytes(&xml[..end]).ok()?;
    let ent = dict.get("Entitlements")?.as_dictionary()?;
    let id = ent.get("application-identifier")?.as_string()?;
    let team = ent
        .get("com.apple.developer.team-identifier")?
        .as_string()?;
    if id.contains('*') || !id.contains('.') || team.is_empty() {
        return None;
    }
    let expires: std::time::SystemTime = dict.get("ExpirationDate")?.as_date()?.into();
    Some((
        id.into(),
        team.into(),
        expires
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_secs()
            .try_into()
            .ok()?,
    ))
}

// Preserve the caller's ordering, including apps sharing a profile.
// Never infer which of several matching profiles iOS will choose.
fn dates(templates: &[u8], count: usize, profiles: &[Vec<u8>]) -> Result<Vec<i64>, i32> {
    let list: plist::Value = plist::from_bytes(templates).map_err(|_| INTERNAL)?;
    let entries = list
        .as_array()
        .filter(|a| a.len() == count)
        .ok_or(INTERNAL)?;
    let observed: Vec<_> = profiles.iter().filter_map(|p| metadata(p)).collect();
    Ok(entries
        .iter()
        .map(|value| {
            let Some((id, team, _)) = value.as_data().and_then(metadata) else {
                return 0;
            };
            let mut matches = observed.iter().filter(|(a, t, _)| a == &id && t == &team);
            match (matches.next(), matches.next()) {
                (None, _) => 0,
                (Some(entry), None) => entry.2,
                _ => -1,
            }
        })
        .collect())
}

async fn read(
    stage: &std::cell::Cell<i32>,
    ip: Ipv4Addr,
    port: u16,
    data: &[u8],
) -> Result<Vec<Vec<u8>>, i32> {
    let mut record = RpPairingFile::from_bytes(data).map_err(|_| RECORD)?;
    stage.set(TCP);
    let stream = TcpStream::connect((ip, port)).await.map_err(|_| TCP)?;
    let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), "LiveContainer");
    // Do not call rpc.connect(): it falls back to the interactive pair flow.
    stage.set(HELLO);
    rpc.attempt_pair_verify().await.map_err(|_| HELLO)?;
    stage.set(VERIFY);
    rpc.validate_pairing(&mut record)
        .await
        .map_err(|_| VERIFY)?;
    // Same setup as idevice 7bd551c ffi/src/tunnel_provider.rs::finish_tunnel.
    stage.set(TUNNEL);
    let port = rpc.create_tcp_listener().await.map_err(|_| TUNNEL)?;
    let stream = TcpStream::connect((ip, port)).await.map_err(|_| TUNNEL)?;
    let tunnel = connect_tls_psk_tunnel_native(stream, rpc.encryption_key())
        .await
        .map_err(|_| TUNNEL)?;
    let client = tunnel.info.client_address.parse().map_err(|_| TUNNEL)?;
    let server = tunnel.info.server_address.parse().map_err(|_| TUNNEL)?;
    let mtu = tunnel.info.mtu as usize;
    let rsd = tunnel.info.server_rsd_port;
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client, server);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut handle = adapter.to_async_handle();
    stage.set(RSD);
    let stream = handle.connect(rsd).await.map_err(|_| RSD)?;
    let mut handshake = RsdHandshake::new(stream).await.map_err(|_| RSD)?;
    stage.set(SERVICE);
    let mut agent = handshake
        .connect::<MisagentClient>(&mut handle)
        .await
        .map_err(|_| SERVICE)?;
    stage.set(COPY);
    agent.copy_all().await.map_err(|_| COPY)
}

async fn bounded<T>(
    generation: u64,
    work: impl std::future::Future<Output = Result<T, i32>>,
) -> Result<T, i32> {
    if generation != stikpair_profile_generation() {
        return Err(CANCELLED);
    }
    tokio::select! {
        biased;
        _ = async {
            while generation == stikpair_profile_generation() {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        } => Err(CANCELLED),
        result = tokio::time::timeout(Duration::from_secs(8),work) => result.map_err(|_| TIMEOUT)?,
    }
}

/// # Safety
/// Input buffers must remain readable for the call. expiries must have
/// exclusive capacity for count i64s. IPv4 is host order.
#[no_mangle]
pub unsafe extern "C" fn stikpair_profile_count(
    ip: u32,
    port: u16,
    data: *const u8,
    len: usize,
    templates: *const u8,
    templates_len: usize,
    expiries: *mut i64,
    count: usize,
    generation: u64,
) -> i32 {
    if expiries.is_null() || !(1..=16).contains(&count) {
        return INTERNAL;
    }
    let output = std::slice::from_raw_parts_mut(expiries, count);
    output.fill(0);
    if port == 0 || data.is_null() || !(1..=65536).contains(&len) {
        return RECORD;
    }
    if templates.is_null() || !(1..=12_582_912).contains(&templates_len) {
        return INTERNAL;
    }
    let data = std::slice::from_raw_parts(data, len);
    let templates = std::slice::from_raw_parts(templates, templates_len);
    std::panic::catch_unwind(|| {
        // A Swift worker thread can have a small stack. Never move large
        // tunnel futures across its stack, even in unoptimized builds.
        let (total, when) = std::thread::scope(|scope| {
            std::thread::Builder::new()
                .stack_size(4 * 1024 * 1024)
                .spawn_scoped(scope, move || {
                    // Upstream may trace a full record in debug builds. Silence it here.
                    let _silence = tracing::subscriber::set_default(
                        tracing::subscriber::NoSubscriber::default(),
                    );
                    let rt = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|_| INTERNAL)?;
                    let local = tokio::task::LocalSet::new();
                    let stage = std::cell::Cell::new(RECORD);
                    let profiles = local
                        .block_on(
                            &rt,
                            bounded(generation, Box::pin(read(&stage, ip.into(), port, data))),
                        )
                        .map_err(|e| if e == TIMEOUT { stage.get() - 100 } else { e })?;
                    let total = i32::try_from(profiles.len()).map_err(|_| INTERNAL)?;
                    Ok::<_, i32>((total, dates(templates, count, &profiles)?))
                })
                .map_err(|_| INTERNAL)?
                .join()
                .map_err(|_| INTERNAL)?
        })?;
        Ok::<_, i32>((total, when))
    })
    .unwrap_or(Err(INTERNAL))
    .map(|(total, when)| {
        output.copy_from_slice(&when);
        total
    })
    .unwrap_or_else(|code| code)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(id: &str, team: &str, year: u16) -> Vec<u8> {
        format!(
            r#"fixture<?xml version="1.0"?><plist version="1.0"><dict>
        <key>Entitlements</key><dict><key>application-identifier</key><string>{id}</string>
        <key>com.apple.developer.team-identifier</key><string>{team}</string></dict>
        <key>ExpirationDate</key><date>{year}-01-01T00:00:00Z</date></dict></plist>fixture"#
        )
        .into_bytes()
    }
    #[test]
    fn ordered_components() {
        let components = ["A.host", "A.live", "A.share", "A.widget", "A.launch"];
        let mut bytes = Vec::new();
        let input = plist::Value::Array(
            components
                .iter()
                .map(|id| plist::Value::Data(sample(id, "A", 2025)))
                .collect(),
        );
        input.to_writer_binary(&mut bytes).unwrap();
        let list = vec![
            sample("A.live", "A", 2027),
            sample("A.host", "A", 2026),
            sample("A.share", "B", 2028),
            sample("A.widget", "A", 2028),
            sample("A.widget", "A", 2029),
        ];
        assert_eq!(
            dates(&bytes, 5, &list).unwrap(),
            vec![1767225600, 1798761600, 0, -1, 0]
        );
        assert_eq!(dates(&bytes, 4, &list), Err(INTERNAL));
    }
    #[test]
    fn shared_or_unreadable() {
        let host = plist::Value::Data(sample("A.host", "A", 2025));
        let input = plist::Value::Array(vec![
            host.clone(),
            host,
            plist::Value::Data(vec![]),
            plist::Value::Data(sample("A.*", "A", 2025)),
        ]);
        let mut bytes = Vec::new();
        input.to_writer_binary(&mut bytes).unwrap();
        assert_eq!(
            dates(&bytes, 4, &[sample("A.host", "A", 2027)]).unwrap(),
            vec![1798761600, 1798761600, 0, 0]
        );
    }
    #[test]
    fn malformed_record_stops_before_tcp() {
        let bad = b"invalid";
        let mut expiry = [99i64; 5];
        let code = unsafe {
            stikpair_profile_count(
                0,
                62027,
                bad.as_ptr(),
                bad.len(),
                bad.as_ptr(),
                bad.len(),
                expiry.as_mut_ptr(),
                5,
                stikpair_profile_generation(),
            )
        };
        assert_eq!((code, expiry), (RECORD, [0; 5]));
    }
    #[test]
    fn invalid_buffer_stops_at_ffi() {
        let mut expiry = 99;
        let code = unsafe {
            stikpair_profile_count(
                0,
                0,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                &mut expiry,
                1,
                0,
            )
        };
        assert_eq!((code, expiry), (RECORD, 0));
    }
    #[tokio::test]
    async fn stale_generation_cannot_start() {
        let result = bounded(stikpair_profile_generation().wrapping_sub(1), async {
            panic!("must not poll");
            #[allow(unreachable_code)]
            Ok(())
        })
        .await;
        assert_eq!(result, Err(CANCELLED));
    }
    #[tokio::test]
    async fn bubbles_up_stage_errors() {
        for err in [RECORD, TCP, HELLO, VERIFY, TUNNEL, RSD, SERVICE, COPY] {
            assert_eq!(
                bounded(stikpair_profile_generation(), async { Err::<(), _>(err) }).await,
                Err(err)
            );
        }
    }
    #[tokio::test]
    async fn deadline_terminates_pending_work() {
        let work = std::future::pending::<Result<(), i32>>();
        assert_eq!(
            bounded(stikpair_profile_generation(), work).await,
            Err(TIMEOUT)
        );
    }
}

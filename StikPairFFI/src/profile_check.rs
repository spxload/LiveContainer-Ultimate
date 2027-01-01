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
struct Metadata {
    id: String,
    team: String,
    expiry: i64,
    entitlements: plist::Dictionary,
    certificates: Vec<Vec<u8>>,
}

fn metadata(bytes: &[u8]) -> Option<Metadata> {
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
    let certificates = dict
        .get("DeveloperCertificates")
        .and_then(plist::Value::as_array)
        .into_iter()
        .flatten()
        .take(32)
        .filter_map(plist::Value::as_data)
        .filter(|bytes| !bytes.is_empty())
        .map(|bytes| bytes.to_vec())
        .collect();
    Some(Metadata {
        id: id.into(),
        team: team.into(),
        entitlements: ent.clone(),
        certificates,
        expiry: expires
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_secs()
            .try_into()
            .ok()?,
    })
}

// Return aggregate counts only, preserving order even for shared profiles.
// A non-expired record is still subject to the full SideStore validation.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ProfileSummary {
    expires: i64,
    total: u32,
    expired: u32,
    repeated: u32,
    remaining: u32,
    earliest: i64,
    latest: i64,
    template_valid: u32,
    embedded_copy: u32,
    matching_entitlements: u32,
    common_certificate: u32,
}

fn summaries(
    templates: &[u8],
    count: usize,
    profiles: &[Vec<u8>],
    now: i64,
) -> Result<Vec<ProfileSummary>, i32> {
    let list: plist::Value = plist::from_bytes(templates).map_err(|_| INTERNAL)?;
    let entries = list
        .as_array()
        .filter(|a| a.len() == count)
        .ok_or(INTERNAL)?;
    if profiles.len() > 1024 {
        return Err(INTERNAL);
    }
    let observed: Vec<_> = profiles
        .iter()
        .filter_map(|p| Some((metadata(p)?, p.as_slice())))
        .collect();
    Ok(entries
        .iter()
        .map(|value| {
            let mut summary = ProfileSummary::default();
            let Some(template) = value.as_data().and_then(metadata) else {
                return summary;
            };
            summary.template_valid = 1;
            let mut distinct = std::collections::HashSet::new();
            for (item, raw) in &observed {
                if item.id != template.id || item.team != template.team {
                    continue;
                }
                summary.total += 1;
                if !distinct.insert(*raw) {
                    summary.repeated += 1;
                } else if item.expiry <= now {
                    summary.expired += 1;
                } else {
                    summary.remaining += 1;
                    // Diagnostic comparisons only. None select a profile or authorize writes.
                    summary.expires = if summary.remaining == 1 {
                        item.expiry
                    } else {
                        -1
                    };
                    summary.earliest = if summary.remaining == 1 {
                        item.expiry
                    } else {
                        summary.earliest.min(item.expiry)
                    };
                    summary.latest = summary.latest.max(item.expiry);
                    summary.embedded_copy += u32::from(value.as_data() == Some(*raw));
                    summary.matching_entitlements +=
                        u32::from(template.entitlements == item.entitlements);
                    summary.common_certificate += u32::from(
                        template
                            .certificates
                            .iter()
                            .any(|c| item.certificates.contains(c)),
                    );
                }
            }
            summary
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
/// exclusive capacity for count ProfileSummary values. IPv4 is host order.
#[no_mangle]
pub unsafe extern "C" fn stikpair_profile_summary(
    ip: u32,
    port: u16,
    data: *const u8,
    len: usize,
    templates: *const u8,
    templates_len: usize,
    expiries: *mut ProfileSummary,
    count: usize,
    generation: u64,
) -> i32 {
    if expiries.is_null() || !(1..=16).contains(&count) {
        return INTERNAL;
    }
    let output = std::slice::from_raw_parts_mut(expiries, count);
    output.fill(ProfileSummary::default());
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
                    let now = std::time::SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .map_err(|_| INTERNAL)?
                        .as_secs() as i64;
                    Ok::<_, i32>((total, summaries(templates, count, &profiles, now)?))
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

    fn dates(templates: &[u8], count: usize, profiles: &[Vec<u8>]) -> Result<Vec<i64>, i32> {
        Ok(summaries(templates, count, profiles, 0)?
            .into_iter()
            .map(|x| x.expires)
            .collect())
    }

    #[test]
    fn nineteen_records_five_components() {
        let mut input = vec![];
        let mut installed = vec![];
        for id in ["A.host", "A.launch", "A.live", "A.widget", "A.share"] {
            input.push(plist::Value::Data(sample(id, "A", 2026)));
            installed.push(sample(id, "A", 2026));
            installed.push(sample(id, "A", 2027));
            installed.push(sample(id, "A", 2027));
        }
        installed.extend([
            sample("A.host", "B", 2028),
            sample("A.else", "A", 2028),
            sample("A.live", "A", 2028),
            sample("A.*", "A", 2028),
        ]);
        let mut bytes = vec![];
        plist::Value::Array(input)
            .to_writer_binary(&mut bytes)
            .unwrap();
        assert_eq!(installed.len(), 19);
        let before = summaries(&bytes, 5, &installed, 0).unwrap();
        assert_eq!(before[2].embedded_copy, 1);
        assert_eq!(before[2].matching_entitlements, 3);
        assert_eq!(before[2].common_certificate, 0);
        let result = summaries(&bytes, 5, &installed, 1767225600).unwrap();
        assert_eq!(
            result[0],
            ProfileSummary {
                expires: 1798761600,
                total: 3,
                expired: 1,
                repeated: 1,
                remaining: 1,
                template_valid: 1,
                earliest: 1798761600,
                latest: 1798761600,
                matching_entitlements: 1,
                ..Default::default()
            }
        );
        assert_eq!(
            result[2],
            ProfileSummary {
                expires: -1,
                total: 4,
                expired: 1,
                repeated: 1,
                remaining: 2,
                template_valid: 1,
                earliest: 1798761600,
                latest: 1830297600,
                matching_entitlements: 2,
                ..Default::default()
            }
        );
        installed.reverse();
        assert_eq!(
            result,
            summaries(&bytes, 5, &installed, 1767225600).unwrap()
        );
        assert!(summaries(&bytes, 5, &installed, 1893456000)
            .unwrap()
            .iter()
            .all(|p| p.remaining == 0 && p.expires == 0));
    }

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
        let mut expiry = [ProfileSummary {
            expires: 99,
            ..Default::default()
        }; 5];
        let code = unsafe {
            stikpair_profile_summary(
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
        assert_eq!((code, expiry), (RECORD, [ProfileSummary::default(); 5]));
    }
    #[test]
    fn invalid_buffer_stops_at_ffi() {
        let mut expiry = ProfileSummary {
            expires: 99,
            ..Default::default()
        };
        let code = unsafe {
            stikpair_profile_summary(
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
        assert_eq!((code, expiry), (RECORD, ProfileSummary::default()));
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

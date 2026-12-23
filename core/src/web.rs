//! Mini-serveur de l'installation sans VPN : iOS vient chercher la fiche de l'app et
//! l'IPA signée dans l'iPhone lui-même (lien itms-services).
//!
//! N'écoute que sur 127.0.0.1 et ::1 : rien n'est visible du réseau. En https, avec un
//! certificat signé par l'autorité créée sur cet iPhone (voir [`create_authority`]).

use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

use rcgen::{
    BasicConstraints, CertificateParams, CidrSubnet, DnType, ExtendedKeyUsagePurpose, GeneralSubtree, IsCa, Issuer, KeyPair, KeyUsagePurpose, NameConstraints,
};
use rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncSeekExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use tokio_rustls::TlsAcceptor;
use tracing::{debug, info};

use crate::{Result, err};

/// Autorité propre à cet iPhone : certificat puis clé privée, en PEM. Elle ne peut
/// certifier que « localhost » (contrainte de nom) : même volée, elle ne permet pas
/// d'imiter un site.
pub fn create_authority() -> Result<String> {
    let fail = |e: rcgen::Error| err("Création du certificat", e);
    let mut params = CertificateParams::default();
    params.distinguished_name.push(DnType::CommonName, "Solo (cet iPhone)");
    params.distinguished_name.push(DnType::OrganizationName, "Solo");
    params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
    params.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    params.name_constraints = Some(NameConstraints {
        permitted_subtrees: vec![GeneralSubtree::DnsName("localhost".into())],
        excluded_subtrees: vec![
            GeneralSubtree::IpAddress(CidrSubnet::V4([0; 4], [0; 4])),
            GeneralSubtree::IpAddress(CidrSubnet::V6([0; 16], [0; 16])),
        ],
    });
    let now = time::OffsetDateTime::now_utc();
    params.not_before = now - time::Duration::days(1);
    params.not_after = now + time::Duration::days(3650);
    let key = KeyPair::generate().map_err(fail)?;
    let cert = params.self_signed(&key).map_err(fail)?;
    Ok(format!("{}\n{}", cert.pem(), key.serialize_pem()))
}

/// Configuration https pour « localhost », avec un certificat neuf de 30 jours.
fn tls(authority: &str) -> Result<TlsAcceptor> {
    let fail = |e: rcgen::Error| err("Certificat du serveur", e);
    let start = authority.find("-----BEGIN PRIVATE KEY-----").ok_or("Certificat du serveur : clé absente")?;
    let ca_key = KeyPair::from_pem(&authority[start..]).map_err(fail)?;
    let issuer = Issuer::from_ca_cert_pem(&authority[..start], ca_key).map_err(fail)?;
    let mut params = CertificateParams::new(vec!["localhost".to_string()]).map_err(fail)?;
    params.distinguished_name.push(DnType::CommonName, "localhost");
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    params.use_authority_key_identifier_extension = true;
    let now = time::OffsetDateTime::now_utc();
    params.not_before = now - time::Duration::days(1);
    params.not_after = now + time::Duration::days(30);
    let key = KeyPair::generate().map_err(fail)?;
    let cert = params.signed_by(&key, &issuer).map_err(fail)?;
    let mut config = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(|e| err("https", e))?
        .with_no_client_auth()
        .with_single_cert(vec![cert.der().clone()], PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der())))
        .map_err(|e| err("https", e))?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(TlsAcceptor::from(Arc::new(config)))
}

#[derive(Clone)]
enum Content {
    Bytes(Arc<Vec<u8>>),
    File(PathBuf),
}

struct Page {
    kind: String,
    content: Content,
    /// Octets envoyés (None : jamais demandé), et vrai une fois envoyé jusqu'au bout.
    sent: Option<u64>,
    total: u64,
    done: bool,
}

type Pages = Arc<Mutex<HashMap<String, Page>>>;

pub struct WebServer {
    pub port: u16,
    pages: Pages,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl WebServer {
    /// `authority` : https avec cette autorité ; `None` : http simple.
    pub async fn start(authority: Option<&str>) -> Result<Self> {
        let tls = authority.map(tls).transpose()?;
        let v4 = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(|e| err("Serveur local", e))?;
        let port = v4.local_addr().map_err(|e| err("Serveur local", e))?.port();
        let mut listeners = vec![v4];
        // « localhost » peut aussi désigner ::1.
        if let Ok(v6) = TcpListener::bind(SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), port)).await {
            listeners.push(v6);
        }
        let pages: Pages = Arc::default();
        let tasks = listeners.into_iter().map(|l| tokio::spawn(accept(l, tls.clone(), pages.clone()))).collect();
        info!("Serveur local ouvert sur le port {port} ({})", if authority.is_some() { "https" } else { "http" });
        Ok(Self { port, pages, tasks })
    }

    pub fn serve_bytes(&self, path: &str, kind: &str, bytes: Vec<u8>) {
        self.insert(path, kind, Content::Bytes(Arc::new(bytes)));
    }

    pub fn serve_file(&self, path: &str, kind: &str, file: PathBuf) {
        self.insert(path, kind, Content::File(file));
    }

    fn insert(&self, path: &str, kind: &str, content: Content) {
        self.pages.lock().unwrap().insert(path.to_string(), Page { kind: kind.replace(['\r', '\n'], ""), content, sent: None, total: 0, done: false });
    }

    /// -1 : jamais demandé ; 0…1 : en cours ; 2 : envoyé jusqu'au bout.
    pub fn progress(&self, path: &str) -> f64 {
        self.pages.lock().unwrap().get(path).map_or(-1.0, |p| match p.sent {
            None => -1.0,
            Some(_) if p.done => 2.0,
            Some(sent) => (sent as f64 / p.total.max(1) as f64).min(1.0),
        })
    }
}

impl Drop for WebServer {
    fn drop(&mut self) {
        self.tasks.iter().for_each(|t| t.abort());
    }
}

async fn accept(listener: TcpListener, tls: Option<TlsAcceptor>, pages: Pages) {
    // Les connexions s'arrêtent avec le serveur.
    let mut connections = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            Ok((stream, _)) = listener.accept() => {
                let (tls, pages) = (tls.clone(), pages.clone());
                connections.spawn(async move {
                    if let Err(e) = connection(stream, tls, pages).await { debug!("Serveur local : {e}") }
                });
            }
            Some(_) = connections.join_next() => {}
            else => tokio::time::sleep(Duration::from_millis(100)).await,
        }
    }
}

async fn connection(stream: TcpStream, tls: Option<TlsAcceptor>, pages: Pages) -> std::io::Result<()> {
    let _ = stream.set_nodelay(true);
    match tls {
        Some(tls) => {
            let mut stream = tokio::time::timeout(Duration::from_secs(15), tls.accept(stream)).await??;
            requests(&mut stream, &pages).await?;
            stream.shutdown().await
        }
        None => {
            let mut stream = stream;
            requests(&mut stream, &pages).await?;
            stream.shutdown().await
        }
    }
}

/// Répond aux requêtes d'une connexion, l'une après l'autre.
async fn requests<S: AsyncRead + AsyncWrite + Unpin>(stream: &mut S, pages: &Pages) -> std::io::Result<()> {
    let mut buffer = Vec::new();
    loop {
        let end = loop {
            if let Some(i) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
                break i + 4;
            }
            let mut chunk = [0u8; 4096];
            let n = tokio::time::timeout(Duration::from_secs(60), stream.read(&mut chunk)).await??;
            if n == 0 || buffer.len() > 32 * 1024 {
                return Ok(());
            }
            buffer.extend_from_slice(&chunk[..n]);
        };
        let head = String::from_utf8_lossy(&buffer[..end]).into_owned();
        buffer.drain(..end);
        let mut lines = head.split("\r\n");
        let mut first = lines.next().unwrap_or_default().split(' ');
        let (method, target) = (first.next().unwrap_or_default(), first.next().unwrap_or_default());
        let header = |name: &str| head.split("\r\n").skip(1).filter_map(|l| l.split_once(':')).find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.trim().to_string());
        let close = header("connection").is_some_and(|v| v.eq_ignore_ascii_case("close"));
        let path = target.split('?').next().unwrap_or_default();
        info!("Serveur local : {method} {}", path.rsplit('/').next().unwrap_or_default());
        if method != "GET" && method != "HEAD" {
            return stream.write_all(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
        }
        let found = pages.lock().unwrap().get(path).map(|p| (p.kind.clone(), p.content.clone()));
        let Some((kind, content)) = found else {
            stream.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").await?;
            if close {
                return Ok(());
            }
            continue;
        };
        let mut file = match &content {
            Content::File(path) => Some(tokio::fs::File::open(path).await?),
            Content::Bytes(_) => None,
        };
        let total = match (&content, &file) {
            (Content::Bytes(b), _) => b.len() as u64,
            (_, Some(f)) => f.metadata().await?.len(),
            _ => 0,
        };
        let (status, from, to) = match header("range") {
            None => ("200 OK", 0, total),
            Some(text) => match range(&text, total) {
                Some((from, to)) => ("206 Partial Content", from, to),
                None => {
                    let answer = format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\n\r\n");
                    stream.write_all(answer.as_bytes()).await?;
                    if close {
                        return Ok(());
                    }
                    continue;
                }
            },
        };
        let mut answer = format!(
            "HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\n",
            to - from
        );
        if status.starts_with("206") {
            answer += &format!("Content-Range: bytes {from}-{}/{total}\r\n", to - 1);
        }
        stream.write_all((answer + "\r\n").as_bytes()).await?;
        if method == "GET" {
            // Un morceau demandé au début ou à la fin (vérification) ne compte pas comme tout le fichier.
            let advance = |more: u64, end: bool| {
                if let Some(page) = pages.lock().unwrap().get_mut(path) {
                    let sent = page.sent.unwrap_or(0) + more;
                    page.sent = Some(sent);
                    page.total = total;
                    page.done |= end && to == total && sent >= total;
                }
            };
            advance(0, false);
            match (&content, &mut file) {
                (Content::Bytes(b), _) => {
                    stream.write_all(&b[from as usize..to as usize]).await?;
                    advance(to - from, false);
                }
                (_, Some(file)) => {
                    file.seek(std::io::SeekFrom::Start(from)).await?;
                    let mut chunk = vec![0u8; 128 * 1024];
                    let mut at = from;
                    while at < to {
                        let want = chunk.len().min((to - at) as usize);
                        let n = file.read(&mut chunk[..want]).await?;
                        if n == 0 {
                            return Err(std::io::ErrorKind::UnexpectedEof.into());
                        }
                        stream.write_all(&chunk[..n]).await?;
                        at += n as u64;
                        advance(n as u64, false);
                    }
                }
                _ => {}
            }
            stream.flush().await?;
            advance(0, true);
        }
        stream.flush().await?;
        if close {
            return Ok(());
        }
    }
}

/// « bytes=10-19 », « bytes=10- » ou « bytes=-5 » : début inclus, fin exclue.
fn range(text: &str, total: u64) -> Option<(u64, u64)> {
    let (a, b) = text.trim().strip_prefix("bytes=")?.split_once('-')?;
    let (from, to) = match (a.trim(), b.trim()) {
        ("", last) => (total.saturating_sub(last.parse().ok()?), total),
        (first, "") => (first.parse().ok()?, total),
        (first, last) => (first.parse().ok()?, last.parse::<u64>().ok()?.saturating_add(1).min(total)),
    };
    (from < to).then_some((from, to))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges() {
        assert_eq!(range("bytes=0-9", 100), Some((0, 10)));
        assert_eq!(range("bytes=90-", 100), Some((90, 100)));
        assert_eq!(range("bytes=-5", 100), Some((95, 100)));
        assert_eq!(range("bytes=50-999", 100), Some((50, 100)));
        assert_eq!(range("bytes=100-", 100), None);
        assert_eq!(range("bytes=9-3", 100), None);
        assert_eq!(range("octets", 100), None);
    }

    /// Client https qui ne fait confiance qu'à l'autorité donnée.
    async fn get(server: &WebServer, authority: &str, name: &str, request: &str) -> std::io::Result<Vec<u8>> {
        let start = authority.find("-----BEGIN PRIVATE KEY-----").unwrap();
        let der = {
            use rustls::pki_types::pem::PemObject;
            rustls::pki_types::CertificateDer::from_pem_slice(authority[..start].as_bytes()).unwrap()
        };
        let mut roots = rustls::RootCertStore::empty();
        roots.add(der).unwrap();
        let config = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(roots)
            .with_no_client_auth();
        let tcp = TcpStream::connect(("127.0.0.1", server.port)).await?;
        let name = rustls::pki_types::ServerName::try_from(name.to_string()).unwrap();
        let mut stream = tokio_rustls::TlsConnector::from(Arc::new(config)).connect(name, tcp).await?;
        stream.write_all(request.as_bytes()).await?;
        let mut answer = Vec::new();
        stream.read_to_end(&mut answer).await?;
        Ok(answer)
    }

    #[tokio::test]
    async fn https_file_and_range() {
        let authority = create_authority().unwrap();
        let server = WebServer::start(Some(&authority)).await.unwrap();
        let file = std::env::temp_dir().join(format!("solo-web-{}.ipa", server.port));
        let data: Vec<u8> = (0..700_000u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(&file, &data).unwrap();
        server.serve_file("/x/app.ipa", "application/octet-stream", file.clone());
        assert_eq!(server.progress("/x/app.ipa"), -1.0);

        let part = get(&server, &authority, "localhost", "GET /x/app.ipa HTTP/1.1\r\nRange: bytes=10-19\r\nConnection: close\r\n\r\n").await.unwrap();
        assert!(part.starts_with(b"HTTP/1.1 206"));
        assert!(part.ends_with(&data[10..20]));
        assert!(server.progress("/x/app.ipa") < 0.01);

        // Vérifier la fin du fichier n'est pas l'avoir reçu.
        get(&server, &authority, "localhost", "GET /x/app.ipa HTTP/1.1\r\nRange: bytes=-5\r\nConnection: close\r\n\r\n").await.unwrap();
        assert!(server.progress("/x/app.ipa") < 0.01);

        let head = get(&server, &authority, "localhost", "HEAD /x/app.ipa HTTP/1.1\r\nConnection: close\r\n\r\n").await.unwrap();
        assert!(head.ends_with(b"\r\n\r\n") && String::from_utf8_lossy(&head).contains("Content-Length: 700000"));

        let all = get(&server, &authority, "localhost", "GET /x/app.ipa HTTP/1.1\r\nConnection: close\r\n\r\n").await.unwrap();
        assert!(all.ends_with(&data));
        assert_eq!(server.progress("/x/app.ipa"), 2.0);

        let missing = get(&server, &authority, "localhost", "GET /autre HTTP/1.1\r\nConnection: close\r\n\r\n").await.unwrap();
        assert!(missing.starts_with(b"HTTP/1.1 404"));
        let _ = std::fs::remove_file(file);
    }

    #[tokio::test]
    async fn another_authority_is_refused() {
        let server = WebServer::start(Some(&create_authority().unwrap())).await.unwrap();
        let other = create_authority().unwrap();
        assert!(get(&server, &other, "localhost", "GET / HTTP/1.1\r\n\r\n").await.is_err());
    }

    #[tokio::test]
    async fn port_closes_with_server() {
        let server = WebServer::start(None).await.unwrap();
        let port = server.port;
        TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        drop(server);
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(TcpStream::connect(("127.0.0.1", port)).await.is_err());
    }
}

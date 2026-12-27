//! Cœur de Sideload Local.
//!
//! - tunnel Remote Pairing vers l'iPhone (même fichier d'appairage que GPS Local) ;
//! - connexion à l'identifiant Apple, certificat et profils (isideload) ;
//! - signature de l'IPA, puis installation par AFC + installation_proxy à
//!   travers RSD (seul chemin accepté par le réseau depuis iOS 27).

pub mod appdata;
pub mod custom;
pub mod customize;
pub mod ffi;
pub mod jit;
pub mod journal;
pub mod local_pairing;
pub mod location;
pub mod telegram;
pub mod web;
pub mod tweaks;

use tracing::{info, warn};

use std::{net::SocketAddr, path::PathBuf, time::Duration};

use idevice::{
    installation_proxy::InstallationProxyClient,
    misagent::MisagentClient,
    springboardservices::SpringBoardServicesClient,
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native},
    rsd::RsdHandshake,
    tcp::handle::AdapterHandle,
    RsdService,
};
use isideload::{
    anisette::remote_v3::RemoteV3AnisetteProvider,
    auth::apple_account::AppleAccount,
    dev::{app_ids::AppIdsApi, certificates::CertificatesApi, developer_session::DeveloperSession, devices::DevicesApi, teams::{DeveloperTeam, TeamsApi}},
    sideload::{
        SideloaderBuilder, TeamSelection,
        builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior},
    },
    util::{
        callbacks::{ExtensionsBehaviorCallbackBox, MaxCertsCallbackBox, TwoFactorCallback},
        fs_storage::FsStorage,
    },
};

pub use isideload::auth::apple_account::{TwoFactorCallbackParams, TwoFactorCallbackResponse};
pub use isideload::dev::certificates::DevelopmentCertificate;

/// Nom d'hôte de l'appairage Remote Pairing, partagé avec GPS Local.
pub const PAIRING_HOST: &str = "GPSLocal";
/// Nom de « machine » affiché sur le certificat dans le compte Apple.
pub const MACHINE_NAME: &str = "Sideload Local";
pub const DEFAULT_ANISETTE_URL: &str = "https://ani.iloader.app";

pub type Result<T> = std::result::Result<T, String>;

fn err(step: &str, e: impl std::fmt::Display) -> String {
    let message = format!("{step} : {e}");
    warn!("ÉCHEC {message}");
    message
}

/// Contenu de GPSLocal-iPhone.plist (créé par gpslocal-pair).
#[derive(Clone)]
pub struct DevicePairing {
    pub remote_pairing: Vec<u8>,
    pub udid: String,
    pub port: u16,
    /// Numéro unique de la puce (image développeur, pour JIT).
    pub ecid: Option<u64>,
}

impl DevicePairing {
    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let value: plist::Value = plist::from_bytes(bytes).map_err(|e| err("Fichier d'appairage illisible", e))?;
        let dict = value.as_dictionary().ok_or("Le fichier d'appairage n'est pas un dictionnaire")?;
        if dict.get("Format").and_then(|v| v.as_string()) != Some("GPSLocal/1") {
            return Err("Ce n'est pas un fichier GPSLocal-iPhone.plist (créé par gpslocal-pair)".into());
        }
        let remote_pairing = dict.get("RemotePairing").and_then(|v| v.as_data()).ok_or("RemotePairing manquant")?.to_vec();
        let udid = dict.get("UDID").and_then(|v| v.as_string()).ok_or("UDID manquant")?.to_string();
        let port = dict
            .get("RemotePairingPort")
            .and_then(|v| v.as_unsigned_integer())
            .and_then(|p| u16::try_from(p).ok())
            .unwrap_or(49152);
        let ecid = dict.get("ECID").and_then(|v| v.as_unsigned_integer());
        Ok(Self { remote_pairing, udid, port, ecid })
    }
}

/// Tunnel ouvert vers l'iPhone (pile TCP logicielle + handshake RSD).
pub struct Tunnel {
    pub adapter: AdapterHandle,
    pub handshake: RsdHandshake,
}

/// Ouvre le tunnel Remote Pairing (TLS-PSK) vers `addr` (10.7.0.1:49152 via LocalDevVPN).
pub async fn open_tunnel(addr: SocketAddr, remote_pairing: &[u8]) -> Result<Tunnel> {
    info!("Tunnel : connexion à {addr}");
    let mut pairing = RpPairingFile::from_bytes(remote_pairing).map_err(|e| err("Lecture de l'appairage", e))?;
    // « Connexion refusée » est souvent passagère : dans les journaux, le port répond de
    // nouveau 10 à 20 s plus tard. 7 essais, en attendant de plus en plus (≈ 20 s en tout).
    const WAITS_MS: [u64; 6] = [1000, 1500, 2500, 3500, 5000, 6000];
    let mut attempt = 0;
    let stream = loop {
        attempt += 1;
        match tokio::time::timeout(Duration::from_secs(8), tokio::net::TcpStream::connect(addr)).await {
            Err(_) => return Err(format!("Tunnel Remote Pairing ({addr}) : délai dépassé")),
            Ok(Ok(stream)) => break stream,
            Ok(Err(e)) if e.kind() == std::io::ErrorKind::ConnectionRefused && attempt <= WAITS_MS.len() => {
                let wait = WAITS_MS[attempt - 1];
                warn!("Tunnel : connexion refusée sur {addr}, nouvel essai dans {:.1} s ({attempt}/{})", wait as f64 / 1000.0, WAITS_MS.len());
                tokio::time::sleep(Duration::from_millis(wait)).await;
            }
            Ok(Err(e)) => return Err(err(&format!("Tunnel Remote Pairing ({addr})"), e)),
        }
    };
    info!("Tunnel : TCP connecté, vérification de l'appairage");
    let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), PAIRING_HOST);
    // Délai : un port ouvert qui n'est pas Remote Pairing ne doit pas bloquer l'app.
    tokio::time::timeout(Duration::from_secs(10), rpc.connect(&mut pairing, async || "000000".to_string()))
        .await
        .map_err(|_| format!("Tunnel Remote Pairing ({addr}) : pas de réponse d'appairage (ce n'est pas le bon port)"))?
        .map_err(|e| {
            err(
                "Vérification de l'appairage",
                format!("{e} (l'iPhone ne reconnaît plus ce fichier : refais-le avec gpslocal-pair après avoir touché « Se fier » sur l'iPhone)"),
            )
        })?;

    info!("Tunnel : appairage accepté");
    let mut tunnel_addr = addr;
    tunnel_addr.set_port(rpc.create_tcp_listener().await.map_err(|e| err("Ouverture du tunnel", e))?);
    let tunnel_stream = tokio::time::timeout(Duration::from_secs(8), tokio::net::TcpStream::connect(tunnel_addr))
        .await
        .map_err(|_| "Tunnel TLS : délai dépassé".to_string())?
        .map_err(|e| err("Tunnel TLS", e))?;
    let tunnel = connect_tls_psk_tunnel_native(tunnel_stream, rpc.encryption_key())
        .await
        .map_err(|e| err("Tunnel TLS-PSK", e))?;

    info!("Tunnel : TLS-PSK établi (client {}, iPhone {}, RSD {})", tunnel.info.client_address, tunnel.info.server_address, tunnel.info.server_rsd_port);
    let client_ip = tunnel.info.client_address.parse().map_err(|e| err("Adresse du tunnel", e))?;
    let server_ip = tunnel.info.server_address.parse().map_err(|e| err("Adresse du tunnel", e))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;
    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.clamp(1280, 8192) - 60);
    let mut adapter = adapter.to_async_handle();
    let rsd = adapter.connect(rsd_port).await.map_err(|e| err("Connexion RSD", e))?;
    let handshake = RsdHandshake::new(rsd).await.map_err(|e| err("Handshake RSD", e))?;
    info!("Tunnel : prêt ({} services RSD)", handshake.services.len());
    Ok(Tunnel { adapter, handshake })
}

impl Tunnel {
    /// Apps installées par l'utilisateur : (bundle id, nom).
    pub async fn user_apps(&mut self) -> Result<Vec<(String, String)>> {
        let mut proxy = InstallationProxyClient::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Service d'installation", e))?;
        let apps = proxy.get_apps(Some("User"), None).await.map_err(|e| err("Liste des apps", e))?;
        let mut list: Vec<(String, String)> = apps
            .into_iter()
            .map(|(id, info)| {
                let name = info
                    .as_dictionary()
                    .and_then(|d| d.get("CFBundleDisplayName").or_else(|| d.get("CFBundleName")))
                    .and_then(|v| v.as_string())
                    .unwrap_or("")
                    .to_string();
                (id, name)
            })
            .collect();
        list.sort();
        Ok(list)
    }

    /// Désinstalle une app de l'iPhone (ses données sont supprimées par iOS).
    pub async fn uninstall(&mut self, bundle_id: &str) -> Result<()> {
        let mut proxy = InstallationProxyClient::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Service d'installation", e))?;
        proxy.uninstall(bundle_id, None).await.map_err(|e| err(&format!("Désinstallation de {bundle_id}"), e))?;
        info!("Désinstallée : {bundle_id}");
        Ok(())
    }

    /// Apps déjà signées et installées sur l'iPhone (Sideloadly, AltStore, autre
    /// Sideload Local, certificat de développeur…), avec la date d'expiration de leur
    /// profil. Les icônes sont écrites dans `icons_dir/<identifiant>.png`.
    pub async fn signed_apps(&mut self, icons_dir: Option<&std::path::Path>) -> Result<Vec<DeviceApp>> {
        let mut proxy = InstallationProxyClient::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Service d'installation", e))?;
        let apps = proxy.get_apps(Some("User"), None).await.map_err(|e| err("Liste des apps", e))?;
        drop(proxy);

        // Profils installés : (identifiant d'app sans l'équipe, expiration, équipe).
        let mut profiles: Vec<(String, plist::Date, String)> = Vec::new();
        match MisagentClient::connect_rsd(&mut self.adapter, &mut self.handshake).await {
            Ok(mut mis) => match mis.copy_all().await {
                Ok(list) => {
                    for data in list {
                        let Ok(p) = apple_codesign_quick::ProvisioningProfile::parse(&data) else { continue };
                        let Some(date) = p.plist().get("ExpirationDate").and_then(|v| v.as_date()) else { continue };
                        let full = p.entitlements().get("application-identifier").and_then(|v| v.as_string()).unwrap_or("");
                        let team = p.team_id().to_string();
                        let id = full.strip_prefix(&format!("{team}.")).unwrap_or(full).to_string();
                        profiles.push((id, date, team));
                    }
                    info!("{} profil(s) installé(s) sur l'iPhone", profiles.len());
                }
                Err(e) => warn!("Profils de l'iPhone illisibles : {e}"),
            },
            Err(e) => warn!("Service des profils indisponible : {e}"),
        }

        let mut found: Vec<DeviceApp> = Vec::new();
        for (bundle_id, info) in apps {
            let Some(d) = info.as_dictionary() else { continue };
            let text = |k: &str| d.get(k).and_then(|v| v.as_string()).unwrap_or("").to_string();
            let signer = text("SignerIdentity");
            // Apps de l'App Store / TestFlight : signées par Apple, rien à re-signer.
            if signer.is_empty() || signer.starts_with("Apple iPhone OS Application Signing") || d.contains_key("ApplicationDSID") {
                continue;
            }
            // Profil exact d'abord, sinon un profil générique (« com.x.* » ou « * »).
            let exact = profiles.iter().filter(|(id, _, _)| *id == bundle_id).max_by_key(|(_, date, _)| std::time::SystemTime::from(*date));
            let wildcard = profiles
                .iter()
                .filter(|(id, _, _)| id.strip_suffix('*').is_some_and(|p| bundle_id.starts_with(p)))
                .max_by_key(|(_, date, _)| std::time::SystemTime::from(*date));
            let profile = exact.or(wildcard);
            let name = d
                .get("CFBundleDisplayName")
                .or_else(|| d.get("CFBundleName"))
                .and_then(|v| v.as_string())
                .unwrap_or(&bundle_id)
                .to_string();
            found.push(DeviceApp {
                name,
                version: text("CFBundleShortVersionString"),
                signer,
                expires: profile.map(|(_, date, _)| date.to_xml_format()).unwrap_or_default(),
                team: profile.map(|(_, _, t)| t.clone()).unwrap_or_default(),
                bundle_id,
            });
        }
        found.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
        info!("{} app(s) signée(s) trouvée(s) sur l'iPhone", found.len());

        if let Some(dir) = icons_dir {
            let _ = std::fs::create_dir_all(dir);
            if let Ok(mut sb) = SpringBoardServicesClient::connect_rsd(&mut self.adapter, &mut self.handshake).await {
                for app in &found {
                    if let Ok(png) = sb.get_icon_pngdata(app.bundle_id.clone()).await {
                        let _ = std::fs::write(dir.join(format!("{}.png", app.bundle_id)), png);
                    }
                }
            }
        }
        Ok(found)
    }
}

/// App signée trouvée sur l'iPhone.
pub struct DeviceApp {
    pub bundle_id: String,
    pub name: String,
    pub version: String,
    /// Certificat qui l'a signée (ex. « Apple Development: … »).
    pub signer: String,
    /// Expiration de son profil (AAAA-MM-JJTHH:MM:SSZ), vide si inconnue.
    pub expires: String,
    pub team: String,
}

/// Où va l'app signée : installée sur l'iPhone, ou enregistrée comme IPA.
pub enum Destination<'a> {
    Install(&'a mut Tunnel),
    Export(PathBuf),
}

/// Installe le dossier .app signé, ou l'enregistre en IPA.
async fn deliver(destination: Destination<'_>, signed: &std::path::Path, progress: &(impl Fn(&str, f64) + Send + Sync)) -> Result<()> {
    match destination {
        Destination::Install(tunnel) => {
            progress("Envoi vers l'iPhone…", 0.4);
            isideload::sideload::install::install_app_rsd(&mut tunnel.adapter, &mut tunnel.handshake, signed, |p| {
                progress(if p < 70 { "Envoi vers l'iPhone…" } else { "Installation…" }, 0.4 + 0.6 * (p as f64 / 100.0));
            })
            .await
            .map_err(|e| err("Installation", format!("{e:?}")))?;
            progress("Installée", 1.0);
        }
        Destination::Export(path) => {
            progress("Création de l'IPA signée…", 0.6);
            zip_app(signed, &path).map_err(|e| err("Création de l'IPA", e))?;
            info!("IPA signée enregistrée : {}", path.display());
            progress("Signée", 1.0);
        }
    }
    Ok(())
}

/// Écrit `Payload/<app>.app` dans une IPA, en gardant les droits d'exécution et les liens.
pub fn zip_app(app: &std::path::Path, dest: &std::path::Path) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = dest.with_extension("ipa.part");
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&tmp)?);
    let root = PathBuf::from("Payload").join(app.file_name().unwrap_or_default());
    let mut stack = vec![(app.to_path_buf(), root)];
    let to_io = |e: zip::result::ZipError| std::io::Error::other(e.to_string());
    while let Some((dir, name)) = stack.pop() {
        let base = zip::write::SimpleFileOptions::default();
        zip.add_directory(format!("{}/", name.to_string_lossy()), base.unix_permissions(0o755)).map_err(to_io)?;
        for entry in std::fs::read_dir(&dir)? {
            let entry = entry?;
            let path = entry.path();
            let inner = name.join(entry.file_name());
            let meta = std::fs::symlink_metadata(&path)?;
            if meta.file_type().is_symlink() {
                let target = std::fs::read_link(&path)?;
                zip.add_symlink(inner.to_string_lossy(), target.to_string_lossy(), base).map_err(to_io)?;
            } else if meta.is_dir() {
                stack.push((path, inner));
            } else {
                #[cfg(unix)]
                let mode = std::os::unix::fs::PermissionsExt::mode(&meta.permissions()) & 0o777;
                #[cfg(not(unix))]
                let mode = 0o644;
                let options = base.compression_method(zip::CompressionMethod::Deflated).unix_permissions(mode.max(0o644));
                zip.start_file(inner.to_string_lossy(), options).map_err(to_io)?;
                let mut file = std::fs::File::open(&path)?;
                std::io::copy(&mut file, &mut zip)?;
            }
        }
    }
    zip.finish().map_err(to_io)?.flush()?;
    std::fs::rename(tmp, dest)
}

/// Identifiant d'app déjà créé sur le compte (proposé quand il n'en reste plus).
pub struct AppIdChoice {
    /// Identifiant sans le suffixe d'équipe (à mettre comme CFBundleIdentifier).
    pub bundle_id: String,
    pub name: String,
    /// Date (AAAA-MM-JJ) à laquelle Apple libère cet emplacement.
    pub expires: String,
}

/// Identifiant d'app du compte (menu de gestion).
pub struct AppIdInfo {
    /// Identifiant interne Apple, pour la suppression.
    pub id: String,
    pub bundle_id: String,
    pub name: String,
    pub expires: String,
}

/// Certificat de développement du compte (menu de gestion).
pub struct CertificateInfo {
    pub serial: String,
    pub name: String,
    pub machine: String,
    pub expires: String,
    /// Créé par Sideload Local (révoqué = recréé à la prochaine installation).
    pub ours: bool,
}

fn day(d: &Option<plist::Date>) -> String {
    d.as_ref().map(|d| d.to_xml_format().chars().take(10).collect()).unwrap_or_default()
}

/// Identifiant Apple sans espaces et en minuscules.
pub fn normalize_apple_id(email: &str) -> String {
    email.trim().to_lowercase()
}

/// Résultat d'une installation.
pub struct InstalledApp {
    pub bundle_id: String,
    pub name: String,
    /// Expiration du profil s'il est connu (certificat importé), sinon vide.
    pub expires: String,
}

/// Session : compte Apple connecté + dossier de données (certificat, anisette).
pub struct Engine {
    data_dir: PathBuf,
    anisette_url: String,
    account: Option<(String, AppleAccount)>,
}

impl Engine {
    pub fn new(data_dir: PathBuf, anisette_url: Option<String>) -> Self {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
        let _ = std::fs::create_dir_all(&data_dir);
        Self { data_dir, anisette_url: anisette_url.unwrap_or_else(|| DEFAULT_ANISETTE_URL.into()), account: None }
    }

    fn storage(&self) -> Box<FsStorage> {
        Box::new(FsStorage::new(self.data_dir.clone()))
    }

    pub fn is_logged_in(&self) -> bool {
        self.account.is_some()
    }

    /// Connexion à l'identifiant Apple (le mot de passe n'est jamais stocké ici).
    pub async fn login(&mut self, email: &str, password: &str, two_factor: impl TwoFactorCallback) -> Result<()> {
        // Apple vérifie le mot de passe avec l'identifiant tel quel (SRP) : une majuscule
        // ou une espace en trop donne « mot de passe incorrect » (-22406).
        let email = normalize_apple_id(email);
        let email = email.as_str();
        info!("Connexion Apple : serveur anisette {}", self.anisette_url);
        let anisette = RemoteV3AnisetteProvider::default_provider()
            .map_err(|e| err("Anisette", e))?
            .set_url(&self.anisette_url)
            .set_storage(self.storage());
        let account = AppleAccount::builder(email)
            .anisette_provider(anisette)
            .login(password, two_factor)
            .await
            .map_err(|e| err("Connexion à l'identifiant Apple", format!("{e:?}")))?;
        info!("Connexion Apple : réussie");
        self.account = Some((email.to_string(), account));
        Ok(())
    }

    async fn session(&mut self) -> Result<(DeveloperSession, DeveloperTeam)> {
        let (_, account) = self.account.as_mut().ok_or("Connecte-toi d'abord à ton identifiant Apple")?;
        let mut session = DeveloperSession::from_account(account).await.map_err(|e| err("Session développeur", format!("{e:?}")))?;
        let teams = session.list_teams().await.map_err(|e| err("Équipes", format!("{e:?}")))?;
        let team = teams.into_iter().next().ok_or("Aucune équipe sur ce compte Apple")?;
        Ok((session, team))
    }

    /// Identifiants d'app du compte, et combien il en reste cette semaine.
    pub async fn app_ids(&mut self) -> Result<(Vec<AppIdInfo>, Option<i64>)> {
        let (mut session, team) = self.session().await?;
        let list = session.list_app_ids(&team, None).await.map_err(|e| err("Identifiants d'app", format!("{e:?}")))?;
        let suffix = format!(".{}", team.team_id);
        let mut ids: Vec<AppIdInfo> = list
            .app_ids
            .iter()
            .map(|a| AppIdInfo {
                id: a.app_id_id.clone(),
                bundle_id: a.identifier.strip_suffix(&suffix).unwrap_or(&a.identifier).to_string(),
                name: a.name.clone(),
                expires: day(&a.expiration_date),
            })
            .collect();
        ids.sort_by(|a, b| a.expires.cmp(&b.expires));
        info!("{} identifiant(s) d'app, restants : {:?}", ids.len(), list.available_quantity);
        Ok((ids, list.available_quantity))
    }

    pub async fn delete_app_id(&mut self, id: &str) -> Result<()> {
        let (mut session, team) = self.session().await?;
        session.delete_app_id(&team, id, None).await.map_err(|e| err("Suppression de l'identifiant", format!("{e:?}")))?;
        info!("Identifiant d'app {id} supprimé");
        Ok(())
    }

    pub async fn certificates(&mut self) -> Result<Vec<CertificateInfo>> {
        let (mut session, team) = self.session().await?;
        let certs = session.list_ios_certs(&team).await.map_err(|e| err("Certificats", format!("{e:?}")))?;
        info!("{} certificat(s)", certs.len());
        Ok(certs
            .into_iter()
            .filter_map(|c| {
                let machine = c.machine_name.clone().unwrap_or_default();
                Some(CertificateInfo {
                    serial: c.serial_number.clone()?,
                    name: c.name.clone().unwrap_or_default(),
                    ours: machine == MACHINE_NAME,
                    machine,
                    expires: day(&c.expiration_date),
                })
            })
            .collect())
    }

    pub async fn revoke_certificate(&mut self, serial: &str) -> Result<()> {
        let (mut session, team) = self.session().await?;
        session
            .revoke_development_cert(&team, serial, None)
            .await
            .map_err(|e| err("Révocation du certificat", format!("{e:?}")))?;
        info!("Certificat {serial} révoqué");
        Ok(())
    }

    /// Extrait l'IPA dans la copie de travail en lui donnant l'identifiant `bundle_id`
    /// (sert à mettre à jour Sideload Local sous l'identifiant qu'il utilise déjà).
    /// La copie est supprimée à la fin de l'installation suivante.
    pub fn prepare_with_bundle_id(&self, ipa: &std::path::Path, bundle_id: &str) -> Result<PathBuf> {
        prepare_app(ipa, &self.data_dir, Some(bundle_id))
    }

    /// Extrait l'IPA et applique les changements demandés (nom, icône, identifiant, iOS
    /// minimum, tweaks). Le dossier .app retourné est à passer à `sign_and_install`.
    pub fn customize(&self, ipa: &std::path::Path, options: &customize::Customization) -> Result<PathBuf> {
        let app = prepare_app(ipa, &self.data_dir, None)?;
        customize::apply(&app, options, &self.data_dir.join("tweaks-work"))?;
        Ok(app)
    }

    /// Signe l'IPA avec l'identifiant Apple puis l'installe à travers le tunnel
    /// (ou l'enregistre en IPA signée).
    pub async fn sign_and_install(
        &mut self,
        destination: Destination<'_>,
        pairing: &DevicePairing,
        ipa: PathBuf,
        progress: impl Fn(&str, f64) + Send + Sync,
        max_certs: MaxCertsCallbackBox,
        choose_app_id: impl Fn(&[AppIdChoice]) -> Option<String>,
    ) -> Result<InstalledApp> {
        let work = self.data_dir.join("rebundled");
        let result = self.sign_and_install_inner(destination, pairing, ipa, progress, max_certs, choose_app_id).await;
        // Copie de travail (IPA extraite), qu'il y ait réussi ou échec.
        let _ = std::fs::remove_dir_all(work);
        result
    }

    async fn sign_and_install_inner(
        &mut self,
        destination: Destination<'_>,
        pairing: &DevicePairing,
        ipa: PathBuf,
        progress: impl Fn(&str, f64) + Send + Sync,
        max_certs: MaxCertsCallbackBox,
        choose_app_id: impl Fn(&[AppIdChoice]) -> Option<String>,
    ) -> Result<InstalledApp> {
        let storage = self.storage();
        let (email, account) = self.account.as_mut().ok_or("Connecte-toi d'abord à ton identifiant Apple")?;

        progress("Connexion au compte développeur…", 0.02);
        let mut session = DeveloperSession::from_account(account).await.map_err(|e| err("Session développeur", format!("{e:?}")))?;
        let teams = session.list_teams().await.map_err(|e| err("Équipes", format!("{e:?}")))?;
        info!("{} équipe(s) sur le compte", teams.len());
        let team = teams.into_iter().next().ok_or("Aucune équipe sur ce compte Apple")?;
        info!("Équipe {} ({})", team.team_id, team.name.clone().unwrap_or_default());

        progress("Enregistrement de l'iPhone…", 0.05);
        session
            .ensure_device_registered(&team, "iPhone (Sideload Local)", &pairing.udid, None)
            .await
            .map_err(|e| err("Enregistrement de l'iPhone", format!("{e:?}")))?;

        // Compte gratuit : 10 identifiants d'app par semaine. S'il n'en reste plus et que
        // l'app n'en a pas déjà un, on propose d'en réutiliser un existant.
        let mut ipa = ipa;
        if let Some(main_id) = ipa_bundle_id(&ipa) {
            let ids = session.list_app_ids(&team, None).await.map_err(|e| err("Identifiants d'app", format!("{e:?}")))?;
            let suffix = format!(".{}", team.team_id);
            let wanted = format!("{main_id}{suffix}");
            let exists = ids.app_ids.iter().any(|a| a.identifier == wanted);
            info!("App {main_id} : identifiant déjà créé = {exists}, identifiants restants = {:?}", ids.available_quantity);
            if !exists && ids.available_quantity.is_some_and(|n| n <= 0) {
                let mut choices: Vec<AppIdChoice> = ids
                    .app_ids
                    .iter()
                    .filter_map(|a| {
                        Some(AppIdChoice {
                            bundle_id: a.identifier.strip_suffix(&suffix)?.to_string(),
                            name: a.name.clone(),
                            expires: day(&a.expiration_date),
                        })
                    })
                    .collect();
                choices.sort_by(|a, b| a.expires.cmp(&b.expires));
                let first_free = choices.first().map(|c| c.expires.clone()).unwrap_or_default();
                let Some(pick) = choose_app_id(&choices) else {
                    return Err(format!(
                        "Plus d'identifiant d'app disponible (10 par semaine avec un compte gratuit). Prochain disponible le {first_free}, ou réutilise un identifiant existant."
                    ));
                };
                progress("Préparation…", 0.08);
                ipa = prepare_app(&ipa, &self.data_dir, Some(&pick))?;
            }
        }
        // L'app Apple Watch intégrée (Spotify, etc.) est refusée par iOS une fois
        // l'identifiant changé, et un compte gratuit ne peut pas la signer : on la retire.
        if has_watch_app(&ipa) {
            info!("App Apple Watch intégrée : retirée avant la signature");
            progress("Préparation…", 0.08);
            ipa = prepare_app(&ipa, &self.data_dir, None)?;
        }

        let mut sideloader = SideloaderBuilder::<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>::new(session, email.clone())
            .team_selection(TeamSelection::First)
            .max_certs_behavior(MaxCertsBehavior::Prompt(max_certs))
            .extensions_behavior(ExtensionsBehaviorSelection::Fixed(ExtensionsBehavior::ReuseMain))
            .storage(storage)
            .machine_name(MACHINE_NAME.to_string())
            .delete_app_after_install(false)
            .build();

        progress("Signature…", 0.1);
        let sign_progress = |f: f32| {
            progress("Signature…", 0.1 + 0.3 * f as f64);
            std::future::ready(())
        };
        let (signed, _) = sideloader
            .sign_app(ipa, Some(team), false, Some(sign_progress), None, Some(&pairing.udid))
            .await
            .map_err(|e| err("Signature", format!("{e:?}")))?;

        let (bundle_id, name) = read_bundle_info(&signed);
        info!("Signée : {bundle_id} ({name})");
        let result = deliver(destination, &signed, &progress).await;
        let _ = std::fs::remove_dir_all(&signed);
        result?;
        info!("Terminé : {bundle_id}");
        Ok(InstalledApp { bundle_id, name, expires: String::new() })
    }

    /// Signe avec un certificat importé (.p12 + .mobileprovision) : pas besoin
    /// d'identifiant Apple. `wanted_bundle_id` : identifiant à garder si le profil
    /// le permet (pour remplacer une app déjà installée).
    pub async fn sign_custom(
        &mut self,
        destination: Destination<'_>,
        udid: Option<&str>,
        ipa: PathBuf,
        identity: &custom::CustomIdentity,
        wanted_bundle_id: Option<&str>,
        progress: impl Fn(&str, f64) + Send + Sync,
    ) -> Result<InstalledApp> {
        let work = self.data_dir.join("rebundled");
        let result = async {
            progress("Préparation…", 0.05);
            let app = prepare_app(&ipa, &self.data_dir, None)?;
            progress("Signature…", 0.15);
            let bundle_id = custom::sign_app_dir(&app, identity, wanted_bundle_id, udid)?;
            let (_, name) = read_bundle_info(&app);
            deliver(destination, &app, &progress).await?;
            Ok(InstalledApp { bundle_id, name, expires: custom::profile_expiration(&identity.profile).unwrap_or_default() })
        }
        .await;
        let _ = std::fs::remove_dir_all(work);
        result
    }
}

fn read_bundle_info(app: &std::path::Path) -> (String, String) {
    let info: Option<plist::Dictionary> = plist::from_file(app.join("Info.plist")).ok();
    let get = |k: &str| info.as_ref().and_then(|d| d.get(k)).and_then(|v| v.as_string()).map(str::to_string);
    (
        get("CFBundleIdentifier").unwrap_or_default(),
        get("CFBundleDisplayName").or_else(|| get("CFBundleName")).unwrap_or_default(),
    )
}

/// CFBundleIdentifier de l'app principale d'une IPA (ou d'un dossier .app).
fn ipa_bundle_id(path: &std::path::Path) -> Option<String> {
    if path.is_dir() {
        return Some(read_bundle_info(path).0).filter(|id| !id.is_empty());
    }
    let mut zip = zip::ZipArchive::new(std::fs::File::open(path).ok()?).ok()?;
    let name = zip
        .file_names()
        .filter_map(|n| n.ok().map(|n| n.to_string()))
        .find(|n| n.starts_with("Payload/") && n.ends_with(".app/Info.plist") && n.matches('/').count() == 2)?;
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut zip.by_name(&name).ok()?, &mut bytes).ok()?;
    let dict: plist::Dictionary = plist::from_bytes(&bytes).ok()?;
    dict.get("CFBundleIdentifier")?.as_string().map(str::to_string)
}

/// Nom affiché, identifiant et icône (PNG) de l'app principale d'une IPA.
pub struct IpaInfo {
    pub name: String,
    pub bundle_id: String,
    pub icon: Option<Vec<u8>>,
    /// CFBundleShortVersionString (ex. « 9.2.2 »).
    pub version: String,
    /// CFBundleVersion (numéro de build).
    pub build: String,
    /// « Empreinte » d'une app modifiée : noms des bibliothèques ajoutées (.dylib hors
    /// bibliothèques Swift, dossiers de tweak), triés. Deux IPA du même mod ont la même.
    pub fingerprint: Vec<String>,
}

/// Fichiers qui trahissent un tweak injecté (et pas l'app d'origine).
fn fingerprint(names: &[String], app_dir: &str) -> Vec<String> {
    let mut found: Vec<String> = names
        .iter()
        .filter_map(|n| n.strip_prefix(app_dir))
        .filter_map(|rel| {
            let file = rel.rsplit('/').next().unwrap_or(rel);
            let lower = file.to_lowercase();
            let is_tweak_lib = lower.ends_with(".dylib") && !lower.starts_with("libswift");
            let is_substrate = ["cydiasubstrate", "ellekit", "substitute", "orion"].iter().any(|k| lower.starts_with(k));
            (is_tweak_lib || is_substrate).then(|| file.to_string())
        })
        .collect();
    found.sort();
    found.dedup();
    found
}

/// Lit le nom, l'identifiant et la plus grande icône PNG de l'app (sans tout extraire).
pub fn ipa_info(path: &std::path::Path) -> Option<IpaInfo> {
    let mut zip = zip::ZipArchive::new(std::fs::File::open(path).ok()?).ok()?;
    let names: Vec<String> = zip.file_names().filter_map(|n| n.ok().map(|n| n.to_string())).collect();
    let info_path = names.iter().find(|n| n.starts_with("Payload/") && n.ends_with(".app/Info.plist") && n.matches('/').count() == 2)?.clone();
    let app_dir = info_path.strip_suffix("Info.plist")?.to_string();
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut zip.by_name(&info_path).ok()?, &mut bytes).ok()?;
    let dict: plist::Dictionary = plist::from_bytes(&bytes).ok()?;
    let text = |k: &str| dict.get(k).and_then(|v| v.as_string()).map(str::to_string).filter(|s| !s.is_empty());
    let name = text("CFBundleDisplayName").or_else(|| text("CFBundleName")).unwrap_or_default();
    let bundle_id = text("CFBundleIdentifier").unwrap_or_default();
    let version = text("CFBundleShortVersionString").unwrap_or_default();
    let build = text("CFBundleVersion").unwrap_or_default();
    let fingerprint = fingerprint(&names, &app_dir);

    // Noms d'icônes déclarés (iPhone, puis iPad, puis anciennes clés).
    let mut prefixes: Vec<String> = Vec::new();
    for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
        let primary = dict.get(key).and_then(|v| v.as_dictionary()).and_then(|d| d.get("CFBundlePrimaryIcon")).and_then(|v| v.as_dictionary());
        if let Some(files) = primary.and_then(|p| p.get("CFBundleIconFiles")).and_then(|v| v.as_array()) {
            prefixes.extend(files.iter().filter_map(|f| f.as_string().map(str::to_string)));
        }
        if let Some(n) = primary.and_then(|p| p.get("CFBundleIconName")).and_then(|v| v.as_string()) {
            prefixes.push(n.to_string());
        }
    }
    if let Some(files) = dict.get("CFBundleIconFiles").and_then(|v| v.as_array()) {
        prefixes.extend(files.iter().filter_map(|f| f.as_string().map(str::to_string)));
    }
    prefixes.extend(text("CFBundleIconFile"));
    prefixes.extend(["AppIcon".to_string(), "Icon".to_string()]);
    let prefixes: Vec<String> = prefixes.into_iter().map(|p| p.trim_end_matches(".png").to_string()).filter(|p| !p.is_empty()).collect();

    // Plus grand PNG à la racine de l'app dont le nom commence par un de ces noms.
    let mut best: Option<(u64, String)> = None;
    for n in &names {
        let Some(file) = n.strip_prefix(&app_dir) else { continue };
        if file.contains('/') || !file.to_lowercase().ends_with(".png") || !prefixes.iter().any(|p| file.starts_with(p.as_str())) {
            continue;
        }
        let size = zip.by_name(n).map(|f| f.size()).unwrap_or(0);
        if best.as_ref().is_none_or(|(s, _)| size > *s) {
            best = Some((size, n.clone()));
        }
    }
    let icon = best.and_then(|(_, n)| {
        let mut data = Vec::new();
        std::io::Read::read_to_end(&mut zip.by_name(&n).ok()?, &mut data).ok()?;
        Some(data)
    });
    Some(IpaInfo { name, bundle_id, icon, version, build, fingerprint })
}

/// Vrai si l'IPA (ou le dossier .app) contient une app Apple Watch.
fn has_watch_app(path: &std::path::Path) -> bool {
    if path.is_dir() {
        return path.join("Watch").is_dir();
    }
    let Ok(file) = std::fs::File::open(path) else { return false };
    let Ok(zip) = zip::ZipArchive::new(file) else { return false };
    zip.file_names().filter_map(|n| n.ok()).any(|n| {
        let mut parts = n.split('/');
        parts.next() == Some("Payload") && parts.next().is_some_and(|a| a.ends_with(".app")) && parts.next() == Some("Watch")
    })
}

/// Extrait l'app (si besoin), retire l'app Apple Watch et, si demandé, remplace
/// l'identifiant (et le préfixe de ses extensions).
pub(crate) fn prepare_app(path: &std::path::Path, data_dir: &std::path::Path, new_id: Option<&str>) -> Result<PathBuf> {
    // Déjà extraite par un appel précédent : on travaille sur place.
    let work = data_dir.join("rebundled");
    if path.starts_with(&work) {
        let _ = std::fs::remove_dir_all(path.join("Watch"));
        if let Some(new_id) = new_id {
            rename_bundle(path, new_id)?;
        }
        return Ok(path.to_path_buf());
    }
    let _ = std::fs::remove_dir_all(&work);
    std::fs::create_dir_all(&work).map_err(|e| err("Préparation", e))?;
    let app = if path.is_dir() {
        let dest = work.join(path.file_name().unwrap_or_default());
        copy_dir(path, &dest).map_err(|e| err("Préparation", e))?;
        dest
    } else {
        let file = std::fs::File::open(path).map_err(|e| err("Ouverture de l'IPA", e))?;
        zip::ZipArchive::new(file).and_then(|mut z| z.extract(&work)).map_err(|e| err("Extraction de l'IPA", e))?;
        std::fs::read_dir(work.join("Payload"))
            .map_err(|e| err("IPA", e))?
            .filter_map(|e| e.ok().map(|e| e.path()))
            .find(|p| p.extension().is_some_and(|x| x == "app"))
            .ok_or("Pas de dossier .app dans l'IPA")?
    };
    let _ = std::fs::remove_dir_all(app.join("Watch"));
    if let Some(new_id) = new_id {
        rename_bundle(&app, new_id)?;
    }
    Ok(app)
}

/// Info.plist de l'app et de toutes ses extensions (PlugIns, Extensions).
fn bundle_dirs(app: &std::path::Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut stack = vec![app.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for sub in ["PlugIns", "Extensions"] {
            if let Ok(entries) = std::fs::read_dir(dir.join(sub)) {
                stack.extend(entries.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.is_dir()));
            }
        }
        found.push(dir);
    }
    found
}

/// Donne l'identifiant `new_id` à l'app, et le même préfixe à ses extensions.
fn rename_bundle(app: &std::path::Path, new_id: &str) -> Result<()> {
    let old_id = read_bundle_info(app).0;
    if old_id.is_empty() || old_id == new_id {
        return Ok(());
    }
    for dir in bundle_dirs(app) {
        let info = dir.join("Info.plist");
        let Ok(mut dict) = plist::from_file::<_, plist::Dictionary>(&info) else { continue };
        let Some(id) = dict.get("CFBundleIdentifier").and_then(|v| v.as_string()).map(str::to_string) else { continue };
        if let Some(rest) = id.strip_prefix(&old_id) {
            dict.insert("CFBundleIdentifier".into(), format!("{new_id}{rest}").into());
            plist::to_file_binary(&info, &dict).map_err(|e| err("Info.plist", e))?;
        }
    }
    Ok(())
}

fn copy_dir(from: &std::path::Path, to: &std::path::Path) -> std::io::Result<()> {
    std::fs::create_dir_all(to)?;
    for entry in std::fs::read_dir(from)? {
        let entry = entry?;
        let target = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir(&entry.path(), &target)?;
        } else {
            std::fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// IPA « à trous » (voir RemoteZip.swift) : seules la fiche, l'icône et la table sont là.
    /// SOLO_SPARSE=fichier cargo test ipa_a_trous -- --nocapture
    #[test]
    fn ipa_a_trous() {
        let Ok(path) = std::env::var("SOLO_SPARSE") else { return };
        let info = ipa_info(std::path::Path::new(&path)).expect("IPA illisible");
        println!("{} | {} | {} | icône {:?} | {:?}", info.name, info.bundle_id, info.version, info.icon.map(|i| i.len()), info.fingerprint);
    }

    #[test]
    fn retire_app_watch() {
        let dir = std::env::temp_dir().join(format!("sl-watch-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let ipa = dir.join("t.ipa");
        let mut z = zip::ZipWriter::new(std::fs::File::create(&ipa).unwrap());
        let info = |id: &str| {
            let mut d = plist::Dictionary::new();
            d.insert("CFBundleIdentifier".into(), id.into());
            let mut v = Vec::new();
            plist::to_writer_xml(&mut v, &d).unwrap();
            v
        };
        let o = zip::write::SimpleFileOptions::default();
        z.start_file("Payload/T.app/Info.plist", o).unwrap();
        z.write_all(&info("com.test.app")).unwrap();
        z.start_file("Payload/T.app/AppIcon60x60@2x.png", o).unwrap();
        z.write_all(b"png2x-plus-grand").unwrap();
        z.start_file("Payload/T.app/AppIcon29x29.png", o).unwrap();
        z.write_all(b"petit").unwrap();
        z.start_file("Payload/T.app/Watch/W.app/Info.plist", o).unwrap();
        z.write_all(&info("com.test.app.watchkitapp")).unwrap();
        z.start_file("Payload/T.app/PlugIns/E.appex/Info.plist", o).unwrap();
        z.write_all(&info("com.test.app.widget")).unwrap();
        z.finish().unwrap();

        assert!(has_watch_app(&ipa));
        let info = ipa_info(&ipa).unwrap();
        assert_eq!(info.bundle_id, "com.test.app");
        assert_eq!(info.icon.as_deref(), Some(&b"png2x-plus-grand"[..]));
        assert!(info.fingerprint.is_empty());
        assert_eq!(fingerprint(&["Payload/T.app/Frameworks/EeveeSpotify.dylib".into(), "Payload/T.app/Frameworks/libswiftCore.dylib".into(),
                                 "Payload/T.app/Frameworks/CydiaSubstrate.framework/CydiaSubstrate".into()], "Payload/T.app/"),
                   vec!["CydiaSubstrate".to_string(), "EeveeSpotify.dylib".to_string()]);
        assert_eq!(ipa_bundle_id(&ipa).as_deref(), Some("com.test.app"));
        let app = prepare_app(&ipa, &dir, Some("com.autre.id")).unwrap();
        assert!(!app.join("Watch").exists());
        assert!(!has_watch_app(&app));
        assert_eq!(read_bundle_info(&app).0, "com.autre.id");
        assert_eq!(read_bundle_info(&app.join("PlugIns/E.appex")).0, "com.autre.id.widget");
        let again = prepare_app(&app, &dir, None).unwrap();
        assert_eq!(again, app);
        assert_eq!(normalize_apple_id("  Prenom.Nom@iCloud.com \n"), "prenom.nom@icloud.com");
        std::fs::remove_dir_all(dir).unwrap();
    }
}

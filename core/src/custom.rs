//! Signature avec un certificat importé (.p12 + .mobileprovision), sans
//! identifiant Apple : certificat de développeur payant, d'entreprise, etc.

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

use apple_codesign_quick::{BundleSigningSettings, ProvisioningProfile, RustCryptoCmsSigner, sign_bundle};
use p12_keystore::{KeyStore, Pkcs12ImportPolicy};
use plist::{Dictionary, Value};
use tracing::{info, warn};
use x509_cert::{Certificate, der::Decode};

use crate::{Result, err};

/// Certificat importé : le .p12 (clé privée + certificat), son mot de passe et le profil.
#[derive(Clone)]
pub struct CustomIdentity {
    pub p12: Vec<u8>,
    pub password: String,
    pub profile: Vec<u8>,
}

/// Ce qu'on montre à l'utilisateur après l'import.
#[derive(Debug, Clone)]
pub struct CustomInfo {
    /// Nom du certificat (ex. « Apple Distribution: Société (ABCDE12345) »).
    pub name: String,
    pub team_id: String,
    pub team_name: String,
    pub profile_name: String,
    /// Identifiant d'app du profil, sans l'équipe (ex. « * » ou « com.exemple.app »).
    pub app_id: String,
    /// Date d'expiration du profil (AAAA-MM-JJTHH:MM:SSZ).
    pub expires: String,
    /// Profil d'entreprise : valable sur tous les iPhone.
    pub all_devices: bool,
    /// `Some(true)` si l'iPhone est dans le profil, `Some(false)` s'il n'y est pas, `None` si inconnu.
    pub device_included: Option<bool>,
}

struct Loaded {
    key_der: Vec<u8>,
    cert_der: Vec<u8>,
    extra_certs: Vec<Vec<u8>>,
    profile: ProvisioningProfile,
}

fn load(identity: &CustomIdentity) -> Result<Loaded> {
    let store = KeyStore::from_pkcs12(&identity.p12, &identity.password, Pkcs12ImportPolicy::Relaxed).map_err(|e| {
        let text = format!("{e:?}");
        if text.contains("Mac") || text.contains("mac") || text.contains("Password") || text.contains("Decrypt") {
            err("Certificat .p12", "mot de passe incorrect")
        } else {
            err("Certificat .p12 illisible", text)
        }
    })?;
    let (_, chain) = store.private_key_chain().ok_or_else(|| err("Certificat .p12", "pas de clé privée dedans"))?;
    let key_der = chain.key().as_der().to_vec();
    let certs: Vec<Vec<u8>> = chain.certs().iter().map(|c| c.as_der().to_vec()).collect();
    let profile = ProvisioningProfile::parse(&identity.profile).map_err(|e| err("Profil .mobileprovision illisible", e))?;

    // Le certificat du .p12 doit être l'un de ceux autorisés par le profil.
    let allowed: Vec<Vec<u8>> = profile
        .plist()
        .get("DeveloperCertificates")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_data().map(<[u8]>::to_vec)).collect())
        .unwrap_or_default();
    let cert_der = if allowed.is_empty() {
        certs.first().cloned().ok_or_else(|| err("Certificat .p12", "pas de certificat dedans"))?
    } else {
        certs
            .iter()
            .find(|c| allowed.contains(c))
            .cloned()
            .ok_or_else(|| err("Certificat", "ce .p12 ne correspond pas au profil .mobileprovision (le profil a été créé pour un autre certificat)"))?
    };
    let extra_certs = certs.into_iter().filter(|c| *c != cert_der).collect();
    Ok(Loaded { key_der, cert_der, extra_certs, profile })
}

fn common_name(cert_der: &[u8]) -> String {
    let Ok(cert) = Certificate::from_der(cert_der) else { return String::new() };
    let subject = cert.tbs_certificate.subject.to_string();
    subject
        .split(',')
        .find_map(|part| part.trim().strip_prefix("CN="))
        .map(str::to_string)
        .unwrap_or(subject)
}

fn string(dict: &Dictionary, key: &str) -> String {
    dict.get(key).and_then(Value::as_string).unwrap_or_default().to_string()
}

/// Coupe « PREFIXE.com.x.app » en (préfixe, identifiant). Le préfixe est souvent
/// l'équipe, mais pas toujours : les anciens comptes ont un préfixe d'app différent
/// (ex. préfixe 8WS935F83D pour l'équipe Y8PWC7RPQM).
fn split_app_id(full: &str, fallback_prefix: &str) -> (String, String) {
    match full.split_once('.') {
        Some((prefix, rest)) if !prefix.is_empty() && !rest.is_empty() && !prefix.contains('*') => (prefix.to_string(), rest.to_string()),
        _ => (fallback_prefix.to_string(), full.to_string()),
    }
}

/// Préfixe d'identifiant d'app du profil (ApplicationIdentifierPrefix), et l'identifiant
/// sans ce préfixe (« * », « com.x.* » ou « com.x.app »).
fn profile_app_id_parts(profile: &ProvisioningProfile) -> (String, String) {
    let fallback = profile
        .plist()
        .get("ApplicationIdentifierPrefix")
        .and_then(Value::as_array)
        .and_then(|a| a.first())
        .and_then(Value::as_string)
        .unwrap_or(profile.team_id())
        .to_string();
    split_app_id(&string(profile.entitlements(), "application-identifier"), &fallback)
}

/// Identifiant d'app du profil sans son préfixe (« * », « com.x.* » ou « com.x.app »).
fn profile_app_id(profile: &ProvisioningProfile) -> String {
    profile_app_id_parts(profile).1
}

/// Vérifie le certificat et le profil, et décrit ce qu'ils permettent.
pub fn inspect(identity: &CustomIdentity, udid: Option<&str>) -> Result<CustomInfo> {
    let loaded = load(identity)?;
    let plist = loaded.profile.plist();
    let all_devices = plist.get("ProvisionsAllDevices").and_then(Value::as_boolean).unwrap_or(false);
    let devices: Vec<String> = plist
        .get("ProvisionedDevices")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_string().map(str::to_lowercase)).collect())
        .unwrap_or_default();
    let device_included = if all_devices {
        Some(true)
    } else {
        udid.map(|u| devices.contains(&u.to_lowercase()))
    };
    let expires = plist.get("ExpirationDate").and_then(Value::as_date).map(|d| d.to_xml_format()).unwrap_or_default();
    Ok(CustomInfo {
        name: common_name(&loaded.cert_der),
        team_id: loaded.profile.team_id().to_string(),
        team_name: string(plist, "TeamName"),
        profile_name: string(plist, "Name"),
        app_id: profile_app_id(&loaded.profile),
        expires,
        all_devices,
        device_included,
    })
}

/// Dossiers .appex de l'app (PlugIns et Extensions, sur tous les niveaux).
fn app_extensions(app: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut stack = vec![app.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for sub in ["PlugIns", "Extensions"] {
            let Ok(entries) = std::fs::read_dir(dir.join(sub)) else { continue };
            for path in entries.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.is_dir()) {
                found.push(path.clone());
                stack.push(path);
            }
        }
    }
    found
}

fn bundle_id(dir: &Path) -> Option<String> {
    let info: Dictionary = plist::from_file(dir.join("Info.plist")).ok()?;
    info.get("CFBundleIdentifier")?.as_string().map(str::to_string)
}

/// Identifiant que l'app doit avoir pour ce profil : celui imposé par un profil
/// explicite, sinon `wanted` (identifiant d'une app déjà installée) s'il colle au
/// profil, sinon l'identifiant d'origine.
fn target_bundle_id(app_id: &str, current: &str, wanted: Option<&str>) -> Result<String> {
    let matches = |id: &str| match app_id.strip_suffix('*') {
        Some(prefix) => id.starts_with(prefix),
        None => id == app_id,
    };
    if let Some(w) = wanted.filter(|w| !w.is_empty() && matches(w)) {
        return Ok(w.to_string());
    }
    if matches(current) {
        return Ok(current.to_string());
    }
    match app_id.strip_suffix('*') {
        // « com.societe.* » : on place l'app sous ce préfixe.
        Some(prefix) => Ok(format!("{prefix}{current}")),
        None => Ok(app_id.to_string()),
    }
}

/// Signe le dossier `app` (déjà extrait) avec le certificat importé. Retourne
/// l'identifiant final de l'app.
pub fn sign_app_dir(app: &Path, identity: &CustomIdentity, wanted_bundle_id: Option<&str>, udid: Option<&str>) -> Result<String> {
    let loaded = load(identity)?;
    let profile = &loaded.profile;
    let team = profile.team_id().to_string();
    let plist = profile.plist();

    if let Some(date) = plist.get("ExpirationDate").and_then(Value::as_date) {
        if std::time::SystemTime::from(date) < std::time::SystemTime::now() {
            return Err(err("Profil .mobileprovision", "expiré : télécharge un nouveau profil"));
        }
    }
    let all_devices = plist.get("ProvisionsAllDevices").and_then(Value::as_boolean).unwrap_or(false);
    if let (false, Some(udid)) = (all_devices, udid) {
        let ok = plist
            .get("ProvisionedDevices")
            .and_then(Value::as_array)
            .is_some_and(|a| a.iter().any(|v| v.as_string().is_some_and(|d| d.eq_ignore_ascii_case(udid))));
        if !ok {
            return Err(err("Profil .mobileprovision", format!("cet iPhone ({udid}) n'est pas dans le profil : ajoute-le sur le compte développeur et télécharge à nouveau le profil")));
        }
    }

    // Identifiants : l'app principale prend celui du profil, les extensions gardent leur suffixe.
    let app_id = profile_app_id(profile);
    let old_main = bundle_id(app).ok_or("Info.plist de l'app illisible")?;
    let new_main = target_bundle_id(&app_id, &old_main, wanted_bundle_id)?;
    let explicit = !app_id.ends_with('*');
    let extensions = app_extensions(app);
    if explicit && !extensions.is_empty() {
        // Un profil explicite ne couvre que l'app principale.
        info!("Profil explicite ({app_id}) : {} extension(s) retirée(s)", extensions.len());
        for sub in ["PlugIns", "Extensions"] {
            let _ = std::fs::remove_dir_all(app.join(sub));
        }
    }
    let _ = std::fs::remove_dir_all(app.join("Watch"));
    if new_main != old_main {
        info!("Identifiant : {old_main} → {new_main}");
        for dir in std::iter::once(app.to_path_buf()).chain(app_extensions(app)) {
            let path = dir.join("Info.plist");
            let Ok(mut dict) = plist::from_file::<_, Dictionary>(&path) else { continue };
            let Some(id) = dict.get("CFBundleIdentifier").and_then(Value::as_string).map(str::to_string) else { continue };
            if let Some(rest) = id.strip_prefix(&old_main) {
                dict.insert("CFBundleIdentifier".into(), format!("{new_main}{rest}").into());
                plist::to_file_binary(&path, &dict).map_err(|e| err("Info.plist", e))?;
            }
        }
    }

    // Droits : ceux du profil, avec l'identifiant exact de chaque bundle.
    // Le droit application-identifier reprend le préfixe du profil (pas forcément l'équipe).
    let (app_prefix, _) = profile_app_id_parts(profile);
    let entitlements_for = |id: &str| {
        let mut e = profile.entitlements().clone();
        e.insert("application-identifier".into(), format!("{app_prefix}.{id}").into());
        e
    };
    let main_entitlements = entitlements_for(&new_main);
    let mut entitlements_by_bundle_id = BTreeMap::new();
    let mut profiles_by_bundle_id = BTreeMap::new();
    for ext in app_extensions(app) {
        if let Some(id) = bundle_id(&ext) {
            entitlements_by_bundle_id.insert(id.clone(), entitlements_for(&id));
            profiles_by_bundle_id.insert(id, identity.profile.as_slice());
        }
    }

    let mut candidates = loaded.extra_certs.clone();
    candidates.extend(profile.certificate_chain_der().iter().cloned());
    let signer = match RustCryptoCmsSigner::from_der(&loaded.key_der, &loaded.cert_der, &candidates) {
        Ok(s) => s,
        Err(e) => {
            // Autorité intermédiaire inconnue (ex. WWDR G4/G6) : on signe sans la chaîne,
            // iOS connaît les autorités d'Apple.
            warn!("Chaîne du certificat incomplète ({e}) : signature sans la chaîne");
            let key = <rsa::RsaPrivateKey as rsa::pkcs8::DecodePrivateKey>::from_pkcs8_der(&loaded.key_der)
                .or_else(|_| <rsa::RsaPrivateKey as rsa::pkcs1::DecodeRsaPrivateKey>::from_pkcs1_der(&loaded.key_der))
                .map_err(|e| err("Clé privée du certificat (RSA attendue)", e))?;
            let cert = Certificate::from_der(&loaded.cert_der).map_err(|e| err("Certificat", e))?;
            RustCryptoCmsSigner::new(key, cert, Vec::new())
        }
    };

    let mut settings = BundleSigningSettings::new(&team, main_entitlements, Some(&signer));
    settings.embedded_mobileprovision = Some(identity.profile.as_slice());
    settings.entitlements_by_bundle_id = entitlements_by_bundle_id;
    settings.embedded_mobileprovisions_by_bundle_id = profiles_by_bundle_id;
    sign_bundle(app, &settings).map_err(|e| err("Signature", e))?;
    info!("Signée avec le certificat importé ({team}) : {new_main}");
    Ok(new_main)
}

/// Date d'expiration du profil (pour la re-signature automatique).
pub fn profile_expiration(profile: &[u8]) -> Option<String> {
    let p = ProvisioningProfile::parse(profile).ok()?;
    p.plist().get("ExpirationDate").and_then(Value::as_date).map(|d| d.to_xml_format())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identifiant_cible() {
        assert_eq!(target_bundle_id("*", "com.a.b", None).unwrap(), "com.a.b");
        assert_eq!(target_bundle_id("*", "com.a.b", Some("com.a.b.ABCDE12345")).unwrap(), "com.a.b.ABCDE12345");
        assert_eq!(target_bundle_id("com.soc.*", "com.a.b", None).unwrap(), "com.soc.com.a.b");
        assert_eq!(target_bundle_id("com.soc.*", "com.soc.x", None).unwrap(), "com.soc.x");
        assert_eq!(target_bundle_id("com.soc.app", "com.a.b", Some("com.a.b")).unwrap(), "com.soc.app");
    }

    #[test]
    fn prefixe_different_de_l_equipe() {
        // Profil d'entreprise : préfixe d'app 8WS935F83D, équipe Y8PWC7RPQM.
        assert_eq!(split_app_id("8WS935F83D.com.severance.mobile.yuhsGW", "Y8PWC7RPQM"),
                   ("8WS935F83D".to_string(), "com.severance.mobile.yuhsGW".to_string()));
        assert_eq!(split_app_id("ABCDE12345.*", "ABCDE12345"), ("ABCDE12345".to_string(), "*".to_string()));
        assert_eq!(split_app_id("*", "ABCDE12345"), ("ABCDE12345".to_string(), "*".to_string()));
        assert_eq!(target_bundle_id("com.severance.mobile.yuhsGW", "local.gpslocal.app", None).unwrap(), "com.severance.mobile.yuhsGW");
    }

    /// Signature de bout en bout avec un vrai .p12 et un profil signé.
    /// `SL_CERT_DIR` : dossier avec aes.p12, legacy.p12 (mot de passe « secret »),
    /// test.mobileprovision et test.ipa (une app avec un exécutable Mach-O arm64).
    #[test]
    fn signature_certificat_importe() {
        let Ok(dir) = std::env::var("SL_CERT_DIR") else { return };
        let dir = PathBuf::from(dir);
        let profile = std::fs::read(dir.join("test.mobileprovision")).unwrap();
        let udid = "00008110-000A1B2C3D4E5F6A";
        for p12 in ["aes.p12", "legacy.p12"] {
            let mut identity = CustomIdentity { p12: std::fs::read(dir.join(p12)).unwrap(), password: "faux".into(), profile: profile.clone() };
            assert!(inspect(&identity, None).unwrap_err().contains("mot de passe"), "{p12}");
            identity.password = "secret".into();
            let info = inspect(&identity, Some(udid)).unwrap();
            assert_eq!(info.team_id, "ABCDE12345");
            assert_eq!(info.app_id, "*");
            assert_eq!(info.device_included, Some(true));
            assert!(info.name.starts_with("Apple Distribution: Test SARL"), "{}", info.name);
            assert_eq!(inspect(&identity, Some("autre")).unwrap().device_included, Some(false));

            let work = std::env::temp_dir().join(format!("sl-custom-{}-{p12}", std::process::id()));
            let app = crate::prepare_app(&dir.join("test.ipa"), &work, None).unwrap();
            assert!(sign_app_dir(&app, &identity, None, Some("autre")).unwrap_err().contains("pas dans le profil"));
            let id = sign_app_dir(&app, &identity, Some("com.test.app.ABCDE12345"), Some(udid)).unwrap();
            assert_eq!(id, "com.test.app.ABCDE12345");
            assert_eq!(bundle_id(&app.join("PlugIns/W.appex")).unwrap(), "com.test.app.ABCDE12345.widget");
            assert!(app.join("_CodeSignature/CodeResources").exists());
            assert!(app.join("embedded.mobileprovision").exists());
            assert!(app.join("PlugIns/W.appex/embedded.mobileprovision").exists());
            let out = work.join("signée.ipa");
            crate::zip_app(&app, &out).unwrap();
            let zip = zip::ZipArchive::new(std::fs::File::open(&out).unwrap()).unwrap();
            assert!(zip.file_names().any(|n| n.is_ok_and(|n| n == "Payload/Test.app/_CodeSignature/CodeResources")));
            assert_eq!(crate::ipa_info(&out).unwrap().bundle_id, "com.test.app.ABCDE12345");
            std::fs::remove_dir_all(work).unwrap();
        }
    }
}

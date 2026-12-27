//! Interface C pour l'app iOS. Toutes les fonctions sont bloquantes : les
//! appeler depuis une file d'arrière-plan. Les rappels (code 2FA, choix du
//! certificat à révoquer) sont appelés sur un fil d'arrière-plan et peuvent
//! bloquer en attendant la réponse de l'utilisateur.

use std::{
    ffi::{CStr, CString, c_char, c_void},
    net::{IpAddr, SocketAddr},
    path::PathBuf,
};

use crate::{location::LocationSession, AppIdChoice, Destination, DevelopmentCertificate, DevicePairing, Engine, InstalledApp, Tunnel, TwoFactorCallbackParams, TwoFactorCallbackResponse, custom::CustomIdentity, customize::Customization, open_tunnel};

pub struct SlEngine {
    runtime: tokio::runtime::Runtime,
    engine: Engine,
}

/// Rappel du code de validation. `info` : texte à afficher (erreur précédente,
/// numéros disponibles). Écrire dans `out` : le code, « d » (envoyer sur les
/// appareils), « r » (renvoyer), « p<id> » (SMS vers ce numéro). Retourner 0,
/// ou -1 pour annuler.
pub type TwoFactorFn = extern "C" fn(ctx: *mut c_void, info: *const c_char, out: *mut c_char, out_len: usize) -> i32;
/// Progression : étape lisible + fraction 0…1.
pub type ProgressFn = extern "C" fn(ctx: *mut c_void, step: *const c_char, fraction: f64);
/// Trop de certificats. `list` : une ligne par certificat « numéro_de_série\tnom\tmachine ».
/// Écrire dans `out` les numéros de série à révoquer, séparés par des virgules.
/// Retourner 0, ou -1 pour annuler. Sert aussi au choix d'un identifiant d'app à
/// réutiliser : `list` = « identifiant\tnom\tdate_de_libération », réponse = l'identifiant.
pub type CertsFn = extern "C" fn(ctx: *mut c_void, list: *const c_char, out: *mut c_char, out_len: usize) -> i32;

#[derive(Clone, Copy)]
struct Ctx(usize);
unsafe impl Send for Ctx {}
unsafe impl Sync for Ctx {}
impl Ctx {
    fn ptr(self) -> *mut c_void {
        self.0 as *mut c_void
    }
}

fn to_c(s: impl Into<String>) -> *mut c_char {
    CString::new(s.into().replace('\0', " ")).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

unsafe fn from_c(p: *const c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok().map(str::to_string)
}

/// Appelle un rappel qui remplit un tampon texte ; `None` si annulé.
fn ask(f: impl FnOnce(*mut c_char, usize) -> i32) -> Option<String> {
    let mut buf = vec![0u8; 4096];
    let rc = tokio::task::block_in_place(|| f(buf.as_mut_ptr() as *mut c_char, buf.len()));
    if rc != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    Some(String::from_utf8_lossy(&buf[..end]).trim().to_string())
}

/// Lit le fichier d'appairage passé par l'app.
unsafe fn read_pairing(pairing: *const u8, len: usize) -> Result<DevicePairing, String> {
    if pairing.is_null() {
        return Err("fichier d'appairage absent".into());
    }
    DevicePairing::parse(unsafe { std::slice::from_raw_parts(pairing, len) })
}

unsafe fn bytes(p: *const u8, len: usize) -> Vec<u8> {
    if p.is_null() || len == 0 { Vec::new() } else { unsafe { std::slice::from_raw_parts(p, len) }.to_vec() }
}

/// Ouvre le tunnel vers `host` (une IP, ou un nom comme iPhone.local).
async fn connect(host: &str, port: u16, pairing: &DevicePairing) -> Result<Tunnel, String> {
    let host = host.trim();
    if host.is_empty() {
        return Err("adresse IP invalide".into());
    }
    let port = if port == 0 { pairing.port } else { port };
    let addr = match host.parse::<IpAddr>() {
        Ok(ip) => SocketAddr::new(ip, port),
        Err(_) => {
            let found: Vec<SocketAddr> = tokio::net::lookup_host((host, port)).await.map(Iterator::collect).unwrap_or_default();
            found.iter().find(|a| a.is_ipv4()).or(found.first()).copied().ok_or_else(|| format!("Adresse « {host} » introuvable"))?
        }
    };
    open_tunnel(addr, &pairing.remote_pairing).await
}

/// Remplit les sorties d'une installation réussie.
unsafe fn installed_out(app: InstalledApp, out_bundle_id: *mut *mut c_char, out_name: *mut *mut c_char, out_expires: *mut *mut c_char) {
    lines_out(app.bundle_id, out_bundle_id);
    lines_out(app.name, out_name);
    lines_out(app.expires, out_expires);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_engine_new(data_dir: *const c_char, anisette_url: *const c_char) -> *mut SlEngine {
    let Some(dir) = (unsafe { from_c(data_dir) }) else { return std::ptr::null_mut() };
    let url = unsafe { from_c(anisette_url) }.filter(|s| !s.is_empty());
    let Ok(runtime) = tokio::runtime::Builder::new_multi_thread().enable_all().worker_threads(2).build() else {
        return std::ptr::null_mut();
    };
    let engine = Engine::new(PathBuf::from(dir), url);
    Box::into_raw(Box::new(SlEngine { runtime, engine }))
}

/// Ouvre le journal (à appeler une fois, au lancement).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_log_init(path: *const c_char) {
    if let Some(p) = unsafe { from_c(path) } {
        crate::journal::init(std::path::Path::new(&p));
    }
}

/// Ajoute une ligne de l'interface au journal.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_log(message: *const c_char) {
    if let Some(m) = unsafe { from_c(message) } {
        tracing::info!(target: "app", "{m}");
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_engine_free(engine: *mut SlEngine) {
    if !engine.is_null() {
        drop(unsafe { Box::from_raw(engine) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_is_logged_in(engine: *const SlEngine) -> bool {
    !engine.is_null() && unsafe { &*engine }.engine.is_logged_in()
}

/// Connexion. Retourne NULL si c'est bon, sinon le message d'erreur (à libérer avec sl_string_free).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_login(
    engine: *mut SlEngine,
    email: *const c_char,
    password: *const c_char,
    two_factor: TwoFactorFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let (Some(email), Some(password)) = (unsafe { from_c(email) }, unsafe { from_c(password) }) else {
        return to_c("identifiant ou mot de passe invalide");
    };
    let ctx = Ctx(ctx as usize);
    let tfa = move |p: TwoFactorCallbackParams| async move {
        let mut info = String::new();
        if let Some(e) = &p.last_error {
            info.push_str(&format!("Code refusé : {e}\n"));
        }
        if p.sms {
            if let Some(n) = p.numbers.iter().find(|n| Some(n.id) == p.selected_number_id) {
                info.push_str(&format!("Code envoyé par SMS au {}\n", n.number_with_dial_code));
            }
        } else if !p.unknown {
            info.push_str("Code affiché sur tes autres appareils Apple\n");
        }
        for n in &p.numbers {
            info.push_str(&format!("#{}\t{}\n", n.id, n.number_with_dial_code));
        }
        let c_info = CString::new(info.replace('\0', " ")).unwrap_or_default();
        let answer = ask(|out, len| two_factor(ctx.ptr(), c_info.as_ptr(), out, len));
        Ok(match answer.as_deref() {
            None | Some("") => TwoFactorCallbackResponse::Abort,
            Some("d") => TwoFactorCallbackResponse::SendToDevices,
            Some("r") => TwoFactorCallbackResponse::ResendCode,
            Some(s) if s.starts_with('p') && s[1..].parse::<u32>().is_ok() => {
                TwoFactorCallbackResponse::SendSms(s[1..].parse().unwrap())
            }
            Some(code) => TwoFactorCallbackResponse::SubmitCode(code.to_string()),
        })
    };
    let result = sl.runtime.block_on(sl.engine.login(&email, &password, tfa));
    drop(password);
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Signe et installe `ipa_path` avec l'identifiant Apple. Si `export_path` n'est
/// pas NULL, l'IPA signée y est enregistrée au lieu d'être installée (pas de tunnel).
/// Retourne NULL si c'est bon (et remplit `out_bundle_id` / `out_name`, à
/// libérer), sinon le message d'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_install(
    engine: *mut SlEngine,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    ipa_path: *const c_char,
    export_path: *const c_char,
    progress: ProgressFn,
    certs: CertsFn,
    app_ids: CertsFn,
    ctx: *mut c_void,
    out_bundle_id: *mut *mut c_char,
    out_name: *mut *mut c_char,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let export = unsafe { from_c(export_path) }.filter(|s| !s.is_empty()).map(PathBuf::from);
    let Some(ipa) = (unsafe { from_c(ipa_path) }) else { return to_c("chemin de l'IPA invalide") };
    let ctx = Ctx(ctx as usize);

    let report = move |step: &str, f: f64| {
        if let Ok(s) = CString::new(step) {
            progress(ctx.ptr(), s.as_ptr(), f);
        }
    };
    let certs_cb: isideload::util::callbacks::MaxCertsCallbackBox = Box::new(move |list: Vec<DevelopmentCertificate>| {
        Box::pin(async move {
            let text: String = list
                .iter()
                .map(|c| {
                    format!(
                        "{}\t{}\t{}\n",
                        c.serial_number.clone().unwrap_or_default(),
                        c.name.clone().unwrap_or_default(),
                        c.machine_name.clone().unwrap_or_default()
                    )
                })
                .collect();
            let c_text = CString::new(text.replace('\0', " ")).unwrap_or_default();
            let answer = ask(|out, len| certs(ctx.ptr(), c_text.as_ptr(), out, len));
            Ok(answer.filter(|s| !s.is_empty()).map(|s| s.split(',').map(|x| x.trim().to_string()).collect()))
        })
    });

    let result = sl.runtime.block_on(async {
        let choose = move |list: &[AppIdChoice]| {
            let text: String = list.iter().map(|c| format!("{}\t{}\t{}\n", c.bundle_id, c.name, c.expires)).collect();
            let c_text = CString::new(text.replace('\0', " ")).unwrap_or_default();
            ask(|out, len| app_ids(ctx.ptr(), c_text.as_ptr(), out, len)).filter(|s| !s.is_empty())
        };
        match export {
            Some(path) => sl.engine.sign_and_install(Destination::Export(path), &pairing, PathBuf::from(ipa), report, certs_cb, choose).await,
            None => {
                report("Connexion à l'iPhone…", 0.0);
                let mut tunnel = connect(&host, port, &pairing).await?;
                sl.engine.sign_and_install(Destination::Install(&mut tunnel), &pairing, PathBuf::from(ipa), report, certs_cb, choose).await
            }
        }
    });
    match result {
        Ok(app) => {
            unsafe { installed_out(app, out_bundle_id, out_name, std::ptr::null_mut()) };
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Signe `ipa_path` avec un certificat importé (.p12 + mot de passe + profil) puis
/// l'installe, ou l'enregistre dans `export_path` s'il n'est pas NULL. Pas besoin
/// d'identifiant Apple. `bundle_id` (peut être NULL) : identifiant à garder si le
/// profil le permet. `out_expires` : expiration du profil (AAAA-MM-JJTHH:MM:SSZ).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_install_custom(
    engine: *mut SlEngine,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    ipa_path: *const c_char,
    p12: *const u8,
    p12_len: usize,
    password: *const c_char,
    profile: *const u8,
    profile_len: usize,
    bundle_id: *const c_char,
    export_path: *const c_char,
    progress: ProgressFn,
    ctx: *mut c_void,
    out_bundle_id: *mut *mut c_char,
    out_name: *mut *mut c_char,
    out_expires: *mut *mut c_char,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let export = unsafe { from_c(export_path) }.filter(|s| !s.is_empty()).map(PathBuf::from);
    // Sans tunnel, le fichier d'appairage ne sert qu'à vérifier que l'iPhone est dans le profil.
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => Some(p),
        Err(_) if export.is_some() => None,
        Err(e) => return to_c(e),
    };
    let udid = pairing.as_ref().map(|p| p.udid.as_str());
    let identity = CustomIdentity {
        p12: unsafe { bytes(p12, p12_len) },
        password: unsafe { from_c(password) }.unwrap_or_default(),
        profile: unsafe { bytes(profile, profile_len) },
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let wanted = unsafe { from_c(bundle_id) }.filter(|s| !s.is_empty());
    let Some(ipa) = (unsafe { from_c(ipa_path) }) else { return to_c("chemin de l'IPA invalide") };
    let ctx = Ctx(ctx as usize);
    let report = move |step: &str, f: f64| {
        if let Ok(s) = CString::new(step) {
            progress(ctx.ptr(), s.as_ptr(), f);
        }
    };
    let result = sl.runtime.block_on(async {
        match export {
            Some(path) => sl.engine.sign_custom(Destination::Export(path), udid, PathBuf::from(ipa), &identity, wanted.as_deref(), report).await,
            None => {
                report("Connexion à l'iPhone…", 0.0);
                let mut tunnel = connect(&host, port, pairing.as_ref().ok_or("fichier d'appairage absent")?).await?;
                sl.engine.sign_custom(Destination::Install(&mut tunnel), udid, PathBuf::from(ipa), &identity, wanted.as_deref(), report).await
            }
        }
    });
    match result {
        Ok(app) => {
            unsafe { installed_out(app, out_bundle_id, out_name, out_expires) };
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Vérifie un certificat importé. `out` : une ligne
/// « nom\téquipe\tnom_équipe\tnom_profil\tidentifiant\texpiration\ttous(1/0)\tiPhone(1/0/?) ».
/// `pairing` peut être NULL (l'iPhone n'est alors pas vérifié).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_custom_info(
    p12: *const u8,
    p12_len: usize,
    password: *const c_char,
    profile: *const u8,
    profile_len: usize,
    pairing: *const u8,
    pairing_len: usize,
    out: *mut *mut c_char,
) -> *mut c_char {
    let identity = CustomIdentity {
        p12: unsafe { bytes(p12, p12_len) },
        password: unsafe { from_c(password) }.unwrap_or_default(),
        profile: unsafe { bytes(profile, profile_len) },
    };
    let udid = unsafe { read_pairing(pairing, pairing_len) }.ok().map(|p| p.udid);
    match crate::custom::inspect(&identity, udid.as_deref()) {
        Ok(i) => {
            let clean = |s: &str| s.replace(['\t', '\n'], " ");
            let device = match i.device_included {
                Some(true) => "1",
                Some(false) => "0",
                None => "?",
            };
            lines_out(
                format!(
                    "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
                    clean(&i.name),
                    i.team_id,
                    clean(&i.team_name),
                    clean(&i.profile_name),
                    i.app_id,
                    i.expires,
                    i.all_devices as u8,
                    device
                ),
                out,
            );
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Apps déjà signées et installées sur l'iPhone. `out` : une ligne par app
/// « identifiant\tnom\tversion\tsignataire\texpiration\téquipe ». Les icônes sont
/// écrites dans `icons_dir/<identifiant>.png` (peut être NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_device_apps(
    engine: *mut SlEngine,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    icons_dir: *const c_char,
    out: *mut *mut c_char,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let icons = unsafe { from_c(icons_dir) }.filter(|s| !s.is_empty()).map(PathBuf::from);
    let result = sl.runtime.block_on(async {
        let mut tunnel = connect(&host, port, &pairing).await?;
        tunnel.signed_apps(icons.as_deref()).await
    });
    match result {
        Ok(apps) => {
            let clean = |s: &str| s.replace(['\t', '\n'], " ");
            let text: String = apps
                .iter()
                .map(|a| format!("{}\t{}\t{}\t{}\t{}\t{}\n", a.bundle_id, clean(&a.name), clean(&a.version), clean(&a.signer), a.expires, a.team))
                .collect();
            lines_out(text, out);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

fn lines_out(text: String, out: *mut *mut c_char) {
    if !out.is_null() {
        unsafe { *out = to_c(text) };
    }
}

/// Identifiants d'app : `out` = 1re ligne « restants\t<n ou ?> », puis
/// « id\tidentifiant\tnom\texpiration » par ligne. Retourne NULL ou l'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_list_app_ids(engine: *mut SlEngine, out: *mut *mut c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    match sl.runtime.block_on(sl.engine.app_ids()) {
        Ok((ids, available)) => {
            let mut text = format!("restants\t{}\n", available.map(|n| n.to_string()).unwrap_or("?".into()));
            for a in ids {
                text.push_str(&format!("{}\t{}\t{}\t{}\n", a.id, a.bundle_id, a.name.replace('\t', " "), a.expires));
            }
            lines_out(text, out);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_delete_app_id(engine: *mut SlEngine, id: *const c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let Some(id) = (unsafe { from_c(id) }) else { return to_c("identifiant invalide") };
    match sl.runtime.block_on(sl.engine.delete_app_id(&id)) {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Certificats : « série\tnom\tmachine\texpiration\t1 si créé par Sideload Local » par ligne.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_list_certificates(engine: *mut SlEngine, out: *mut *mut c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    match sl.runtime.block_on(sl.engine.certificates()) {
        Ok(certs) => {
            let text: String = certs
                .iter()
                .map(|c| format!("{}\t{}\t{}\t{}\t{}\n", c.serial, c.name.replace('\t', " "), c.machine.replace('\t', " "), c.expires, c.ours as u8))
                .collect();
            lines_out(text, out);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_revoke_certificate(engine: *mut SlEngine, serial: *const c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let Some(serial) = (unsafe { from_c(serial) }) else { return to_c("numéro de série invalide") };
    match sl.runtime.block_on(sl.engine.revoke_certificate(&serial)) {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Nom, identifiant et icône d'une IPA. L'icône (PNG) est écrite dans
/// `icon_dest` si l'IPA en a une. `out_name` / `out_bundle_id` : à libérer.
/// Retourne false si l'IPA est illisible.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_ipa_info(
    ipa_path: *const c_char,
    icon_dest: *const c_char,
    out_name: *mut *mut c_char,
    out_bundle_id: *mut *mut c_char,
) -> bool {
    let Some(path) = (unsafe { from_c(ipa_path) }) else { return false };
    let Some(info) = crate::ipa_info(std::path::Path::new(&path)) else { return false };
    if let (Some(icon), Some(dest)) = (&info.icon, unsafe { from_c(icon_dest) }) {
        let _ = std::fs::write(dest, icon);
    }
    lines_out(info.name, out_name);
    lines_out(info.bundle_id, out_bundle_id);
    true
}

/// Détails d'une IPA, une ligne : « nom\tidentifiant\tversion\tbuild\tempreinte (virgules) ».
/// L'icône (PNG) est écrite dans `icon_dest` (peut être NULL). Retourne NULL ou l'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_ipa_details(ipa_path: *const c_char, icon_dest: *const c_char, out: *mut *mut c_char) -> *mut c_char {
    let Some(path) = (unsafe { from_c(ipa_path) }) else { return to_c("chemin invalide") };
    let Some(info) = crate::ipa_info(std::path::Path::new(&path)) else { return to_c("IPA illisible") };
    if let (Some(icon), Some(dest)) = (&info.icon, unsafe { from_c(icon_dest) }) {
        let _ = std::fs::write(dest, icon);
    }
    let clean = |s: &str| s.replace(['\t', '\n', ','], " ");
    lines_out(
        format!(
            "{}\t{}\t{}\t{}\t{}",
            clean(&info.name),
            info.bundle_id,
            clean(&info.version),
            clean(&info.build),
            info.fingerprint.iter().map(|f| clean(f)).collect::<Vec<_>>().join(",")
        ),
        out,
    );
    std::ptr::null_mut()
}

/// Désinstalle `bundle_id` de l'iPhone. Retourne NULL ou l'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_uninstall(engine: *mut SlEngine, pairing: *const u8, pairing_len: usize, ip: *const c_char, port: u16, bundle_id: *const c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let Some(id) = (unsafe { from_c(bundle_id) }).filter(|s| !s.is_empty()) else { return to_c("identifiant invalide") };
    let result = sl.runtime.block_on(async {
        let mut tunnel = connect(&host, port, &pairing).await?;
        tunnel.uninstall(&id).await
    });
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Prépare `ipa_path` sous l'identifiant `bundle_id` (mise à jour de Sideload Local).
/// `out_path` : dossier .app à passer à sl_install (à libérer). Retourne NULL ou l'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_prepare_app(engine: *mut SlEngine, ipa_path: *const c_char, bundle_id: *const c_char, out_path: *mut *mut c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let (Some(ipa), Some(id)) = (unsafe { from_c(ipa_path) }, unsafe { from_c(bundle_id) }) else { return to_c("argument invalide") };
    match sl.engine.prepare_with_bundle_id(std::path::Path::new(&ipa), &id) {
        Ok(dir) => {
            lines_out(dir.to_string_lossy().into_owned(), out_path);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Rappel de progression : le contexte vient de l'app, qui le garde vivant pendant l'appel.
fn reporter(progress: ProgressFn, ctx: *mut c_void) -> impl Fn(&str, f64) + Send + Sync {
    let ctx = Ctx(ctx as usize);
    move |step: &str, fraction: f64| {
        if let Ok(step) = CString::new(step) {
            progress(ctx.ptr(), step.as_ptr(), fraction);
        }
    }
}

/// Extrait l'IPA et applique les changements de `options`, une ligne « clé\tvaleur » par
/// changement : id, nom, icones (dossier), ios, tweak (répétable). `out_path` : dossier .app
/// à passer à sl_install (à libérer). Retourne NULL ou l'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_customize_app(engine: *mut SlEngine, ipa_path: *const c_char, options: *const c_char, out_path: *mut *mut c_char) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let (Some(ipa), Some(options)) = (unsafe { from_c(ipa_path) }, unsafe { from_c(options) }) else { return to_c("argument invalide") };
    let result = Customization::parse(&options).and_then(|o| sl.engine.customize(std::path::Path::new(&ipa), &o));
    match result {
        Ok(dir) => {
            lines_out(dir.to_string_lossy().into_owned(), out_path);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Copie les données (Documents, Library) de l'app `bundle_id` dans l'archive `path`,
/// ou les remplace par celles de l'archive si `restore`. Retourne NULL ou l'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_app_data(
    engine: *mut SlEngine,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    bundle_id: *const c_char,
    path: *const c_char,
    restore: bool,
    progress: ProgressFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let (Some(id), Some(path)) = (unsafe { from_c(bundle_id) }, unsafe { from_c(path) }) else { return to_c("argument invalide") };
    let report = reporter(progress, ctx);
    let result = sl.runtime.block_on(async {
        let mut tunnel = connect(&host, port, &pairing).await?;
        let path = std::path::Path::new(&path);
        if restore { tunnel.restore_data(&id, path, &report).await } else { tunnel.backup_data(&id, path, &report).await }
    });
    match result {
        Ok(_) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Tunnel avec les services développeur (JIT, position simulée) : monte l'image développeur
/// si elle ne l'est pas. Erreur « IMAGE » : ses fichiers manquent dans `dir`.
async fn developer_tunnel(host: &str, port: u16, pairing: &DevicePairing, dir: &str, mounting: impl Fn()) -> Result<Tunnel, String> {
    let mut tunnel = connect(host, port, pairing).await?;
    if tunnel.has_developer_services() {
        return Ok(tunnel);
    }
    let dir = std::path::Path::new(dir);
    if !["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"].iter().all(|n| dir.join(n).is_file()) {
        return Err("IMAGE".into());
    }
    let ecid = pairing.ecid.ok_or("Le fichier d'appairage ne contient pas l'ECID de l'iPhone : recrée-le.")?;
    mounting();
    tunnel.mount_developer_image(dir, ecid).await?;
    // Les nouveaux services n'apparaissent que dans un nouveau tunnel.
    drop(tunnel);
    tunnel = connect(host, port, pairing).await?;
    if !tunnel.has_developer_services() {
        return Err("L'image développeur est montée, mais iOS ne montre pas encore ses services : réessaie dans quelques secondes.".into());
    }
    Ok(tunnel)
}

/// Ouvre l'app `bundle_id` avec JIT activé. `image_dir` : dossier de l'image développeur
/// (montée seulement si elle ne l'est pas). Retourne NULL ou l'erreur ; l'erreur
/// « IMAGE » veut dire : télécharge l'image développeur dans `image_dir` et recommence.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_enable_jit(
    engine: *mut SlEngine,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    bundle_id: *const c_char,
    image_dir: *const c_char,
    progress: ProgressFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let (Some(id), Some(dir)) = (unsafe { from_c(bundle_id) }, unsafe { from_c(image_dir) }) else { return to_c("argument invalide") };
    let report = reporter(progress, ctx);
    let result: Result<(), String> = sl.runtime.block_on(async {
        let mut tunnel = developer_tunnel(&host, port, &pairing, &dir, || report("Montage de l'image développeur…", 0.2)).await?;
        tunnel.enable_jit(&id, &report).await
    });
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Archive le dossier `dir` dans `dest` (`unzip` faux), ou extrait l'archive `dest` dans `dir`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_archive(dir: *const c_char, archive: *const c_char, unzip: bool) -> *mut c_char {
    let (Some(dir), Some(archive)) = (unsafe { from_c(dir) }, unsafe { from_c(archive) }) else { return to_c("argument invalide") };
    let (dir, archive) = (std::path::Path::new(&dir), std::path::Path::new(&archive));
    let result = if unzip { crate::appdata::unzip(archive, dir) } else { crate::appdata::zip_dir(dir, archive) };
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Position simulée. Moteur séparé de `SlEngine` : ni une installation en cours, ni un
/// changement de serveur anisette ne doivent couper la simulation.
pub struct SlLocation {
    runtime: tokio::runtime::Runtime,
    session: Option<LocationSession>,
}

#[unsafe(no_mangle)]
pub extern "C" fn sl_location_new() -> *mut SlLocation {
    match tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() {
        Ok(runtime) => Box::into_raw(Box::new(SlLocation { runtime, session: None })),
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_location_free(location: *mut SlLocation) {
    if !location.is_null() {
        drop(unsafe { Box::from_raw(location) });
    }
}

/// Ouvre le tunnel, monte l'image développeur si besoin, puis fixe la position. Remplace
/// une session déjà ouverte. Retourne NULL, ou l'erreur (« IMAGE » : voir `sl_enable_jit`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_location_start(
    location: *mut SlLocation,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    image_dir: *const c_char,
    latitude: f64,
    longitude: f64,
) -> *mut c_char {
    let Some(sl) = (unsafe { location.as_mut() }) else { return to_c("moteur absent") };
    let pairing = match unsafe { read_pairing(pairing, pairing_len) } {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let host = unsafe { from_c(ip) }.unwrap_or_default();
    let Some(dir) = (unsafe { from_c(image_dir) }) else { return to_c("argument invalide") };
    sl.session = None;
    let result = sl.runtime.block_on(async {
        let tunnel = developer_tunnel(&host, port, &pairing, &dir, || tracing::info!("Montage de l'image développeur…")).await?;
        LocationSession::open(tunnel, latitude, longitude).await
    });
    match result {
        Ok(session) => {
            sl.session = Some(session);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Déplace la position sans rouvrir la connexion.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_location_set(location: *mut SlLocation, latitude: f64, longitude: f64) -> *mut c_char {
    let Some(sl) = (unsafe { location.as_mut() }) else { return to_c("moteur absent") };
    let Some(session) = sl.session.as_ref() else { return to_c("Le tunnel n'est pas ouvert.") };
    match sl.runtime.block_on(session.set(latitude, longitude)) {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => to_c(e),
    }
}

/// Ferme la session ; `clear` rend d'abord sa vraie position à l'iPhone.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_location_stop(location: *mut SlLocation, clear: bool) {
    let Some(sl) = (unsafe { location.as_mut() }) else { return };
    if let Some(session) = sl.session.take() {
        if clear {
            sl.runtime.block_on(session.clear());
        }
    }
}

// MARK: Installation sans VPN (voir web.rs)

pub struct SlWeb {
    server: Option<crate::web::WebServer>,
    runtime: tokio::runtime::Runtime,
}

/// Crée l'autorité de cet iPhone (certificat puis clé, en PEM) dans `out`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_web_authority(out: *mut *mut c_char) -> *mut c_char {
    match crate::web::create_authority() {
        Ok(pem) => {
            lines_out(pem, out);
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Démarre le serveur local : https si `authority` n'est pas NULL, sinon http.
/// Remplit `out` (à libérer avec sl_web_free) et `out_port`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_web_start(authority: *const c_char, out: *mut *mut SlWeb, out_port: *mut u16) -> *mut c_char {
    let authority = unsafe { from_c(authority) };
    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().worker_threads(2).build() {
        Ok(r) => r,
        Err(e) => return to_c(format!("Serveur local : {e}")),
    };
    match runtime.block_on(crate::web::WebServer::start(authority.as_deref())) {
        Ok(server) => {
            unsafe {
                *out_port = server.port;
                *out = Box::into_raw(Box::new(SlWeb { server: Some(server), runtime }));
            }
            std::ptr::null_mut()
        }
        Err(e) => to_c(e),
    }
}

/// Sert `data` à l'adresse `path`, ou le fichier `file` s'il n'est pas NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_web_serve(web: *const SlWeb, path: *const c_char, kind: *const c_char, data: *const u8, len: usize, file: *const c_char) {
    let Some(server) = (unsafe { web.as_ref() }).and_then(|w| w.server.as_ref()) else { return };
    let (Some(path), Some(kind)) = (unsafe { (from_c(path), from_c(kind)) }) else { return };
    match unsafe { from_c(file) } {
        Some(file) => server.serve_file(&path, &kind, PathBuf::from(file)),
        None => server.serve_bytes(&path, &kind, unsafe { bytes(data, len) }),
    }
}

/// Avancée de `path` : -1 jamais demandé, 0…1 en cours, 2 envoyé jusqu'au bout.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_web_progress(web: *const SlWeb, path: *const c_char) -> f64 {
    let path = unsafe { from_c(path) }.unwrap_or_default();
    unsafe { web.as_ref() }.and_then(|w| w.server.as_ref()).map_or(-1.0, |s| s.progress(&path))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_web_free(web: *mut SlWeb) {
    if web.is_null() {
        return;
    }
    let mut web = unsafe { Box::from_raw(web) };
    web.server = None;
    web.runtime.shutdown_background();
}

/// Avancée d'un téléchargement Telegram : octets reçus, total. Retourner 0 pour l'arrêter.
pub type TelegramProgressFn = extern "C" fn(ctx: *mut c_void, received: u64, total: u64) -> i32;

/// Demande à Telegram (voir telegram.rs) : JSON à l'aller, JSON dans `out` au retour. NULL si c'est bon.
/// Bloque le fil jusqu'à la réponse.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_telegram(request: *const c_char, progress: Option<TelegramProgressFn>, ctx: *mut c_void, out: *mut *mut c_char) -> *mut c_char {
    let Some(request) = (unsafe { from_c(request) }).and_then(|r| serde_json::from_str(&r).ok()) else { return to_c("demande invalide") };
    let runtime = match crate::telegram::runtime() {
        Ok(runtime) => runtime,
        Err(e) => return to_c(e),
    };
    let ctx = Ctx(ctx as usize);
    let report: crate::telegram::Progress = std::sync::Arc::new(move |received, total| progress.is_none_or(|f| f(ctx.ptr(), received, total) != 0));
    // Tâche à part : une panique de la bibliothèque devient une erreur, pas un plantage de l'app.
    match runtime.block_on(async { runtime.spawn(crate::telegram::call(request, report)).await }) {
        Ok(Ok(answer)) => {
            lines_out(answer.to_string(), out);
            std::ptr::null_mut()
        }
        Ok(Err(e)) => to_c(e),
        Err(_) => to_c("Telegram a donné une réponse inattendue."),
    }
}

/// Vrai si cette version de Solo a ses propres identifiants d'application Telegram.
#[unsafe(no_mangle)]
pub extern "C" fn sl_telegram_ready() -> bool {
    crate::telegram::builtin().is_some()
}

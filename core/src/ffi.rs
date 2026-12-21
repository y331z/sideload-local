//! Interface C pour l'app iOS. Toutes les fonctions sont bloquantes : les
//! appeler depuis une file d'arrière-plan. Les rappels (code 2FA, choix du
//! certificat à révoquer) sont appelés sur un fil d'arrière-plan et peuvent
//! bloquer en attendant la réponse de l'utilisateur.

use std::{
    ffi::{CStr, CString, c_char, c_void},
    net::{IpAddr, SocketAddr},
    path::PathBuf,
};

use crate::{AppIdChoice, DevelopmentCertificate, DevicePairing, Engine, TwoFactorCallbackParams, TwoFactorCallbackResponse, open_tunnel};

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

/// Signe et installe `ipa_path`. Retourne NULL si c'est bon (et remplit
/// `out_bundle_id` / `out_name`, à libérer), sinon le message d'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_install(
    engine: *mut SlEngine,
    pairing: *const u8,
    pairing_len: usize,
    ip: *const c_char,
    port: u16,
    ipa_path: *const c_char,
    progress: ProgressFn,
    certs: CertsFn,
    app_ids: CertsFn,
    ctx: *mut c_void,
    out_bundle_id: *mut *mut c_char,
    out_name: *mut *mut c_char,
) -> *mut c_char {
    let Some(sl) = (unsafe { engine.as_mut() }) else { return to_c("moteur absent") };
    if pairing.is_null() {
        return to_c("fichier d'appairage absent");
    }
    let pairing = match DevicePairing::parse(unsafe { std::slice::from_raw_parts(pairing, pairing_len) }) {
        Ok(p) => p,
        Err(e) => return to_c(e),
    };
    let Some(host) = (unsafe { from_c(ip) }).map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) else {
        return to_c("adresse IP invalide");
    };
    let Some(ipa) = (unsafe { from_c(ipa_path) }) else { return to_c("chemin de l'IPA invalide") };
    let port = if port == 0 { pairing.port } else { port };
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
        report("Connexion à l'iPhone…", 0.0);
        // Une adresse IP, ou un nom (ex. iPhone.local) résolu ici.
        let addr = match host.parse::<IpAddr>() {
            Ok(ip) => SocketAddr::new(ip, port),
            Err(_) => {
                let found: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), port)).await.map(Iterator::collect).unwrap_or_default();
                found.iter().find(|a| a.is_ipv4()).or(found.first()).copied().ok_or_else(|| format!("Adresse « {host} » introuvable"))?
            }
        };
        let mut tunnel = open_tunnel(addr, &pairing.remote_pairing).await?;
        let choose = move |list: &[AppIdChoice]| {
            let text: String = list.iter().map(|c| format!("{}\t{}\t{}\n", c.bundle_id, c.name, c.expires)).collect();
            let c_text = CString::new(text.replace('\0', " ")).unwrap_or_default();
            ask(|out, len| app_ids(ctx.ptr(), c_text.as_ptr(), out, len)).filter(|s| !s.is_empty())
        };
        sl.engine.sign_and_install(&mut tunnel, &pairing, PathBuf::from(ipa), report, certs_cb, choose).await
    });
    match result {
        Ok(app) => {
            unsafe {
                if !out_bundle_id.is_null() {
                    *out_bundle_id = to_c(app.bundle_id);
                }
                if !out_name.is_null() {
                    *out_name = to_c(app.name);
                }
            }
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

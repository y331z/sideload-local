//! Création du fichier d'appairage directement sur l'iPhone (iOS 27 et plus), sans ordinateur.
//!
//! Depuis iOS 27, l'iPhone peut démarrer lui-même un jumelage vers un « ordinateur » annoncé
//! sur le réseau local (`_remotepairing-pairable-host._tcp`) : Réglages › Confidentialité et
//! sécurité › Mode développeur › « Jumeler avec … ». L'app joue le rôle de cet ordinateur :
//! elle écoute ici, l'annonce Bonjour est faite par iOS (NetService, côté Swift), et l'échange
//! de clés donne le contenu de GPSLocal-iPhone.plist.
//!
//! Fichier commun à Sideload Local et GPS Local : ne dépend que d'idevice, plist et tokio.

use std::{
    ffi::{CStr, CString, c_char},
    net::{Ipv4Addr, TcpListener},
    sync::{Arc, Mutex},
    time::Duration,
};

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use tokio::{net::TcpStream, sync::Notify};

/// Port habituel du service Remote Pairing (retrouvé par Bonjour s'il change).
const REMOTE_PAIRING_PORT: u64 = 49152;

/// Une connexion qui n'avance plus ne doit pas bloquer les suivantes. Compte le temps de taper le code.
const PAIR_TIMEOUT: Duration = Duration::from_secs(180);

/// Un jumelage en attente : prise d'écoute, identité de l'app et signal d'annulation.
pub struct LpHost {
    listener: TcpListener,
    file: RpPairingFile,
    info: PairableHostInfo,
    cancel: Notify,
    /// Code à taper dans Réglages, le temps d'un essai (sinon vide).
    code: Arc<Mutex<String>>,
}

impl LpHost {
    fn new(name: &str) -> Result<Self, String> {
        let listener = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)).map_err(|e| format!("Écoute sur le réseau local : {e}"))?;
        listener.set_nonblocking(true).map_err(|e| e.to_string())?;
        // L'identité dépend du nom : chaque app a la sienne, et n'annule pas celle des autres.
        let file = RpPairingFile::generate(name);
        // iOS n'affiche que des ordinateurs : il faut un modèle de Mac.
        let mut info = PairableHostInfo::generate(name, "Mac17,7");
        // Un code au hasard à chaque essai, affiché par l'app, au lieu de 000000.
        info.allows_pinless_pairing = false;
        Ok(Self { listener, file, info, cancel: Notify::new(), code: Arc::default() })
    }

    /// Ce que Swift doit annoncer : « port », « identifiant », puis « clé\tvaleur » (TXT).
    fn announcement(&self) -> Result<String, String> {
        let port = self.listener.local_addr().map_err(|e| e.to_string())?.port();
        let mut text = format!("{port}\n{}", self.file.identifier);
        for (key, value) in self.info.mdns_txt_records(&self.file.identifier) {
            text.push_str(&format!("\n{key}\t{value}"));
        }
        Ok(text)
    }

    /// Attend que cet iPhone se connecte, fait l'échange de clés et rend le plist (XML).
    async fn accept(&self, timeout: Duration) -> Result<String, String> {
        let listener = self.listener.try_clone().and_then(tokio::net::TcpListener::from_std).map_err(|e| e.to_string())?;
        let mut last_error = None;
        let wait = async {
            loop {
                let (stream, _) = listener.accept().await.map_err(|e| format!("Connexion de l'iPhone : {e}"))?;
                if !is_this_device(&stream) {
                    last_error = Some("Un autre appareil a répondu : c'est cet iPhone qu'il faut jumeler.".to_string());
                    continue;
                }
                match self.pair(stream).await {
                    Ok(plist) => return Ok(plist),
                    // iOS peut ouvrir une connexion puis l'abandonner : on continue d'écouter.
                    Err(e) => last_error = Some(e),
                }
            }
        };
        tokio::select! {
            result = wait => result,
            _ = self.cancel.notified() => Err("Annulé".into()),
            _ = tokio::time::sleep(timeout) => Err("DELAI".into()),
        }
        .map_err(|e: String| match (e.as_str(), last_error) {
            ("DELAI", Some(cause)) => format!("Le jumelage n'a pas abouti : {cause}"),
            ("DELAI", None) => "Aucun jumelage reçu de l'iPhone dans le temps prévu.".into(),
            _ => e,
        })
    }

    async fn pair(&self, stream: TcpStream) -> Result<String, String> {
        let mut file = self.file.clone();
        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), self.info.clone());
        let code = self.code.clone();
        let show = |pin: String| async move { *code.lock().unwrap() = pin };
        let result = tokio::time::timeout(PAIR_TIMEOUT, host.accept(&mut file, show)).await;
        self.code.lock().unwrap().clear();
        let peer = result
            .map_err(|_| "l'iPhone n'a pas terminé l'échange.".to_string())?
            .map_err(|e| format!("{e:?}"))?;
        pairing_plist(&peer.remotepairing_udid, file.to_bytes())
    }
}

/// Vrai si la connexion vient de cet iPhone lui-même (même adresse des deux côtés).
fn is_this_device(stream: &TcpStream) -> bool {
    matches!((stream.peer_addr(), stream.local_addr()), (Ok(peer), Ok(local)) if peer.ip() == local.ip())
}

/// ECID lu dans l'UDID : « 00008110-000A1B2C3D4E5F6A », la seconde partie est l'ECID
/// (tous les iPhone compatibles avec iOS 27).
fn ecid_from_udid(udid: &str) -> Option<u64> {
    let (chip, ecid) = udid.split_once('-')?;
    let hex = |s: &str| s.chars().all(|c| c.is_ascii_hexdigit());
    if chip.len() != 8 || ecid.len() != 16 || !hex(chip) || !hex(ecid) {
        return None;
    }
    u64::from_str_radix(ecid, 16).ok().filter(|n| *n != 0)
}

/// Le même fichier que celui de gpslocal-pair (format « GPSLocal/1 »).
fn pairing_plist(udid: &str, remote_pairing: Vec<u8>) -> Result<String, String> {
    let ecid = ecid_from_udid(udid).ok_or("L'iPhone a donné un identifiant (UDID) inattendu.")?;
    let mut dict = plist::Dictionary::new();
    dict.insert("ECID".into(), plist::Value::Integer(ecid.into()));
    dict.insert("Format".into(), "GPSLocal/1".into());
    dict.insert("RemotePairing".into(), plist::Value::Data(remote_pairing));
    dict.insert("RemotePairingPort".into(), plist::Value::Integer(REMOTE_PAIRING_PORT.into()));
    dict.insert("UDID".into(), udid.into());
    let mut out = Vec::new();
    plist::to_writer_xml(&mut out, &dict).map_err(|e| e.to_string())?;
    String::from_utf8(out).map_err(|e| e.to_string())
}

fn c_string(text: String) -> *mut c_char {
    CString::new(text.replace('\0', " ")).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// Prépare un jumelage au nom `name` (affiché par iOS : « Jumeler avec <name> »).
/// `out` : l'annonce Bonjour à publier, ou le message d'erreur si le résultat est NULL.
/// `out` se libère avec lp_string_free, le résultat avec lp_host_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lp_host_new(name: *const c_char, out: *mut *mut c_char) -> *mut LpHost {
    if name.is_null() || out.is_null() {
        return std::ptr::null_mut();
    }
    let name = unsafe { CStr::from_ptr(name) }.to_string_lossy().into_owned();
    match LpHost::new(&name).and_then(|h| h.announcement().map(|a| (h, a))) {
        Ok((host, text)) => {
            unsafe { *out = c_string(text) };
            Box::into_raw(Box::new(host))
        }
        Err(e) => {
            unsafe { *out = c_string(e) };
            std::ptr::null_mut()
        }
    }
}

/// Attend le jumelage (bloquant : à appeler hors du fil principal). Retourne NULL si c'est
/// bon (`out_plist` = contenu de GPSLocal-iPhone.plist), sinon le message d'erreur.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lp_host_accept(host: *const LpHost, timeout_seconds: u32, out_plist: *mut *mut c_char) -> *mut c_char {
    let Some(host) = (unsafe { host.as_ref() }) else { return c_string("jumelage non préparé".into()) };
    if out_plist.is_null() {
        return c_string("argument invalide".into());
    }
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(r) => r,
        Err(e) => return c_string(e.to_string()),
    };
    match runtime.block_on(host.accept(Duration::from_secs(timeout_seconds.into()))) {
        Ok(text) => {
            unsafe { *out_plist = c_string(text) };
            std::ptr::null_mut()
        }
        Err(e) => c_string(e),
    }
}

/// Code à taper dans Réglages (à libérer avec lp_string_free), ou NULL si iOS n'en demande pas.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lp_host_code(host: *const LpHost) -> *mut c_char {
    let code = unsafe { host.as_ref() }.map(|h| h.code.lock().unwrap().clone()).unwrap_or_default();
    if code.is_empty() { std::ptr::null_mut() } else { c_string(code) }
}

/// Interrompt lp_host_accept depuis un autre fil.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lp_host_cancel(host: *const LpHost) {
    if let Some(host) = unsafe { host.as_ref() } {
        host.cancel.notify_one();
    }
}

/// À appeler une seule fois, quand lp_host_accept est terminé.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lp_host_free(host: *mut LpHost) {
    if !host.is_null() {
        drop(unsafe { Box::from_raw(host) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn lp_string_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use idevice::remote_pairing::RemotePairingClient;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    const UDID: &str = "00008110-000A1B2C3D4E5F6A";

    #[test]
    fn plist_au_format_gpslocal() {
        assert_eq!(ecid_from_udid(UDID), Some(0x000A_1B2C_3D4E_5F6A));
        for bad in ["", "abc", "00008110-XYZ", "3f2504e0-4f89-11d3-9a0c-0305e82c3301", "00008110-0000000000000000"] {
            assert!(ecid_from_udid(bad).is_none(), "{bad}");
        }
        let file = RpPairingFile::generate("Test");
        let xml = pairing_plist(UDID, file.to_bytes()).unwrap();
        let dict: plist::Dictionary = plist::from_bytes(xml.as_bytes()).unwrap();
        assert_eq!(dict.get("Format").unwrap().as_string(), Some("GPSLocal/1"));
        assert_eq!(dict.get("ECID").unwrap().as_unsigned_integer(), Some(0x000A_1B2C_3D4E_5F6A));
        assert_eq!(dict.get("RemotePairingPort").unwrap().as_unsigned_integer(), Some(49152));
        let back = RpPairingFile::from_bytes(dict.get("RemotePairing").unwrap().as_data().unwrap()).unwrap();
        assert_eq!(back.identifier, file.identifier);
        assert_eq!(back.private_key_bytes(), file.private_key_bytes());
    }

    #[test]
    fn une_identite_par_app() {
        let a = LpHost::new("Sideload Local").unwrap();
        let b = LpHost::new("GPS Local").unwrap();
        assert_ne!(a.file.identifier, b.file.identifier);
        assert_ne!(a.file.identifier, RpPairingFile::generate("GPSLocal").identifier);
        let text = a.announcement().unwrap();
        assert!(text.contains("\nname\tSideload Local") && text.contains("\nauthTag\t"), "{text}");
    }

    /// Joue le rôle de l'iPhone : poignée de main, puis échange de clés complet.
    async fn fake_iphone(port: u16, code: Arc<Mutex<String>>) -> Result<RpPairingFile, String> {
        let mut s = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await.map_err(|e| e.to_string())?;
        let hello = br#"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":false},"wireProtocolVersion":26}}}}}}},"originatedBy":"host","sequenceNumber":0}"#;
        s.write_all(b"RPPairing").await.unwrap();
        s.write_all(&(hello.len() as u16).to_be_bytes()).await.unwrap();
        s.write_all(hello).await.unwrap();
        let mut head = [0u8; 11];
        s.read_exact(&mut head).await.map_err(|e| e.to_string())?;
        let mut body = vec![0u8; u16::from_be_bytes([head[9], head[10]]) as usize];
        s.read_exact(&mut body).await.unwrap();
        assert!(String::from_utf8_lossy(&body).contains("\"allowsPinlessPairing\":false"));
        let mut file = RpPairingFile::generate("iPhone de test");
        let mut client = RemotePairingClient::new(RpPairingSocket::new(s), "iPhone de test");
        let read = || async {
            // L'utilisateur recopie le code affiché par l'app.
            loop {
                let shown = code.lock().unwrap().clone();
                if !shown.is_empty() {
                    assert!(shown.len() == 6 && shown.chars().all(|c| c.is_ascii_digit()), "{shown}");
                    return shown;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        client.pair(&mut file, read).await.map_err(|e| format!("{e:?}"))?;
        Ok(file)
    }

    /// Tout le trajet : connexion, code SRP, échange chiffré des identités, plist.
    /// Le client d'idevice n'envoie pas `remotepairing_udid` (un vrai iPhone, si) : avec la
    /// bibliothèque d'origine, l'échange s'arrête à la lecture de l'identité déchiffrée.
    #[tokio::test]
    async fn echange_de_cles_complet() {
        let host = LpHost::new("Sideload Local").unwrap();
        let port = host.listener.local_addr().unwrap().port();
        let phone = tokio::spawn(fake_iphone(port, host.code.clone()));
        match host.accept(Duration::from_secs(5)).await {
            Ok(xml) => {
                let phone_file = phone.await.unwrap().unwrap();
                assert_eq!(phone_file.alt_irk.as_deref(), Some(&host.info.alt_irk[..]));
                let dict: plist::Dictionary = plist::from_bytes(xml.as_bytes()).unwrap();
                assert_eq!(dict.get("UDID").unwrap().as_string(), Some(UDID));
                let file = RpPairingFile::from_bytes(dict.get("RemotePairing").unwrap().as_data().unwrap()).unwrap();
                assert_eq!(file.private_key_bytes(), host.file.private_key_bytes());
                assert!(file.alt_irk.is_some());
                println!("ECHANGE COMPLET");
            }
            Err(e) => assert!(e.contains("remotepairing_udid"), "{e}"),
        }
        // Le code ne sert qu'une fois.
        assert!(host.code.lock().unwrap().is_empty());
    }

    #[test]
    fn annulation_et_delai() {
        let name = CString::new("Sideload Local").unwrap();
        unsafe {
            let mut out = std::ptr::null_mut();
            let host = lp_host_new(name.as_ptr(), &mut out);
            assert!(!host.is_null());
            lp_string_free(out);
            let mut plist = std::ptr::null_mut();
            let e = lp_host_accept(host, 1, &mut plist);
            assert!(CStr::from_ptr(e).to_string_lossy().contains("Aucun jumelage"));
            lp_string_free(e);
            let address = host as usize;
            let t = std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(200));
                lp_host_cancel(address as *const LpHost);
            });
            let started = std::time::Instant::now();
            let e = lp_host_accept(host, 30, &mut plist);
            assert_eq!(CStr::from_ptr(e).to_string_lossy(), "Annulé");
            assert!(started.elapsed() < Duration::from_secs(5) && plist.is_null());
            lp_string_free(e);
            t.join().unwrap();
            lp_host_free(host);
        }
    }
}

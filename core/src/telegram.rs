//! Telegram (facultatif) : connexion au compte de l'utilisateur, lecture de ses canaux
//! et téléchargement des fichiers qui y sont postés.
//!
//! Lecture seule : ce module n'écrit rien sur Telegram, à part ouvrir et fermer la session.
//! Il ne garde rien sur le disque : l'app reçoit la session et la range dans le trousseau d'iOS.

use std::{
    collections::HashMap,
    io::SeekFrom,
    path::Path,
    sync::{Arc, Mutex as StdMutex, OnceLock},
    time::Duration,
};

use grammers_client::{
    Client, SignInError,
    client::{LoginToken, PasswordToken},
    media::Media,
    message::Message,
    peer::Peer,
    sender::{ConnectionParams, InvocationError, SenderPool},
    session::{
        Session,
        storages::MemorySession,
        types::{DcOption, PeerId, PeerInfo, PeerRef},
    },
    tl,
};
use serde_json::{Value, json};
use tokio::{
    io::{AsyncSeekExt, AsyncWriteExt},
    sync::Mutex,
};
use tracing::{info, warn};

type Result<T> = std::result::Result<T, String>;

/// Avancée : octets reçus et total. Rend `false` pour arrêter.
pub type Progress = Arc<dyn Fn(u64, u64) -> bool + Send + Sync>;

const CHUNK: u64 = 512 * 1024;
/// Message d'arrêt demandé par l'app (pause, annulation).
pub const STOPPED: &str = "ARRÊT";

/// Identifiants d'application de cette version de Solo, s'ils ont été donnés à la compilation.
pub fn builtin() -> Option<(i32, &'static str)> {
    let id = option_env!("SOLO_TELEGRAM_API_ID")?.trim().parse().ok()?;
    let hash = option_env!("SOLO_TELEGRAM_API_HASH")?.trim();
    (!hash.is_empty()).then_some((id, hash))
}

struct Connection {
    api_id: i32,
    api_hash: String,
    session: Arc<MemorySession>,
    client: Client,
    runner: tokio::task::JoinHandle<()>,
    /// Canaux déjà trouvés : Telegram limite le nombre de recherches par nom.
    channels: StdMutex<HashMap<String, PeerRef>>,
    /// Fichiers déjà trouvés, pour lire plusieurs morceaux de suite.
    files: StdMutex<HashMap<(String, i32), Media>>,
    /// À garder avec la session : sans eux, un canal privé n'est plus joignable.
    peers: StdMutex<HashMap<String, PeerInfo>>,
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.client.disconnect();
        self.runner.abort();
    }
}

#[derive(Default)]
struct State {
    connection: Option<Arc<Connection>>,
    code: Option<LoginToken>,
    password: Option<PasswordToken>,
}

fn state() -> &'static Mutex<State> {
    static STATE: OnceLock<Mutex<State>> = OnceLock::new();
    STATE.get_or_init(Default::default)
}

pub fn runtime() -> Result<&'static tokio::runtime::Runtime> {
    static RUNTIME: OnceLock<Option<tokio::runtime::Runtime>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| tokio::runtime::Builder::new_multi_thread().enable_all().worker_threads(2).build().ok())
        .as_ref()
        .ok_or_else(|| "Telegram : moteur indisponible".to_string())
}

/// Erreur de Telegram, en clair.
fn explain(e: &InvocationError) -> String {
    match e {
        InvocationError::Rpc(rpc) => match rpc.name.as_str() {
            "API_ID_INVALID" => "API_ID_INVALID : Telegram ne reconnaît pas cet api_id ou cet api_hash. Recopie-les depuis my.telegram.org.".into(),
            "PHONE_NUMBER_INVALID" => "Ce numéro n'est pas valable. Écris-le avec l'indicatif du pays, par exemple +33612345678.".into(),
            "PHONE_NUMBER_BANNED" => "Telegram a banni ce numéro.".into(),
            "PHONE_NUMBER_UNOCCUPIED" => "Aucun compte Telegram n'utilise ce numéro.".into(),
            "PHONE_CODE_EXPIRED" => "Ce code a expiré : demandes-en un nouveau.".into(),
            "FLOOD_WAIT" | "FLOOD_PREMIUM_WAIT" => format!("Telegram demande d'attendre {} avant de réessayer.", wait(rpc.value.unwrap_or(60))),
            "PHONE_NUMBER_FLOOD" | "PHONE_PASSWORD_FLOOD" => "Trop d'essais : Telegram demande d'attendre quelques heures.".into(),
            "AUTH_KEY_UNREGISTERED" | "SESSION_REVOKED" | "SESSION_EXPIRED" | "USER_DEACTIVATED" | "AUTH_KEY_DUPLICATED" => {
                "SESSION : Telegram a fermé cette session. Reconnecte-toi.".into()
            }
            "CHANNEL_PRIVATE" | "CHANNEL_INVALID" => "Ce canal est privé et ton compte n'y est pas.".into(),
            name => format!("Telegram a répondu : {name}"),
        },
        other => format!("Telegram ne répond pas ({other})"),
    }
}

fn wait(seconds: u32) -> String {
    match seconds {
        0..120 => format!("{seconds} secondes"),
        120..7200 => format!("{} minutes", seconds.div_ceil(60)),
        _ => format!("{} heures", seconds.div_ceil(3600)),
    }
}

fn text<'a>(request: &'a Value, key: &str) -> &'a str {
    request[key].as_str().unwrap_or("").trim()
}

impl Connection {
    async fn open(api_id: i32, api_hash: &str, saved: &str) -> Result<Self> {
        let session = Arc::new(MemorySession::default());
        let mut peers = HashMap::new();
        if !saved.is_empty() {
            let data: Value = serde_json::from_str(saved).map_err(|e| format!("Session Telegram illisible : {e}"))?;
            for value in data["dcs"].as_array().into_iter().flatten() {
                if let Ok(dc) = serde_json::from_value::<DcOption>(value.clone()) {
                    session.set_dc_option(&dc).await.map_err(|e| e.to_string())?;
                }
            }
            if let Some(home) = data["home"].as_i64() {
                session.set_home_dc_id(home as i32).await.map_err(|e| e.to_string())?;
            }
            if let Ok(saved) = serde_json::from_value::<HashMap<String, PeerInfo>>(data["peers"].clone()) {
                for info in saved.values() {
                    session.cache_peer(info.clone()).await.map_err(|e| e.to_string())?;
                }
                peers = saved;
            }
        }
        let params = ConnectionParams {
            device_model: "iPhone".into(),
            system_version: "iOS".into(),
            app_version: env!("CARGO_PKG_VERSION").into(),
            system_lang_code: "fr".into(),
            lang_code: "fr".into(),
            ..Default::default()
        };
        let SenderPool { runner, handle, .. } = SenderPool::with_configuration(Arc::clone(&session), api_id, params);
        let client = Client::new(handle);
        let runner = tokio::spawn(async move {
            runner.run().await;
        });
        Ok(Self { api_id, api_hash: api_hash.into(), session, client, runner, channels: Default::default(), files: Default::default(), peers: StdMutex::new(peers) })
    }

    /// Ce que l'app doit garder pour ne pas redemander le code.
    fn saved(&self) -> Result<String> {
        let dcs: Vec<DcOption> = (1..=5).filter_map(|id| self.session.dc_option(id).ok().flatten()).filter(|dc| dc.auth_key.is_some()).collect();
        let home = self.session.home_dc_id().map_err(|e| e.to_string())?;
        let peers = self.peers.lock().map_err(|_| "session occupée")?.clone();
        Ok(json!({ "home": home, "dcs": dcs, "peers": peers }).to_string())
    }

    /// `key` : nom public du canal, ou « c/123456 » pour un canal privé.
    async fn channel(&self, key: &str) -> Result<PeerRef> {
        if let Some(known) = self.channels.lock().ok().and_then(|c| c.get(key).copied()) {
            return Ok(known);
        }
        let found = if let Some(id) = key.strip_prefix("c/") {
            let id = id.parse().ok().and_then(PeerId::channel).ok_or("Canal Telegram inconnu.")?;
            let info = self.session.peer(id).await.map_err(|e| e.to_string())?;
            let auth = info.and_then(|i| i.auth()).ok_or("Ce canal est privé : choisis-le dans la liste de tes canaux.")?;
            PeerRef { id, auth }
        } else {
            let peer = self.client.resolve_username(key).await.map_err(|e| explain(&e))?.ok_or(format!("Aucun canal « {key} » sur Telegram."))?;
            if matches!(peer, Peer::User(_)) {
                return Err(format!("« {key} » est une personne ou un robot, pas un canal."));
            }
            peer.to_ref().await.map_err(|e| e.to_string())?.ok_or("Ce canal n'est pas accessible.")?
        };
        if let Ok(mut channels) = self.channels.lock() {
            channels.insert(key.into(), found);
        }
        Ok(found)
    }

    /// Canaux et groupes du compte.
    async fn list(&self) -> Result<Value> {
        let mut dialogs = self.client.iter_dialogs().limit(1000);
        let mut list = Vec::new();
        while let Some(dialog) = dialogs.next().await.map_err(|e| explain(&e))? {
            let (peer, reference) = (dialog.peer(), dialog.peer_ref());
            if matches!(peer, Peer::User(_)) {
                continue;
            }
            // Les petits groupes à l'ancienne n'ont pas d'adresse t.me.
            let Some(id) = reference.id.bare_id().filter(|&id| PeerId::channel(id) == Some(reference.id)) else { continue };
            let key = match peer.username() {
                Some(name) => name.to_string(),
                None => format!("c/{id}"),
            };
            if let Ok(mut channels) = self.channels.lock() {
                channels.insert(key.clone(), reference);
            }
            if peer.username().is_none() {
                if let Ok(Some(info)) = self.session.peer(reference.id).await {
                    if let Ok(mut peers) = self.peers.lock() {
                        peers.insert(key.clone(), info);
                    }
                }
            }
            list.push(json!({ "key": key, "title": peer.name().unwrap_or(&key), "broadcast": matches!(peer, Peer::Channel(_)) }));
        }
        Ok(Value::Array(list))
    }

    /// Les fichiers postés (jusqu'à 600), puis les derniers messages pour leurs liens.
    async fn posts(&self, key: &str) -> Result<Value> {
        let peer = self.channel(key).await?;
        let mut posts: HashMap<i32, Value> = HashMap::new();
        let mut files = self.client.search_messages(peer).filter(tl::enums::MessagesFilter::InputMessagesFilterDocument).limit(600);
        while let Some(message) = files.next().await.map_err(|e| explain(&e))? {
            posts.insert(message.id(), describe(&message));
        }
        let mut recent = self.client.iter_messages(peer).limit(300);
        while let Some(message) = recent.next().await.map_err(|e| explain(&e))? {
            posts.entry(message.id()).or_insert_with(|| describe(&message));
        }
        let mut list: Vec<(i32, Value)> = posts.into_iter().collect();
        list.sort_by_key(|(id, _)| -id);
        Ok(Value::Array(list.into_iter().map(|(_, post)| post).collect()))
    }

    /// Télécharge le fichier du message, ou la suite s'il y en a déjà un début dans `path`.
    async fn download(&self, key: &str, message: i32, path: &Path, progress: Progress) -> Result<()> {
        let mut failures = 0;
        loop {
            match self.attempt(key, message, path, &progress).await {
                Ok(()) => return Ok(()),
                Err((error, retry)) => {
                    failures += 1;
                    if !retry || failures > 5 {
                        return Err(error);
                    }
                    warn!("Telegram : téléchargement coupé ({error}), nouvel essai {failures}/5");
                    tokio::time::sleep(Duration::from_secs(2 * failures)).await;
                }
            }
        }
    }

    /// Un morceau du fichier d'un message, et sa taille totale. Sert à lire la fiche d'une IPA sans la télécharger.
    async fn read(&self, key: &str, message: i32, offset: u64, length: u64) -> Result<(Vec<u8>, u64)> {
        const PART: u64 = 128 * 1024;
        let place = (key.to_string(), message);
        for last in [false, true] {
            let known = self.files.lock().ok().and_then(|files| files.get(&place).cloned());
            let media = match known {
                Some(media) => media,
                None => {
                    let peer = self.channel(key).await?;
                    let found = self.client.get_messages_by_id(peer, &[message]).await.map_err(|e| explain(&e))?.into_iter().flatten().next();
                    let media = found.and_then(|m| m.media()).ok_or("Ce fichier n'est plus dans le canal.")?;
                    if let Ok(mut files) = self.files.lock() {
                        files.insert(place.clone(), media.clone());
                    }
                    media
                }
            };
            let total = media.size().unwrap_or(0) as u64;
            let end = (offset + length).min(total);
            if offset >= end {
                return Ok((Vec::new(), total));
            }
            let start = offset / PART * PART;
            let mut data = Vec::new();
            let mut parts = self.client.iter_download(&media).chunk_size(PART as i32).skip_chunks((start / PART) as i32);
            let mut problem = None;
            while start + (data.len() as u64) < end {
                match tokio::time::timeout(Duration::from_secs(30), parts.next()).await {
                    Ok(Ok(Some(part))) => data.extend(part),
                    Ok(Ok(None)) => break,
                    Ok(Err(e)) => {
                        problem = Some(explain(&e));
                        break;
                    }
                    Err(_) => return Err("Telegram ne répond pas".into()),
                }
            }
            if let Some(problem) = problem {
                // L'adresse du fichier a pu expirer : on la redemande une fois.
                if let Ok(mut files) = self.files.lock() {
                    files.remove(&place);
                }
                if last {
                    return Err(problem);
                }
                continue;
            }
            if start + (data.len() as u64) < end {
                return Err("Le fichier reçu est incomplet.".into());
            }
            return Ok((data[(offset - start) as usize..(end - start) as usize].to_vec(), total));
        }
        Err("Telegram ne répond pas".into())
    }

    async fn attempt(&self, key: &str, message: i32, path: &Path, progress: &Progress) -> std::result::Result<(), (String, bool)> {
        let stop = |e: String| (e, false);
        let peer = self.channel(key).await.map_err(|e| {
            let network = e.starts_with("Telegram ne répond pas");
            (e, network)
        })?;
        let failed = |e: InvocationError| (explain(&e), !matches!(e, InvocationError::Rpc(ref rpc) if rpc.code != 500 && !rpc.name.starts_with("FILE_REFERENCE")));
        // Relu à chaque essai : l'adresse d'un fichier Telegram expire.
        let found = self.client.get_messages_by_id(peer, &[message]).await.map_err(failed)?.into_iter().flatten().next();
        let media = found.and_then(|m| m.media()).ok_or_else(|| stop("Ce fichier n'est plus dans le canal.".into()))?;
        let total = media.size().unwrap_or(0) as u64;
        let mut file = tokio::fs::OpenOptions::new().create(true).write(true).truncate(false).open(path).await.map_err(|e| stop(e.to_string()))?;
        let have = file.metadata().await.map(|m| m.len()).unwrap_or(0);
        // On reprend au dernier morceau entier.
        let mut done = if have > total { 0 } else { have / CHUNK * CHUNK };
        file.set_len(done).await.map_err(|e| stop(e.to_string()))?;
        file.seek(SeekFrom::Start(done)).await.map_err(|e| stop(e.to_string()))?;
        let mut parts = self.client.iter_download(&media).skip_chunks((done / CHUNK) as i32);
        while total == 0 || done < total {
            if !progress(done, total) {
                return Err(stop(STOPPED.into()));
            }
            let part = tokio::time::timeout(Duration::from_secs(60), parts.next())
                .await
                .map_err(|_| ("Telegram ne répond pas".to_string(), true))?
                .map_err(failed)?;
            let Some(part) = part else { break };
            file.write_all(&part).await.map_err(|e| stop(e.to_string()))?;
            done += part.len() as u64;
        }
        file.flush().await.map_err(|e| stop(e.to_string()))?;
        if total > 0 && done != total {
            return Err(("Le fichier reçu est incomplet.".into(), true));
        }
        progress(done, total);
        Ok(())
    }
}

/// Ce qui sert à l'app dans un message : texte, liens et fichier.
fn describe(message: &Message) -> Value {
    let mut links: Vec<String> = Vec::new();
    // Liens cachés derrière un mot, puis boutons sous le message. (Ceux écrits en entier sont dans le texte.)
    for entity in message.fmt_entities().into_iter().flatten() {
        if let tl::enums::MessageEntity::TextUrl(link) = entity {
            links.push(link.url.clone());
        }
    }
    if let Some(tl::enums::ReplyMarkup::ReplyInlineMarkup(markup)) = message.reply_markup() {
        for tl::enums::KeyboardInlineButtonRow::Row(row) in markup.rows {
            for button in row.buttons {
                let tl::enums::KeyboardInlineButton::Button(button) = button;
                if let tl::enums::InlineButtonType::Url(link) = button.r#type {
                    links.push(link.url);
                }
            }
        }
    }
    let (name, size) = match message.media() {
        Some(Media::Document(file)) => (file.name().unwrap_or("").to_string(), file.size().unwrap_or(0)),
        _ => Default::default(),
    };
    json!({ "id": message.id(), "date": message.date().as_second(), "text": message.text(), "links": links, "file": name, "size": size })
}

/// Connexion en cours, ou nouvelle à partir de la session gardée par l'app.
async fn connection(request: &Value) -> Result<Arc<Connection>> {
    let (id, hash) = match (request["api_id"].as_i64().and_then(|id| i32::try_from(id).ok()).filter(|&id| id > 0), text(request, "api_hash")) {
        (Some(id), hash) if !hash.is_empty() => (id, hash.to_string()),
        _ => builtin().map(|(id, hash)| (id, hash.to_string())).ok_or("Il manque l'api_id et l'api_hash de Telegram.")?,
    };
    let mut state = state().lock().await;
    if let Some(current) = &state.connection {
        if current.api_id == id && current.api_hash == hash && !current.runner.is_finished() {
            return Ok(Arc::clone(current));
        }
    }
    info!("Telegram : ouverture");
    let new = Arc::new(Connection::open(id, &hash, text(request, "session")).await?);
    state.connection = Some(Arc::clone(&new));
    Ok(new)
}

async fn signed_in(connection: &Connection) -> Result<Value> {
    let me = connection.client.get_me().await.map_err(|e| explain(&e))?;
    info!("Telegram : connecté");
    Ok(json!({ "state": "connected", "name": me.full_name(), "session": connection.saved()? }))
}

async fn after_sign_in(connection: &Connection, result: std::result::Result<impl Sized, SignInError>) -> Result<Value> {
    match result {
        Ok(_) => signed_in(connection).await,
        Err(SignInError::PasswordRequired(token)) => {
            let hint = token.hint().unwrap_or("").to_string();
            state().lock().await.password = Some(token);
            Ok(json!({ "state": "password", "hint": hint }))
        }
        Err(SignInError::InvalidPassword(token)) => {
            state().lock().await.password = Some(token);
            Err("Mot de passe incorrect.".into())
        }
        Err(SignInError::InvalidCode) => Err("Ce code n'est pas le bon.".into()),
        Err(SignInError::SignUpRequired) => Err("Aucun compte Telegram n'utilise ce numéro : crée-le d'abord dans l'app Telegram.".into()),
        Err(SignInError::Other(e)) => Err(explain(&e)),
    }
}

/// Une demande de l'app (JSON), une réponse (JSON).
pub async fn call(request: Value, progress: Progress) -> Result<Value> {
    let action = text(&request, "do").to_string();
    let connection = connection(&request).await?;
    match action.as_str() {
        "code" => {
            let phone: String = text(&request, "phone").chars().filter(|c| c.is_ascii_digit() || *c == '+').collect();
            let token = connection.client.request_login_code(&phone, &connection.api_hash).await.map_err(|e| explain(&e))?;
            state().lock().await.code = Some(token);
            Ok(json!({ "state": "code" }))
        }
        "sign_in" => {
            let state = state().lock().await;
            let token = state.code.as_ref().ok_or("Demande d'abord un code.")?;
            let code: String = text(&request, "code").chars().filter(char::is_ascii_digit).collect();
            let result = connection.client.sign_in(token, &code).await;
            drop(state);
            after_sign_in(&connection, result).await
        }
        "password" => {
            let token = state().lock().await.password.take().ok_or("Demande d'abord un code.")?;
            let result = connection.client.check_password(token, request["password"].as_str().unwrap_or("")).await;
            after_sign_in(&connection, result).await
        }
        "me" => signed_in(&connection).await,
        "sign_out" => {
            let result = connection.client.sign_out().await;
            *state().lock().await = State::default();
            result.map(|_| json!({})).map_err(|e| explain(&e))
        }
        // Oublie la connexion sans prévenir Telegram (identifiants changés, session refusée).
        "forget" => {
            *state().lock().await = State::default();
            Ok(json!({}))
        }
        "channels" => {
            let list = connection.list().await?;
            Ok(json!({ "channels": list, "session": connection.saved()? }))
        }
        "posts" => {
            let posts = connection.posts(text(&request, "channel")).await?;
            Ok(json!({ "posts": posts, "session": connection.saved()? }))
        }
        "read" => {
            let id = request["message"].as_i64().and_then(|id| i32::try_from(id).ok()).ok_or("Message inconnu.")?;
            let (offset, length) = (request["offset"].as_u64().unwrap_or(0), request["length"].as_u64().unwrap_or(0).min(32 << 20));
            let (data, total) = connection.read(text(&request, "channel"), id, offset, length).await?;
            tokio::fs::write(text(&request, "path"), data).await.map_err(|e| e.to_string())?;
            Ok(json!({ "size": total }))
        }
        "download" => {
            let id = request["message"].as_i64().and_then(|id| i32::try_from(id).ok()).ok_or("Message inconnu.")?;
            connection.download(text(&request, "channel"), id, Path::new(text(&request, "path")), progress).await?;
            Ok(json!({ "session": connection.saved()? }))
        }
        _ => Err(format!("Demande Telegram inconnue : {action}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_round_trip() {
        runtime().unwrap().block_on(async {
            let connection = Connection::open(1, "x", "").await.unwrap();
            let mut dc = connection.session.dc_option(2).unwrap().unwrap();
            dc.auth_key = Some([7; 256]);
            connection.session.set_dc_option(&dc).await.unwrap();
            connection.session.set_home_dc_id(4).await.unwrap();
            let id = PeerId::channel(123456).unwrap();
            let info = PeerInfo::Channel { id: 123456, auth: Some(grammers_client::session::types::PeerAuth::from_hash(99)), kind: None };
            connection.peers.lock().unwrap().insert("c/123456".into(), info);
            let saved = connection.saved().unwrap();

            let again = Connection::open(1, "x", &saved).await.unwrap();
            assert_eq!(again.session.home_dc_id().unwrap(), 4);
            assert_eq!(again.session.dc_option(2).unwrap().unwrap().auth_key, Some([7; 256]));
            let peer = again.channel("c/123456").await.unwrap();
            assert_eq!((peer.id, peer.auth.hash()), (id, 99));
            assert!(again.channel("c/5").await.is_err());
            assert_eq!(again.saved().unwrap().len(), saved.len());
        });
        assert!(runtime().unwrap().block_on(call(json!({ "do": "me" }), Arc::new(|_, _| true))).is_err() || builtin().is_some());
        assert_eq!(wait(31), "31 secondes");
        assert_eq!(wait(4000), "67 minutes");
    }
}

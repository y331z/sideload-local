//! Activer JIT : ouvre l'app en pause, y attache le débogueur d'iOS puis le détache.
//! iOS laisse ensuite l'app compiler du code pendant qu'elle tourne (émulateurs…).

use std::path::Path;

use idevice::{
    ReadWrite, RsdService,
    debug_proxy::DebugProxyClient,
    dvt::{process_control::ProcessControlClient, remote_server::RemoteServerClient},
    mobile_image_mounter::ImageMounter,
};
use tracing::{info, warn};

use crate::{Result, Tunnel, err};

type Debugger = DebugProxyClient<Box<dyn ReadWrite>>;

impl Tunnel {
    /// Vrai si les services développeur sont là (image développeur montée).
    pub fn has_developer_services(&self) -> bool {
        self.handshake.services.contains_key("com.apple.internal.dt.remote.debugproxy")
            && self.handshake.services.contains_key("com.apple.instruments.dtservicehub")
    }

    /// Monte l'image développeur d'Apple (Image.dmg, Image.dmg.trustcache,
    /// BuildManifest.plist dans `dir`). Le tunnel est à rouvrir ensuite.
    pub async fn mount_developer_image(&mut self, dir: &Path, ecid: u64) -> Result<()> {
        let read = |name: &str| std::fs::read(dir.join(name)).map_err(|e| err(&format!("Image développeur ({name})"), e));
        let (image, trust, manifest) = (read("Image.dmg")?, read("Image.dmg.trustcache")?, read("BuildManifest.plist")?);
        let mut mounter = ImageMounter::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Service d'images", e))?;
        if let Ok(false) = mounter.query_developer_mode_status().await {
            return Err(err("Image développeur", "le mode développeur est désactivé (Réglages › Confidentialité et sécurité › Mode développeur)"));
        }
        mounter
            .mount_personalized_rsd(&mut self.adapter, &mut self.handshake, image, trust, &manifest, None, ecid)
            .await
            .map_err(|e| err("Montage de l'image développeur", e))?;
        info!("Image développeur montée");
        Ok(())
    }

    /// Ouvre `bundle_id` avec JIT activé.
    pub async fn enable_jit(&mut self, bundle_id: &str, progress: &(impl Fn(&str, f64) + Send + Sync)) -> Result<()> {
        // Le débogueur est prêt avant d'ouvrir l'app : elle ne reste pas figée s'il manque.
        progress("Connexion au débogueur…", 0.5);
        let mut debugger: Debugger = DebugProxyClient::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Débogueur d'iOS", e))?;
        let mut server = RemoteServerClient::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Services développeur", e))?;
        server.read_message(0).await.map_err(|e| err("Services développeur", e))?;
        progress("Ouverture de l'app…", 0.7);
        let mut control = ProcessControlClient::new(&mut server).await.map_err(|e| err("Services développeur", e))?;
        // iPhone verrouillé : iOS ne répond pas du tout, il faut une limite.
        let pid = tokio::time::timeout(std::time::Duration::from_secs(20), control.launch_app(bundle_id, None, None, true, true))
            .await
            .map_err(|_| err("Ouverture de l'app", "iOS ne répond pas : déverrouille l'iPhone, puis réessaie"))?
            .map_err(|e| err("Ouverture de l'app", format!("{e} (elle doit être signée avec ton identifiant Apple ou un certificat de développement)")))?;
        info!("JIT : {bundle_id} ouverte en pause (processus {pid})");
        if let Err(e) = attach(&mut debugger, pid).await {
            // Une app laissée en pause resterait figée à l'écran.
            let _ = control.kill_app(pid).await;
            return Err(e);
        }
        if let Err(e) = control.disable_memory_limit(pid).await {
            warn!("Limite de mémoire non levée : {e}");
        }
        info!("JIT activé pour {bundle_id}");
        progress("JIT activé", 1.0);
        Ok(())
    }
}

/// Attache puis détache le débogueur (protocole GDB : « vAttach;<pid> » puis « D »).
async fn attach(debugger: &mut Debugger, pid: u64) -> Result<()> {
    let reply = command(debugger, &format!("vAttach;{pid:x}")).await?;
    // « T11… » ou « S11 » : l'app est arrêtée et attachée. « E… » : refusé.
    if !(reply.starts_with('T') || reply.starts_with('S')) {
        return Err(err("JIT", format!("iOS a refusé d'attacher le débogueur ({reply})")));
    }
    let reply = command(debugger, "D").await?;
    if reply.starts_with('E') {
        return Err(err("JIT", format!("le débogueur ne s'est pas détaché ({reply})")));
    }
    Ok(())
}

async fn command(debugger: &mut Debugger, text: &str) -> Result<String> {
    tokio::time::timeout(std::time::Duration::from_secs(15), debugger.send_command(text.into()))
        .await
        .map_err(|_| err("Débogueur d'iOS", "pas de réponse"))?
        .map_err(|e| err("Débogueur d'iOS", e))
        .map(Option::unwrap_or_default)
}

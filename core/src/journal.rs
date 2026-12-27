//! Journal : tout ce que font le cœur et isideload, écrit dans un fichier que
//! l'app affiche et peut partager. Pas de mot de passe ni de jeton dedans :
//! isideload masque l'e-mail et ne journalise jamais les secrets.

use std::{
    fs::OpenOptions,
    io::Write,
    path::Path,
    sync::{Mutex, OnceLock},
};

use tracing_subscriber::{filter::Targets, fmt, prelude::*};

static FILE: OnceLock<Mutex<std::fs::File>> = OnceLock::new();

struct FileWriter;

impl Write for FileWriter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        if let Some(f) = FILE.get() {
            if let Ok(mut f) = f.lock() {
                let _ = f.write_all(buf);
            }
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Ouvre (ou crée) le journal. Le vide s'il dépasse 1 Mo.
pub fn init(path: &Path) {
    if FILE.get().is_some() {
        return;
    }
    if std::fs::metadata(path).is_ok_and(|m| m.len() > 1_000_000) {
        let _ = std::fs::remove_file(path);
    }
    let Ok(file) = OpenOptions::new().create(true).append(true).open(path) else { return };
    let _ = FILE.set(Mutex::new(file));
    let filter = Targets::new()
        .with_target("sideload_core", tracing::Level::DEBUG)
        .with_target("app", tracing::Level::DEBUG)
        .with_target("isideload", tracing::Level::DEBUG)
        // Pas de données de provisionnement ni de numéros de téléphone dans le journal.
        .with_target("isideload::anisette::remote_v3", tracing::Level::INFO)
        .with_target("isideload::anisette::remote_v3::websocket", tracing::Level::DEBUG)
        .with_target("isideload::auth::two_factor", tracing::Level::INFO)
        .with_target("idevice", tracing::Level::INFO)
        // Telegram : rien du compte ni des messages dans le journal.
        .with_target("grammers", tracing::Level::ERROR)
        .with_default(tracing::Level::WARN);
    let layer = fmt::layer()
        .with_ansi(false)
        .with_target(true)
        .with_timer(fmt::time::SystemTime)
        .with_writer(|| FileWriter);
    let _ = tracing_subscriber::registry().with(layer).with(filter).try_init();
    std::panic::set_hook(Box::new(|info| tracing::error!(target: "app", "PANIC : {info}")));
    tracing::info!(target: "app", "──── démarrage (Solo {}) ────", env!("CARGO_PKG_VERSION"));
}

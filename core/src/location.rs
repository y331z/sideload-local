//! Position simulée : garde ouverte la connexion aux services développeur. iOS rend sa
//! vraie position à l'iPhone dès qu'elle se ferme.

use std::time::Duration;

use idevice::{
    ReadWrite, RsdService,
    dvt::{location_simulation::LocationSimulationClient, remote_server::RemoteServerClient},
};
use tokio::sync::{mpsc, oneshot};
use tracing::info;

use crate::{Result, Tunnel, err};

type Server = RemoteServerClient<Box<dyn ReadWrite>>;

/// Au-delà, le tunnel est considéré comme perdu (l'app se reconnecte).
const REPLY: Duration = Duration::from_secs(10);

enum Command {
    Set(f64, f64, oneshot::Sender<Result<()>>),
    Clear(oneshot::Sender<Result<()>>),
}

/// Session ouverte. Une tâche possède le tunnel et ses clients (ils s'empruntent les uns
/// aux autres) et reçoit les ordres ; elle s'arrête, et ferme tout, avec la session.
pub struct LocationSession {
    orders: mpsc::Sender<Command>,
}

impl LocationSession {
    /// Ouvre le service et fixe la première position.
    pub async fn open(mut tunnel: Tunnel, latitude: f64, longitude: f64) -> Result<Self> {
        let server = limited("Services développeur", connect(&mut tunnel)).await?;
        let (orders, inbox) = mpsc::channel(4);
        let (ready, opened) = oneshot::channel();
        tokio::spawn(serve(tunnel, server, inbox, ready));
        opened.await.map_err(|_| closed())??;
        let session = Self { orders };
        session.set(latitude, longitude).await?;
        info!("Position simulée active");
        Ok(session)
    }

    pub async fn set(&self, latitude: f64, longitude: f64) -> Result<()> {
        self.order(|reply| Command::Set(latitude, longitude, reply)).await
    }

    /// Rend sa vraie position à l'iPhone. Sans réponse, fermer la session suffit.
    pub async fn clear(self) {
        let _ = self.order(Command::Clear).await;
    }

    async fn order(&self, make: impl FnOnce(oneshot::Sender<Result<()>>) -> Command) -> Result<()> {
        let (reply, answer) = oneshot::channel();
        self.orders.send(make(reply)).await.map_err(|_| closed())?;
        answer.await.map_err(|_| closed())?
    }
}

fn closed() -> String {
    "Position simulée : connexion fermée (not connected)".into()
}

/// `_tunnel` n'est pas utilisé, mais doit vivre aussi longtemps que la session.
async fn serve(_tunnel: Tunnel, mut server: Server, mut inbox: mpsc::Receiver<Command>, ready: oneshot::Sender<Result<()>>) {
    let opening = async { LocationSimulationClient::new(&mut server).await.map_err(|e| err("Service de position", e)) };
    let mut client = match limited("Service de position", opening).await {
        Ok(client) => client,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };
    if ready.send(Ok(())).is_err() {
        return;
    }
    while let Some(command) = inbox.recv().await {
        let (result, reply) = match command {
            Command::Set(latitude, longitude, reply) => {
                let sending = async { client.set(latitude, longitude).await.map_err(|e| err("Envoi de la position", e)) };
                (limited("Envoi de la position", sending).await, reply)
            }
            Command::Clear(reply) => {
                let clearing = async { client.clear().await.map_err(|e| err("Arrêt de la simulation", e)) };
                (limited("Arrêt de la simulation", clearing).await, reply)
            }
        };
        let failed = result.is_err();
        let _ = reply.send(result);
        // Après une erreur, les réponses ne correspondraient plus aux demandes.
        if failed {
            return;
        }
    }
}

async fn connect(tunnel: &mut Tunnel) -> Result<Server> {
    let mut server = RemoteServerClient::connect_rsd(&mut tunnel.adapter, &mut tunnel.handshake)
        .await
        .map_err(|e| err("Services développeur", e))?;
    server.read_message(0).await.map_err(|e| err("Services développeur", e))?;
    Ok(server)
}

async fn limited<T>(step: &str, work: impl Future<Output = Result<T>>) -> Result<T> {
    tokio::time::timeout(REPLY, work).await.map_err(|_| format!("{step} : délai dépassé (timed out)"))?
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Tâche partie (tunnel perdu) : une erreur que l'app reconnaît, pas un blocage.
    #[tokio::test]
    async fn orders_fail_once_the_task_is_gone() {
        let (orders, inbox) = mpsc::channel(4);
        let session = LocationSession { orders };
        drop(inbox);
        assert!(session.set(48.85, 2.29).await.unwrap_err().contains("not connected"));
        session.clear().await;
    }

    #[tokio::test]
    async fn orders_get_their_own_answer() {
        let (orders, mut inbox) = mpsc::channel(4);
        let session = LocationSession { orders };
        tokio::spawn(async move {
            while let Some(command) = inbox.recv().await {
                match command {
                    Command::Set(latitude, _, reply) => drop(reply.send(if latitude > 90.0 { Err("refus".into()) } else { Ok(()) })),
                    Command::Clear(reply) => drop(reply.send(Ok(()))),
                }
            }
        });
        assert!(session.set(48.85, 2.29).await.is_ok());
        assert_eq!(session.set(91.0, 0.0).await.unwrap_err(), "refus");
        session.clear().await;
    }
}

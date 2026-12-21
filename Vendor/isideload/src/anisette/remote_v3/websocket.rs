use futures::{SinkExt, StreamExt};
use rootcause::prelude::*;

pub enum WsMessage {
    Text(String),
    Close,
}

pub struct AppWebSocket {
    #[cfg(not(feature = "wasm"))]
    inner: tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    #[cfg(feature = "wasm")]
    inner: ws_stream_wasm::WsStream,
    #[cfg(feature = "wasm")]
    meta: ws_stream_wasm::WsMeta,
}

impl AppWebSocket {
    pub async fn connect(url: &str, proxy_url: Option<&str>) -> Result<Self, Report> {
        let target_url = if let Some(proxy_url) = proxy_url {
            format!("{}{}", proxy_url, urlencoding::encode(url)).replace("https://", "wss://")
        } else {
            url.to_string()
        };

        #[cfg(not(feature = "wasm"))]
        {
            // Sideload Local : connexion adresse par adresse, IPv4 d'abord, 6 s
            // chacune. connect_async essaie les adresses dans l'ordre du DNS et
            // reste bloqué sur une route IPv6 morte (cas vu sur iPhone + VPN).
            use tokio::time::{Duration, timeout};
            use tokio_tungstenite::tungstenite::client::IntoClientRequest;

            let request = target_url.as_str().into_client_request()?;
            let host = request.uri().host().ok_or_else(|| report!("URL sans hôte"))?.to_string();
            let secure = request.uri().scheme_str() == Some("wss");
            let port = request.uri().port_u16().unwrap_or(if secure { 443 } else { 80 });
            // DNS-over-HTTPS d'abord : le DNS de l'appareil peut être filtré (profil
            // DNS chiffré, bloqueur, contrôle parental) et renvoyer un « trou noir ».
            let mut addrs = doh_lookup(&host, port).await;
            if addrs.is_empty() {
                addrs = timeout(Duration::from_secs(10), tokio::net::lookup_host((host.as_str(), port)))
                    .await
                    .map_err(|_| report!("DNS : délai dépassé pour {host}"))??
                    .collect();
                addrs.sort_by_key(|a| a.is_ipv6());
                tracing::warn!("Anisette : DNS-over-HTTPS indisponible, DNS de l'appareil : {addrs:?}");
            }
            tracing::debug!("Anisette : {host} → {addrs:?}");
            let mut stream = None;
            for addr in &addrs {
                match timeout(Duration::from_secs(6), tokio::net::TcpStream::connect(addr)).await {
                    Ok(Ok(s)) => {
                        tracing::debug!("Anisette : TCP connecté à {addr}");
                        stream = Some(s);
                        break;
                    }
                    Ok(Err(e)) => tracing::warn!("Anisette : {addr} refusé : {e}"),
                    Err(_) => tracing::warn!("Anisette : {addr} sans réponse (6 s)"),
                }
            }
            let stream = stream.ok_or_else(|| {
                report!("Aucune adresse de {host} ne répond ({addrs:?}) : un filtre réseau ou DNS bloque le serveur anisette")
            })?;
            let (stream, _) = timeout(Duration::from_secs(20), tokio_tungstenite::client_async_tls(request, stream))
                .await
                .map_err(|_| report!("TLS/WebSocket : délai dépassé avec {host}"))??;
            tracing::debug!("Anisette : WebSocket ouvert");
            Ok(Self { inner: stream })
        }
        #[cfg(feature = "wasm")]
        {
            let (meta, stream) = ws_stream_wasm::WsMeta::connect(&target_url, None)
                .await
                .map_err(|e| report!("WS connect failed: {e:?}"))?;
            Ok(Self {
                meta,
                inner: stream,
            })
        }
    }

    pub async fn send_text(&mut self, text: String) -> Result<(), Report> {
        #[cfg(not(feature = "wasm"))]
        self.inner
            .send(tokio_tungstenite::tungstenite::Message::Text(text.into()))
            .await?;
        #[cfg(feature = "wasm")]
        self.inner
            .send(ws_stream_wasm::WsMessage::Text(text))
            .await
            .map_err(|e| report!("WS send failed: {e:?}"))?;
        Ok(())
    }

    pub async fn next(&mut self) -> Option<Result<WsMessage, Report>> {
        #[cfg(not(feature = "wasm"))]
        {
            let msg = self.inner.next().await?;
            Some(msg.map_err(Into::into).map(|m| match m {
                tokio_tungstenite::tungstenite::Message::Text(t) => WsMessage::Text(t.to_string()),
                tokio_tungstenite::tungstenite::Message::Close(_) => WsMessage::Close,
                _ => WsMessage::Close,
            }))
        }
        #[cfg(feature = "wasm")]
        {
            let msg = self.inner.next().await?;
            Some(Ok(match msg {
                ws_stream_wasm::WsMessage::Text(t) => WsMessage::Text(t),
                ws_stream_wasm::WsMessage::Binary(_) => WsMessage::Close,
            }))
        }
    }

    pub async fn close(&mut self) -> Result<(), Report> {
        #[cfg(not(feature = "wasm"))]
        self.inner.close(None).await?;
        #[cfg(feature = "wasm")]
        self.meta
            .close()
            .await
            .map_err(|e| report!("WS close failed: {e:?}"))?;
        Ok(())
    }
}

/// Résolution IPv4 par DNS-over-HTTPS (Cloudflare puis Google), en contactant
/// les résolveurs par leur adresse IP pour ne pas dépendre du DNS de l'appareil.
#[cfg(not(feature = "wasm"))]
pub(crate) async fn doh_lookup(host: &str, port: u16) -> Vec<std::net::SocketAddr> {
    #[derive(serde::Deserialize)]
    struct Answer {
        #[serde(rename = "type")]
        kind: u16,
        data: String,
    }
    #[derive(serde::Deserialize)]
    struct Response {
        #[serde(rename = "Answer", default)]
        answer: Vec<Answer>,
    }
    let Ok(client) = reqwest::Client::builder().timeout(std::time::Duration::from_secs(8)).build() else {
        return vec![];
    };
    for url in [
        format!("https://1.1.1.1/dns-query?name={host}&type=A"),
        format!("https://8.8.8.8/resolve?name={host}&type=A"),
    ] {
        let response = client.get(&url).header("accept", "application/dns-json").send().await;
        match response {
            Ok(r) => match r.json::<Response>().await {
                Ok(body) => {
                    let found: Vec<std::net::SocketAddr> = body
                        .answer
                        .iter()
                        .filter(|a| a.kind == 1)
                        .filter_map(|a| a.data.parse::<std::net::Ipv4Addr>().ok())
                        .map(|ip| std::net::SocketAddr::from((ip, port)))
                        .collect();
                    if !found.is_empty() {
                        return found;
                    }
                }
                Err(e) => tracing::warn!("DNS-over-HTTPS {url} : réponse illisible : {e}"),
            },
            Err(e) => tracing::warn!("DNS-over-HTTPS {url} : {e}"),
        }
    }
    vec![]
}

/// Résolveur des requêtes HTTPS vers le serveur anisette : DNS-over-HTTPS
/// d'abord, DNS de l'appareil ensuite.
#[cfg(not(feature = "wasm"))]
pub(crate) struct DohResolver;

#[cfg(not(feature = "wasm"))]
impl reqwest::dns::Resolve for DohResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_string();
        Box::pin(async move {
            let mut addrs = doh_lookup(&host, 0).await;
            if addrs.is_empty() {
                tracing::warn!("Anisette : DNS-over-HTTPS indisponible pour {host}, DNS de l'appareil");
                addrs = tokio::net::lookup_host((host.as_str(), 0)).await?.collect();
            }
            let addrs: reqwest::dns::Addrs = Box::new(addrs.into_iter());
            Ok(addrs)
        })
    }
}

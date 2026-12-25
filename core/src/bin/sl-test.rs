//! Outil de test sur Mac.
//!   sl-test apps    <ip> <GPSLocal-iPhone.plist>
//!   sl-test install <ip> <GPSLocal-iPhone.plist> <app.ipa> <identifiant Apple>
//!   sl-test signed  <ip> <GPSLocal-iPhone.plist>               (apps déjà signées sur l'iPhone)
//!   sl-test cert    <cert.p12> <profil.mobileprovision> [GPSLocal-iPhone.plist]
//!   sl-test custom  <ip> <GPSLocal-iPhone.plist> <app.ipa> <cert.p12> <profil.mobileprovision> [sortie.ipa]
//! Le mot de passe est demandé au clavier, sans écho, et n'est jamais affiché.
use std::io::Write;

use sideload_core::*;

fn ask(prompt: &str) -> String {
    print!("{prompt}");
    std::io::stdout().flush().ok();
    let mut s = String::new();
    std::io::stdin().read_line(&mut s).ok();
    s.trim().to_string()
}

#[tokio::main]
async fn main() {
    sideload_core::journal::init(&std::env::temp_dir().join("sl-test.log"));
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("anisette") {
        // Provisionnement anisette à neuf, sans identifiant Apple.
        use isideload::anisette::{AnisetteDataGenerator, AnisetteProvider, remote_v3::RemoteV3AnisetteProvider};
        let dir = std::env::temp_dir().join(format!("sl-anisette-{}", std::process::id()));
        let _ = rustls::crypto::ring::default_provider().install_default();
        let provider = RemoteV3AnisetteProvider::default_provider()
            .unwrap()
            .set_url(args.get(2).map(String::as_str).unwrap_or(DEFAULT_ANISETTE_URL))
            .set_storage(Box::new(isideload::util::fs_storage::FsStorage::new(dir.clone())));
        let info = provider.get_client_info().await.unwrap();
        let gs = isideload::auth::grandslam::GrandSlam::new(info, false, None).await.unwrap();
        let mut generator = AnisetteDataGenerator::new(std::sync::Arc::new(tokio::sync::RwLock::new(provider)));
        match generator.get_anisette_data(std::sync::Arc::new(gs)).await {
            Ok(_) => println!("OK anisette provisionné"),
            Err(e) => println!("ÉCHEC {e:?}"),
        }
        let _ = std::fs::remove_dir_all(dir);
        return;
    }
    // sl-test identite [serveur] : Apple accepte-t-il l'appareil présenté par Solo ? Compte inventé et mot de
    // passe bidon : une réponse sur le compte (tout sauf -29004 et -20970) veut dire oui.
    if args.get(1).map(String::as_str) == Some("identite") {
        let dir = std::env::temp_dir().join(format!("sl-identite-{}", std::process::id()));
        let mut engine = Engine::new(dir.clone(), args.get(2).cloned());
        let email = format!("solo-essai-{}@example.com", std::process::id());
        let start = std::time::Instant::now();
        let result = engine.login(&email, "mot-de-passe-bidon", async |_| Err(rootcause::report!("pas de code").into())).await;
        let text = result.err().unwrap_or_else(|| "connecté".into());
        let answer = text.lines().rev().find(|l| l.contains("Auth")).unwrap_or(&text);
        println!("{} en {} s : {}", if text.contains("-29004") || text.contains("-20970") { "REFUSÉ" } else { "ACCEPTÉ" }, start.elapsed().as_secs(), answer.trim());
        let _ = std::fs::remove_dir_all(dir);
        return;
    }
    // sl-test icone <ipa> <icone.png> : nom, identifiant et icône d'une IPA.
    if args.len() == 4 && args[1] == "icone" {
        match sideload_core::ipa_info(std::path::Path::new(&args[2])) {
            Some(info) => {
                let size = info.icon.as_ref().map(|i| i.len()).unwrap_or(0);
                if let Some(icon) = info.icon {
                    std::fs::write(&args[3], icon).expect("écriture de l'icône");
                }
                println!("{} ({}) icône : {size} octets", info.name, info.bundle_id);
            }
            None => eprintln!("IPA illisible"),
        }
        return;
    }
    // sl-test cert <p12> <profil> [appairage] : vérifie un certificat importé.
    if args.len() >= 4 && args[1] == "cert" {
        let password = rpassword::prompt_password("Mot de passe du .p12 : ").unwrap();
        let identity = custom::CustomIdentity { p12: std::fs::read(&args[2]).expect("p12"), password, profile: std::fs::read(&args[3]).expect("profil") };
        let udid = args.get(4).and_then(|p| DevicePairing::parse(&std::fs::read(p).ok()?).ok()).map(|p| p.udid);
        match custom::inspect(&identity, udid.as_deref()) {
            Ok(i) => println!("OK {i:?}"),
            Err(e) => eprintln!("ÉCHEC {e}"),
        }
        return;
    }
    if args.len() < 4 {
        eprintln!("usage : sl-test apps|install <ip> <GPSLocal-iPhone.plist> [ipa] [identifiant Apple]");
        std::process::exit(2);
    }
    let pairing = DevicePairing::parse(&std::fs::read(&args[3]).expect("fichier d'appairage")).unwrap_or_else(|e| {
        eprintln!("{e}");
        std::process::exit(1)
    });
    let addr = format!("{}:{}", args[2], pairing.port).parse().expect("adresse");
    let mut engine = Engine::new(std::env::temp_dir().join("sideload-local-test"), None);

    if args[1] == "install" {
        let email = args.get(5).cloned().unwrap_or_else(|| ask("Identifiant Apple (e-mail) : "));
        let password = rpassword::prompt_password(format!("Mot de passe de {email} : ")).unwrap();
        let tfa = |p: TwoFactorCallbackParams| async move {
            if let Some(e) = &p.last_error {
                println!("Code refusé : {e}");
            }
            let code = ask("Code de validation (ou « d » pour l'envoyer sur tes appareils) : ");
            Ok(match code.as_str() {
                "d" => TwoFactorCallbackResponse::SendToDevices,
                "" => TwoFactorCallbackResponse::Abort,
                _ => TwoFactorCallbackResponse::SubmitCode(code),
            })
        };
        if let Err(e) = engine.login(&email, &password, tfa).await {
            eprintln!("ÉCHEC {e}");
            std::process::exit(1);
        }
        drop(password);
        println!("OK connecté");
    }

    if args[1] == "account" || args[1] == "revoke" {
        // « account » : lecture seule. « revoke » : révoque le certificat choisi, après confirmation.
        let email = args.get(4).cloned().unwrap_or_else(|| ask("Identifiant Apple (e-mail) : "));
        let password = rpassword::prompt_password(format!("Mot de passe de {email} : ")).unwrap();
        let tfa = |_p: TwoFactorCallbackParams| async move {
            let code = ask("Code de validation : ");
            Ok(if code.is_empty() { TwoFactorCallbackResponse::Abort } else { TwoFactorCallbackResponse::SubmitCode(code) })
        };
        if let Err(e) = engine.login(&email, &password, tfa).await {
            eprintln!("ÉCHEC {e}");
            std::process::exit(1);
        }
        drop(password);
        match engine.app_ids().await {
            Ok((mut ids, left)) => {
                ids.sort_by(|a, b| a.expires.cmp(&b.expires));
                let left = left.map(|n| n.to_string()).unwrap_or_else(|| "?".into());
                println!("Identifiants d'app : {} utilisés, {left} place(s) libre(s) sur 10", ids.len());
                for (i, a) in ids.iter().enumerate() {
                    println!("  {:>2} : {} ({}) — expire le {}", i + 1, a.name, a.bundle_id, a.expires);
                }
                if left == "0" {
                    if let Some(a) = ids.first() {
                        println!("Prochaine place libre vers le {} (7 jours après la création du plus ancien).", a.expires);
                    }
                }
            }
            Err(e) => eprintln!("ÉCHEC {e}"),
        }
        match engine.certificates().await {
            Ok(certs) => {
                println!("Certificats ({})", certs.len());
                for (i, c) in certs.iter().enumerate() {
                    println!("  {:>2} : {} — {} — expire le {}{}", i + 1, c.name, c.machine, c.expires, if c.ours { " (Sideload Local)" } else { "" });
                }
                if args[1] == "revoke" && !certs.is_empty() {
                    let pick = ask("Numéro du certificat à révoquer (vide = annuler) : ");
                    let Some(c) = pick.parse::<usize>().ok().and_then(|n| certs.get(n.wrapping_sub(1))) else {
                        println!("Annulé, rien n'est révoqué.");
                        return;
                    };
                    let ok = ask(&format!("Révoquer « {} — {} » ? Les apps signées avec ne s'ouvriront plus. Tape oui : ", c.name, c.machine));
                    if ok != "oui" {
                        println!("Annulé, rien n'est révoqué.");
                        return;
                    }
                    match engine.revoke_certificate(&c.serial).await {
                        Ok(()) => println!("OK révoqué : {} — {}", c.name, c.machine),
                        Err(e) => eprintln!("ÉCHEC {e}"),
                    }
                }
            }
            Err(e) => eprintln!("ÉCHEC {e}"),
        }
        return;
    }

    // Signature avec un certificat importé, puis installation (ou IPA signée si une sortie est donnée).
    if args[1] == "custom" && args.len() >= 7 {
        let password = rpassword::prompt_password("Mot de passe du .p12 : ").unwrap();
        let identity = custom::CustomIdentity { p12: std::fs::read(&args[5]).expect("p12"), password, profile: std::fs::read(&args[6]).expect("profil") };
        let ipa = std::path::PathBuf::from(&args[4]);
        let progress = |step: &str, f: f64| println!("{:>3}%  {step}", (f * 100.0) as u32);
        let result = match args.get(7) {
            Some(out) => engine.sign_custom(Destination::Export(out.into()), Some(&pairing.udid), ipa, &identity, None, progress).await,
            None => match open_tunnel(addr, &pairing.remote_pairing).await {
                Ok(mut tunnel) => engine.sign_custom(Destination::Install(&mut tunnel), Some(&pairing.udid), ipa, &identity, None, progress).await,
                Err(e) => Err(e),
            },
        };
        match result {
            Ok(app) => println!("OK {} ({}) — profil valable jusqu'au {}", app.name, app.bundle_id, app.expires),
            Err(e) => eprintln!("ÉCHEC {e}"),
        }
        return;
    }

    let mut tunnel = match open_tunnel(addr, &pairing.remote_pairing).await {
        Ok(t) => t,
        Err(e) => {
            eprintln!("ÉCHEC {e}");
            std::process::exit(1)
        }
    };
    println!("OK tunnel ouvert");

    match args[1].as_str() {
        "apps" => match tunnel.user_apps().await {
            Ok(apps) => {
                println!("OK {} apps utilisateur, par ex. :", apps.len());
                for (id, name) in apps.iter().take(5) {
                    println!("   {id}  {name}");
                }
            }
            Err(e) => eprintln!("ÉCHEC {e}"),
        },
        "signed" => match tunnel.signed_apps(None).await {
            Ok(apps) => {
                println!("OK {} app(s) signée(s) :", apps.len());
                for a in apps {
                    println!("   {}  {} {}  [{}]  expire : {}", a.bundle_id, a.name, a.version, a.signer, if a.expires.is_empty() { "?" } else { &a.expires });
                }
            }
            Err(e) => eprintln!("ÉCHEC {e}"),
        },
        "install" => {
            let certs: isideload::util::callbacks::MaxCertsCallbackBox = Box::new(|certs: Vec<DevelopmentCertificate>| {
                Box::pin(async move {
                    println!("Nombre maximal de certificats atteint. Certificats existants :");
                    for (i, c) in certs.iter().enumerate() {
                        println!("  {} : {} ({})", i + 1, c.name.clone().unwrap_or_default(), c.machine_name.clone().unwrap_or_default());
                    }
                    let pick = ask("Numéro du certificat à révoquer (vide = annuler) : ");
                    Ok(pick
                        .parse::<usize>()
                        .ok()
                        .and_then(|n| certs.get(n.wrapping_sub(1)))
                        .and_then(|c| c.serial_number.clone())
                        .map(|s| vec![s]))
                })
            });
            let ipa = std::path::PathBuf::from(args.get(4).expect("ipa"));
            match engine
                .sign_and_install(Destination::Install(&mut tunnel), &pairing, ipa, |step, f| println!("{:>3}%  {step}", (f * 100.0) as u32), certs, |ids| {
                    println!("Plus d'identifiant d'app disponible cette semaine. Identifiants existants :");
                    for (i, c) in ids.iter().enumerate() {
                        println!("  {} : {} ({}) — libéré le {}", i + 1, c.name, c.bundle_id, c.expires);
                    }
                    let pick = ask("Numéro de l'identifiant à réutiliser (vide = annuler) : ");
                    pick.parse::<usize>().ok().and_then(|n| ids.get(n.wrapping_sub(1))).map(|c| c.bundle_id.clone())
                })
                .await
            {
                Ok(app) => println!("OK installée : {} ({})", app.name, app.bundle_id),
                Err(e) => eprintln!("ÉCHEC {e}"),
            }
        }
        _ => eprintln!("commande inconnue"),
    }
}

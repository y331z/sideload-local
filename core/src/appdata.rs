//! Sauvegarde et restauration des données d'une app (house_arrest + AFC). iOS ne
//! l'autorise que pour les apps signées avec un certificat de développement.
//! Aussi : archives de la sauvegarde de Sideload Local.

use std::{
    io::{Read, Write},
    path::{Path, PathBuf},
};

use idevice::{
    RsdService,
    afc::{AfcClient, opcode::AfcFopenMode},
    house_arrest::HouseArrestClient,
};
use tracing::{info, warn};

use crate::{Result, Tunnel, err};

/// Fichier décrivant la sauvegarde (identifiant de l'app), à la racine du zip.
const MANIFEST: &str = "SideloadLocal-donnees.txt";
/// Dossiers de l'app qu'on sauvegarde ; le reste (tmp, SystemData) se recrée tout seul.
const ROOTS: [&str; 2] = ["Documents", "Library"];
/// Jamais sauvegardés : caches, et réglages internes d'iOS.
const SKIP: [&str; 3] = ["/Library/Caches", "/Library/SplashBoard", "/Library/Saved Application State"];
const CHUNK: usize = 1 << 20;

fn skipped(path: &str) -> bool {
    SKIP.iter().any(|s| path == *s || path.starts_with(&format!("{s}/")))
}

/// iOS bloque les fichiers protégés tant que l'iPhone est verrouillé.
fn file_error(action: &str, path: &str, e: impl std::fmt::Display) -> String {
    let text = e.to_string();
    let hint = if text.contains("Permission denied") { " (garde l'iPhone déverrouillé pendant l'opération, puis réessaie)" } else { "" };
    err(&format!("{action} de {path}"), format!("{text}{hint}"))
}

fn to_zip(e: zip::result::ZipError) -> String {
    err("Sauvegarde", e)
}

impl Tunnel {
    async fn container(&mut self, bundle_id: &str) -> Result<AfcClient> {
        let client = HouseArrestClient::connect_rsd(&mut self.adapter, &mut self.handshake)
            .await
            .map_err(|e| err("Accès aux données des apps", e))?;
        client.vend_container(bundle_id).await.map_err(|e| {
            let text = e.to_string();
            if text.contains("InstallationLookupFailed") || text.contains("ApplicationLookupFailed") {
                err("Données de l'app", "iOS refuse l'accès : il faut que l'app soit installée et signée avec ton identifiant Apple ou un certificat de développement (pas un certificat d'entreprise)")
            } else {
                err("Données de l'app", text)
            }
        })
    }

    /// Copie Documents et Library de l'app dans l'archive `dest`. Retourne le nombre de fichiers.
    pub async fn backup_data(&mut self, bundle_id: &str, dest: &Path, progress: &(impl Fn(&str, f64) + Send + Sync)) -> Result<usize> {
        progress("Lecture des données…", 0.02);
        let mut afc = self.container(bundle_id).await?;
        // 1. Liste des dossiers et fichiers.
        let mut dirs: Vec<String> = Vec::new();
        let mut files: Vec<(String, u64)> = Vec::new();
        let mut stack: Vec<String> = ROOTS.iter().map(|r| format!("/{r}")).collect();
        while let Some(dir) = stack.pop() {
            let names = match afc.list_dir(dir.clone()).await {
                Ok(n) => n,
                Err(e) => {
                    warn!("{dir} illisible : {e}");
                    continue;
                }
            };
            dirs.push(dir.clone());
            for name in names.into_iter().filter(|n| n != "." && n != "..") {
                let path = format!("{dir}/{name}");
                if skipped(&path) {
                    continue;
                }
                match afc.get_file_info(path.clone()).await {
                    Ok(i) if i.st_ifmt == "S_IFDIR" => stack.push(path),
                    Ok(i) if i.st_ifmt == "S_IFREG" => files.push((path, i.size as u64)),
                    Ok(_) => {}
                    Err(e) => return Err(file_error("Lecture", &path, e)),
                }
            }
        }
        if dirs.is_empty() {
            return Err(err("Données de l'app", "aucun dossier lisible"));
        }
        // 2. Copie, morceau par morceau (les gros fichiers ne tiennent pas en mémoire).
        let total: u64 = files.iter().map(|f| f.1).sum::<u64>().max(1);
        let part = dest.with_extension("part");
        if let Some(parent) = dest.parent() {
            std::fs::create_dir_all(parent).map_err(|e| err("Sauvegarde", e))?;
        }
        let result: Result<()> = async {
            let mut zip = zip::ZipWriter::new(std::fs::File::create(&part).map_err(|e| err("Sauvegarde", e))?);
            let base = zip::write::SimpleFileOptions::default().large_file(true);
            zip.start_file(MANIFEST, base).map_err(to_zip)?;
            zip.write_all(bundle_id.as_bytes()).map_err(|e| err("Sauvegarde", e))?;
            for dir in &dirs {
                zip.add_directory(format!("{}/", &dir[1..]), base).map_err(to_zip)?;
            }
            let mut done = 0u64;
            for (path, size) in &files {
                zip.start_file(&path[1..], base.compression_method(zip::CompressionMethod::Deflated)).map_err(to_zip)?;
                if *size > 0 {
                    let mut file = afc.open(path.clone(), AfcFopenMode::RdOnly).await.map_err(|e| file_error("Lecture", &path, e))?;
                    let mut left = *size;
                    while left > 0 {
                        let data = file.read_n(CHUNK.min(left as usize)).await.map_err(|e| file_error("Lecture", &path, e))?;
                        if data.is_empty() {
                            break; // fichier raccourci entre-temps par l'app
                        }
                        zip.write_all(&data).map_err(|e| err("Sauvegarde", e))?;
                        left = left.saturating_sub(data.len() as u64);
                        done += data.len() as u64;
                        progress("Copie des données…", 0.05 + 0.95 * (done as f64 / total as f64).min(1.0));
                    }
                    file.close().await.map_err(|e| file_error("Lecture", &path, e))?;
                }
            }
            zip.finish().map_err(to_zip)?.sync_all().map_err(|e| err("Sauvegarde", e))
        }
        .await;
        if let Err(e) = result.and_then(|_| std::fs::rename(&part, dest).map_err(|e| err("Sauvegarde", e))) {
            let _ = std::fs::remove_file(&part);
            return Err(e);
        }
        info!("Données de {bundle_id} sauvegardées : {} fichier(s), {total} octets", files.len());
        Ok(files.len())
    }

    /// Remplace les données de l'app par celles de l'archive `source`. Le nombre de fichiers est retourné.
    pub async fn restore_data(&mut self, bundle_id: &str, source: &Path, progress: &(impl Fn(&str, f64) + Send + Sync)) -> Result<usize> {
        progress("Vérification de la sauvegarde…", 0.02);
        let entries = check_data(source)?;
        let mut zip = zip::ZipArchive::new(std::fs::File::open(source).map_err(|e| err("Sauvegarde", e))?).map_err(to_zip)?;
        let mut afc = self.container(bundle_id).await?;
        // Les fichiers actuels partent d'abord : une base de données ne doit pas garder
        // le journal (-wal) d'une autre version.
        progress("Remplacement des données…", 0.05);
        for root in ROOTS {
            let root = format!("/{root}");
            for name in afc.list_dir(root.clone()).await.unwrap_or_default().into_iter().filter(|n| n != "." && n != "..") {
                let path = format!("{root}/{name}");
                if !skipped(&path) {
                    // iOS protège quelques dossiers : leur contenu sera écrasé fichier par fichier.
                    if let Err(e) = afc.remove_all(path.clone()).await {
                        warn!("{path} non effacé : {e}");
                    }
                }
            }
        }
        let total: u64 = entries.iter().map(|e| e.2).sum::<u64>().max(1);
        let (mut done, mut count) = (0u64, 0usize);
        for (index, path, _, is_dir) in entries {
            if is_dir {
                let _ = afc.mk_dir(path).await; // existe peut-être déjà
                continue;
            }
            if let Some((parent, _)) = path.rsplit_once('/').filter(|(p, _)| !p.is_empty()) {
                let _ = afc.mk_dir(parent).await;
            }
            let mut entry = zip.by_index(index).map_err(to_zip)?;
            let mut file = afc.open(path.clone(), AfcFopenMode::WrOnly).await.map_err(|e| file_error("Écriture", &path, e))?;
            let mut buffer = vec![0u8; CHUNK];
            loop {
                let n = entry.read(&mut buffer).map_err(|e| err("Sauvegarde", e))?;
                if n == 0 {
                    break;
                }
                file.write_entire(&buffer[..n]).await.map_err(|e| file_error("Écriture", &path, e))?;
                done += n as u64;
                progress("Copie des données…", 0.05 + 0.95 * (done as f64 / total as f64).min(1.0));
            }
            file.close().await.map_err(|e| file_error("Écriture", &path, e))?;
            count += 1;
        }
        info!("Données de {bundle_id} restaurées : {count} fichier(s)");
        Ok(count)
    }
}

/// Lit toute l'archive avant de toucher à l'app : (numéro, chemin dans l'app, taille, dossier).
fn check_data(source: &Path) -> Result<Vec<(usize, String, u64, bool)>> {
    let mut zip = zip::ZipArchive::new(std::fs::File::open(source).map_err(|e| err("Sauvegarde", e))?).map_err(to_zip)?;
    let mut entries = Vec::new();
    let mut manifest = false;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(to_zip)?;
        let name = entry.enclosed_name().ok_or_else(|| err("Sauvegarde", "chemin interdit"))?.to_string_lossy().into_owned();
        // Relit chaque fichier en entier : son code de contrôle est vérifié.
        std::io::copy(&mut entry, &mut std::io::sink()).map_err(|e| err("Sauvegarde abîmée", e))?;
        if name == MANIFEST {
            manifest = true;
            continue;
        }
        if !ROOTS.iter().any(|r| name == *r || name.starts_with(&format!("{r}/"))) {
            return Err(err("Sauvegarde", format!("fichier inattendu : {name}")));
        }
        entries.push((i, format!("/{}", name.trim_end_matches('/')), entry.size(), entry.is_dir()));
    }
    if !manifest {
        return Err(err("Sauvegarde", "ce fichier n'est pas une sauvegarde de données faite par Sideload Local"));
    }
    // Les dossiers d'abord, du plus haut au plus profond.
    entries.sort_by(|a, b| b.3.cmp(&a.3).then(a.1.cmp(&b.1)));
    Ok(entries)
}

/// Archive (sans compression : les IPA le sont déjà) tout le dossier `dir` dans `dest`.
pub fn zip_dir(dir: &Path, dest: &Path) -> Result<()> {
    let part = dest.with_extension("part");
    let work = || -> std::io::Result<()> {
        let to_io = |e: zip::result::ZipError| std::io::Error::other(e.to_string());
        let mut zip = zip::ZipWriter::new(std::fs::File::create(&part)?);
        let options = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored).large_file(true);
        let mut stack = vec![(dir.to_path_buf(), PathBuf::new())];
        while let Some((from, name)) = stack.pop() {
            for entry in std::fs::read_dir(&from)? {
                let entry = entry?;
                let inner = name.join(entry.file_name());
                if entry.file_type()?.is_dir() {
                    stack.push((entry.path(), inner));
                } else {
                    zip.start_file(inner.to_string_lossy(), options).map_err(to_io)?;
                    std::io::copy(&mut std::fs::File::open(entry.path())?, &mut zip)?;
                }
            }
        }
        zip.finish().map_err(to_io)?.sync_all()?;
        std::fs::rename(&part, dest)
    };
    work().map_err(|e| {
        let _ = std::fs::remove_file(&part);
        err("Création de la sauvegarde", e)
    })
}

/// Extrait l'archive `source` dans `dir` (les chemins qui en sortent sont refusés).
pub fn unzip(source: &Path, dir: &Path) -> Result<()> {
    let file = std::fs::File::open(source).map_err(|e| err("Ouverture de la sauvegarde", e))?;
    zip::ZipArchive::new(file).and_then(|mut z| z.extract(dir)).map_err(|e| err("Lecture de la sauvegarde", e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn archives() {
        let dir = std::env::temp_dir().join(format!("sl-data-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("a/IPA")).unwrap();
        std::fs::write(dir.join("a/apps.json"), b"[]").unwrap();
        std::fs::write(dir.join("a/IPA/x.ipa"), vec![7u8; 3000]).unwrap();
        zip_dir(&dir.join("a"), &dir.join("s.zip")).unwrap();
        unzip(&dir.join("s.zip"), &dir.join("b")).unwrap();
        assert_eq!(std::fs::read(dir.join("b/IPA/x.ipa")).unwrap(), vec![7u8; 3000]);
        // Une sauvegarde de l'app n'est pas une sauvegarde de données.
        assert!(check_data(&dir.join("s.zip")).is_err());

        let make = |names: &[&str]| {
            let path = dir.join("d.zip");
            let mut z = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
            let o = zip::write::SimpleFileOptions::default();
            for n in names {
                if n.ends_with('/') { z.add_directory(*n, o).unwrap() } else { z.start_file(*n, o).unwrap(); z.write_all(b"xyz").unwrap() }
            }
            z.finish().unwrap();
            path
        };
        let list = check_data(&make(&[MANIFEST, "Documents/a.txt", "Library/P/", "Documents/"])).unwrap();
        let paths: Vec<&str> = list.iter().map(|e| e.1.as_str()).collect();
        assert_eq!(paths, ["/Documents", "/Library/P", "/Documents/a.txt"]);
        assert!(check_data(&make(&["Documents/a.txt"])).is_err());
        assert!(check_data(&make(&[MANIFEST, "tmp/a"])).is_err());
        assert!(check_data(&make(&[MANIFEST, "Documents/../../x"])).is_err());
        assert!(skipped("/Library/Caches/x") && !skipped("/Library/CachesX"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}

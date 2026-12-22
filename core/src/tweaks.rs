//! Ajout de tweaks (.dylib, .deb) dans une app : copie dans `Frameworks/` et ajout
//! d'une commande de chargement (LC_LOAD_WEAK_DYLIB) dans l'exécutable principal.

use std::{
    collections::{BTreeMap, BTreeSet},
    io::Read,
    path::{Path, PathBuf},
};

use tracing::{info, warn};

use crate::{Result, err};

const MH_MAGIC_64: u32 = 0xfeed_facf;
const FAT_MAGIC: u32 = 0xcafe_babe;
const FAT_MAGIC_64: u32 = 0xcafe_babf;
const CPU_ARM64: u32 = 0x0100_000c;
const LC_SEGMENT_64: u32 = 0x19;
const LC_LOAD_DYLIB: u32 = 0xc;
const LC_ID_DYLIB: u32 = 0xd;
const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
const LC_REEXPORT_DYLIB: u32 = 0x8000_001f;
const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
const LC_ENCRYPTION_INFO_64: u32 = 0x2c;
const HEADER: usize = 32;

/// Chemin (vu par l'app) du moteur de tweaks.
const SUBSTRATE: &str = "@executable_path/Frameworks/CydiaSubstrate.framework/CydiaSubstrate";

fn u32le(d: &[u8], at: usize) -> Result<u32> {
    d.get(at..at + 4).map(|b| u32::from_le_bytes(b.try_into().unwrap())).ok_or_else(|| "Mach-O tronqué".to_string())
}

fn u32be(d: &[u8], at: usize) -> Result<u32> {
    u32le(d, at).map(u32::swap_bytes)
}

fn u64be(d: &[u8], at: usize) -> Result<u64> {
    Ok(((u32be(d, at)? as u64) << 32) | u32be(d, at + 4)? as u64)
}

/// Tranches arm64 d'un binaire : (début, taille).
fn slices(d: &[u8]) -> Result<Vec<(usize, usize)>> {
    if d.len() < HEADER {
        return Err("ce n'est pas un binaire Mach-O".into());
    }
    let magic = u32be(d, 0)?;
    let mut found = Vec::new();
    if magic == FAT_MAGIC || magic == FAT_MAGIC_64 {
        let step = if magic == FAT_MAGIC { 20 } else { 32 };
        for i in 0..u32be(d, 4)?.min(32) as usize {
            let at = 8 + i * step;
            let (cpu, offset, size) = if magic == FAT_MAGIC {
                (u32be(d, at)?, u32be(d, at + 8)? as u64, u32be(d, at + 12)? as u64)
            } else {
                (u32be(d, at)?, u64be(d, at + 8)?, u64be(d, at + 16)?)
            };
            let end = offset.checked_add(size).filter(|e| *e <= d.len() as u64).ok_or("binaire universel tronqué")?;
            if cpu == CPU_ARM64 && end - offset >= HEADER as u64 {
                found.push((offset as usize, size as usize));
            }
        }
    } else if u32le(d, 0)? == MH_MAGIC_64 && u32le(d, 4)? == CPU_ARM64 {
        found.push((0, d.len()));
    }
    found.retain(|(at, _)| u32le(d, *at) == Ok(MH_MAGIC_64));
    if found.is_empty() {
        return Err("pas de version arm64 (64 bits) dans ce binaire".into());
    }
    Ok(found)
}

struct Command {
    kind: u32,
    bytes: Vec<u8>,
}

/// Commandes de chargement d'une tranche, et place disponible pour elles.
fn commands(slice: &[u8]) -> Result<(Vec<Command>, usize)> {
    let count = u32le(slice, 16)? as usize;
    let total = u32le(slice, 20)? as usize;
    let end = HEADER + total;
    if end > slice.len() {
        return Err("Mach-O tronqué".into());
    }
    let mut list = Vec::new();
    let mut at = HEADER;
    // La place libre s'arrête au premier octet utilisé par une section.
    let mut limit = slice.len();
    for _ in 0..count {
        let kind = u32le(slice, at)?;
        let size = u32le(slice, at + 4)? as usize;
        if size < 8 || at + size > end {
            return Err("commandes Mach-O invalides".into());
        }
        let bytes = slice[at..at + size].to_vec();
        if kind == LC_SEGMENT_64 && size >= 72 {
            let sections = u32le(&bytes, 64)? as usize;
            for s in 0..sections {
                let base = 72 + s * 80;
                if base + 80 > size {
                    break;
                }
                let offset = u32le(&bytes, base + 48)? as usize;
                // S_ZEROFILL (1) et S_THREAD_LOCAL_ZEROFILL (18) n'occupent rien dans le fichier.
                let zero = matches!(u32le(&bytes, base + 64)? & 0xff, 1 | 18);
                if offset > 0 && !zero {
                    limit = limit.min(offset);
                }
            }
            // Segment sans section placé juste après l'en-tête.
            let file_offset = u32le(&bytes, 40)? as usize;
            if file_offset > 0 {
                limit = limit.min(file_offset);
            }
        }
        list.push(Command { kind, bytes });
        at += size;
    }
    Ok((list, limit.saturating_sub(HEADER)))
}

fn is_dylib(kind: u32) -> bool {
    matches!(kind, LC_LOAD_DYLIB | LC_LOAD_WEAK_DYLIB | LC_REEXPORT_DYLIB | LC_LOAD_UPWARD_DYLIB)
}

fn dylib_name(c: &Command) -> Option<String> {
    let at = u32le(&c.bytes, 8).ok()? as usize;
    let raw = c.bytes.get(at..)?;
    let end = raw.iter().position(|b| *b == 0).unwrap_or(raw.len());
    Some(String::from_utf8_lossy(&raw[..end]).into_owned())
}

fn dylib_command(kind: u32, name: &str, versions: &[u8]) -> Command {
    let size = (24 + name.len() + 1).div_ceil(8) * 8;
    let mut bytes = vec![0u8; size];
    bytes[0..4].copy_from_slice(&kind.to_le_bytes());
    bytes[4..8].copy_from_slice(&(size as u32).to_le_bytes());
    bytes[8..12].copy_from_slice(&24u32.to_le_bytes());
    bytes[12..24].copy_from_slice(versions);
    bytes[24..24 + name.len()].copy_from_slice(name.as_bytes());
    Command { kind, bytes }
}

/// Réécrit les bibliothèques d'un binaire : `rename` donne le nouveau chemin d'une
/// dépendance (ou `None` pour la garder), `add` liste celles à ajouter.
pub fn rewrite(data: &mut [u8], rename: impl Fn(&str) -> Option<String>, add: &[String]) -> Result<bool> {
    let mut changed = false;
    for (start, size) in slices(data)? {
        let slice = &mut data[start..start + size];
        let (mut list, room) = commands(slice)?;
        let old_total: usize = list.iter().map(|c| c.bytes.len()).sum();
        let mut dirty = false;
        for c in list.iter_mut().filter(|c| is_dylib(c.kind) || c.kind == LC_ID_DYLIB) {
            let Some(name) = dylib_name(c) else { continue };
            if let Some(new) = rename(&name).filter(|n| *n != name) {
                *c = dylib_command(c.kind, &new, &c.bytes[12..24].to_vec());
                dirty = true;
            }
        }
        for path in add {
            if list.iter().any(|c| is_dylib(c.kind) && dylib_name(c).as_deref() == Some(path)) {
                continue;
            }
            // Horodatage 2, versions 0 : comme l'éditeur de liens d'Apple. « Weak » : si la
            // bibliothèque ne peut pas se charger, l'app s'ouvre quand même, sans le tweak.
            let mut versions = [0u8; 12];
            versions[0] = 2;
            list.push(dylib_command(LC_LOAD_WEAK_DYLIB, path, &versions));
            dirty = true;
        }
        if !dirty {
            continue;
        }
        let total: usize = list.iter().map(|c| c.bytes.len()).sum();
        if total > room {
            return Err("pas assez de place dans l'en-tête du binaire pour ajouter une bibliothèque".into());
        }
        let mut at = HEADER;
        for c in &list {
            slice[at..at + c.bytes.len()].copy_from_slice(&c.bytes);
            at += c.bytes.len();
        }
        if total < old_total {
            slice[at..HEADER + old_total].fill(0);
        }
        slice[16..20].copy_from_slice(&(list.len() as u32).to_le_bytes());
        slice[20..24].copy_from_slice(&(total as u32).to_le_bytes());
        changed = true;
    }
    Ok(changed)
}

/// Bibliothèques dont dépend un binaire (toutes tranches arm64).
pub fn dependencies(data: &[u8]) -> Result<BTreeSet<String>> {
    let mut all = BTreeSet::new();
    for (start, size) in slices(data)? {
        let (list, _) = commands(&data[start..start + size])?;
        all.extend(list.iter().filter(|c| is_dylib(c.kind)).filter_map(dylib_name));
    }
    Ok(all)
}

/// Vrai si l'exécutable est encore chiffré par l'App Store (impossible à modifier).
pub fn is_encrypted(data: &[u8]) -> bool {
    slices(data).unwrap_or_default().into_iter().any(|(start, size)| {
        commands(&data[start..start + size])
            .map(|(list, _)| list.iter().any(|c| c.kind == LC_ENCRYPTION_INFO_64 && u32le(&c.bytes, 16).unwrap_or(0) != 0))
            .unwrap_or(false)
    })
}

/// Fichier `data.tar.*` d'un .deb, décompressé.
fn deb_tar(deb: &[u8]) -> Result<Vec<u8>> {
    if !deb.starts_with(b"!<arch>\n") {
        return Err("ce n'est pas un .deb".into());
    }
    let mut at = 8;
    while at + 60 <= deb.len() {
        let header = &deb[at..at + 60];
        let name = String::from_utf8_lossy(&header[0..16]).trim().trim_end_matches('/').to_string();
        let size: usize = String::from_utf8_lossy(&header[48..58]).trim().parse().map_err(|_| "en-tête .deb invalide")?;
        let end = (at + 60).checked_add(size).filter(|e| *e <= deb.len()).ok_or(".deb tronqué")?;
        let body = &deb[at + 60..end];
        if let Some(kind) = name.strip_prefix("data.tar") {
            let mut out = Vec::new();
            match kind {
                "" => out = body.to_vec(),
                ".gz" => {
                    flate2::read::MultiGzDecoder::new(body).read_to_end(&mut out).map_err(|e| err("Décompression du .deb", e))?;
                }
                ".xz" => lzma_rs::xz_decompress(&mut &body[..], &mut out).map_err(|e| err("Décompression du .deb", format!("{e:?}")))?,
                ".lzma" => lzma_rs::lzma_decompress(&mut &body[..], &mut out).map_err(|e| err("Décompression du .deb", format!("{e:?}")))?,
                ".zst" => {
                    ruzstd::decoding::StreamingDecoder::new(body)
                        .map_err(|e| err("Décompression du .deb", e))?
                        .read_to_end(&mut out)
                        .map_err(|e| err("Décompression du .deb", e))?;
                }
                other => return Err(format!("compression {other} non prise en charge")),
            }
            return Ok(out);
        }
        at = end + (size & 1);
    }
    Err("pas de fichiers dans ce .deb".into())
}

/// Ce qu'un .deb ou un .dylib apporte à l'app.
#[derive(Default)]
struct Found {
    dylibs: Vec<PathBuf>,
    frameworks: Vec<PathBuf>,
    bundles: Vec<PathBuf>,
    /// Bibliothèques de MobileSubstrate/DynamicLibraries : à charger au lancement.
    load: BTreeSet<String>,
}

fn file_name(p: &Path) -> String {
    p.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

fn walk(dir: &Path, found: &mut Found) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut paths: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|e| e.path())).collect();
    paths.sort();
    for path in paths {
        let name = file_name(&path);
        let text = path.to_string_lossy().to_string();
        // Réglages du tweak (panneau PreferenceLoader) : inutilisables sans jailbreak.
        if text.contains("PreferenceBundles") || text.contains("PreferenceLoader") {
            continue;
        }
        if path.is_dir() {
            if name.ends_with(".framework") {
                found.frameworks.push(path);
            } else if name.ends_with(".bundle") {
                found.bundles.push(path);
            } else if !std::fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_symlink()) {
                walk(&path, found);
            }
        } else if name.ends_with(".dylib") {
            if text.contains("DynamicLibraries") || text.contains("TweakInject") {
                found.load.insert(name);
            }
            found.dylibs.push(path);
        }
    }
}

/// Vrai pour ElleKit, CydiaSubstrate et leurs autres noms.
fn is_substrate(path: &str) -> bool {
    let lower = path.to_lowercase();
    let file = lower.rsplit('/').next().unwrap_or(&lower);
    ["cydiasubstrate", "ellekit", "libellekit.dylib", "libsubstrate.dylib", "libsubstitute.dylib", "substitute"].contains(&file)
}

/// Dépendance déjà présente sur un iPhone normal.
fn is_system(path: &str) -> bool {
    path.starts_with("/System/") || path.starts_with("/usr/lib/libobjc") || path.starts_with("/usr/lib/libSystem")
        || (path.starts_with("/usr/lib/") && !path.contains("substrate") && !path.contains("substitute") && !path.contains("ellekit")
            && !path.starts_with("/usr/lib/TweakInject"))
}

fn copy_file(from: &Path, to: &Path) -> Result<()> {
    if let Some(parent) = to.parent() {
        std::fs::create_dir_all(parent).map_err(|e| err("Ajout du tweak", e))?;
    }
    let data = std::fs::read(from).map_err(|e| err("Lecture du tweak", e))?;
    std::fs::write(to, data).map_err(|e| err("Ajout du tweak", e))?;
    #[cfg(unix)]
    let _ = std::fs::set_permissions(to, std::os::unix::fs::PermissionsExt::from_mode(0o755));
    Ok(())
}

fn substrate_info() -> plist::Dictionary {
    let mut d = plist::Dictionary::new();
    for (k, v) in [
        ("CFBundleExecutable", "CydiaSubstrate"),
        ("CFBundleIdentifier", "local.sideloadlocal.substrate"),
        ("CFBundleName", "CydiaSubstrate"),
        ("CFBundlePackageType", "FMWK"),
        ("CFBundleShortVersionString", "1.0"),
        ("CFBundleVersion", "1"),
        ("CFBundleInfoDictionaryVersion", "6.0"),
        ("MinimumOSVersion", "14.0"),
    ] {
        d.insert(k.into(), v.into());
    }
    d
}

/// Exécutable d'un bundle (CFBundleExecutable, sinon le nom du dossier).
fn executable(bundle: &Path) -> PathBuf {
    let name = plist::from_file::<_, plist::Dictionary>(bundle.join("Info.plist"))
        .ok()
        .and_then(|d| d.get("CFBundleExecutable").and_then(|v| v.as_string()).map(str::to_string))
        .unwrap_or_else(|| bundle.file_stem().unwrap_or_default().to_string_lossy().into_owned());
    bundle.join(name)
}

/// Ajoute les tweaks `files` à l'app extraite `app`. `work` : dossier temporaire.
pub fn inject(app: &Path, files: &[PathBuf], work: &Path) -> Result<()> {
    let main = executable(app);
    let mut binary = std::fs::read(&main).map_err(|e| err("Exécutable de l'app", e))?;
    if is_encrypted(&binary) {
        return Err("Cette IPA est encore chiffrée par l'App Store : il faut une IPA « déchiffrée » pour y ajouter un tweak.".into());
    }

    let _ = std::fs::remove_dir_all(work);
    let mut found = Found::default();
    for (i, file) in files.iter().enumerate() {
        let name = file_name(file);
        if name.to_lowercase().ends_with(".deb") {
            let data = std::fs::read(file).map_err(|e| err(&name, e))?;
            let tar = deb_tar(&data).map_err(|e| err(&name, e))?;
            let dir = work.join(i.to_string());
            std::fs::create_dir_all(&dir).map_err(|e| err(&name, e))?;
            // `unpack` refuse les chemins qui sortent du dossier.
            tar::Archive::new(&tar[..]).unpack(&dir).map_err(|e| err(&name, e))?;
            let before = found.dylibs.len() + found.frameworks.len() + found.bundles.len();
            walk(&dir, &mut found);
            if found.dylibs.len() + found.frameworks.len() + found.bundles.len() == before {
                return Err(format!("{name} : aucune bibliothèque dans ce .deb"));
            }
        } else {
            found.load.insert(name);
            found.dylibs.push(file.clone());
        }
    }

    let frameworks = app.join("Frameworks");
    // Nom de fichier → chemin vu par l'app, pour relier les bibliothèques entre elles.
    let mut provided: BTreeMap<String, String> = BTreeMap::new();
    let mut added: Vec<PathBuf> = Vec::new();
    let mut has_substrate = frameworks.join("CydiaSubstrate.framework/CydiaSubstrate").is_file();

    let mut add_substrate = |from: &Path, added: &mut Vec<PathBuf>| -> Result<()> {
        if !has_substrate {
            let dir = frameworks.join("CydiaSubstrate.framework");
            let to = dir.join("CydiaSubstrate");
            copy_file(from, &to)?;
            plist::to_file_binary(dir.join("Info.plist"), &substrate_info()).map_err(|e| err("Info.plist", e))?;
            added.push(to);
            has_substrate = true;
        }
        Ok(())
    };
    for lib in &found.dylibs {
        let name = file_name(lib);
        if !lib.is_file() || slices(&std::fs::read(lib).unwrap_or_default()).is_err() {
            // Lien cassé, ou bibliothèque pour un autre processeur.
            if found.load.contains(&name) {
                return Err(format!("{name} : ce n'est pas une bibliothèque pour iPhone (arm64)"));
            }
            continue;
        }
        if is_substrate(&name) {
            add_substrate(lib, &mut added)?;
            continue;
        }
        let to = frameworks.join(&name);
        copy_file(lib, &to)?;
        provided.insert(name.clone(), format!("@executable_path/Frameworks/{name}"));
        added.push(to);
    }
    for fw in &found.frameworks {
        let name = file_name(fw);
        let exe = executable(fw);
        if is_substrate(name.trim_end_matches(".framework")) {
            if exe.is_file() {
                add_substrate(&exe, &mut added)?;
            }
            continue;
        }
        let to = frameworks.join(&name);
        let _ = std::fs::remove_dir_all(&to);
        crate::copy_dir(fw, &to).map_err(|e| err(&name, e))?;
        let exe_name = file_name(&exe);
        provided.insert(format!("{name}/{exe_name}"), format!("@executable_path/Frameworks/{name}/{exe_name}"));
        added.push(to.join(exe_name));
    }
    for bundle in &found.bundles {
        let to = app.join(file_name(bundle));
        let _ = std::fs::remove_dir_all(&to);
        crate::copy_dir(bundle, &to).map_err(|e| err("Ajout du tweak", e))?;
    }

    // Dépendances : tout ce qui vient avec les tweaks est cherché dans l'app.
    let locate = |dep: &str| -> Option<String> {
        if is_substrate(dep) {
            return Some(SUBSTRATE.to_string());
        }
        if dep.starts_with("/System/") {
            return None;
        }
        provided.iter().find(|(file, _)| dep == file.as_str() || dep.ends_with(&format!("/{file}"))).map(|(_, path)| path.clone())
    };
    let mut missing = BTreeSet::new();
    for path in &added {
        let mut data = std::fs::read(path).map_err(|e| err("Tweak", e))?;
        let Ok(deps) = dependencies(&data) else { continue };
        let own = file_name(path);
        for dep in &deps {
            if own == "CydiaSubstrate" {
                break;
            }
            if is_substrate(dep) && !has_substrate {
                missing.insert("ElleKit (ou CydiaSubstrate)".to_string());
            } else if !is_system(dep) && !is_substrate(dep) && locate(dep).is_none() {
                let local = dep.trim_start_matches("@rpath/").trim_start_matches("@executable_path/Frameworks/");
                if !frameworks.join(local).exists() && !dep.contains("libswift") {
                    missing.insert(dep.rsplit('/').next().unwrap_or(dep).to_string());
                }
            }
        }
        if rewrite(&mut data, &locate, &[]).map_err(|e| err(&own, e))? {
            std::fs::write(path, data).map_err(|e| err("Tweak", e))?;
        }
    }
    if missing.contains("ElleKit (ou CydiaSubstrate)") {
        return Err("Ce tweak a besoin d'ElleKit : ajoute-le aussi (bouton « Ajouter ElleKit », ou son .deb).".into());
    }
    if !missing.is_empty() {
        warn!("Tweak : bibliothèques introuvables : {}", missing.iter().cloned().collect::<Vec<_>>().join(", "));
    }

    let load: Vec<String> = provided.iter().filter(|(file, _)| found.load.contains(*file)).map(|(_, path)| path.clone()).collect();
    if load.is_empty() {
        info!("Aucune bibliothèque à charger au lancement (fichiers ajoutés seulement)");
    }
    rewrite(&mut binary, |_| None, &load).map_err(|e| err("Exécutable de l'app", e))?;
    std::fs::write(&main, binary).map_err(|e| err("Exécutable de l'app", e))?;
    let _ = std::fs::remove_dir_all(work);
    info!("Tweaks ajoutés : {}", load.join(", "));
    Ok(())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::Write;

    /// Petit Mach-O arm64 valide : un segment __TEXT, une section à `first`, et des dépendances.
    pub(crate) fn macho(deps: &[&str], first: u32, encrypted: bool) -> Vec<u8> {
        let mut cmds = Vec::new();
        let mut seg = vec![0u8; 152];
        seg[0..4].copy_from_slice(&LC_SEGMENT_64.to_le_bytes());
        seg[4..8].copy_from_slice(&152u32.to_le_bytes());
        seg[8..14].copy_from_slice(b"__TEXT");
        seg[64..68].copy_from_slice(&1u32.to_le_bytes());
        seg[72 + 48..72 + 52].copy_from_slice(&first.to_le_bytes());
        cmds.push(seg);
        for d in deps {
            cmds.push(dylib_command(LC_LOAD_DYLIB, d, &[0; 12]).bytes);
        }
        let mut enc = vec![0u8; 24];
        enc[0..4].copy_from_slice(&LC_ENCRYPTION_INFO_64.to_le_bytes());
        enc[4..8].copy_from_slice(&24u32.to_le_bytes());
        enc[16] = encrypted as u8;
        cmds.push(enc);
        let mut out = vec![0u8; HEADER];
        out[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
        out[4..8].copy_from_slice(&CPU_ARM64.to_le_bytes());
        out[16..20].copy_from_slice(&(cmds.len() as u32).to_le_bytes());
        out[20..24].copy_from_slice(&(cmds.iter().map(Vec::len).sum::<usize>() as u32).to_le_bytes());
        cmds.iter().for_each(|c| out.extend(c));
        assert!(out.len() <= first as usize);
        out.resize(first as usize, 0);
        out.extend(b"CODE-DE-L-APP");
        out
    }

    fn deb(files: &[(&str, Vec<u8>)], kind: &str) -> Vec<u8> {
        let mut t = tar::Builder::new(Vec::new());
        for (name, data) in files {
            let mut h = tar::Header::new_gnu();
            h.set_size(data.len() as u64);
            h.set_mode(0o755);
            h.set_cksum();
            t.append_data(&mut h, name, &data[..]).unwrap();
        }
        let raw = t.into_inner().unwrap();
        let mut body = Vec::new();
        match kind {
            ".gz" => {
                let mut z = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                z.write_all(&raw).unwrap();
                body = z.finish().unwrap();
            }
            ".xz" => lzma_rs::xz_compress(&mut &raw[..], &mut body).unwrap(),
            ".lzma" => lzma_rs::lzma_compress(&mut &raw[..], &mut body).unwrap(),
            ".zst" => body = ruzstd::encoding::compress_to_vec(&raw[..], ruzstd::encoding::CompressionLevel::Fastest),
            _ => body = raw,
        }
        let mut out = b"!<arch>\n".to_vec();
        for (name, data) in [("debian-binary".to_string(), b"2.0\n".to_vec()), ("control.tar.gz".into(), vec![1, 2, 3]), (format!("data.tar{kind}"), body)] {
            out.extend(format!("{name:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n", 0, 0, 0, 644, data.len()).as_bytes());
            out.extend(&data);
            if data.len() % 2 == 1 {
                out.push(b'\n');
            }
        }
        out
    }

    fn app(dir: &Path, encrypted: bool) -> PathBuf {
        let app = dir.join("T.app");
        std::fs::create_dir_all(&app).unwrap();
        let mut d = plist::Dictionary::new();
        d.insert("CFBundleExecutable".into(), "T".into());
        d.insert("CFBundleIdentifier".into(), "com.t".into());
        plist::to_file_binary(app.join("Info.plist"), &d).unwrap();
        std::fs::write(app.join("T"), macho(&["/usr/lib/libSystem.B.dylib"], 4096, encrypted)).unwrap();
        app
    }

    #[test]
    fn ajoute_un_tweak() {
        let dir = std::env::temp_dir().join(format!("sl-tweak-{}", std::process::id()));
        for kind in ["", ".gz", ".xz", ".lzma", ".zst"] {
            let _ = std::fs::remove_dir_all(&dir);
            let app = app(&dir, false);
            let tweak = macho(&["/usr/lib/libobjc.A.dylib", "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", "/usr/lib/libhelper.dylib"], 4096, false);
            let t = dir.join("tweak.deb");
            std::fs::write(&t, deb(&[
                ("var/jb/Library/MobileSubstrate/DynamicLibraries/Mod.dylib", tweak),
                ("var/jb/usr/lib/libhelper.dylib", macho(&[], 4096, false)),
                ("var/jb/Library/PreferenceBundles/X.bundle/X", vec![0; 10]),
                ("var/jb/Library/Application Support/Mod.bundle/a.txt", b"ok".to_vec()),
            ], kind)).unwrap();
            // Sans ElleKit : refusé avec une explication.
            let e = inject(&app, &[t.clone()], &dir.join("w")).unwrap_err();
            assert!(e.contains("ElleKit"), "{e}");
            let k = dir.join("libellekit.dylib");
            std::fs::write(&k, macho(&[], 4096, false)).unwrap();
            inject(&app, &[t, k], &dir.join("w")).unwrap();

            let main = std::fs::read(app.join("T")).unwrap();
            let deps = dependencies(&main).unwrap();
            assert!(deps.contains("@executable_path/Frameworks/Mod.dylib"), "{deps:?}");
            assert!(!deps.iter().any(|d| d.contains("libhelper") || d.contains("CydiaSubstrate")), "{deps:?}");
            assert!(main.ends_with(b"CODE-DE-L-APP") && main.len() == 4096 + 13);
            let deps = dependencies(&std::fs::read(app.join("Frameworks/Mod.dylib")).unwrap()).unwrap();
            assert!(deps.contains(SUBSTRATE) && deps.contains("@executable_path/Frameworks/libhelper.dylib"), "{deps:?}");
            assert!(deps.contains("/usr/lib/libobjc.A.dylib"));
            assert!(app.join("Frameworks/CydiaSubstrate.framework/Info.plist").exists());
            assert!(app.join("Mod.bundle/a.txt").exists() && !app.join("X.bundle").exists());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn refuse_ce_qui_ne_marche_pas() {
        let dir = std::env::temp_dir().join(format!("sl-tweak2-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let app = app(&dir, true);
        let t = dir.join("a.dylib");
        std::fs::write(&t, macho(&[], 4096, false)).unwrap();
        assert!(inject(&app, &[t], &dir.join("w")).unwrap_err().contains("chiffrée"));
        // En-tête plein : erreur, et le binaire n'est pas abîmé.
        let mut tight = macho(&[], 212, false);
        let copy = tight.clone();
        assert!(rewrite(&mut tight, |_| None, &["@executable_path/Frameworks/x.dylib".into()]).is_err());
        assert_eq!(tight, copy);
        assert!(slices(b"pas un binaire du tout, juste du texte").is_err());
        // Binaire universel : la tranche arm64 est trouvée.
        let thin = macho(&["/a"], 4096, false);
        let mut fat = vec![0u8; 4096];
        for (i, v) in [FAT_MAGIC, 1, CPU_ARM64, 0, 4096, thin.len() as u32, 12].iter().enumerate() {
            fat[i * 4..i * 4 + 4].copy_from_slice(&v.to_be_bytes());
        }
        fat.extend(&thin);
        assert!(rewrite(&mut fat, |d| (d == "/a").then(|| "/bien/plus/long/que/avant".into()), &[]).unwrap());
        assert!(dependencies(&fat).unwrap().contains("/bien/plus/long/que/avant"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}

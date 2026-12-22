//! Changements demandés par l'utilisateur avant la signature : nom, icône,
//! identifiant, version d'iOS minimum, tweaks.

use std::path::{Path, PathBuf};

use plist::{Dictionary, Value};
use tracing::info;

use crate::{Result, bundle_dirs, err, rename_bundle, tweaks};

#[derive(Debug, Default, Clone)]
pub struct Customization {
    pub bundle_id: Option<String>,
    pub name: Option<String>,
    /// Dossier des icônes déjà mises à la bonne taille : SLIcon60x60@2x.png, @3x…
    pub icons: Option<PathBuf>,
    pub min_os: Option<String>,
    pub tweaks: Vec<PathBuf>,
}

impl Customization {
    /// Lit « clé\tvaleur » par ligne (interface C). Clés : id, nom, icones, ios, tweak.
    pub fn parse(text: &str) -> Result<Self> {
        let mut c = Self::default();
        for line in text.lines().filter(|l| !l.is_empty()) {
            let (key, value) = line.split_once('\t').ok_or("option invalide")?;
            let value = value.trim();
            if value.is_empty() {
                continue;
            }
            match key {
                "id" => {
                    let valid = value.contains('.')
                        && !value.starts_with('.')
                        && !value.ends_with('.')
                        && !value.contains("..")
                        && value.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-');
                    if !valid {
                        return Err(format!("Identifiant d'app invalide : {value} (lettres, chiffres, points et tirets, ex. com.moi.app)"));
                    }
                    c.bundle_id = Some(value.into());
                }
                "nom" => c.name = Some(value.into()),
                "icones" => c.icons = Some(value.into()),
                "ios" => {
                    if value.split('.').count() > 3 || !value.split('.').all(|n| !n.is_empty() && n.len() <= 3 && n.chars().all(|c| c.is_ascii_digit())) {
                        return Err(format!("Version d'iOS invalide : {value}"));
                    }
                    c.min_os = Some(value.into());
                }
                "tweak" => c.tweaks.push(value.into()),
                _ => return Err(format!("option inconnue : {key}")),
            }
        }
        Ok(c)
    }
}

/// Applique les changements au dossier .app. `work` : dossier temporaire des tweaks.
pub fn apply(app: &Path, options: &Customization, work: &Path) -> Result<()> {
    if let Some(id) = &options.bundle_id {
        rename_bundle(app, id)?;
        info!("Identifiant : {id}");
    }
    if let Some(version) = &options.min_os {
        for dir in bundle_dirs(app) {
            edit(&dir.join("Info.plist"), |d| {
                d.insert("MinimumOSVersion".into(), version.as_str().into());
            })?;
        }
        info!("iOS minimum : {version}");
    }
    if let Some(name) = &options.name {
        edit(&app.join("Info.plist"), |d| {
            d.insert("CFBundleDisplayName".into(), name.as_str().into());
        })?;
        translated_names(app);
        info!("Nom : {name}");
    }
    if let Some(dir) = &options.icons {
        icons(app, dir)?;
        info!("Icône changée");
    }
    if !options.tweaks.is_empty() {
        tweaks::inject(app, &options.tweaks, work)?;
    }
    Ok(())
}

fn edit(path: &Path, change: impl FnOnce(&mut Dictionary)) -> Result<()> {
    let mut dict: Dictionary = plist::from_file(path).map_err(|e| err("Info.plist", e))?;
    change(&mut dict);
    plist::to_file_binary(path, &dict).map_err(|e| err("Info.plist", e))
}

/// Les noms traduits (fr.lproj/InfoPlist.strings…) passent avant Info.plist : on les retire.
fn translated_names(app: &Path) {
    const KEYS: [&str; 2] = ["CFBundleDisplayName", "CFBundleName"];
    // Xcode 15 et plus : toutes les langues dans un seul fichier.
    let table = app.join("InfoPlist.loctable");
    if let Ok(mut dict) = plist::from_file::<_, Dictionary>(&table) {
        for (_, value) in dict.iter_mut() {
            if let Some(lang) = value.as_dictionary_mut() {
                KEYS.iter().for_each(|k| drop(lang.remove(k)));
            }
        }
        let _ = plist::to_file_binary(&table, &dict);
    }
    let Ok(entries) = std::fs::read_dir(app) else { return };
    for path in entries.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.extension().is_some_and(|x| x == "lproj")) {
        let file = path.join("InfoPlist.strings");
        let Ok(bytes) = std::fs::read(&file) else { continue };
        if let Ok(mut dict) = plist::from_bytes::<Dictionary>(&bytes) {
            KEYS.iter().for_each(|k| drop(dict.remove(k)));
            let _ = plist::to_file_binary(&file, &dict);
        } else if let Ok(text) = String::from_utf8(bytes) {
            // Ancien format texte : « "CFBundleDisplayName" = "…"; », une entrée par ligne.
            let kept: Vec<&str> = text
                .lines()
                .filter(|l| !KEYS.iter().any(|k| l.trim_start().trim_start_matches('"').starts_with(k)))
                .collect();
            let _ = std::fs::write(&file, kept.join("\n"));
        }
    }
}

fn icons(app: &Path, dir: &Path) -> Result<()> {
    let mut count = 0;
    for path in std::fs::read_dir(dir).map_err(|e| err("Icône", e))?.filter_map(|e| e.ok().map(|e| e.path())) {
        if path.extension().is_some_and(|x| x == "png") {
            std::fs::copy(&path, app.join(path.file_name().unwrap_or_default())).map_err(|e| err("Icône", e))?;
            count += 1;
        }
    }
    if count == 0 {
        return Err("Icône illisible".into());
    }
    edit(&app.join("Info.plist"), |d| {
        for (key, files) in [("CFBundleIcons", vec!["SLIcon60x60"]), ("CFBundleIcons~ipad", vec!["SLIcon60x60", "SLIcon76x76"])] {
            let mut icons = d.get(key).and_then(Value::as_dictionary).cloned().unwrap_or_default();
            // Pas de CFBundleIconName : il ferait reprendre l'icône d'origine dans Assets.car.
            let mut primary = Dictionary::new();
            primary.insert("CFBundleIconFiles".into(), Value::Array(files.into_iter().map(Value::from).collect()));
            icons.insert("CFBundlePrimaryIcon".into(), Value::Dictionary(primary));
            d.insert(key.into(), Value::Dictionary(icons));
        }
        for key in ["CFBundleIconFile", "CFBundleIconFiles", "CFBundleIconName"] {
            d.remove(key);
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn change_nom_icone_identifiant() {
        let dir = std::env::temp_dir().join(format!("sl-custom-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let app = dir.join("T.app");
        std::fs::create_dir_all(app.join("PlugIns/W.appex")).unwrap();
        std::fs::create_dir_all(app.join("fr.lproj")).unwrap();
        std::fs::create_dir_all(app.join("en.lproj")).unwrap();
        std::fs::create_dir_all(dir.join("icones")).unwrap();
        std::fs::write(dir.join("icones/SLIcon60x60@2x.png"), b"png").unwrap();
        let write = |p: &Path, items: &[(&str, &str)]| {
            let d: Dictionary = items.iter().map(|(k, v)| (k.to_string(), Value::from(*v))).collect();
            plist::to_file_binary(p, &d).unwrap();
        };
        write(&app.join("Info.plist"), &[("CFBundleIdentifier", "com.a"), ("CFBundleName", "A"), ("MinimumOSVersion", "18.0"), ("CFBundleIconName", "AppIcon")]);
        write(&app.join("PlugIns/W.appex/Info.plist"), &[("CFBundleIdentifier", "com.a.w"), ("MinimumOSVersion", "18.0")]);
        write(&app.join("fr.lproj/InfoPlist.strings"), &[("CFBundleDisplayName", "Ancien"), ("NSCameraUsageDescription", "photo")]);
        std::fs::write(app.join("en.lproj/InfoPlist.strings"), "\"CFBundleDisplayName\" = \"Old\";\nNSCameraUsageDescription = \"x\";\n").unwrap();

        let text = format!("id\tcom.a.copie2\nnom\tMon app é\nios\t16.0\nicones\t{}\n", dir.join("icones").display());
        apply(&app, &Customization::parse(&text).unwrap(), &dir.join("w")).unwrap();

        let info: Dictionary = plist::from_file(app.join("Info.plist")).unwrap();
        let get = |k: &str| info.get(k).and_then(Value::as_string);
        assert_eq!(get("CFBundleIdentifier"), Some("com.a.copie2"));
        assert_eq!(get("CFBundleDisplayName"), Some("Mon app é"));
        assert_eq!(get("MinimumOSVersion"), Some("16.0"));
        assert!(get("CFBundleIconName").is_none());
        assert!(info.get("CFBundleIcons").unwrap().as_dictionary().unwrap().contains_key("CFBundlePrimaryIcon"));
        assert!(app.join("SLIcon60x60@2x.png").exists());
        let ext: Dictionary = plist::from_file(app.join("PlugIns/W.appex/Info.plist")).unwrap();
        assert_eq!(ext.get("CFBundleIdentifier").unwrap().as_string(), Some("com.a.copie2.w"));
        assert_eq!(ext.get("MinimumOSVersion").unwrap().as_string(), Some("16.0"));
        let fr: Dictionary = plist::from_file(app.join("fr.lproj/InfoPlist.strings")).unwrap();
        assert!(!fr.contains_key("CFBundleDisplayName") && fr.contains_key("NSCameraUsageDescription"));
        let en = std::fs::read_to_string(app.join("en.lproj/InfoPlist.strings")).unwrap();
        assert!(!en.contains("Old") && en.contains("NSCamera"));

        for bad in ["id\tpas valide", "id\tsanspoint", "id\ta..b", "ios\tseize", "ios\t1..2", "rien", "autre\tx"] {
            assert!(Customization::parse(bad).is_err(), "{bad}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
}

// Interface C du cœur Rust de Solo (voir src/ffi.rs).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct SlEngine SlEngine;
typedef int32_t (*SlTwoFactorFn)(void *ctx, const char *info, char *out, size_t out_len);
typedef void (*SlProgressFn)(void *ctx, const char *step, double fraction);
typedef int32_t (*SlCertsFn)(void *ctx, const char *list, char *out, size_t out_len);

void sl_log_init(const char *path);
void sl_log(const char *message);
SlEngine *sl_engine_new(const char *data_dir, const char *anisette_url);
void sl_engine_free(SlEngine *engine);
void sl_string_free(char *s);
bool sl_is_logged_in(const SlEngine *engine);
char *sl_login(SlEngine *engine, const char *email, const char *password, SlTwoFactorFn two_factor, void *ctx);
// export_path : NULL pour installer, sinon chemin de l'IPA signée à créer (pas d'installation).
char *sl_install(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                 const char *ipa_path, const char *export_path, SlProgressFn progress, SlCertsFn certs, SlCertsFn app_ids,
                 void *ctx, char **out_bundle_id, char **out_name);
// Signature avec un certificat importé (.p12 + mot de passe + .mobileprovision), sans identifiant Apple.
char *sl_install_custom(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                        const char *ipa_path, const uint8_t *p12, size_t p12_len, const char *password,
                        const uint8_t *profile, size_t profile_len, const char *bundle_id, const char *export_path,
                        SlProgressFn progress, void *ctx, char **out_bundle_id, char **out_name, char **out_expires);
char *sl_custom_info(const uint8_t *p12, size_t p12_len, const char *password, const uint8_t *profile, size_t profile_len,
                     const uint8_t *pairing, size_t pairing_len, char **out);
char *sl_device_apps(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                     const char *icons_dir, char **out);
char *sl_list_app_ids(SlEngine *engine, char **out);
char *sl_delete_app_id(SlEngine *engine, const char *app_id_id);
char *sl_list_certificates(SlEngine *engine, char **out);
char *sl_revoke_certificate(SlEngine *engine, const char *serial);
bool sl_ipa_info(const char *ipa_path, const char *icon_dest, char **out_name, char **out_bundle_id);
// « nom\tidentifiant\tversion\tbuild\tempreinte » ; icône PNG écrite dans icon_dest.
char *sl_ipa_details(const char *ipa_path, const char *icon_dest, char **out);
char *sl_uninstall(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                   const char *bundle_id);
char *sl_prepare_app(SlEngine *engine, const char *ipa_path, const char *bundle_id, char **out_path);
// Changements avant signature : une ligne « clé\tvaleur » (id, nom, icones, ios, tweak).
char *sl_customize_app(SlEngine *engine, const char *ipa_path, const char *options, char **out_path);
// Données d'une app (Documents, Library) : sauvegarde dans l'archive path, ou restauration.
char *sl_app_data(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                  const char *bundle_id, const char *path, bool restore, SlProgressFn progress, void *ctx);
// Ouvre l'app avec JIT. Erreur « IMAGE » : télécharger l'image développeur dans image_dir et recommencer.
char *sl_enable_jit(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                    const char *bundle_id, const char *image_dir, SlProgressFn progress, void *ctx);
// Position simulée (module GPS). Moteur à part : une installation ne la coupe pas.
typedef struct SlLocation SlLocation;
SlLocation *sl_location_new(void);
void sl_location_free(SlLocation *location);
// Ouvre le tunnel et fixe la position ; elle tient tant que la connexion est ouverte.
// Erreur « IMAGE » : télécharger l'image développeur dans image_dir et recommencer.
char *sl_location_start(SlLocation *location, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                        const char *image_dir, double latitude, double longitude);
char *sl_location_set(SlLocation *location, double latitude, double longitude);
// clear : rend d'abord sa vraie position à l'iPhone. Ferme le tunnel dans tous les cas.
void sl_location_stop(SlLocation *location, bool clear);

char *sl_archive(const char *dir, const char *archive, bool unzip);

// Création du fichier d'appairage sur l'iPhone (local_pairing.rs).
typedef struct LpHost LpHost;
LpHost *lp_host_new(const char *name, char **out);
char *lp_host_accept(const LpHost *host, uint32_t timeout_seconds, char **out_plist);
// Code à taper dans Réglages, ou NULL tant qu'iOS n'en demande pas.
char *lp_host_code(const LpHost *host);
void lp_host_cancel(const LpHost *host);
void lp_host_free(LpHost *host);
void lp_string_free(char *text);

// MARK: Telegram. Une demande JSON, une réponse JSON dans `out`. NULL si c'est bon. Bloque le fil.
typedef int32_t (*SlTelegramProgressFn)(void *ctx, uint64_t received, uint64_t total);
char *sl_telegram(const char *request, SlTelegramProgressFn progress, void *ctx, char **out);
bool sl_telegram_ready(void);

// MARK: Installation sans VPN : serveur local (127.0.0.1) où iOS vient chercher l'app.
typedef struct SlWeb SlWeb;
/// Autorité https de cet iPhone (certificat puis clé, en PEM) dans `out`. NULL si c'est bon.
char *sl_web_authority(char **out);
/// https si `authority` n'est pas NULL, sinon http. NULL si c'est bon.
char *sl_web_start(const char *authority, SlWeb **out, uint16_t *out_port);
/// Sert `data` à l'adresse `path`, ou le fichier `file` s'il n'est pas NULL.
void sl_web_serve(const SlWeb *web, const char *path, const char *kind, const uint8_t *data, size_t len, const char *file);
/// -1 : jamais demandé ; 0…1 : en cours ; 2 : envoyé jusqu'au bout.
double sl_web_progress(const SlWeb *web, const char *path);
void sl_web_free(SlWeb *web);

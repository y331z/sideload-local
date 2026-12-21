// Interface C du cœur Rust de Sideload Local (voir src/ffi.rs).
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
char *sl_install(SlEngine *engine, const uint8_t *pairing, size_t pairing_len, const char *ip, uint16_t port,
                 const char *ipa_path, SlProgressFn progress, SlCertsFn certs, SlCertsFn app_ids, void *ctx,
                 char **out_bundle_id, char **out_name);
char *sl_list_app_ids(SlEngine *engine, char **out);
char *sl_delete_app_id(SlEngine *engine, const char *app_id_id);
char *sl_list_certificates(SlEngine *engine, char **out);
char *sl_revoke_certificate(SlEngine *engine, const char *serial);
bool sl_ipa_info(const char *ipa_path, const char *icon_dest, char **out_name, char **out_bundle_id);
char *sl_prepare_app(SlEngine *engine, const char *ipa_path, const char *bundle_id, char **out_path);

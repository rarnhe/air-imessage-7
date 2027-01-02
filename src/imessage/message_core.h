#include "../Manifest.h"
#ifndef AIRIMESSAGE7_MESSAGE_CORE_H
#define AIRIMESSAGE7_MESSAGE_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define IMB_APP_BUNDLE_ID APP_BUNDLE_ID
#define IMB_DEFAULT_BRIDGE_DIR APP_RUNTIME_DIR

#define IMB_REG_STATUS_REGISTERED 5
#define IMB_LOGIN_STATUS_LOGGED_IN 4
#define IMB_IDS_STATUS_VALID 1

/* iOS 7 FZMessage flags bitmask constants */
#define IMB_FZ_FLAG_FINISHED  (1ULL << 0)
#define IMB_FZ_FLAG_DELIVERED (1ULL << 1)
#define IMB_FZ_FLAG_FROM_ME   (1ULL << 2)
#define IMB_FZ_FLAG_INCOMING_DEFAULT (IMB_FZ_FLAG_FINISHED | IMB_FZ_FLAG_DELIVERED)
#define IMB_FZ_FLAG_OUTGOING_DELIVERED (IMB_FZ_FLAG_FINISHED | IMB_FZ_FLAG_DELIVERED | IMB_FZ_FLAG_FROM_ME)

typedef struct {
    bool bridge_enabled;
    bool orig_connected;
    bool orig_active;
    int orig_reg_status;
    int orig_login_status;
} imb_account_raw_state_t;

typedef struct {
    bool is_connected;
    bool is_active;
    int registration_status;
    int login_status;
    bool can_send_imessage;
    bool bypass_login_wizard;
} imb_account_effective_state_t;

/* Environment / state helpers */
const char *imb_get_bridge_dir(void);
int imb_read_bridge_state_from_dir(const char *dir_path);

/* Stage 1: iMessage account spoofing & login wizard bypass */
void imb_eval_account_state(const imb_account_raw_state_t *raw, imb_account_effective_state_t *out);
bool imb_should_spoof_capability(bool bridge_enabled, const char *capability_name);
bool imb_is_imessage_service_name(const char *service_name);

const char *imb_config_account(const char *handle, unsigned char style);
bool imb_is_deepseek_account(const char *handle, unsigned char style);
bool imb_is_test_account(const char *handle, unsigned char style);
int imb_account_ipc_timeout_sec(const char *canonical_account);
bool imb_has_deepseek_init_sent(const char *dir_path);
bool imb_mark_deepseek_init_sent(const char *dir_path);
bool imb_should_intercept_outgoing_for_account(bool bridge_enabled,
                                               bool has_real_account,
                                               const char *recipient,
                                               const char *chat_guid,
                                               const char *text);
bool imb_should_intercept_outgoing_with_attachments(bool bridge_enabled,
                                                    bool has_real_account,
                                                    const char *recipient,
                                                    const char *chat_guid,
                                                    const char *text,
                                                    bool has_attachments);
uint64_t imb_compute_outgoing_delivered_flags(uint64_t existing_flags);

#ifdef __cplusplus
}
#endif

#endif /* AIRIMESSAGE7_MESSAGE_CORE_H */

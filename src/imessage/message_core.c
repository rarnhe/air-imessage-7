#include "message_core.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

const char *imb_get_bridge_dir(void) {
    const char *env = getenv("AIRIMESSAGE7_DIR");
    if (env && env[0] != '\0') {
        return env;
    }
    return IMB_DEFAULT_BRIDGE_DIR;
}

int imb_read_bridge_state_from_dir(const char *dir_path) {
    const char *base = (dir_path && dir_path[0] != '\0') ? dir_path : imb_get_bridge_dir();
    char path[1024];
    int n = snprintf(path, sizeof(path), "%s/state", base);
    if (n <= 0 || (size_t)n >= sizeof(path)) {
        return 0;
    }
    FILE *fp = fopen(path, "r");
    if (!fp) {
        return 0;
    }
    char buf[32];
    size_t r = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    buf[r] = '\0';

    size_t i = 0;
    while (buf[i] != '\0' && isspace((unsigned char)buf[i])) {
        i++;
    }
    return (buf[i] == '1') ? 1 : 0;
}

void imb_eval_account_state(const imb_account_raw_state_t *raw, imb_account_effective_state_t *out) {
    if (!out) {
        return;
    }
    memset(out, 0, sizeof(*out));
    if (!raw) {
        return;
    }
    if (raw->bridge_enabled) {
        out->is_connected = true;
        out->is_active = true;
        out->registration_status = IMB_REG_STATUS_REGISTERED;
        out->login_status = IMB_LOGIN_STATUS_LOGGED_IN;
        out->can_send_imessage = true;
        out->bypass_login_wizard = true;
    } else {
        out->is_connected = raw->orig_connected;
        out->is_active = raw->orig_active;
        out->registration_status = raw->orig_reg_status;
        out->login_status = raw->orig_login_status;
        out->can_send_imessage = (raw->orig_connected &&
                                  raw->orig_active &&
                                  raw->orig_reg_status == IMB_REG_STATUS_REGISTERED &&
                                  raw->orig_login_status == IMB_LOGIN_STATUS_LOGGED_IN);
        out->bypass_login_wizard = false;
    }
}

bool imb_should_spoof_capability(bool bridge_enabled, const char *capability_name) {
    if (!bridge_enabled) {
        return false;
    }
    if (!capability_name || capability_name[0] == '\0') {
        return true;
    }
    /* Never hijack FaceTime audio/video calls, only messaging/iMessage capabilities */
    if (strstr(capability_name, "FaceTime") != NULL ||
        strstr(capability_name, "Calling") != NULL ||
        strstr(capability_name, "Video") != NULL ||
        strstr(capability_name, "Audio") != NULL) {
        return false;
    }
    return true;
}

static bool imb_ascii_iequal(const char *a, const char *b) {
    if (!a || !b) {
        return false;
    }
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) {
            return false;
        }
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

static int imb_ascii_strncasecmp(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)tolower((unsigned char)a[i]);
        unsigned char cb = (unsigned char)tolower((unsigned char)b[i]);
        if (ca != cb) return (int)ca - (int)cb;
        if (ca == '\0') return 0;
    }
    return 0;
}

static bool imb_ascii_icontains(const char *haystack, const char *needle) {
    if (!haystack || !needle || needle[0] == '\0') {
        return false;
    }
    size_t nlen = strlen(needle);
    size_t hlen = strlen(haystack);
    if (nlen > hlen) {
        return false;
    }
    for (size_t i = 0; i + nlen <= hlen; i++) {
        if (imb_ascii_strncasecmp(haystack + i, needle, nlen) == 0) {
            return true;
        }
    }
    return false;
}

bool imb_is_imessage_service_name(const char *service_name) {
    if (!service_name || service_name[0] == '\0') {
        return true;
    }
    if (imb_ascii_icontains(service_name, "imessage") ||
        imb_ascii_icontains(service_name, "madrid")) {
        return true;
    }
    return false;
}

bool imb_should_intercept_outgoing_with_attachments(bool bridge_enabled,
                                                    bool has_real_account,
                                                    const char *recipient,
                                                    const char *chat_guid,
                                                    const char *text,
                                                    bool has_attachments) {
    if (!bridge_enabled) {
        return false;
    }
    if (!has_attachments && (!text || text[0] == '\0')) {
        return false;
    }
    if (imb_config_account(recipient, 45) || imb_config_account(chat_guid, 45)) {
        return true;
    }
    return !has_real_account;
}

bool imb_should_intercept_outgoing_for_account(bool bridge_enabled,
                                               bool has_real_account,
                                               const char *recipient,
                                               const char *chat_guid,
                                               const char *text) {
    return imb_should_intercept_outgoing_with_attachments(bridge_enabled,
                                                          has_real_account,
                                                          recipient,
                                                          chat_guid,
                                                          text,
                                                          false);
}

uint64_t imb_compute_outgoing_delivered_flags(uint64_t existing_flags) {
    return existing_flags | IMB_FZ_FLAG_OUTGOING_DELIVERED;
}

const char *imb_config_account(const char *handle, unsigned char style) {
    if (style != '-' || !handle) return NULL;
    if (imb_ascii_strncasecmp(handle, "iMessage;-;", 11) == 0) handle += 11;
    if (imb_ascii_strncasecmp(handle, "mailto:", 7) == 0) handle += 7;
    if (imb_ascii_iequal(handle, "config@airbanner7")) return "config@airbanner7";
    if (imb_ascii_iequal(handle, "config@airvoice7")) return "config@airvoice7";
    if (imb_ascii_iequal(handle, "deepseek@airimessage7")) return "deepseek@airimessage7";
    if (imb_ascii_iequal(handle, "test@airimessage7")) return "test@airimessage7";
    return NULL;
}

bool imb_is_deepseek_account(const char *handle, unsigned char style) {
    const char *acct = imb_config_account(handle, style);
    return acct != NULL && strcmp(acct, "deepseek@airimessage7") == 0;
}

bool imb_is_test_account(const char *handle, unsigned char style) {
    const char *acct = imb_config_account(handle, style);
    return acct != NULL && strcmp(acct, "test@airimessage7") == 0;
}

int imb_account_ipc_timeout_sec(const char *canonical_account) {
    if (canonical_account && imb_ascii_iequal(canonical_account, "deepseek@airimessage7")) {
        return 65;
    }
    return 3;
}

bool imb_has_deepseek_init_sent(const char *dir_path) {
    const char *base = (dir_path && dir_path[0] != '\0') ? dir_path : imb_get_bridge_dir();
    char path[1024];
    int n = snprintf(path, sizeof(path), "%s/.deepseek_init_sent", base);
    if (n <= 0 || (size_t)n >= sizeof(path)) {
        return false;
    }
    FILE *fp = fopen(path, "r");
    if (!fp) {
        return false;
    }
    fclose(fp);
    return true;
}

bool imb_mark_deepseek_init_sent(const char *dir_path) {
    const char *base = (dir_path && dir_path[0] != '\0') ? dir_path : imb_get_bridge_dir();
    char path[1024];
    int n = snprintf(path, sizeof(path), "%s/.deepseek_init_sent", base);
    if (n <= 0 || (size_t)n >= sizeof(path)) {
        return false;
    }
    FILE *fp = fopen(path, "w");
    if (!fp) {
        return false;
    }
    fputs("1\n", fp);
    fclose(fp);
    return true;
}

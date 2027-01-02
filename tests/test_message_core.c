#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

#include "../src/imessage/message_core.h"

static void test_account_activation_state_machine(void) {
    imb_account_raw_state_t raw;
    imb_account_effective_state_t eff;

    /* Case 1: iPad Air without Apple ID, bridge OFF -> remains unauthenticated */
    raw.bridge_enabled = false;
    raw.orig_connected = false;
    raw.orig_active = false;
    raw.orig_reg_status = 0;
    raw.orig_login_status = 0;
    imb_eval_account_state(&raw, &eff);
    assert(eff.is_connected == false);
    assert(eff.is_active == false);
    assert(eff.registration_status == 0);
    assert(eff.login_status == 0);
    assert(eff.can_send_imessage == false);
    assert(eff.bypass_login_wizard == false);

    /* Case 2: iPad Air without Apple ID, bridge ON -> spoofed active/registered/logged-in */
    raw.bridge_enabled = true;
    imb_eval_account_state(&raw, &eff);
    assert(eff.is_connected == true);
    assert(eff.is_active == true);
    assert(eff.registration_status == 5);
    assert(eff.login_status == 4);
    assert(eff.can_send_imessage == true);
    assert(eff.bypass_login_wizard == true);

    /* Case 3: Native Apple ID already logged in, bridge OFF -> preserved */
    raw.bridge_enabled = false;
    raw.orig_connected = true;
    raw.orig_active = true;
    raw.orig_reg_status = 5;
    raw.orig_login_status = 4;
    imb_eval_account_state(&raw, &eff);
    assert(eff.is_connected == true);
    assert(eff.is_active == true);
    assert(eff.registration_status == 5);
    assert(eff.login_status == 4);
    assert(eff.can_send_imessage == true);
    assert(eff.bypass_login_wizard == false);

    /* Capability spoofing checks */
    assert(imb_should_spoof_capability(true, "iMessage") == true);
    assert(imb_should_spoof_capability(true, "Chat") == true);
    assert(imb_should_spoof_capability(true, "FaceTimeAudio") == false);
    assert(imb_should_spoof_capability(false, "iMessage") == false);
}

static void test_env_and_state_file(void) {
    char tmpdir[] = "/tmp/imb_msg_test_XXXXXX";
    assert(mkdtemp(tmpdir) != NULL);
    setenv("AIRIMESSAGE7_DIR", tmpdir, 1);

    assert(strcmp(imb_get_bridge_dir(), tmpdir) == 0);
    assert(imb_read_bridge_state_from_dir(NULL) == 0);

    char state_path[512];
    snprintf(state_path, sizeof(state_path), "%s/state", tmpdir);
    FILE *fp = fopen(state_path, "w");
    assert(fp != NULL);
    fprintf(fp, "1\n");
    fclose(fp);
    assert(imb_read_bridge_state_from_dir(NULL) == 1);

    fp = fopen(state_path, "w");
    assert(fp != NULL);
    fprintf(fp, "0\n");
    fclose(fp);
    assert(imb_read_bridge_state_from_dir(NULL) == 0);

    /* .deepseek_init_sent marker helpers */
    assert(imb_has_deepseek_init_sent(NULL) == false);
    assert(imb_has_deepseek_init_sent(tmpdir) == false);
    assert(imb_mark_deepseek_init_sent(NULL) == true);
    assert(imb_has_deepseek_init_sent(NULL) == true);
    assert(imb_has_deepseek_init_sent(tmpdir) == true);

    char init_marker_path[512];
    snprintf(init_marker_path, sizeof(init_marker_path), "%s/.deepseek_init_sent", tmpdir);
    unlink(init_marker_path);
    assert(imb_has_deepseek_init_sent(tmpdir) == false);

    unlink(state_path);
    rmdir(tmpdir);
    unsetenv("AIRIMESSAGE7_DIR");
}

static void test_reachability_and_outgoing_account_policy(void) {
    /* iMessage/Madrid vs FaceTime/SMS/Alloy/GameCenter service filtering */
    assert(imb_is_imessage_service_name("com.apple.madrid") == true);
    assert(imb_is_imessage_service_name("iMessage") == true);
    assert(imb_is_imessage_service_name(NULL) == true);
    assert(imb_is_imessage_service_name("") == true);
    assert(imb_is_imessage_service_name("com.apple.ess") == false);
    assert(imb_is_imessage_service_name("FaceTime") == false);
    assert(imb_is_imessage_service_name("SMS") == false);
    assert(imb_is_imessage_service_name("com.apple.private.alloy.photostream") == false);
    assert(imb_is_imessage_service_name("GameCenter") == false);

    /* Account-aware outgoing interception */
    assert(imb_should_intercept_outgoing_for_account(false, false, "config@airbanner7", NULL, "hi") == false);
    assert(imb_should_intercept_outgoing_for_account(true, false, "config@airbanner7", NULL, "") == false);
    assert(imb_should_intercept_outgoing_for_account(true, true, "config@airbanner7", NULL, "hi") == true);
    assert(imb_should_intercept_outgoing_for_account(true, true, "iMessage;-;Config@AirVoice7", NULL, "hi") == true);
    assert(imb_should_intercept_outgoing_for_account(true, true, "friend@icloud.com", NULL, "hi") == false);
    /* No real Apple ID logged in -> intercept any virtual recipient locally instead of failing */
    assert(imb_should_intercept_outgoing_for_account(true, false, "friend@icloud.com", NULL, "hi") == true);

    /* Outgoing delivered FZMessage flags preserve existing bits */
    uint64_t f = imb_compute_outgoing_delivered_flags(1ULL << 15);
    assert((f & (1ULL << 15)) != 0);
    assert((f & IMB_FZ_FLAG_FINISHED) != 0);
    assert((f & IMB_FZ_FLAG_DELIVERED) != 0);
    assert((f & IMB_FZ_FLAG_FROM_ME) != 0);
}

#include "typing_core.h"

static void test_typing_callback_sequence(void) {
    // Replay the five nested sends, then exercise possible callbacks before 750 ms.
    const char *chats[] = {"iMessage;-;config@airbanner7", "iMessage;-;airimessage7@air"};
    for (unsigned c = 0; c < 2; ++c) {
        TypingState s = {0};
        unsigned ticket = typing_begin(&s);
        for (unsigned hook = 1; hook < 5; ++hook) assert(typing_begin(&s) == ticket);
        assert(typing_same_chat(false, chats[c], chats[c]));
        assert(!typing_same_chat(false, chats[c], chats[1-c]));
        assert(!typing_same_chat(false, NULL, NULL));
        assert(!typing_same_chat(false, "", ""));
        assert(typing_same_chat(true, NULL, NULL));
        assert(typing_classify(true, false, true, true, false, false, true) == TypingIgnoreEcho);
        assert(typing_classify(true, false, false, true, true, false, true) == TypingIgnoreEcho);
        assert(typing_classify(true, true, false, true, false, false, true) == TypingIgnoreEcho);
        assert(typing_classify(true, false, false, true, false, false, false) == TypingIgnoreStatus);
        assert(typing_classify(true, false, false, false, false, false, true) == TypingIgnoreStatus);
        assert(typing_classify(true, false, false, true, false, true, true) == TypingIgnoreStatus);
        assert(typing_classify(false, false, false, true, false, false, true) == TypingIgnoreUnrelated);
        assert(typing_move(&s, ticket, TypingWaiting, TypingChecking));
        assert(typing_move(&s, ticket, TypingChecking, TypingLayer));
        assert(typing_classify(true, false, false, true, false, false, true) == TypingPeerMessage);
    }
}

static void test_typing(void) {
    TypingState s = {0};
    unsigned first = typing_begin(&s);
    assert(first == typing_begin(&s)); // nested IMChat and ChatKit hooks coalesce
    assert(typing_move(&s, first, TypingWaiting, TypingChecking));
    assert(!typing_move(&s, first, TypingWaiting, TypingChecking));
    assert(typing_move(&s, first, TypingChecking, TypingIdle));
    unsigned second = typing_begin(&s);
    assert(!typing_move(&s, first, TypingWaiting, TypingChecking));
    assert(typing_move(&s, second, TypingWaiting, TypingChecking));
    assert(typing_move(&s, second, TypingChecking, TypingLayer));
    assert(typing_move(&s, second, TypingLayer, TypingShrinking));
    assert(typing_move(&s, second, TypingShrinking, TypingIdle));
    unsigned third = typing_begin(&s);
    assert(typing_move(&s, third, TypingWaiting, TypingChecking));
    assert(typing_move(&s, third, TypingChecking, TypingCell));
    assert(!typing_move(&s, second, TypingCell, TypingShrinking));
    assert(typing_move(&s, third, TypingCell, TypingShrinking));
    assert(typing_move(&s, third, TypingShrinking, TypingIdle));
    for (unsigned i = 0; i < 1500; ++i)
        assert(typing_duration_ns(i) == 3000000000LL + 1000000LL * i);
}

static double dabs_local(double x) {
    return x < 0.0 ? -x : x;
}

static void test_typing_scroll_math(void) {
    /* Case 1: Tall conversation expands bottom inset and scrolls down cleanly */
    TypingScrollState exp1 = typing_scroll_expand(800.0, 500.0, 64.0, 44.0, 344.0, 36.0, 0.0);
    assert(dabs_local(exp1.insetBottom - 80.0) < 1e-9);
    assert(dabs_local(exp1.appliedExtra - 36.0) < 1e-9);
    assert(dabs_local(exp1.contentOffsetY - 380.0) < 1e-9);

    /* Case 2: Re-invoking expand while already applied never stacks insetBottom */
    TypingScrollState exp_dup = typing_scroll_expand(800.0, 500.0, 64.0, exp1.insetBottom, exp1.contentOffsetY, 36.0, exp1.appliedExtra);
    assert(dabs_local(exp_dup.insetBottom - 80.0) < 1e-9);
    assert(dabs_local(exp_dup.appliedExtra - 36.0) < 1e-9);
    assert(dabs_local(exp_dup.contentOffsetY - 380.0) < 1e-9);

    /* Case 3: Restore smoothly removes appliedExtra and rolls offsetY back up */
    TypingScrollState rest1 = typing_scroll_restore(800.0, 500.0, 64.0, exp1.insetBottom, exp1.contentOffsetY, exp1.appliedExtra);
    assert(dabs_local(rest1.insetBottom - 44.0) < 1e-9);
    assert(dabs_local(rest1.appliedExtra - 0.0) < 1e-9);
    assert(dabs_local(rest1.contentOffsetY - 344.0) < 1e-9);

    /* Case 4: User scrolled up before typing disappeared -> preserve scrolled-up offset */
    TypingScrollState rest_mid = typing_scroll_restore(800.0, 500.0, 64.0, 80.0, 200.0, 36.0);
    assert(dabs_local(rest_mid.insetBottom - 44.0) < 1e-9);
    assert(dabs_local(rest_mid.appliedExtra - 0.0) < 1e-9);
    assert(dabs_local(rest_mid.contentOffsetY - 200.0) < 1e-9);

    /* Case 5: Short conversation stays pinned to -insetTop during expand and restore */
    TypingScrollState exp_short = typing_scroll_expand(120.0, 500.0, 64.0, 44.0, -64.0, 36.0, 0.0);
    assert(dabs_local(exp_short.insetBottom - 80.0) < 1e-9);
    assert(dabs_local(exp_short.appliedExtra - 36.0) < 1e-9);
    assert(dabs_local(exp_short.contentOffsetY - (-64.0)) < 1e-9);
    TypingScrollState rest_short = typing_scroll_restore(120.0, 500.0, 64.0, exp_short.insetBottom, exp_short.contentOffsetY, exp_short.appliedExtra);
    assert(dabs_local(rest_short.insetBottom - 44.0) < 1e-9);
    assert(dabs_local(rest_short.appliedExtra - 0.0) < 1e-9);
    assert(dabs_local(rest_short.contentOffsetY - (-64.0)) < 1e-9);

    /* Case 6: Non-positive extraHeight and restore clamping floor */
    TypingScrollState noop = typing_scroll_expand(800.0, 500.0, 64.0, 44.0, 344.0, 0.0, 0.0);
    assert(dabs_local(noop.insetBottom - 44.0) < 1e-9);
    assert(dabs_local(noop.appliedExtra - 0.0) < 1e-9);
    assert(dabs_local(noop.contentOffsetY - 344.0) < 1e-9);

    TypingScrollState clamp_floor = typing_scroll_restore(800.0, 500.0, 64.0, 20.0, 350.0, 36.0);
    assert(dabs_local(clamp_floor.insetBottom - 0.0) < 1e-9);
    assert(dabs_local(clamp_floor.appliedExtra - 0.0) < 1e-9);
    assert(dabs_local(clamp_floor.contentOffsetY - 300.0) < 1e-9);

    /* Case 7: Non-finite / negative guards produce finite non-negative insetBottom */
    double nan_val = strtod("nan", NULL);
    double inf_val = strtod("inf", NULL);
    TypingScrollState bad_in = typing_scroll_expand(nan_val, -10.0, inf_val, -5.0, nan_val, 36.0, nan_val);
    assert(typing_finite_d(bad_in.insetBottom) && bad_in.insetBottom >= 0.0);
    assert(typing_finite_d(bad_in.contentOffsetY));
    assert(typing_finite_d(bad_in.appliedExtra) && dabs_local(bad_in.appliedExtra - 36.0) < 1e-9);
}

static void test_deepseek_and_test_accounts_and_timeouts(void) {
    /* Canonical account recognition & prefix normalization */
    assert(!strcmp(imb_config_account("deepseek@airimessage7", '-'), "deepseek@airimessage7"));
    assert(!strcmp(imb_config_account("iMessage;-;DeepSeek@AirImessage7", '-'), "deepseek@airimessage7"));
    assert(!strcmp(imb_config_account("iMessage;-;mailto:deepseek@airimessage7", '-'), "deepseek@airimessage7"));
    assert(!strcmp(imb_config_account("test@airimessage7", '-'), "test@airimessage7"));
    assert(!strcmp(imb_config_account("iMessage;-;Test@AirImessage7", '-'), "test@airimessage7"));
    assert(!strcmp(imb_config_account("iMessage;-;mailto:test@airimessage7", '-'), "test@airimessage7"));

    /* Single-chat isolation: reject group chats (+) and suffix spoofs */
    assert(imb_config_account("deepseek@airimessage7", '+') == NULL);
    assert(imb_config_account("test@airimessage7", '+') == NULL);
    assert(imb_config_account("group;+;deepseek@airimessage7", '-') == NULL);
    assert(imb_config_account("group;+;test@airimessage7", '-') == NULL);
    assert(imb_config_account("deepseek@airimessage7.evil", '-') == NULL);
    assert(imb_config_account("test@airimessage7.local", '-') == NULL);

    /* Helper predicates */
    assert(imb_is_deepseek_account("deepseek@airimessage7", '-') == true);
    assert(imb_is_deepseek_account("iMessage;-;mailto:DeepSeek@AirImessage7", '-') == true);
    assert(imb_is_deepseek_account("deepseek@airimessage7", '+') == false);
    assert(imb_is_deepseek_account("test@airimessage7", '-') == false);
    assert(imb_is_deepseek_account("config@airbanner7", '-') == false);
    assert(imb_is_deepseek_account(NULL, '-') == false);

    assert(imb_is_test_account("test@airimessage7", '-') == true);
    assert(imb_is_test_account("iMessage;-;mailto:TEST@AirImessage7", '-') == true);
    assert(imb_is_test_account("test@airimessage7", '+') == false);
    assert(imb_is_test_account("deepseek@airimessage7", '-') == false);
    assert(imb_is_test_account("config@airvoice7", '-') == false);
    assert(imb_is_test_account("", '-') == false);

    /* Outgoing interception policy for deepseek@airimessage7 and test@airimessage7 */
    assert(imb_should_intercept_outgoing_for_account(true, true, "deepseek@airimessage7", NULL, "hi") == true);
    assert(imb_should_intercept_outgoing_for_account(true, true, NULL, "iMessage;-;deepseek@airimessage7", "hi") == true);
    assert(imb_should_intercept_outgoing_for_account(true, true, "test@airimessage7", NULL, "run") == true);
    assert(imb_should_intercept_outgoing_for_account(true, true, NULL, "iMessage;-;mailto:test@airimessage7", "run") == true);
    assert(imb_should_intercept_outgoing_for_account(false, true, "deepseek@airimessage7", NULL, "hi") == false);
    assert(imb_should_intercept_outgoing_for_account(true, true, "test@airimessage7", NULL, "") == false);

    /* #225 Req 3: Attachment-aware outgoing interception (allows empty/U+FFFC text when image attached) */
    assert(imb_should_intercept_outgoing_with_attachments(true, true, "deepseek@airimessage7", NULL, "", true) == true);
    assert(imb_should_intercept_outgoing_with_attachments(true, true, "deepseek@airimessage7", NULL, NULL, true) == true);
    assert(imb_should_intercept_outgoing_with_attachments(true, true, NULL, "iMessage;-;mailto:DeepSeek@AirImessage7", "", true) == true);
    assert(imb_should_intercept_outgoing_with_attachments(true, true, "deepseek@airimessage7", NULL, "", false) == false);
    assert(imb_should_intercept_outgoing_with_attachments(false, true, "deepseek@airimessage7", NULL, "analyze", true) == false);
    assert(imb_should_intercept_outgoing_with_attachments(true, true, "friend@icloud.com", NULL, "", true) == false);
    assert(imb_should_intercept_outgoing_with_attachments(true, false, "friend@icloud.com", NULL, "", true) == true);

    /* IPC timeout policy: 65s for deepseek@airimessage7, 3s for everything else */
    assert(imb_account_ipc_timeout_sec("deepseek@airimessage7") == 65);
    assert(imb_account_ipc_timeout_sec("DeepSeek@AirImessage7") == 65);
    assert(imb_account_ipc_timeout_sec("test@airimessage7") == 3);
    assert(imb_account_ipc_timeout_sec("config@airbanner7") == 3);
    assert(imb_account_ipc_timeout_sec("config@airvoice7") == 3);
    assert(imb_account_ipc_timeout_sec("") == 3);
    assert(imb_account_ipc_timeout_sec(NULL) == 3);
}

int main(void) {
    test_typing_callback_sequence();
    test_typing();
    test_typing_scroll_math();
    test_account_activation_state_machine();
    assert(!strcmp(imb_config_account("iMessage;-;mailto:Config@AirVoice7", 45), "config@airvoice7"));
    assert(!strcmp(imb_config_account("config@airbanner7", 45), "config@airbanner7"));
    assert(!imb_config_account("config@airbanner7", 43));
    assert(!imb_config_account("group;+;config@airvoice7", 45));
    assert(!imb_config_account("config@airvoice7.other", 45));
    assert(!imb_config_account("airimessage7@air", 45));
    assert(!imb_config_account("friend@local", 45));
    test_deepseek_and_test_accounts_and_timeouts();
    test_reachability_and_outgoing_account_policy();
    test_env_and_state_file();
    printf("[PASS] test_message_core: all assertions passed.\n");
    return 0;
}

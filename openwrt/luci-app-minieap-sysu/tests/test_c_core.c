/* Unit tests for MiniEAP C core fixes:
 *  1. 64-byte password MD5 challenge response (no buffer overflow in hash_md5_pwd)
 *  2. Graceful EAPOL-Logoff frame construction and pending retry alarm cancellation
 *  3. Failure retry alarm cancelled upon EAP-Success (no 30s re-auth loop)
 */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "config.h"
#include "eap_state_machine.h"
#include "eth_frame.h"
#include "if_impl.h"
#include "logging.h"
#include "md5.h"
#include "packet_builder.h"
#include "packet_plugin.h"
#include "sched_alarm.h"

/* Stubs for network & alarm layers so tests run without CAP_NET_RAW */
static uint8_t g_sent_frames[8][FRAME_BUF_SIZE];
static size_t g_sent_lens[8];
static int g_sent_count = 0;

static int g_next_alarm_id = 1;
static int g_active_alarm_id = 0;
static int g_unscheduled_count = 0;

int schedule_alarm(int secs, void (*func)(void*), void* user) {
    (void)secs;
    (void)func;
    (void)user;
    g_active_alarm_id = g_next_alarm_id++;
    return g_active_alarm_id;
}

void unschedule_alarm(int id) {
    if (id != 0 && id == g_active_alarm_id) {
        g_active_alarm_id = 0;
        g_unscheduled_count++;
    }
}

RESULT sched_alarm_init() { return SUCCESS; }
void sched_alarm_destroy() { g_active_alarm_id = 0; }

RESULT obtain_iface_mac(const char* ifname, uint8_t* mac) {
    (void)ifname;
    static const uint8_t fake_mac[6] = {0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff};
    memcpy(mac, fake_mac, 6);
    return SUCCESS;
}

RESULT packet_plugin_prepare_frame(ETH_EAP_FRAME* frame) {
    (void)frame;
    return SUCCESS;
}
RESULT packet_plugin_on_frame_received(ETH_EAP_FRAME* frame) {
    (void)frame;
    return SUCCESS;
}
void packet_plugin_set_auth_round(int round) { (void)round; }

static RESULT fake_get_ifname(struct _if_impl* this, char* buf, int buflen) {
    (void)this;
    strncpy(buf, "eth0", (size_t)buflen);
    return SUCCESS;
}
static RESULT fake_start_capture(struct _if_impl* this) {
    (void)this;
    return SUCCESS;
}
static RESULT fake_stop_capture(struct _if_impl* this) {
    (void)this;
    return SUCCESS;
}
static RESULT fake_send_frame(struct _if_impl* this, ETH_EAP_FRAME* frame) {
    (void)this;
    assert(g_sent_count < 8);
    assert(frame->actual_len <= FRAME_BUF_SIZE);
    memcpy(g_sent_frames[g_sent_count], frame->content, frame->actual_len);
    g_sent_lens[g_sent_count] = frame->actual_len;
    g_sent_count++;
    return SUCCESS;
}
static IF_IMPL g_fake_if = {
    .get_ifname = fake_get_ifname,
    .start_capture = fake_start_capture,
    .stop_capture = fake_stop_capture,
    .send_frame = fake_send_frame,
    .name = "fake",
};
IF_IMPL* get_if_impl() { return &g_fake_if; }

static PROG_CONFIG g_test_prog_cfg = {
    .ifname = "eth0",
    .restart_on_logoff = TRUE,
    .wait_after_fail_secs = 30,
    .max_failures = 3,
    .stage_timeout = 5,
    .auth_round = 1,
};
static EAP_CONFIG g_test_eap_cfg;
PROG_CONFIG* get_program_config() { return &g_test_prog_cfg; }
EAP_CONFIG* get_eap_config() { return &g_test_eap_cfg; }

static void test_64byte_password_md5_challenge(void) {
    char pwd64[PASSWORD_MAX_LEN + 1];
    memset(pwd64, 'P', PASSWORD_MAX_LEN);
    pwd64[PASSWORD_MAX_LEN] = '\0';

    uint8_t seed[MD5_CHALLENGE_DIGEST_SIZE];
    for (int i = 0; i < MD5_CHALLENGE_DIGEST_SIZE; ++i) {
        seed[i] = (uint8_t)(0x10 + i);
    }

    uint8_t expected_input[1 + PASSWORD_MAX_LEN + MD5_CHALLENGE_DIGEST_SIZE];
    expected_input[0] = 0x42;
    memcpy(expected_input + 1, pwd64, PASSWORD_MAX_LEN);
    memcpy(expected_input + 1 + PASSWORD_MAX_LEN, seed, MD5_CHALLENGE_DIGEST_SIZE);
    uint8_t expected_digest[16];
    memcpy(expected_digest, ComputeHash(expected_input, sizeof(expected_input)), 16);

    g_test_eap_cfg.username = "netid01";
    g_test_eap_cfg.password = pwd64;

    PACKET_BUILDER* b = packet_builder_get();
    assert(b != NULL);
    static const uint8_t dst[6] = {0x01, 0x80, 0xc2, 0x00, 0x00, 0x03};
    static const uint8_t src[6] = {0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff};
    static const uint8_t proto[2] = {0x88, 0x8e};
    b->set_eth_field(b, FIELD_DST_MAC, dst);
    b->set_eth_field(b, FIELD_SRC_MAC, src);
    b->set_eth_field(b, FIELD_ETH_PROTO, proto);
    b->set_eap_fields(b, EAP_PACKET, EAP_RESPONSE, MD5_CHALLENGE, 0x42, &g_test_eap_cfg);
    b->set_eap_md5_seed(b, seed, MD5_CHALLENGE_DIGEST_SIZE);

    uint8_t buf[FRAME_BUF_SIZE] = {0};
    int len = b->build_packet(b, buf);
    int expected_len = (int)(sizeof(FRAME_HEADER) + 1 + 16 + strlen("netid01"));
    assert(len == expected_len);
    assert(buf[sizeof(FRAME_HEADER)] == 16);
    assert(memcmp(buf + sizeof(FRAME_HEADER) + 1, expected_digest, 16) == 0);
    assert(memcmp(buf + sizeof(FRAME_HEADER) + 1 + 16, "netid01", 7) == 0);
    packet_builder_destroy();
}

static void test_logoff_and_retry_cancel(void) {
    static const uint8_t pae_mac[6] = {0x01, 0x80, 0xc2, 0x00, 0x00, 0x03};
    static const uint8_t srv_mac[6] = {0x00, 0x11, 0x22, 0x33, 0x44, 0x55};
    static const uint8_t local_mac[6] = {0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff};

    g_sent_count = 0;
    g_active_alarm_id = 0;
    g_unscheduled_count = 0;
    g_test_eap_cfg.username = "netid01";
    g_test_eap_cfg.password = "secret123";

    assert(eap_state_machine_init() == SUCCESS);
    assert(switch_to_state(EAP_STATE_START_SENT, NULL) == SUCCESS);
    assert(g_sent_count == 1);

    /* Simulate a failure queuing a retry alarm, then server Request-Identity updating server_mac */
    uint8_t fail_buf[sizeof(FRAME_HEADER)] = {0};
    ETH_EAP_FRAME fail_frame = {.actual_len = sizeof(fail_buf), .buffer_len = sizeof(fail_buf), .content = fail_buf};
    memcpy(fail_frame.header->eth_hdr.src_mac, srv_mac, 6);
    fail_frame.header->eapol_hdr.ver[0] = 1;
    fail_frame.header->eapol_hdr.type[0] = EAP_PACKET;
    fail_frame.header->eap_hdr.code[0] = EAP_FAILURE;
    eap_state_machine_recv_handler(&fail_frame);
    assert(g_active_alarm_id != 0);

    /* Now server-initiated Identity + Success should cancel the pending retry alarm */
    uint8_t id_buf[sizeof(FRAME_HEADER)] = {0};
    ETH_EAP_FRAME id_frame = {.actual_len = sizeof(id_buf), .buffer_len = sizeof(id_buf), .content = id_buf};
    memcpy(id_frame.header->eth_hdr.src_mac, srv_mac, 6);
    id_frame.header->eapol_hdr.ver[0] = 1;
    id_frame.header->eapol_hdr.type[0] = EAP_PACKET;
    id_frame.header->eap_hdr.code[0] = EAP_REQUEST;
    id_frame.header->eap_hdr.id[0] = 7;
    id_frame.header->eap_hdr.type[0] = IDENTITY;
    eap_state_machine_recv_handler(&id_frame);
    assert(g_sent_count == 2);

    uint8_t succ_buf[sizeof(FRAME_HEADER)] = {0};
    ETH_EAP_FRAME succ_frame = {.actual_len = sizeof(succ_buf), .buffer_len = sizeof(succ_buf), .content = succ_buf};
    memcpy(succ_frame.header->eth_hdr.src_mac, srv_mac, 6);
    succ_frame.header->eapol_hdr.ver[0] = 1;
    succ_frame.header->eapol_hdr.type[0] = EAP_PACKET;
    succ_frame.header->eap_hdr.code[0] = EAP_SUCCESS;
    eap_state_machine_recv_handler(&succ_frame);
    assert(g_active_alarm_id == 0);
    assert(g_unscheduled_count == 1);

    /* Simulate server-initiated keepalive updating server_mac, then graceful logoff */
    eap_state_machine_recv_handler(&id_frame);
    assert(g_sent_count == 3);

    assert(eap_state_machine_logoff() == SUCCESS);
    assert(g_sent_count == 4);
    assert(g_sent_lens[3] == sizeof(ETHERNET_HEADER) + sizeof(EAPOL_HEADER));
    assert(memcmp(g_sent_frames[3], pae_mac, 6) == 0);
    assert(memcmp(g_sent_frames[3] + 6, local_mac, 6) == 0);
    assert(g_sent_frames[3][12] == 0x88 && g_sent_frames[3][13] == 0x8e);
    assert(g_sent_frames[3][14] == 1); /* EAPOL version 1 */
    assert(g_sent_frames[3][15] == EAPOL_LOGOFF); /* Type = 2 (Logoff) */
    assert(g_sent_frames[3][16] == 0 && g_sent_frames[3][17] == 0); /* Body len = 0 */

    eap_state_machine_destroy();
}

int main(void) {
    set_log_destination(LOG_TO_CONSOLE);
    start_log();
    test_64byte_password_md5_challenge();
    test_logoff_and_retry_cancel();
    puts("PASS: C core 64-byte password MD5 challenge, retry-alarm cancel, and EAPOL-Logoff frame.");
    return 0;
}

#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>

#include "share_listen_address.h"
#include "steam_controller_allowlist.h"
#include "usbip_wire.h"

static int failures = 0;

#define CHECK(condition)                                                                   \
    do {                                                                                   \
        if (!(condition)) {                                                                \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition);           \
            failures++;                                                                    \
        }                                                                                  \
    } while (0)

static void fill_test_device(usbip_device_info *device)
{
    memset(device, 0, sizeof(*device));
    snprintf(device->path, sizeof(device->path), "/sys/devices/padlink/1-1");
    snprintf(device->busid, sizeof(device->busid), "1-1");
    device->busnum = 1;
    device->devnum = 2;
    device->speed = USBIP_SPEED_HIGH;
    device->vendor_id = 0x28de;
    device->product_id = 0x1102;
    device->bcd_device = 0x0110;
    device->device_class = 0;
    device->device_subclass = 0;
    device->device_protocol = 0;
    device->configuration_value = 1;
    device->num_configurations = 1;
    device->num_interfaces = 3;
    device->interfaces[0].interface_class = 3;
    device->interfaces[0].interface_subclass = 0;
    device->interfaces[0].interface_protocol = 0;
    device->interfaces[1].interface_class = 3;
    device->interfaces[1].interface_subclass = 1;
    device->interfaces[1].interface_protocol = 2;
    device->interfaces[2].interface_class = 255;
    device->interfaces[2].interface_subclass = 0;
    device->interfaces[2].interface_protocol = 1;
}

static void test_allowlist(void)
{
    CHECK(steam_controller_is_allowed(0x28de, 0x1102) == 1);
    CHECK(steam_controller_is_allowed(0x28de, 0x1142) == 1);
    CHECK(steam_controller_is_allowed(0x28de, 0x1304) == 1);
    CHECK(strcmp(steam_controller_kind(0x28de, 0x1102), "wired") == 0);
    CHECK(strcmp(steam_controller_kind(0x28de, 0x1142), "wireless receiver") == 0);
    CHECK(strcmp(steam_controller_kind(0x28de, 0x1304), "puck") == 0);
    CHECK(steam_controller_is_allowed(0x28de, 0x1302) == 0);
    CHECK(steam_controller_is_allowed(0x28de, 0x1305) == 0);
    CHECK(steam_controller_is_allowed(0x045e, 0x1304) == 0);
    CHECK(steam_controller_is_allowed(0x28de, 0x1205) == 0);
    CHECK(steam_controller_is_allowed(0x28de, 0x1143) == 0);
    CHECK(steam_controller_is_allowed(0x045e, 0x1102) == 0);
    CHECK(steam_controller_kind(0x28de, 0x1302) == NULL);
    CHECK(steam_controller_kind(0x045e, 0x1102) == NULL);
}

static void test_device_encoding(void)
{
    usbip_device_info device;
    fill_test_device(&device);
    uint8_t buffer[512];
    memset(buffer, 0xaa, sizeof(buffer));

    size_t length = usbip_encode_device(&device, 1, buffer, sizeof(buffer));
    CHECK(length == USBIP_DEVICE_FIXED_SIZE + 3 * USBIP_INTERFACE_SIZE);
    CHECK(strcmp((const char *)buffer, "/sys/devices/padlink/1-1") == 0);
    CHECK(buffer[255] == 0);
    CHECK(strcmp((const char *)buffer + 256, "1-1") == 0);
    CHECK(buffer[287] == 0);
    CHECK(usbip_get_u32(buffer + 288) == 1);
    CHECK(usbip_get_u32(buffer + 292) == 2);
    CHECK(usbip_get_u32(buffer + 296) == USBIP_SPEED_HIGH);
    CHECK(usbip_get_u16(buffer + 300) == 0x28de);
    CHECK(usbip_get_u16(buffer + 302) == 0x1102);
    CHECK(usbip_get_u16(buffer + 304) == 0x0110);
    CHECK(buffer[306] == 0);
    CHECK(buffer[309] == 1);
    CHECK(buffer[310] == 1);
    CHECK(buffer[311] == 3);
    CHECK(buffer[312] == 3);
    CHECK(buffer[313] == 0);
    CHECK(buffer[314] == 0);
    CHECK(buffer[315] == 0);
    CHECK(buffer[316] == 3);
    CHECK(buffer[317] == 1);
    CHECK(buffer[318] == 2);
    CHECK(buffer[319] == 0);
    CHECK(buffer[320] == 255);
    CHECK(buffer[321] == 0);
    CHECK(buffer[322] == 1);
    CHECK(buffer[323] == 0);

    length = usbip_encode_device(&device, 0, buffer, sizeof(buffer));
    CHECK(length == USBIP_DEVICE_FIXED_SIZE);
    CHECK(strcmp((const char *)buffer + 256, "1-1") == 0);
    CHECK(buffer[311] == 3);
    CHECK(usbip_encode_device(&device, 1, buffer, USBIP_DEVICE_FIXED_SIZE) == 0);

    device.num_interfaces = USBIP_MAX_INTERFACES + 5;
    length = usbip_encode_device(&device, 1, buffer, sizeof(buffer));
    CHECK(length == USBIP_DEVICE_FIXED_SIZE + USBIP_MAX_INTERFACES * USBIP_INTERFACE_SIZE);
    CHECK(buffer[311] == USBIP_MAX_INTERFACES);
}

static void test_info_and_handshake_replies(void)
{
    uint8_t buffer[512];
    size_t length = usbip_encode_info_reply("Desk Mac", buffer, sizeof(buffer));
    CHECK(length == 18);
    CHECK(buffer[0] == 0x01 && buffer[1] == 0x11 && buffer[2] == 0x0f && buffer[3] == 0x01);
    CHECK(usbip_get_u32(buffer + 4) == 0);
    CHECK(usbip_get_u16(buffer + 8) == 8);
    CHECK(memcmp(buffer + 10, "Desk Mac", 8) == 0);

    char long_name[251];
    memset(long_name, 'a', sizeof(long_name) - 1);
    long_name[sizeof(long_name) - 1] = '\0';
    length = usbip_encode_info_reply(long_name, buffer, sizeof(buffer));
    CHECK(length == 10 + USBIP_INFO_NAME_LIMIT);
    CHECK(usbip_get_u16(buffer + 8) == USBIP_INFO_NAME_LIMIT);

    usbip_device_info device;
    fill_test_device(&device);
    length = usbip_encode_devlist_reply(&device, 1, buffer, sizeof(buffer));
    CHECK(length == 12 + USBIP_DEVICE_FIXED_SIZE + 3 * USBIP_INTERFACE_SIZE);
    CHECK(buffer[0] == 0x01 && buffer[1] == 0x11 && buffer[2] == 0x00 && buffer[3] == 0x05);
    CHECK(usbip_get_u32(buffer + 4) == 0);
    CHECK(usbip_get_u32(buffer + 8) == 1);
    CHECK(strcmp((const char *)buffer + 12 + 256, "1-1") == 0);
    CHECK(usbip_get_u16(buffer + 12 + 300) == 0x28de);
    CHECK(buffer[12 + 311] == 3);

    length = usbip_encode_devlist_reply(&device, 0, buffer, sizeof(buffer));
    CHECK(length == 12);
    CHECK(usbip_get_u32(buffer + 8) == 0);

    length = usbip_encode_import_reply(0, &device, buffer, sizeof(buffer));
    CHECK(length == 8);
    CHECK(buffer[2] == 0x00 && buffer[3] == 0x03);
    CHECK(usbip_get_u32(buffer + 4) == 1);

    length = usbip_encode_import_reply(1, &device, buffer, sizeof(buffer));
    CHECK(length == 8 + USBIP_DEVICE_FIXED_SIZE);
    CHECK(buffer[2] == 0x00 && buffer[3] == 0x03);
    CHECK(usbip_get_u32(buffer + 4) == 0);
    CHECK(strcmp((const char *)buffer + 8 + 256, "1-1") == 0);
    CHECK(usbip_get_u16(buffer + 8 + 302) == 0x1102);
}

static void test_ret_and_command_encoding(void)
{
    uint8_t reply[USBIP_HEADER_SIZE];
    size_t length = usbip_encode_ret_submit(0x01020304, -32, 5, 0, reply);
    CHECK(length == USBIP_HEADER_SIZE);
    CHECK(usbip_get_u32(reply) == USBIP_RET_SUBMIT);
    CHECK(usbip_get_u32(reply + 4) == 0x01020304);
    CHECK(usbip_get_u32(reply + 8) == 0);
    CHECK(usbip_get_u32(reply + 12) == 0);
    CHECK(usbip_get_u32(reply + 16) == 0);
    CHECK((int32_t)usbip_get_u32(reply + 20) == -32);
    CHECK(usbip_get_u32(reply + 24) == 5);
    CHECK(usbip_get_u32(reply + 28) == 0);
    CHECK(usbip_get_u32(reply + 32) == 0);
    CHECK(usbip_get_u32(reply + 36) == 0);
    for (int i = 40; i < 48; i++) {
        CHECK(reply[i] == 0);
    }

    length = usbip_encode_ret_unlink(0x11223344, -104, reply);
    CHECK(length == USBIP_HEADER_SIZE);
    CHECK(usbip_get_u32(reply) == USBIP_RET_UNLINK);
    CHECK(usbip_get_u32(reply + 4) == 0x11223344);
    CHECK(usbip_get_u32(reply + 8) == 0);
    CHECK(usbip_get_u32(reply + 12) == 0);
    CHECK(usbip_get_u32(reply + 16) == 0);
    CHECK((int32_t)usbip_get_u32(reply + 20) == -104);
    for (int i = 24; i < 48; i++) {
        CHECK(reply[i] == 0);
    }

    uint8_t raw[USBIP_HEADER_SIZE];
    memset(raw, 0, sizeof(raw));
    usbip_put_u32(raw, USBIP_CMD_SUBMIT);
    usbip_put_u32(raw + 4, 42);
    usbip_put_u32(raw + 8, 7);
    usbip_put_u32(raw + 12, USBIP_DIR_IN);
    usbip_put_u32(raw + 16, 2);
    usbip_put_u32(raw + 20, 0x1000);
    usbip_put_u32(raw + 24, 8);
    usbip_put_u32(raw + 28, 1);
    usbip_put_u32(raw + 32, 0xffffffff);
    usbip_put_u32(raw + 36, 16);
    uint8_t setup[8] = {0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00};
    memcpy(raw + 40, setup, 8);
    usbip_command command;
    CHECK(usbip_decode_command(raw, &command) == 0);
    CHECK(command.command == USBIP_CMD_SUBMIT);
    CHECK(command.seqnum == 42);
    CHECK(command.devid == 7);
    CHECK(command.direction == USBIP_DIR_IN);
    CHECK(command.endpoint == 2);
    CHECK(command.transfer_flags == 0x1000);
    CHECK(command.buffer_length == 8);
    CHECK(command.start_frame == 1);
    CHECK(command.num_packets == -1);
    CHECK(command.interval == 16);
    CHECK(memcmp(command.setup, setup, 8) == 0);

    memset(raw, 0, sizeof(raw));
    usbip_put_u32(raw, USBIP_CMD_UNLINK);
    usbip_put_u32(raw + 4, 99);
    usbip_put_u32(raw + 20, 42);
    CHECK(usbip_decode_command(raw, &command) == 0);
    CHECK(command.command == USBIP_CMD_UNLINK);
    CHECK(command.seqnum == 99);
    CHECK(command.unlink_seqnum == 42);

    memset(raw, 0, sizeof(raw));
    usbip_put_u32(raw, 9);
    CHECK(usbip_decode_command(raw, &command) == -1);

    uint16_t version = 0;
    uint16_t code = 0;
    uint32_t status = 0;
    uint8_t preamble[8] = {0x01, 0x11, 0x80, 0x05, 0, 0, 0, 0};
    usbip_decode_request_header(preamble, &version, &code, &status);
    CHECK(version == USBIP_VERSION);
    CHECK(code == USBIP_OP_REQ_DEVLIST);
    CHECK(status == 0);
}

static void test_listen_address_rules(void)
{
    struct in_addr address;
    char reason[256];
    CHECK(share_listen_address_check("127.0.0.1", &address, reason, sizeof(reason)) == 1);
    CHECK(ntohl(address.s_addr) == 0x7f000001u);

    CHECK(share_listen_address_check("0.0.0.0", &address, reason, sizeof(reason)) == 0);
    CHECK(strstr(reason, "wildcard") != NULL);
    CHECK(share_listen_address_check("8.8.8.8", &address, reason, sizeof(reason)) == 0);
    CHECK(strstr(reason, "loopback") != NULL);
    CHECK(share_listen_address_check("224.0.0.1", &address, reason, sizeof(reason)) == 0);
    CHECK(share_listen_address_check("192.0.2.1", &address, reason, sizeof(reason)) == 0);
    CHECK(share_listen_address_check("::", &address, reason, sizeof(reason)) == 0);
    CHECK(strstr(reason, "IPv4") != NULL);
    CHECK(share_listen_address_check("localhost", &address, reason, sizeof(reason)) == 0);
    CHECK(share_listen_address_check("127.0.0.2", &address, reason, sizeof(reason)) == 0);
    CHECK(strstr(reason, "not assigned") != NULL);
}

static int peer_text_allowed(const char *text)
{
    struct sockaddr_in peer;
    memset(&peer, 0, sizeof(peer));
    peer.sin_family = AF_INET;
    if (inet_pton(AF_INET, text, &peer.sin_addr) != 1) {
        return -1;
    }
    return share_peer_address_allowed((const struct sockaddr *)(const void *)&peer,
                                      (socklen_t)sizeof(peer));
}

static void test_peer_address_classification(void)
{
    static const char *const allowed[] = {
        "127.0.0.1", "127.255.255.254", "10.0.0.0", "10.255.255.255",
        "172.16.0.0", "172.31.255.255", "192.168.0.0", "192.168.255.255",
        "169.254.0.0", "169.254.255.255", "100.64.0.0", "100.127.255.255",
    };
    static const char *const rejected[] = {
        "0.0.0.0", "0.0.0.1", "1.1.1.1", "8.8.8.8", "192.0.2.1", "198.18.0.1",
        "203.0.113.1", "100.63.255.255", "100.128.0.0", "172.15.255.255",
        "172.32.0.0", "192.167.255.255", "192.169.0.0", "169.253.255.255",
        "169.255.0.0", "224.0.0.1", "239.255.255.255", "240.0.0.1",
        "255.255.255.255",
    };
    for (size_t i = 0; i < sizeof(allowed) / sizeof(allowed[0]); i++) {
        CHECK(peer_text_allowed(allowed[i]) == 1);
    }
    for (size_t i = 0; i < sizeof(rejected) / sizeof(rejected[0]); i++) {
        CHECK(peer_text_allowed(rejected[i]) == 0);
    }

    struct sockaddr_in6 peer6;
    memset(&peer6, 0, sizeof(peer6));
    peer6.sin6_family = AF_INET6;
    CHECK(inet_pton(AF_INET6, "::1", &peer6.sin6_addr) == 1);
    CHECK(share_peer_address_allowed((const struct sockaddr *)(const void *)&peer6,
                                     (socklen_t)sizeof(peer6)) == 0);

    struct sockaddr_in peer;
    memset(&peer, 0, sizeof(peer));
    peer.sin_family = AF_INET;
    CHECK(inet_pton(AF_INET, "127.0.0.1", &peer.sin_addr) == 1);
    CHECK(share_peer_address_allowed(NULL, 0) == 0);
    CHECK(share_peer_address_allowed((const struct sockaddr *)(const void *)&peer,
                                     (socklen_t)(sizeof(peer) - 1)) == 0);
}

int main(void)
{
    test_allowlist();
    test_device_encoding();
    test_info_and_handshake_replies();
    test_ret_and_command_encoding();
    test_listen_address_rules();
    test_peer_address_classification();
    if (failures != 0) {
        fprintf(stderr, "test_wire: %d check(s) failed\n", failures);
        return 1;
    }
    puts("test_wire: ok");
    return 0;
}

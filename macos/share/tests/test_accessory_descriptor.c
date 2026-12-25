#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "padlink_accessory_descriptor.h"
#include "steam_controller_allowlist.h"

static int failures = 0;

#define CHECK(condition)                                                                   \
    do {                                                                                   \
        if (!(condition)) {                                                                \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition);           \
            failures++;                                                                    \
        }                                                                                  \
    } while (0)

typedef struct {
    uint8_t address;
    uint8_t attributes;
    uint16_t max_packet;
} test_endpoint;

typedef struct {
    uint8_t number;
    uint8_t interface_class;
    test_endpoint endpoints[4];
    int endpoint_count;
} test_interface;

static size_t build_device_descriptor(uint8_t out[18], uint16_t vendor_id, uint16_t product_id,
                                      uint16_t bcd_device)
{
    memset(out, 0, 18);
    out[0] = 18;
    out[1] = 0x01;
    out[2] = 0x00;
    out[3] = 0x02;
    out[7] = 64;
    out[8] = (uint8_t)(vendor_id & 0xff);
    out[9] = (uint8_t)(vendor_id >> 8);
    out[10] = (uint8_t)(product_id & 0xff);
    out[11] = (uint8_t)(product_id >> 8);
    out[12] = (uint8_t)(bcd_device & 0xff);
    out[13] = (uint8_t)(bcd_device >> 8);
    out[14] = 1;
    out[17] = 1;
    return 18;
}

static size_t build_configuration_descriptor(uint8_t *out, size_t capacity,
                                             const test_interface *interfaces, int count,
                                             uint8_t configuration_value)
{
    memset(out, 0, capacity);
    size_t offset = 9;
    int total_interfaces = 0;
    for (int i = 0; i < count; i++) {
        out[offset] = 9;
        out[offset + 1] = 0x04;
        out[offset + 2] = interfaces[i].number;
        out[offset + 3] = 0;
        out[offset + 4] = (uint8_t)interfaces[i].endpoint_count;
        out[offset + 5] = interfaces[i].interface_class;
        out[offset + 6] = 0;
        out[offset + 7] = 0;
        out[offset + 8] = 0;
        offset += 9;
        total_interfaces++;
        for (int e = 0; e < interfaces[i].endpoint_count; e++) {
            out[offset] = 7;
            out[offset + 1] = 0x05;
            out[offset + 2] = interfaces[i].endpoints[e].address;
            out[offset + 3] = interfaces[i].endpoints[e].attributes;
            out[offset + 4] = (uint8_t)(interfaces[i].endpoints[e].max_packet & 0xff);
            out[offset + 5] = (uint8_t)(interfaces[i].endpoints[e].max_packet >> 8);
            out[offset + 6] = 0;
            offset += 7;
        }
        /* Include an alternate setting that must be ignored. */
        out[offset] = 9;
        out[offset + 1] = 0x04;
        out[offset + 2] = interfaces[i].number;
        out[offset + 3] = 1;
        out[offset + 4] = 1;
        out[offset + 5] = interfaces[i].interface_class;
        offset += 9;
        out[offset] = 7;
        out[offset + 1] = 0x05;
        out[offset + 2] = 0x89;
        out[offset + 3] = 0x03;
        out[offset + 4] = 0x40;
        out[offset + 5] = 0x00;
        offset += 7;
        total_interfaces++;
    }
    out[0] = 9;
    out[1] = 0x02;
    out[2] = (uint8_t)(offset & 0xff);
    out[3] = (uint8_t)(offset >> 8);
    out[4] = (uint8_t)total_interfaces;
    out[5] = configuration_value;
    out[6] = 0;
    out[7] = 0x80;
    out[8] = 50;
    return offset;
}

static void test_parses_puck_descriptors(void)
{
    uint8_t device[18];
    uint8_t config[512];
    build_device_descriptor(device, 0x28de, 0x1304, 0x0110);

    test_interface interfaces[7];
    memset(interfaces, 0, sizeof(interfaces));
    for (int i = 0; i < 7; i++) {
        interfaces[i].number = (uint8_t)i;
        interfaces[i].interface_class = i == 0 ? 0x02 : 0x03;
    }
    interfaces[0].endpoints[0] = (test_endpoint){0x81, 0x03, 64};
    interfaces[0].endpoints[1] = (test_endpoint){0x01, 0x03, 64};
    interfaces[0].endpoint_count = 2;
    interfaces[1].endpoints[0] = (test_endpoint){0x82, 0x03, 512};
    interfaces[1].endpoints[1] = (test_endpoint){0x02, 0x03, 512};
    interfaces[1].endpoint_count = 2;
    interfaces[2].endpoints[0] = (test_endpoint){0x83, 0x02, 512};
    interfaces[2].endpoint_count = 1;
    interfaces[3].endpoints[0] = (test_endpoint){0x84, 0x01, 512};
    interfaces[3].endpoint_count = 1;
    interfaces[4].endpoints[0] = (test_endpoint){0x85, 0x03, 64};
    interfaces[4].endpoint_count = 1;
    interfaces[5].endpoints[0] = (test_endpoint){0x86, 0x03, 64};
    interfaces[5].endpoints[1] = (test_endpoint){0x03, 0x03, 64};
    interfaces[5].endpoint_count = 2;
    interfaces[6].endpoints[0] = (test_endpoint){0x87, 0x03, 64};
    interfaces[6].endpoints[1] = (test_endpoint){0x04, 0x03, 64};
    interfaces[6].endpoint_count = 2;
    size_t config_length = build_configuration_descriptor(config, sizeof(config), interfaces, 7, 1);

    padlink_accessory_snapshot snapshot;
    char error[256] = {0};
    CHECK(padlink_accessory_snapshot_parse(device, 18, config, config_length, 4294967295ULL,
                                           &snapshot, error, sizeof(error)) == 0);
    CHECK(strcmp(error, "") == 0);
    CHECK(strcmp(snapshot.info.busid, "0-4294967295") == 0);
    CHECK(strlen(snapshot.info.busid) < USBIP_BUSID_SIZE);
    CHECK(strcmp(snapshot.info.path, "/sys/devices/padlink/0-4294967295") == 0);
    CHECK(snapshot.info.vendor_id == 0x28de);
    CHECK(snapshot.info.product_id == 0x1304);
    CHECK(snapshot.info.bcd_device == 0x0110);
    CHECK(snapshot.info.configuration_value == 1);
    CHECK(snapshot.configuration_value == 1);
    CHECK(snapshot.configured == 1);
    CHECK(snapshot.info.num_interfaces == 7);
    CHECK(snapshot.interface_count == 7);
    CHECK(snapshot.info.interfaces[0].interface_class == 0x02);
    CHECK(snapshot.info.interfaces[1].interface_class == 0x03);
    CHECK(snapshot.info.speed == USBIP_SPEED_HIGH);
    CHECK(snapshot.endpoint_count == 11);
    CHECK(snapshot.endpoints[0].address == 0x81);
    CHECK(snapshot.endpoints[0].kind == USB_TRANSFER_INTERRUPT);
    CHECK(snapshot.endpoints[4].address == 0x83);
    CHECK(snapshot.endpoints[4].kind == USB_TRANSFER_BULK);
    CHECK(snapshot.endpoints[5].address == 0x84);
    CHECK(snapshot.endpoints[5].kind == USB_TRANSFER_ISOCHRONOUS);
}

static void test_unconfigured_and_speed_fallback(void)
{
    uint8_t device[18];
    build_device_descriptor(device, 0x28de, 0x1102, 0x0110);
    padlink_accessory_snapshot snapshot;
    char error[256] = {0};
    CHECK(padlink_accessory_snapshot_parse(device, 18, NULL, 0, 77, &snapshot, error,
                                           sizeof(error)) == 0);
    CHECK(snapshot.configured == 0);
    CHECK(snapshot.interface_count == 0);
    CHECK(snapshot.endpoint_count == 0);
    CHECK(strcmp(snapshot.info.busid, "0-77") == 0);
    CHECK(snapshot.info.speed == USBIP_SPEED_FULL);
    CHECK(snapshot.info.vendor_id == 0x28de);
    CHECK(snapshot.info.product_id == 0x1102);

    uint8_t config[64];
    test_interface receiver = {.number = 0, .interface_class = 0x03, .endpoints = {{0x81, 0x03, 64}}, .endpoint_count = 1};
    size_t length = build_configuration_descriptor(config, sizeof(config), &receiver, 1, 1);
    build_device_descriptor(device, 0x28de, 0x1142, 0x0110);
    CHECK(padlink_accessory_snapshot_parse(device, 18, config, length, 78, &snapshot, error,
                                           sizeof(error)) == 0);
    CHECK(snapshot.configured == 1);
    CHECK(snapshot.interface_count == 1);
    CHECK(snapshot.info.product_id == 0x1142);
    CHECK(snapshot.endpoint_count == 1);
    CHECK(snapshot.info.speed == USBIP_SPEED_FULL);
}

static void test_rejects_non_allowlisted_and_malformed(void)
{
    uint8_t device[18];
    uint8_t config[64];
    padlink_accessory_snapshot snapshot;
    char error[256] = {0};

    build_device_descriptor(device, 0x0f0d, 0x00c1, 0x0100);
    CHECK(padlink_accessory_snapshot_parse(device, 18, NULL, 0, 1, &snapshot, error,
                                           sizeof(error)) == -22);
    CHECK(strstr(error, "not an allowlisted") != NULL);

    build_device_descriptor(device, 0x28de, 0x1304, 0x0110);
    CHECK(padlink_accessory_snapshot_parse(device, 10, NULL, 0, 1, &snapshot, error,
                                           sizeof(error)) == -22);
    CHECK(strstr(error, "malformed") != NULL);

    memset(config, 0, sizeof(config));
    config[0] = 9;
    config[1] = 0x02;
    config[2] = 9;
    config[3] = 0;
    config[4] = 1;
    error[0] = '\0';
    CHECK(padlink_accessory_snapshot_parse(device, 18, config, 4, 1, &snapshot, error,
                                           sizeof(error)) == -22);
    CHECK(error[0] != '\0');

    uint8_t malformed_config[16];
    memset(malformed_config, 0, sizeof(malformed_config));
    malformed_config[0] = 9;
    malformed_config[1] = 0x02;
    malformed_config[2] = 16;
    malformed_config[3] = 0;
    malformed_config[4] = 1;
    malformed_config[5] = 1;
    malformed_config[9] = 20; /* claims to extend beyond total length */
    malformed_config[10] = 0x04;
    CHECK(padlink_accessory_snapshot_parse(device, 18, malformed_config, sizeof(malformed_config),
                                           1, &snapshot, error, sizeof(error)) == -22);
}

static void test_busid_is_deterministic_and_bounded(void)
{
    char busid[USBIP_BUSID_SIZE];
    CHECK(padlink_accessory_busid(0, busid) == 0);
    CHECK(strcmp(busid, "0-0") == 0);
    CHECK(padlink_accessory_busid(18446744073709551615ULL, busid) == 0);
    CHECK(strlen(busid) <= 31);
    CHECK(padlink_accessory_busid(4096, busid) == 0);
    CHECK(strcmp(busid, "0-4096") == 0);
}

int main(void)
{
    test_parses_puck_descriptors();
    test_unconfigured_and_speed_fallback();
    test_rejects_non_allowlisted_and_malformed();
    test_busid_is_deterministic_and_bounded();
    if (failures > 0) {
        fprintf(stderr, "test_accessory_descriptor: %d failure(s)\n", failures);
        return 1;
    }
    printf("test_accessory_descriptor: ok\n");
    return 0;
}

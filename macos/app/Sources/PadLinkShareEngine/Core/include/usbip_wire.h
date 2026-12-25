#ifndef PADLINK_USBIP_WIRE_H
#define PADLINK_USBIP_WIRE_H

#include <stddef.h>
#include <stdint.h>

/* USB/IP wire protocol constants and serializers (all fields big-endian). */
#define USBIP_VERSION 0x0111
#define USBIP_DEFAULT_PORT 3240

#define USBIP_OP_REQ_DEVLIST 0x8005
#define USBIP_OP_REP_DEVLIST 0x0005
#define USBIP_OP_REQ_IMPORT 0x8003
#define USBIP_OP_REP_IMPORT 0x0003

/* PadLink extension, kept byte-compatible with Android UsbIp.kt and Windows Discovery.cs. */
#define USBIP_OP_REQ_INFO 0x8F01
#define USBIP_OP_REP_INFO 0x0F01

#define USBIP_CMD_SUBMIT 1
#define USBIP_CMD_UNLINK 2
#define USBIP_RET_SUBMIT 3
#define USBIP_RET_UNLINK 4

#define USBIP_DIR_OUT 0
#define USBIP_DIR_IN 1

#define USBIP_SPEED_LOW 1
#define USBIP_SPEED_FULL 2
#define USBIP_SPEED_HIGH 3
#define USBIP_SPEED_SUPER 5
#define USBIP_SPEED_SUPER_PLUS 6

#define USBIP_HEADER_SIZE 48
#define USBIP_DEVICE_FIXED_SIZE 312
#define USBIP_INTERFACE_SIZE 4
#define USBIP_BUSID_SIZE 32
#define USBIP_INFO_NAME_LIMIT 200
#define USBIP_MAX_INTERFACES 16
#define USBIP_MAX_TRANSFER_BYTES (64u * 1024u)

typedef struct {
    uint8_t interface_class;
    uint8_t interface_subclass;
    uint8_t interface_protocol;
} usbip_interface_info;

typedef struct {
    char path[256];
    char busid[USBIP_BUSID_SIZE];
    uint32_t busnum;
    uint32_t devnum;
    uint32_t speed;
    uint16_t vendor_id;
    uint16_t product_id;
    uint16_t bcd_device;
    uint8_t device_class;
    uint8_t device_subclass;
    uint8_t device_protocol;
    uint8_t configuration_value;
    uint8_t num_configurations;
    uint8_t num_interfaces;
    usbip_interface_info interfaces[USBIP_MAX_INTERFACES];
} usbip_device_info;

typedef struct {
    uint32_t command;
    uint32_t seqnum;
    uint32_t devid;
    uint32_t direction;
    uint32_t endpoint;
    uint32_t transfer_flags;
    uint32_t buffer_length;
    uint32_t start_frame;
    int32_t num_packets;
    uint32_t interval;
    uint8_t setup[8];
    uint32_t unlink_seqnum;
} usbip_command;

void usbip_put_u16(uint8_t *out, uint16_t value);
void usbip_put_u32(uint8_t *out, uint32_t value);
uint16_t usbip_get_u16(const uint8_t *in);
uint32_t usbip_get_u32(const uint8_t *in);

/* Decodes the 8-byte request preamble common to DEVLIST, IMPORT and INFO. */
void usbip_decode_request_header(const uint8_t raw[8], uint16_t *version, uint16_t *code,
                                 uint32_t *status);

/* Decodes a 48-byte command header. Returns 0 for SUBMIT/UNLINK, -1 for anything else. */
int usbip_decode_command(const uint8_t raw[USBIP_HEADER_SIZE], usbip_command *command);

/* Serializers write into caller buffers and return bytes written, or 0 if capacity is short. */
size_t usbip_encode_device(const usbip_device_info *device, int with_interfaces, uint8_t *out,
                           size_t out_cap);
size_t usbip_encode_devlist_reply(const usbip_device_info *device, int present, uint8_t *out,
                                  size_t out_cap);
size_t usbip_encode_import_reply(int accepted, const usbip_device_info *device, uint8_t *out,
                                 size_t out_cap);
size_t usbip_encode_info_reply(const char *name, uint8_t *out, size_t out_cap);
size_t usbip_encode_ret_submit(uint32_t seqnum, int32_t status, uint32_t actual_length,
                               int32_t num_packets, uint8_t out[USBIP_HEADER_SIZE]);
size_t usbip_encode_ret_unlink(uint32_t seqnum, int32_t status, uint8_t out[USBIP_HEADER_SIZE]);

#endif

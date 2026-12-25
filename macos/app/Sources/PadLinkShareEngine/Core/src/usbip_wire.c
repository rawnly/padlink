#include "usbip_wire.h"

#include <string.h>

void usbip_put_u16(uint8_t *out, uint16_t value)
{
    out[0] = (uint8_t)(value >> 8);
    out[1] = (uint8_t)value;
}

void usbip_put_u32(uint8_t *out, uint32_t value)
{
    out[0] = (uint8_t)(value >> 24);
    out[1] = (uint8_t)(value >> 16);
    out[2] = (uint8_t)(value >> 8);
    out[3] = (uint8_t)value;
}

uint16_t usbip_get_u16(const uint8_t *in)
{
    return (uint16_t)(((uint16_t)in[0] << 8) | in[1]);
}

uint32_t usbip_get_u32(const uint8_t *in)
{
    return ((uint32_t)in[0] << 24) | ((uint32_t)in[1] << 16) | ((uint32_t)in[2] << 8) | in[3];
}

static void copy_fixed_text(uint8_t *dst, const char *text, size_t field_length)
{
    size_t length = text != NULL ? strlen(text) : 0;
    size_t limit = field_length - 1;
    if (length > limit) {
        length = limit;
    }
    if (length > 0) {
        memcpy(dst, text, length);
    }
}

static uint8_t clamped_interface_count(const usbip_device_info *device)
{
    uint8_t count = device->num_interfaces;
    if (count > USBIP_MAX_INTERFACES) {
        count = USBIP_MAX_INTERFACES;
    }
    return count;
}

void usbip_decode_request_header(const uint8_t raw[8], uint16_t *version, uint16_t *code,
                                 uint32_t *status)
{
    if (version != NULL) {
        *version = usbip_get_u16(raw);
    }
    if (code != NULL) {
        *code = usbip_get_u16(raw + 2);
    }
    if (status != NULL) {
        *status = usbip_get_u32(raw + 4);
    }
}

int usbip_decode_command(const uint8_t raw[USBIP_HEADER_SIZE], usbip_command *command)
{
    memset(command, 0, sizeof(*command));
    command->command = usbip_get_u32(raw);
    command->seqnum = usbip_get_u32(raw + 4);
    command->devid = usbip_get_u32(raw + 8);
    command->direction = usbip_get_u32(raw + 12);
    command->endpoint = usbip_get_u32(raw + 16);
    if (command->command == USBIP_CMD_SUBMIT) {
        command->transfer_flags = usbip_get_u32(raw + 20);
        command->buffer_length = usbip_get_u32(raw + 24);
        command->start_frame = usbip_get_u32(raw + 28);
        command->num_packets = (int32_t)usbip_get_u32(raw + 32);
        command->interval = usbip_get_u32(raw + 36);
        memcpy(command->setup, raw + 40, 8);
        return 0;
    }
    if (command->command == USBIP_CMD_UNLINK) {
        command->unlink_seqnum = usbip_get_u32(raw + 20);
        return 0;
    }
    return -1;
}

size_t usbip_encode_device(const usbip_device_info *device, int with_interfaces, uint8_t *out,
                           size_t out_cap)
{
    uint8_t count = clamped_interface_count(device);
    size_t needed = USBIP_DEVICE_FIXED_SIZE + (with_interfaces ? (size_t)count * USBIP_INTERFACE_SIZE : 0);
    if (out_cap < needed) {
        return 0;
    }
    memset(out, 0, needed);
    copy_fixed_text(out, device->path, 256);
    copy_fixed_text(out + 256, device->busid, USBIP_BUSID_SIZE);
    usbip_put_u32(out + 288, device->busnum);
    usbip_put_u32(out + 292, device->devnum);
    usbip_put_u32(out + 296, device->speed);
    usbip_put_u16(out + 300, device->vendor_id);
    usbip_put_u16(out + 302, device->product_id);
    usbip_put_u16(out + 304, device->bcd_device);
    out[306] = device->device_class;
    out[307] = device->device_subclass;
    out[308] = device->device_protocol;
    out[309] = device->configuration_value;
    out[310] = device->num_configurations;
    out[311] = count;
    if (with_interfaces) {
        for (uint8_t i = 0; i < count; i++) {
            uint8_t *entry = out + USBIP_DEVICE_FIXED_SIZE + (size_t)i * USBIP_INTERFACE_SIZE;
            entry[0] = device->interfaces[i].interface_class;
            entry[1] = device->interfaces[i].interface_subclass;
            entry[2] = device->interfaces[i].interface_protocol;
            entry[3] = 0;
        }
    }
    return needed;
}

size_t usbip_encode_devlist_reply(const usbip_device_info *device, int present, uint8_t *out,
                                  size_t out_cap)
{
    uint8_t count = device != NULL ? clamped_interface_count(device) : 0;
    size_t needed = 12 + (present ? USBIP_DEVICE_FIXED_SIZE + (size_t)count * USBIP_INTERFACE_SIZE : 0);
    if (out_cap < needed) {
        return 0;
    }
    usbip_put_u16(out, USBIP_VERSION);
    usbip_put_u16(out + 2, USBIP_OP_REP_DEVLIST);
    usbip_put_u32(out + 4, 0);
    usbip_put_u32(out + 8, present ? 1u : 0u);
    if (present) {
        if (usbip_encode_device(device, 1, out + 12, out_cap - 12) == 0) {
            return 0;
        }
    }
    return needed;
}

size_t usbip_encode_import_reply(int accepted, const usbip_device_info *device, uint8_t *out,
                                 size_t out_cap)
{
    size_t needed = accepted ? 8 + USBIP_DEVICE_FIXED_SIZE : 8;
    if (out_cap < needed) {
        return 0;
    }
    usbip_put_u16(out, USBIP_VERSION);
    usbip_put_u16(out + 2, USBIP_OP_REP_IMPORT);
    usbip_put_u32(out + 4, accepted ? 0u : 1u);
    if (accepted) {
        if (usbip_encode_device(device, 0, out + 8, out_cap - 8) == 0) {
            return 0;
        }
    }
    return needed;
}

size_t usbip_encode_info_reply(const char *name, uint8_t *out, size_t out_cap)
{
    size_t name_length = name != NULL ? strlen(name) : 0;
    if (name_length > USBIP_INFO_NAME_LIMIT) {
        name_length = USBIP_INFO_NAME_LIMIT;
    }
    size_t needed = 10 + name_length;
    if (out_cap < needed) {
        return 0;
    }
    usbip_put_u16(out, USBIP_VERSION);
    usbip_put_u16(out + 2, USBIP_OP_REP_INFO);
    usbip_put_u32(out + 4, 0);
    usbip_put_u16(out + 8, (uint16_t)name_length);
    if (name_length > 0) {
        memcpy(out + 10, name, name_length);
    }
    return needed;
}

size_t usbip_encode_ret_submit(uint32_t seqnum, int32_t status, uint32_t actual_length,
                               int32_t num_packets, uint8_t out[USBIP_HEADER_SIZE])
{
    memset(out, 0, USBIP_HEADER_SIZE);
    usbip_put_u32(out, USBIP_RET_SUBMIT);
    usbip_put_u32(out + 4, seqnum);
    usbip_put_u32(out + 20, (uint32_t)status);
    usbip_put_u32(out + 24, actual_length);
    usbip_put_u32(out + 32, (uint32_t)num_packets);
    return USBIP_HEADER_SIZE;
}

size_t usbip_encode_ret_unlink(uint32_t seqnum, int32_t status, uint8_t out[USBIP_HEADER_SIZE])
{
    memset(out, 0, USBIP_HEADER_SIZE);
    usbip_put_u32(out, USBIP_RET_UNLINK);
    usbip_put_u32(out + 4, seqnum);
    usbip_put_u32(out + 20, (uint32_t)status);
    return USBIP_HEADER_SIZE;
}

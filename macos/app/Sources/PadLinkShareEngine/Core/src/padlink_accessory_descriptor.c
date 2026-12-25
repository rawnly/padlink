#include "padlink_accessory_descriptor.h"

#include <stdio.h>
#include <string.h>

#include "steam_controller_allowlist.h"

#define USB_DESCRIPTOR_DEVICE 0x01
#define USB_DESCRIPTOR_CONFIGURATION 0x02
#define USB_DESCRIPTOR_INTERFACE 0x04
#define USB_DESCRIPTOR_ENDPOINT 0x05
#define MIN_DEVICE_DESCRIPTOR_LENGTH 18
#define MIN_CONFIGURATION_DESCRIPTOR_LENGTH 9
#define MIN_INTERFACE_DESCRIPTOR_LENGTH 9
#define MIN_ENDPOINT_DESCRIPTOR_LENGTH 7

static void set_error(char *error, size_t error_cap, const char *text)
{
    if (error != NULL && error_cap > 0) {
        snprintf(error, error_cap, "%s", text);
    }
}

static int is_ascii_space(unsigned char byte)
{
    return byte == ' ' || byte == '\t' || byte == '\n' || byte == '\r';
}

static int is_busid_char(unsigned char byte)
{
    return (byte >= 'A' && byte <= 'Z') || (byte >= 'a' && byte <= 'z') ||
           (byte >= '0' && byte <= '9') || byte == '.' || byte == '_' || byte == '-';
}

int padlink_accessory_busid(uint64_t registry_id, char out[USBIP_BUSID_SIZE])
{
    if (out == NULL) {
        return -1;
    }
    int used = snprintf(out, USBIP_BUSID_SIZE, "0-%llu", (unsigned long long)registry_id);
    if (used <= 0 || used >= USBIP_BUSID_SIZE) {
        out[0] = '\0';
        return -1;
    }
    return 0;
}

int padlink_accessory_busid_from_serial(uint16_t vendor_id, uint16_t product_id,
                                        const char *serial_number, char out[USBIP_BUSID_SIZE])
{
    if (out == NULL) {
        return -1;
    }
    out[0] = '\0';
    if (serial_number == NULL) {
        return -1;
    }
    size_t start = 0;
    size_t end = strlen(serial_number);
    while (start < end && is_ascii_space((unsigned char)serial_number[start])) {
        start++;
    }
    while (end > start && is_ascii_space((unsigned char)serial_number[end - 1])) {
        end--;
    }
    if (end <= start) {
        return -1;
    }
    size_t tail_length = end - start;
    if (tail_length > PADLINK_ACCESSORY_BUSID_SERIAL_TAIL_MAX) {
        tail_length = PADLINK_ACCESSORY_BUSID_SERIAL_TAIL_MAX;
    }
    char tail[PADLINK_ACCESSORY_BUSID_SERIAL_TAIL_MAX + 1];
    size_t tail_start = end - tail_length;
    for (size_t i = 0; i < tail_length; i++) {
        unsigned char byte = (unsigned char)serial_number[tail_start + i];
        tail[i] = is_busid_char(byte) ? (char)byte : '-';
    }
    tail[tail_length] = '\0';
    int used = snprintf(out, USBIP_BUSID_SIZE, "0-%04x%04x-%s", (unsigned int)vendor_id,
                        (unsigned int)product_id, tail);
    if (used <= 0 || used >= USBIP_BUSID_SIZE) {
        out[0] = '\0';
        return -1;
    }
    return 0;
}

int padlink_accessory_snapshot_parse_with_serial(const uint8_t *device_descriptor,
                                                 size_t device_length,
                                                 const uint8_t *configuration_descriptor,
                                                 size_t configuration_length,
                                                 uint64_t registry_id, const char *serial_number,
                                                 padlink_accessory_snapshot *snapshot, char *error,
                                                 size_t error_cap)
{
    if (snapshot == NULL) {
        set_error(error, error_cap, "missing snapshot output");
        return -22;
    }
    memset(snapshot, 0, sizeof(*snapshot));

    if (device_descriptor == NULL || device_length < MIN_DEVICE_DESCRIPTOR_LENGTH ||
        device_descriptor[0] < MIN_DEVICE_DESCRIPTOR_LENGTH ||
        device_descriptor[1] != USB_DESCRIPTOR_DEVICE) {
        set_error(error, error_cap, "accessory device descriptor is missing or malformed");
        return -22;
    }

    uint16_t vendor_id = (uint16_t)(device_descriptor[8] | (device_descriptor[9] << 8));
    uint16_t product_id = (uint16_t)(device_descriptor[10] | (device_descriptor[11] << 8));
    if (!steam_controller_is_allowed(vendor_id, product_id)) {
        char message[128];
        snprintf(message, sizeof(message),
                 "accessory %04x:%04x is not an allowlisted Steam Controller", vendor_id,
                 product_id);
        set_error(error, error_cap, message);
        return -22;
    }

    usbip_device_info *info = &snapshot->info;
    if (padlink_accessory_busid_from_serial(vendor_id, product_id, serial_number, info->busid) !=
            0 &&
        padlink_accessory_busid(registry_id, info->busid) != 0) {
        set_error(error, error_cap, "could not build a USB busid for the accessory");
        return -5;
    }
    snprintf(info->path, sizeof(info->path), "/sys/devices/padlink/%s", info->busid);
    info->busnum = 0;
    info->devnum = (uint32_t)(registry_id & 0xFFu);
    if (info->devnum == 0) {
        info->devnum = 1;
    }
    info->speed = 0;
    info->vendor_id = vendor_id;
    info->product_id = product_id;
    info->bcd_device = (uint16_t)(device_descriptor[12] | (device_descriptor[13] << 8));
    info->device_class = device_descriptor[4];
    info->device_subclass = device_descriptor[5];
    info->device_protocol = device_descriptor[6];
    info->num_configurations = device_descriptor[17];

    int high_speed_hint = 0;
    if (configuration_descriptor != NULL && configuration_length > 0) {
        if (configuration_length < MIN_CONFIGURATION_DESCRIPTOR_LENGTH ||
            configuration_descriptor[0] < MIN_CONFIGURATION_DESCRIPTOR_LENGTH ||
            configuration_descriptor[1] != USB_DESCRIPTOR_CONFIGURATION) {
            set_error(error, error_cap, "accessory configuration descriptor is malformed");
            return -22;
        }
        uint16_t total_length =
            (uint16_t)(configuration_descriptor[2] | (configuration_descriptor[3] << 8));
        if (total_length < configuration_descriptor[0]) {
            set_error(error, error_cap, "accessory configuration descriptor length is invalid");
            return -22;
        }
        size_t effective_length = configuration_length;
        if ((size_t)total_length < effective_length) {
            effective_length = total_length;
        }
        snapshot->configuration_value = configuration_descriptor[5];
        snapshot->configured = 1;
        info->configuration_value = snapshot->configuration_value;

        int current_interface_alternate_zero = 0;
        size_t offset = configuration_descriptor[0];
        while (offset + 2 <= effective_length) {
            uint8_t descriptor_length = configuration_descriptor[offset];
            uint8_t descriptor_type = configuration_descriptor[offset + 1];
            if (descriptor_length < 2 || offset + descriptor_length > effective_length) {
                set_error(error, error_cap, "accessory configuration descriptor is truncated");
                return -22;
            }
            if (descriptor_type == USB_DESCRIPTOR_INTERFACE) {
                if (descriptor_length < MIN_INTERFACE_DESCRIPTOR_LENGTH) {
                    set_error(error, error_cap, "accessory interface descriptor is malformed");
                    return -22;
                }
                const uint8_t *interface_descriptor = configuration_descriptor + offset;
                uint8_t alternate_setting = interface_descriptor[3];
                current_interface_alternate_zero = alternate_setting == 0;
                if (current_interface_alternate_zero) {
                    if (snapshot->interface_count >= USBIP_MAX_INTERFACES) {
                        char message[128];
                        snprintf(message, sizeof(message),
                                 "device %s has more than %d interfaces", info->busid,
                                 USBIP_MAX_INTERFACES);
                        set_error(error, error_cap, message);
                        return -22;
                    }
                    int index = snapshot->interface_count;
                    snapshot->interface_numbers[index] = interface_descriptor[2];
                    info->interfaces[index].interface_class = interface_descriptor[5];
                    info->interfaces[index].interface_subclass = interface_descriptor[6];
                    info->interfaces[index].interface_protocol = interface_descriptor[7];
                    snapshot->interface_count++;
                }
            } else if (descriptor_type == USB_DESCRIPTOR_ENDPOINT &&
                       current_interface_alternate_zero) {
                if (descriptor_length < MIN_ENDPOINT_DESCRIPTOR_LENGTH) {
                    set_error(error, error_cap, "accessory endpoint descriptor is malformed");
                    return -22;
                }
                const uint8_t *endpoint_descriptor = configuration_descriptor + offset;
                uint8_t address = endpoint_descriptor[2];
                uint8_t attributes = endpoint_descriptor[3];
                uint16_t max_packet =
                    (uint16_t)(endpoint_descriptor[4] | (endpoint_descriptor[5] << 8));
                if (max_packet > 64) {
                    high_speed_hint = 1;
                }
                if (address != 0) {
                    usb_transfer_kind kind;
                    int supported = 1;
                    switch (attributes & 0x03u) {
                    case 0:
                        supported = 0;
                        break;
                    case 1:
                        kind = USB_TRANSFER_ISOCHRONOUS;
                        break;
                    case 2:
                        kind = USB_TRANSFER_BULK;
                        break;
                    default:
                        kind = USB_TRANSFER_INTERRUPT;
                        break;
                    }
                    if (supported) {
                        if (snapshot->endpoint_count >= PADLINK_ACCESSORY_MAX_ENDPOINTS) {
                            set_error(error, error_cap, "accessory has too many endpoints");
                            return -22;
                        }
                        snapshot->endpoints[snapshot->endpoint_count].address = address;
                        snapshot->endpoints[snapshot->endpoint_count].kind = kind;
                        snapshot->endpoint_count++;
                    }
                }
            }
            offset += descriptor_length;
        }
        info->num_interfaces = (uint8_t)snapshot->interface_count;
    }
    if (info->speed == 0) {
        info->speed = high_speed_hint ? USBIP_SPEED_HIGH : USBIP_SPEED_FULL;
    }
    return 0;
}

int padlink_accessory_snapshot_parse(const uint8_t *device_descriptor, size_t device_length,
                                     const uint8_t *configuration_descriptor,
                                     size_t configuration_length, uint64_t registry_id,
                                     padlink_accessory_snapshot *snapshot, char *error,
                                     size_t error_cap)
{
    return padlink_accessory_snapshot_parse_with_serial(
        device_descriptor, device_length, configuration_descriptor, configuration_length,
        registry_id, NULL, snapshot, error, error_cap);
}

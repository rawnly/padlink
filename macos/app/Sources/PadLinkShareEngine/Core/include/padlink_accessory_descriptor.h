#ifndef PADLINK_ACCESSORY_DESCRIPTOR_H
#define PADLINK_ACCESSORY_DESCRIPTOR_H

#include <stddef.h>
#include <stdint.h>

#include "usb_backend.h"

#define PADLINK_ACCESSORY_MAX_ENDPOINTS 32
/* "0-" + 4 hex VID + 4 hex PID + "-" is 11 bytes, leaving 20 of the 31 usable
 * USBIP_BUSID_SIZE bytes for a sanitized serial tail. */
#define PADLINK_ACCESSORY_BUSID_SERIAL_TAIL_MAX 20

typedef struct {
    uint8_t address;
    usb_transfer_kind kind;
} padlink_accessory_endpoint;

/* Parsed AccessoryAccess descriptor snapshot used to build USB/IP device info and
 * endpoint routing without touching the device. */
typedef struct {
    usbip_device_info info;
    int interface_numbers[USBIP_MAX_INTERFACES];
    int interface_count;
    padlink_accessory_endpoint endpoints[PADLINK_ACCESSORY_MAX_ENDPOINTS];
    int endpoint_count;
    uint8_t configuration_value;
    int configured;
} padlink_accessory_snapshot;

/* Deterministic numeric-looking fallback busid "0-<registryID>" (<= 31 chars). */
int padlink_accessory_busid(uint64_t registry_id, char out[USBIP_BUSID_SIZE]);

/* Stable busid "0-<vid><pid>-<tail>" from the USB serial number so a re-enumerated device
 * keeps the same USB/IP identity. Trims surrounding whitespace, keeps the last 20 serial bytes
 * and replaces any byte outside ASCII [A-Za-z0-9._-] with '-'. Returns -1 when the serial is
 * missing or blank, or the result would not fit USBIP_BUSID_SIZE; out is cleared on failure. */
int padlink_accessory_busid_from_serial(uint16_t vendor_id, uint16_t product_id,
                                        const char *serial_number,
                                        char out[USBIP_BUSID_SIZE]);

/* Parses cached AAUSBAccessory descriptor bytes. Configuration descriptor may be NULL/0
 * when the accessory is not configured yet; the resulting snapshot has configured=0 and
 * no interfaces/endpoints. Rejects malformed or non-allowlisted device descriptors. */
int padlink_accessory_snapshot_parse(const uint8_t *device_descriptor, size_t device_length,
                                     const uint8_t *configuration_descriptor,
                                     size_t configuration_length, uint64_t registry_id,
                                     padlink_accessory_snapshot *snapshot, char *error,
                                     size_t error_cap);

/* Same as padlink_accessory_snapshot_parse, but builds the busid from serial_number when it
 * yields a stable busid (see padlink_accessory_busid_from_serial) and folds back to the
 * registryID busid when serial_number is NULL or blank. */
int padlink_accessory_snapshot_parse_with_serial(const uint8_t *device_descriptor,
                                                 size_t device_length,
                                                 const uint8_t *configuration_descriptor,
                                                 size_t configuration_length,
                                                 uint64_t registry_id, const char *serial_number,
                                                 padlink_accessory_snapshot *snapshot, char *error,
                                                 size_t error_cap);

#endif

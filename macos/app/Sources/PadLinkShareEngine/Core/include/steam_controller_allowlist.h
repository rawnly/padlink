#ifndef PADLINK_STEAM_CONTROLLER_ALLOWLIST_H
#define PADLINK_STEAM_CONTROLLER_ALLOWLIST_H

#include <stdint.h>

/* Exact Valve Steam Controller USB IDs this prototype may export. */
#define STEAM_CONTROLLER_VENDOR_ID 0x28DE
#define STEAM_CONTROLLER_WIRED_PRODUCT_ID 0x1102
#define STEAM_CONTROLLER_WIRELESS_RECEIVER_PRODUCT_ID 0x1142
#define STEAM_CONTROLLER_PUCK_PRODUCT_ID 0x1304

int steam_controller_is_allowed(uint16_t vendor_id, uint16_t product_id);

/* Returns the device kind, or NULL when the USB IDs are not allowlisted. */
const char *steam_controller_kind(uint16_t vendor_id, uint16_t product_id);

#endif

#include "steam_controller_allowlist.h"

#include <stddef.h>

int steam_controller_is_allowed(uint16_t vendor_id, uint16_t product_id)
{
    return steam_controller_kind(vendor_id, product_id) != NULL;
}

const char *steam_controller_kind(uint16_t vendor_id, uint16_t product_id)
{
    if (vendor_id != STEAM_CONTROLLER_VENDOR_ID) {
        return NULL;
    }
    if (product_id == STEAM_CONTROLLER_WIRED_PRODUCT_ID) {
        return "wired";
    }
    if (product_id == STEAM_CONTROLLER_WIRELESS_RECEIVER_PRODUCT_ID) {
        return "wireless receiver";
    }
    if (product_id == STEAM_CONTROLLER_PUCK_PRODUCT_ID) {
        return "puck";
    }
    return NULL;
}

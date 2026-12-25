#import <Foundation/Foundation.h>

#include <stddef.h>
#include <stdint.h>

#include "usb_backend.h"

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

usb_backend * _Nullable padlink_accessory_backend_create(PadLinkAccessoryManager *manager,
                                              uint64_t registry_id, const char *expected_busid,
                                              char *error, size_t error_cap);
void padlink_accessory_backend_set_log(usb_backend *backend, void (*log)(void *context,
                                                                         const char *line),
                                       void *context);
void padlink_accessory_backend_mark_disconnected(usb_backend *backend);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

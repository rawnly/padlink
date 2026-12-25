#ifndef PADLINK_USB_BACKEND_H
#define PADLINK_USB_BACKEND_H

#include <stddef.h>
#include <stdint.h>

#include "usbip_wire.h"

typedef enum {
    USB_TRANSFER_CONTROL = 0,
    USB_TRANSFER_BULK = 1,
    USB_TRANSFER_INTERRUPT = 2,
    USB_TRANSFER_ISOCHRONOUS = 3,
} usb_transfer_kind;

typedef struct {
    uint32_t seqnum;
    int direction_in;
    usb_transfer_kind kind;
    uint8_t endpoint_address;
    uint8_t setup[8];
    uint32_t buffer_length;
    const uint8_t *out_data;
    size_t out_length;
    int32_t num_packets;
} usb_submit_request;

typedef enum {
    USB_COMPLETION_SUBMIT = 0,
    USB_COMPLETION_UNLINK = 1,
} usb_completion_kind;

typedef struct usb_backend usb_backend;

/* Called from the backend's completion context; data is only non-NULL for IN transfers. */
typedef void (*usb_complete_callback)(void *context, usb_completion_kind kind, uint32_t seqnum,
                                      int32_t status, const uint8_t *data, size_t actual_length,
                                      int32_t num_packets);

typedef struct {
    int (*claim)(usb_backend *backend, char *error, size_t error_cap);
    /* Returns 1 once interfaces are released and the handle is closed, or 0 when the
     * backend deferred cleanup until cancelled transfers drain asynchronously. */
    int (*release)(usb_backend *backend);
    int (*submit)(usb_backend *backend, const usb_submit_request *request);
    int (*unlink)(usb_backend *backend, uint32_t target_seqnum, uint32_t unlink_seqnum);
    int (*describe_endpoint)(usb_backend *backend, uint8_t address, usb_transfer_kind *kind_out);
    int (*is_connected)(usb_backend *backend);
    void (*set_callbacks)(usb_backend *backend, usb_complete_callback complete, void *context);
    void (*destroy)(usb_backend *backend);
} usb_backend_ops;

struct usb_backend {
    const usb_backend_ops *ops;
    void *state;
    int is_mock;
    usbip_device_info device;
    /* Optional backend label for logs; NULL keeps the legacy mock/libusb labels. */
    const char *name;
    /* Optional backend diagnostic sink; line is a plain message without prefix/newline. */
    void (*log)(void *context, const char *line);
    void *log_context;
};

/* Mock backend simulates one synthetic allowlisted controller for loopback wire/lifecycle tests. */
usb_backend *usb_mock_backend_create(const char *busid, int unplug_after_ms, char *error,
                                     size_t error_cap);

/* libusb backend enumerates a real allowlisted wired/receiver Steam Controller by busid. */
usb_backend *usb_libusb_backend_create(const char *busid, char *error, size_t error_cap);
int usb_libusb_list_controllers(usbip_device_info *devices, int capacity, int *count_out,
                                char *error, size_t error_cap);

#endif

#include "usb_backend.h"
#include "steam_controller_allowlist.h"

#include <errno.h>
#include <libusb.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MAX_ENDPOINTS 32
#ifndef CANCEL_DRAIN_TIMEOUT_SECONDS
#define CANCEL_DRAIN_TIMEOUT_SECONDS 5
#endif

typedef struct {
    uint8_t address;
    usb_transfer_kind kind;
} usb_endpoint_info;

typedef struct {
    usbip_device_info info;
    int interface_numbers[USBIP_MAX_INTERFACES];
    int interface_count;
    usb_endpoint_info endpoints[MAX_ENDPOINTS];
    int endpoint_count;
} usb_libusb_snapshot;

typedef struct libusb_pending_transfer {
    struct usb_libusb_state *state;
    struct libusb_transfer *transfer;
    uint8_t *buffer;
    uint32_t seqnum;
    uint32_t unlink_seqnum;
    uint32_t requested_length;
    int direction_in;
    int32_t num_packets;
    usb_transfer_kind kind;
    struct libusb_pending_transfer *next;
} libusb_pending_transfer;

typedef struct usb_libusb_state {
    libusb_context *context;
    libusb_device_handle *handle;
    pthread_t event_thread;
    int event_thread_started;
    volatile int event_stop;
    int claimed;
    int releasing;
    int release_deferred;
    int device_gone;
    int claimed_interfaces[USBIP_MAX_INTERFACES];
    int claimed_interface_count;
    usb_endpoint_info endpoints[MAX_ENDPOINTS];
    int endpoint_count;
    usbip_device_info device;
    pthread_mutex_t lock;
    pthread_cond_t drained;
    libusb_pending_transfer *pending;
    int callback_active;
    usb_complete_callback complete;
    void *callback_context;
} usb_libusb_state;

static void set_error(char *error, size_t error_cap, const char *text)
{
    if (error != NULL && error_cap > 0) {
        snprintf(error, error_cap, "%s", text);
    }
}

static int32_t usbip_status_from_libusb_error(int code)
{
    switch (code) {
    case LIBUSB_SUCCESS:
        return 0;
    case LIBUSB_ERROR_NO_DEVICE:
        return -19; /* ENODEV */
    case LIBUSB_ERROR_PIPE:
        return -32; /* EPIPE */
    case LIBUSB_ERROR_TIMEOUT:
        return -110; /* ETIMEDOUT */
    case LIBUSB_ERROR_BUSY:
        return -16; /* EBUSY */
    case LIBUSB_ERROR_ACCESS:
        return -13; /* EACCES */
    case LIBUSB_ERROR_NOT_FOUND:
        return -2; /* ENOENT */
    case LIBUSB_ERROR_NOT_SUPPORTED:
        return -95; /* EOPNOTSUPP */
    case LIBUSB_ERROR_OVERFLOW:
        return -75; /* EOVERFLOW */
    case LIBUSB_ERROR_INVALID_PARAM:
        return -22; /* EINVAL */
    case LIBUSB_ERROR_INTERRUPTED:
        return -4; /* EINTR */
    case LIBUSB_ERROR_NO_MEM:
        return -12; /* ENOMEM */
    default:
        return -5; /* EIO */
    }
}

static int32_t usbip_status_from_transfer_status(enum libusb_transfer_status status)
{
    switch (status) {
    case LIBUSB_TRANSFER_COMPLETED:
        return 0;
    case LIBUSB_TRANSFER_TIMED_OUT:
        return -110; /* ETIMEDOUT */
    case LIBUSB_TRANSFER_CANCELLED:
        return -104; /* ECONNRESET */
    case LIBUSB_TRANSFER_STALL:
        return -32; /* EPIPE */
    case LIBUSB_TRANSFER_NO_DEVICE:
        return -19; /* ENODEV */
    case LIBUSB_TRANSFER_OVERFLOW:
        return -75; /* EOVERFLOW */
    case LIBUSB_TRANSFER_ERROR:
    default:
        return -5; /* EIO */
    }
}

static void build_busid(libusb_device *device, char out[USBIP_BUSID_SIZE])
{
    uint8_t ports[8];
    int port_count = libusb_get_port_numbers(device, ports, (int)sizeof(ports));
    unsigned int bus = libusb_get_bus_number(device);
    if (port_count > 0) {
        int used = snprintf(out, USBIP_BUSID_SIZE, "%u-%u", bus, (unsigned int)ports[0]);
        if (used < 0) {
            out[0] = '\0';
            return;
        }
        for (int i = 1; i < port_count && (size_t)used < USBIP_BUSID_SIZE; i++) {
            int written = snprintf(out + used, USBIP_BUSID_SIZE - (size_t)used, ".%u",
                                   (unsigned int)ports[i]);
            if (written < 0) {
                break;
            }
            used += written;
        }
    } else {
        snprintf(out, USBIP_BUSID_SIZE, "%u-%u", bus,
                 (unsigned int)libusb_get_device_address(device));
    }
}

static uint32_t usbip_speed_from_libusb(int speed)
{
    switch (speed) {
    case LIBUSB_SPEED_LOW:
        return USBIP_SPEED_LOW;
    case LIBUSB_SPEED_FULL:
        return USBIP_SPEED_FULL;
    case LIBUSB_SPEED_HIGH:
        return USBIP_SPEED_HIGH;
    case LIBUSB_SPEED_SUPER:
        return USBIP_SPEED_SUPER;
    case LIBUSB_SPEED_SUPER_PLUS:
        return USBIP_SPEED_SUPER_PLUS;
    default:
        return 0;
    }
}

static int snapshot_from_device(libusb_device *device, usb_libusb_snapshot *snapshot,
                                char *error, size_t error_cap)
{
    memset(snapshot, 0, sizeof(*snapshot));
    struct libusb_device_descriptor descriptor;
    int rc = libusb_get_device_descriptor(device, &descriptor);
    if (rc != LIBUSB_SUCCESS) {
        snprintf(error, error_cap, "libusb_get_device_descriptor failed: %s", libusb_strerror(rc));
        return usbip_status_from_libusb_error(rc);
    }

    build_busid(device, snapshot->info.busid);
    if (snapshot->info.busid[0] == '\0') {
        set_error(error, error_cap, "could not build a USB busid");
        return -5;
    }
    snprintf(snapshot->info.path, sizeof(snapshot->info.path), "/sys/devices/padlink/%s",
             snapshot->info.busid);
    snapshot->info.busnum = libusb_get_bus_number(device);
    snapshot->info.devnum = libusb_get_device_address(device);
    snapshot->info.speed = usbip_speed_from_libusb(libusb_get_device_speed(device));
    snapshot->info.vendor_id = descriptor.idVendor;
    snapshot->info.product_id = descriptor.idProduct;
    snapshot->info.bcd_device = descriptor.bcdDevice;
    snapshot->info.device_class = descriptor.bDeviceClass;
    snapshot->info.device_subclass = descriptor.bDeviceSubClass;
    snapshot->info.device_protocol = descriptor.bDeviceProtocol;
    snapshot->info.num_configurations = descriptor.bNumConfigurations;

    struct libusb_config_descriptor *config = NULL;
    rc = libusb_get_active_config_descriptor(device, &config);
    if (rc != LIBUSB_SUCCESS) {
        snprintf(error, error_cap, "no active USB configuration for %s: %s",
                 snapshot->info.busid, libusb_strerror(rc));
        return usbip_status_from_libusb_error(rc);
    }
    if (config->bNumInterfaces > USBIP_MAX_INTERFACES) {
        snprintf(error, error_cap, "device %s has %u interfaces; prototype supports at most %d",
                 snapshot->info.busid, (unsigned int)config->bNumInterfaces, USBIP_MAX_INTERFACES);
        libusb_free_config_descriptor(config);
        return -22;
    }

    snapshot->info.configuration_value = config->bConfigurationValue;
    snapshot->info.num_interfaces = config->bNumInterfaces;
    int high_speed_hint = 0;
    for (int i = 0; i < config->bNumInterfaces; i++) {
        const struct libusb_interface *interface = &config->interface[i];
        if (interface->num_altsetting < 1) {
            snprintf(error, error_cap, "device %s interface %d has no altsetting",
                     snapshot->info.busid, i);
            libusb_free_config_descriptor(config);
            return -22;
        }
        const struct libusb_interface_descriptor *alt = &interface->altsetting[0];
        snapshot->interface_numbers[snapshot->interface_count++] = alt->bInterfaceNumber;
        snapshot->info.interfaces[i].interface_class = alt->bInterfaceClass;
        snapshot->info.interfaces[i].interface_subclass = alt->bInterfaceSubClass;
        snapshot->info.interfaces[i].interface_protocol = alt->bInterfaceProtocol;
        for (int e = 0; e < alt->bNumEndpoints; e++) {
            const struct libusb_endpoint_descriptor *endpoint = &alt->endpoint[e];
            if (endpoint->wMaxPacketSize > 64) {
                high_speed_hint = 1;
            }
            int transfer_type = endpoint->bmAttributes & LIBUSB_TRANSFER_TYPE_MASK;
            usb_transfer_kind kind;
            if (transfer_type == LIBUSB_TRANSFER_TYPE_BULK) {
                kind = USB_TRANSFER_BULK;
            } else if (transfer_type == LIBUSB_TRANSFER_TYPE_INTERRUPT) {
                kind = USB_TRANSFER_INTERRUPT;
            } else if (transfer_type == LIBUSB_TRANSFER_TYPE_ISOCHRONOUS) {
                kind = USB_TRANSFER_ISOCHRONOUS;
            } else {
                continue;
            }
            if (snapshot->endpoint_count >= MAX_ENDPOINTS) {
                snprintf(error, error_cap, "device %s has too many endpoints", snapshot->info.busid);
                libusb_free_config_descriptor(config);
                return -22;
            }
            snapshot->endpoints[snapshot->endpoint_count].address = endpoint->bEndpointAddress;
            snapshot->endpoints[snapshot->endpoint_count].kind = kind;
            snapshot->endpoint_count++;
        }
    }
    if (snapshot->info.speed == 0) {
        snapshot->info.speed = high_speed_hint ? USBIP_SPEED_HIGH : USBIP_SPEED_FULL;
    }
    libusb_free_config_descriptor(config);
    return 0;
}

static void finish_deferred_release(usb_libusb_state *state);

static void *event_thread_main(void *argument)
{
    usb_libusb_state *state = argument;
    while (!state->event_stop) {
        struct timeval timeout = {0, 100000};
        int rc = libusb_handle_events_timeout_completed(state->context, &timeout, NULL);
        if (rc < 0 && rc != LIBUSB_ERROR_INTERRUPTED) {
            struct timespec pause = {0, 10000000};
            nanosleep(&pause, NULL);
        }
        finish_deferred_release(state);
    }
    finish_deferred_release(state);
    return NULL;
}

static void remove_pending_locked(usb_libusb_state *state, libusb_pending_transfer *pending)
{
    libusb_pending_transfer **link = &state->pending;
    while (*link != NULL) {
        if (*link == pending) {
            *link = pending->next;
            pending->next = NULL;
            return;
        }
        link = &(*link)->next;
    }
}

/* Must be called with state->lock held once pending == NULL and callback_active == 0.
 * Holding the lock keeps claim/submit from racing the close; no libusb callback can
 * be invoked because no transfer remains pending. */
static void close_handle_locked(usb_libusb_state *state)
{
    libusb_device_handle *handle = state->handle;
    int interface_count = state->claimed_interface_count;
    int interface_numbers[USBIP_MAX_INTERFACES];
    for (int i = 0; i < interface_count; i++) {
        interface_numbers[i] = state->claimed_interfaces[i];
    }
    state->handle = NULL;
    state->claimed_interface_count = 0;
    state->claimed = 0;
    state->releasing = 0;
    state->release_deferred = 0;
    state->complete = NULL;
    state->callback_context = NULL;
    if (handle != NULL) {
        for (int i = interface_count - 1; i >= 0; i--) {
            libusb_release_interface(handle, interface_numbers[i]);
        }
        libusb_close(handle);
    }
}

static void LIBUSB_CALL transfer_callback(struct libusb_transfer *transfer)
{
    libusb_pending_transfer *pending = transfer->user_data;
    usb_libusb_state *state = pending->state;
    int32_t status = usbip_status_from_transfer_status(transfer->status);
    uint32_t actual = transfer->status == LIBUSB_TRANSFER_COMPLETED
                          ? (uint32_t)transfer->actual_length
                          : 0;
    if (actual > pending->requested_length) {
        actual = pending->requested_length;
    }
    const uint8_t *data = NULL;
    if (pending->direction_in) {
        data = pending->kind == USB_TRANSFER_CONTROL ? transfer->buffer + 8 : transfer->buffer;
    }

    pthread_mutex_lock(&state->lock);
    remove_pending_locked(state, pending);
    uint32_t unlink_seqnum = pending->unlink_seqnum;
    usb_complete_callback complete = state->complete;
    void *callback_context = state->callback_context;
    int deliver = !state->releasing && complete != NULL;
    /* Track every callback until it has freed its transfer, not only callbacks that
     * deliver to the session, so release never closes the handle under a callback. */
    state->callback_active++;
    if (transfer->status == LIBUSB_TRANSFER_NO_DEVICE) {
        state->device_gone = 1;
    }
    pthread_cond_broadcast(&state->drained);
    pthread_mutex_unlock(&state->lock);

    if (deliver) {
        if (unlink_seqnum != 0) {
            complete(callback_context, USB_COMPLETION_UNLINK, unlink_seqnum, status, NULL, 0, 0);
        } else {
            complete(callback_context, USB_COMPLETION_SUBMIT, pending->seqnum, status, data, actual,
                     pending->num_packets);
        }
    }

    libusb_free_transfer(transfer);
    free(pending->buffer);
    free(pending);
    pthread_mutex_lock(&state->lock);
    state->callback_active--;
    pthread_cond_broadcast(&state->drained);
    pthread_mutex_unlock(&state->lock);
}

static int libusb_claim(usb_backend *backend, char *error, size_t error_cap)
{
    usb_libusb_state *state = backend->state;
    libusb_device **devices = NULL;
    ssize_t device_count = libusb_get_device_list(state->context, &devices);
    if (device_count < 0) {
        snprintf(error, error_cap, "libusb_get_device_list failed: %s",
                 libusb_strerror((int)device_count));
        return usbip_status_from_libusb_error((int)device_count);
    }
    libusb_device *selected = NULL;
    for (ssize_t i = 0; i < device_count; i++) {
        char busid[USBIP_BUSID_SIZE];
        build_busid(devices[i], busid);
        if (strcmp(busid, state->device.busid) == 0) {
            selected = devices[i];
            break;
        }
    }
    if (selected == NULL) {
        snprintf(error, error_cap, "device %s is no longer attached", state->device.busid);
        libusb_free_device_list(devices, 1);
        return -19;
    }

    usb_libusb_snapshot snapshot;
    int rc = snapshot_from_device(selected, &snapshot, error, error_cap);
    if (rc != 0) {
        libusb_free_device_list(devices, 1);
        return rc;
    }
    if (!steam_controller_is_allowed(snapshot.info.vendor_id, snapshot.info.product_id)) {
        snprintf(error, error_cap, "device %s (%04x:%04x) is not an allowlisted Steam Controller",
                 state->device.busid, snapshot.info.vendor_id, snapshot.info.product_id);
        libusb_free_device_list(devices, 1);
        return -22;
    }
    if (snapshot.interface_count <= 0) {
        snprintf(error, error_cap, "device %s has no interfaces to claim", state->device.busid);
        libusb_free_device_list(devices, 1);
        return -22;
    }

    pthread_mutex_lock(&state->lock);
    int unavailable = state->claimed || state->handle != NULL || state->releasing ||
                      state->release_deferred || state->pending != NULL ||
                      state->callback_active > 0;
    pthread_mutex_unlock(&state->lock);
    if (unavailable) {
        snprintf(error, error_cap,
                 "device %s is still claimed or releasing a previous session; retry after it "
                 "finishes",
                 state->device.busid);
        libusb_free_device_list(devices, 1);
        return -16; /* EBUSY */
    }

    libusb_device_handle *handle = NULL;
    rc = libusb_open(selected, &handle);
    if (rc != LIBUSB_SUCCESS) {
        if (rc == LIBUSB_ERROR_ACCESS || rc == LIBUSB_ERROR_BUSY) {
            snprintf(error, error_cap,
                     "libusb_open %s failed: %s (macOS may need the com.apple.vm.device-access "
                     "capture entitlement or root, or another driver holds the device; this tool "
                     "does not change system security)",
                     state->device.busid, libusb_strerror(rc));
        } else {
            snprintf(error, error_cap, "libusb_open %s failed: %s", state->device.busid,
                     libusb_strerror(rc));
        }
        libusb_free_device_list(devices, 1);
        return usbip_status_from_libusb_error(rc);
    }
    libusb_free_device_list(devices, 1);

    rc = libusb_set_auto_detach_kernel_driver(handle, 1);
    if (rc != LIBUSB_SUCCESS && rc != LIBUSB_ERROR_NOT_SUPPORTED) {
        snprintf(error, error_cap, "libusb_set_auto_detach_kernel_driver failed: %s",
                 libusb_strerror(rc));
        libusb_close(handle);
        return usbip_status_from_libusb_error(rc);
    }

    int claimed[USBIP_MAX_INTERFACES];
    int claimed_count = 0;
    for (int i = 0; i < snapshot.interface_count; i++) {
        int interface_number = snapshot.interface_numbers[i];
        rc = libusb_claim_interface(handle, interface_number);
        if (rc != LIBUSB_SUCCESS) {
            if (rc == LIBUSB_ERROR_ACCESS || rc == LIBUSB_ERROR_BUSY) {
                snprintf(error, error_cap,
                         "libusb_claim_interface %d on %s failed: %s (macOS may need the "
                         "com.apple.vm.device-access capture entitlement or root for USB capture; "
                         "this tool does not change system security)",
                         interface_number, state->device.busid, libusb_strerror(rc));
            } else {
                snprintf(error, error_cap, "libusb_claim_interface %d on %s failed: %s",
                         interface_number, state->device.busid, libusb_strerror(rc));
            }
            for (int j = claimed_count - 1; j >= 0; j--) {
                libusb_release_interface(handle, claimed[j]);
            }
            libusb_close(handle);
            return usbip_status_from_libusb_error(rc);
        }
        claimed[claimed_count++] = interface_number;
    }

    pthread_mutex_lock(&state->lock);
    state->handle = handle;
    state->claimed_interface_count = claimed_count;
    for (int i = 0; i < claimed_count; i++) {
        state->claimed_interfaces[i] = claimed[i];
    }
    state->endpoint_count = snapshot.endpoint_count;
    for (int i = 0; i < snapshot.endpoint_count; i++) {
        state->endpoints[i] = snapshot.endpoints[i];
    }
    state->claimed = 1;
    state->releasing = 0;
    state->release_deferred = 0;
    state->device_gone = 0;
    pthread_mutex_unlock(&state->lock);
    return 0;
}

static int libusb_release(usb_backend *backend)
{
    usb_libusb_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    if (!state->claimed) {
        pthread_mutex_unlock(&state->lock);
        return 1;
    }
    if (state->release_deferred) {
        /* A previous call already timed out; the event thread owns final closure. */
        pthread_mutex_unlock(&state->lock);
        return 0;
    }
    state->releasing = 1;
    /* Stop delivering completions to the ending session before cancelling. */
    state->complete = NULL;
    state->callback_context = NULL;
    for (libusb_pending_transfer *pending = state->pending; pending != NULL;
         pending = pending->next) {
        libusb_cancel_transfer(pending->transfer);
    }
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += CANCEL_DRAIN_TIMEOUT_SECONDS;
    while (state->pending != NULL) {
        int rc = pthread_cond_timedwait(&state->drained, &state->lock, &deadline);
        if (rc == ETIMEDOUT) {
            break;
        }
    }
    /* A callback that already captured the session pointer may still be finishing. Wait
     * for it before returning so the caller can destroy its session safely. Such
     * callbacks only append to the socket (a no-op once the session is inactive), so
     * this fence cannot wait on USB I/O. */
    while (state->callback_active > 0) {
        pthread_cond_wait(&state->drained, &state->lock);
    }
    if (state->pending == NULL) {
        close_handle_locked(state);
        pthread_mutex_unlock(&state->lock);
        return 1;
    }
    /* Keep the handle and claimed interfaces alive; libusb_close() drops in-flight
     * transfers and invalidates their callbacks. Retry claims stay refused until the
     * event thread observes the drain and closes the deferred handle. */
    state->release_deferred = 1;
    pthread_mutex_unlock(&state->lock);
    fprintf(stderr,
            "padlink-share: libusb transfers still pending after %ds; deferring close of %s "
            "until cancellation drains\n",
            CANCEL_DRAIN_TIMEOUT_SECONDS, state->device.busid);
    return 0;
}

static void finish_deferred_release(usb_libusb_state *state)
{
    int finalized = 0;
    char busid[USBIP_BUSID_SIZE];
    pthread_mutex_lock(&state->lock);
    if (state->release_deferred && state->claimed && state->pending == NULL &&
        state->callback_active == 0) {
        snprintf(busid, sizeof(busid), "%s", state->device.busid);
        close_handle_locked(state);
        pthread_cond_broadcast(&state->drained);
        finalized = 1;
    }
    pthread_mutex_unlock(&state->lock);
    if (finalized) {
        fprintf(stderr,
                "padlink-share: libusb cancellation drained; closed deferred device %s\n", busid);
    }
}

static void libusb_set_callbacks(usb_backend *backend, usb_complete_callback complete, void *context)
{
    usb_libusb_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    state->complete = complete;
    state->callback_context = context;
    pthread_mutex_unlock(&state->lock);
}

static int libusb_submit(usb_backend *backend, const usb_submit_request *request)
{
    usb_libusb_state *state = backend->state;
    uint8_t *buffer = NULL;
    size_t buffer_size = 0;
    size_t transfer_length = 0;
    uint32_t requested_length = 0;
    int direction_in = request->direction_in;
    usb_transfer_kind kind = request->kind;
    uint8_t endpoint_address = request->endpoint_address;

    if (kind == USB_TRANSFER_CONTROL) {
        uint16_t w_length = (uint16_t)(request->setup[6] | (request->setup[7] << 8));
        if (request->out_length > USBIP_MAX_TRANSFER_BYTES) {
            return -22;
        }
        direction_in = (request->setup[0] & 0x80) != 0;
        buffer_size = 8u + (size_t)w_length;
        buffer = calloc(1, buffer_size);
        if (buffer == NULL) {
            return -12;
        }
        memcpy(buffer, request->setup, 8);
        if (!direction_in && w_length > 0) {
            if (request->out_data == NULL || request->out_length < w_length) {
                free(buffer);
                return -22;
            }
            memcpy(buffer + 8, request->out_data, w_length);
        }
        transfer_length = buffer_size;
        requested_length = w_length;
    } else if (kind == USB_TRANSFER_BULK || kind == USB_TRANSFER_INTERRUPT) {
        if (request->buffer_length > USBIP_MAX_TRANSFER_BYTES ||
            request->out_length > USBIP_MAX_TRANSFER_BYTES) {
            return -22;
        }
        if (direction_in) {
            buffer_size = request->buffer_length > 0 ? request->buffer_length : 1u;
            buffer = calloc(1, buffer_size);
            transfer_length = request->buffer_length;
            requested_length = request->buffer_length;
        } else {
            buffer_size = request->out_length > 0 ? request->out_length : 1u;
            buffer = calloc(1, buffer_size);
            if (buffer == NULL) {
                return -12;
            }
            if (request->out_length > 0 && request->out_data != NULL) {
                memcpy(buffer, request->out_data, request->out_length);
            }
            transfer_length = request->out_length;
            requested_length = (uint32_t)request->out_length;
        }
        if (buffer == NULL) {
            return -12;
        }
    } else {
        return -22;
    }

    struct libusb_transfer *transfer = libusb_alloc_transfer(0);
    libusb_pending_transfer *pending = calloc(1, sizeof(*pending));
    if (transfer == NULL || pending == NULL) {
        libusb_free_transfer(transfer);
        free(pending);
        free(buffer);
        return -12;
    }

    pthread_mutex_lock(&state->lock);
    if (!state->claimed || state->handle == NULL || state->releasing || state->device_gone) {
        pthread_mutex_unlock(&state->lock);
        libusb_free_transfer(transfer);
        free(pending);
        free(buffer);
        return -19;
    }
    pending->state = state;
    pending->transfer = transfer;
    pending->buffer = buffer;
    pending->seqnum = request->seqnum;
    pending->unlink_seqnum = 0;
    pending->requested_length = requested_length;
    pending->direction_in = direction_in;
    pending->num_packets = request->num_packets;
    pending->kind = kind;
    if (kind == USB_TRANSFER_CONTROL) {
        libusb_fill_control_transfer(transfer, state->handle, buffer, transfer_callback, pending, 0);
        transfer->length = (int)transfer_length;
    } else if (kind == USB_TRANSFER_BULK) {
        libusb_fill_bulk_transfer(transfer, state->handle, endpoint_address, buffer,
                                  (int)transfer_length, transfer_callback, pending, 0);
    } else {
        libusb_fill_interrupt_transfer(transfer, state->handle, endpoint_address, buffer,
                                       (int)transfer_length, transfer_callback, pending, 0);
    }
    pending->next = state->pending;
    state->pending = pending;
    int rc = libusb_submit_transfer(transfer);
    if (rc != LIBUSB_SUCCESS) {
        remove_pending_locked(state, pending);
        pthread_mutex_unlock(&state->lock);
        libusb_free_transfer(transfer);
        free(pending);
        free(buffer);
        return usbip_status_from_libusb_error(rc);
    }
    pthread_mutex_unlock(&state->lock);
    return 0;
}

static int libusb_unlink(usb_backend *backend, uint32_t target_seqnum, uint32_t unlink_seqnum)
{
    usb_libusb_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    if (!state->claimed) {
        pthread_mutex_unlock(&state->lock);
        return 0;
    }
    libusb_pending_transfer *pending = state->pending;
    while (pending != NULL && pending->seqnum != target_seqnum) {
        pending = pending->next;
    }
    if (pending == NULL) {
        pthread_mutex_unlock(&state->lock);
        return 0;
    }
    if (pending->unlink_seqnum == 0) {
        pending->unlink_seqnum = unlink_seqnum;
    }
    int rc = libusb_cancel_transfer(pending->transfer);
    if (rc < 0 && rc != LIBUSB_ERROR_NOT_FOUND) {
        pending->unlink_seqnum = 0;
        pthread_mutex_unlock(&state->lock);
        return usbip_status_from_libusb_error(rc);
    }
    pthread_mutex_unlock(&state->lock);
    return 1;
}

static int libusb_describe_endpoint(usb_backend *backend, uint8_t address,
                                    usb_transfer_kind *kind_out)
{
    usb_libusb_state *state = backend->state;
    int found = 0;
    pthread_mutex_lock(&state->lock);
    for (int i = 0; i < state->endpoint_count; i++) {
        if (state->endpoints[i].address == address) {
            if (kind_out != NULL) {
                *kind_out = state->endpoints[i].kind;
            }
            found = 1;
            break;
        }
    }
    pthread_mutex_unlock(&state->lock);
    return found;
}

static int libusb_is_connected(usb_backend *backend)
{
    usb_libusb_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    int gone = state->device_gone;
    pthread_mutex_unlock(&state->lock);
    if (gone) {
        return 0;
    }
    libusb_device **devices = NULL;
    ssize_t device_count = libusb_get_device_list(state->context, &devices);
    if (device_count < 0) {
        return 1;
    }
    int found = 0;
    for (ssize_t i = 0; i < device_count; i++) {
        char busid[USBIP_BUSID_SIZE];
        build_busid(devices[i], busid);
        if (strcmp(busid, state->device.busid) != 0) {
            continue;
        }
        struct libusb_device_descriptor descriptor;
        if (libusb_get_device_descriptor(devices[i], &descriptor) == LIBUSB_SUCCESS &&
            steam_controller_is_allowed(descriptor.idVendor, descriptor.idProduct)) {
            found = 1;
            break;
        }
    }
    libusb_free_device_list(devices, 1);
    return found;
}

static void libusb_destroy(usb_backend *backend)
{
    usb_libusb_state *state = backend->state;
    int released = libusb_release(backend);
    pthread_mutex_lock(&state->lock);
    state->event_stop = 1;
    pthread_mutex_unlock(&state->lock);
    if (state->event_thread_started) {
        pthread_join(state->event_thread, NULL);
    }
    if (!released) {
        pthread_mutex_lock(&state->lock);
        if (state->pending == NULL && state->callback_active == 0) {
            close_handle_locked(state);
        }
        int unresolved = state->claimed || state->pending != NULL || state->callback_active > 0;
        pthread_mutex_unlock(&state->lock);
        if (unresolved) {
            /* libusb_close() is non-blocking and removes flying transfers from its list;
             * closing now would invalidate any late completion and free state still
             * referenced by pending callbacks. Leave the context allocated until process
             * exit instead of freeing it unsafely. */
            fprintf(stderr,
                    "padlink-share: libusb transfers still pending at shutdown; leaving %s "
                    "handle and context open for process exit\n",
                    state->device.busid);
            return;
        }
    }
    if (state->context != NULL) {
        libusb_exit(state->context);
    }
    pthread_cond_destroy(&state->drained);
    pthread_mutex_destroy(&state->lock);
    free(state);
    free(backend);
}

static const usb_backend_ops libusb_ops = {
    .claim = libusb_claim,
    .release = libusb_release,
    .submit = libusb_submit,
    .unlink = libusb_unlink,
    .describe_endpoint = libusb_describe_endpoint,
    .is_connected = libusb_is_connected,
    .set_callbacks = libusb_set_callbacks,
    .destroy = libusb_destroy,
};

int usb_libusb_list_controllers(usbip_device_info *devices, int capacity, int *count_out,
                                char *error, size_t error_cap)
{
    if (count_out != NULL) {
        *count_out = 0;
    }
    libusb_context *context = NULL;
    int rc = libusb_init(&context);
    if (rc != LIBUSB_SUCCESS) {
        snprintf(error, error_cap, "libusb_init failed: %s", libusb_strerror(rc));
        return -1;
    }
    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(context, &list);
    if (count < 0) {
        snprintf(error, error_cap, "libusb_get_device_list failed: %s",
                 libusb_strerror((int)count));
        libusb_exit(context);
        return -1;
    }
    int found = 0;
    int result = 0;
    for (ssize_t i = 0; i < count; i++) {
        struct libusb_device_descriptor descriptor;
        if (libusb_get_device_descriptor(list[i], &descriptor) != LIBUSB_SUCCESS) {
            continue;
        }
        if (!steam_controller_is_allowed(descriptor.idVendor, descriptor.idProduct)) {
            continue;
        }
        if (found >= capacity) {
            set_error(error, error_cap, "too many allowlisted controllers to list");
            result = -1;
            break;
        }
        usb_libusb_snapshot snapshot;
        rc = snapshot_from_device(list[i], &snapshot, error, error_cap);
        if (rc != 0) {
            result = -1;
            break;
        }
        if (devices != NULL) {
            devices[found] = snapshot.info;
        }
        found++;
    }
    libusb_free_device_list(list, 1);
    libusb_exit(context);
    if (result != 0) {
        return -1;
    }
    if (count_out != NULL) {
        *count_out = found;
    }
    return 0;
}

usb_backend *usb_libusb_backend_create(const char *busid, char *error, size_t error_cap)
{
    if (busid == NULL || busid[0] == '\0' || strlen(busid) >= USBIP_BUSID_SIZE) {
        if (error != NULL && error_cap > 0) {
            snprintf(error, error_cap, "busid must be 1 to %d bytes", USBIP_BUSID_SIZE - 1);
        }
        return NULL;
    }
    libusb_context *context = NULL;
    int rc = libusb_init(&context);
    if (rc != LIBUSB_SUCCESS) {
        snprintf(error, error_cap, "libusb_init failed: %s", libusb_strerror(rc));
        return NULL;
    }
    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(context, &list);
    if (count < 0) {
        snprintf(error, error_cap, "libusb_get_device_list failed: %s",
                 libusb_strerror((int)count));
        libusb_exit(context);
        return NULL;
    }
    libusb_device *selected = NULL;
    for (ssize_t i = 0; i < count; i++) {
        char candidate[USBIP_BUSID_SIZE];
        build_busid(list[i], candidate);
        if (strcmp(candidate, busid) == 0) {
            selected = list[i];
            break;
        }
    }
    if (selected == NULL) {
        snprintf(error, error_cap,
                 "no USB device with busid %s; run 'padlink-share list' to see allowlisted controllers",
                 busid);
        libusb_free_device_list(list, 1);
        libusb_exit(context);
        return NULL;
    }
    struct libusb_device_descriptor descriptor;
    rc = libusb_get_device_descriptor(selected, &descriptor);
    if (rc != LIBUSB_SUCCESS) {
        snprintf(error, error_cap, "libusb_get_device_descriptor failed: %s", libusb_strerror(rc));
        libusb_free_device_list(list, 1);
        libusb_exit(context);
        return NULL;
    }
    if (!steam_controller_is_allowed(descriptor.idVendor, descriptor.idProduct)) {
        snprintf(error, error_cap,
                 "device %s (%04x:%04x) is not allowlisted; run with --help for supported USB IDs",
                 busid, descriptor.idVendor, descriptor.idProduct);
        libusb_free_device_list(list, 1);
        libusb_exit(context);
        return NULL;
    }
    usb_libusb_snapshot snapshot;
    rc = snapshot_from_device(selected, &snapshot, error, error_cap);
    libusb_free_device_list(list, 1);
    if (rc != 0) {
        libusb_exit(context);
        return NULL;
    }

    usb_backend *backend = calloc(1, sizeof(*backend));
    usb_libusb_state *state = calloc(1, sizeof(*state));
    if (backend == NULL || state == NULL) {
        free(backend);
        free(state);
        libusb_exit(context);
        set_error(error, error_cap, "out of memory");
        return NULL;
    }
    pthread_mutex_init(&state->lock, NULL);
    pthread_cond_init(&state->drained, NULL);
    state->context = context;
    state->device = snapshot.info;
    state->endpoint_count = snapshot.endpoint_count;
    for (int i = 0; i < snapshot.endpoint_count; i++) {
        state->endpoints[i] = snapshot.endpoints[i];
    }
    if (pthread_create(&state->event_thread, NULL, event_thread_main, state) != 0) {
        set_error(error, error_cap, "could not start libusb event thread");
        pthread_cond_destroy(&state->drained);
        pthread_mutex_destroy(&state->lock);
        free(state);
        free(backend);
        libusb_exit(context);
        return NULL;
    }
    state->event_thread_started = 1;
    backend->ops = &libusb_ops;
    backend->state = state;
    backend->is_mock = 0;
    backend->name = "libusb backend";
    backend->device = snapshot.info;
    return backend;
}

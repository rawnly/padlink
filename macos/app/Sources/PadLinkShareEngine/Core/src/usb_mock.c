#include "usb_backend.h"
#include "steam_controller_allowlist.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct mock_pending {
    uint32_t seqnum;
    struct mock_pending *next;
} mock_pending;

typedef struct {
    usbip_device_info device;
    int unplug_after_ms;
    int claimed;
    int device_gone;
    struct timespec claimed_at;
    pthread_mutex_t lock;
    usb_complete_callback complete;
    void *callback_context;
    mock_pending *pending;
    int echo_length;
    uint8_t echo_data[16];
} usb_mock_state;

static long long monotonic_milliseconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long long)now.tv_sec * 1000LL + now.tv_nsec / 1000000LL;
}

static int mock_claim(usb_backend *backend, char *error, size_t error_cap)
{
    usb_mock_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    if (state->claimed) {
        pthread_mutex_unlock(&state->lock);
        if (error != NULL && error_cap > 0) {
            snprintf(error, error_cap, "mock device %s is already claimed", state->device.busid);
        }
        return -16; /* EBUSY */
    }
    if (state->device_gone) {
        pthread_mutex_unlock(&state->lock);
        if (error != NULL && error_cap > 0) {
            snprintf(error, error_cap, "mock device %s is unplugged", state->device.busid);
        }
        return -19; /* ENODEV */
    }
    state->claimed = 1;
    state->echo_length = 0;
    state->pending = NULL;
    clock_gettime(CLOCK_MONOTONIC, &state->claimed_at);
    pthread_mutex_unlock(&state->lock);
    return 0;
}

static void mock_free_pending(usb_mock_state *state)
{
    mock_pending *it = state->pending;
    while (it != NULL) {
        mock_pending *next = it->next;
        free(it);
        it = next;
    }
    state->pending = NULL;
}

static int mock_release(usb_backend *backend)
{
    usb_mock_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    if (!state->claimed) {
        pthread_mutex_unlock(&state->lock);
        return 1;
    }
    mock_free_pending(state);
    state->claimed = 0;
    state->echo_length = 0;
    state->complete = NULL;
    state->callback_context = NULL;
    pthread_mutex_unlock(&state->lock);
    return 1;
}

static void mock_set_callbacks(usb_backend *backend, usb_complete_callback complete, void *context)
{
    usb_mock_state *state = backend->state;
    pthread_mutex_lock(&state->lock);
    state->complete = complete;
    state->callback_context = context;
    pthread_mutex_unlock(&state->lock);
}

static int mock_submit(usb_backend *backend, const usb_submit_request *request)
{
    usb_mock_state *state = backend->state;
    usb_complete_callback complete = NULL;
    void *callback_context = NULL;
    int32_t status = 0;
    uint32_t actual = 0;
    uint8_t reply[64];
    const uint8_t *reply_data = NULL;
    int32_t num_packets = request->num_packets;

    pthread_mutex_lock(&state->lock);
    if (!state->claimed || state->device_gone) {
        pthread_mutex_unlock(&state->lock);
        return -19; /* ENODEV */
    }
    complete = state->complete;
    callback_context = state->callback_context;

    if (request->kind == USB_TRANSFER_CONTROL) {
        uint8_t request_type = request->setup[0];
        uint16_t length = (uint16_t)(request->setup[6] | (request->setup[7] << 8));
        if ((request_type & 0x80) != 0) {
            uint32_t count = length;
            if (count > sizeof(reply)) {
                count = (uint32_t)sizeof(reply);
            }
            for (uint32_t i = 0; i < count; i++) {
                reply[i] = (uint8_t)(0x40 + i);
            }
            reply_data = reply;
            actual = count;
        } else {
            uint32_t count = request->out_length;
            if (count > sizeof(state->echo_data)) {
                count = (uint32_t)sizeof(state->echo_data);
            }
            if (count > 0 && request->out_data != NULL) {
                memcpy(state->echo_data, request->out_data, count);
            }
            state->echo_length = (int)count;
            actual = (uint32_t)request->out_length;
        }
    } else if (request->endpoint_address == 0x81 && request->direction_in) {
        static const uint8_t idle_report[4] = {0x01, 0x00, 0x00, 0x00};
        const uint8_t *source = idle_report;
        uint32_t source_length = sizeof(idle_report);
        if (state->echo_length > 0) {
            source = state->echo_data;
            source_length = (uint32_t)state->echo_length;
        }
        uint32_t count = request->buffer_length;
        if (count > source_length) {
            count = source_length;
        }
        if (count > sizeof(reply)) {
            count = (uint32_t)sizeof(reply);
        }
        if (count > 0) {
            memcpy(reply, source, count);
        }
        reply_data = reply;
        actual = count;
    } else if (request->endpoint_address == 0x03 && !request->direction_in) {
        uint32_t count = request->out_length;
        if (count > sizeof(state->echo_data)) {
            count = (uint32_t)sizeof(state->echo_data);
        }
        if (count > 0 && request->out_data != NULL) {
            memcpy(state->echo_data, request->out_data, count);
        }
        state->echo_length = (int)count;
        actual = (uint32_t)request->out_length;
    } else if (request->endpoint_address == 0x82 && request->direction_in) {
        mock_pending *pending = calloc(1, sizeof(*pending));
        if (pending == NULL) {
            pthread_mutex_unlock(&state->lock);
            return -12; /* ENOMEM */
        }
        pending->seqnum = request->seqnum;
        pending->next = state->pending;
        state->pending = pending;
        pthread_mutex_unlock(&state->lock);
        return 0;
    } else {
        pthread_mutex_unlock(&state->lock);
        return -32; /* EPIPE */
    }
    pthread_mutex_unlock(&state->lock);

    if (complete != NULL) {
        complete(callback_context, USB_COMPLETION_SUBMIT, request->seqnum, status, reply_data,
                 actual, num_packets);
    }
    return 0;
}

static int mock_unlink(usb_backend *backend, uint32_t target_seqnum, uint32_t unlink_seqnum)
{
    usb_mock_state *state = backend->state;
    usb_complete_callback complete = NULL;
    void *callback_context = NULL;
    int found = 0;

    pthread_mutex_lock(&state->lock);
    mock_pending **link = &state->pending;
    while (*link != NULL) {
        if ((*link)->seqnum == target_seqnum) {
            mock_pending *removed = *link;
            *link = removed->next;
            free(removed);
            found = 1;
            complete = state->complete;
            callback_context = state->callback_context;
            break;
        }
        link = &(*link)->next;
    }
    pthread_mutex_unlock(&state->lock);

    if (!found) {
        return 0;
    }
    if (complete != NULL) {
        complete(callback_context, USB_COMPLETION_UNLINK, unlink_seqnum, -104, NULL, 0, 0);
    }
    return 1;
}

static int mock_describe_endpoint(usb_backend *backend, uint8_t address, usb_transfer_kind *kind_out)
{
    (void)backend;
    if (address == 0x81 || address == 0x82 || address == 0x03) {
        if (kind_out != NULL) {
            *kind_out = USB_TRANSFER_INTERRUPT;
        }
        return 1;
    }
    return 0;
}

static int mock_is_connected(usb_backend *backend)
{
    usb_mock_state *state = backend->state;
    int connected = 1;
    pthread_mutex_lock(&state->lock);
    if (state->device_gone) {
        connected = 0;
    } else if (state->claimed && state->unplug_after_ms >= 0) {
        long long claimed_at = (long long)state->claimed_at.tv_sec * 1000LL +
                               state->claimed_at.tv_nsec / 1000000LL;
        if (monotonic_milliseconds() - claimed_at >= state->unplug_after_ms) {
            state->device_gone = 1;
            connected = 0;
        }
    }
    pthread_mutex_unlock(&state->lock);
    return connected;
}

static void mock_destroy(usb_backend *backend)
{
    usb_mock_state *state = backend->state;
    mock_release(backend);
    pthread_mutex_destroy(&state->lock);
    free(state);
    free(backend);
}

static const usb_backend_ops mock_ops = {
    .claim = mock_claim,
    .release = mock_release,
    .submit = mock_submit,
    .unlink = mock_unlink,
    .describe_endpoint = mock_describe_endpoint,
    .is_connected = mock_is_connected,
    .set_callbacks = mock_set_callbacks,
    .destroy = mock_destroy,
};

usb_backend *usb_mock_backend_create(const char *busid, int unplug_after_ms, char *error,
                                     size_t error_cap)
{
    if (busid == NULL || busid[0] == '\0' || strlen(busid) >= USBIP_BUSID_SIZE) {
        if (error != NULL && error_cap > 0) {
            snprintf(error, error_cap, "busid must be 1 to %d bytes", USBIP_BUSID_SIZE - 1);
        }
        return NULL;
    }
    usb_backend *backend = calloc(1, sizeof(*backend));
    usb_mock_state *state = calloc(1, sizeof(*state));
    if (backend == NULL || state == NULL) {
        free(backend);
        free(state);
        if (error != NULL && error_cap > 0) {
            snprintf(error, error_cap, "out of memory");
        }
        return NULL;
    }
    pthread_mutex_init(&state->lock, NULL);
    state->unplug_after_ms = unplug_after_ms;

    snprintf(state->device.path, sizeof(state->device.path), "/sys/devices/padlink/%s", busid);
    snprintf(state->device.busid, sizeof(state->device.busid), "%s", busid);
    state->device.busnum = 1;
    state->device.devnum = 2;
    state->device.speed = USBIP_SPEED_HIGH;
    state->device.vendor_id = STEAM_CONTROLLER_VENDOR_ID;
    state->device.product_id = STEAM_CONTROLLER_WIRED_PRODUCT_ID;
    state->device.bcd_device = 0x0110;
    state->device.device_class = 0;
    state->device.device_subclass = 0;
    state->device.device_protocol = 0;
    state->device.configuration_value = 1;
    state->device.num_configurations = 1;
    state->device.num_interfaces = 1;
    state->device.interfaces[0].interface_class = 3; /* HID */
    state->device.interfaces[0].interface_subclass = 0;
    state->device.interfaces[0].interface_protocol = 0;

    backend->ops = &mock_ops;
    backend->state = state;
    backend->is_mock = 1;
    backend->name = "mock backend";
    backend->device = state->device;
    return backend;
}

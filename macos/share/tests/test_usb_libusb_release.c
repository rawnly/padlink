#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "fake_libusb.h"
#include "../src/usb_libusb.c"

static int failures = 0;

#define CHECK(condition)                                                                   \
    do {                                                                                   \
        if (!(condition)) {                                                                \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition);           \
            failures++;                                                                    \
        }                                                                                  \
    } while (0)

static int test_complete_calls;
static int fake_handle_storage;

static void test_complete(void *context, usb_completion_kind kind, uint32_t seqnum,
                          int32_t status, const uint8_t *data, size_t actual_length,
                          int32_t num_packets)
{
    (void)context;
    (void)kind;
    (void)seqnum;
    (void)status;
    (void)data;
    (void)actual_length;
    (void)num_packets;
    test_complete_calls++;
}

static long long monotonic_milliseconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long long)now.tv_sec * 1000LL + now.tv_nsec / 1000000LL;
}

static void sleep_milliseconds(long milliseconds)
{
    struct timespec pause = {milliseconds / 1000, (milliseconds % 1000) * 1000000L};
    nanosleep(&pause, NULL);
}

static void setup_state(usb_backend *backend, usb_libusb_state *state, int with_pending,
                        libusb_pending_transfer **pending_out,
                        struct libusb_transfer **transfer_out)
{
    memset(backend, 0, sizeof(*backend));
    memset(state, 0, sizeof(*state));
    pthread_mutex_init(&state->lock, NULL);
    pthread_cond_init(&state->drained, NULL);
    snprintf(state->device.busid, sizeof(state->device.busid), "0-1");
    state->handle = (libusb_device_handle *)(void *)&fake_handle_storage;
    state->claimed = 1;
    state->claimed_interface_count = 1;
    state->claimed_interfaces[0] = 3;
    state->complete = test_complete;
    state->callback_context = (void *)0x1;
    backend->state = state;

    if (pending_out != NULL) {
        *pending_out = NULL;
    }
    if (transfer_out != NULL) {
        *transfer_out = NULL;
    }
    if (!with_pending) {
        return;
    }

    libusb_pending_transfer *pending = calloc(1, sizeof(*pending));
    struct libusb_transfer *transfer = calloc(1, sizeof(*transfer));
    uint8_t *buffer = calloc(1, 8);
    if (pending == NULL || transfer == NULL || buffer == NULL) {
        fprintf(stderr, "out of memory in test setup\n");
        exit(1);
    }
    pending->state = state;
    pending->transfer = transfer;
    pending->buffer = buffer;
    pending->seqnum = 0x100;
    pending->requested_length = 8;
    pending->direction_in = 1;
    pending->kind = USB_TRANSFER_INTERRUPT;
    transfer->user_data = pending;
    transfer->buffer = buffer;
    transfer->length = 8;
    transfer->status = LIBUSB_TRANSFER_CANCELLED;
    transfer->actual_length = 0;
    transfer->callback = transfer_callback;
    state->pending = pending;
    if (pending_out != NULL) {
        *pending_out = pending;
    }
    if (transfer_out != NULL) {
        *transfer_out = transfer;
    }
}

static void teardown_state(usb_libusb_state *state)
{
    pthread_cond_destroy(&state->drained);
    pthread_mutex_destroy(&state->lock);
}

static void test_cancel_callback_wakes_release_promptly(void)
{
    usb_backend backend;
    usb_libusb_state state;
    libusb_pending_transfer *pending = NULL;
    struct libusb_transfer *transfer = NULL;
    fake_libusb_reset();
    fake_libusb_set_cancel_delay_ms(20);
    test_complete_calls = 0;
    setup_state(&backend, &state, 1, &pending, &transfer);

    long long started = monotonic_milliseconds();
    int released = libusb_release(&backend);
    long long elapsed = monotonic_milliseconds() - started;

    CHECK(released == 1);
    CHECK(elapsed < 700);
    CHECK(fake_libusb_cancel_calls() == 1);
    CHECK(fake_libusb_close_calls() == 1);
    CHECK(fake_libusb_release_interface_calls() == 1);
    CHECK(fake_libusb_last_closed_handle() == (void *)&fake_handle_storage);
    CHECK(state.pending == NULL);
    CHECK(state.callback_active == 0);
    CHECK(state.claimed == 0);
    CHECK(state.handle == NULL);
    CHECK(state.complete == NULL);
    CHECK(state.callback_context == NULL);
    CHECK(test_complete_calls == 0);
    CHECK(fake_libusb_join_cancel_threads() == 0);
    (void)pending;
    (void)transfer;
    teardown_state(&state);
}

static void test_timeout_defers_close_until_drain(void)
{
    usb_backend backend;
    usb_libusb_state state;
    libusb_pending_transfer *pending = NULL;
    struct libusb_transfer *transfer = NULL;
    fake_libusb_reset();
    test_complete_calls = 0;
    setup_state(&backend, &state, 1, &pending, &transfer);

    long long started = monotonic_milliseconds();
    int released = libusb_release(&backend);
    long long elapsed = monotonic_milliseconds() - started;

    CHECK(released == 0);
    CHECK(elapsed >= 800);
    CHECK(elapsed < 3000);
    CHECK(fake_libusb_cancel_calls() == 1);
    CHECK(fake_libusb_close_calls() == 0);
    CHECK(fake_libusb_release_interface_calls() == 0);
    CHECK(state.claimed == 1);
    CHECK(state.releasing == 1);
    CHECK(state.release_deferred == 1);
    CHECK(state.handle == (libusb_device_handle *)(void *)&fake_handle_storage);
    CHECK(state.pending == pending);
    CHECK(state.complete == NULL);
    CHECK(state.callback_context == NULL);

    long long second_started = monotonic_milliseconds();
    CHECK(libusb_release(&backend) == 0);
    CHECK(monotonic_milliseconds() - second_started < 100);
    CHECK(fake_libusb_cancel_calls() == 1);

    /* Late cancellation completion frees the transfer; the event loop then closes. */
    transfer_callback(transfer);
    CHECK(state.pending == NULL);
    CHECK(state.callback_active == 0);
    CHECK(fake_libusb_close_calls() == 0);
    CHECK(fake_libusb_free_transfer_calls() == 1);

    finish_deferred_release(&state);
    CHECK(fake_libusb_close_calls() == 1);
    CHECK(fake_libusb_release_interface_calls() == 1);
    CHECK(fake_libusb_last_closed_handle() == (void *)&fake_handle_storage);
    CHECK(state.claimed == 0);
    CHECK(state.releasing == 0);
    CHECK(state.release_deferred == 0);
    CHECK(state.handle == NULL);

    finish_deferred_release(&state);
    CHECK(fake_libusb_close_calls() == 1);
    teardown_state(&state);
}

static void *finish_active_callback(void *argument)
{
    usb_libusb_state *state = argument;
    for (;;) {
        pthread_mutex_lock(&state->lock);
        int started = state->releasing;
        pthread_mutex_unlock(&state->lock);
        if (started) {
            break;
        }
        sleep_milliseconds(2);
    }
    sleep_milliseconds(80);
    pthread_mutex_lock(&state->lock);
    state->callback_active--;
    pthread_cond_broadcast(&state->drained);
    pthread_mutex_unlock(&state->lock);
    return NULL;
}

static void test_release_waits_for_active_callback(void)
{
    usb_backend backend;
    usb_libusb_state state;
    fake_libusb_reset();
    test_complete_calls = 0;
    setup_state(&backend, &state, 0, NULL, NULL);
    state.callback_active = 1;

    pthread_t helper;
    CHECK(pthread_create(&helper, NULL, finish_active_callback, &state) == 0);
    long long started = monotonic_milliseconds();
    int released = libusb_release(&backend);
    long long elapsed = monotonic_milliseconds() - started;
    CHECK(pthread_join(helper, NULL) == 0);

    CHECK(released == 1);
    CHECK(elapsed >= 50);
    CHECK(state.callback_active == 0);
    CHECK(fake_libusb_close_calls() == 1);
    CHECK(state.claimed == 0);
    CHECK(state.handle == NULL);
    teardown_state(&state);
}

int main(void)
{
    test_cancel_callback_wakes_release_promptly();
    test_timeout_defers_close_until_drain();
    test_release_waits_for_active_callback();
    if (failures != 0) {
        fprintf(stderr, "test_usb_libusb_release: %d check(s) failed\n", failures);
        return 1;
    }
    puts("test_usb_libusb_release: ok");
    return 0;
}

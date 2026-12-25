#include "fake_libusb.h"
#include "libusb.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MAX_CANCEL_THREADS 16

static int close_calls;
static int release_interface_calls;
static int cancel_calls;
static int free_transfer_calls;
static void *last_closed_handle;
static int cancel_delay_ms = -1;
static pthread_t cancel_threads[MAX_CANCEL_THREADS];
static int cancel_thread_count;
static pthread_mutex_t cancel_threads_lock = PTHREAD_MUTEX_INITIALIZER;

typedef struct {
    struct libusb_transfer *transfer;
    int delay_ms;
} cancel_job;

void fake_libusb_reset(void)
{
    close_calls = 0;
    release_interface_calls = 0;
    cancel_calls = 0;
    free_transfer_calls = 0;
    last_closed_handle = NULL;
    cancel_delay_ms = -1;
}

void fake_libusb_set_cancel_delay_ms(int delay_ms)
{
    cancel_delay_ms = delay_ms;
}

int fake_libusb_close_calls(void)
{
    return close_calls;
}

int fake_libusb_release_interface_calls(void)
{
    return release_interface_calls;
}

int fake_libusb_cancel_calls(void)
{
    return cancel_calls;
}

int fake_libusb_free_transfer_calls(void)
{
    return free_transfer_calls;
}

void *fake_libusb_last_closed_handle(void)
{
    return last_closed_handle;
}

static void *cancel_worker(void *argument)
{
    cancel_job *job = argument;
    if (job->delay_ms > 0) {
        struct timespec pause = {job->delay_ms / 1000, (long)(job->delay_ms % 1000) * 1000000L};
        nanosleep(&pause, NULL);
    }
    struct libusb_transfer *transfer = job->transfer;
    free(job);
    if (transfer->callback != NULL) {
        transfer->callback(transfer);
    }
    return NULL;
}

int fake_libusb_join_cancel_threads(void)
{
    for (;;) {
        pthread_mutex_lock(&cancel_threads_lock);
        if (cancel_thread_count == 0) {
            pthread_mutex_unlock(&cancel_threads_lock);
            return 0;
        }
        pthread_t thread = cancel_threads[--cancel_thread_count];
        pthread_mutex_unlock(&cancel_threads_lock);
        if (pthread_join(thread, NULL) != 0) {
            return -1;
        }
    }
}

int libusb_init(libusb_context **ctx)
{
    if (ctx != NULL) {
        *ctx = NULL;
    }
    return 0;
}

void libusb_exit(libusb_context *ctx)
{
    (void)ctx;
}

const char *libusb_strerror(int errcode)
{
    (void)errcode;
    return "fake libusb error";
}

ssize_t libusb_get_device_list(libusb_context *ctx, libusb_device ***list)
{
    (void)ctx;
    if (list != NULL) {
        *list = NULL;
    }
    return 0;
}

void libusb_free_device_list(libusb_device **list, int unref_devices)
{
    (void)list;
    (void)unref_devices;
}

int libusb_get_device_descriptor(libusb_device *dev, struct libusb_device_descriptor *desc)
{
    (void)dev;
    (void)desc;
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

int libusb_get_port_numbers(libusb_device *dev, uint8_t *port_numbers, int port_numbers_len)
{
    (void)dev;
    (void)port_numbers;
    (void)port_numbers_len;
    return 0;
}

uint8_t libusb_get_bus_number(libusb_device *dev)
{
    (void)dev;
    return 0;
}

uint8_t libusb_get_device_address(libusb_device *dev)
{
    (void)dev;
    return 0;
}

int libusb_get_device_speed(libusb_device *dev)
{
    (void)dev;
    return LIBUSB_SPEED_HIGH;
}

int libusb_get_active_config_descriptor(libusb_device *dev,
                                        struct libusb_config_descriptor **config)
{
    (void)dev;
    if (config != NULL) {
        *config = NULL;
    }
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

void libusb_free_config_descriptor(struct libusb_config_descriptor *config)
{
    (void)config;
}

int libusb_open(libusb_device *dev, libusb_device_handle **dev_handle)
{
    (void)dev;
    if (dev_handle != NULL) {
        *dev_handle = NULL;
    }
    return LIBUSB_ERROR_NOT_SUPPORTED;
}

void libusb_close(libusb_device_handle *dev_handle)
{
    close_calls++;
    last_closed_handle = dev_handle;
}

int libusb_set_auto_detach_kernel_driver(libusb_device_handle *dev_handle, int enable)
{
    (void)dev_handle;
    (void)enable;
    return 0;
}

int libusb_claim_interface(libusb_device_handle *dev_handle, int interface_number)
{
    (void)dev_handle;
    (void)interface_number;
    return 0;
}

int libusb_release_interface(libusb_device_handle *dev_handle, int interface_number)
{
    (void)dev_handle;
    (void)interface_number;
    release_interface_calls++;
    return 0;
}

struct libusb_transfer *libusb_alloc_transfer(int iso_packets)
{
    if (iso_packets != 0) {
        return NULL;
    }
    return calloc(1, sizeof(struct libusb_transfer));
}

void libusb_free_transfer(struct libusb_transfer *transfer)
{
    free_transfer_calls++;
    free(transfer);
}

int libusb_submit_transfer(struct libusb_transfer *transfer)
{
    (void)transfer;
    return 0;
}

int libusb_cancel_transfer(struct libusb_transfer *transfer)
{
    cancel_calls++;
    if (cancel_delay_ms < 0) {
        return 0;
    }
    cancel_job *job = calloc(1, sizeof(*job));
    if (job == NULL) {
        return LIBUSB_ERROR_NO_MEM;
    }
    job->transfer = transfer;
    job->delay_ms = cancel_delay_ms;
    pthread_t thread;
    if (pthread_create(&thread, NULL, cancel_worker, job) != 0) {
        free(job);
        return LIBUSB_ERROR_OTHER;
    }
    pthread_mutex_lock(&cancel_threads_lock);
    if (cancel_thread_count < MAX_CANCEL_THREADS) {
        cancel_threads[cancel_thread_count++] = thread;
        pthread_mutex_unlock(&cancel_threads_lock);
    } else {
        pthread_mutex_unlock(&cancel_threads_lock);
        pthread_detach(thread);
    }
    return 0;
}

int libusb_handle_events_timeout_completed(libusb_context *ctx, struct timeval *tv,
                                           int *completed)
{
    (void)ctx;
    (void)tv;
    (void)completed;
    return 0;
}

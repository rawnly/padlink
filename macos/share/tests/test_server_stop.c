#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "usb_backend.h"
#include "usbip_server.h"

static int failures = 0;

#define CHECK(condition)                                                                   \
    do {                                                                                   \
        if (!(condition)) {                                                                \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition);           \
            failures++;                                                                    \
        }                                                                                  \
    } while (0)

static pthread_mutex_t log_lock = PTHREAD_MUTEX_INITIALIZER;
static char captured_log[4096];

static void capture_log(void *context, const char *line)
{
    (void)context;
    pthread_mutex_lock(&log_lock);
    size_t used = strlen(captured_log);
    if (used + strlen(line) + 2 < sizeof(captured_log)) {
        snprintf(captured_log + used, sizeof(captured_log) - used, "%s\n", line);
    }
    pthread_mutex_unlock(&log_lock);
}

static void *run_server(void *argument)
{
    usbip_server *server = argument;
    return (void *)(intptr_t)usbip_server_run(server);
}

int main(void)
{
    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(listen_fd >= 0);
    if (listen_fd < 0) {
        return 1;
    }
    int one = 1;
    setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    CHECK(bind(listen_fd, (struct sockaddr *)(void *)&address, sizeof(address)) == 0);
    CHECK(listen(listen_fd, 4) == 0);

    char error[256] = {0};
    usb_backend *backend = usb_mock_backend_create("1-1", -1, error, sizeof(error));
    CHECK(backend != NULL);
    if (backend == NULL) {
        close(listen_fd);
        return 1;
    }
    usbip_server *server = usbip_server_create(listen_fd, "127.0.0.1", backend, "Stop Test");
    CHECK(server != NULL);
    if (server == NULL) {
        backend->ops->destroy(backend);
        close(listen_fd);
        return 1;
    }
    usbip_server_set_log_callback(server, capture_log, NULL);

    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, run_server, server) == 0);
    usleep(100000);
    usbip_server_request_stop(server, "app stop requested");
    void *result = NULL;
    CHECK(pthread_join(thread, &result) == 0);
    CHECK((intptr_t)result == 0);
    pthread_mutex_lock(&log_lock);
    CHECK(strstr(captured_log, "padlink-share: stopped (app stop requested)") != NULL);
    pthread_mutex_unlock(&log_lock);

    usbip_server_destroy(server);
    backend->ops->destroy(backend);
    if (failures > 0) {
        fprintf(stderr, "test_server_stop: %d failure(s)\n", failures);
        return 1;
    }
    printf("test_server_stop: ok\n");
    return 0;
}

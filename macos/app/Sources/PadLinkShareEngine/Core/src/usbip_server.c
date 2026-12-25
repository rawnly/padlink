#include "usbip_server.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "share_listen_address.h"
#include "steam_controller_allowlist.h"
#include "usbip_wire.h"

#define HANDSHAKE_TIMEOUT_SECONDS 2
#define SEND_TIMEOUT_SECONDS 5
/* Leaves headroom for the Windows client's discovery burst while bounding worker threads. */
#define MAX_CONCURRENT_CONNECTIONS 128

static volatile sig_atomic_t g_signal_stop = 0;

void usbip_server_handle_signal(int signal_number)
{
    (void)signal_number;
    g_signal_stop = 1;
}

typedef struct usbip_server {
    int listen_fd;
    usb_backend *backend;
    usbip_device_info device;
    char share_name[USBIP_INFO_NAME_LIMIT + 1];
    char listen_ip[INET_ADDRSTRLEN];
    pthread_mutex_t lock;
    pthread_cond_t idle_cond;
    int importer_active;
    int active_import_fd;
    int active_connections;
    int stopping;
    char stop_reason[64];
    usbip_log_callback log_callback;
    void *log_context;
} usbip_server;

typedef struct {
    usbip_server *server;
    int fd;
} connection_args;

typedef struct {
    usbip_server *server;
    int fd;
    char peer[INET_ADDRSTRLEN];
    pthread_mutex_t lock;
    int active;
} import_session;

static void log_message(usbip_server *server, const char *format, ...)
{
    char line[1024];
    va_list args;
    va_start(args, format);
    int written = snprintf(line, sizeof(line), "padlink-share: ");
    if (written < 0) {
        written = 0;
    }
    if ((size_t)written < sizeof(line)) {
        int body = vsnprintf(line + (size_t)written, sizeof(line) - (size_t)written, format, args);
        if (body < 0) {
            line[written] = '\0';
        }
    }
    va_end(args);
    usbip_log_callback callback = server != NULL ? server->log_callback : NULL;
    if (callback != NULL) {
        callback(server->log_context, line);
        return;
    }
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
}

static const char *backend_label(const usb_backend *backend)
{
    if (backend->name != NULL && backend->name[0] != '\0') {
        return backend->name;
    }
    return backend->is_mock ? "mock backend" : "libusb backend";
}

static int send_all(int fd, const uint8_t *data, size_t length)
{
    size_t sent = 0;
    while (sent < length) {
        ssize_t result = send(fd, data + sent, length - sent, 0);
        if (result < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (result == 0) {
            return -1;
        }
        sent += (size_t)result;
    }
    return 0;
}

/* Returns 1 when all bytes arrived, 0 on EOF, -1 on error/timeout. */
static int recv_exact(int fd, uint8_t *data, size_t length)
{
    size_t received = 0;
    while (received < length) {
        ssize_t result = recv(fd, data + received, length - received, 0);
        if (result < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (result == 0) {
            return received == 0 ? 0 : -1;
        }
        received += (size_t)result;
    }
    return 1;
}

static void describe_peer(int fd, char out[INET_ADDRSTRLEN])
{
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    if (getpeername(fd, (struct sockaddr *)(void *)&address, &length) == 0 &&
        address.sin_family == AF_INET &&
        inet_ntop(AF_INET, &address.sin_addr, out, INET_ADDRSTRLEN) != NULL) {
        return;
    }
    snprintf(out, INET_ADDRSTRLEN, "unknown");
}

/* Returns 1 and fills out only when the connected peer is IPv4 in the same scopes as --listen. */
static int peer_address_allowed(int fd, char out[INET_ADDRSTRLEN])
{
    struct sockaddr_storage address;
    socklen_t length = sizeof(address);
    memset(&address, 0, sizeof(address));
    snprintf(out, INET_ADDRSTRLEN, "unknown");
    if (getpeername(fd, (struct sockaddr *)(void *)&address, &length) != 0 ||
        address.ss_family != AF_INET) {
        return 0;
    }
    const struct sockaddr_in *ipv4 = (const struct sockaddr_in *)(const void *)&address;
    if (inet_ntop(AF_INET, &ipv4->sin_addr, out, INET_ADDRSTRLEN) == NULL) {
        snprintf(out, INET_ADDRSTRLEN, "unknown");
        return 0;
    }
    return share_peer_address_allowed((const struct sockaddr *)(const void *)&address, length);
}

static void configure_client_socket(int fd)
{
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct timeval receive_timeout = {HANDSHAKE_TIMEOUT_SECONDS, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receive_timeout, sizeof(receive_timeout));
    struct timeval send_timeout = {SEND_TIMEOUT_SECONDS, 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send_timeout, sizeof(send_timeout));
}

static void server_begin_stop(usbip_server *server, const char *reason)
{
    pthread_mutex_lock(&server->lock);
    if (!server->stopping) {
        server->stopping = 1;
        snprintf(server->stop_reason, sizeof(server->stop_reason), "%s", reason);
        if (server->active_import_fd >= 0) {
            shutdown(server->active_import_fd, SHUT_RDWR);
        }
    }
    pthread_mutex_unlock(&server->lock);
}

static void session_write_locked(import_session *session, const uint8_t *header, size_t header_length,
                                 const uint8_t *body, size_t body_length)
{
    if (!session->active || session->fd < 0) {
        return;
    }
    if (send_all(session->fd, header, header_length) != 0 ||
        (body != NULL && body_length > 0 && send_all(session->fd, body, body_length) != 0)) {
        shutdown(session->fd, SHUT_RDWR);
    }
}

static void session_send_ret_submit(import_session *session, uint32_t seqnum, int32_t status,
                                    uint32_t actual_length, int32_t num_packets,
                                    const uint8_t *data, size_t data_length)
{
    uint8_t header[USBIP_HEADER_SIZE];
    size_t header_length = usbip_encode_ret_submit(seqnum, status, actual_length, num_packets, header);
    pthread_mutex_lock(&session->lock);
    session_write_locked(session, header, header_length, data, data_length);
    pthread_mutex_unlock(&session->lock);
}

static void session_send_ret_unlink(import_session *session, uint32_t seqnum, int32_t status)
{
    uint8_t header[USBIP_HEADER_SIZE];
    size_t header_length = usbip_encode_ret_unlink(seqnum, status, header);
    pthread_mutex_lock(&session->lock);
    session_write_locked(session, header, header_length, NULL, 0);
    pthread_mutex_unlock(&session->lock);
}

static void session_complete(void *context, usb_completion_kind kind, uint32_t seqnum,
                             int32_t status, const uint8_t *data, size_t actual_length,
                             int32_t num_packets)
{
    import_session *session = context;
    if (kind == USB_COMPLETION_UNLINK) {
        session_send_ret_unlink(session, seqnum, status);
        return;
    }
    if (actual_length > USBIP_MAX_TRANSFER_BYTES) {
        actual_length = USBIP_MAX_TRANSFER_BYTES;
    }
    size_t body_length = data != NULL ? actual_length : 0;
    session_send_ret_submit(session, seqnum, status, (uint32_t)actual_length, num_packets, data,
                            body_length);
}

static void session_handle_submit(import_session *session, const usbip_command *command,
                                  const uint8_t *out_data, size_t out_length)
{
    usb_backend *backend = session->server->backend;
    usb_submit_request request;
    memset(&request, 0, sizeof(request));
    request.seqnum = command->seqnum;
    request.num_packets = command->num_packets;
    request.buffer_length = command->buffer_length;
    request.out_data = out_data;
    request.out_length = out_length;

    if ((command->num_packets != 0 && command->num_packets != -1) ||
        command->direction > USBIP_DIR_IN) {
        session_send_ret_submit(session, command->seqnum, -22, 0, command->num_packets, NULL, 0);
        return;
    }

    if (command->endpoint == 0) {
        uint8_t request_type = command->setup[0];
        uint8_t request_code = command->setup[1];
        uint16_t w_length = (uint16_t)(command->setup[6] | (command->setup[7] << 8));
        /* The controller is already configured on macOS; Windows still sends SET_CONFIGURATION. */
        if (request_type == 0x00 && request_code == 0x09 && w_length == 0) {
            session_send_ret_submit(session, command->seqnum, 0, 0, command->num_packets, NULL, 0);
            return;
        }
        request.kind = USB_TRANSFER_CONTROL;
        request.direction_in = (request_type & 0x80) != 0;
        request.endpoint_address = 0;
        memcpy(request.setup, command->setup, 8);
    } else {
        if (command->endpoint > 0x0F) {
            session_send_ret_submit(session, command->seqnum, -32, 0, command->num_packets, NULL, 0);
            return;
        }
        uint8_t endpoint_address =
            (uint8_t)((command->endpoint & 0x0F) |
                      (command->direction == USBIP_DIR_IN ? 0x80 : 0x00));
        usb_transfer_kind kind = USB_TRANSFER_CONTROL;
        if (!backend->ops->describe_endpoint(backend, endpoint_address, &kind)) {
            session_send_ret_submit(session, command->seqnum, -32, 0, command->num_packets, NULL, 0);
            return;
        }
        if (kind == USB_TRANSFER_ISOCHRONOUS || kind == USB_TRANSFER_CONTROL) {
            session_send_ret_submit(session, command->seqnum, -22, 0, command->num_packets, NULL, 0);
            return;
        }
        request.kind = kind;
        request.direction_in = command->direction == USBIP_DIR_IN;
        request.endpoint_address = endpoint_address;
    }

    int status = backend->ops->submit(backend, &request);
    if (status < 0) {
        session_send_ret_submit(session, command->seqnum, status, 0, command->num_packets, NULL, 0);
    }
}

static void session_handle_unlink(import_session *session, const usbip_command *command)
{
    int status = session->server->backend->ops->unlink(session->server->backend,
                                                       command->unlink_seqnum, command->seqnum);
    if (status == 1) {
        /* The backend completion delivers RET_UNLINK once cancellation settles. */
        return;
    }
    session_send_ret_unlink(session, command->seqnum, status < 0 ? status : 0);
}

static void session_read_loop(import_session *session)
{
    int fd = session->fd;
    uint8_t raw[USBIP_HEADER_SIZE];
    for (;;) {
        int result = recv_exact(fd, raw, sizeof(raw));
        if (result != 1) {
            break;
        }
        usbip_command command;
        if (usbip_decode_command(raw, &command) != 0) {
            log_message(session->server, "unknown USB/IP command in session, closing");
            break;
        }
        if (command.command == USBIP_CMD_SUBMIT) {
            uint8_t *out_data = NULL;
            uint32_t out_length = 0;
            if (command.direction == USBIP_DIR_OUT && command.buffer_length > 0) {
                if (command.buffer_length > USBIP_MAX_TRANSFER_BYTES) {
                    session_send_ret_submit(session, command.seqnum, -22, 0, command.num_packets,
                                            NULL, 0);
                    break;
                }
                out_data = malloc(command.buffer_length);
                if (out_data == NULL) {
                    session_send_ret_submit(session, command.seqnum, -12, 0, command.num_packets,
                                            NULL, 0);
                    break;
                }
                if (recv_exact(fd, out_data, command.buffer_length) != 1) {
                    free(out_data);
                    break;
                }
                out_length = command.buffer_length;
            }
            session_handle_submit(session, &command, out_data, out_length);
            free(out_data);
        } else {
            session_handle_unlink(session, &command);
        }
    }
}

static void server_release_device(usbip_server *server)
{
    if (server->backend->ops->release(server->backend)) {
        log_message(server, "released device %s", server->device.busid);
    } else {
        log_message(server, "device %s release deferred until cancelled transfers drain", server->device.busid);
    }
}

static void import_cleanup(usbip_server *server, import_session *session)
{
    pthread_mutex_lock(&session->lock);
    session->active = 0;
    int fd = session->fd;
    session->fd = -1;
    pthread_mutex_unlock(&session->lock);
    if (fd >= 0) {
        shutdown(fd, SHUT_RDWR);
    }
    server_release_device(server);
    pthread_mutex_lock(&server->lock);
    server->importer_active = 0;
    server->active_import_fd = -1;
    pthread_cond_broadcast(&server->idle_cond);
    pthread_mutex_unlock(&server->lock);
}

static void handle_import(usbip_server *server, int fd, const char *peer)
{
    uint8_t raw_busid[USBIP_BUSID_SIZE];
    if (recv_exact(fd, raw_busid, sizeof(raw_busid)) != 1) {
        return;
    }
    char requested[USBIP_BUSID_SIZE + 1];
    memcpy(requested, raw_busid, USBIP_BUSID_SIZE);
    requested[USBIP_BUSID_SIZE] = '\0';

    int present = server->backend->ops->is_connected(server->backend);
    pthread_mutex_lock(&server->lock);
    if (server->stopping) {
        pthread_mutex_unlock(&server->lock);
        return;
    }
    if (strcmp(requested, server->device.busid) != 0 || !present) {
        pthread_mutex_unlock(&server->lock);
        uint8_t reply[8];
        usbip_put_u16(reply, USBIP_VERSION);
        usbip_put_u16(reply + 2, USBIP_OP_REP_IMPORT);
        usbip_put_u32(reply + 4, 1);
        send_all(fd, reply, sizeof(reply));
        log_message(server, "import refused for busid '%s' from %s (not found or unplugged)", requested, peer);
        return;
    }
    if (server->importer_active) {
        pthread_mutex_unlock(&server->lock);
        uint8_t reply[8];
        usbip_put_u16(reply, USBIP_VERSION);
        usbip_put_u16(reply + 2, USBIP_OP_REP_IMPORT);
        usbip_put_u32(reply + 4, 1);
        send_all(fd, reply, sizeof(reply));
        log_message(server, "import refused for %s from %s (another client is attached)", requested, peer);
        return;
    }
    server->importer_active = 1;
    server->active_import_fd = fd;
    pthread_mutex_unlock(&server->lock);

    char claim_error[512] = {0};
    int claim_status = server->backend->ops->claim(server->backend, claim_error, sizeof(claim_error));
    if (claim_status != 0) {
        pthread_mutex_lock(&server->lock);
        server->importer_active = 0;
        server->active_import_fd = -1;
        pthread_cond_broadcast(&server->idle_cond);
        pthread_mutex_unlock(&server->lock);
        uint8_t reply[8];
        usbip_put_u16(reply, USBIP_VERSION);
        usbip_put_u16(reply + 2, USBIP_OP_REP_IMPORT);
        usbip_put_u32(reply + 4, 1);
        send_all(fd, reply, sizeof(reply));
        log_message(server, "claim failed for %s from %s: %s", server->device.busid, peer,
                    claim_error[0] != '\0' ? claim_error : "unknown error");
        return;
    }

    pthread_mutex_lock(&server->lock);
    int stopping = server->stopping;
    pthread_mutex_unlock(&server->lock);
    if (stopping) {
        uint8_t reply[8];
        usbip_put_u16(reply, USBIP_VERSION);
        usbip_put_u16(reply + 2, USBIP_OP_REP_IMPORT);
        usbip_put_u32(reply + 4, 1);
        send_all(fd, reply, sizeof(reply));
        server_release_device(server);
        pthread_mutex_lock(&server->lock);
        server->importer_active = 0;
        server->active_import_fd = -1;
        pthread_cond_broadcast(&server->idle_cond);
        pthread_mutex_unlock(&server->lock);
        return;
    }

    uint8_t reply[8 + USBIP_DEVICE_FIXED_SIZE];
    size_t reply_length = usbip_encode_import_reply(1, &server->device, reply, sizeof(reply));
    if (reply_length == 0 || send_all(fd, reply, reply_length) != 0) {
        server_release_device(server);
        pthread_mutex_lock(&server->lock);
        server->importer_active = 0;
        server->active_import_fd = -1;
        pthread_cond_broadcast(&server->idle_cond);
        pthread_mutex_unlock(&server->lock);
        return;
    }

    const char *kind = steam_controller_kind(server->device.vendor_id, server->device.product_id);
    log_message(server, "claimed device %s (%04x:%04x %s) for %s via %s", server->device.busid,
                server->device.vendor_id, server->device.product_id, kind != NULL ? kind : "controller",
                peer, backend_label(server->backend));

    import_session session;
    memset(&session, 0, sizeof(session));
    session.server = server;
    session.fd = fd;
    snprintf(session.peer, sizeof(session.peer), "%s", peer);
    pthread_mutex_init(&session.lock, NULL);
    session.active = 1;

    struct timeval no_timeout = {0, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &no_timeout, sizeof(no_timeout));
    server->backend->ops->set_callbacks(server->backend, session_complete, &session);
    session_read_loop(&session);

    import_cleanup(server, &session);
    pthread_mutex_destroy(&session.lock);
}

static void handle_connection(usbip_server *server, int fd)
{
    char peer[INET_ADDRSTRLEN];
    describe_peer(fd, peer);
    uint8_t raw[8];
    int result = recv_exact(fd, raw, sizeof(raw));
    if (result != 1) {
        return;
    }
    uint16_t version = 0;
    uint16_t code = 0;
    uint32_t status = 0;
    usbip_decode_request_header(raw, &version, &code, &status);
    (void)version;
    (void)status;

    if (code == USBIP_OP_REQ_INFO) {
        uint8_t reply[10 + USBIP_INFO_NAME_LIMIT];
        size_t reply_length = usbip_encode_info_reply(server->share_name, reply, sizeof(reply));
        if (reply_length > 0) {
            send_all(fd, reply, reply_length);
        }
    } else if (code == USBIP_OP_REQ_DEVLIST) {
        int present = server->backend->ops->is_connected(server->backend);
        uint8_t reply[12 + USBIP_DEVICE_FIXED_SIZE + USBIP_MAX_INTERFACES * USBIP_INTERFACE_SIZE];
        size_t reply_length = usbip_encode_devlist_reply(&server->device, present, reply, sizeof(reply));
        if (reply_length > 0) {
            send_all(fd, reply, reply_length);
        }
    } else if (code == USBIP_OP_REQ_IMPORT) {
        handle_import(server, fd, peer);
    }
}

static void *connection_thread_main(void *argument)
{
    connection_args *args = argument;
    usbip_server *server = args->server;
    int fd = args->fd;
    free(args);

    handle_connection(server, fd);
    close(fd);
    pthread_mutex_lock(&server->lock);
    server->active_connections--;
    pthread_cond_broadcast(&server->idle_cond);
    pthread_mutex_unlock(&server->lock);
    return NULL;
}

void usbip_server_set_log_callback(usbip_server *server, usbip_log_callback callback,
                                   void *context)
{
    if (server == NULL) {
        return;
    }
    pthread_mutex_lock(&server->lock);
    server->log_callback = callback;
    server->log_context = context;
    pthread_mutex_unlock(&server->lock);
}

void usbip_server_request_stop(usbip_server *server, const char *reason)
{
    if (server == NULL) {
        return;
    }
    server_begin_stop(server, reason != NULL && reason[0] != '\0' ? reason : "stop requested");
}

usbip_server *usbip_server_create(int listen_fd, const char *listen_ipv4, usb_backend *backend,
                                  const char *share_name)
{
    usbip_server *server = calloc(1, sizeof(*server));
    if (server == NULL) {
        return NULL;
    }
    server->listen_fd = listen_fd;
    server->backend = backend;
    server->device = backend->device;
    snprintf(server->share_name, sizeof(server->share_name), "%s", share_name != NULL ? share_name : "");
    snprintf(server->listen_ip, sizeof(server->listen_ip), "%s", listen_ipv4 != NULL ? listen_ipv4 : "");
    pthread_mutex_init(&server->lock, NULL);
    pthread_cond_init(&server->idle_cond, NULL);
    server->active_import_fd = -1;
    return server;
}

int usbip_server_run(usbip_server *server)
{
    for (;;) {
        if (g_signal_stop) {
            server_begin_stop(server, "signal");
            break;
        }
        pthread_mutex_lock(&server->lock);
        int stop_requested = server->stopping;
        pthread_mutex_unlock(&server->lock);
        if (stop_requested) {
            break;
        }
        if (!server->backend->ops->is_connected(server->backend)) {
            server_begin_stop(server, "device unplugged");
            break;
        }
        struct pollfd poll_fd;
        memset(&poll_fd, 0, sizeof(poll_fd));
        poll_fd.fd = server->listen_fd;
        poll_fd.events = POLLIN;
        int poll_result = poll(&poll_fd, 1, 200);
        if (poll_result < 0) {
            if (errno == EINTR) {
                continue;
            }
            log_message(server, "listener poll failed: %s", strerror(errno));
            server_begin_stop(server, "listener failed");
            break;
        }
        if (poll_result == 0) {
            continue;
        }
        if ((poll_fd.revents & (POLLERR | POLLNVAL)) != 0) {
            server_begin_stop(server, "listener failed");
            break;
        }
        if ((poll_fd.revents & POLLIN) == 0) {
            continue;
        }
        int client_fd = accept(server->listen_fd, NULL, NULL);
        if (client_fd < 0) {
            if (errno == EINTR) {
                continue;
            }
            log_message(server, "accept failed: %s", strerror(errno));
            continue;
        }
        char peer[INET_ADDRSTRLEN];
        if (!peer_address_allowed(client_fd, peer)) {
            log_message(server,
                        "refusing connection from %s: peer address is not loopback, private LAN, link-local or Tailscale IPv4",
                        peer);
            close(client_fd);
            continue;
        }
        configure_client_socket(client_fd);
        connection_args *args = calloc(1, sizeof(*args));
        if (args == NULL) {
            close(client_fd);
            continue;
        }
        args->server = server;
        args->fd = client_fd;
        pthread_mutex_lock(&server->lock);
        if (server->stopping) {
            pthread_mutex_unlock(&server->lock);
            close(client_fd);
            free(args);
            continue;
        }
        if (server->active_connections >= MAX_CONCURRENT_CONNECTIONS) {
            pthread_mutex_unlock(&server->lock);
            log_message(server, "refusing connection from %s: %d concurrent connections already active",
                        peer, MAX_CONCURRENT_CONNECTIONS);
            close(client_fd);
            free(args);
            continue;
        }
        server->active_connections++;
        pthread_t thread;
        if (pthread_create(&thread, NULL, connection_thread_main, args) != 0) {
            server->active_connections--;
            pthread_mutex_unlock(&server->lock);
            log_message(server, "could not start connection thread");
            close(client_fd);
            free(args);
            continue;
        }
        pthread_detach(thread);
        pthread_mutex_unlock(&server->lock);
    }

    close(server->listen_fd);
    server->listen_fd = -1;
    pthread_mutex_lock(&server->lock);
    server->stopping = 1;
    if (server->active_import_fd >= 0) {
        shutdown(server->active_import_fd, SHUT_RDWR);
    }
    while (server->active_connections > 0) {
        pthread_cond_wait(&server->idle_cond, &server->lock);
    }
    char reason[sizeof(server->stop_reason)];
    snprintf(reason, sizeof(reason), "%s", server->stop_reason[0] != '\0' ? server->stop_reason : "stopped");
    pthread_mutex_unlock(&server->lock);
    log_message(server, "stopped (%s)", reason);
    return 0;
}

void usbip_server_destroy(usbip_server *server)
{
    if (server == NULL) {
        return;
    }
    if (server->listen_fd >= 0) {
        close(server->listen_fd);
    }
    pthread_cond_destroy(&server->idle_cond);
    pthread_mutex_destroy(&server->lock);
    free(server);
}

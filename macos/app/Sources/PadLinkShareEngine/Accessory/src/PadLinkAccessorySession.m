#import "PadLinkAccessory.h"
#import "PadLinkAccessoryManagerInternal.h"
#import "PadLinkAccessoryBackendInternal.h"

#include "share_listen_address.h"
#include "usb_backend.h"
#include "usbip_server.h"
#include "usbip_wire.h"

#import <arpa/inet.h>
#import <errno.h>
#import <netinet/in.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

typedef void (*PadLinkSessionLogFunction)(void *context, int is_stdout, const char *line);
typedef void (*PadLinkSessionExitFunction)(void *context, int status);

typedef struct padlink_share_session {
    usbip_server *server;
    usb_backend *backend;
    pthread_t thread;
    int thread_started;
    int destroyed;
    pthread_mutex_t lock;
    PadLinkSessionLogFunction log_function;
    PadLinkSessionExitFunction exit_function;
    void *callback_context;
} padlink_share_session;

static void session_emit_log(padlink_share_session *session, int is_stdout, const char *line)
{
    if (session != NULL && session->log_function != NULL && line != NULL) {
        session->log_function(session->callback_context, is_stdout, line);
    }
}

static void session_server_log(void *context, const char *line)
{
    padlink_share_session *session = context;
    session_emit_log(session, 0, line);
}

static void session_backend_log(void *context, const char *line)
{
    padlink_share_session *session = context;
    if (line == NULL) {
        return;
    }
    char formatted[1024];
    snprintf(formatted, sizeof(formatted), "padlink-share: %s", line);
    session_emit_log(session, 0, formatted);
}

static void *session_thread_main(void *argument)
{
    padlink_share_session *session = argument;
    int result = usbip_server_run(session->server);
    if (session->exit_function != NULL) {
        session->exit_function(session->callback_context, result);
    }
    return NULL;
}

static padlink_share_session *session_start(uint64_t registry_id, const char *busid,
                                            const char *listen_ipv4, int port,
                                            const char *share_name,
                                            PadLinkSessionLogFunction log_function,
                                            PadLinkSessionExitFunction exit_function,
                                            void *callback_context, char *error,
                                            size_t error_cap)
{
    if (registry_id == 0) {
        snprintf(error, error_cap, "missing AccessoryAccess registryID");
        return NULL;
    }
    char reason[256] = {0};
    struct in_addr bind_address;
    if (!share_listen_address_check(listen_ipv4, &bind_address, reason, sizeof(reason))) {
        snprintf(error, error_cap, "refusing listen address '%s': %s",
                 listen_ipv4 != NULL ? listen_ipv4 : "", reason);
        return NULL;
    }
    if (port < 0 || port > 65535) {
        snprintf(error, error_cap, "invalid port %d", port);
        return NULL;
    }

    PadLinkAccessoryManager *manager = [PadLinkAccessoryManager shared];
    char backend_error[512] = {0};
    usb_backend *backend = padlink_accessory_backend_create(
        manager, registry_id, busid, backend_error, sizeof(backend_error));
    if (backend == NULL) {
        snprintf(error, error_cap, "%s",
                 backend_error[0] != '\0' ? backend_error : "could not prepare accessory backend");
        return NULL;
    }

    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        snprintf(error, error_cap, "socket failed: %s", strerror(errno));
        backend->ops->destroy(backend);
        return NULL;
    }
    int one = 1;
    setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr = bind_address;
    address.sin_port = htons((uint16_t)port);
    if (bind(listen_fd, (struct sockaddr *)(void *)&address, sizeof(address)) != 0) {
        int saved_errno = errno;
        close(listen_fd);
        backend->ops->destroy(backend);
        snprintf(error, error_cap, "cannot bind %s:%d: %s", listen_ipv4, port,
                 strerror(saved_errno));
        return NULL;
    }
    if (listen(listen_fd, 8) != 0) {
        int saved_errno = errno;
        close(listen_fd);
        backend->ops->destroy(backend);
        snprintf(error, error_cap, "cannot listen on %s:%d: %s", listen_ipv4, port,
                 strerror(saved_errno));
        return NULL;
    }
    socklen_t address_length = sizeof(address);
    int bound_port = port;
    if (getsockname(listen_fd, (struct sockaddr *)(void *)&address, &address_length) == 0) {
        bound_port = ntohs(address.sin_port);
    }

    char default_name[256] = "Mac";
    if (share_name == NULL || share_name[0] == '\0') {
        if (gethostname(default_name, sizeof(default_name) - 1) == 0) {
            default_name[sizeof(default_name) - 1] = '\0';
        }
        share_name = default_name;
    }

    padlink_share_session *session = calloc(1, sizeof(*session));
    if (session == NULL) {
        close(listen_fd);
        backend->ops->destroy(backend);
        snprintf(error, error_cap, "out of memory");
        return NULL;
    }
    pthread_mutex_init(&session->lock, NULL);
    session->backend = backend;
    session->log_function = log_function;
    session->exit_function = exit_function;
    session->callback_context = callback_context;

    session->server = usbip_server_create(listen_fd, listen_ipv4, backend, share_name);
    if (session->server == NULL) {
        close(listen_fd);
        backend->ops->destroy(backend);
        pthread_mutex_destroy(&session->lock);
        free(session);
        snprintf(error, error_cap, "out of memory");
        return NULL;
    }
    usbip_server_set_log_callback(session->server, session_server_log, session);
    padlink_accessory_backend_set_log(backend, session_backend_log, session);

    if (pthread_create(&session->thread, NULL, session_thread_main, session) != 0) {
        usbip_server_destroy(session->server);
        backend->ops->destroy(backend);
        pthread_mutex_destroy(&session->lock);
        free(session);
        snprintf(error, error_cap, "could not start USB/IP server thread");
        return NULL;
    }
    session->thread_started = 1;

    const char *kind = steam_controller_kind(backend->device.vendor_id, backend->device.product_id);
    char startup[768];
    snprintf(startup, sizeof(startup),
             "padlink-share: listening on %s:%d; sharing %s (%04x:%04x, %s) via %s",
             listen_ipv4, bound_port, backend->device.busid, backend->device.vendor_id,
             backend->device.product_id, kind != NULL ? kind : "controller",
             backend->name != NULL ? backend->name : "accessory backend");
    session_emit_log(session, 1, startup);
    return session;
}

static void session_request_stop(padlink_share_session *session)
{
    if (session == NULL) {
        return;
    }
    pthread_mutex_lock(&session->lock);
    if (!session->destroyed && session->server != NULL) {
        usbip_server_request_stop(session->server, "stop requested");
    }
    pthread_mutex_unlock(&session->lock);
}

static void session_destroy(padlink_share_session *session)
{
    if (session == NULL) {
        return;
    }
    pthread_mutex_lock(&session->lock);
    if (session->destroyed) {
        pthread_mutex_unlock(&session->lock);
        return;
    }
    session->destroyed = 1;
    usbip_server *server = session->server;
    int thread_started = session->thread_started;
    pthread_mutex_unlock(&session->lock);

    if (server != NULL) {
        usbip_server_request_stop(server, "stop requested");
    }
    if (thread_started) {
        pthread_join(session->thread, NULL);
    }
    if (session->server != NULL) {
        usbip_server_destroy(session->server);
        session->server = NULL;
    }
    if (session->backend != NULL) {
        session->backend->ops->destroy(session->backend);
        session->backend = NULL;
    }
    pthread_mutex_destroy(&session->lock);
    free(session);
}

typedef struct {
    void (^logHandler)(BOOL isStdout, NSString *line);
    void (^exitHandler)(int32_t status);
} PadLinkSessionCallbackContext;

static void session_callback_log(void *context, int is_stdout, const char *line)
{
    PadLinkSessionCallbackContext *callbacks = context;
    if (callbacks == NULL || callbacks->logHandler == nil || line == NULL) {
        return;
    }
    NSString *message = [NSString stringWithUTF8String:line];
    if (message != nil) {
        callbacks->logHandler(is_stdout != 0, message);
    }
}

static void session_callback_exit(void *context, int status)
{
    PadLinkSessionCallbackContext *callbacks = context;
    if (callbacks == NULL || callbacks->exitHandler == nil) {
        return;
    }
    callbacks->exitHandler((int32_t)status);
}

@implementation PadLinkAccessorySession {
    padlink_share_session *_session;
    PadLinkSessionCallbackContext *_callbackContext;
    BOOL _destroyed;
}

- (nullable instancetype)initWithRegistryID:(uint64_t)registryID
                                      busID:(NSString *)busID
                              listenAddress:(NSString *)listenIPv4
                                       port:(int)port
                                  shareName:(NSString *)shareName
                                  logHandler:(void (^)(BOOL isStdout, NSString *line))logHandler
                                 exitHandler:(void (^)(int32_t status))exitHandler
                                      error:(NSError * _Nullable * _Nullable)error
{
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _callbackContext = calloc(1, sizeof(*_callbackContext));
    if (_callbackContext == NULL) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"PadLinkAccessorySessionError"
                                         code:12
                                     userInfo:@{NSLocalizedDescriptionKey: @"out of memory"}];
        }
        return nil;
    }
    _callbackContext->logHandler = [logHandler copy];
    _callbackContext->exitHandler = [exitHandler copy];
    char startError[512] = {0};
    _session = session_start(registryID, busID.UTF8String, listenIPv4.UTF8String, port,
                             shareName.UTF8String, session_callback_log, session_callback_exit,
                             _callbackContext, startError, sizeof(startError));
    if (_session == NULL) {
        free(_callbackContext);
        _callbackContext = NULL;
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"PadLinkAccessorySessionError"
                                         code:1
                                     userInfo:@{
                                         NSLocalizedDescriptionKey:
                                             [NSString stringWithUTF8String:startError]
                                                 ?: @"could not start AccessoryAccess share session"
                                     }];
        }
        return nil;
    }
    return self;
}

- (void)requestStop
{
    if (_session != NULL) {
        session_request_stop(_session);
    }
}

- (void)destroy
{
    if (_destroyed) {
        return;
    }
    _destroyed = YES;
    padlink_share_session *session = _session;
    _session = NULL;
    if (session != NULL) {
        session_destroy(session);
    }
    if (_callbackContext != NULL) {
        PadLinkSessionCallbackContext *callbacks = _callbackContext;
        _callbackContext = NULL;
        callbacks->logHandler = nil;
        callbacks->exitHandler = nil;
        free(callbacks);
    }
}

- (void)dealloc
{
    if (_session != NULL) {
        // The owner must call destroy off the session thread; a leaked handle here is safer
        // than joining the current thread or freeing callback context still in use.
        session_request_stop(_session);
        fprintf(stderr,
                "padlink-share: PadLinkAccessorySession deallocated without destroy; leaving session handle for process exit\n");
    }
}

@end

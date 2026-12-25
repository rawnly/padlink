#ifndef PADLINK_USBIP_SERVER_H
#define PADLINK_USBIP_SERVER_H

#include "usb_backend.h"

typedef struct usbip_server usbip_server;

typedef void (*usbip_log_callback)(void *context, const char *line);

/* Installs the SIGINT/SIGTERM flag checked by usbip_server_run; safe inside a signal handler. */
void usbip_server_handle_signal(int signal_number);

/* Takes ownership of listen_fd. backend must outlive the server. */
usbip_server *usbip_server_create(int listen_fd, const char *listen_ipv4, usb_backend *backend,
                                  const char *share_name);
/* Routes log lines (already prefixed with "padlink-share: ") to callback; NULL restores stderr. */
void usbip_server_set_log_callback(usbip_server *server, usbip_log_callback callback,
                                   void *context);
/* Thread-safe request to stop the run loop, release the active import and report reason. */
void usbip_server_request_stop(usbip_server *server, const char *reason);
int usbip_server_run(usbip_server *server);
void usbip_server_destroy(usbip_server *server);

#endif

#include "share_listen_address.h"
#include "steam_controller_allowlist.h"
#include "usb_backend.h"
#include "usbip_server.h"
#include "usbip_wire.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define MAX_LISTED_CONTROLLERS 16

static void print_usage(FILE *stream)
{
    fputs(
        "padlink-share — native macOS USB/IP Share prototype (CLI, not a packaged app)\n"
        "\n"
        "Usage:\n"
        "  padlink-share list\n"
        "  padlink-share share --device <busid> --listen <local-ipv4> [--port 3240] [--name <name>]\n"
        "  padlink-share share --mock --device <busid> --listen 127.0.0.1 [--port 0]\n"
        "\n"
        "Allowlisted devices: 28de:1102 (wired), 28de:1142 (wireless receiver), 28de:1304 (puck).\n"
        "The explicit --device busid selector is required; no controller is auto-selected.\n"
        "--listen accepts only a local loopback, RFC1918 LAN, link-local or Tailscale 100.64/10 IPv4\n"
        "address assigned to this Mac; wildcard and public addresses are refused.\n"
        "--port defaults to 3240; port 0 asks the kernel for an ephemeral port (tests).\n"
        "--mock uses a synthetic allowlisted device and never touches USB hardware.\n"
        "--mock-unplug-after-ms <n> (mock only) simulates an unplug after claim (tests).\n",
        stream);
}

static int parse_bounded_int(const char *text, int minimum, int maximum, int *value_out)
{
    char *end = NULL;
    errno = 0;
    long value = strtol(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || value < minimum || value > maximum) {
        return -1;
    }
    *value_out = (int)value;
    return 0;
}

static int run_list(void)
{
    usbip_device_info devices[MAX_LISTED_CONTROLLERS];
    int count = 0;
    char error[512] = {0};
    if (usb_libusb_list_controllers(devices, MAX_LISTED_CONTROLLERS, &count, error,
                                    sizeof(error)) != 0) {
        fprintf(stderr, "padlink-share: %s\n", error[0] != '\0' ? error : "could not list USB devices");
        return 1;
    }
    if (count == 0) {
        printf("No allowlisted Steam Controller found; run with --help for supported USB IDs.\n");
        return 0;
    }
    for (int i = 0; i < count; i++) {
        const char *kind = steam_controller_kind(devices[i].vendor_id, devices[i].product_id);
        const char *product = kind != NULL && strcmp(kind, "wired") == 0
                                  ? "Steam Controller"
                                  : "Steam Controller Wireless Receiver";
        printf("%-8s %04x:%04x  %-17s %s\n", devices[i].busid, devices[i].vendor_id,
               devices[i].product_id, kind != NULL ? kind : "controller", product);
    }
    return 0;
}

static int run_share(int argc, char **argv)
{
    const char *device_busid = NULL;
    const char *listen_ipv4 = NULL;
    const char *share_name = NULL;
    int port = USBIP_DEFAULT_PORT;
    int use_mock = 0;
    int mock_unplug_after_ms = -1;
    int valid = 1;

    for (int i = 2; i < argc && valid; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
            print_usage(stdout);
            return 0;
        } else if (strcmp(arg, "--mock") == 0) {
            use_mock = 1;
        } else if (strcmp(arg, "--device") == 0 || strcmp(arg, "--listen") == 0 ||
                   strcmp(arg, "--port") == 0 || strcmp(arg, "--name") == 0 ||
                   strcmp(arg, "--mock-unplug-after-ms") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "padlink-share: %s needs a value\n", arg);
                valid = 0;
                break;
            }
            const char *value = argv[++i];
            if (strcmp(arg, "--device") == 0) {
                device_busid = value;
            } else if (strcmp(arg, "--listen") == 0) {
                listen_ipv4 = value;
            } else if (strcmp(arg, "--name") == 0) {
                share_name = value;
            } else if (strcmp(arg, "--port") == 0) {
                if (parse_bounded_int(value, 0, 65535, &port) != 0) {
                    fprintf(stderr, "padlink-share: invalid --port '%s' (expected 0..65535)\n", value);
                    valid = 0;
                }
            } else {
                if (parse_bounded_int(value, 1, 600000, &mock_unplug_after_ms) != 0) {
                    fprintf(stderr, "padlink-share: invalid --mock-unplug-after-ms '%s' (expected 1..600000)\n", value);
                    valid = 0;
                }
            }
        } else {
            fprintf(stderr, "padlink-share: unknown option '%s'\n", arg);
            valid = 0;
        }
    }
    if (!valid) {
        print_usage(stderr);
        return 2;
    }
    if (device_busid == NULL || device_busid[0] == '\0') {
        fprintf(stderr, "padlink-share: --device <busid> is required; run 'padlink-share list'\n");
        return 2;
    }
    if (listen_ipv4 == NULL) {
        fprintf(stderr, "padlink-share: --listen <local-ipv4> is required\n");
        return 2;
    }
    if (!use_mock && mock_unplug_after_ms >= 0) {
        fprintf(stderr, "padlink-share: --mock-unplug-after-ms is only valid with --mock\n");
        return 2;
    }

    char reason[256] = {0};
    struct in_addr bind_address;
    if (!share_listen_address_check(listen_ipv4, &bind_address, reason, sizeof(reason))) {
        fprintf(stderr, "padlink-share: refusing --listen '%s': %s\n", listen_ipv4, reason);
        return 2;
    }

    char backend_error[512] = {0};
    usb_backend *backend = NULL;
    if (use_mock) {
        fprintf(stderr,
                "padlink-share: mock backend selected (synthetic device, no USB hardware)\n");
        backend = usb_mock_backend_create(device_busid, mock_unplug_after_ms, backend_error,
                                          sizeof(backend_error));
    } else {
        backend = usb_libusb_backend_create(device_busid, backend_error, sizeof(backend_error));
    }
    if (backend == NULL) {
        fprintf(stderr, "padlink-share: %s\n",
                backend_error[0] != '\0' ? backend_error : "could not open selected device");
        return 1;
    }

    char default_name[256] = "Mac";
    if (share_name == NULL) {
        if (gethostname(default_name, sizeof(default_name) - 1) == 0) {
            default_name[sizeof(default_name) - 1] = '\0';
        }
        share_name = default_name;
    }

    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        fprintf(stderr, "padlink-share: socket failed: %s\n", strerror(errno));
        backend->ops->destroy(backend);
        return 1;
    }
    int one = 1;
    setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr = bind_address;
    address.sin_port = htons((uint16_t)port);
    if (bind(listen_fd, (struct sockaddr *)(void *)&address, sizeof(address)) != 0) {
        fprintf(stderr, "padlink-share: cannot bind %s:%d: %s\n", listen_ipv4, port,
                strerror(errno));
        close(listen_fd);
        backend->ops->destroy(backend);
        return 1;
    }
    if (listen(listen_fd, 8) != 0) {
        fprintf(stderr, "padlink-share: listen failed: %s\n", strerror(errno));
        close(listen_fd);
        backend->ops->destroy(backend);
        return 1;
    }
    socklen_t address_length = sizeof(address);
    int bound_port = port;
    if (getsockname(listen_fd, (struct sockaddr *)(void *)&address, &address_length) == 0) {
        bound_port = ntohs(address.sin_port);
    }

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = usbip_server_handle_signal;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    signal(SIGPIPE, SIG_IGN);

    usbip_server *server = usbip_server_create(listen_fd, listen_ipv4, backend, share_name);
    if (server == NULL) {
        fprintf(stderr, "padlink-share: out of memory\n");
        close(listen_fd);
        backend->ops->destroy(backend);
        return 1;
    }

    const char *kind = steam_controller_kind(backend->device.vendor_id, backend->device.product_id);
    printf("padlink-share: listening on %s:%d; sharing %s (%04x:%04x, %s) via %s\n", listen_ipv4,
           bound_port, backend->device.busid, backend->device.vendor_id,
           backend->device.product_id, kind != NULL ? kind : "controller",
           backend->is_mock ? "mock backend (no USB hardware)" : "libusb backend");
    fflush(stdout);

    int result = usbip_server_run(server);
    usbip_server_destroy(server);
    backend->ops->destroy(backend);
    return result;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        print_usage(stderr);
        return 2;
    }
    if (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0 ||
        strcmp(argv[1], "help") == 0) {
        print_usage(stdout);
        return 0;
    }
    if (strcmp(argv[1], "list") == 0) {
        if (argc != 2) {
            fprintf(stderr, "padlink-share: 'list' takes no arguments\n");
            return 2;
        }
        return run_list();
    }
    if (strcmp(argv[1], "share") == 0) {
        return run_share(argc, argv);
    }
    fprintf(stderr, "padlink-share: unknown command '%s'\n", argv[1]);
    print_usage(stderr);
    return 2;
}

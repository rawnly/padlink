#include "share_listen_address.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>

static void describe_rejection(char *reason, size_t reason_cap, const char *text)
{
    if (reason != NULL && reason_cap > 0) {
        snprintf(reason, reason_cap, "%s", text);
    }
}

static int address_in_listen_scope(uint32_t host)
{
    uint32_t first = host >> 24;
    uint32_t second = (host >> 16) & 0xffu;
    return first == 127 || first == 10 ||
           (first == 172 && second >= 16 && second <= 31) ||
           (first == 192 && second == 168) ||
           (first == 169 && second == 254) ||
           (first == 100 && second >= 64 && second <= 127);
}

int share_peer_address_allowed(const struct sockaddr *peer, socklen_t peer_length)
{
    if (peer == NULL || peer_length < (socklen_t)sizeof(struct sockaddr_in) ||
        peer->sa_family != AF_INET) {
        return 0;
    }
    const struct sockaddr_in *ipv4 = (const struct sockaddr_in *)(const void *)peer;
    return address_in_listen_scope(ntohl(ipv4->sin_addr.s_addr));
}

int share_listen_address_check(const char *ipv4_text, struct in_addr *address_out,
                               char *reason, size_t reason_cap)
{
    struct in_addr address;
    if (ipv4_text == NULL || inet_pton(AF_INET, ipv4_text, &address) != 1) {
        describe_rejection(reason, reason_cap,
                           "must be a numeric IPv4 address (this prototype does not support IPv6 or hostnames)");
        return 0;
    }

    uint32_t host = ntohl(address.s_addr);
    if (host == INADDR_ANY) {
        describe_rejection(reason, reason_cap,
                           "wildcard 0.0.0.0 is not allowed; pass an explicit local address");
        return 0;
    }
    if (!address_in_listen_scope(host)) {
        describe_rejection(reason, reason_cap,
                           "only loopback, private LAN, link-local and Tailscale (100.64/10) addresses are allowed");
        return 0;
    }

    int assigned = 0;
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *it = interfaces; it != NULL; it = it->ifa_next) {
            if (it->ifa_addr != NULL && it->ifa_addr->sa_family == AF_INET) {
                const struct sockaddr_in *local = (const struct sockaddr_in *)(const void *)it->ifa_addr;
                if (local->sin_addr.s_addr == address.s_addr) {
                    assigned = 1;
                    break;
                }
            }
        }
        freeifaddrs(interfaces);
    }
    if (!assigned) {
        describe_rejection(reason, reason_cap,
                           "address is not assigned to a local interface on this Mac");
        return 0;
    }

    if (address_out != NULL) {
        *address_out = address;
    }
    return 1;
}

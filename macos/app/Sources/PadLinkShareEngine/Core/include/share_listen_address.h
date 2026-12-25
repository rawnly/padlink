#ifndef PADLINK_SHARE_LISTEN_ADDRESS_H
#define PADLINK_SHARE_LISTEN_ADDRESS_H

#include <netinet/in.h>
#include <stddef.h>
#include <sys/socket.h>

/* Accepts only an explicit local IPv4 address: loopback, RFC1918 LAN, link-local or Tailscale 100.64/10.
 * Rejects wildcard, public, multicast and addresses not assigned to a local interface. */
int share_listen_address_check(const char *ipv4_text, struct in_addr *address_out,
                               char *reason, size_t reason_cap);

/* Accepts an IPv4 peer in the same loopback, RFC1918 LAN, link-local or Tailscale 100.64/10
 * scopes as --listen. Does not require the address to be local to this Mac; rejects IPv6,
 * wildcard, public, multicast and malformed peer addresses. Address scope is not authentication. */
int share_peer_address_allowed(const struct sockaddr *peer, socklen_t peer_length);

#endif

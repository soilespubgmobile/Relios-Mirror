/*
 * RELIOS: who may talk to the receiver (see relios_guard.h). LGPL-2.1, like the rest of this library.
 */
#include <string.h>

#include "compat.h"
#include "netutils.h"
#include "relios_guard.h"

#ifndef _WIN32
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

static bool allow_loopback = false;

#ifndef _WIN32
/* A global IPv6 address (2000::/3) on this computer's own network: one in the same /64 as an address of its own (a
 * network with IPv6 gives every device such an address; macOS's Bonjour announces the computer's ones, and an
 * Apple device may connect from its own). Every other global address is somewhere on the internet. */
static bool ipv6_on_link(const unsigned char *addr)
{
    struct ifaddrs *list = NULL, *i;
    bool found = false;
    if (getifaddrs(&list)) {
        return false;
    }
    for (i = list; i && !found; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET6 || !(i->ifa_flags & IFF_UP) ||
            (i->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) {
            continue; /* (a VPN's tunnel is point to point: its other end is not on this network) */
        }
        const unsigned char *mine = ((const struct sockaddr_in6 *) (const void *) i->ifa_addr)->sin6_addr.s6_addr;
        if ((mine[0] & 0xe0) == 0x20 && !memcmp(mine, addr, 8)) {
            found = true;
        }
    }
    freeifaddrs(list);
    return found;
}
#endif

void relios_guard_allow_loopback(bool allow)
{
    allow_loopback = allow;
}

bool relios_guard_local_address(const unsigned char *addr, int len)
{
    if (!addr) {
        return false;
    }
    if (len == 4) {
        if (addr[0] == 10) {
            return true;                                    /* 10.0.0.0/8 */
        }
        if (addr[0] == 172 && (addr[1] & 0xf0) == 16) {
            return true;                                    /* 172.16.0.0/12 */
        }
        if (addr[0] == 192 && addr[1] == 168) {
            return true;                                    /* 192.168.0.0/16 */
        }
        if (addr[0] == 169 && addr[1] == 254) {
            return true;                                    /* 169.254.0.0/16 */
        }
        if (addr[0] == 127) {
            return allow_loopback;
        }
        return false;
    }
    if (len == 16) {
        static const unsigned char loopback6[16] = { 0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,1 };
        if ((addr[0] & 0xfe) == 0xfc) {
            return true;                                    /* fc00::/7 */
        }
        if (addr[0] == 0xfe && (addr[1] & 0xc0) == 0x80) {
            return true;                                    /* fe80::/10 */
        }
        if (!memcmp(addr, loopback6, 16)) {
            return allow_loopback;
        }
#ifndef _WIN32
        if ((addr[0] & 0xe0) == 0x20) {
            return ipv6_on_link(addr);                      /* 2000::/3, in this network's /64 */
        }
#endif
        return false;
    }
    return false;
}

bool relios_guard_same_host(void *sockaddr_a, void *sockaddr_b)
{
    int len_a = 0, len_b = 0;
    unsigned int zone_a = 0, zone_b = 0;
    if (!sockaddr_a || !sockaddr_b) {
        return false;
    }
    const unsigned char *a = netutils_get_address(sockaddr_a, &len_a, &zone_a, NULL);
    const unsigned char *b = netutils_get_address(sockaddr_b, &len_b, &zone_b, NULL);
    if (!a || !b || len_a != len_b || len_a == 0) {
        return false;
    }
    return memcmp(a, b, (size_t) len_a) == 0;
}

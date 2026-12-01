/*
 * RELIOS (macOS): the receiver's announcement through the system's own Bonjour (dns_sd.h, in libSystem), in place
 * of the self-contained responder in lib/mdnsd. macOS's mDNSResponder already owns UDP 5353 and the computer's
 * host name: a second responder would answer for the same host name and could make macOS rename the computer.
 * Bonjour also follows network changes itself. LGPL-2.1, like the rest of this library; the TXT records are the
 * ones lib/mdnsd/dnssd_mdnsd.c builds.
 */
#include <assert.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

#include <dns_sd.h>

#include "dnssd.h"
#include "dnssdint.h"
#include "global.h"
#include "utils.h"

#define TXT_BYTES 1024

typedef struct dnssd_private_s {
    DNSServiceRef raop_ref;
    DNSServiceRef airplay_ref;
    TXTRecordRef raop_txt;
    TXTRecordRef airplay_txt;
    unsigned char raop_buf[TXT_BYTES];
    unsigned char airplay_buf[TXT_BYTES];
    char raop_name[256];
} dnssd_private_t;

/* the IPv4 address the iPad will most likely reach: a private one on a running, non-virtual interface (for the log) */
static uint32_t default_ipv4(void)
{
    struct ifaddrs *list = NULL, *i;
    uint32_t best = 0;
    int best_rank = 0;
    if (getifaddrs(&list)) {
        return 0;
    }
    for (i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_UP) ||
            !(i->ifa_flags & IFF_RUNNING) || (i->ifa_flags & IFF_LOOPBACK) || !i->ifa_name) {
            continue;
        }
        if (strncmp(i->ifa_name, "en", 2) && strncmp(i->ifa_name, "eth", 3)) {
            continue; /* (utun, awdl, llw, bridge, ...: not where the iPad is) */
        }
        uint32_t a = ((struct sockaddr_in *) i->ifa_addr)->sin_addr.s_addr;
        const unsigned char *b = (const unsigned char *) &a;
        int rank = 1;
        if (b[0] == 10 || (b[0] == 172 && (b[1] & 0xf0) == 16) || (b[0] == 192 && b[1] == 168)) {
            rank = 2;
        }
        if (b[0] == 169 && b[1] == 254) {
            rank = 0; /* (no DHCP answer: the last choice) */
        }
        if (!best || rank > best_rank) {
            best = a;
            best_rank = rank;
        }
    }
    freeifaddrs(list);
    return best;
}

static int txt_add(TXTRecordRef *txt, const char *key, const char *value)
{
    size_t n = strlen(value);
    if (n > 255) {
        return -1;
    }
    return TXTRecordSetValue(txt, key, (uint8_t) n, value) == kDNSServiceErr_NoError ? 0 : -1;
}

static int build_raop_txt(dnssd_t *dnssd_public)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    char features[22] = {0};
    const char *pw = "false";
    const char *sf = RAOP_SF;

    switch (dnssd_public->pin_pw) {
    case 1:
        pw = "true";
        sf = "0x8c";
        break;
    case 2:
    case 3:
        pw = "true";
        sf = "0x84";
        break;
    default:
        break;
    }
    snprintf(features, sizeof(features), "0x%X,0x%X", dnssd_public->features1, dnssd_public->features2);
    TXTRecordDeallocate(&dnssd->raop_txt);
    TXTRecordCreate(&dnssd->raop_txt, sizeof(dnssd->raop_buf), dnssd->raop_buf);
    TXTRecordRef *t = &dnssd->raop_txt;
    return txt_add(t, "ch", RAOP_CH) || txt_add(t, "cn", RAOP_CN) || txt_add(t, "da", RAOP_DA) ||
           txt_add(t, "et", RAOP_ET) || txt_add(t, "vv", RAOP_VV) || txt_add(t, "ft", features) ||
           txt_add(t, "am", GLOBAL_MODEL) || txt_add(t, "md", RAOP_MD) || txt_add(t, "rhd", RAOP_RHD) ||
           txt_add(t, "pw", pw) || txt_add(t, "sr", RAOP_SR) || txt_add(t, "ss", RAOP_SS) ||
           txt_add(t, "sv", RAOP_SV) || txt_add(t, "tp", RAOP_TP) || txt_add(t, "txtvers", RAOP_TXTVERS) ||
           txt_add(t, "sf", sf) || txt_add(t, "vs", RAOP_VS) || txt_add(t, "vn", RAOP_VN) ||
           txt_add(t, "pk", dnssd_public->pk ? dnssd_public->pk : "");
}

static int build_airplay_txt(dnssd_t *dnssd_public)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    char device_id[3 * MAX_HWADDR_LEN];
    char features[22] = {0};

    if (utils_hwaddr_airplay(device_id, sizeof(device_id), dnssd_public->hw_addr, dnssd_public->hw_addr_len) < 0) {
        return -1;
    }
    snprintf(features, sizeof(features), "0x%X,0x%X", dnssd_public->features1, dnssd_public->features2);
    TXTRecordDeallocate(&dnssd->airplay_txt);
    TXTRecordCreate(&dnssd->airplay_txt, sizeof(dnssd->airplay_buf), dnssd->airplay_buf);
    TXTRecordRef *t = &dnssd->airplay_txt;
    return txt_add(t, "deviceid", device_id) || txt_add(t, "features", features) ||
           txt_add(t, "pw", dnssd_public->pin_pw ? "true" : "false") || txt_add(t, "flags", "0x4") ||
           txt_add(t, "model", GLOBAL_MODEL) || txt_add(t, "pk", dnssd_public->pk ? dnssd_public->pk : "") ||
           txt_add(t, "pi", AIRPLAY_PI) || txt_add(t, "srcvers", AIRPLAY_SRCVERS) || txt_add(t, "vv", AIRPLAY_VV);
}

void *
dnssd_private_init(dnssd_t *dnssd_public, int *error)
{
    char hwaddr[2 * MAX_HWADDR_LEN + 1];
    dnssd_private_t *dnssd;

    if (error) *error = DNSSD_ERROR_NOERROR;
    dnssd = (dnssd_private_t *) calloc(1, sizeof(dnssd_private_t));
    if (!dnssd) {
        if (error) *error = DNSSD_ERROR_OUTOFMEM;
        return NULL;
    }
    if (utils_hwaddr_raop(hwaddr, sizeof(hwaddr), dnssd_public->hw_addr, dnssd_public->hw_addr_len) < 0 ||
        snprintf(dnssd->raop_name, sizeof(dnssd->raop_name), "%s@%s", hwaddr, dnssd_public->name) >=
            (int) sizeof(dnssd->raop_name)) {
        free(dnssd);
        if (error) *error = DNSSD_ERROR_HWADDRLEN;
        return NULL;
    }
    TXTRecordCreate(&dnssd->raop_txt, sizeof(dnssd->raop_buf), dnssd->raop_buf);
    TXTRecordCreate(&dnssd->airplay_txt, sizeof(dnssd->airplay_buf), dnssd->airplay_buf);
    return (void *) dnssd;
}

void
dnssd_private_destroy(void *private)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) private;
    if (!dnssd) {
        return;
    }
    if (dnssd->raop_ref) {
        DNSServiceRefDeallocate(dnssd->raop_ref);
    }
    if (dnssd->airplay_ref) {
        DNSServiceRefDeallocate(dnssd->airplay_ref);
    }
    TXTRecordDeallocate(&dnssd->raop_txt);
    TXTRecordDeallocate(&dnssd->airplay_txt);
    free(dnssd);
}

/* (no callback: the name is the receiver's own, and Bonjour renames it by itself should another device use it) */
static int register_service(DNSServiceRef *ref, const char *name, const char *type, unsigned short port,
                            TXTRecordRef *txt)
{
    if (*ref) {
        DNSServiceRefDeallocate(*ref);
        *ref = NULL;
    }
    DNSServiceErrorType e = DNSServiceRegister(ref, 0, kDNSServiceInterfaceIndexAny, name, type, NULL, NULL,
                                               htons(port), TXTRecordGetLength(txt), TXTRecordGetBytesPtr(txt),
                                               NULL, NULL);
    if (e != kDNSServiceErr_NoError) {
        *ref = NULL;
        return -1;
    }
    return 0;
}

int
dnssd_register_raop(dnssd_t *dnssd_public, unsigned short port)
{
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (build_raop_txt(dnssd_public)) {
        return -1;
    }
    return register_service(&dnssd->raop_ref, dnssd->raop_name, "_raop._tcp", port, &dnssd->raop_txt);
}

int
dnssd_register_airplay(dnssd_t *dnssd_public, unsigned short port)
{
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (build_airplay_txt(dnssd_public)) {
        return -1;
    }
    return register_service(&dnssd->airplay_ref, dnssd_public->name, "_airplay._tcp", port, &dnssd->airplay_txt);
}

const char *
dnssd_get_raop_txt(dnssd_t *dnssd_public, int *length)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    *length = TXTRecordGetLength(&dnssd->raop_txt);
    return (const char *) TXTRecordGetBytesPtr(&dnssd->raop_txt);
}

const char *
dnssd_get_airplay_txt(dnssd_t *dnssd_public, int *length)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    *length = TXTRecordGetLength(&dnssd->airplay_txt);
    return (const char *) TXTRecordGetBytesPtr(&dnssd->airplay_txt);
}

void
dnssd_unregister_raop(dnssd_t *dnssd_public)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (dnssd && dnssd->raop_ref) {
        DNSServiceRefDeallocate(dnssd->raop_ref); /* (Bonjour sends the goodbye) */
        dnssd->raop_ref = NULL;
    }
}

void
dnssd_unregister_airplay(dnssd_t *dnssd_public)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (dnssd && dnssd->airplay_ref) {
        DNSServiceRefDeallocate(dnssd->airplay_ref);
        dnssd->airplay_ref = NULL;
    }
}

void dnssd_error_text(int *dnssd_error, const char *appname)
{
    (void) appname;
    printf("*** dnssd_implementation: macOS Bonjour (dns_sd), error %d\n", dnssd_error ? *dnssd_error : 0);
}

unsigned int dnssd_ipv4(dnssd_t *dnssd_public)
{
    (void) dnssd_public;
    return (unsigned int) default_ipv4();
}

/* Bonjour announces every address the computer has, and follows changes itself: nothing to start afresh for */
int dnssd_address_changed(dnssd_t *dnssd_public)
{
    (void) dnssd_public;
    return 0;
}

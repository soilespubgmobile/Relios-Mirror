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
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>

#include <dns_sd.h>

#include "dnssd.h"
#include "dnssdint.h"
#include "global.h"
#include "utils.h"

#define TXT_BYTES 1024
#define POLICY_DENIED (-65570) /* kDNSServiceErr_PolicyDenied: macOS's local network privacy (not allowed, or not
                                  yet answered) */
#define RETRY_MS 3000
#define WAITING_MS 8000 /* Bonjour answers a registration within a few seconds; longer: the local network alert */

/* one announced service, and what Bonjour answered about it */
typedef struct {
    DNSServiceRef ref;
    int wanted;         /* to be announced (between register and unregister) */
    const char *name;
    const char *type;
    TXTRecordRef *txt;
    unsigned short port;
    int error;          /* the last error Bonjour gave (0: none since it was asked) */
    int done;           /* Bonjour announced the name */
    int news;           /* an answer not yet reported */
    int waiting_told;   /* "no answer for WAITING_MS" reported */
    uint64_t asked_at;  /* when it was last asked for (ms) */
    char given[256];    /* the name announced (another one, should a device on the network already use it) */
} service_t;

typedef struct dnssd_private_s {
    service_t raop;
    service_t airplay;
    TXTRecordRef raop_txt;
    TXTRecordRef airplay_txt;
    unsigned char raop_buf[TXT_BYTES];
    unsigned char airplay_buf[TXT_BYTES];
    char raop_name[256];
} dnssd_private_t;

static uint64_t now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t) t.tv_sec * 1000u + (uint64_t) t.tv_nsec / 1000000u;
}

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
    dnssd->raop.name = dnssd->raop_name;
    dnssd->raop.type = "_raop._tcp";
    dnssd->raop.txt = &dnssd->raop_txt;
    dnssd->airplay.name = dnssd_public->name;
    dnssd->airplay.type = "_airplay._tcp";
    dnssd->airplay.txt = &dnssd->airplay_txt;
    return (void *) dnssd;
}

void
dnssd_private_destroy(void *private)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) private;
    if (!dnssd) {
        return;
    }
    if (dnssd->raop.ref) {
        DNSServiceRefDeallocate(dnssd->raop.ref);
    }
    if (dnssd->airplay.ref) {
        DNSServiceRefDeallocate(dnssd->airplay.ref);
    }
    TXTRecordDeallocate(&dnssd->raop_txt);
    TXTRecordDeallocate(&dnssd->airplay_txt);
    free(dnssd);
}

/* Bonjour's answer: the name is announced (possibly another one, should a device on the network already use it:
 * Bonjour renames by itself), or an error. kDNSServiceErr_PolicyDenied comes when macOS's local network privacy
 * has not allowed this program (yet): the alert is then on the screen, or the user said no. */
static void DNSSD_API register_reply(DNSServiceRef ref, DNSServiceFlags flags, DNSServiceErrorType error,
                                     const char *name, const char *type, const char *domain, void *context)
{
    service_t *s = (service_t *) context;
    (void) ref;
    (void) type;
    (void) domain;
    if (error == kDNSServiceErr_NoError && !(flags & kDNSServiceFlagsAdd)) {
        return; /* (a wide-area name taken back: not the announcement on this network) */
    }
    s->error = error;
    s->done = error == kDNSServiceErr_NoError;
    if (s->done) {
        snprintf(s->given, sizeof(s->given), "%s", name ? name : "?");
    }
    s->news = 1;
}

static void service_stop(service_t *s)
{
    if (s->ref) {
        DNSServiceRefDeallocate(s->ref); /* (Bonjour sends the goodbye) */
        s->ref = NULL;
    }
    s->error = 0;
    s->done = 0;
    s->news = 0;
}

/* (asked of Bonjour, which answers later, in register_reply: an error that comes at once is kept as an answer
 * too, and the service is asked for again in RETRY_MS, like one Bonjour refuses later) */
static void service_start(service_t *s)
{
    service_stop(s);
    s->wanted = 1;
    s->waiting_told = 0;
    s->given[0] = '\0';
    s->asked_at = now_ms();
    DNSServiceErrorType e = DNSServiceRegister(&s->ref, 0, kDNSServiceInterfaceIndexAny, s->name, s->type, NULL, NULL,
                                               htons(s->port), TXTRecordGetLength(s->txt),
                                               TXTRecordGetBytesPtr(s->txt), register_reply, s);
    if (e != kDNSServiceErr_NoError) {
        s->ref = NULL;
        s->error = e;
        s->news = 1;
    }
}

/* Bonjour's answers for one service, read without waiting */
static void service_read(service_t *s)
{
    for (int i = 0; s->ref && i < 8; i++) {
        struct pollfd p = {DNSServiceRefSockFD(s->ref), POLLIN, 0};
        if (p.fd < 0 || poll(&p, 1, 0) <= 0) {
            return;
        }
        DNSServiceErrorType e = DNSServiceProcessResult(s->ref);
        if (e != kDNSServiceErr_NoError) {
            /* (the connection to Bonjour broke, e.g. mDNSResponder started anew: asked for again later) */
            DNSServiceRefDeallocate(s->ref);
            s->ref = NULL;
            s->error = e;
            s->done = 0;
            s->news = 1;
        }
    }
}

int
dnssd_register_raop(dnssd_t *dnssd_public, unsigned short port)
{
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (build_raop_txt(dnssd_public)) {
        return -1;
    }
    dnssd->raop.port = port;
    service_start(&dnssd->raop);
    return 0;
}

int
dnssd_register_airplay(dnssd_t *dnssd_public, unsigned short port)
{
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (build_airplay_txt(dnssd_public)) {
        return -1;
    }
    dnssd->airplay.port = port;
    service_start(&dnssd->airplay);
    return 0;
}

int
dnssd_bonjour_check(dnssd_t *dnssd_public, char *text, int size)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    service_t *all[2] = {&dnssd->airplay, &dnssd->raop};
    int news = 0, denied = 0, error = 0, done = 0, waiting = 0;
    const char *failed = NULL;
    uint64_t now = now_ms();

    if (size > 0) {
        text[0] = '\0';
    }
    for (int i = 0; i < 2; i++) {
        service_t *s = all[i];
        if (!s->wanted) {
            continue;
        }
        service_read(s);
        if (s->news) {
            news = 1;
            s->news = 0;
        }
        if (s->ref && !s->done && !s->error && !s->waiting_told && now - s->asked_at >= WAITING_MS) {
            waiting = 1;
        }
        if (s->done) {
            done++;
        } else if (s->error == POLICY_DENIED) {
            denied = 1;
        } else if (s->error) {
            error = s->error;
            failed = s->type;
        }
    }
    /* what Bonjour refused or lost is asked for again, until it works (e.g. once the user allows local network
     * access in System Settings) */
    for (int i = 0; i < 2; i++) {
        service_t *s = all[i];
        if (s->wanted && !s->done && (s->error || !s->ref) && now - s->asked_at >= RETRY_MS) {
            service_start(s);
        }
    }
    if (!news) {
        if (waiting) {
            /* (said once for the registrations waiting now, not once for each) */
            for (int i = 0; i < 2; i++) {
                if (all[i]->ref && !all[i]->done && !all[i]->error) {
                    all[i]->waiting_told = 1;
                }
            }
            snprintf(text, (size_t) size, "no answer for %d s (macOS's local network alert waits for the user)",
                     WAITING_MS / 1000);
            return DNSSD_BONJOUR_WAITING;
        }
        return DNSSD_BONJOUR_SAME;
    }
    if (denied) {
        snprintf(text, (size_t) size, "macOS's local network privacy has not allowed the announcement");
        return DNSSD_BONJOUR_DENIED;
    }
    if (failed) {
        snprintf(text, (size_t) size, "%s not announced, error %d", failed, error);
        return DNSSD_BONJOUR_FAILED;
    }
    if (done == 2) {
        snprintf(text, (size_t) size, "announced as \"%s\" (_airplay._tcp) and \"%s\" (_raop._tcp), port %u",
                 dnssd->airplay.given, dnssd->raop.given, (unsigned) dnssd->airplay.port);
        return DNSSD_BONJOUR_ANNOUNCED;
    }
    return DNSSD_BONJOUR_SAME; /* (the other one is still on its way) */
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
    if (dnssd) {
        service_stop(&dnssd->raop);
        dnssd->raop.wanted = 0;
    }
}

void
dnssd_unregister_airplay(dnssd_t *dnssd_public)
{
    dnssd_private_t *dnssd = (dnssd_private_t *) dnssd_public->dnssd_private;
    if (dnssd) {
        service_stop(&dnssd->airplay);
        dnssd->airplay.wanted = 0;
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

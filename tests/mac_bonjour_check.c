/*
 * macOS: is the receiver seen through Bonjour as an iPad sees it? (tests/mac_checks.sh)
 *
 *   mac_bonjour_check <name> <port> [seconds]
 *
 * Registers a control service of its own ("<name> Kontrol", _airplay._tcp), browses _airplay._tcp and _raop._tcp
 * and resolves what it finds. The receiver must be there under <name> (_airplay._tcp) and "<12 hex>@<name>"
 * (_raop._tcp), on <port>, with the TXT keys an iPad reads.
 * Exit: 0 seen and right; 1 missing or wrong; 2 Bonjour does not work on this computer (the control is not seen
 * either: nothing can be told about the receiver).
 */
#include <arpa/inet.h>
#include <dns_sd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/time.h>
#include <time.h>

#define MAX_FOUND 32

static const char *want_name;
static unsigned want_port;
static int control_seen, airplay_ok, raop_ok, problems;

struct found {
	char name[256], type[64], domain[256];
	uint32_t iface;
};
static struct found found[MAX_FOUND];
static int found_n;

static double now_s(void)
{
	struct timeval tv;
	gettimeofday(&tv, NULL);
	return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static void run_for(DNSServiceRef ref, double seconds)
{
	int fd = DNSServiceRefSockFD(ref);
	double end = now_s() + seconds;
	while (now_s() < end) {
		fd_set set;
		FD_ZERO(&set);
		FD_SET(fd, &set);
		double left = end - now_s();
		struct timeval tv = {(time_t)left, (int)((left - (double)(time_t)left) * 1e6)};
		if (select(fd + 1, &set, NULL, NULL, &tv) > 0)
			DNSServiceProcessResult(ref);
	}
}

static int txt_has(uint16_t len, const unsigned char *txt, const char *key, char *value, size_t size)
{
	uint8_t vlen = 0;
	const void *v = TXTRecordGetValuePtr(len, txt, key, &vlen);
	if (!v)
		return 0;
	if (value && size) {
		size_t n = vlen < size - 1 ? vlen : size - 1;
		memcpy(value, v, n);
		value[n] = '\0';
	}
	return 1;
}

struct resolving {
	const char *type;
	int done;
};

static void DNSSD_API resolved(DNSServiceRef ref, DNSServiceFlags flags, uint32_t iface, DNSServiceErrorType err,
			       const char *fullname, const char *host, uint16_t port_be, uint16_t txt_len,
			       const unsigned char *txt, void *context)
{
	(void)ref;
	(void)flags;
	(void)iface;
	struct resolving *r = context;
	r->done = 1;
	if (err != kDNSServiceErr_NoError) {
		printf("FAIL %s: could not be resolved (%d)\n", fullname, (int)err);
		problems++;
		return;
	}
	unsigned port = ntohs(port_be);
	printf("     %s -> %s port %u, TXT %u bytes\n", fullname, host, port, (unsigned)txt_len);
	if (port != want_port) {
		printf("FAIL %s: port %u, not %u\n", fullname, port, want_port);
		problems++;
		return;
	}
	static const char *const airplay_keys[] = {"deviceid", "features", "flags", "model", "pk", "pi", "srcvers", "vv", NULL};
	static const char *const raop_keys[] = {"ch", "cn", "et", "ft", "am", "md", "pk", "sr", "ss", "tp", "vs", "vn", NULL};
	const char *const *keys = !strcmp(r->type, "_airplay._tcp") ? airplay_keys : raop_keys;
	int ok = 1;
	for (int i = 0; keys[i]; i++) {
		char value[300];
		if (!txt_has(txt_len, txt, keys[i], value, sizeof(value))) {
			printf("FAIL %s: no \"%s\" in its TXT record\n", fullname, keys[i]);
			ok = 0;
		} else {
			printf("     %s=%s\n", keys[i], value);
		}
	}
	if (!ok) {
		problems++;
		return;
	}
	if (!strcmp(r->type, "_airplay._tcp"))
		airplay_ok = 1;
	else
		raop_ok = 1;
}

static void DNSSD_API browsed(DNSServiceRef ref, DNSServiceFlags flags, uint32_t iface, DNSServiceErrorType err,
			      const char *name, const char *type, const char *domain, void *context)
{
	(void)ref;
	(void)context;
	if (err != kDNSServiceErr_NoError || !(flags & kDNSServiceFlagsAdd))
		return;
	printf("     seen: \"%s\" %s%s (interface %u)\n", name, type, domain, (unsigned)iface);
	char control[300];
	snprintf(control, sizeof(control), "%s Kontrol", want_name);
	if (!strcmp(name, control))
		control_seen = 1;
	if (found_n < MAX_FOUND) {
		struct found *f = &found[found_n++];
		snprintf(f->name, sizeof(f->name), "%s", name);
		snprintf(f->type, sizeof(f->type), "%s", type);
		snprintf(f->domain, sizeof(f->domain), "%s", domain);
		f->iface = iface;
	}
}

static void DNSSD_API registered(DNSServiceRef ref, DNSServiceFlags flags, DNSServiceErrorType err, const char *name,
				 const char *type, const char *domain, void *context)
{
	(void)ref;
	(void)flags;
	(void)type;
	(void)domain;
	(void)context;
	printf("     control registered as \"%s\" (%d)\n", name, (int)err);
}

int main(int argc, char **argv)
{
	if (argc < 3)
		return 1;
	want_name = argv[1];
	want_port = (unsigned)atoi(argv[2]);
	double seconds = argc > 3 ? atof(argv[3]) : 6.0;

	char control[300];
	snprintf(control, sizeof(control), "%s Kontrol", want_name);
	DNSServiceRef reg = NULL;
	if (DNSServiceRegister(&reg, 0, kDNSServiceInterfaceIndexAny, control, "_airplay._tcp", NULL, NULL, htons(49999), 0,
			       NULL, registered, NULL) != kDNSServiceErr_NoError) {
		printf("Bonjour: the control service could not be registered: Bonjour does not work here\n");
		return 2;
	}
	run_for(reg, 1.0);

	DNSServiceRef browse_airplay = NULL, browse_raop = NULL;
	if (DNSServiceBrowse(&browse_airplay, 0, kDNSServiceInterfaceIndexAny, "_airplay._tcp", NULL, browsed, NULL) !=
		    kDNSServiceErr_NoError ||
	    DNSServiceBrowse(&browse_raop, 0, kDNSServiceInterfaceIndexAny, "_raop._tcp", NULL, browsed, NULL) !=
		    kDNSServiceErr_NoError) {
		printf("Bonjour: browsing failed: Bonjour does not work here\n");
		return 2;
	}
	run_for(browse_airplay, seconds / 2);
	run_for(browse_raop, seconds / 2);
	run_for(browse_airplay, 0.5);

	if (!control_seen) {
		printf("Bonjour does not work on this computer (its own control service was not seen)\n");
		return 2;
	}
	size_t want_len = strlen(want_name);
	for (int i = 0; i < found_n; i++) {
		struct found *f = &found[i];
		int airplay = !strncmp(f->type, "_airplay._tcp", 13) && !strcmp(f->name, want_name);
		const char *at = strchr(f->name, '@');
		int raop = !strncmp(f->type, "_raop._tcp", 10) && at && at - f->name == 12 && !strcmp(at + 1, want_name);
		if (!airplay && !raop)
			continue;
		struct resolving r = {airplay ? "_airplay._tcp" : "_raop._tcp", 0};
		DNSServiceRef res = NULL;
		if (DNSServiceResolve(&res, 0, f->iface, f->name, f->type, f->domain, resolved, &r) ==
		    kDNSServiceErr_NoError) {
			double end = now_s() + 5.0;
			while (!r.done && now_s() < end)
				run_for(res, 0.2);
			DNSServiceRefDeallocate(res);
		}
		if (!r.done) {
			printf("FAIL \"%s\" %s could not be resolved within 5 s\n", f->name, f->type);
			problems++;
		}
	}
	(void)want_len;
	DNSServiceRefDeallocate(browse_airplay);
	DNSServiceRefDeallocate(browse_raop);
	DNSServiceRefDeallocate(reg);
	if (!airplay_ok)
		printf("FAIL the receiver is not seen as \"%s\" (_airplay._tcp, port %u)\n", want_name, want_port);
	if (!raop_ok)
		printf("FAIL the receiver is not seen as \"<12 hex>@%s\" (_raop._tcp, port %u)\n", want_name, want_port);
	if (airplay_ok && raop_ok && !problems) {
		printf("ok   the receiver is seen through Bonjour as an iPad sees it\n");
		return 0;
	}
	return 1;
}

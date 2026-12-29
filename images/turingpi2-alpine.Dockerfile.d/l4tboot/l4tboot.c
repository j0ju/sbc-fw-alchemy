/* (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
 *
 * l4tboot: RCM (USB recovery) boot of an NVIDIA Jetson (Tegra234: Orin NX,
 * Orin Nano) from a Linux host, natively and streaming; a replacement for
 * the "tegrarcm_v2 --download" steps of an L4T RCM boot (flash.sh
 * --rcm-boot, tegraflash.py rcmboot): NVIDIA's tool is an i386 binary and
 * reads each image whole into memory, too much for small hosts (the Turing
 * Pi 2 BMC: armv7, 116 MB RAM).
 *
 * The images are the ones tegraflash generates (signed, for an unfused
 * module zero-key "encrypted"), sent as they are. The protocol as
 * tegrarcm_v2 (L4T r38) does it:
 *
 *  1. boot ROM (RCM): the chip UID is the serial string (descriptor 3);
 *     bct_br, mb1, psc_bl1, bct_mb1, in this order, each as bulk OUT
 *     transfers (no header, no answer, no zero length packet)
 *  2. MB1 (--pollbl): one bulk IN, 68 bytes: the version string (64) and
 *     last_boot_error (u32 LE)
 *  3. MB1: bct_mem, blob, the same way
 *
 * The device: USB vendor 0955 (NVIDIA), the first one, or the one at a
 * port (-p, eg. 2-1.1) or device path (-d /dev/bus/usb/002/005).
 * The images: as "--download TYPE FILE" (tegrarcm_v2's options), or the
 * "--download" options of DIR/rcmbootcmd.txt (tegraflash's rcmboot dir).
 *
 * The blob (tegrahost_v2 --generateblob): a header of 0x450 bytes, then the
 * files back to back (no padding):
 *   0x000  "blob\0\0\0\0"
 *   0x008  SHA-512 of 0x048..0x44f
 *   0x048  u32 random (tegrahost: srand(time), rand())
 *   0x04c  u32 count (max 64)
 *   0x050  count x { u32 type, u32 offset, u32 0, u32 size }, rest zero
 * The firmware files in it are signed each (NVDA header), the kernel
 * (boot.img) and its DTB are not. In place of a blob, l4tboot takes a blob
 * list ("TYPE FILE" lines, # comments; paths relative to the list) and
 * builds the blob while it sends it: the parts can be shared between
 * module variants. --split makes the files and a list from a blob.
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <linux/usbdevice_fs.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define NV_VID		0x0955
#define CHUNK		(64 * 1024)	/* bulk OUT transfer size */
#define WRITE_TMO_MS	10000
#define READ_TMO_MS	5000

enum { PH_BR = 1, PH_MB1 = 2 };
static const struct itype {
	const char *name;
	int phase;
	int nvda;	/* must start with "NVDA" (signed header) */
} itypes[] = {
	{ "bct_br",			PH_BR,	0 },
	{ "mb1",			PH_BR,	1 },
	{ "psc_bl1",			PH_BR,	1 },
	{ "bct_mb1",			PH_BR,	1 },
	{ "bct_mem",			PH_MB1,	0 },
	{ "multi_sku_platfo_data",	PH_MB1,	0 },
	{ "blob",			PH_MB1,	0 },
};
#define NTYPES (sizeof(itypes) / sizeof(itypes[0]))

static const char *files[NTYPES];
static int verbose;
static int timeout_s = 30;
static const char *opt_port, *opt_dev;
static char *rcm_args;	/* rcmbootcmd.txt, kept for files[] */
static const char *opt_out;	/* -o: the blob to a file, no USB */

/* blob entry types (tegrahost_v2, T23x) */
static const struct btype {
	const char *name;
	unsigned id;
} btypes[] = {
	{ "bootloader", 0x2b },	{ "psc_fw", 0x11 },	{ "mts_mce", 0x08 },
	{ "tsec_fw", 0x13 },	{ "mb2_applet", 0x3e },	{ "mb2_bootloader", 0x06 },
	{ "xusb_fw", 0x24 },	{ "pva_fw", 0x3b },	{ "dce_fw", 0x1f },
	{ "nvdec", 0x07 },	{ "bpmp_fw", 0x0f },	{ "bpmp_fw_dtb", 0x10 },
	{ "rce_fw", 0x23 },	{ "ape_fw", 0x21 },	{ "spe_fw", 0x25 },
	{ "tos", 0x27 },	{ "eks", 0x29 },	{ "kernel", 0x2d },
	{ "kernel_dtb", 0x2e },
};
#define NBTYPES (sizeof(btypes) / sizeof(btypes[0]))
#define BLOB_HDR	0x450
#define BLOB_MAX	64

struct usb {
	int fd;
	unsigned ep_in, ep_out, iface;
	char path[64];
};

static void die(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fputs("l4tboot: ", stderr);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(1);
}

static void info(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	fflush(stdout);
}

static double now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static int set_image(const char *type, const char *file)
{
	for (unsigned i = 0; i < NTYPES; i++)
		if (!strcmp(type, itypes[i].name)) {
			files[i] = file;
			return 0;
		}
	return -1;
}

/* the --download TYPE FILE pairs of tegraflash's rcmbootcmd.txt */
static void read_rcmbootcmd(const char *path)
{
	FILE *f = fopen(path, "r");
	if (!f)
		die("%s: %s", path, strerror(errno));
	size_t sz = 0;
	rcm_args = NULL;
	if (getdelim(&rcm_args, &sz, '\0', f) < 0)
		die("%s: empty", path);
	fclose(f);
	char *save = NULL, *t = strtok_r(rcm_args, " \t\r\n", &save);
	while (t) {
		if (!strcmp(t, "--download")) {
			char *type = strtok_r(NULL, " \t\r\n", &save);
			char *file = strtok_r(NULL, " \t\r\n", &save);
			if (!type || !file)
				die("%s: --download without TYPE FILE", path);
			if (set_image(type, file))
				die("%s: unknown image type %s", path, type);
		}
		t = strtok_r(NULL, " \t\r\n", &save);
	}
}

/* the first interface with a bulk IN and a bulk OUT endpoint */
static int parse_desc(const uint8_t *d, ssize_t n, struct usb *u, unsigned *vid, unsigned *pid)
{
	if (n < 18 || d[1] != 1)
		return -1;
	*vid = d[8] | d[9] << 8;
	*pid = d[10] | d[11] << 8;
	int iface = -1;
	unsigned in = 0, out = 0;
	for (ssize_t o = d[0]; o + 2 <= n && d[o] >= 2; o += d[o]) {
		if (d[o + 1] == 4 && o + 3 <= n) {	/* interface */
			if (in && out)
				break;
			iface = d[o + 2];
			in = out = 0;
		} else if (d[o + 1] == 5 && o + 4 <= n && iface >= 0 && (d[o + 3] & 3) == 2) {
			if (d[o + 2] & 0x80)
				in = in ? in : d[o + 2];
			else
				out = out ? out : d[o + 2];
		}
	}
	if (!in || !out)
		return -1;
	u->iface = iface;
	u->ep_in = in;
	u->ep_out = out;
	return 0;
}

static int try_open(const char *path, struct usb *u)
{
	uint8_t d[1024];
	unsigned vid, pid;
	int fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		return -1;
	ssize_t n = read(fd, d, sizeof d);
	if (parse_desc(d, n, u, &vid, &pid) || vid != NV_VID) {
		close(fd);
		errno = ENODEV;
		return -1;
	}
	unsigned iface = u->iface;
	if (ioctl(fd, USBDEVFS_CLAIMINTERFACE, &iface) < 0) {
		int e = errno;
		close(fd);
		errno = e;
		return -1;
	}
	u->fd = fd;
	snprintf(u->path, sizeof u->path, "%s", path);
	if (verbose)
		info("%s: %04x:%04x, interface %u, bulk in 0x%02x out 0x%02x\n",
		     path, vid, pid, u->iface, u->ep_in, u->ep_out);
	return 0;
}

static int port_path(const char *port, char *buf, size_t len)
{
	char p[128];
	unsigned bus, dev;
	FILE *f;
	snprintf(p, sizeof p, "/sys/bus/usb/devices/%s/busnum", port);
	if (!(f = fopen(p, "r")))
		return -1;
	int ok = fscanf(f, "%u", &bus) == 1;
	fclose(f);
	snprintf(p, sizeof p, "/sys/bus/usb/devices/%s/devnum", port);
	if (!ok || !(f = fopen(p, "r")))
		return -1;
	ok = fscanf(f, "%u", &dev) == 1;
	fclose(f);
	if (!ok)
		return -1;
	snprintf(buf, len, "/dev/bus/usb/%03u/%03u", bus, dev);
	return 0;
}

static int find_open(struct usb *u)
{
	char path[64];
	if (opt_dev)
		return try_open(opt_dev, u);
	if (opt_port)
		return port_path(opt_port, path, sizeof path) ? -1 : try_open(path, u);
	DIR *b = opendir("/dev/bus/usb");
	if (!b)
		return -1;
	struct dirent *be, *de;
	int rc = -1;
	while (rc && (be = readdir(b))) {
		if (be->d_name[0] == '.')
			continue;
		char bp[300];
		snprintf(bp, sizeof bp, "/dev/bus/usb/%s", be->d_name);
		DIR *dd = opendir(bp);
		if (!dd)
			continue;
		while (rc && (de = readdir(dd))) {
			if (de->d_name[0] == '.')
				continue;
			snprintf(path, sizeof path, "%.30s/%.20s", bp, de->d_name);
			rc = try_open(path, u);
		}
		closedir(dd);
	}
	closedir(b);
	return rc;
}

/* waits up to timeout_s for the device */
static void usb_open(struct usb *u, const char *what)
{
	double end = now() + timeout_s;
	int said = 0;
	while (find_open(u)) {
		if (now() > end)
			die("%s: no NVIDIA USB device (%04x:*)%s%s after %ds", what, NV_VID,
			    opt_port ? " at port " : opt_dev ? " " : "",
			    opt_port ? opt_port : opt_dev ? opt_dev : "", timeout_s);
		if (verbose && !said++)
			info("%s: waiting for the device\n", what);
		usleep(200000);
	}
}

static void usb_close(struct usb *u)
{
	unsigned iface = u->iface;
	ioctl(u->fd, USBDEVFS_RELEASEINTERFACE, &iface);
	close(u->fd);
	u->fd = -1;
}

static int bulk(struct usb *u, unsigned ep, void *buf, unsigned len, unsigned tmo)
{
	struct usbdevfs_bulktransfer bt = { .ep = ep, .len = len, .timeout = tmo, .data = buf };
	return ioctl(u->fd, USBDEVFS_BULK, &bt);
}

/* the UID: the serial string (UTF-16LE), its bytes reversed (tegrarcm_v2) */
static void read_uid(struct usb *u)
{
	uint8_t d[255];
	struct usbdevfs_ctrltransfer ct = {
		.bRequestType = 0x80, .bRequest = 6, .wValue = 0x0303, .wIndex = 0,
		.wLength = sizeof d, .timeout = READ_TMO_MS, .data = d,
	};
	int n = ioctl(u->fd, USBDEVFS_CONTROL, &ct);
	if (n < 2 || d[0] > n || d[0] & 1 || d[1] != 3) {
		fprintf(stderr, "l4tboot: warning: no chip UID (serial string): %s\n",
			n < 0 ? strerror(errno) : "bad descriptor");
		return;
	}
	char s[128];
	int k = 0;
	for (int i = d[0] - 2; i >= 2 && k < (int)sizeof s - 1; i -= 2)
		s[k++] = d[i];
	s[k] = 0;
	info("BR_CID: 0x%s\n", s);
}

/* SHA-512 (FIPS 180-4), for the blob header */
static const uint64_t sha512_k[80] = {
	0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL,
	0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL, 0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL,
	0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
	0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL,
	0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL, 0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL,
	0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
	0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL,
	0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL, 0x06ca6351e003826fULL, 0x142929670a0e6e70ULL,
	0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
	0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL,
	0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL, 0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL,
	0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
	0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL,
	0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL, 0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL,
	0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
	0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL,
	0xca273eceea26619cULL, 0xd186b8c721c0c207ULL, 0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL,
	0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
	0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL,
	0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL, 0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL,
};

#define ROR64(x, n) (((x) >> (n)) | ((x) << (64 - (n))))

static void sha512_block(uint64_t h[8], const uint8_t *p)
{
	uint64_t w[80], a, b, c, d, e, f, g, k;
	for (int i = 0; i < 16; i++) {
		w[i] = 0;
		for (int j = 0; j < 8; j++)
			w[i] = w[i] << 8 | p[i * 8 + j];
	}
	for (int i = 16; i < 80; i++) {
		uint64_t s0 = ROR64(w[i - 15], 1) ^ ROR64(w[i - 15], 8) ^ (w[i - 15] >> 7);
		uint64_t s1 = ROR64(w[i - 2], 19) ^ ROR64(w[i - 2], 61) ^ (w[i - 2] >> 6);
		w[i] = w[i - 16] + s0 + w[i - 7] + s1;
	}
	a = h[0]; b = h[1]; c = h[2]; d = h[3]; e = h[4]; f = h[5]; g = h[6]; k = h[7];
	for (int i = 0; i < 80; i++) {
		uint64_t t1 = k + (ROR64(e, 14) ^ ROR64(e, 18) ^ ROR64(e, 41)) + ((e & f) ^ (~e & g))
			      + sha512_k[i] + w[i];
		uint64_t t2 = (ROR64(a, 28) ^ ROR64(a, 34) ^ ROR64(a, 39)) + ((a & b) ^ (a & c) ^ (b & c));
		k = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
	}
	h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += k;
}

static void sha512(const uint8_t *data, size_t len, uint8_t out[64])
{
	uint64_t h[8] = {
		0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
		0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL,
	};
	uint8_t blk[128];
	size_t i = 0;
	for (; len - i >= 128; i += 128)
		sha512_block(h, data + i);
	size_t r = len - i;
	memset(blk, 0, sizeof blk);
	memcpy(blk, data + i, r);
	blk[r] = 0x80;
	if (r >= 112) {
		sha512_block(h, blk);
		memset(blk, 0, sizeof blk);
	}
	uint64_t bits = (uint64_t)len * 8;
	for (int j = 0; j < 8; j++)
		blk[127 - j] = bits >> (8 * j);
	sha512_block(h, blk);
	for (int j = 0; j < 64; j++)
		out[j] = h[j / 8] >> (56 - 8 * (j % 8));
}

static void put32(uint8_t *p, uint32_t v)
{
	p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24;
}

static uint32_t get32(const uint8_t *p)
{
	return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

/* where the images go: the device (bulk OUT) or a file (-o); buffered:
 * an image is one stream of full packets, only its end may be short (a
 * short packet ends the transfer for the device: a blob built from parts
 * must not have one at each part's end) */
struct sink {
	struct usb *u;
	int fd;
	const char *what;
	off_t at;
	size_t len;
	uint8_t buf[CHUNK];
};

static void flush(struct sink *k)
{
	for (size_t o = 0; o < k->len;) {
		int w = k->u ? bulk(k->u, k->u->ep_out, k->buf + o, k->len - o, WRITE_TMO_MS)
			     : (int)write(k->fd, k->buf + o, k->len - o);
		if (w <= 0)
			die("%s: %s at %lld: %s", k->what, k->u ? "USB write" : "write",
			    (long long)(k->at + o), w ? strerror(errno) : "nothing written");
		o += w;
	}
	k->at += k->len;
	k->len = 0;
}

static void out(struct sink *k, const uint8_t *buf, size_t n)
{
	while (n) {
		size_t c = sizeof k->buf - k->len < n ? sizeof k->buf - k->len : n;
		memcpy(k->buf + k->len, buf, c);
		k->len += c;
		buf += c;
		n -= c;
		if (k->len == sizeof k->buf)
			flush(k);
	}
}

/* streams a file; nvda: it has to start with a signed header */
static off_t out_file(struct sink *k, int dirfd, const char *file, int nvda)
{
	int fd = openat(dirfd, file, O_RDONLY | O_CLOEXEC);
	struct stat st;
	if (fd < 0 || fstat(fd, &st))
		die("%s: %s", file, strerror(errno));
	posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL);
	static uint8_t buf[CHUNK];
	off_t done = 0;
	while (done < st.st_size) {
		ssize_t n = read(fd, buf, sizeof buf);
		if (n <= 0)
			die("%s: %s", file, n ? strerror(errno) : "short read");
		if (!done && nvda && (n < 4 || memcmp(buf, "NVDA", 4)))
			die("%s: no signed header (NVDA): not an image for %s", file, k->what);
		out(k, buf, n);
		done += n;
		/* the page cache (blob: ~80 MB): not on a small host */
		if (done % (4 * 1024 * 1024) == 0 || done == st.st_size)
			posix_fadvise(fd, 0, done, POSIX_FADV_DONTNEED);
	}
	close(fd);
	return done;
}

static int btype_id(const char *name)
{
	for (unsigned i = 0; i < NBTYPES; i++)
		if (!strcmp(name, btypes[i].name))
			return btypes[i].id;
	char *e;
	unsigned long v = strtoul(name, &e, 0);
	return *name && !*e && v < 0x100 ? (int)v : -1;
}

static const char *btype_name(unsigned id, char *buf)
{
	for (unsigned i = 0; i < NBTYPES; i++)
		if (btypes[i].id == id)
			return btypes[i].name;
	sprintf(buf, "0x%02x", id);
	return buf;
}

static int is_raw_blob(const char *file)
{
	char m[8] = { 0 };
	int fd = open(file, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		die("%s: %s", file, strerror(errno));
	ssize_t n = read(fd, m, sizeof m);
	close(fd);
	return n == 8 && !memcmp(m, "blob\0\0\0\0", 8);
}

/* a blob list: builds the header, then streams the files */
static off_t out_blob_list(struct sink *k, const char *list)
{
	FILE *f = fopen(list, "r");
	if (!f)
		die("%s: %s", list, strerror(errno));
	char *dir = strdup(list), *sl = strrchr(dir, '/');
	if (sl)
		sl[1] = 0;
	else
		strcpy(dir, ".");
	int dirfd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (dirfd < 0)
		die("%s: %s", dir, strerror(errno));
	char *files_[BLOB_MAX], *line = NULL;
	size_t lsz = 0;
	unsigned n = 0, ln = 0;
	uint8_t hdr[BLOB_HDR];
	uint32_t off = BLOB_HDR;
	memset(hdr, 0, sizeof hdr);
	while (getline(&line, &lsz, f) >= 0) {
		ln++;
		char *h = strchr(line, '#');
		if (h)
			*h = 0;
		char type[64], file[512];
		int c = sscanf(line, "%63s %511s", type, file);
		if (c <= 0)
			continue;
		if (c != 2)
			die("%s:%u: TYPE FILE expected", list, ln);
		int id = btype_id(type);
		if (id < 0)
			die("%s:%u: unknown blob entry type %s", list, ln, type);
		if (n == BLOB_MAX)
			die("%s: more than %d entries", list, BLOB_MAX);
		struct stat st;
		if (fstatat(dirfd, file, &st, 0))
			die("%s:%u: %s: %s", list, ln, file, strerror(errno));
		uint8_t *e = hdr + 0x50 + 16 * n;
		put32(e, id);
		put32(e + 4, off);
		put32(e + 12, st.st_size);
		off += st.st_size;
		files_[n++] = strdup(file);
	}
	free(line);
	fclose(f);
	if (!n)
		die("%s: no entries", list);
	memcpy(hdr, "blob\0\0\0\0", 8);
	srand(time(NULL) ^ getpid());
	put32(hdr + 0x48, rand());
	put32(hdr + 0x4c, n);
	sha512(hdr + 0x48, BLOB_HDR - 0x48, hdr + 8);
	out(k, hdr, sizeof hdr);
	for (unsigned i = 0; i < n; i++) {
		char nb[8];
		uint8_t *e = hdr + 0x50 + 16 * i;
		if (verbose > 1)
			info("  %-14s %9u %s\n", btype_name(get32(e), nb), get32(e + 12), files_[i]);
		/* signed firmware (all but kernel and its DTB): NVDA */
		out_file(k, dirfd, files_[i], get32(e) != 0x2d && get32(e) != 0x2e);
		free(files_[i]);
	}
	close(dirfd);
	free(dir);
	return off;
}

static void send_image(struct sink *k, unsigned i)
{
	const char *file = files[i];
	int list = !strcmp(itypes[i].name, "blob") && !is_raw_blob(file);
	double t0 = now();
	off_t size;
	k->what = itypes[i].name;
	info("Sending %s: %s%s\n", itypes[i].name, file, list ? " (blob list)" : "");
	if (list)
		size = out_blob_list(k, file);
	else
		size = out_file(k, AT_FDCWD, file, itypes[i].nvda);
	flush(k);
	if (verbose) {
		double dt = now() - t0;
		info("  %lld bytes, %.1f s, %.1f MB/s\n", (long long)size, dt, dt > 0 ? size / dt / 1e6 : 0);
	}
}

/* --split BLOB DIR: the entries as files and DIR/blob.list */
static int split_blob(const char *blob, const char *dir)
{
	FILE *f = fopen(blob, "rb");
	uint8_t hdr[BLOB_HDR], sum[64];
	if (!f || fread(hdr, 1, sizeof hdr, f) != sizeof hdr || memcmp(hdr, "blob\0\0\0\0", 8))
		die("%s: not a blob", blob);
	unsigned n = get32(hdr + 0x4c);
	if (n > BLOB_MAX)
		die("%s: %u entries", blob, n);
	sha512(hdr + 0x48, BLOB_HDR - 0x48, sum);
	if (memcmp(sum, hdr + 8, 64))
		fprintf(stderr, "l4tboot: warning: %s: header SHA-512 mismatch\n", blob);
	if (mkdir(dir, 0755) && errno != EEXIST)
		die("%s: %s", dir, strerror(errno));
	char path[1024];
	snprintf(path, sizeof path, "%s/blob.list", dir);
	FILE *l = fopen(path, "w");
	if (!l)
		die("%s: %s", path, strerror(errno));
	fprintf(l, "# blob list (l4tboot --split %s): TYPE FILE\n", blob);
	static uint8_t buf[CHUNK];
	for (unsigned i = 0; i < n; i++) {
		uint8_t *e = hdr + 0x50 + 16 * i;
		char nb[8], name[64];
		const char *tn = btype_name(get32(e), nb);
		uint32_t o = get32(e + 4), sz = get32(e + 12);
		snprintf(name, sizeof name, "%02u-%s.bin", i, tn);
		snprintf(path, sizeof path, "%s/%s", dir, name);
		FILE *w = fopen(path, "wb");
		if (!w || fseeko(f, o, SEEK_SET))
			die("%s: %s", path, strerror(errno));
		for (uint32_t left = sz; left;) {
			size_t c = left < sizeof buf ? left : sizeof buf;
			if (fread(buf, 1, c, f) != c || fwrite(buf, 1, c, w) != c)
				die("%s: short read/write", path);
			left -= c;
		}
		fclose(w);
		fprintf(l, "%-14s %s\n", tn, name);
		info("%-14s %9u %s\n", tn, sz, name);
	}
	fclose(l);
	fclose(f);
	return 0;
}

static void send_phase(struct sink *k, int phase)
{
	for (unsigned i = 0; i < NTYPES; i++)
		if (itypes[i].phase == phase && files[i])
			send_image(k, i);
}

/* MB1 (--pollbl): its version and the last boot error */
static void poll_bl(struct usb *u)
{
	uint8_t d[512];
	double end = now() + timeout_s;
	int n;
	while ((n = bulk(u, u->ep_in, d, sizeof d, READ_TMO_MS)) < 0) {
		if (now() > end)
			die("MB1: no answer: %s", strerror(errno));
		/* re-enumerated: open it again */
		if (errno == ENODEV || errno == ENOENT || errno == ESHUTDOWN) {
			close(u->fd);
			usb_open(u, "MB1");
		}
	}
	if (n < 68)
		die("MB1: short answer (%d bytes)", n);
	d[63] = 0;
	info("BL: version %s, last_boot_error: %u\n", (char *)d,
	     d[64] | d[65] << 8 | d[66] << 16 | (unsigned)d[67] << 24);
}

static void usage(int rc)
{
	fprintf(rc ? stderr : stdout,
		"usage: l4tboot [-v] [-t SECS] [-p PORT | -d DEVICE] [-C DIR] [--download TYPE FILE]...\n"
		"       l4tboot [-v] [-C DIR] -o FILE [--download blob LIST]\n"
		"       l4tboot --split BLOB DIR\n"
		"RCM boot of an NVIDIA Jetson (Tegra234), the images of tegraflash's rcmboot\n"
		"  --download TYPE FILE  an image, TYPE: bct_br mb1 psc_bl1 bct_mb1 bct_mem blob\n"
		"                        (none: those of DIR/rcmbootcmd.txt); blob: a blob or\n"
		"                        a blob list (TYPE FILE lines, relative to the list)\n"
		"  -o, --output FILE     write the blob to FILE, no device\n"
		"  --split BLOB DIR      unpack BLOB: its entries and DIR/blob.list\n"
		"  -C, --dir DIR         change to DIR first\n"
		"  -p, --port PORT       the device at USB port PORT (eg. 2-1.1)\n"
		"  -d, --device DEVICE   the device DEVICE (eg. /dev/bus/usb/002/005)\n"
		"  -t, --timeout SECS    wait for the device (RCM, MB1) up to SECS (30)\n"
		"  -v, --verbose         more output\n");
	exit(rc);
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "download", required_argument, 0, 'D' },
		{ "dir", required_argument, 0, 'C' },
		{ "port", required_argument, 0, 'p' },
		{ "device", required_argument, 0, 'd' },
		{ "timeout", required_argument, 0, 't' },
		{ "verbose", no_argument, 0, 'v' },
		{ "output", required_argument, 0, 'o' },
		{ "split", no_argument, 0, 'S' },
		{ "help", no_argument, 0, 'h' },
		{ 0, 0, 0, 0 }
	};
	int c, any = 0, split = 0;
	const char *dir = NULL;
	setvbuf(stdout, NULL, _IOLBF, 0);
	while ((c = getopt_long(argc, argv, "C:p:d:t:o:vh", lo, NULL)) != -1) {
		switch (c) {
		case 'D':
			if (optind >= argc)
				usage(2);
			if (set_image(optarg, argv[optind]))
				die("unknown image type %s", optarg);
			optind++;
			any = 1;
			break;
		case 'C': dir = optarg; break;
		case 'p': opt_port = optarg; break;
		case 'd': opt_dev = optarg; break;
		case 't': timeout_s = atoi(optarg); break;
		case 'v': verbose++; break;
		case 'o': opt_out = optarg; break;
		case 'S': split = 1; break;
		case 'h': usage(0); break;
		default: usage(2);
		}
	}
	if (split) {
		if (argc - optind != 2)
			usage(2);
		return split_blob(argv[optind], argv[optind + 1]);
	}
	if (optind != argc)
		usage(2);
	if (dir && chdir(dir))
		die("%s: %s", dir, strerror(errno));
	if (!any)
		read_rcmbootcmd("rcmbootcmd.txt");
	for (unsigned i = 0; i < NTYPES; i++)
		if (files[i] && access(files[i], R_OK))
			die("%s: %s", files[i], strerror(errno));
	if (opt_out) {
		unsigned b = 0;
		while (strcmp(itypes[b].name, "blob"))
			b++;
		if (!files[b])
			die("no blob image");
		static struct sink k;
		k.fd = open(opt_out, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
		if (k.fd < 0)
			die("%s: %s", opt_out, strerror(errno));
		send_image(&k, b);
		if (close(k.fd))
			die("%s: %s", opt_out, strerror(errno));
		return 0;
	}
	for (unsigned i = 0; i < NTYPES; i++)
		if (!files[i] && strcmp(itypes[i].name, "multi_sku_platfo_data"))
			die("no %s image", itypes[i].name);

	struct usb u = { .fd = -1 };
	static struct sink k;
	k.u = &u;
	double t0 = now();
	usb_open(&u, "RCM");
	read_uid(&u);
	send_phase(&k, PH_BR);
	poll_bl(&u);
	send_phase(&k, PH_MB1);
	usb_close(&u);
	info("done in %.1f s\n", now() - t0);
	free(rcm_args);
	return 0;
}

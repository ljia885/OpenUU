#include "nanowire.h"

#include <CommonCrypto/CommonHMAC.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define NW_MAGIC                0x4EU /* 'N' */
#define NW_MAX_SESSIONS         8
#define NW_TX_RING_SIZE         512
#define NW_RX_SLOTS             8
#define NW_CHALLENGE_LEN        16
#define NW_UDP_TOKEN_LEN        8
#define NW_HMAC_LEN             32

typedef enum {
    NW_UDP_BIND             = 0x01,
    NW_UDP_VIDEO_FRAG       = 0x02,
    NW_UDP_NACK             = 0x03,
    NW_UDP_PING             = 0x04,
    NW_UDP_PONG             = 0x05,
    NW_UDP_DISCOVER_REQ     = 0x06,
    NW_UDP_DISCOVER_RESP    = 0x07
} nw_udp_type_t;

typedef struct __attribute__((packed)) {
    uint8_t  magic;
    uint8_t  pkt_type;      /* NW_UDP_DISCOVER_REQ */
    uint16_t reserved;
    uint32_t nonce;
} nw_udp_discover_req_t;

typedef struct __attribute__((packed)) {
    uint8_t  magic;
    uint8_t  pkt_type;      /* NW_UDP_DISCOVER_RESP */
    uint16_t host_port;
    uint32_t nonce;
    char     hostname[64];
} nw_udp_discover_resp_t;

typedef struct __attribute__((packed)) {
    uint8_t  magic;
    uint8_t  pkt_type;      /* NW_UDP_BIND */
    uint16_t reserved;
    uint32_t session_id;
    uint8_t  udp_token[NW_UDP_TOKEN_LEN];
} nw_udp_bind_pkt_t;

typedef struct __attribute__((packed)) {
    uint8_t  magic;
    uint8_t  pkt_type;      /* NW_UDP_PING or NW_UDP_PONG */
    uint16_t reserved;
    uint32_t session_id;
    uint64_t timestamp_us;
    uint8_t  udp_token[NW_UDP_TOKEN_LEN];
} nw_udp_ping_pkt_t;

typedef struct __attribute__((packed)) {
    uint8_t  magic;
    uint8_t  pkt_type;      /* NW_UDP_VIDEO_FRAG */
    uint8_t  codec;
    uint8_t  flags;
    uint32_t session_id;
    uint32_t window_id;
    uint32_t frame_seq;
    uint16_t frag_idx;
    uint16_t frag_count;
    uint16_t width;
    uint16_t height;
    uint16_t payload_len;
} nw_udp_video_hdr_t;

typedef struct __attribute__((packed)) {
    uint8_t  magic;
    uint8_t  pkt_type;      /* NW_UDP_NACK */
    uint8_t  missing_count; /* 1..24 */
    uint8_t  reserved;
    uint32_t session_id;
    uint32_t window_id;
    uint32_t frame_seq;
    uint16_t missing_idxs[24];
} nw_udp_nack_pkt_t;

static uint64_t nw_now_us(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (uint64_t)tv.tv_sec * 1000000ULL + (uint64_t)tv.tv_usec;
}

static void nw_set_nosigpipe(int fd) {
    int one = 1;
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
}

static void nw_set_tcp_nodelay(int fd) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
}

static void nw_tune_udp_buffers(int fd) {
    const int sizes[] = { 4 * 1024 * 1024, 2 * 1024 * 1024, 1024 * 1024, 512 * 1024 };
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sizes[i], sizeof(sizes[i])) == 0) {
            break;
        }
    }
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        if (setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sizes[i], sizeof(sizes[i])) == 0) {
            break;
        }
    }
}

static bool nw_write_all(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += (size_t)n;
    }
    return true;
}

static bool nw_read_exact(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, buf + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += (size_t)n;
    }
    return true;
}

static bool nw_send_ctrl_frame(int fd, pthread_mutex_t *write_lock, uint8_t type, const uint8_t *payload, uint32_t len) {
    if (len > NW_MAX_CTRL_PAYLOAD || fd < 0) return false;
    uint8_t hdr[4];
    hdr[0] = type;
    hdr[1] = (uint8_t)((len >> 16) & 0xFF);
    hdr[2] = (uint8_t)((len >> 8) & 0xFF);
    hdr[3] = (uint8_t)(len & 0xFF);

    if (write_lock) pthread_mutex_lock(write_lock);
    bool ok = nw_write_all(fd, hdr, 4);
    if (ok && len > 0 && payload != NULL) {
        ok = nw_write_all(fd, payload, len);
    }
    if (write_lock) pthread_mutex_unlock(write_lock);
    return ok;
}

static void nw_compute_hmac(const char *pin, const uint8_t *challenge, uint8_t out_mac[NW_HMAC_LEN]) {
    const char *key = (pin != NULL) ? pin : "";
    CCHmac(kCCHmacAlgSHA256, key, strlen(key), challenge, NW_CHALLENGE_LEN, out_mac);
}

/* ---------------- Local IP Discovery ---------------- */

static bool nw_is_tailscale_ipv4(uint32_t host_order_ip) {
    /* Tailscale CGNAT range: 100.64.0.0/10 -> 100.64.0.0 .. 100.127.255.255 */
    return (host_order_ip & 0xFFC00000U) == 0x64400000U;
}

static bool nw_is_private_lan_ipv4(uint32_t ip) {
    if ((ip & 0xFF000000U) == 0x0A000000U) return true; /* 10.0.0.0/8 */
    if ((ip & 0xFFF00000U) == 0xAC100000U) return true; /* 172.16.0.0/12 */
    if ((ip & 0xFFFF0000U) == 0xC0A80000U) return true; /* 192.168.0.0/16 */
    return false;
}

static bool nw_is_tailscale_ipv6(const struct in6_addr *addr6) {
    /* Tailscale ULA prefix: fd7a:115c:a1e0::/48 */
    const uint8_t prefix[6] = { 0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0 };
    return memcmp(addr6->s6_addr, prefix, 6) == 0;
}

static bool nw_is_ignored_virtual_if(const char *name) {
    /* Exclude macOS VM/sharing bridges (bridge100, vmnet*), AWDL/AirDrop, Low-Latency WLAN, USB/tunnels */
    const char *prefixes[] = {
        "bridge", "vmnet", "vmenet", "vboxnet", "awdl", "llw", "ap", "p2p", "gif", "stf", "XHC", "anpi", "lo"
    };
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); i++) {
        size_t plen = strlen(prefixes[i]);
        if (strncmp(name, prefixes[i], plen) == 0) return true;
    }
    return false;
}

static bool nw_is_physical_lan_if(const char *name) {
    /* macOS Wi-Fi & Ethernet interfaces are en0, en1, ...; Linux eth*, eno*, enp*, wlan*, wl* */
    return strncmp(name, "en", 2) == 0 || strncmp(name, "eth", 3) == 0 || strncmp(name, "wl", 2) == 0;
}

int nw_list_local_ips(nw_local_ip_t *out_ips, int max_ips) {
    if (!out_ips || max_ips <= 0) return 0;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return 0;

    nw_local_ip_t temp[32];
    int count = 0;

    for (struct ifaddrs *ifa = ifap; ifa != NULL && count < 32; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || !ifa->ifa_name) continue;
        if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
        if (nw_is_ignored_virtual_if(ifa->ifa_name)) continue;

        int fam = ifa->ifa_addr->sa_family;
        if (fam == AF_INET) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)ifa->ifa_addr;
            uint32_t ip = ntohl(sin->sin_addr.s_addr);
            bool is_ts = nw_is_tailscale_ipv4(ip);
            bool is_lan = nw_is_private_lan_ipv4(ip);
            if (!is_ts && !is_lan) continue;
            /* Non-Tailscale utun* corporate VPNs shouldn't masquerade as physical Wi-Fi LAN if en* exists */
            if (!is_ts && strncmp(ifa->ifa_name, "utun", 4) == 0) continue;

            char ip_str[64];
            inet_ntop(AF_INET, &sin->sin_addr, ip_str, sizeof(ip_str));
            bool dup = false;
            for (int d = 0; d < count; d++) {
                if (strcmp(temp[d].ip, ip_str) == 0) { dup = true; break; }
            }
            if (dup) continue;

            nw_local_ip_t item;
            memset(&item, 0, sizeof(item));
            snprintf(item.ifname, sizeof(item.ifname), "%s", ifa->ifa_name);
            snprintf(item.ip, sizeof(item.ip), "%s", ip_str);
            item.is_tailscale = is_ts;
            item.is_ipv6 = false;
            temp[count++] = item;
        } else if (fam == AF_INET6) {
            const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)ifa->ifa_addr;
            if (!nw_is_tailscale_ipv6(&sin6->sin6_addr)) continue;

            nw_local_ip_t item;
            memset(&item, 0, sizeof(item));
            snprintf(item.ifname, sizeof(item.ifname), "%s", ifa->ifa_name);
            inet_ntop(AF_INET6, &sin6->sin6_addr, item.ip, sizeof(item.ip));
            item.is_tailscale = true;
            item.is_ipv6 = true;
            temp[count++] = item;
        }
    }
    freeifaddrs(ifap);

    /* Sort: (0) Tailscale IPv4, (1) Physical en* LAN IPv4, (2) Other LAN IPv4, (3) Tailscale IPv6 */
    int out_idx = 0;
    for (int pass = 0; pass < 4 && out_idx < max_ips; pass++) {
        for (int i = 0; i < count && out_idx < max_ips; i++) {
            bool match = false;
            bool phys = nw_is_physical_lan_if(temp[i].ifname);
            if (pass == 0) match = temp[i].is_tailscale && !temp[i].is_ipv6;
            else if (pass == 1) match = !temp[i].is_tailscale && !temp[i].is_ipv6 && phys;
            else if (pass == 2) match = !temp[i].is_tailscale && !temp[i].is_ipv6 && !phys;
            else match = temp[i].is_tailscale && temp[i].is_ipv6;
            if (match) {
                out_ips[out_idx++] = temp[i];
            }
        }
    }
    return out_idx;
}

static void nw_clean_hostname(char *out, size_t out_len) {
    if (!out || out_len == 0) return;
    if (gethostname(out, out_len) != 0) {
        snprintf(out, out_len, "Mac");
        return;
    }
    out[out_len - 1] = '\0';
    size_t n = strlen(out);
    if (n > 6 && strcmp(out + n - 6, ".local") == 0) {
        out[n - 6] = '\0';
    }
}

int nw_discover_peers(
    uint16_t port,
    const char **extra_ips,
    int extra_ip_count,
    int timeout_ms,
    nw_discovered_peer_t *out_peers,
    int max_peers
) {
    if (!out_peers || max_peers <= 0 || port == 0) return 0;

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 0;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one));
    nw_set_nosigpipe(fd);

    nw_local_ip_t my_ips[16];
    int my_ip_count = nw_list_local_ips(my_ips, 16);

    uint32_t nonce = arc4random();
    nw_udp_discover_req_t req;
    req.magic = NW_MAGIC;
    req.pkt_type = NW_UDP_DISCOVER_REQ;
    req.reserved = 0;
    req.nonce = htonl(nonce);

    /* 1. Send to each physical LAN interface's subnet broadcast address */
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || !ifa->ifa_name) continue;
            if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
            if ((ifa->ifa_flags & IFF_BROADCAST) == 0 || !ifa->ifa_broadaddr) continue;
            if (nw_is_ignored_virtual_if(ifa->ifa_name)) continue;
            if (ifa->ifa_broadaddr->sa_family != AF_INET) continue;

            struct sockaddr_in baddr;
            memcpy(&baddr, ifa->ifa_broadaddr, sizeof(baddr));
            baddr.sin_port = htons(port);
            sendto(fd, &req, sizeof(req), 0, (struct sockaddr *)&baddr, sizeof(baddr));
        }
        freeifaddrs(ifap);
    }

    /* 2. Also send to 255.255.255.255 and 127.0.0.1 */
    const char *base_targets[] = { "255.255.255.255", "127.0.0.1" };
    for (size_t i = 0; i < 2; i++) {
        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_len = sizeof(dst);
        dst.sin_family = AF_INET;
        dst.sin_port = htons(port);
        inet_pton(AF_INET, base_targets[i], &dst.sin_addr);
        sendto(fd, &req, sizeof(req), 0, (struct sockaddr *)&dst, sizeof(dst));
    }

    /* 3. Unicast probe any extra candidate IPs (e.g. online Tailscale peers) */
    if (extra_ips && extra_ip_count > 0) {
        for (int i = 0; i < extra_ip_count; i++) {
            if (!extra_ips[i]) continue;
            struct sockaddr_in dst;
            memset(&dst, 0, sizeof(dst));
            dst.sin_len = sizeof(dst);
            dst.sin_family = AF_INET;
            dst.sin_port = htons(port);
            if (inet_pton(AF_INET, extra_ips[i], &dst.sin_addr) == 1) {
                sendto(fd, &req, sizeof(req), 0, (struct sockaddr *)&dst, sizeof(dst));
            }
        }
    }

    uint64_t deadline = nw_now_us() + (uint64_t)(timeout_ms > 20 ? timeout_ms : 120) * 1000ULL;
    int found = 0;
    bool seen_self = false;

    while (nw_now_us() < deadline && found < max_peers) {
        uint64_t rem_us = deadline - nw_now_us();
        int wait_ms = (int)(rem_us / 1000ULL);
        if (wait_ms < 1) wait_ms = 1;

        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        if (poll(&pfd, 1, wait_ms) <= 0) break;

        for (;;) {
            struct sockaddr_in from;
            socklen_t from_len = sizeof(from);
            nw_udp_discover_resp_t resp;
            ssize_t n = recvfrom(fd, &resp, sizeof(resp), MSG_DONTWAIT, (struct sockaddr *)&from, &from_len);
            if (n < (ssize_t)offsetof(nw_udp_discover_resp_t, hostname) + 1) break;
            if (resp.magic != NW_MAGIC || resp.pkt_type != NW_UDP_DISCOVER_RESP) continue;
            if (ntohl(resp.nonce) != nonce) continue;

            char ip_str[64];
            inet_ntop(AF_INET, &from.sin_addr, ip_str, sizeof(ip_str));
            uint32_t host_ip = ntohl(from.sin_addr.s_addr);
            bool is_self = (host_ip == 0x7F000001U);
            for (int m = 0; m < my_ip_count && !is_self; m++) {
                if (strcmp(my_ips[m].ip, ip_str) == 0) is_self = true;
            }

            if (is_self) {
                if (seen_self) continue;
                seen_self = true;
                snprintf(ip_str, sizeof(ip_str), "127.0.0.1");
            } else {
                bool dup = false;
                for (int k = 0; k < found; k++) {
                    if (strcmp(out_peers[k].ip, ip_str) == 0) { dup = true; break; }
                }
                if (dup) continue;
            }

            if (found >= max_peers) break;
            nw_discovered_peer_t *p = &out_peers[found++];
            memset(p, 0, sizeof(*p));
            resp.hostname[sizeof(resp.hostname) - 1] = '\0';
            snprintf(p->hostname, sizeof(p->hostname), "%s", resp.hostname);
            snprintf(p->ip, sizeof(p->ip), "%s", ip_str);
            p->port = ntohs(resp.host_port);
            if (p->port == 0) p->port = port;
            p->is_tailscale = nw_is_tailscale_ipv4(host_ip);
            p->is_loopback = is_self;
        }
    }

    close(fd);
    return found;
}

/* ---------------- Dual-stack socket helper ---------------- */

static int nw_bind_dualstack(int socktype, uint16_t *inout_port) {
    int fd = socket(AF_INET6, socktype, 0);
    if (fd >= 0) {
        int zero = 0;
        int one = 1;
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero));
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        nw_set_nosigpipe(fd);

        struct sockaddr_in6 addr6;
        memset(&addr6, 0, sizeof(addr6));
        addr6.sin6_len = sizeof(addr6);
        addr6.sin6_family = AF_INET6;
        addr6.sin6_addr = in6addr_any;
        addr6.sin6_port = htons(*inout_port);

        if (bind(fd, (struct sockaddr *)&addr6, sizeof(addr6)) == 0) {
            socklen_t alen = sizeof(addr6);
            if (getsockname(fd, (struct sockaddr *)&addr6, &alen) == 0) {
                *inout_port = ntohs(addr6.sin6_port);
            }
            return fd;
        }
        close(fd);
    }

    /* IPv4 fallback */
    fd = socket(AF_INET, socktype, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    nw_set_nosigpipe(fd);

    struct sockaddr_in addr4;
    memset(&addr4, 0, sizeof(addr4));
    addr4.sin_len = sizeof(addr4);
    addr4.sin_family = AF_INET;
    addr4.sin_addr.s_addr = htonl(INADDR_ANY);
    addr4.sin_port = htons(*inout_port);

    if (bind(fd, (struct sockaddr *)&addr4, sizeof(addr4)) != 0) {
        close(fd);
        return -1;
    }
    socklen_t alen = sizeof(addr4);
    if (getsockname(fd, (struct sockaddr *)&addr4, &alen) == 0) {
        *inout_port = ntohs(addr4.sin_port);
    }
    return fd;
}

/* ---------------- Host Implementation ---------------- */

typedef struct {
    uint32_t window_id;
    uint32_t frame_seq;
    uint16_t frag_idx;
    uint16_t pkt_len;
    uint8_t  pkt[sizeof(nw_udp_video_hdr_t) + NW_MAX_FRAG_PAYLOAD];
} nw_tx_ring_slot_t;

typedef struct {
    bool                    in_use;
    uint32_t                session_id;
    int                     tcp_fd;
    pthread_t               tcp_thread;
    pthread_mutex_t         tcp_write_lock;
    uint8_t                 udp_token[NW_UDP_TOKEN_LEN];
    bool                    udp_bound;
    struct sockaddr_storage udp_addr;
    socklen_t               udp_addr_len;
    char                    peer_str[64];
    struct nw_host         *host;
} nw_host_session_t;

struct nw_host {
    int                 tcp_listen_fd;
    int                 udp_fd;
    uint16_t            port;
    atomic_bool         running;
    atomic_uint         next_session_id;
    atomic_uint         next_frame_seq;

    pthread_mutex_t     lock;
    char                pin[64];
    nw_host_session_t   sessions[NW_MAX_SESSIONS];

    pthread_mutex_t     tx_lock;
    uint32_t            tx_ring_cursor;
    nw_tx_ring_slot_t  *tx_ring; /* NW_TX_RING_SIZE slots */

    pthread_t           accept_thread;
    pthread_t           udp_thread;

    nw_host_ctrl_cb     on_ctrl;
    nw_host_session_cb  on_session;
    void               *user_ctx;
};

static void nw_format_sockaddr(const struct sockaddr *sa, char *out, size_t out_len) {
    if (!sa || !out || out_len == 0) return;
    out[0] = '\0';
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *s4 = (const struct sockaddr_in *)sa;
        inet_ntop(AF_INET, &s4->sin_addr, out, (socklen_t)out_len);
    } else if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)sa;
        if (IN6_IS_ADDR_V4MAPPED(&s6->sin6_addr)) {
            struct in_addr v4;
            memcpy(&v4, &s6->sin6_addr.s6_addr[12], 4);
            inet_ntop(AF_INET, &v4, out, (socklen_t)out_len);
        } else {
            inet_ntop(AF_INET6, &s6->sin6_addr, out, (socklen_t)out_len);
        }
    }
}

static void *nw_host_session_thread(void *arg) {
    nw_host_session_t *sess = (nw_host_session_t *)arg;
    nw_host_t *host = sess->host;
    int fd = sess->tcp_fd;
    uint32_t sid = sess->session_id;

    /* Set 5s timeout during initial auth handshake */
    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    uint8_t challenge[NW_CHALLENGE_LEN];
    arc4random_buf(challenge, sizeof(challenge));
    if (!nw_send_ctrl_frame(fd, &sess->tcp_write_lock, NW_MSG_HELLO_CHALLENGE, challenge, sizeof(challenge))) {
        goto cleanup;
    }

    uint8_t hdr[4];
    if (!nw_read_exact(fd, hdr, 4) || hdr[0] != NW_MSG_AUTH_RESPONSE) {
        goto cleanup;
    }
    uint32_t plen = ((uint32_t)hdr[1] << 16) | ((uint32_t)hdr[2] << 8) | (uint32_t)hdr[3];
    if (plen != NW_HMAC_LEN) {
        goto cleanup;
    }
    uint8_t client_mac[NW_HMAC_LEN];
    if (!nw_read_exact(fd, client_mac, NW_HMAC_LEN)) {
        goto cleanup;
    }

    char pin_copy[64];
    pthread_mutex_lock(&host->lock);
    snprintf(pin_copy, sizeof(pin_copy), "%s", host->pin);
    pthread_mutex_unlock(&host->lock);

    uint8_t expected_mac[NW_HMAC_LEN];
    nw_compute_hmac(pin_copy, challenge, expected_mac);
    if (timingsafe_bcmp(client_mac, expected_mac, NW_HMAC_LEN) != 0) {
        nw_send_ctrl_frame(fd, &sess->tcp_write_lock, NW_MSG_AUTH_FAIL, NULL, 0);
        goto cleanup;
    }

    /* Authenticated! Clear receive timeout and send session_id + udp_token */
    struct timeval tv_zero = { .tv_sec = 0, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv_zero, sizeof(tv_zero));

    uint8_t auth_ok[12];
    uint32_t sid_be = htonl(sid);
    memcpy(auth_ok, &sid_be, 4);
    memcpy(auth_ok + 4, sess->udp_token, NW_UDP_TOKEN_LEN);
    if (!nw_send_ctrl_frame(fd, &sess->tcp_write_lock, NW_MSG_AUTH_OK, auth_ok, sizeof(auth_ok))) {
        goto cleanup;
    }

    if (host->on_session) {
        host->on_session(host->user_ctx, sid, true, sess->peer_str);
    }

    uint8_t *payload = NULL;
    uint32_t payload_cap = 0;

    while (atomic_load(&host->running)) {
        if (!nw_read_exact(fd, hdr, 4)) break;
        uint8_t mtype = hdr[0];
        uint32_t mlen = ((uint32_t)hdr[1] << 16) | ((uint32_t)hdr[2] << 8) | (uint32_t)hdr[3];
        if (mlen > NW_MAX_CTRL_PAYLOAD) break;
        if (mlen > payload_cap) {
            uint8_t *nb = (uint8_t *)realloc(payload, mlen);
            if (!nb) break;
            payload = nb;
            payload_cap = mlen;
        }
        if (mlen > 0 && !nw_read_exact(fd, payload, mlen)) break;
        if (host->on_ctrl) {
            host->on_ctrl(host->user_ctx, sid, mtype, payload, mlen);
        }
    }
    free(payload);

    if (host->on_session) {
        host->on_session(host->user_ctx, sid, false, sess->peer_str);
    }

cleanup:
    pthread_mutex_lock(&host->lock);
    if (sess->tcp_fd >= 0) {
        close(sess->tcp_fd);
        sess->tcp_fd = -1;
    }
    sess->udp_bound = false;
    sess->in_use = false;
    pthread_mutex_unlock(&host->lock);
    return NULL;
}

static void *nw_host_accept_loop(void *arg) {
    nw_host_t *host = (nw_host_t *)arg;
    while (atomic_load(&host->running)) {
        struct pollfd pfd = { .fd = host->tcp_listen_fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, 200);
        if (pr <= 0) continue;

        struct sockaddr_storage peer_addr;
        socklen_t peer_len = sizeof(peer_addr);
        int cfd = accept(host->tcp_listen_fd, (struct sockaddr *)&peer_addr, &peer_len);
        if (cfd < 0) continue;

        nw_set_nosigpipe(cfd);
        nw_set_tcp_nodelay(cfd);

        pthread_mutex_lock(&host->lock);
        int slot = -1;
        for (int i = 0; i < NW_MAX_SESSIONS; i++) {
            if (!host->sessions[i].in_use) {
                slot = i;
                break;
            }
        }
        if (slot < 0) {
            pthread_mutex_unlock(&host->lock);
            close(cfd);
            continue;
        }

        nw_host_session_t *sess = &host->sessions[slot];
        sess->in_use = true;
        uint32_t sid = atomic_fetch_add(&host->next_session_id, 1);
        if (sid == 0) sid = atomic_fetch_add(&host->next_session_id, 1);
        sess->session_id = sid;
        sess->tcp_fd = cfd;
        sess->udp_bound = false;
        sess->host = host;
        arc4random_buf(sess->udp_token, NW_UDP_TOKEN_LEN);
        nw_format_sockaddr((struct sockaddr *)&peer_addr, sess->peer_str, sizeof(sess->peer_str));

        if (pthread_create(&sess->tcp_thread, NULL, nw_host_session_thread, sess) == 0) {
            pthread_detach(sess->tcp_thread);
        } else {
            close(cfd);
            sess->tcp_fd = -1;
            sess->in_use = false;
        }
        pthread_mutex_unlock(&host->lock);
    }
    return NULL;
}

static void nw_host_handle_nack(nw_host_t *host, const nw_udp_nack_pkt_t *nack, const struct sockaddr *from, socklen_t from_len) {
    uint32_t sid = ntohl(nack->session_id);
    uint32_t win_id = ntohl(nack->window_id);
    uint32_t fseq = ntohl(nack->frame_seq);
    uint8_t count = nack->missing_count;
    if (count == 0 || count > 24) return;

    /* Verify session is valid */
    bool valid = false;
    pthread_mutex_lock(&host->lock);
    for (int i = 0; i < NW_MAX_SESSIONS; i++) {
        if (host->sessions[i].in_use && host->sessions[i].session_id == sid && host->sessions[i].udp_bound) {
            valid = true;
            break;
        }
    }
    pthread_mutex_unlock(&host->lock);
    if (!valid) return;

    uint8_t retransmit_buf[sizeof(nw_udp_video_hdr_t) + NW_MAX_FRAG_PAYLOAD];
    for (uint8_t m = 0; m < count; m++) {
        uint16_t want_idx = ntohs(nack->missing_idxs[m]);
        uint16_t send_len = 0;

        pthread_mutex_lock(&host->tx_lock);
        for (uint32_t k = 0; k < NW_TX_RING_SIZE; k++) {
            const nw_tx_ring_slot_t *slot = &host->tx_ring[k];
            if (slot->pkt_len > 0 && slot->window_id == win_id && slot->frame_seq == fseq && slot->frag_idx == want_idx) {
                send_len = slot->pkt_len;
                memcpy(retransmit_buf, slot->pkt, send_len);
                break;
            }
        }
        pthread_mutex_unlock(&host->tx_lock);

        if (send_len > 0) {
            nw_udp_video_hdr_t *vh = (nw_udp_video_hdr_t *)retransmit_buf;
            vh->session_id = htonl(sid);
            sendto(host->udp_fd, retransmit_buf, send_len, 0, from, from_len);
        }
    }
}

static void *nw_host_udp_loop(void *arg) {
    nw_host_t *host = (nw_host_t *)arg;
    uint8_t buf[1500];

    while (atomic_load(&host->running)) {
        struct pollfd pfd = { .fd = host->udp_fd, .events = POLLIN, .revents = 0 };
        if (poll(&pfd, 1, 200) <= 0) continue;

        struct sockaddr_storage from;
        socklen_t from_len = sizeof(from);
        ssize_t n = recvfrom(host->udp_fd, buf, sizeof(buf), 0, (struct sockaddr *)&from, &from_len);
        if (n < 8 || buf[0] != NW_MAGIC) continue;

        uint8_t ptype = buf[1];
        if (ptype == NW_UDP_BIND && (size_t)n >= sizeof(nw_udp_bind_pkt_t)) {
            const nw_udp_bind_pkt_t *bp = (const nw_udp_bind_pkt_t *)buf;
            uint32_t sid = ntohl(bp->session_id);
            pthread_mutex_lock(&host->lock);
            for (int i = 0; i < NW_MAX_SESSIONS; i++) {
                nw_host_session_t *s = &host->sessions[i];
                if (s->in_use && s->session_id == sid &&
                    timingsafe_bcmp(s->udp_token, bp->udp_token, NW_UDP_TOKEN_LEN) == 0) {
                    memcpy(&s->udp_addr, &from, from_len);
                    s->udp_addr_len = from_len;
                    s->udp_bound = true;
                    break;
                }
            }
            pthread_mutex_unlock(&host->lock);
        } else if (ptype == NW_UDP_PING && (size_t)n >= sizeof(nw_udp_ping_pkt_t)) {
            nw_udp_ping_pkt_t pong;
            memcpy(&pong, buf, sizeof(nw_udp_ping_pkt_t));
            uint32_t sid = ntohl(pong.session_id);
            bool ok = false;
            pthread_mutex_lock(&host->lock);
            for (int i = 0; i < NW_MAX_SESSIONS; i++) {
                nw_host_session_t *s = &host->sessions[i];
                if (s->in_use && s->session_id == sid &&
                    timingsafe_bcmp(s->udp_token, pong.udp_token, NW_UDP_TOKEN_LEN) == 0) {
                    memcpy(&s->udp_addr, &from, from_len);
                    s->udp_addr_len = from_len;
                    s->udp_bound = true;
                    ok = true;
                    break;
                }
            }
            pthread_mutex_unlock(&host->lock);
            if (ok) {
                pong.pkt_type = NW_UDP_PONG;
                sendto(host->udp_fd, &pong, sizeof(pong), 0, (struct sockaddr *)&from, from_len);
            }
        } else if (ptype == NW_UDP_NACK && (size_t)n >= offsetof(nw_udp_nack_pkt_t, missing_idxs)) {
            nw_host_handle_nack(host, (const nw_udp_nack_pkt_t *)buf, (struct sockaddr *)&from, from_len);
        } else if (ptype == NW_UDP_DISCOVER_REQ && (size_t)n >= sizeof(nw_udp_discover_req_t)) {
            const nw_udp_discover_req_t *req = (const nw_udp_discover_req_t *)buf;
            nw_udp_discover_resp_t resp;
            memset(&resp, 0, sizeof(resp));
            resp.magic = NW_MAGIC;
            resp.pkt_type = NW_UDP_DISCOVER_RESP;
            resp.host_port = htons(host->port);
            resp.nonce = req->nonce;
            nw_clean_hostname(resp.hostname, sizeof(resp.hostname));
            sendto(host->udp_fd, &resp, sizeof(resp), 0, (struct sockaddr *)&from, from_len);
        }
    }
    return NULL;
}

static int nw_bind_host_pair(uint16_t requested_port, int *out_tfd, int *out_ufd, uint16_t *out_port) {
    int attempts = (requested_port == 0) ? 8 : 1;
    for (int i = 0; i < attempts; i++) {
        uint16_t tcp_port = requested_port;
        int tfd = nw_bind_dualstack(SOCK_STREAM, &tcp_port);
        if (tfd < 0) continue;
        if (listen(tfd, 8) != 0) {
            close(tfd);
            continue;
        }
        uint16_t udp_port = tcp_port;
        int ufd = nw_bind_dualstack(SOCK_DGRAM, &udp_port);
        if (ufd >= 0) {
            *out_tfd = tfd;
            *out_ufd = ufd;
            *out_port = tcp_port;
            return 0;
        }
        close(tfd);
    }
    return -1;
}

nw_host_t *nw_host_create(
    uint16_t port,
    const char *pin,
    nw_host_ctrl_cb on_ctrl,
    nw_host_session_cb on_session,
    void *user_ctx
) {
    uint16_t tcp_port = 0;
    int tfd = -1;
    int ufd = -1;
    if (nw_bind_host_pair(port, &tfd, &ufd, &tcp_port) != 0) {
        return NULL;
    }
    nw_tune_udp_buffers(ufd);

    nw_host_t *host = (nw_host_t *)calloc(1, sizeof(nw_host_t));
    if (!host) {
        close(tfd);
        close(ufd);
        return NULL;
    }
    host->tx_ring = (nw_tx_ring_slot_t *)calloc(NW_TX_RING_SIZE, sizeof(nw_tx_ring_slot_t));
    if (!host->tx_ring) {
        free(host);
        close(tfd);
        close(ufd);
        return NULL;
    }

    host->tcp_listen_fd = tfd;
    host->udp_fd = ufd;
    host->port = tcp_port;
    atomic_init(&host->running, true);
    atomic_init(&host->next_session_id, 1);
    atomic_init(&host->next_frame_seq, 1);
    pthread_mutex_init(&host->lock, NULL);
    pthread_mutex_init(&host->tx_lock, NULL);
    for (int i = 0; i < NW_MAX_SESSIONS; i++) {
        host->sessions[i].tcp_fd = -1;
        pthread_mutex_init(&host->sessions[i].tcp_write_lock, NULL);
    }
    snprintf(host->pin, sizeof(host->pin), "%s", pin ? pin : "");
    host->on_ctrl = on_ctrl;
    host->on_session = on_session;
    host->user_ctx = user_ctx;

    pthread_create(&host->accept_thread, NULL, nw_host_accept_loop, host);
    pthread_create(&host->udp_thread, NULL, nw_host_udp_loop, host);
    return host;
}

void nw_host_set_pin(nw_host_t *host, const char *pin) {
    if (!host) return;
    pthread_mutex_lock(&host->lock);
    snprintf(host->pin, sizeof(host->pin), "%s", pin ? pin : "");
    pthread_mutex_unlock(&host->lock);
}

uint16_t nw_host_port(const nw_host_t *host) {
    return host ? host->port : 0;
}

bool nw_host_send_ctrl(
    nw_host_t *host,
    uint32_t session_id,
    uint8_t msg_type,
    const uint8_t *payload,
    uint32_t payload_len
) {
    if (!host) return false;
    bool sent = false;
    pthread_mutex_lock(&host->lock);
    for (int i = 0; i < NW_MAX_SESSIONS; i++) {
        nw_host_session_t *s = &host->sessions[i];
        if (!s->in_use || s->tcp_fd < 0) continue;
        if (session_id != 0 && s->session_id != session_id) continue;
        if (nw_send_ctrl_frame(s->tcp_fd, &s->tcp_write_lock, msg_type, payload, payload_len)) {
            sent = true;
        }
    }
    pthread_mutex_unlock(&host->lock);
    return sent;
}

int nw_host_send_video(
    nw_host_t *host,
    uint32_t session_id,
    uint32_t window_id,
    uint8_t codec,
    uint8_t flags,
    uint16_t logical_width,
    uint16_t logical_height,
    const uint8_t *data,
    uint32_t data_len
) {
    if (!host || !data || data_len == 0 || data_len > NW_MAX_FRAME_BYTES) return -1;

    /* Snapshot matching UDP destinations */
    struct {
        uint32_t sid;
        struct sockaddr_storage addr;
        socklen_t len;
    } targets[NW_MAX_SESSIONS];
    int target_count = 0;

    pthread_mutex_lock(&host->lock);
    for (int i = 0; i < NW_MAX_SESSIONS; i++) {
        nw_host_session_t *s = &host->sessions[i];
        if (!s->in_use || !s->udp_bound) continue;
        if (session_id != 0 && s->session_id != session_id) continue;
        targets[target_count].sid = s->session_id;
        memcpy(&targets[target_count].addr, &s->udp_addr, s->udp_addr_len);
        targets[target_count].len = s->udp_addr_len;
        target_count++;
    }
    pthread_mutex_unlock(&host->lock);

    if (target_count == 0) return 0;

    uint32_t fseq = atomic_fetch_add(&host->next_frame_seq, 1);
    uint16_t frag_count = (uint16_t)((data_len + NW_MAX_FRAG_PAYLOAD - 1) / NW_MAX_FRAG_PAYLOAD);
    uint8_t pkt[sizeof(nw_udp_video_hdr_t) + NW_MAX_FRAG_PAYLOAD];
    nw_udp_video_hdr_t *hdr = (nw_udp_video_hdr_t *)pkt;

    hdr->magic = NW_MAGIC;
    hdr->pkt_type = NW_UDP_VIDEO_FRAG;
    hdr->codec = codec;
    hdr->flags = flags;
    hdr->window_id = htonl(window_id);
    hdr->frame_seq = htonl(fseq);
    hdr->frag_count = htons(frag_count);
    hdr->width = htons(logical_width);
    hdr->height = htons(logical_height);

    for (uint16_t idx = 0; idx < frag_count; idx++) {
        uint32_t off = (uint32_t)idx * NW_MAX_FRAG_PAYLOAD;
        uint16_t chunk = (uint16_t)((data_len - off > NW_MAX_FRAG_PAYLOAD) ? NW_MAX_FRAG_PAYLOAD : (data_len - off));
        hdr->frag_idx = htons(idx);
        hdr->payload_len = htons(chunk);
        hdr->session_id = 0;
        memcpy(pkt + sizeof(nw_udp_video_hdr_t), data + off, chunk);
        uint16_t total_len = (uint16_t)(sizeof(nw_udp_video_hdr_t) + chunk);

        /* Store in NACK retransmission ring */
        pthread_mutex_lock(&host->tx_lock);
        nw_tx_ring_slot_t *slot = &host->tx_ring[host->tx_ring_cursor & (NW_TX_RING_SIZE - 1)];
        host->tx_ring_cursor++;
        slot->window_id = window_id;
        slot->frame_seq = fseq;
        slot->frag_idx = idx;
        slot->pkt_len = total_len;
        memcpy(slot->pkt, pkt, total_len);
        pthread_mutex_unlock(&host->tx_lock);

        for (int t = 0; t < target_count; t++) {
            hdr->session_id = htonl(targets[t].sid);
            sendto(host->udp_fd, pkt, total_len, 0, (struct sockaddr *)&targets[t].addr, targets[t].len);
        }
    }
    return (int)frag_count;
}

void nw_host_destroy(nw_host_t *host) {
    if (!host) return;
    atomic_store(&host->running, false);

    if (host->tcp_listen_fd >= 0) {
        shutdown(host->tcp_listen_fd, SHUT_RDWR);
    }

    /* Only shutdown() session sockets here; each detached session thread closes its own tcp_fd in cleanup */
    pthread_mutex_lock(&host->lock);
    for (int i = 0; i < NW_MAX_SESSIONS; i++) {
        if (host->sessions[i].in_use && host->sessions[i].tcp_fd >= 0) {
            shutdown(host->sessions[i].tcp_fd, SHUT_RDWR);
        }
    }
    pthread_mutex_unlock(&host->lock);

    pthread_join(host->accept_thread, NULL);
    pthread_join(host->udp_thread, NULL);

    if (host->tcp_listen_fd >= 0) {
        close(host->tcp_listen_fd);
        host->tcp_listen_fd = -1;
    }
    if (host->udp_fd >= 0) {
        close(host->udp_fd);
        host->udp_fd = -1;
    }

    /* Wait for detached session threads to finish closing their sockets */
    for (int spin = 0; spin < 100; spin++) {
        bool any_open = false;
        pthread_mutex_lock(&host->lock);
        for (int i = 0; i < NW_MAX_SESSIONS; i++) {
            if (host->sessions[i].in_use) any_open = true;
        }
        pthread_mutex_unlock(&host->lock);
        if (!any_open) break;
        usleep(4000);
    }

    for (int i = 0; i < NW_MAX_SESSIONS; i++) {
        pthread_mutex_destroy(&host->sessions[i].tcp_write_lock);
    }
    pthread_mutex_destroy(&host->lock);
    pthread_mutex_destroy(&host->tx_lock);
    free(host->tx_ring);
    free(host);
}

/* ---------------- Client Implementation ---------------- */

typedef struct {
    bool     active;
    uint32_t window_id;
    uint32_t frame_seq;
    uint8_t  codec;
    uint8_t  flags;
    uint16_t width;
    uint16_t height;
    uint16_t frag_count;
    uint16_t received_count;
    uint32_t total_len;
    uint64_t first_seen_us;
    uint64_t last_nack_us;
    uint8_t  nack_rounds;
    uint8_t  bitmap[NW_MAX_FRAGS_PER_FRAME / 8];
    uint8_t *buf;
} nw_rx_slot_t;

struct nw_client {
    int                     tcp_fd;
    int                     udp_fd;
    uint32_t                session_id;
    uint8_t                 udp_token[NW_UDP_TOKEN_LEN];
    struct sockaddr_storage server_udp_addr;
    socklen_t               server_udp_len;

    atomic_bool             running;
    atomic_uint             rtt_us;
    pthread_mutex_t         tcp_write_lock;
    pthread_t               tcp_thread;
    pthread_t               udp_thread;

    nw_rx_slot_t            rx_slots[NW_RX_SLOTS];

    nw_client_ctrl_cb       on_ctrl;
    nw_client_video_cb      on_video;
    nw_client_state_cb      on_state;
    void                   *user_ctx;
};

static void nw_client_send_udp_bind(nw_client_t *c) {
    nw_udp_bind_pkt_t bp;
    memset(&bp, 0, sizeof(bp));
    bp.magic = NW_MAGIC;
    bp.pkt_type = NW_UDP_BIND;
    bp.session_id = htonl(c->session_id);
    memcpy(bp.udp_token, c->udp_token, NW_UDP_TOKEN_LEN);
    sendto(c->udp_fd, &bp, sizeof(bp), 0, (struct sockaddr *)&c->server_udp_addr, c->server_udp_len);
}

static void nw_client_send_udp_ping(nw_client_t *c) {
    nw_udp_ping_pkt_t pp;
    memset(&pp, 0, sizeof(pp));
    pp.magic = NW_MAGIC;
    pp.pkt_type = NW_UDP_PING;
    pp.session_id = htonl(c->session_id);
    pp.timestamp_us = nw_now_us();
    memcpy(pp.udp_token, c->udp_token, NW_UDP_TOKEN_LEN);
    sendto(c->udp_fd, &pp, sizeof(pp), 0, (struct sockaddr *)&c->server_udp_addr, c->server_udp_len);
}

static void nw_client_check_nacks(nw_client_t *c, uint64_t now_us) {
    for (int i = 0; i < NW_RX_SLOTS; i++) {
        nw_rx_slot_t *s = &c->rx_slots[i];
        if (!s->active) continue;
        if (now_us - s->first_seen_us > 120000ULL) {
            /* Expire stale incomplete frame > 120ms */
            s->active = false;
            continue;
        }
        if (s->nack_rounds >= 3) continue;
        if (now_us - s->first_seen_us < 4000ULL) continue;
        if (s->last_nack_us != 0 && now_us - s->last_nack_us < 10000ULL) continue;

        nw_udp_nack_pkt_t nack;
        memset(&nack, 0, sizeof(nack));
        nack.magic = NW_MAGIC;
        nack.pkt_type = NW_UDP_NACK;
        nack.session_id = htonl(c->session_id);
        nack.window_id = htonl(s->window_id);
        nack.frame_seq = htonl(s->frame_seq);

        uint8_t miss = 0;
        for (uint16_t idx = 0; idx < s->frag_count && miss < 24; idx++) {
            if ((s->bitmap[idx >> 3] & (1U << (idx & 7))) == 0) {
                nack.missing_idxs[miss++] = htons(idx);
            }
        }
        if (miss > 0) {
            nack.missing_count = miss;
            size_t pkt_len = offsetof(nw_udp_nack_pkt_t, missing_idxs) + (size_t)miss * sizeof(uint16_t);
            sendto(c->udp_fd, &nack, pkt_len, 0, (struct sockaddr *)&c->server_udp_addr, c->server_udp_len);
            s->last_nack_us = now_us;
            s->nack_rounds++;
        }
    }
}

static void *nw_client_udp_loop(void *arg) {
    nw_client_t *c = (nw_client_t *)arg;
    uint8_t pkt[1500];
    uint64_t last_ping_us = 0;

    nw_client_send_udp_bind(c);
    nw_client_send_udp_ping(c);
    last_ping_us = nw_now_us();
    int fast_bind_bursts = 6;

    while (atomic_load(&c->running)) {
        struct pollfd pfd = { .fd = c->udp_fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, 6);
        uint64_t now = nw_now_us();

        uint64_t ping_interval = (fast_bind_bursts > 0 && atomic_load(&c->rtt_us) == 0) ? 40000ULL : 1000000ULL;
        if (now - last_ping_us >= ping_interval) {
            nw_client_send_udp_ping(c);
            if (fast_bind_bursts > 0) fast_bind_bursts--;
            last_ping_us = now;
        }

        if (pr <= 0) {
            nw_client_check_nacks(c, now);
            continue;
        }

        /* Drain all queued UDP packets without extra poll syscalls */
        for (;;) {
            ssize_t n = recv(c->udp_fd, pkt, sizeof(pkt), MSG_DONTWAIT);
            if (n < 8) break;
            if (pkt[0] != NW_MAGIC) continue;

            uint8_t ptype = pkt[1];
            if (ptype == NW_UDP_PONG && (size_t)n >= sizeof(nw_udp_ping_pkt_t)) {
                nw_udp_ping_pkt_t pong;
                memcpy(&pong, pkt, sizeof(pong));
                uint64_t rtt = nw_now_us() - pong.timestamp_us;
                uint32_t prev = atomic_load(&c->rtt_us);
                uint32_t smoothed = (prev == 0) ? (uint32_t)rtt : (uint32_t)((prev * 3ULL + rtt) / 4ULL);
                atomic_store(&c->rtt_us, smoothed);
                continue;
            }

            if (ptype != NW_UDP_VIDEO_FRAG || (size_t)n < sizeof(nw_udp_video_hdr_t)) continue;
            const nw_udp_video_hdr_t *vh = (const nw_udp_video_hdr_t *)pkt;
            uint32_t win_id = ntohl(vh->window_id);
            uint32_t fseq = ntohl(vh->frame_seq);
            uint16_t fidx = ntohs(vh->frag_idx);
            uint16_t fcnt = ntohs(vh->frag_count);
            uint16_t plen = ntohs(vh->payload_len);
            uint16_t lw = ntohs(vh->width);
            uint16_t lh = ntohs(vh->height);

            if (fcnt == 0 || fcnt > NW_MAX_FRAGS_PER_FRAME || fidx >= fcnt || plen > NW_MAX_FRAG_PAYLOAD) continue;
            if (sizeof(nw_udp_video_hdr_t) + plen > (size_t)n) continue;

            const uint8_t *payload = pkt + sizeof(nw_udp_video_hdr_t);

            /* Fast path: single-fragment frame needs zero reassembly buffering! */
            if (fcnt == 1) {
                if (c->on_video) {
                    c->on_video(c->user_ctx, win_id, fseq, vh->codec, vh->flags, lw, lh, payload, plen);
                }
                continue;
            }

            /* Locate or allocate reassembly slot */
            int slot_idx = -1;
            int oldest_idx = 0;
            uint64_t oldest_ts = UINT64_MAX;
            for (int i = 0; i < NW_RX_SLOTS; i++) {
                if (c->rx_slots[i].active && c->rx_slots[i].window_id == win_id && c->rx_slots[i].frame_seq == fseq) {
                    slot_idx = i;
                    break;
                }
                if (!c->rx_slots[i].active) {
                    oldest_idx = i;
                    oldest_ts = 0;
                } else if (c->rx_slots[i].first_seen_us < oldest_ts) {
                    oldest_ts = c->rx_slots[i].first_seen_us;
                    oldest_idx = i;
                }
            }

            if (slot_idx < 0) {
                slot_idx = oldest_idx;
                nw_rx_slot_t *s = &c->rx_slots[slot_idx];
                if (!s->buf) {
                    s->buf = (uint8_t *)malloc(NW_MAX_FRAME_BYTES);
                    if (!s->buf) continue;
                }
                s->active = true;
                s->window_id = win_id;
                s->frame_seq = fseq;
                s->codec = vh->codec;
                s->flags = vh->flags;
                s->width = lw;
                s->height = lh;
                s->frag_count = fcnt;
                s->received_count = 0;
                s->total_len = 0;
                s->first_seen_us = nw_now_us();
                s->last_nack_us = 0;
                s->nack_rounds = 0;
                memset(s->bitmap, 0, sizeof(s->bitmap));
            }

            nw_rx_slot_t *s = &c->rx_slots[slot_idx];
            if (s->frag_count != fcnt) continue;
            uint8_t mask = (uint8_t)(1U << (fidx & 7));
            if ((s->bitmap[fidx >> 3] & mask) != 0) continue; /* duplicate */

            s->bitmap[fidx >> 3] |= mask;
            uint32_t off = (uint32_t)fidx * NW_MAX_FRAG_PAYLOAD;
            memcpy(s->buf + off, payload, plen);
            if (off + plen > s->total_len) {
                s->total_len = off + plen;
            }
            s->received_count++;

            if (s->received_count == s->frag_count) {
                uint32_t full_len = s->total_len;
                s->active = false;
                if (c->on_video) {
                    c->on_video(c->user_ctx, win_id, fseq, s->codec, s->flags, s->width, s->height, s->buf, full_len);
                }
            }
        }

        nw_client_check_nacks(c, nw_now_us());
    }
    return NULL;
}

static void *nw_client_tcp_loop(void *arg) {
    nw_client_t *c = (nw_client_t *)arg;
    uint8_t hdr[4];
    uint8_t *payload = NULL;
    uint32_t payload_cap = 0;

    while (atomic_load(&c->running)) {
        if (!nw_read_exact(c->tcp_fd, hdr, 4)) break;
        uint8_t mtype = hdr[0];
        uint32_t mlen = ((uint32_t)hdr[1] << 16) | ((uint32_t)hdr[2] << 8) | (uint32_t)hdr[3];
        if (mlen > NW_MAX_CTRL_PAYLOAD) break;
        if (mlen > payload_cap) {
            uint8_t *nb = (uint8_t *)realloc(payload, mlen);
            if (!nb) break;
            payload = nb;
            payload_cap = mlen;
        }
        if (mlen > 0 && !nw_read_exact(c->tcp_fd, payload, mlen)) break;
        if (c->on_ctrl) {
            c->on_ctrl(c->user_ctx, mtype, payload, mlen);
        }
    }
    free(payload);

    bool was_running = atomic_exchange(&c->running, false);
    if (was_running && c->on_state) {
        c->on_state(c->user_ctx, false, "Disconnected from host");
    }
    return NULL;
}

static int nw_connect_with_timeout(const struct addrinfo *ai, int timeout_ms) {
    int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (fd < 0) return -1;
    nw_set_nosigpipe(fd);

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
    if (rc != 0 && errno != EINPROGRESS) {
        close(fd);
        return -1;
    }
    if (rc != 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        if (poll(&pfd, 1, timeout_ms) <= 0) {
            close(fd);
            return -1;
        }
        int err = 0;
        socklen_t elen = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0 || err != 0) {
            close(fd);
            return -1;
        }
    }

    fcntl(fd, F_SETFL, flags);
    nw_set_tcp_nodelay(fd);
    return fd;
}

nw_client_t *nw_client_connect(
    const char *host_addr,
    uint16_t port,
    const char *pin,
    nw_client_ctrl_cb on_ctrl,
    nw_client_video_cb on_video,
    nw_client_state_cb on_state,
    void *user_ctx,
    char *err_buf,
    size_t err_buf_len
) {
    if (!host_addr || host_addr[0] == '\0') {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Empty host address");
        return NULL;
    }

    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", (unsigned)port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    if (getaddrinfo(host_addr, port_str, &hints, &res) != 0 || !res) {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Cannot resolve host: %s", host_addr);
        return NULL;
    }

    int tcp_fd = -1;
    struct sockaddr_storage connected_addr;
    socklen_t connected_len = 0;
    int connected_family = AF_INET;

    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        tcp_fd = nw_connect_with_timeout(ai, 3500);
        if (tcp_fd >= 0) {
            memcpy(&connected_addr, ai->ai_addr, ai->ai_addrlen);
            connected_len = ai->ai_addrlen;
            connected_family = ai->ai_family;
            break;
        }
    }
    freeaddrinfo(res);

    if (tcp_fd < 0) {
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Connection refused or timed out (%s:%u)", host_addr, port);
        return NULL;
    }

    struct timeval tv = { .tv_sec = 4, .tv_usec = 0 };
    setsockopt(tcp_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    uint8_t hdr[4];
    uint8_t challenge[NW_CHALLENGE_LEN];
    if (!nw_read_exact(tcp_fd, hdr, 4) || hdr[0] != NW_MSG_HELLO_CHALLENGE || hdr[3] != NW_CHALLENGE_LEN ||
        !nw_read_exact(tcp_fd, challenge, NW_CHALLENGE_LEN)) {
        close(tcp_fd);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Handshake failed");
        return NULL;
    }

    uint8_t mac[NW_HMAC_LEN];
    nw_compute_hmac(pin ? pin : "", challenge, mac);
    if (!nw_send_ctrl_frame(tcp_fd, NULL, NW_MSG_AUTH_RESPONSE, mac, NW_HMAC_LEN) ||
        !nw_read_exact(tcp_fd, hdr, 4)) {
        close(tcp_fd);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Authentication I/O error");
        return NULL;
    }

    if (hdr[0] == NW_MSG_AUTH_FAIL) {
        close(tcp_fd);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Invalid PIN");
        return NULL;
    }
    if (hdr[0] != NW_MSG_AUTH_OK || hdr[3] != 12) {
        close(tcp_fd);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Unexpected auth response");
        return NULL;
    }

    uint8_t auth_ok[12];
    if (!nw_read_exact(tcp_fd, auth_ok, sizeof(auth_ok))) {
        close(tcp_fd);
        return NULL;
    }

    struct timeval tv_zero = { .tv_sec = 0, .tv_usec = 0 };
    setsockopt(tcp_fd, SOL_SOCKET, SO_RCVTIMEO, &tv_zero, sizeof(tv_zero));

    int udp_fd = socket(connected_family, SOCK_DGRAM, 0);
    if (udp_fd < 0) {
        close(tcp_fd);
        if (err_buf && err_buf_len > 0) snprintf(err_buf, err_buf_len, "Failed to open UDP socket");
        return NULL;
    }
    nw_set_nosigpipe(udp_fd);
    nw_tune_udp_buffers(udp_fd);

    nw_client_t *c = (nw_client_t *)calloc(1, sizeof(nw_client_t));
    if (!c) {
        close(tcp_fd);
        close(udp_fd);
        return NULL;
    }

    uint32_t sid_be = 0;
    memcpy(&sid_be, auth_ok, 4);
    c->tcp_fd = tcp_fd;
    c->udp_fd = udp_fd;
    c->session_id = ntohl(sid_be);
    memcpy(c->udp_token, auth_ok + 4, NW_UDP_TOKEN_LEN);
    memcpy(&c->server_udp_addr, &connected_addr, connected_len);
    c->server_udp_len = connected_len;
    atomic_init(&c->running, true);
    atomic_init(&c->rtt_us, 0);
    pthread_mutex_init(&c->tcp_write_lock, NULL);
    c->on_ctrl = on_ctrl;
    c->on_video = on_video;
    c->on_state = on_state;
    c->user_ctx = user_ctx;

    if (on_state) {
        on_state(user_ctx, true, "Connected");
    }

    pthread_create(&c->udp_thread, NULL, nw_client_udp_loop, c);
    pthread_create(&c->tcp_thread, NULL, nw_client_tcp_loop, c);
    return c;
}

bool nw_client_send_ctrl(
    nw_client_t *client,
    uint8_t msg_type,
    const uint8_t *payload,
    uint32_t payload_len
) {
    if (!client || !atomic_load(&client->running)) return false;
    return nw_send_ctrl_frame(client->tcp_fd, &client->tcp_write_lock, msg_type, payload, payload_len);
}

uint32_t nw_client_rtt_us(const nw_client_t *client) {
    return client ? atomic_load(&client->rtt_us) : 0;
}

void nw_client_destroy(nw_client_t *client) {
    if (!client) return;
    atomic_store(&client->running, false);

    if (client->tcp_fd >= 0) {
        shutdown(client->tcp_fd, SHUT_RDWR);
    }

    /* Join threads BEFORE closing socket FDs to prevent FD reuse races */
    pthread_join(client->udp_thread, NULL);
    pthread_join(client->tcp_thread, NULL);

    if (client->udp_fd >= 0) {
        close(client->udp_fd);
        client->udp_fd = -1;
    }
    if (client->tcp_fd >= 0) {
        close(client->tcp_fd);
        client->tcp_fd = -1;
    }
    for (int i = 0; i < NW_RX_SLOTS; i++) {
        free(client->rx_slots[i].buf);
    }
    pthread_mutex_destroy(&client->tcp_write_lock);
    free(client);
}

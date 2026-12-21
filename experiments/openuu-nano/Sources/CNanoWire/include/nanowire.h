#ifndef NANOWIRE_H
#define NANOWIRE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NW_DEFAULT_PORT         19844
#define NW_MAX_FRAG_PAYLOAD     1140
#define NW_MAX_FRAGS_PER_FRAME  512
#define NW_MAX_FRAME_BYTES      (NW_MAX_FRAG_PAYLOAD * NW_MAX_FRAGS_PER_FRAME)
#define NW_MAX_CTRL_PAYLOAD     (256 * 1024)

/* Video codecs */
#define NW_CODEC_H264           1
#define NW_CODEC_HEVC           2

/* Video frame flags */
#define NW_FRAME_FLAG_KEYFRAME  0x01

/* TCP Control message types (application-level framing: [1B type][3B len BE][payload]) */
typedef enum {
    NW_MSG_HELLO_CHALLENGE  = 0x01,
    NW_MSG_AUTH_RESPONSE    = 0x02,
    NW_MSG_AUTH_OK          = 0x03,
    NW_MSG_AUTH_FAIL        = 0x04,

    NW_MSG_LIST_WINDOWS     = 0x10,
    NW_MSG_WINDOW_LIST      = 0x11,
    NW_MSG_SUBSCRIBE_WIN    = 0x12,
    NW_MSG_UNSUBSCRIBE_WIN  = 0x13,
    NW_MSG_REQ_KEYFRAME     = 0x14,
    NW_MSG_WIN_CLOSED       = 0x15,
    NW_MSG_WIN_TOPOLOGY     = 0x16,

    NW_MSG_INPUT_MOUSE      = 0x20,
    NW_MSG_INPUT_KEY        = 0x21,
    NW_MSG_CLIPBOARD_UTF8   = 0x22
} nw_msg_type_t;

/* Mouse event kinds */
typedef enum {
    NW_MOUSE_MOVE           = 1,
    NW_MOUSE_DOWN           = 2,
    NW_MOUSE_UP             = 3,
    NW_MOUSE_DRAG           = 4,
    NW_MOUSE_SCROLL         = 5
} nw_mouse_kind_t;

/* Keyboard event kinds */
typedef enum {
    NW_KEY_DOWN             = 1,
    NW_KEY_UP               = 2,
    NW_KEY_FLAGS            = 3
} nw_key_kind_t;

/* Wire payload structs (little-endian / explicit network encoding helpers in Swift/C) */
typedef struct __attribute__((packed)) {
    uint32_t window_id;
    uint16_t max_fps;
    uint16_t max_kbps;
    uint8_t  prefer_hevc;
    uint8_t  reserved[3];
} nw_subscribe_req_t;

typedef struct __attribute__((packed)) {
    uint32_t window_id;
    uint8_t  kind;          /* nw_mouse_kind_t */
    uint8_t  button;        /* 0=left, 1=right, 2=other */
    uint8_t  click_count;
    uint8_t  reserved;
    uint16_t norm_x;        /* 0..65535 across window width */
    uint16_t norm_y;        /* 0..65535 across window height */
    int16_t  scroll_dx;     /* pixel delta * 4 */
    int16_t  scroll_dy;     /* pixel delta * 4 */
    uint32_t modifiers;     /* macOS CGEventFlags subset */
} nw_mouse_msg_t;

typedef struct __attribute__((packed)) {
    uint32_t window_id;
    uint8_t  kind;          /* nw_key_kind_t */
    uint8_t  utf8_len;      /* trailing UTF-8 bytes (0..32) */
    uint16_t keycode;       /* macOS virtual keycode */
    uint32_t modifiers;
    uint8_t  utf8[32];
} nw_key_msg_t;

/* Local IP discovery result */
typedef struct {
    char     ifname[16];
    char     ip[64];
    bool     is_tailscale;
    bool     is_ipv6;
} nw_local_ip_t;

/* Enumerate physical LAN (en*) and Tailscale (100.64.0.0/10, utun*) addresses, filtering out VM/bridge interfaces. */
int nw_list_local_ips(nw_local_ip_t *out_ips, int max_ips);

/* Discovered peer on LAN or Tailscale running OpenUU Nano */
typedef struct {
    char     hostname[64];
    char     ip[64];
    uint16_t port;
    bool     is_tailscale;
    bool     is_loopback;
} nw_discovered_peer_t;

/* Broadcasts UDP discovery probes across physical LAN subnets (+ loopback and optional extra target IPs)
 * and collects responding OpenUU Nano hosts within timeout_ms (e.g. 160 ms). Returns count found. */
int nw_discover_peers(
    uint16_t port,
    const char **extra_ips,
    int extra_ip_count,
    int timeout_ms,
    nw_discovered_peer_t *out_peers,
    int max_peers
);

/* ---------------- Host API ---------------- */
typedef struct nw_host nw_host_t;

typedef void (*nw_host_ctrl_cb)(
    void *user_ctx,
    uint32_t session_id,
    uint8_t msg_type,
    const uint8_t *payload,
    uint32_t payload_len
);

typedef void (*nw_host_session_cb)(
    void *user_ctx,
    uint32_t session_id,
    bool connected,
    const char *peer_addr
);

nw_host_t *nw_host_create(
    uint16_t port,
    const char *pin,
    nw_host_ctrl_cb on_ctrl,
    nw_host_session_cb on_session,
    void *user_ctx
);

void nw_host_set_pin(nw_host_t *host, const char *pin);
uint16_t nw_host_port(const nw_host_t *host);

bool nw_host_send_ctrl(
    nw_host_t *host,
    uint32_t session_id,
    uint8_t msg_type,
    const uint8_t *payload,
    uint32_t payload_len
);

/* Fragment and transmit an encoded H.264/HEVC frame over UDP to a specific session (or 0 for all bound sessions). */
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
);

void nw_host_destroy(nw_host_t *host);

/* ---------------- Client API ---------------- */
typedef struct nw_client nw_client_t;

typedef void (*nw_client_ctrl_cb)(
    void *user_ctx,
    uint8_t msg_type,
    const uint8_t *payload,
    uint32_t payload_len
);

typedef void (*nw_client_video_cb)(
    void *user_ctx,
    uint32_t window_id,
    uint32_t frame_seq,
    uint8_t codec,
    uint8_t flags,
    uint16_t logical_width,
    uint16_t logical_height,
    const uint8_t *data,
    uint32_t data_len
);

typedef void (*nw_client_state_cb)(
    void *user_ctx,
    bool connected,
    const char *reason
);

/* Synchronously connects TCP + authenticates PIN, then spawns low-latency TCP+UDP receive threads.
 * On failure returns NULL and writes a short message into err_buf. */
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
);

bool nw_client_send_ctrl(
    nw_client_t *client,
    uint8_t msg_type,
    const uint8_t *payload,
    uint32_t payload_len
);

/* Latest smoothed UDP round-trip time in microseconds (0 if not measured yet). */
uint32_t nw_client_rtt_us(const nw_client_t *client);

void nw_client_destroy(nw_client_t *client);

#ifdef __cplusplus
}
#endif

#endif /* NANOWIRE_H */

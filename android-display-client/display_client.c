/*
 * Android Display Client for crosvm
 *
 * Implements the C FFI functions expected by gpu_display_android.rs.
 * Communicates with CrosvmDisplay Android app over abstract Unix domain socket.
 * Uses shared memory (ashmem fd received via SCM_RIGHTS) for framebuffer data.
 * Includes an input thread that receives key/touch events from the app.
 */

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>

#ifdef ANDROID
#include <android/log.h>
#define LOG_TAG "crosvm-display-client"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#else
#define LOGI(...) fprintf(stderr, __VA_ARGS__)
#define LOGE(...) fprintf(stderr, __VA_ARGS__)
#endif

/* ---- IPC Protocol ---- */

/* Message types: client -> app */
#define MSG_CREATE_SURFACE   0x01
#define MSG_POST_BUFFER      0x03
#define MSG_SET_POSITION     0x04
#define MSG_DESTROY_SURFACE  0x05

/* Message types: app -> client */
#define MSG_SURFACE_CREATED  0x02
#define MSG_KEY_EVENT        0x81
#define MSG_TOUCH_EVENT      0x82
#define MSG_MOUSE_EVENT      0x83

struct msg_header {
    uint32_t type;
    uint32_t payload_len;
};

struct msg_create_surface {
    uint32_t width;
    uint32_t height;
    uint32_t for_cursor;
};

struct msg_surface_created {
    uint32_t surface_id;
    uint32_t stride;
};

struct msg_post_buffer {
    uint32_t surface_id;
    uint32_t buffer_index;
};

struct msg_set_position {
    uint32_t x;
    uint32_t y;
};

struct msg_destroy_surface {
    uint32_t surface_id;
};

struct msg_key_event {
    uint32_t linux_keycode;
    uint32_t is_down;
};

struct msg_touch_event {
    uint32_t action;  /* 0=down, 1=up, 2=move */
    int32_t x;
    int32_t y;
    uint32_t slot;
};

struct msg_mouse_event {
    uint32_t type;   /* EV_KEY or EV_REL */
    uint32_t code;   /* BTN_LEFT, REL_X, etc. */
    int32_t value;
};

/* ---- virtio_input_event (must match crosvm's layout) ---- */

struct virtio_input_event {
    uint16_t type;
    uint16_t code;
    int32_t value;
};

/* Linux input event types/codes */
#define EV_SYN 0x00
#define EV_KEY 0x01
#define EV_REL 0x02
#define EV_ABS 0x03
#define SYN_REPORT 0x00
#define ABS_MT_SLOT       0x2f
#define ABS_MT_TRACKING_ID 0x39
#define ABS_MT_POSITION_X  0x35
#define ABS_MT_POSITION_Y  0x36
#define BTN_TOUCH 0x14a
#define BTN_RIGHT 0x111
#define BTN_MIDDLE 0x112

/* ---- Opaque types matching Rust FFI ---- */

typedef void (*ErrorCallback)(const char *message);

struct AndroidDisplayContext {
    int socket_fd;        /* display commands socket */
    int input_socket_fd;  /* dedicated input events socket */
    char service_name[64];
    ErrorCallback error_cb;
    pthread_t input_thread;
    atomic_bool input_thread_running;
    int keyboard_fd;
    int touchscreen_fd;
    int mouse_fd;
};

/* ANativeWindow_Buffer: matches NDK's native_window.h layout */
struct ANativeWindow_Buffer {
    int32_t width;
    int32_t height;
    int32_t stride;   /* pixels, not bytes */
    int32_t format;
    uint8_t *bits;
    uint32_t reserved[6];
};

struct AndroidDisplaySurface {
    int shm_fd;
    void *shm_ptr;
    size_t shm_size;
    uint32_t width;
    uint32_t height;
    uint32_t stride;   /* pixels */
    uint32_t surface_id;
    uint8_t cur_buf;   /* 0 or 1 for double buffering */
    bool for_cursor;   /* remember for reconnect */
};

struct AHardwareBufferInfo {
    size_t num_fds;
    const int *fds_ptr;
    size_t metadata_len;
    const uint8_t *metadata_ptr;
};

/* ---- Socket helpers ---- */

static int send_msg(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, p + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        sent += n;
    }
    return 0;
}

static int recv_exact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, p + got, len - got);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        got += n;
    }
    return 0;
}

/* Receive a message header + payload, optionally with an ancillary fd */
static int recv_msg_with_fd(int fd, struct msg_header *hdr, void *payload,
                            size_t max_payload, int *out_fd) {
    /* First receive the header */
    if (recv_exact(fd, hdr, sizeof(*hdr)) < 0)
        return -1;

    if (hdr->payload_len > max_payload)
        return -1;

    if (hdr->payload_len == 0 && out_fd == NULL)
        return 0;

    /* Receive payload with possible ancillary data */
    struct iovec iov = {
        .iov_base = payload,
        .iov_len = hdr->payload_len,
    };

    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } cmsg_buf;

    struct msghdr msg = {
        .msg_iov = &iov,
        .msg_iovlen = 1,
        .msg_control = out_fd ? cmsg_buf.buf : NULL,
        .msg_controllen = out_fd ? sizeof(cmsg_buf.buf) : 0,
    };

    ssize_t n = recvmsg(fd, &msg, 0);
    if (n < 0) return -1;
    if ((size_t)n < hdr->payload_len) return -1;

    if (out_fd) {
        *out_fd = -1;
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        if (cmsg && cmsg->cmsg_level == SOL_SOCKET &&
            cmsg->cmsg_type == SCM_RIGHTS) {
            memcpy(out_fd, CMSG_DATA(cmsg), sizeof(int));
        }
    }

    return 0;
}

/* Send a message header + payload */
static int send_header_and_payload(int fd, uint32_t type,
                                   const void *payload, uint32_t payload_len) {
    struct msg_header hdr = { .type = type, .payload_len = payload_len };
    if (send_msg(fd, &hdr, sizeof(hdr)) < 0) return -1;
    if (payload_len > 0) {
        if (send_msg(fd, payload, payload_len) < 0) return -1;
    }
    return 0;
}

/* ---- Input thread ---- */

static void write_events_to_fd(int fd, const struct virtio_input_event *events,
                                size_t count) {
    for (size_t i = 0; i < count; i++) {
        write(fd, &events[i], sizeof(events[i]));
    }
    /* SYN_REPORT */
    struct virtio_input_event syn = { .type = EV_SYN, .code = SYN_REPORT, .value = 0 };
    write(fd, &syn, sizeof(syn));
}

#define MAX_TOUCH_SLOTS 10
#define TOUCH_ACTION_DOWN   0
#define TOUCH_ACTION_UP     1
#define TOUCH_ACTION_MOVE   2
#define TOUCH_ACTION_CANCEL 3

static void *input_thread_func(void *arg) {
    struct AndroidDisplayContext *ctx = (struct AndroidDisplayContext *)arg;
    int32_t next_tracking_id = 0;
    int32_t slot_tracking_id[MAX_TOUCH_SLOTS];
    int active_touches = 0;
    int ifd = ctx->input_socket_fd;

    for (int i = 0; i < MAX_TOUCH_SLOTS; i++)
        slot_tracking_id[i] = -1;

    LOGI("Input thread started (input_socket_fd=%d)\n", ifd);

    while (atomic_load(&ctx->input_thread_running)) {
        struct msg_header hdr;
        union {
            struct msg_key_event key;
            struct msg_touch_event touch;
            struct msg_mouse_event mouse;
        } payload;

        if (recv_exact(ifd, &hdr, sizeof(hdr)) < 0) {
            LOGE("Input thread: recv header failed\n");
            break;
        }

        if (hdr.payload_len > sizeof(payload)) {
            /* Skip unknown large messages */
            char skip[256];
            size_t remaining = hdr.payload_len;
            while (remaining > 0) {
                size_t chunk = remaining < sizeof(skip) ? remaining : sizeof(skip);
                if (recv_exact(ifd, skip, chunk) < 0) goto out;
                remaining -= chunk;
            }
            continue;
        }

        if (hdr.payload_len > 0) {
            if (recv_exact(ifd, &payload, hdr.payload_len) < 0) {
                LOGE("Input thread: recv payload failed\n");
                break;
            }
        }

        switch (hdr.type) {
        case MSG_KEY_EVENT: {
            struct virtio_input_event ev = {
                .type = EV_KEY,
                .code = (uint16_t)payload.key.linux_keycode,
                .value = payload.key.is_down ? 1 : 0,
            };
            write_events_to_fd(ctx->keyboard_fd, &ev, 1);
            break;
        }
        case MSG_TOUCH_EVENT: {
            uint32_t slot = payload.touch.slot;
            if (slot >= MAX_TOUCH_SLOTS) break;

            struct virtio_input_event events[8];
            int n = 0;

            events[n++] = (struct virtio_input_event){
                .type = EV_ABS, .code = ABS_MT_SLOT, .value = (int32_t)slot
            };

            if (payload.touch.action == TOUCH_ACTION_DOWN) {
                int32_t tid = next_tracking_id++;
                slot_tracking_id[slot] = tid;
                active_touches++;
                events[n++] = (struct virtio_input_event){
                    .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = tid
                };
                events[n++] = (struct virtio_input_event){
                    .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = payload.touch.x
                };
                events[n++] = (struct virtio_input_event){
                    .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = payload.touch.y
                };
                if (active_touches == 1) {
                    events[n++] = (struct virtio_input_event){
                        .type = EV_KEY, .code = BTN_TOUCH, .value = 1
                    };
                }
            } else if (payload.touch.action == TOUCH_ACTION_UP) {
                slot_tracking_id[slot] = -1;
                active_touches--;
                if (active_touches < 0) active_touches = 0;
                events[n++] = (struct virtio_input_event){
                    .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = -1
                };
                if (active_touches == 0) {
                    events[n++] = (struct virtio_input_event){
                        .type = EV_KEY, .code = BTN_TOUCH, .value = 0
                    };
                }
            } else if (payload.touch.action == TOUCH_ACTION_MOVE) {
                if (slot_tracking_id[slot] < 0) break;  /* no active touch in this slot */
                events[n++] = (struct virtio_input_event){
                    .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = payload.touch.x
                };
                events[n++] = (struct virtio_input_event){
                    .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = payload.touch.y
                };
            } else if (payload.touch.action == TOUCH_ACTION_CANCEL) {
                /* Cancel all active touches */
                for (int i = 0; i < MAX_TOUCH_SLOTS; i++) {
                    if (slot_tracking_id[i] >= 0) {
                        struct virtio_input_event cancel_evs[2];
                        cancel_evs[0] = (struct virtio_input_event){
                            .type = EV_ABS, .code = ABS_MT_SLOT, .value = i
                        };
                        cancel_evs[1] = (struct virtio_input_event){
                            .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = -1
                        };
                        write_events_to_fd(ctx->touchscreen_fd, cancel_evs, 2);
                        slot_tracking_id[i] = -1;
                    }
                }
                active_touches = 0;
                /* Send BTN_TOUCH up */
                struct virtio_input_event btn_up = {
                    .type = EV_KEY, .code = BTN_TOUCH, .value = 0
                };
                write_events_to_fd(ctx->touchscreen_fd, &btn_up, 1);
                n = 0;  /* already sent everything */
            }

            if (n > 0)
                write_events_to_fd(ctx->touchscreen_fd, events, n);
            break;
        }
        case MSG_MOUSE_EVENT: {
            if (ctx->mouse_fd < 0) break;
            struct virtio_input_event ev = {
                .type = (uint16_t)payload.mouse.type,
                .code = (uint16_t)payload.mouse.code,
                .value = payload.mouse.value,
            };
            write_events_to_fd(ctx->mouse_fd, &ev, 1);
            break;
        }
        default:
            /* Unknown message type from app side, ignore */
            break;
        }
    }

out:
    LOGI("Input thread exiting\n");
    return NULL;
}

/* ---- Connection helpers ---- */

static int connect_abstract_socket(const char *socket_name, int max_attempts) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        LOGE("Failed to create socket: %s\n", strerror(errno));
        return -1;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path + 1, sizeof(addr.sun_path) - 1, "%s", socket_name);

    socklen_t addr_len = offsetof(struct sockaddr_un, sun_path) + 1 +
                         strlen(addr.sun_path + 1);

    LOGI("Connecting to abstract socket: %s\n", socket_name);

    for (int attempt = 0; attempt < max_attempts; attempt++) {
        if (connect(fd, (struct sockaddr *)&addr, addr_len) == 0) {
            LOGI("Connected to %s\n", socket_name);
            return fd;
        }
        if (attempt < max_attempts - 1) {
            LOGI("Connection attempt %d failed, retrying in 1s...\n", attempt + 1);
            usleep(1000000);
        }
    }

    LOGE("Failed to connect to %s after %d attempts\n", socket_name, max_attempts);
    close(fd);
    return -1;
}

/* Forward declaration for reconnect */
static int reconnect_display(struct AndroidDisplayContext *ctx);

/* ---- FFI Functions ---- */

struct AndroidDisplayContext *create_android_display_context(
    const char *name, ErrorCallback error_callback)
{
    struct AndroidDisplayContext *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;

    ctx->error_cb = error_callback;
    ctx->socket_fd = -1;
    ctx->input_socket_fd = -1;
    ctx->keyboard_fd = -1;
    ctx->touchscreen_fd = -1;
    ctx->mouse_fd = -1;
    snprintf(ctx->service_name, sizeof(ctx->service_name), "%s", name);
    atomic_store(&ctx->input_thread_running, false);

    char socket_name[128];
    snprintf(socket_name, sizeof(socket_name), "crosvm-display-%s", name);
    ctx->socket_fd = connect_abstract_socket(socket_name, 30);
    if (ctx->socket_fd < 0) {
        free(ctx);
        return NULL;
    }

    return ctx;
}

void destroy_android_display_context(struct AndroidDisplayContext *ctx) {
    if (!ctx) return;

    if (atomic_load(&ctx->input_thread_running)) {
        atomic_store(&ctx->input_thread_running, false);
        /* Shutdown input socket to unblock input thread recv */
        if (ctx->input_socket_fd >= 0)
            shutdown(ctx->input_socket_fd, SHUT_RD);
        pthread_join(ctx->input_thread, NULL);
    }

    if (ctx->socket_fd >= 0)
        close(ctx->socket_fd);
    if (ctx->input_socket_fd >= 0)
        close(ctx->input_socket_fd);
    if (ctx->keyboard_fd >= 0)
        close(ctx->keyboard_fd);
    if (ctx->touchscreen_fd >= 0)
        close(ctx->touchscreen_fd);
    if (ctx->mouse_fd >= 0)
        close(ctx->mouse_fd);

    free(ctx);
}

struct AndroidDisplaySurface *create_android_surface(
    struct AndroidDisplayContext *ctx,
    uint32_t width, uint32_t height, bool for_cursor)
{
    if (!ctx || ctx->socket_fd < 0) return NULL;

    /* Send CREATE_SURFACE */
    struct msg_create_surface payload = {
        .width = width,
        .height = height,
        .for_cursor = for_cursor ? 1 : 0,
    };

    if (send_header_and_payload(ctx->socket_fd, MSG_CREATE_SURFACE,
                                &payload, sizeof(payload)) < 0) {
        LOGE("Failed to send CREATE_SURFACE\n");
        return NULL;
    }

    /* Receive SURFACE_CREATED with shm fd */
    struct msg_header hdr;
    struct msg_surface_created resp;
    int shm_fd = -1;

    if (recv_msg_with_fd(ctx->socket_fd, &hdr, &resp, sizeof(resp), &shm_fd) < 0) {
        LOGE("Failed to receive SURFACE_CREATED\n");
        return NULL;
    }

    if (hdr.type != MSG_SURFACE_CREATED || shm_fd < 0) {
        LOGE("Unexpected response: type=0x%x shm_fd=%d\n", hdr.type, shm_fd);
        if (shm_fd >= 0) close(shm_fd);
        return NULL;
    }

    uint32_t stride = resp.stride;
    /* Double-buffered: 2 frames */
    size_t frame_size = (size_t)stride * height * 4;
    size_t shm_size = frame_size * 2;

    void *shm_ptr = mmap(NULL, shm_size, PROT_READ | PROT_WRITE,
                         MAP_SHARED, shm_fd, 0);
    if (shm_ptr == MAP_FAILED) {
        LOGE("Failed to mmap shm: %s\n", strerror(errno));
        close(shm_fd);
        return NULL;
    }

    struct AndroidDisplaySurface *surface = calloc(1, sizeof(*surface));
    if (!surface) {
        munmap(shm_ptr, shm_size);
        close(shm_fd);
        return NULL;
    }

    surface->shm_fd = shm_fd;
    surface->shm_ptr = shm_ptr;
    surface->shm_size = shm_size;
    surface->width = width;
    surface->height = height;
    surface->stride = stride;
    surface->surface_id = resp.surface_id;
    surface->cur_buf = 0;
    surface->for_cursor = for_cursor;

    LOGI("Surface created: id=%u %ux%u stride=%u shm_size=%zu\n",
         resp.surface_id, width, height, stride, shm_size);

    return surface;
}

void destroy_android_surface(
    struct AndroidDisplayContext *ctx,
    struct AndroidDisplaySurface *surface)
{
    if (!ctx || !surface) return;

    struct msg_destroy_surface payload = { .surface_id = surface->surface_id };
    send_header_and_payload(ctx->socket_fd, MSG_DESTROY_SURFACE,
                            &payload, sizeof(payload));

    if (surface->shm_ptr && surface->shm_ptr != MAP_FAILED)
        munmap(surface->shm_ptr, surface->shm_size);
    if (surface->shm_fd >= 0)
        close(surface->shm_fd);
    free(surface);
}

bool get_android_surface_buffer(
    struct AndroidDisplayContext *ctx,
    struct AndroidDisplaySurface *surface,
    struct ANativeWindow_Buffer *out_buffer)
{
    if (!ctx || !surface || !out_buffer) return false;

    size_t frame_size = (size_t)surface->stride * surface->height * 4;
    size_t offset = surface->cur_buf * frame_size;

    out_buffer->width = (int32_t)surface->width;
    out_buffer->height = (int32_t)surface->height;
    out_buffer->stride = (int32_t)surface->stride;
    out_buffer->format = 1; /* WINDOW_FORMAT_RGBA_8888 */
    out_buffer->bits = (uint8_t *)surface->shm_ptr + offset;
    memset(out_buffer->reserved, 0, sizeof(out_buffer->reserved));

    return true;
}

void set_android_surface_position(
    struct AndroidDisplayContext *ctx, uint32_t x, uint32_t y)
{
    if (!ctx || ctx->socket_fd < 0) return;

    struct msg_set_position payload = { .x = x, .y = y };
    send_header_and_payload(ctx->socket_fd, MSG_SET_POSITION,
                            &payload, sizeof(payload));
}

/* Stop the input thread and close its socket. */
static void stop_input_thread(struct AndroidDisplayContext *ctx) {
    if (atomic_load(&ctx->input_thread_running)) {
        atomic_store(&ctx->input_thread_running, false);
        if (ctx->input_socket_fd >= 0)
            shutdown(ctx->input_socket_fd, SHUT_RD);
        pthread_join(ctx->input_thread, NULL);
    }
    if (ctx->input_socket_fd >= 0) {
        close(ctx->input_socket_fd);
        ctx->input_socket_fd = -1;
    }
}

/* Reconnect input socket and restart input thread. */
static void reconnect_input(struct AndroidDisplayContext *ctx) {
    stop_input_thread(ctx);
    if (ctx->keyboard_fd >= 0 || ctx->touchscreen_fd >= 0) {
        char isock[128];
        snprintf(isock, sizeof(isock),
                 "crosvm-display-%s-input", ctx->service_name);
        ctx->input_socket_fd = connect_abstract_socket(isock, 10);
        if (ctx->input_socket_fd >= 0) {
            atomic_store(&ctx->input_thread_running, true);
            pthread_create(&ctx->input_thread, NULL,
                           input_thread_func, ctx);
            LOGI("Input thread restarted after reconnect\n");
        } else {
            LOGE("Input reconnect failed\n");
        }
    }
}

/* Attempt full reconnect: display socket + surface + input.
 * Returns 0 on success. */
static int do_full_reconnect(struct AndroidDisplayContext *ctx,
                              struct AndroidDisplaySurface *surface) {
    LOGI("Attempting full reconnect...\n");

    if (reconnect_display(ctx) != 0) {
        LOGE("Display reconnect failed\n");
        return -1;
    }

    /* Re-create surface on new connection */
    struct msg_create_surface csurf = {
        .width = surface->width,
        .height = surface->height,
        .for_cursor = surface->for_cursor ? 1 : 0,
    };
    if (send_header_and_payload(ctx->socket_fd, MSG_CREATE_SURFACE,
                                &csurf, sizeof(csurf)) < 0) {
        LOGE("Reconnect: failed to send CREATE_SURFACE\n");
        close(ctx->socket_fd);
        ctx->socket_fd = -1;
        return -1;
    }

    struct msg_header hdr;
    struct msg_surface_created resp;
    int shm_fd = -1;
    if (recv_msg_with_fd(ctx->socket_fd, &hdr, &resp, sizeof(resp), &shm_fd) < 0
        || hdr.type != MSG_SURFACE_CREATED || shm_fd < 0) {
        LOGE("Reconnect: failed to recv SURFACE_CREATED\n");
        if (shm_fd >= 0) close(shm_fd);
        close(ctx->socket_fd);
        ctx->socket_fd = -1;
        return -1;
    }

    size_t frame_size = (size_t)resp.stride * surface->height * 4;
    size_t shm_size = frame_size * 2;
    void *shm_ptr = mmap(NULL, shm_size, PROT_READ | PROT_WRITE,
                         MAP_SHARED, shm_fd, 0);
    if (shm_ptr == MAP_FAILED) {
        LOGE("Reconnect: mmap failed\n");
        close(shm_fd);
        close(ctx->socket_fd);
        ctx->socket_fd = -1;
        return -1;
    }

    /* Copy current frame to new buffer */
    size_t old_frame = (size_t)surface->stride * surface->height * 4;
    size_t copy_size = old_frame < frame_size ? old_frame : frame_size;
    memcpy(shm_ptr, (uint8_t *)surface->shm_ptr + surface->cur_buf * old_frame,
           copy_size);

    /* Swap to new shm */
    munmap(surface->shm_ptr, surface->shm_size);
    close(surface->shm_fd);
    surface->shm_fd = shm_fd;
    surface->shm_ptr = shm_ptr;
    surface->shm_size = shm_size;
    surface->stride = resp.stride;
    surface->surface_id = resp.surface_id;
    surface->cur_buf = 0;

    LOGI("Reconnected: surface %u re-created %ux%u\n",
         resp.surface_id, surface->width, surface->height);

    /* Post the frame we just copied */
    struct msg_post_buffer p2 = {
        .surface_id = surface->surface_id,
        .buffer_index = 0,
    };
    send_header_and_payload(ctx->socket_fd, MSG_POST_BUFFER, &p2, sizeof(p2));
    surface->cur_buf = 1;

    /* Reconnect input */
    reconnect_input(ctx);

    return 0;
}

void post_android_surface_buffer(
    struct AndroidDisplayContext *ctx,
    struct AndroidDisplaySurface *surface)
{
    if (!ctx || !surface) return;

    /* If socket is broken (from a previous failed reconnect), try again.
     * Rate-limit to one attempt per second to avoid busy-looping. */
    if (ctx->socket_fd < 0) {
        static time_t last_retry = 0;
        time_t now = time(NULL);
        if (now - last_retry < 1) return;
        last_retry = now;
        do_full_reconnect(ctx, surface);
        return;
    }

    struct msg_post_buffer payload = {
        .surface_id = surface->surface_id,
        .buffer_index = surface->cur_buf,
    };

    if (send_header_and_payload(ctx->socket_fd, MSG_POST_BUFFER,
                                &payload, sizeof(payload)) < 0) {
        LOGI("Post buffer failed, attempting reconnect...\n");
        close(ctx->socket_fd);
        ctx->socket_fd = -1;
        do_full_reconnect(ctx, surface);
        return;
    }

    /* Swap to other buffer for double-buffering */
    surface->cur_buf = 1 - surface->cur_buf;
}

/* Reconnect the display socket */
static int reconnect_display(struct AndroidDisplayContext *ctx) {
    if (ctx->socket_fd >= 0) {
        close(ctx->socket_fd);
        ctx->socket_fd = -1;
    }

    char socket_name[128];
    snprintf(socket_name, sizeof(socket_name), "crosvm-display-%s", ctx->service_name);
    ctx->socket_fd = connect_abstract_socket(socket_name, 30);
    return (ctx->socket_fd >= 0) ? 0 : -1;
}

void android_display_flip_to(
    struct AndroidDisplayContext *ctx,
    struct AndroidDisplaySurface *surface,
    const struct AHardwareBufferInfo *ahb_info)
{
    /* Stub for Phase 2 (zero-copy AHardwareBuffer presentation) */
    (void)ctx;
    (void)surface;
    (void)ahb_info;
}

void android_display_start_input(
    struct AndroidDisplayContext *ctx,
    int keyboard_fd, int touchscreen_fd, int mouse_fd)
{
    if (!ctx) return;
    if (atomic_load(&ctx->input_thread_running)) return;

    /* Connect to the dedicated input socket */
    char input_socket_name[128];
    snprintf(input_socket_name, sizeof(input_socket_name),
             "crosvm-display-%s-input", ctx->service_name);
    ctx->input_socket_fd = connect_abstract_socket(input_socket_name, 30);
    if (ctx->input_socket_fd < 0) return;

    ctx->keyboard_fd = keyboard_fd;
    ctx->touchscreen_fd = touchscreen_fd;
    ctx->mouse_fd = mouse_fd;
    atomic_store(&ctx->input_thread_running, true);

    if (pthread_create(&ctx->input_thread, NULL, input_thread_func, ctx) != 0) {
        LOGE("Failed to create input thread\n");
        atomic_store(&ctx->input_thread_running, false);
        return;
    }

    LOGI("Input thread started (kb_fd=%d, ts_fd=%d, mouse_fd=%d)\n",
         keyboard_fd, touchscreen_fd, mouse_fd);
}

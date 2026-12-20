// Discord RPC 空实现垫片（Dummy/Spoof libdiscord-rpc.dylib）
//
// Issue #30：iOS 上没有 Discord 客户端，也没有桌面版 libdiscord-rpc.dylib。
// 两类依赖 Discord RPC 的 mod 需要兼容：
//   1. 基于 JNA 的 club.minnced/java-discord-rpc、net.arikia.dev/drpc 等
//      会在启动/初始化时直接加载 "discord-rpc" 原生库；找不到就
//      UnsatisfiedLinkError 崩溃。
//   2. 基于 Discord IPC（如 com.jagrosh:DiscordIPC / Simple Discord RPC）
//      的 mod 会连接本地 Unix socket "<TMPDIR>/discord-ipc-0" 做握手和
//      SET_ACTIVITY；没有 Discord 进程时连接失败，mod 会停在"未连接"。
//
// 本垫片同时提供两层假实现：
//   * 导出官方 Discord RPC C API 全部入口（空操作），并在
//     Discord_RunCallbacks/UpdateConnection 时触发一次 ready 回调，
//     让 JNA 系 mod 认为已连接并有登录用户；
//   * 库加载时启动一个极简的本地 Discord IPC 服务器（AF_UNIX），按
//     Discord IPC v1 协议响应 HANDSHAKE/FRAME/PING，返回 READY 与
//     SET_ACTIVITY 成功，让纯 Java IPC 系 mod 也能"连接成功"。
// 两者都不真正连接外部 Discord（iOS 沙盒内不存在 Discord 客户端）。
//
// 构建：见根 Makefile 的 dep_discord_rpc（@rpath/libdiscord-rpc.dylib）。

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

#ifndef PATH_MAX
#define PATH_MAX 1024
#endif

#define DISCORD_STUB_EXPORT __attribute__((visibility("default")))

// ---------------------------------------------------------------------------
// 一、官方 Discord RPC C API（供 JNA / System.loadLibrary 使用）
// ---------------------------------------------------------------------------

typedef struct DiscordUserStub {
    const char *userId;
    const char *username;
    const char *discriminator;
    const char *avatar;
} DiscordUserStub;

typedef struct DiscordEventHandlersStub {
    void (*ready)(const DiscordUserStub *request);
    void (*disconnected)(int errorCode, const char *message);
    void (*errored)(int errorCode, const char *message);
    void (*joinGame)(const char *joinSecret);
    void (*spectateGame)(const char *spectateSecret);
    void (*joinRequest)(const DiscordUserStub *request);
} DiscordEventHandlersStub;

static pthread_mutex_t g_rpc_lock = PTHREAD_MUTEX_INITIALIZER;
static DiscordEventHandlersStub g_rpc_handlers;
static int g_rpc_initialized = 0;
static int g_rpc_ready_fired = 0;

static void discord_stub_fire_ready(void) {
    void (*ready_cb)(const DiscordUserStub *) = NULL;
    pthread_mutex_lock(&g_rpc_lock);
    if (g_rpc_initialized && !g_rpc_ready_fired && g_rpc_handlers.ready != NULL) {
        g_rpc_ready_fired = 1;
        ready_cb = g_rpc_handlers.ready;
    }
    pthread_mutex_unlock(&g_rpc_lock);

    if (ready_cb != NULL) {
        DiscordUserStub user;
        user.userId = "100000000000000000";
        user.username = "Discord";
        user.discriminator = "0000";
        user.avatar = NULL;
        ready_cb(&user);
    }
}

DISCORD_STUB_EXPORT void Discord_Initialize(const char *applicationId,
                                             void *handlers,
                                             int autoRegister,
                                             const char *optionalSteamId) {
    (void)applicationId;
    (void)autoRegister;
    (void)optionalSteamId;

    pthread_mutex_lock(&g_rpc_lock);
    memset(&g_rpc_handlers, 0, sizeof(g_rpc_handlers));
    if (handlers != NULL) {
        // JNA Structure 把 6 个回调指针按 C 结构体顺序连续存放。
        memcpy(&g_rpc_handlers, handlers, sizeof(g_rpc_handlers));
    }
    g_rpc_initialized = 1;
    g_rpc_ready_fired = 0;
    pthread_mutex_unlock(&g_rpc_lock);
}

DISCORD_STUB_EXPORT void Discord_Shutdown(void) {
    pthread_mutex_lock(&g_rpc_lock);
    g_rpc_initialized = 0;
    g_rpc_ready_fired = 0;
    memset(&g_rpc_handlers, 0, sizeof(g_rpc_handlers));
    pthread_mutex_unlock(&g_rpc_lock);
}

DISCORD_STUB_EXPORT void Discord_RunCallbacks(void) {
    discord_stub_fire_ready();
}

DISCORD_STUB_EXPORT void Discord_UpdateConnection(void) {
    discord_stub_fire_ready();
}

DISCORD_STUB_EXPORT void Discord_UpdatePresence(const void *presence) {
    (void)presence;
}

DISCORD_STUB_EXPORT void Discord_ClearPresence(void) {
}

DISCORD_STUB_EXPORT void Discord_Respond(const char *userId, int reply) {
    (void)userId;
    (void)reply;
}

DISCORD_STUB_EXPORT void Discord_UpdateHandlers(void *handlers) {
    pthread_mutex_lock(&g_rpc_lock);
    memset(&g_rpc_handlers, 0, sizeof(g_rpc_handlers));
    if (handlers != NULL) {
        memcpy(&g_rpc_handlers, handlers, sizeof(g_rpc_handlers));
    }
    pthread_mutex_unlock(&g_rpc_lock);
}

DISCORD_STUB_EXPORT void Discord_Register(const char *applicationId, const char *command) {
    (void)applicationId;
    (void)command;
}

DISCORD_STUB_EXPORT void Discord_RegisterSteamGame(const char *applicationId, const char *steamId) {
    (void)applicationId;
    (void)steamId;
}

// ---------------------------------------------------------------------------
// 二、假 Discord IPC 服务器（供 com.jagrosh:DiscordIPC 等纯 Java 客户端）
// ---------------------------------------------------------------------------

static void ipc_put_le32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)(v & 0xffu);
    p[1] = (unsigned char)((v >> 8) & 0xffu);
    p[2] = (unsigned char)((v >> 16) & 0xffu);
    p[3] = (unsigned char)((v >> 24) & 0xffu);
}

static uint32_t ipc_get_le32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static int ipc_read_exact(int fd, void *buf, size_t len) {
    unsigned char *out = (unsigned char *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = recv(fd, out + done, len - done, 0);
        if (n > 0) {
            done += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return 0;
        }
    }
    return 1;
}

static int ipc_write_all(int fd, const void *buf, size_t len) {
    const unsigned char *in = (const unsigned char *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n;
#ifdef MSG_NOSIGNAL
        n = send(fd, in + done, len - done, MSG_NOSIGNAL);
#else
        n = send(fd, in + done, len - done, 0);
#endif
        if (n > 0) {
            done += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return 0;
        }
    }
    return 1;
}

static int ipc_send_frame(int fd, uint32_t opcode, const char *json) {
    size_t len = strlen(json);
    if (len > (1u << 20)) {
        return 0;
    }
    unsigned char header[8];
    ipc_put_le32(header, opcode);
    ipc_put_le32(header + 4, (uint32_t)len);
    return ipc_write_all(fd, header, sizeof(header)) &&
           ipc_write_all(fd, json, len);
}

// 从 JSON 文本中提取字符串字段（只用于 nonce 等无转义的简单字段）。
static void ipc_extract_json_string(const char *json, const char *key,
                                    char *out, size_t out_size) {
    out[0] = '\0';
    if (json == NULL || key == NULL || out_size < 2) {
        return;
    }
    const char *p = strstr(json, key);
    if (p == NULL) {
        return;
    }
    p += strlen(key);
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
        p++;
    }
    if (*p != ':') {
        return;
    }
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
        p++;
    }
    if (*p != '"') {
        return;
    }
    p++;
    size_t i = 0;
    while (*p != '\0' && *p != '"' && i + 1 < out_size) {
        unsigned char c = (unsigned char)*p;
        if (c < 0x20 || c == '\\') {
            break;
        }
        out[i++] = (char)c;
        p++;
    }
    out[i] = '\0';
}

static void *ipc_handle_client(void *arg) {
    int fd = (int)(intptr_t)arg;
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif

    for (;;) {
        unsigned char header[8];
        if (!ipc_read_exact(fd, header, sizeof(header))) {
            break;
        }
        uint32_t opcode = ipc_get_le32(header);
        uint32_t length = ipc_get_le32(header + 4);
        if (length > (1u << 20)) {
            break;
        }
        char *payload = (char *)malloc((size_t)length + 1);
        if (payload == NULL) {
            break;
        }
        if (length > 0 && !ipc_read_exact(fd, payload, length)) {
            free(payload);
            break;
        }
        payload[length] = '\0';

        if (opcode == 0) {
            // HANDSHAKE -> READY（包含 DiscordIPC 解析的 data.config.api_endpoint）
            static const char kReady[] =
                "{\"cmd\":\"DISPATCH\",\"evt\":\"READY\",\"nonce\":null,\"data\":{"
                "\"v\":1,\"config\":{\"cdn_host\":\"cdn.discordapp.com\","
                "\"api_endpoint\":\"//discordapp.com/api\",\"environment\":\"production\"},"
                "\"user\":{\"id\":\"100000000000000000\",\"username\":\"Discord\","
                "\"discriminator\":\"0000\",\"avatar\":null}}}";
            if (!ipc_send_frame(fd, 1, kReady)) {
                free(payload);
                break;
            }
        } else if (opcode == 3) {
            // PING -> PONG（原样回显 payload）
            if (!ipc_send_frame(fd, 4, payload)) {
                free(payload);
                break;
            }
        } else if (opcode == 2) {
            free(payload);
            break;
        } else if (opcode == 1) {
            // FRAME：SET_ACTIVITY / SUBSCRIBE 等一律返回成功响应，
            // evt 为 null 时 DiscordIPC 会触发对应 nonce 的 Callback.succeed。
            char nonce[160];
            char cmd[64];
            ipc_extract_json_string(payload, "\"nonce\"", nonce, sizeof(nonce));
            ipc_extract_json_string(payload, "\"cmd\"", cmd, sizeof(cmd));
            if (cmd[0] == '\0') {
                snprintf(cmd, sizeof(cmd), "SET_ACTIVITY");
            }
            char response[400];
            snprintf(response, sizeof(response),
                     "{\"cmd\":\"%s\",\"data\":{},\"evt\":null,\"nonce\":\"%s\"}",
                     cmd, nonce);
            if (!ipc_send_frame(fd, 1, response)) {
                free(payload);
                break;
            }
        }
        // PONG(4) 或未知 opcode 直接忽略
        free(payload);
    }

    close(fd);
    return NULL;
}

static void ipc_add_path(const char *dir, char paths[][PATH_MAX], int *count, int max_count) {
    if (dir == NULL || dir[0] == '\0' || *count >= max_count) {
        return;
    }
    while (*dir == ' ' || *dir == '\t') {
        dir++;
    }
    size_t len = strlen(dir);
    while (len > 1 && dir[len - 1] == '/') {
        len--;
    }
    if (len == 0 || len >= PATH_MAX - 32) {
        return;
    }
    char candidate[PATH_MAX];
    snprintf(candidate, sizeof(candidate), "%.*s/discord-ipc-0", (int)len, dir);
    if (strlen(candidate) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return;
    }
    for (int i = 0; i < *count; i++) {
        if (strcmp(paths[i], candidate) == 0) {
            return;
        }
    }
    snprintf(paths[*count], PATH_MAX, "%s", candidate);
    (*count)++;
}

typedef struct IpcListenerStub {
    int fd;
    char *path;
} IpcListenerStub;

static void *ipc_listen_thread(void *arg) {
    IpcListenerStub *listener = (IpcListenerStub *)arg;
    int listen_fd = listener->fd;
    fprintf(stderr, "[DiscordRPCStub] fake Discord IPC listening on %s\n", listener->path);
    free(listener->path);
    free(listener);

    for (;;) {
        int client_fd = accept(listen_fd, NULL, NULL);
        if (client_fd < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        pthread_t client_thread;
        if (pthread_create(&client_thread, NULL, ipc_handle_client,
                           (void *)(intptr_t)client_fd) == 0) {
            pthread_detach(client_thread);
        } else {
            close(client_fd);
        }
    }
    close(listen_fd);
    return NULL;
}

static void discord_ipc_stub_start(void) {
    char paths[6][PATH_MAX];
    int count = 0;

    // 顺序与 DiscordIPC Pipe.getPipeLocation 的 unixPaths 一致：客户端取
    // 第一个非空环境变量，所以 TMPDIR 是真实会命中路径；其余一并监听兜底。
    ipc_add_path(getenv("XDG_RUNTIME_DIR"), paths, &count, 6);
    ipc_add_path(getenv("TMPDIR"), paths, &count, 6);
    ipc_add_path(getenv("TMP"), paths, &count, 6);
    ipc_add_path(getenv("TEMP"), paths, &count, 6);
#ifdef __APPLE__
    char darwin_tmp[PATH_MAX];
    size_t darwin_len = confstr(_CS_DARWIN_USER_TEMP_DIR, darwin_tmp, sizeof(darwin_tmp));
    if (darwin_len > 0 && darwin_len < sizeof(darwin_tmp)) {
        ipc_add_path(darwin_tmp, paths, &count, 6);
    }
#endif
    ipc_add_path("/tmp", paths, &count, 6);

    if (count == 0) {
        fprintf(stderr, "[DiscordRPCStub] no usable temp dir for fake IPC socket\n");
        return;
    }

    int listening = 0;
    for (int i = 0; i < count; i++) {
        int listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (listen_fd < 0) {
            fprintf(stderr, "[DiscordRPCStub] socket(%s) failed: %s\n", paths[i], strerror(errno));
            continue;
        }
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", paths[i]);

        // 同步 bind+listen，确保构造返回时 socket 已就绪（避免 mod 立刻连接时竞态）。
        unlink(paths[i]);
        if (bind(listen_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            fprintf(stderr, "[DiscordRPCStub] bind(%s) failed: %s\n", paths[i], strerror(errno));
            close(listen_fd);
            continue;
        }
        chmod(paths[i], 0600);
        if (listen(listen_fd, 16) != 0) {
            fprintf(stderr, "[DiscordRPCStub] listen(%s) failed: %s\n", paths[i], strerror(errno));
            close(listen_fd);
            unlink(paths[i]);
            continue;
        }

        IpcListenerStub *listener = (IpcListenerStub *)malloc(sizeof(*listener));
        if (listener == NULL) {
            close(listen_fd);
            unlink(paths[i]);
            continue;
        }
        listener->fd = listen_fd;
        listener->path = strdup(paths[i]);
        if (listener->path == NULL) {
            free(listener);
            close(listen_fd);
            unlink(paths[i]);
            continue;
        }
        pthread_t thread;
        if (pthread_create(&thread, NULL, ipc_listen_thread, listener) == 0) {
            pthread_detach(thread);
            listening++;
        } else {
            free(listener->path);
            free(listener);
            close(listen_fd);
            unlink(paths[i]);
        }
    }
    if (listening == 0) {
        fprintf(stderr, "[DiscordRPCStub] failed to start fake IPC server on any path\n");
    }
}

// 库被 System.loadLibrary / JNA dlopen 时自动启动假 IPC 服务器。
// 启动器会在进入游戏前主动 loadLibrary("discord-rpc")，因此即使是没有
// 原生依赖的纯 Java DiscordIPC mod，也能连到这个本地假服务器。
// pthread_once 防止同一镜像被不同路径重复加载时二次 bind/unlink。
static pthread_once_t g_ipc_start_once = PTHREAD_ONCE_INIT;

__attribute__((constructor))
static void DiscordRpcStub_constructor(void) {
    pthread_once(&g_ipc_start_once, discord_ipc_stub_start);
}

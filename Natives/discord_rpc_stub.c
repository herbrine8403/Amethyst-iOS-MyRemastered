// Discord RPC 空实现垫片（Dummy/Spoof libdiscord-rpc.dylib）
//
// iOS 上没有 Discord 客户端，也没有桌面版 libdiscord-rpc.dylib。
// 部分 Minecraft mod（如基于 JNA 的 club.minnced/java-discord-rpc、
// net.arikia.dev/drpc 等）会在启动/初始化时直接加载 "discord-rpc" 原生库，
// 找不到就抛 UnsatisfiedLinkError 导致游戏崩溃。
//
// 本垫片导出官方 Discord RPC C API 的全部入口，全部为空操作：
//   - JNA / System.loadLibrary("discord-rpc") 能成功加载本库；
//   - 初始化、更新状态、清空状态、回调轮询等调用都安全返回；
//   - 不建立任何 IPC 连接（iOS 沙盒也没有 Discord IPC socket）。
// 这样 mod 会认为 RPC 库已存在并继续正常运行，不会阻塞 Minecraft 启动。
//
// 构建：见根 Makefile 的 dep_discord_rpc（@rpath/libdiscord-rpc.dylib）。

#define DISCORD_STUB_EXPORT __attribute__((visibility("default")))

DISCORD_STUB_EXPORT void Discord_Initialize(const char *applicationId,
                                             void *handlers,
                                             int autoRegister,
                                             const char *optionalSteamId) {
    (void)applicationId;
    (void)handlers;
    (void)autoRegister;
    (void)optionalSteamId;
}

DISCORD_STUB_EXPORT void Discord_Shutdown(void) {
}

DISCORD_STUB_EXPORT void Discord_RunCallbacks(void) {
}

DISCORD_STUB_EXPORT void Discord_UpdateConnection(void) {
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
    (void)handlers;
}

DISCORD_STUB_EXPORT void Discord_Register(const char *applicationId, const char *command) {
    (void)applicationId;
    (void)command;
}

DISCORD_STUB_EXPORT void Discord_RegisterSteamGame(const char *applicationId, const char *steamId) {
    (void)applicationId;
    (void)steamId;
}

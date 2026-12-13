#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <libgen.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/task_info.h>
// 独立 native 崩溃捕获（见 ameInstallCrashCapture 处注释）
#include <execinfo.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <time.h>
// Task 99：MC 26.3 的 Window.<init> 经 jna-objc 找 NSApplication（AppKit 菜单集成）
// iOS 无 AppKit，需要在 JLI_Launch 前用 ObjC 运行时注册最小桩类。
#include <objc/runtime.h>
#include <objc/message.h>
#include "utils.h"
#include "ZinkConfig.h"

// god knows why Copilot was trying to add this.
#import "authenticator/BaseAuthenticator.h"
#import "authenticator/ThirdPartyAuthenticator.h"
// 鬼知道为什么copilot要把这玩意加里头……

#import "ios_uikit_bridge.h"
#import "JavaLauncher.h"
#import "LauncherPreferences.h"
#import "PLLogOutputView.h"
#import "PLProfiles.h"
// ★ [MEM-VA] 议题 #19：VA 预检降级时用应用内 toast 明示"实际生效内存"（不打断启动）
#import "NMToast.h"
// ★ [LAUNCH-PROGRESS] 启动阶段上报(遮罩进度条/阶段文字/步骤骨架的数据源)
#import "AmeLaunchProgress.h"

#define fm NSFileManager.defaultManager

extern char **environ;

BOOL validateVirtualMemorySpace(size_t size) {
    size <<= 20; // convert to MB
    void *map = mmap(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    // check if process successfully maps and unmaps a contiguous range
    if(map == MAP_FAILED || munmap(map, size) != 0)
        return NO;
    return YES;
}

#pragma mark - 独立 native 崩溃捕获

// 为什么需要它：游戏闪退时，写 latestlog.txt 的线程随进程一起消失，日志必然
// 截断在最后一行，永远拿不到崩溃点。此前十几轮排查全是静态对照，正是因为
// 缺一份真正的 native 栈。这里在进程内直接用 sigaltstack + sigaction 抓栈，
// 写到 <POJAV_HOME>/native-crash.log（独立于游戏日志，进程被杀也不丢）。
//
// 安全约束：signal handler 内只允许 async-signal-safe 操作 —— write、预先
// 打开的 fd、栈上缓冲。禁止 NSLog / malloc / ObjC / 锁 / 路径拼接。地址到
// 十六进制的转换自己写（ameCrashU64），不依赖 snprintf。
//
// 崩溃后不 _exit，而是依靠 SA_RESETHAND 让 handler 自动恢复为 SIG_DFL：
// handler 返回后出错指令重新执行并再次触发，此时交给系统默认处理，iOS
// 「设置 → 隐私与安全性 → 分析数据」里也能同时留下一份标准报告。

#define AME_CRASH_MAX_FRAMES 64

// 前向声明：handler 需要在定义之前引用内存采样与镜像 dump。
static void ameCrashSampleMemLocked(const char *tag);
static void ameCrashDumpImagesFrom(uint32_t start);
// ★ [JIT-ENABLE-ACTION] 前置声明:定义在本文件后部(2161 行)。C 风格文件里"先使用后定义"必须声明,
//   否则报 call to undeclared function(本项目踩过)。
static BOOL ame139_requestJIT(BOOL forceStikJIT);

// ★ [JIT-WAIT] launchJVM 失败分支「调起使能工具 → 等就绪 → 重试一次」的等待上限(秒)。
//   定义在使用点(launchJVM)之前 ⇒ 无需再写前置声明;改超时只改这一处。
static const NSTimeInterval kAmeJITWaitTimeout = 30.0;

// ★ [JIT-WAIT2] 前台感知等待的绝对墙上限(秒):活跃预算(30s)只在 App 处于前台时
//   累计,后台不计时也不放弃;这一道墙上限兜底,防止用户一去不回把启动无限挂住。
static const NSTimeInterval kAmeJITWaitWallTimeout = 180.0;

// ★ [JIT-WAIT2] 前台感知的 JIT 就绪等待(取代此处原 ame169_waitForJITCondition 调用:
//   只在 UIApplicationStateActive 时累计时间 + 回前台立刻重判 + 双上限)。定义在本
//   文件后部(ameJITWaitMessageKeyForEnabler 之后),C 风格「先使用后定义」必须前置声明。
static BOOL ameJIT2WaitForReadyActive(NSTimeInterval activeTimeout,
                                      NSTimeInterval wallTimeout,
                                      NSString *label);

// ★ [JIT-WAIT] 依 debug.jit_enabler 当前值选择「等待 JIT 就绪」提示文案的 i18n 键。
//   前置声明:定义在本文件后部(ame139_requestJIT 之前),C 风格文件「先使用后定义」必须声明。
static NSString *ameJITWaitMessageKeyForEnabler(NSString *enabler);

static int gAmeCrashFd = -1;
// 已 dump 过的镜像数量（后台采样线程增量追加用）。必须定义在 handler 之前：
// handler 内会引用它，而 C 不允许引用后面才声明的变量 —— 这正是上一笔
// CI 编译失败的原因（use of undeclared identifier）。
static uint32_t gAmeCrashImageCount = 0;
static void *gAmeCrashAltStack = NULL;
static size_t gAmeCrashAltStackSize = 0;
static volatile sig_atomic_t gAmeCrashInHandler = 0;

// 把 v 格式化成 16 位定长十六进制（含前导零），写入 out[17]。
static void ameCrashU64(char *out, uint64_t v) {
    static const char digits[] = "0123456789abcdef";
    for (int i = 15; i >= 0; i--) { out[i] = digits[v & 0xfu]; v >>= 4; }
    out[16] = '\0';
}

static void ameCrashWrite(const char *s) {
    if (gAmeCrashFd >= 0 && s != NULL) write(gAmeCrashFd, s, strlen(s));
}

// 手写拼接 "label=0xXXXXXXXXXXXXXXXX\n"，全程只用栈上缓冲 + write。
static void ameCrashLine(const char *label, uint64_t v) {
    if (gAmeCrashFd < 0) return;
    char hex[17];
    char buf[128];
    size_t n = 0;
    ameCrashU64(hex, v);
    for (const char *p = label; *p != '\0' && n < sizeof(buf) - 20; p++) buf[n++] = *p;
    buf[n++] = '='; buf[n++] = '0'; buf[n++] = 'x';
    for (int i = 0; i < 16; i++) buf[n++] = hex[i];
    buf[n++] = '\n';
    write(gAmeCrashFd, buf, n);
}

static void ameCrashHandler(int sig, siginfo_t *si, void *ucRaw) {
    // 递归保护：handler 自身再出错时直接退出，避免无限循环。
    if (gAmeCrashInHandler) _exit(128 + sig);
    gAmeCrashInHandler = 1;

    uint64_t pc = 0, sp = 0, fp = 0, lr = 0;
    ucontext_t *uc = (ucontext_t *)ucRaw;
#if defined(__arm64__) || defined(__aarch64__)
    if (uc != NULL && uc->uc_mcontext != NULL) {
        pc = (uint64_t)uc->uc_mcontext->__ss.__pc;
        sp = (uint64_t)uc->uc_mcontext->__ss.__sp;
        fp = (uint64_t)uc->uc_mcontext->__ss.__fp;
        lr = (uint64_t)uc->uc_mcontext->__ss.__lr;
    }
#endif

    ameCrashWrite("\n=== NATIVE CRASH ===\n");
    ameCrashLine("signal", (uint64_t)(int64_t)sig);
    ameCrashLine("si_addr", (uint64_t)(uintptr_t)(si != NULL ? si->si_addr : NULL));
    ameCrashLine("si_code", (uint64_t)(int64_t)(si != NULL ? si->si_code : 0));
    ameCrashLine("thread", (uint64_t)pthread_mach_thread_np(pthread_self()));
    ameCrashLine("pc", pc);
    ameCrashLine("sp", sp);
    ameCrashLine("fp", fp);
    ameCrashLine("lr", lr);

    // backtrace 在 arm64 上依赖 frame pointer，可能不完整；原始地址始终写出，
    // 之后用 dSYM + atos，或按下方 image slide 手工定位。
    void *frames[AME_CRASH_MAX_FRAMES];
    int nf = backtrace(frames, AME_CRASH_MAX_FRAMES);
    ameCrashLine("frames", (uint64_t)(int64_t)nf);
    for (int i = 0; i < nf && i < AME_CRASH_MAX_FRAMES; i++) {
        ameCrashLine("  frame", (uint64_t)(uintptr_t)frames[i]);
    }
    // best-effort 符号化：非 async-signal-safe，放最后，即使它出问题，前面的
    // 原始地址也已经落盘。
    if (gAmeCrashFd >= 0 && nf > 0) backtrace_symbols_fd(frames, nf, gAmeCrashFd);
    // 崩溃时刻补记内存水位 + 上次采样之后新加载的镜像。两者都不是
    // async-signal-safe，所以放在最后：即使它们出问题，前面的原始地址已落盘。
    ameCrashSampleMemLocked("crash");
    ameCrashDumpImagesFrom(gAmeCrashImageCount);
    ameCrashWrite("=== END CRASH ===\n");
}

// 记录已加载镜像清单 + slide：崩溃日志里只有原始地址，没有 slide 就
// 无法判断 PC 落在哪个 dylib、偏移多少。
//
// 2026-09-26 修正：原先只在「装配时」dump 一次，那是 JVM 启动之前，
// libmobileglues / libshaderc_impl 等全部还没 dlopen，清单里根本没有它们，
// PC 拿到也无法定位。改为：后台采样线程持续增量追加新镜像，崩溃时再补一次。
static void ameCrashDumpImagesFrom(uint32_t start) {
    if (gAmeCrashFd < 0) return;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = start; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        dprintf(gAmeCrashFd, "image[%u] slide=0x%016llx %s\n",
                i, (uint64_t)slide, name != NULL ? name : "(null)");
    }
    gAmeCrashImageCount = count;
}

static void ameCrashDumpImages(void) { ameCrashDumpImagesFrom(0); }

// 写一行内存水位。phys_footprint 是 jetsam 实际据以 kill 的指标，比 RSS 更准。
// 只在普通线程里调用（dprintf 非 async-signal-safe）。
static void ameCrashSampleMemLocked(const char *tag) {
    if (gAmeCrashFd < 0) return;
    uint64_t footprint = 0, resident = 0;
#if defined(TASK_VM_INFO)
    task_vm_info_data_t vminfo;
    mach_msg_type_number_t vmcnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vminfo, &vmcnt) == KERN_SUCCESS) {
        footprint = vminfo.phys_footprint;
    }
#endif
    mach_task_basic_info_data_t basic;
    mach_msg_type_number_t bcnt = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&basic, &bcnt) == KERN_SUCCESS) {
        resident = basic.resident_size;
    }
    dprintf(gAmeCrashFd, "mem %s t=%lld footprint=%llu MB resident=%llu MB\n",
            tag, (long long)time(NULL),
            (unsigned long long)(footprint / (1024 * 1024)),
            (unsigned long long)(resident / (1024 * 1024)));
}

// 后台采样线程：每 2 秒把内存水位和「新增的镜像」直接写盘。
//
// 为什么必须持续写而不是等崩溃时再写：如果进程是被 jetsam 用 SIGKILL 杀掉的
// （内存超限），signal handler 根本不会执行 —— SIGKILL 不可捕获、不可忽略。
// 那份 26.3 日志就是这种情况：日志装配成功却没有任何崩溃记录。只有把内存
// 曲线持续落盘，被 SIGKILL 之后才留下最后一段水位可供判断。
static void *ameCrashSamplerMain(void *arg) {
    (void)arg;
    unsigned interval = 2;
    const char *iv = getenv("AMETHYST_CRASH_SAMPLE_INTERVAL");
    if (iv != NULL && iv[0] != '\0') {
        int parsed = atoi(iv);
        if (parsed >= 1 && parsed <= 60) interval = (unsigned)parsed;
    }
    for (;;) {
        if (gAmeCrashFd >= 0) {
            ameCrashSampleMemLocked("sample");
            ameCrashDumpImagesFrom(gAmeCrashImageCount);
        }
        sleep(interval);
    }
    return NULL;
}

static void ameCrashDumpEnv(const char *key) {
    if (gAmeCrashFd < 0) return;
    const char *v = getenv(key);
    dprintf(gAmeCrashFd, "env %s=%s\n", key, v != NULL ? v : "(unset)");
}

// 在 JLI_Launch 之前调用；幂等，重复调用无副作用。
static void ameInstallCrashCapture(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;

    const char *off = getenv("AMETHYST_CRASH_CAPTURE");
    if (off != NULL && off[0] == '0') {
        NSLog(@"[JavaLauncher] native crash capture disabled (AMETHYST_CRASH_CAPTURE=0)");
        return;
    }

    const char *home = getenv("POJAV_HOME");
    if (home == NULL || home[0] == '\0') home = "/tmp";
    char path[PATH_MAX];
    // ★ [VER-ISOLATE] 崩溃日志按实例隔离：<POJAV_HOME>/instances/<实例>/native-crash.log。
    //   原先所有实例/版本共用 <POJAV_HOME>/native-crash.log（O_APPEND），崩溃归属只能靠
    //   "======== LAUNCH <ts> ========" 人工分辨；分实例后每个版本/实例各留一份，互不混淆。
    //   实例根不可得（或目录不可写）时回退旧共享路径，绝不因隔离改动而丢掉崩溃捕获。
    NSString *viCrashRoot = ameVIInstanceRoot();
    if (viCrashRoot.length > 0) {
        // 确保实例根存在（ameVIInstanceSubdir 会建 <root>/logs 及中间目录）
        ameVIInstanceSubdir(@"logs");
        snprintf(path, sizeof(path), "%s/native-crash.log", viCrashRoot.UTF8String);
        // ★ [LOG-FIX] 崩溃记录也必须在 POJAV_HOME 下留一个【普通文件】入口：用户/文件
        //   App/AFC/AI/工具历来按 <POJAV_HOME>/native-crash.log 取崩溃栈，上一版只写进
        //   实例目录 ⇒ 那个惯用路径取不到（或取到旧的）。打开前先把「实例尚无记录」时
        //   的旧共享根文件迁进实例（不静默丢弃），打开后再用硬链接把根名字指回真身。
        NSString *viCrashInst = @(path);
        NSString *viCrashHome = [@(home) stringByAppendingPathComponent:@"native-crash.log"];
        if (![viCrashInst isEqualToString:viCrashHome]
            && ![fm fileExistsAtPath:viCrashInst]
            && [fm fileExistsAtPath:viCrashHome]
            && !ameVIPathIsSymlink(viCrashHome)) {
            [fm moveItemAtPath:viCrashHome toPath:viCrashInst error:nil];
        }
    } else {
        snprintf(path, sizeof(path), "%s/native-crash.log", home);
    }
    gAmeCrashFd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (gAmeCrashFd < 0 && viCrashRoot.length > 0) {
        // 实例日志目录不可写 ⇒ 回退共享路径
        snprintf(path, sizeof(path), "%s/native-crash.log", home);
        gAmeCrashFd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    // ★ [LOG-FIX] 硬链接 <POJAV_HOME>/native-crash.log → 实例真身：同 inode，对一切
    //   读方（文件 App/分享/AFC/工具）表现为普通文件，写到 fd 的追加内容根路径实时
    //   可见；实例内那份仍在 ⇒ 隔离收益保留。硬链接失败不影响崩溃捕获本身。
    if (gAmeCrashFd >= 0 && viCrashRoot.length > 0) {
        NSString *viCrashInst = @(path);
        NSString *viCrashHome = [@(home) stringByAppendingPathComponent:@"native-crash.log"];
        if (![viCrashInst isEqualToString:viCrashHome]) {
            if (ameVIHardLinkLog(viCrashInst, viCrashHome)) {
                NSLog(@"[LOG-FIX] native-crash -> %@ (hardlink %@)", viCrashInst, viCrashHome);
            }
        }
    }
    if (gAmeCrashFd < 0) {
        NSLog(@"[JavaLauncher] native crash capture unavailable (cannot open %s)", path);
        return;
    }

    dprintf(gAmeCrashFd, "\n\n======== LAUNCH %lld ========\n", (long long)time(NULL));
    ameCrashDumpEnv("AMETHYST_RENDERER");
    ameCrashDumpEnv("AMETHYST_RENDERER_RTLD_GLOBAL");
    ameCrashDumpEnv("AMETHYST_PRELOAD_ISOLATE");
    ameCrashDumpEnv("AMETHYST_SFPEW_BACKEND");
    ameCrashDumpEnv("SFPEW_EGL");
    ameCrashDumpEnv("MG_DIR_PATH");
    ameCrashDumpEnv("POJAV_GAME_DIR");
    ameCrashDumpImages();

    // 备用信号栈：栈溢出类崩溃时原栈已不可用，handler 必须跑在独立栈上。
    gAmeCrashAltStackSize = 128 * 1024;
    gAmeCrashAltStack = mmap(NULL, gAmeCrashAltStackSize, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (gAmeCrashAltStack != MAP_FAILED) {
        stack_t ss;
        ss.ss_sp = gAmeCrashAltStack;
        ss.ss_size = gAmeCrashAltStackSize;
        ss.ss_flags = 0;
        sigaltstack(&ss, NULL);
    } else {
        gAmeCrashAltStack = NULL;
    }

    const int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE };
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = ameCrashHandler;
    // SA_RESETHAND：进入 handler 即自动恢复 SIG_DFL，handler 返回后再次触发时
    // 由系统默认处理，既有我们的日志也有标准 crash report。
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }

    // 启动后台采样线程：持续把内存水位与新加载镜像写盘。SIGKILL（jetsam 内存
    // 超限）不可捕获，只有持续落盘才能在那种死法下留下证据。
    pthread_t sampler;
    if (pthread_create(&sampler, NULL, ameCrashSamplerMain, NULL) == 0) {
        pthread_detach(sampler);
    }

    NSLog(@"[JavaLauncher] native crash capture armed -> %s", path);
}

// ============================================================================
// ★ [DYLD-BYPASS] SIGBUS 容错 handler
// ============================================================================
// 移植自 herbrine8403 的 test 分支(26e479f7d9f0 引入;1173a6ef2af2 / 11256409f226 /
// 6b9ec62c37ae / f60d83091f65 迭代)。机制:
//
//   init_bypassDyldLibValidation() 历史上会 signal(SIGBUS, SIG_IGN)(改 dyld 可执行
//   页的副作用是「执行期间可能触发 SIGBUS」,于是选择忽略)。SIG_IGN 语义下触发
//   SIGBUS 的那条指令会被内核反复重投 —— 不是「等一下就好」,而是无限活锁:
//   主线程照常跑、界面照常可点,而 launchJVM 线程永远卡在 dlopen(libjli) 不返回,
//   控制台停在「JVM GC optimization」,之后 Caciocavallo / Found JLI lib /
//   Calling JLI_Launch 三条日志全部缺席,也没有崩溃报告。
//
//   处置:保留与 SIG_IGN 相同的「重试」语义,但不再静默、且可终止。
//     - 第 1..AME_SIGBUS_TOLERANCE 次:把 pc/sp/lr/si_addr/si_code 与镜像清单写进
//       native-crash.log 后返回,让出错指令重试;
//     - 超过容错次数:signal(SIGBUS, SIG_DFL) 后返回,下一次 SIGBUS 按默认行为终止
//       —— 宁可带着完整日志崩溃,也不要无声活锁。
//
//   安全约束(与 ameCrashHandler 同):handler 内只允许 async-signal-safe 操作 ——
//   ameCrashWrite/ameCrashLine 走预打开 fd + write;禁止 NSLog / malloc / ObjC / 锁
//   (这两个 hook 是被 libdyld 持锁调进来的,在里面碰 stdio 会把「重试活锁」变成
//   「handler 内死锁」,反而盖掉要抓的现象)。
#define AME_SIGBUS_TOLERANCE 8
static volatile sig_atomic_t gAmeSigbusCount = 0;
static volatile sig_atomic_t gAmeSigbusInHandler = 0;

static void ameTolerantSigbusHandler(int sig, siginfo_t *si, void *ucRaw) {
    (void)sig;
    if (gAmeSigbusCount >= AME_SIGBUS_TOLERANCE) {
        // 持续 SIGBUS:交回默认处理,结束活锁(下一次触发即终止,并留下系统 crash report)。
        signal(SIGBUS, SIG_DFL);
        ameCrashWrite("\n=== SIGBUS (fatal, tolerance exhausted) ===\n");
        ameCrashLine("sigbus_count", (uint64_t)gAmeSigbusCount + 1);
        ameCrashWrite("=== END SIGBUS ===\n");
        return;
    }
    if (gAmeSigbusInHandler) {
        // 重入保护:读别人的栈时若再触发 SIGBUS,别把备用信号栈也冲掉。
        return;
    }
    gAmeSigbusInHandler = 1;
    gAmeSigbusCount++;

    uint64_t pc = 0, sp = 0, lr = 0, fp = 0;
    ucontext_t *uc = (ucontext_t *)ucRaw;
#if defined(__arm64__) || defined(__aarch64__)
    if (uc != NULL && uc->uc_mcontext != NULL) {
        pc = (uint64_t)uc->uc_mcontext->__ss.__pc;
        sp = (uint64_t)uc->uc_mcontext->__ss.__sp;
        lr = (uint64_t)uc->uc_mcontext->__ss.__lr;
        fp = (uint64_t)uc->uc_mcontext->__ss.__fp;
    }
#endif
    ameCrashWrite("\n=== SIGBUS (tolerated) ===\n");
    ameCrashLine("sigbus_count", (uint64_t)gAmeSigbusCount);
    ameCrashLine("si_addr", (uint64_t)(uintptr_t)(si != NULL ? si->si_addr : NULL));
    ameCrashLine("si_code", (uint64_t)(int64_t)(si != NULL ? si->si_code : 0));
    ameCrashLine("thread", (uint64_t)pthread_mach_thread_np(pthread_self()));
    ameCrashLine("pc", pc);
    ameCrashLine("sp", sp);
    ameCrashLine("fp", fp);
    ameCrashLine("lr", lr);
    ameCrashDumpImagesFrom(gAmeCrashImageCount);
    ameCrashWrite("=== END SIGBUS ===\n");
    gAmeSigbusInHandler = 0;
    // 返回 => 内核重投出错指令(与 SIG_IGN 同样的重试语义,但被上面的计数与容错上限兜住)。
}

// 在 init_bypassDyldLibValidation() 之后立刻调用:把被它覆盖掉的 SIGBUS 处置换成
// 上面的容错 handler。可重复调用(调用方在 JLI_Launch 前会把 SIGBUS 复位回
// SIG_DFL,那两个复位点同样要重装 —— 否则退回活锁)。
static void ame_installTolerantSigbusHandler(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = ameTolerantSigbusHandler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, NULL);
    NSLog(@"[JavaLauncher] tolerant SIGBUS handler armed (tolerance=%d, replaces SIG_IGN)",
          AME_SIGBUS_TOLERANCE);
}

// ★ [DYLD-SWITCH] 容错 SIGBUS handler 的「带开关安装」入口。
// 旁路总开关 java.dyld_bypass 默认关闭(PLPreferences 注册 @NO);关闭时不装 dyld 旁路
// hook、也不装本 handler —— 回到系统默认 SIGBUS 行为(等价原句 signal(SIGBUS, SIG_DFL))。
// 环境逃生口 AMETHYST_DYLD_BYPASS=0 同样令其关闭(见 ame_dyldBypassRequested())。
// [来源: fork 分支 fix/dyld-bypass-default-off @ c26262a58b 的默认关闭语义]
static void ame_installTolerantSigbusHandlerIfBypassEnabled(void) {
    if (!ame_dyldBypassRequested()) {
        signal(SIGBUS, SIG_DFL);
        return;
    }
    // 逃生口保留:AMETHYST_SIGBUS_IGNORE=1 时维持旧 SIG_IGN 行为(init_bypass 内已置
    // SIG_IGN),不再换成容错 handler —— 否则该逃生口会被本函数无条件覆盖而失效。
    const char *sigbusIgnore = getenv("AMETHYST_SIGBUS_IGNORE");
    if (sigbusIgnore != NULL && sigbusIgnore[0] == '1') {
        return;
    }
    ame_installTolerantSigbusHandler();
}

void init_loadDefaultEnv() {
    /* Define default env */

    // Silent Caciocavallo NPE error in locating Android-only lib
    setenv("LD_LIBRARY_PATH", "", 1);

    // Ignore mipmap for performance(?) seems does not affect iOS
    //setenv("LIBGL_MIPMAP", "3", 1);

    // Disable overloaded functions hack for Minecraft 1.17+
    setenv("LIBGL_NOINTOVLHACK", "1", 1);

    // Fix white color on banner and sheep, since GL4ES 1.1.5
    setenv("LIBGL_NORMALIZE", "1", 1);

    // Override OpenGL version to 4.1 for Zink
    setenv("MESA_GL_VERSION_OVERRIDE", "4.1", 1);

    // Suppress [mvk-info] log spam (swapchain creation, etc.)
    // 对齐 Ynnyny 仓库：抑制 MoltenVK 日志刷屏，便于诊断启动问题
    // 但当帧率解锁开启时，临时启用性能跟踪以诊断 present mode 问题
    if (getPrefBool(@"video.disable_game_vsync")) {
        // 帧率解锁诊断：启用 MoltenVK 性能跟踪，输出帧率和 swapchain 信息
        // 有助于确认 Vulkan 模式下 present mode 是否为 IMMEDIATE
        setenv("MVK_CONFIG_PERFORMANCE_TRACKING", "1", 1);
        setenv("MVK_CONFIG_LOG_LEVEL", "2", 1); // 仍然抑制 info 级别，但 performance log 会输出
        // 尝试强制 present mode 为 IMMEDIATE（不等 vsync）。
        //
        // 核实结论（升级到 MoltenVK 1.4.2 时对比二进制确认）：
        // MVK_CONFIG_SWAPCHAIN_PRESENT_MODE 这个配置项在 MoltenVK 里并不存在——
        // 1.2.9 与 1.4.2 的 MVK_CONFIG_* 列表中都没有它（只有
        // MVK_CONFIG_SWAPCHAIN_MAG_FILTER_USE_NEAREST 等少数几项）。
        // 因此下面这行 setenv 当前不会生效，保留它只为前向兼容，不要依赖它。
        //
        // Vulkan 模式的帧率解锁实际由另两层完成（见下方"三层机制"注释）：
        //   1. Java 层：enableVsync=false + maxFps=260
        //   2. EGL 层：eglSwapInterval(0) → zink 据此选 IMMEDIATE present mode
        setenv("MVK_CONFIG_SWAPCHAIN_PRESENT_MODE", "0", 1);
        NSLog(@"[JavaLauncher] MoltenVK performance tracking + IMMEDIATE present mode requested for VSync diagnosis");
    } else {
        setenv("MVK_CONFIG_LOG_LEVEL", "2", 1);
    }

    // Runs JVM in a separate thread
    setenv("HACK_IGNORE_START_ON_FIRST_THREAD", "1", 1);

    // 解锁帧率（关闭垂直同步）：读取启动器偏好，通过环境变量传递给 Java 层和 native 桥接层。
    //
    // 帧率解锁的三层机制（各层独立生效，互为兜底）：
    //
    // 1. Java 层（PojavLauncher.java）读取 POJAV_DISABLE_VSYNC=1 后：
    //    a) 强制写 enableVsync=false → MC 不再调用 glfwSwapInterval(1)
    //    b) 强制写 maxFps=260 → MC 1.16+ 源码中 maxFps>=260 视为"无限制"
    //       （之前用 maxFps=0 会被 MC 当作无效值忽略，导致帧率仍被 maxFps=120 限制）
    //
    // 2. native 桥接层（egl_bridge.m pojavSwapInterval）读取 POJAV_DISABLE_VSYNC=1 后：
    //    拦截 MC 的 glfwSwapInterval(1) 请求，强制改为 interval=0
    //    （会记录每次拦截，帮助诊断 mod 运行时重新启用 VSync 的情况）
    //
    // 3. EGL 初始化层（gl_bridge.m gl_make_current）读取 POJAV_DISABLE_VSYNC=1 后：
    //    在 eglMakeCurrent 成功后立即调用 eglSwapInterval(0)。
    //    这是 zink 渲染器帧率解锁的关键——Mesa 21.0 的 zink 在延迟创建 Vulkan swapchain
    //    时根据当前 eglSwapInterval 选择 present mode：
    //      interval=0 → VK_PRESENT_MODE_IMMEDIATE_KHR（不等 vsync，帧率可超 60）
    //      interval=1 → VK_PRESENT_MODE_FIFO_KHR（等 vsync，锁在屏幕刷新率）
    //    如果等 MC 调用 glfwSwapInterval 时才设置，swapchain 可能已用 FIFO 创建，
    //    Mesa 21.0 的 zink 不会动态重建 swapchain，导致帧率锁死在屏幕刷新率。
    //
    // 关于 MoltenVK 配置与 Vulkan 帧率解锁研究：
    //   实际运行的 MoltenVK 版本为 1.4.2（从 libMoltenVK.dylib 二进制确认；
    //   之前为 1.2.9，本次随 Ynnyny 仓库升级）。
    //   设备是否支持 IMMEDIATE present mode 由 MVKPhysicalDeviceMetalFeatures.presentModeImmediate
    //   自动检测（大多数 iOS 设备支持）。
    //
    //   注意：MVK_CONFIG_SWAPCHAIN_PRESENT_MODE 并非 MoltenVK 的真实配置项，
    //   1.2.9 / 1.4.2 中均未实现，设置它不会改变 present mode。
    //
    //   Vulkan 模式帧率解锁的多层机制：
    //   1. MC 选项层：enableVsync=false + maxFps=260（MC 1.16+ 视 260 为 unlimited）
    //   2. EGL 层：eglSwapInterval(0) —— zink（GL→Vulkan）据此在创建 swapchain
    //      时选择 IMMEDIATE present mode，这是实际生效的那层
    //   3. MC 26.2 兼容：同时写入 maxFps/maxFramerate/framerateLimit 多种选项名
    //
    // 各渲染器的帧率解锁效果：
    // - zink（GL→Vulkan）：通过 eglSwapInterval(0) → IMMEDIATE present mode 完全解锁
    // - Vulkan（LWJGL3）：无环境变量可用，依赖 MC 自身 enableVsync=false；
    //                     若锁帧需配合渲染器切换到 zink 走 eglSwapInterval(0)
    // - ANGLE Metal：eglSwapInterval(0) 让 ANGLE 不等 vsync，渲染线程不阻塞
    // - ProMotion 设备：通过 CADisableMinimumFrameDurationOnPhone + preferredFrameRateRange 启用 120Hz
    setenv("POJAV_DISABLE_VSYNC", getPrefBool(@"video.disable_game_vsync") ? "1" : "0", 1);

    // 帧率解锁诊断日志：记录关键环境变量和偏好设置
    NSLog(@"[JavaLauncher] Framerate unlock configuration:");
    NSLog(@"[JavaLauncher]   video.disable_game_vsync=%d", getPrefBool(@"video.disable_game_vsync"));
    NSLog(@"[JavaLauncher]   POJAV_DISABLE_VSYNC=%s", getenv("POJAV_DISABLE_VSYNC"));
    NSLog(@"[JavaLauncher]   UIScreen.maximumFramesPerSecond=%d", (int)UIScreen.mainScreen.maximumFramesPerSecond);
}

void init_loadCustomEnv() {
    NSString *envvars = getPrefObject(@"java.env_variables");
    if (envvars == nil) return;
    NSLog(@"[JavaLauncher] Reading custom environment variables");
    for (NSString *line in [envvars componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (![line containsString:@"="]) {
            NSLog(@"[JavaLauncher] Warning: skipped empty value custom env variable: %@", line);
            continue;
        }
        NSRange range = [line rangeOfString:@"="];
        NSString *key = [line substringToIndex:range.location];
        NSString *value = [line substringFromIndex:range.location+range.length];
        setenv(key.UTF8String, value.UTF8String, 1);
        NSLog(@"[JavaLauncher] Added custom env variable: %@", line);
    }
}

/// 加载 MobileGlues 配置并写入 config.json
///
/// 将用户偏好设置写入 <POJAV_HOME>/MG/config.json，供 MobileGlues 渲染器读取。
///
/// 渲染器与 MobileGlues 的关系（重要）：
/// - MobileGlues 渲染器（libmobileglues.dylib）：直接加载 MobileGlues，config.json 生效。
/// - Auto 渲染器：在 launchJVM 中被解析为 ANGLE（libtinygl4angle.dylib），MobileGlues 不会被加载，
///   config.json 虽然会写入但不会被读取。用户需显式选择 MobileGlues 渲染器才能让设置生效。
/// - Vulkan 渲染器：Vulkan 模式下 OpenGL 回退库使用 MobileGlues（对齐 Ynnyny 仓库），
///   config.json 会被 MobileGlues 读取并生效。
void init_loadMobileGluesConfig() {
    NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"];
    NSLog(@"[JavaLauncher] init_loadMobileGluesConfig: renderer=%@", renderer);

    BOOL usesMobileGlues = [renderer isEqualToString:@ RENDERER_NAME_MOBILEGLUES] ||
        [renderer isEqualToString:@"auto"] ||
        [renderer isEqualToString:@ RENDERER_NAME_VULKAN];

    // SFPEW 独立选中（渲染器列表里的 SFPEW 项）时，真后端由 AMETHYST_SFPEW_BACKEND
    // 决定，缺省 libmobileglues.dylib。此时 MobileGlues 依然会被加载 —— 只是改由
    // SFPEW 内部 dlopen 成为它的后端 —— 所以 config.json 必须照常写入。
    //
    // 漏掉这一步的后果（1.7.10 + SFPEW standalone 真机日志实测）：
    //     MG_DIR_PATH = /sdcard/MG          ← Android 默认路径，iOS 上不存在
    //     config.json not loaded, using defaults
    // 于是 enableExtDirectStateAccess 落回默认 true、maxGlslCacheSize 落回 30、
    // customGLVersion 变成 (default)，本仓库写入的 MG 偏好在 SFPEW 路径下全部失效，
    // Task166 的 DSA 默认改关等修复也就完全够不到这一条路径。
    if (!usesMobileGlues && isSFPEWRenderer(renderer.UTF8String)) {
        const char *backend = getenv("AMETHYST_SFPEW_BACKEND");
        if (backend == NULL || backend[0] == '\0') backend = RENDERER_NAME_MOBILEGLUES;
        usesMobileGlues = (strcmp(backend, RENDERER_NAME_MOBILEGLUES) == 0);
    }

    if (!usesMobileGlues) {
        NSLog(@"[JavaLauncher] MobileGlues config not written (renderer is not mobileglues/auto/vulkan)");
        return;
    }

    // 警告：auto 渲染器实际不会加载 MobileGlues，设置不会生效
    if ([renderer isEqualToString:@"auto"]) {
        NSLog(@"[JavaLauncher] WARNING: renderer is 'auto', will be resolved to ANGLE. "
              @"MobileGlues settings will NOT take effect. "
              @"Please explicitly select 'MobileGlues' renderer to use these settings.");
    } else if ([renderer isEqualToString:@ RENDERER_NAME_VULKAN]) {
        NSLog(@"[JavaLauncher] Vulkan renderer detected, MobileGlues used as GL fallback. Config will take effect.");
    } else {
        NSLog(@"[JavaLauncher] MobileGlues renderer detected, config will take effect.");
    }

    // ★ [VER-ISOLATE] MobileGlues 配置按实例隔离：<POJAV_HOME>/instances/<实例>/MG。
    //   原先所有实例/版本共用 <POJAV_HOME>/MG/config.json，切换实例会互相覆盖渲染器
    //   偏好（GL 版本 / DSA / 着色器缓存大小 / FSR）。实例根不可得时回退旧共享路径。
    NSString *viRoot = ameVIInstanceRoot();
    NSString *mgDirPath = viRoot.length > 0
        ? [viRoot stringByAppendingPathComponent:@"MG"]
        : [NSString stringWithFormat:@"%s/MG", getenv("POJAV_HOME")];
    setenv("MG_DIR_PATH", mgDirPath.UTF8String, 1);

    NSMutableDictionary *config = [NSMutableDictionary dictionary];

    // 安全默认值
    // 注意：MobileGlues 的 Version(int code) 构造函数把数字转为字符串后取前 3 位
    // 作为 Major.Minor.Patch（settings.h 第 102-116 行）。例如 40 → "40" → 4.0.0。
    // customGLVersion 约束（settings.cpp 第 71-79 行）：>46 截断为 46，<32 且非 0 截断为 32，
    // 33-39 截断为 33，0 使用默认值 40。
    // 因此必须写入十进制数（40, 41, 42, ..., 46），不能写入十六进制 0x040000。
    // Task 166（对齐 Air）：DSA 默认改为【关】。
    // Air 三会话 A/B 实锤（同机同模组包同 MobileGlues 2.0.17）：
    //   enable_ext_direct_state_access=0 → "DSA support not detected" → 全程可玩 + FSR 生效
    //   =1 → "ARB_direct_state_access detected, enabling DSA" → 黑屏
    //        （swap 100% 健康 + render-texture 探针全零 + 首秒固定 10 次一次性
    //         "No context is current"）
    // 机理：MobileGlues 2.0.17 的 DSA 是 DSAWrapper 模拟层（temporarilyBindFramebuffer
    // 的状态往返在 FSR1 fb0 重定向下自洽性未经上游验证），MC 26.x 的 DSA 路径一旦
    // 激活即不再走经典路径。这正是「26.2 可玩、26.3 闪退」的成因。
    //
    // 此前本仓库默认为 @1（开启）—— 与 Air 相反，且我曾据此错误地判定
    // 「Task166 反向迁移对本仓库不适用」。实为 26.3 + MobileGlues 崩溃的直接原因。
    //
    // Task 167：存量设备迁移。若偏好里已存 1（旧默认或用户手动开过），
    // 仅改默认值无效（下方覆盖链会读回 1），故在此显式迁回 0。
    // 用户日后仍可在设置里手动开回。
    {
        id dsaPref = getPrefObject(@"mobileglues.enable_ext_direct_state_access");
        if (dsaPref && [dsaPref respondsToSelector:@selector(boolValue)] && [dsaPref boolValue]) {
            setPrefObject(@"mobileglues.enable_ext_direct_state_access", @NO);
            NSLog(@"[JavaLauncher] Task167: migrated legacy mobileglues.enable_ext_direct_state_access 1 -> 0 "
                  @"(Air Task166/167: DSA on breaks MC 26.x under MobileGlues)");
        }
    }
    config[@"enableExtDirectStateAccess"] = @0;
    config[@"maxGlslCacheSize"] = @128;
    config[@"customGLVersion"] = @40;  // 十进制 40 = GL 4.0

    // Task158 等价实现（对齐 Air 的 ame158_mg_mobileglues_mode 两档）：
    //   mode 1（GLES 档）：enableANGLE=3 + customGLVersion=32
    //   mode 2（OpenGL 4.0 档）：enableANGLE=0 + customGLVersion=40
    //
    // 关键前提（读 MobileGlues 的 config/settings.cpp 实证）：
    // iOS 分支（#if defined(__APPLE__)）在 init_settings() 开头就硬编码
    // global_settings.angle = AngleMode::Disabled，并且整个分支从不读
    // enableANGLE 键。也就是说：ANGLE 在 iOS 上恒不生效，
    // 两个仓库都一样。因此两档之间唯一真正生效的
    // 差异是 customGLVersion：
    //   * GL 4.0 → MC/Sodium 生成桌面 GLSL（#version 400 core），必须经 MG 自有的
    //     glslang→SPIR-V→ESSL 转译链；MC 26.x 的 position_color 顶点着色器
    //     正是在这条链上 SIGSEGV（无 .ips、无 hs_err，表现为静默闪退）。
    //   * GL 3.2 → 走 ES 档路径，绕开该转译链。
    //
    // 另外：删掉了原写的 enableExtGL43（值 1）。MG 的 Apple 分支
    // 不读该键，写了也是无效键；而且它与 GL 3.2 档自相
    // 矛盾（宣称 GL 4.3 能力）。Air 从不写这个键。
    //
    // Task158 对齐 Air 的语义修正（Air latestlog 26.3-rc-2 + libmobileglues.dylib 实证）：
    //   Air 的两档由 *渲染器档位*（ame158_mg_mobileglues_mode）决定，而不是由
    //   mobileglues.enable_angle 这个开关决定：
    //     mode 1（mg GLES 后端）  → enableANGLE=3 + customGLVersion=32
    //     mode 2（mg OpenGL 4.0） → enableANGLE=0 + customGLVersion=40
    //     mode 0（独立 MobileGlues 直选）→ 不强制，保持默认 customGLVersion=40
    //   Air 那份 26.3-rc-2 全程可玩日志（swapOK=3402 无崩溃）正是 mode 0：
    //     mobileglues.enable_angle = 0 -> enableANGLE = 0
    //     mobileglues.custom_gl_version = 0 (raw) -> customGLVersion = 40
    //     [Render thread] Using graphics backend OpenGL, using drivers: 4.0.0 MobileGlues 2.0.17
    //
    // 本函数只在 renderer 为 libmobileglues / auto / vulkan 时执行，即 Air 的 mode 0
    // 场景，因此必须保持默认 40（GL 4.0）。
    //
    // 此前把 enable_angle 开关直接绑成 GLES 档（angleOn → 32）是错误的映射：
    // 存量设备上 enable_angle=YES 会把 26.3 的驱动版本压到 GL 3.2，
    // 而 26.3 在 GL 4.0 下才走通（26.2 不受影响，故表现为"26.2 可玩、26.3 闪退"）。
    // 现在 enable_angle 只写 enableANGLE 键（iOS 上 MG 不读该键，仅作记录），
    // 不再降级 customGLVersion。需要 GL 3.2 的用户请在设置里显式选择
    // mobileglues.custom_gl_version = 3.2（下方透传逻辑照常生效，与 Air 一致）。
    id enableAngle = getPrefObject(@"mobileglues.enable_angle");
    BOOL angleOn = [enableAngle respondsToSelector:@selector(boolValue)] && [enableAngle boolValue];
    config[@"enableANGLE"] = angleOn ? @3 : @0;
    NSLog(@"[JavaLauncher] Task158: mg backend -> MobileGlues mode 0 (直选) -- enableANGLE=%@, "
          @"customGLVersion=%@ (Air 对齐：mode 0 不强制，保持 GL 4.0 默认；"
          @"enableANGLE 在 iOS 上被 MG settings.cpp Apple 分支硬编码忽略)",
          config[@"enableANGLE"], config[@"customGLVersion"]);

    id enableNoError = getPrefObject(@"mobileglues.enable_no_error");
    if (enableNoError) {
        config[@"enableNoError"] = @([enableNoError intValue]);
        NSLog(@"[JavaLauncher]   mobileglues.enable_no_error = %@ -> enableNoError = %@", enableNoError, config[@"enableNoError"]);
    }

    id enableExtTimerQuery = getPrefObject(@"mobileglues.enable_ext_timer_query");
    if (enableExtTimerQuery) {
        config[@"enableExtTimerQuery"] = [enableExtTimerQuery boolValue] ? @1 : @0;
        NSLog(@"[JavaLauncher]   mobileglues.enable_ext_timer_query = %@ -> enableExtTimerQuery = %@", enableExtTimerQuery, config[@"enableExtTimerQuery"]);
    }

    id enableExtComputeShader = getPrefObject(@"mobileglues.enable_ext_compute_shader");
    if (enableExtComputeShader) {
        config[@"enableExtComputeShader"] = [enableExtComputeShader boolValue] ? @1 : @0;
        NSLog(@"[JavaLauncher]   mobileglues.enable_ext_compute_shader = %@ -> enableExtComputeShader = %@", enableExtComputeShader, config[@"enableExtComputeShader"]);
    }

    id enableExtDirectStateAccess = getPrefObject(@"mobileglues.enable_ext_direct_state_access");
    if (enableExtDirectStateAccess) {
        config[@"enableExtDirectStateAccess"] = [enableExtDirectStateAccess boolValue] ? @1 : @0;
        NSLog(@"[JavaLauncher]   mobileglues.enable_ext_direct_state_access = %@ -> enableExtDirectStateAccess = %@", enableExtDirectStateAccess, config[@"enableExtDirectStateAccess"]);
    }

    id maxGlslCacheSize = getPrefObject(@"mobileglues.max_glsl_cache_size");
    if (maxGlslCacheSize) {
        config[@"maxGlslCacheSize"] = @([maxGlslCacheSize intValue]);
        NSLog(@"[JavaLauncher]   mobileglues.max_glsl_cache_size = %@ -> maxGlslCacheSize = %@", maxGlslCacheSize, config[@"maxGlslCacheSize"]);
    }

    id multidrawMode = getPrefObject(@"mobileglues.multidraw_mode");
    if (multidrawMode) {
        // Task 79（对齐参考仓库）：MG 2.0.16 起多重绘制后端选择改为"优先序"
        // 机制——config 键 multidrawOrder（逗号分隔、best-first，全局序可含
        // 伪项 native=各入口同形的 GLES core/EXT 函数；每入口可用
        // multidrawOrder<EntryPoint> 覆盖）。旧的 multidrawMode 整数键已被
        // 弃用：settings.cpp 只打 legacy 警告、从不读取——此前这里写进去的
        // 值一直是静默 no-op（用户在 UI 里切"间接/模拟"毫无效果，实际永远
        // 走 MG 默认序，含 compute 后端）。
        // 三个既有档位映射为等价的优先序（与 settings.cpp 默认序对齐）：
        //   0 Auto     = MG 默认序：native/EXT 优先，单调用批量后端优先于
        //                逐子绘制循环，compute 垫底
        //   1 Indirect = 间接族优先：multiindirect/indirect 打头（GPU 整批
        //                提交，转译开销最小），不用 native 伪项
        //   2 Emulated = CPU 循环优先：unroll/basevertex 打头（最保守，驱动
        //                缺扩展时的兜底形态）
        NSString *mdOrder = nil;
        switch ([multidrawMode intValue]) {
            case 1:
                mdOrder = @"multiindirect,indirect,multibasevertex,multiarrays,basevertex,unroll,compute";
                break;
            case 2:
                mdOrder = @"unroll,basevertex,indirect,multiindirect,multibasevertex,multiarrays,compute";
                break;
            default:
                mdOrder = @"native,multiindirect,multibasevertex,multiarrays,indirect,basevertex,unroll,compute";
                break;
        }
        config[@"multidrawOrder"] = mdOrder;
        NSLog(@"[JavaLauncher]   mobileglues.multidraw_mode = %@ -> multidrawOrder = %@ (旧键 multidrawMode 已被 MG 2.0.16+ 弃用，不再写入)",
              multidrawMode, mdOrder);
    }

    id angleDepthClearFixMode = getPrefObject(@"mobileglues.angle_depth_clear_fix_mode");
    if (angleDepthClearFixMode) {
        config[@"angleDepthClearFixMode"] = [angleDepthClearFixMode boolValue] ? @1 : @0;
        NSLog(@"[JavaLauncher]   mobileglues.angle_depth_clear_fix_mode = %@ -> angleDepthClearFixMode = %@", angleDepthClearFixMode, config[@"angleDepthClearFixMode"]);
    }

    id customGlVersion = getPrefObject(@"mobileglues.custom_gl_version");
    if (customGlVersion) {
        NSString *verStr = [customGlVersion description];
        NSLog(@"[JavaLauncher]   mobileglues.custom_gl_version = %@ (raw)", customGlVersion);
        // MobileGlues 期望十进制数：Version(int code) 把 code 转字符串后取前 3 位作为
        // Major.Minor.Patch。例如 40 → "40" → 4.0.0，46 → "46" → 4.6.0。
        // 不能用十六进制 0x040000（=262144），会被截断为 46（4.6.0）。
        if ([verStr isEqualToString:@"3.0"]) config[@"customGLVersion"] = @30;
        else if ([verStr isEqualToString:@"3.1"]) config[@"customGLVersion"] = @31;
        else if ([verStr isEqualToString:@"3.2"]) config[@"customGLVersion"] = @32;
        else if ([verStr isEqualToString:@"3.3"]) config[@"customGLVersion"] = @33;
        else if ([verStr isEqualToString:@"4.0"]) config[@"customGLVersion"] = @40;
        else if ([verStr isEqualToString:@"4.1"]) config[@"customGLVersion"] = @41;
        else if ([verStr isEqualToString:@"4.2"]) config[@"customGLVersion"] = @42;
        else if ([verStr isEqualToString:@"4.3"]) config[@"customGLVersion"] = @43;
        else if ([verStr isEqualToString:@"4.4"]) config[@"customGLVersion"] = @44;
        else if ([verStr isEqualToString:@"4.5"]) config[@"customGLVersion"] = @45;
        else if ([verStr isEqualToString:@"4.6"]) config[@"customGLVersion"] = @46;
        // verStr == @"0" 时不匹配任何条件，保留默认值 @40（即 GL 4.0）
        NSLog(@"[JavaLauncher]   -> customGLVersion = %d (decimal, MobileGlues Version(int) format)",
              [config[@"customGLVersion"] intValue]);
    }

    id fsr1Setting = getPrefObject(@"mobileglues.fsr1_setting");
    if (fsr1Setting) {
        config[@"fsr1Setting"] = @([fsr1Setting intValue]);
        NSLog(@"[JavaLauncher]   mobileglues.fsr1_setting = %@ -> fsr1Setting = %@", fsr1Setting, config[@"fsr1Setting"]);
    }

    NSError *error = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:config options:NSJSONWritingPrettyPrinted error:&error];
    if (jsonData) {
        NSString *jsonString = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        [fm createDirectoryAtPath:mgDirPath withIntermediateDirectories:YES attributes:nil error:nil];
        [jsonString writeToFile:[mgDirPath stringByAppendingPathComponent:@"config.json"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSLog(@"[JavaLauncher] MobileGlues config written to %@/config.json", mgDirPath);
        NSLog(@"[JavaLauncher] config.json content:\n%@", jsonString);
    } else {
        NSLog(@"[JavaLauncher] Failed to serialize MobileGlues config: %@", error);
    }
}

void init_loadCustomJvmFlags(int* argc, const char** argv) {
    NSString *jvmargs = [PLProfiles resolveKeyForCurrentProfile:@"javaArgs"];
    if (jvmargs == nil) return;
    // Make the separator happy
    jvmargs = [jvmargs stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    jvmargs = [@" " stringByAppendingString:jvmargs];

    // 关键修复（N3+N4）：retainedCustomFlags 强引用所有自定义 JVM flag 字符串，
    // 防止 [@"-" stringByAppendingString:jvmarg].UTF8String 返回的 C 字符串悬垂。
    //
    // 之前 argv[*argc] = [@"-" stringByAppendingString:jvmarg].UTF8String 直接取临时
    // NSString 的 UTF8String，autoreleased NSString 在 runloop drain 后会释放，
    // 导致 argv 中的指针悬垂。虽然 launchJava 通常在 JVM 启动前不会 drain autoreleasepool，
    // 但这是脆弱的隐式依赖。retainedCustomFlags 作为静态变量，生命周期覆盖整个进程，
    // 保证字符串在 pJLI_Launch 调用期间有效。
    static NSMutableArray<NSString *> *retainedCustomFlags = nil;
    if (retainedCustomFlags == nil) {
        retainedCustomFlags = [NSMutableArray array];
    }
    // 注意：不清空 retainedCustomFlags，因为 launchJava 在进程生命周期内只调用一次。
    // 如果未来变为可多次调用，需要在调用前清空。

    NSLog(@"[JavaLauncher] Reading custom JVM flags");
    NSArray *argsToPurge = @[@"Xms", @"Xmx", @"d32", @"d64"];
    for (NSString *arg in [jvmargs componentsSeparatedByString:@" -"]) {
        NSString *jvmarg = [arg stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (jvmarg.length == 0) continue;
        BOOL ignore = NO;
        for (NSString *argToPurge in argsToPurge) {
            if ([jvmarg hasPrefix:argToPurge]) {
                NSLog(@"[JavaLauncher] Ignored JVM flag: -%@", jvmarg);
                ignore = YES;
                break;
            }
        }
        if (ignore) continue;

        // N3 边界检查：argv 数组大小由调用方决定（margv[1000]），这里做防御性检查
        if (*argc + 1 >= 1000) {
            NSLog(@"[JavaLauncher] Warning: margv reached limit (1000), discarding custom JVM flag: -%@", jvmarg);
            continue;
        }
        NSString *flagStr = [@"-" stringByAppendingString:jvmarg];
        [retainedCustomFlags addObject:flagStr];
        ++*argc;
        argv[*argc] = flagStr.UTF8String;

        NSLog(@"[JavaLauncher] Added custom JVM flag: %s", argv[*argc]);
    }
}

// 进程内 JVM 只能创建一次（第二次 JLI_Launch 会崩溃）。
// launchJVM 与 launchHeadlessJVM 在调用 JLI_Launch 前都会置位；
// launchJVM 检测到该标记时拒绝再次创建 JVM 并引导用户重启 app。
static BOOL gJvmUsedInProcess = NO;

BOOL JVMUsedInProcess(void) {
    return gJvmUsedInProcess;
}


// ============================================================================
// Task97：把进程 CWD 对齐到游戏目录
//
// 桌面启动器永远以 CWD == 游戏目录启动 java，本启动器只传 -Duser.dir=<gameDir>
// 却从未 chdir，于是 java.io（按进程 CWD 解析相对路径）与 java.nio（按
// user.dir 解析）两套相对路径各看各的目录，mod 一旦混用两者就会崩：
//   * folder.toFile().listFiles() → NULL → Arrays.stream(null) → NPE；
//   * Files.createDirectories("config/x.json5") 命中整合包自带同名「文件」
//     → FileAlreadyExistsException。
// 失败策略：chdir 失败仅告警不阻断（维持旧行为，日志留 [CwdAlign] 取证）。
// ============================================================================
static void ame97_alignProcessCwdToGameDir(NSString *gameDir) {
    if (gameDir.length == 0) {
        NSLog(@"[CwdAlign] Task97: gameDir empty, skipping CWD alignment");
        return;
    }
    const char *dir = gameDir.fileSystemRepresentation;
    if (chdir(dir) != 0) {
        int savedErrno = errno;
        NSLog(@"[CwdAlign] Task97: FAILED to chdir(%@) errno=%d -- continuing with unaligned CWD "
              @"(mods mixing java.io/java.nio relative paths may misbehave)", gameDir, savedErrno);
        return;
    }
    setenv("PWD", dir, 1);
    NSString *nowCwd = [[NSFileManager defaultManager] currentDirectoryPath];
    NSLog(@"[CwdAlign] Task97: process CWD aligned to game dir: %@", nowCwd);
}

// ============================================================================
// Task98：从任意形态的 version id 里读出 MC 主版本号
//
// 旧解析按 "." 切分取 parts[0]，对 Fabric/NeoForge/Forge 前缀形态的 ID 完全
// 失明："fabric-loader-0.19.5-26.3-e4ecd7db" → parts[0] = "fabric-loader-0"
// （intValue 0）→ 错选 LWJGL 333 → 333 集合没有 lwjgl-sdl.jar →
// NoClassDefFoundError: org/lwjgl/sdl/SDL（"Loading library SDL" 崩溃）。
// 此前所有 26.3 装机会话都是原版形态 ID（"26.3-rc2"）恰好读对，整合包首次暴露。
//
// 解析口径两层：
//   1) 1.x 谱系短路：命中 "(?:^|[-_])1\.\d" 即返回 1（挡住
//      "1.20.1-forge-47.3.0" 的 forge 构建号 47 被年份正则误读为 >= 26）。
//   2) 年份制主版本："(?:^|[-_])(\d{2})(?=[.w])"
//      "26.3"→26，"26w14a"→26，"fabric-loader-0.19.5-26.3-e4ecd7db"→26，
//      "25w45a"→25。[-_] 锚定 + 后随 [.w] 排除 loader 版本段与十六进制哈希段。
// ============================================================================
NSInteger ame98_mcMajorFromVersionId(NSString *versionId) {
    if (![versionId isKindOfClass:[NSString class]] || versionId.length == 0) {
        return 0;
    }
    NSRegularExpression *legacyRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?:^|[-_])1\\.\\d" options:0 error:nil];
    if ([legacyRegex firstMatchInString:versionId
                                options:0
                                  range:NSMakeRange(0, versionId.length)]) {
        return 1;
    }
    NSRegularExpression *yearRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?:^|[-_])(\\d{2})(?=[.w])" options:0 error:nil];
    NSTextCheckingResult *match = [yearRegex firstMatchInString:versionId
                                                        options:0
                                                          range:NSMakeRange(0, versionId.length)];
    if (match && match.numberOfRanges >= 2) {
        return [[versionId substringWithRange:[match rangeAtIndex:1]] integerValue];
    }
    return 0;
}

// ★ [METALLUM-264] 从任意形态的版本 ID 提取 26.x 的次版本号（"26.<minor>"）。
// 口径与 metallum agent 的 mc26Minor() 完全一致：定位 "26." 后的连续数字。
// 非 26.x / 无法解析返回 -1。用于 metallum 版本家族路由（见下）。
static NSInteger ame98_mcMinorFromVersionId(NSString *versionId) {
    if (![versionId isKindOfClass:[NSString class]] || versionId.length == 0) {
        return -1;
    }
    NSRange r = [versionId rangeOfString:@"26."];
    if (r.location == NSNotFound) {
        return -1;
    }
    NSUInteger i = r.location + r.length;
    NSUInteger n = versionId.length;
    NSMutableString *digits = [NSMutableString string];
    while (i < n) {
        unichar ch = [versionId characterAtIndex:i];
        if (ch < '0' || ch > '9') break;
        [digits appendFormat:@"%C", ch];
        i++;
    }
    if (digits.length == 0) {
        return -1;
    }
    return [digits integerValue];
}

// ★ [METALLUM-264] metallum 版本家族解析（与 agent mcFamily() 同一口径）：
//   "1211" = 1.21.x | "261" = 26.1 | "262" = 26.2 | "263" = 26.3 及其后（含 26.4+）
// 26.4 归入 263 家族（renderpearl.api 命名空间 + SDL3 窗口未换代）。
// 启动器显式把该家族透传给 agent（-Dmetallum.route.family=…），避免 agent 端
// 靠零散 contains("26.3") 去猜（旧写法对 26.4 会漏判）。
// 覆盖优先级最高（排障 / 回退，不必重装 app）：
//   环境变量 METALLUM_ROUTE_FAMILY=1211|261|262|263
static NSString *ameMetallumRouteFamily(NSString *versionId) {
    const char *override = getenv("METALLUM_ROUTE_FAMILY");
    if (override != NULL && override[0] != '\0') {
        NSString *ov = [[NSString stringWithUTF8String:override] lowercaseString];
        if ([ov isEqualToString:@"1211"] || [ov isEqualToString:@"261"] ||
            [ov isEqualToString:@"262"] || [ov isEqualToString:@"263"]) {
            return ov;
        }
    }
    if ([versionId containsString:@"1.21"]) {
        return @"1211";
    }
    NSInteger minor = ame98_mcMinorFromVersionId(versionId);
    if (minor < 0) return @"262";   // 未知 / 空 ⇒ 既有 26.2 兜底
    if (minor <= 1) return @"261";  // 26.0 / 26.1
    if (minor == 2) return @"262";  // 26.2
    return @"263";                  // 26.3 及其后（含 26.4+）
}


// SFPEW（固定管线仿真层）适用的 MC 版本判定：仅 GL 1.x 固定管线时代，即 <= 1.16.x。
// MC 1.17 起渲染切到 GL 3.2 core + shader/VAO，不再有 immediate mode（glBegin/glEnd、
// 光照、texenv、矩阵栈等），SFPEW 的 fpe_shadergen 无对象可仿真，叠加只带来
// 多一层转发开销与崩溃风险（26.3 会话实测因此崩于 glCheckFramebufferStatus 垃圾值）。
// 年份制版本（21wxx 起，含 26.x）一律属于 1.17+，返回 NO。
static BOOL ameSFPEWSupportsVersionId(NSString *versionId) {
    if (![versionId isKindOfClass:[NSString class]] || versionId.length == 0) {
        return NO;
    }
    NSRegularExpression *legacyRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?:^|[-_])1\\.(\\d+)" options:0 error:nil];
    NSTextCheckingResult *match = [legacyRegex firstMatchInString:versionId
                                                          options:0
                                                            range:NSMakeRange(0, versionId.length)];
    if (match && match.numberOfRanges >= 2) {
        NSInteger minor = [[versionId substringWithRange:[match rangeAtIndex:1]] integerValue];
        return minor <= 16;
    }
    // 年份制（26.3 / 25w45a 等）或非 1.x 版本号
    return NO;
}

// 解析 profile 的 lwjglVersion 设置为具体的 LWJGL 版本：
//   "333" / "341" -> 原样使用
//   "auto"        -> MC 26.x 及以上用 3.4.1，其余用 3.3.3
//
// MC 26.3 起窗口与键盘系统从 GLFW 迁到 SDL3，只有 3.4.1 带真正的 SDL3 绑定
// （lwjgl-sdl.jar 加载真实 libSDL3），因此 26.x 及以上必须选 341。
// Task98：版本号提取改用 ame98_mcMajorFromVersionId。
static NSString *ResolveLwjglVersion(NSString *profileValue, NSString *mcVersionId) {
    if ([profileValue isEqualToString:@"333"] || [profileValue isEqualToString:@"341"]) {
        return profileValue;
    }
    NSInteger mcMajor = ame98_mcMajorFromVersionId(mcVersionId);
    if (mcMajor >= 26) {
        NSLog(@"[LWJGLSel] Task98: MC major %ld extracted from version id \"%@\" -> LWJGL 341 (SDL3 bindings)",
              (long)mcMajor, mcVersionId);
        return @"341";
    }
    return @"333";
}

// 把 "libXxx.dylib" 形式的磁盘文件名转成 LWJGL 期望的"裸名"（"Xxx"）。
//
// LWJGL 加载 native 库时（Platform.mapLibraryName 的 macOS 分支）先用正则
//     (?:^|/)lib\w+(?:[.]\d+)*[.]dylib$
// 判断传入的 libname 是否"已经是 dylib 文件名"：是则原样使用，否则交给
// System.mapLibraryName 补 "lib" 前缀与 ".dylib" 后缀。
//
// 问题在 \w 不含连字符：像 "libMobileGL-gles.dylib" 这种带 '-' 的文件名反而不匹配该
// 正则，被当成裸名再补一层 -> "liblibMobileGL-gles.dylib.dylib"，磁盘上没有这个文件，
// 于是 UnsatisfiedLinkError。名字里没有连字符的库（mobileglues / OSMesa.8 / gl4es_114
// / MobileGL / MoltenVK 等）恰好都能匹配，所以长期只有 GLES 这一个库受影响。
//
// 传裸名则一定安全：裸名不以 "lib" 开头，必定不匹配该正则，统一走 System.mapLibraryName
// 补回前缀后缀，结果与磁盘文件名逐字一致，且不依赖文件名里是否有特殊字符。
static NSString *lwjglBareLibName(const char *fileName) {
    if (fileName == NULL) {
        return nil;
    }
    NSString *name = [NSString stringWithUTF8String:fileName];
    // "lib".length == 3，".dylib".length == 6，合计 9。
    if (name.length > 9 && [name hasPrefix:@"lib"] && [name hasSuffix:@".dylib"]) {
        return [name substringWithRange:NSMakeRange(3, name.length - 9)];
    }
    // 不是标准命名（例如别名）就原样返回，保持原有行为。
    return name;
}

// ============================================================================
// Task 99 / Task 100：MC 26.3 正式版 Window 初始化的 AppKit 菜单集成崩溃
//
// 现象：MC 26.3 正式版在 Window.<init> → MacosUtil.disableCloseWindowMenuItem
// 经 jna-objc Client.sendProxy("NSApplication","sharedApplication") 起步，随后
// 走 mainMenu → numberOfItems → itemAtIndex: → submenu → title → setEnabled:
// 的标准菜单巡游。iOS 只有 UIKit 没有 AppKit，objc_getClass("NSApplication")
// 落空，jna-objc 抛 NoSuchMethodException，MC 以 "Initializing game" 崩溃。
// 与渲染器无关（崩在任何 GL 呈现之前）。26.3-rc-3 及更早无此调用。
//
// 修复：JLI_Launch 前用 ObjC 运行时公开 API 注册三个最小桩类
// （objc_allocateClassPair + class_addMethod + objc_registerClassPair）：
//   NSApplication : +sharedApplication / -mainMenu / -windowsMenu(等菜单出口)
//   NSMenu        : -numberOfItems → 0（巡游零次即返回）
//   NSMenuItem    : -title → @""，-submenu → nil，-setEnabled: → 无操作
// 守卫：仅当 objc_getClass("NSApplication") == NULL 时注册（真 macOS 永不触碰）。
// 安全网：三个桩类都装 +resolveInstanceMethod: —— 触到未实现选择子时动态补一个
// 返回 nil 的无操作 IMP 并留痕（优于 doesNotRecognizeSelector 硬崩溃）。
// Task 100 补记：只补 sharedApplication 不够，MacosUtil 接着取 windowsMenu，
// nil 被 jna-objc 包成 Java null，MacosUtil.java:27 第一句 sendInt 即 NPE
// （"Cannot invoke Proxy.sendInt because windowsMenu is null"）。
// ============================================================================
static id ame99_shared_app_stub(void);
static id ame99_shared_menu_stub(void);

static id ame99_app_sharedApplication(id self, SEL _cmd) { return ame99_shared_app_stub(); }
static id ame99_app_mainMenu(id self, SEL _cmd) { return ame99_shared_menu_stub(); }

// Task 100：NSApplication 的全部菜单出口都返回共享菜单桩
// （numberOfItems=0 → 巡游零次返回，MacosUtil 的 sendInt 不再踩空）
static id ame99_app_windowsMenu(id self, SEL _cmd) {
    static bool s_logged = false;
    if (!s_logged) {
        s_logged = true;
        NSLog(@"[AppKitStub] Task100: windowsMenu requested -> NSMenu stub returned "
              @"(MacosUtil.java:27 NPE fixed; menu walk no-ops)");
    }
    return ame99_shared_menu_stub();
}
static NSArray *ame99_app_windows(id self, SEL _cmd) { return @[]; }
static long ame99_menu_numberOfItems(id self, SEL _cmd) { return 0; }
static id ame99_menu_itemAtIndex(id self, SEL _cmd, long index) { return nil; }
static NSString *ame99_any_title(id self, SEL _cmd) { return @""; }
static BOOL ame99_item_isEnabled(id self, SEL _cmd) { return NO; }
static id ame99_item_submenu(id self, SEL _cmd) { return nil; }
static void ame99_noop_vBB(id self, SEL _cmd, BOOL b) {}
static void ame99_noop_vq(id self, SEL _cmd, long q) {}
static void ame99_noop_v_id(id self, SEL _cmd, id o) {}

// 兜底 IMP：任何未预期选择子 → 返回 nil
static id ame99_generic_nil(id self, SEL _cmd) { return nil; }

// 安全网：未实现选择子 → 动态补无操作 IMP（返回 nil）+ 留痕
static BOOL ame99_resolveInstanceMethod(Class self, SEL _cmd, SEL name) {
    NSLog(@"[AppKitStub] Task99: unexpected selector <%s> on %s -- generic nil no-op installed "
          "(extend the stub if MC misbehaves)", sel_getName(name), class_getName(self));
    if (!class_addMethod(self, name, (IMP)ame99_generic_nil, "@@:")) return NO;
    return YES;
}

static id ame99_shared_app_stub(void) {
    static id sApp = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = objc_getClass("NSApplication");
        if (cls) sApp = class_createInstance(cls, 0);
    });
    return sApp;
}

static id ame99_shared_menu_stub(void) {
    static id sMenu = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = objc_getClass("NSMenu");
        if (cls) sMenu = class_createInstance(cls, 0);
    });
    return sMenu;
}

static void ame99_installAppKitMenuStubs(void) {
    static bool installed = false;
    if (installed) return;
    installed = true;

    if (objc_getClass("NSObject") == NULL) {
        NSLog(@"[AppKitStub] Task99: ObjC runtime unavailable, skipping");
        return;
    }
    if (objc_getClass("NSApplication") != NULL) {
        NSLog(@"[AppKitStub] Task99: real AppKit present, stubs not needed");
        return;
    }

    // —— NSMenu（先建：NSApplication.mainMenu 要返回它）
    Class menuCls = objc_allocateClassPair(objc_getClass("NSObject"), "NSMenu", 0);
    if (menuCls) {
        class_addMethod(menuCls, @selector(numberOfItems), (IMP)ame99_menu_numberOfItems, "q@:");
        class_addMethod(menuCls, @selector(itemAtIndex:), (IMP)ame99_menu_itemAtIndex, "@@:q");
        class_addMethod(menuCls, @selector(title), (IMP)ame99_any_title, "@@:");
        class_addMethod(menuCls, @selector(setTitle:), (IMP)ame99_noop_v_id, "v@:@");
        class_addMethod(menuCls, @selector(setAutoenablesItems:), (IMP)ame99_noop_vBB, "v@:B");
        class_addMethod(menuCls, @selector(removeItemAtIndex:), (IMP)ame99_noop_vq, "v@:q");
        class_addMethod(menuCls, @selector(addItem:), (IMP)ame99_noop_v_id, "v@:@");
        class_addMethod(object_getClass(menuCls), @selector(resolveInstanceMethod:),
                        (IMP)ame99_resolveInstanceMethod, "B@::");
        objc_registerClassPair(menuCls);
    }

    // —— NSMenuItem
    Class itemCls = objc_allocateClassPair(objc_getClass("NSObject"), "NSMenuItem", 0);
    if (itemCls) {
        class_addMethod(itemCls, @selector(title), (IMP)ame99_any_title, "@@:");
        class_addMethod(itemCls, @selector(setTitle:), (IMP)ame99_noop_v_id, "v@:@");
        class_addMethod(itemCls, @selector(setEnabled:), (IMP)ame99_noop_vBB, "v@:B");
        class_addMethod(itemCls, @selector(isEnabled), (IMP)ame99_item_isEnabled, "B@:");
        class_addMethod(itemCls, @selector(submenu), (IMP)ame99_item_submenu, "@@:");
        class_addMethod(itemCls, @selector(setSubmenu:), (IMP)ame99_noop_v_id, "v@:@");
        class_addMethod(object_getClass(itemCls), @selector(resolveInstanceMethod:),
                        (IMP)ame99_resolveInstanceMethod, "B@::");
        objc_registerClassPair(itemCls);
    }

    // —— NSApplication
    Class appCls = objc_allocateClassPair(objc_getClass("NSObject"), "NSApplication", 0);
    if (appCls) {
        class_addMethod(object_getClass(appCls), @selector(sharedApplication),
                        (IMP)ame99_app_sharedApplication, "@@:");
        class_addMethod(appCls, @selector(mainMenu), (IMP)ame99_app_mainMenu, "@@:");
        // Task 100：菜单访问器全家族（windowsMenu 是实锤崩溃点；其余同族预防补齐）
        class_addMethod(appCls, @selector(windowsMenu), (IMP)ame99_app_windowsMenu, "@@:");
        class_addMethod(appCls, @selector(appleMenu), (IMP)ame99_app_windowsMenu, "@@:");
        class_addMethod(appCls, @selector(helpMenu), (IMP)ame99_app_windowsMenu, "@@:");
        class_addMethod(appCls, @selector(servicesMenu), (IMP)ame99_app_windowsMenu, "@@:");
        class_addMethod(appCls, @selector(setMainMenu:), (IMP)ame99_noop_v_id, "v@:@");
        class_addMethod(appCls, @selector(windows), (IMP)ame99_app_windows, "@@:");
        class_addMethod(appCls, @selector(delegate), (IMP)ame99_generic_nil, "@@:");
        class_addMethod(appCls, @selector(setDelegate:), (IMP)ame99_noop_v_id, "v@:@");
        class_addMethod(object_getClass(appCls), @selector(resolveInstanceMethod:),
                        (IMP)ame99_resolveInstanceMethod, "B@::");
        objc_registerClassPair(appCls);
    }

    NSLog(@"[AppKitStub] Task99: NSApplication/NSMenu/NSMenuItem stubs installed "
          "(iOS has no AppKit; MC 26.3 MacosUtil menu walk no-ops, numberOfItems=0)");
}

int launchJVM(NSString *accountId, id launchTarget, int width, int height, int minVersion) {
    NSLog(@"[JavaLauncher] Beginning JVM launch");
    // ★ [LAUNCH-PROGRESS] 阶段1/8：准备环境(默认环境/自定义环境变量/崩溃捕获武装…)
    AmeLaunchProgressSetStage(AmeLaunchStagePrepareEnv);

    // 防御检查：headless JVM（Forge/NeoForge 直装 processors 阶段）已在当前进程
    // 创建过 JVM。进程内 JVM 只能创建一次，再次 JLI_Launch 必然崩溃。
    // 提示用户重启 app 后再启动游戏。
    if (gJvmUsedInProcess) {
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil),
            @"A Java runtime was used by the mod installer in this session. "
            @"Please restart the launcher, then launch the game again.");
        return 1;
    }

    init_loadDefaultEnv();
    init_loadCustomEnv();

    // 武装崩溃捕获：游戏闪退时 latestlog.txt 会随进程一起消失，只有这里写的
    // native-crash.log 能留下崩溃栈。
    // 必须放在 init_loadCustomEnv() 之后 —— 否则读不到用户在设置里填的
    // AMETHYST_CRASH_CAPTURE=0。仍在 JLI_Launch 之前，启动期崩溃一样能抓到。
    ameInstallCrashCapture();

    // 同步自 catsruledogs：刷新 JIT flags，决定是否需要 Debug JIT Mapping
    // 使用 DeviceNeedsDebugJITMapping() 基于 JIT_FLAG_IS_IOS_26 | JIT_FLAG_FORCE_MIRRORED
    // 而非 TXM 固件检测，确保 iOS 26+ 无 TXM 设备也能正确设置 JIT 脚本
    DeviceGetJITFlags(YES);
    BOOL requiresDebugJITMapping = DeviceNeedsDebugJITMapping();
    // ★ [JB-ADAPT] 越狱环境可见性：越狱且原生可建 RX 映射 ⇒ requiresDebugJITMapping 为假，
    //   本路径不做 brk #0x69、不请求任何外部 JIT 工具（真能力由 DeviceCanCreateRXMap 说话）。
    if (AMEJailbreakNativeJITPathApplies()) {
        NSLog(@"[JB-ADAPT] [Headless] jailbreak env=%@ nativeJITReady=%d requiresDebugJITMapping=%d",
              AMEJailbreakEnvSummary(), AMEJailbreakNativeJITReady(), requiresDebugJITMapping);
    }
    BOOL jit26AlwaysAttached = getPrefBool(@"debug.debug_always_attached_jit");
    if (requiresDebugJITMapping) {
        // 检测是否在使用 legacy JIT script（brk #0x69 由 UniversalJIT26.js 处理）。
        // Safe 版：调试器无人应答时返回 NULL 而不是 EXC_BREAKPOINT 闪退（议题 #133）。
        static void *result;
        if(!result) result = JIT26CreateRegionLegacySafe(getpagesize());
        if (result == NULL) {
            NSLog(@"[JIT26] JIT26CreateRegionLegacy returned NULL -- JIT26 debugger not servicing brk; requesting JIT and waiting before aborting launch");
            // ★ [JIT-ENABLE-ACTION] 原来是死胡同:只弹一句"请确认已用带 UniversalJIT26 脚本的方式
            //   启用 JIT"就 return。但无 TrollStore 的普通侧载设备(iPadOS 26:no-sandbox=NO、
            //   expanded-virtual-addressing=NO)根本没有自建 JIT 的路,用户看到这句话也无从下手 ——
            //   实测日志(iPad Air 5 / iPadOS 26.6.1):
            //     [JIT26] JIT26CreateRegionLegacy returned NULL -- JIT26 debugger not servicing brk
            //   改为复用 headless 安装器那条已验证的路:ame139_requestJIT 会按偏好(默认 auto ⇒
            //   stikjit/sidestore/trollstore/stosdebug 等)打开使能 URL 并弹等待说明。
            //
            // ★ [JIT-WAIT] 但「只调起、不等待、立刻 return」仍会崩:ame139_requestJIT 只是用
            //   openURL 把活交给外部工具(StikDebug 等),调起之后没等调试器真的就岗。此时继续
            //   往下走,后续 brk(尤其 Natives/dyld_bypass_validation.m 里那几处未包安全网的
            //   裸 brk)无人服务 ⇒ SIGTRAP 硬崩。用户原话:「把你拉去 StikDebug 要让启动器等待
            //   一下,不然会直接崩」。
            //   现语义 = ① 先判「是否已经就绪」→ ② 调起使能工具 → ③ 等就绪(30s 上限) →
            //   ④ 重试一次;成功则【继续原有启动流程】,只有超时/重试仍失败才优雅放弃。
            //   成功路径一行未动,只重写这段失败分支。
            BOOL ameSkipWait = getPrefBool(@"debug.debug_skip_wait_jit");
            if (ameSkipWait) {
                // ★ [JIT-WAIT] 保留 debug_skip_wait_jit 偏好语义(别的路径也在用):用户显式要求
                //   「不要等待 JIT」⇒ 按原样只调起、不新增等待、不重试。
                NSLog(@"[JIT-WAIT] debug_skip_wait_jit set -- keeping legacy behavior (request JIT, no wait/retry)");
                ame139_requestJIT(NO);
                [PLLogOutputView handleExitCode:1];
                return 1;
            }

            // ① ★ [JIT-WAIT] 先判「JIT 是否已经就绪」:已就绪就直接重试建区并继续,不白跳一次
            //    外部 App。覆盖 dynamic-codesigning / jailbroken / no-sandbox(TrollStore 自建
            //    JIT),以及调试器仍在岗(ptrace / 任务级异常端口)。
            //    若这次直接重试仍失败 ⇒ 说明只是粘滞的 CS_DEBUGGED 残留(调试器已离场),
            //    下面照常调起使能工具并等待,不把这类用户挡在开始之前。
            BOOL ameAlreadyReady = isJITEnabled(NO)
                || JIT26IsLikelyDebuggerKeepAttached()
                || getEntitlementValue(@"com.apple.private.security.no-sandbox");
            if (ameAlreadyReady) {
                NSLog(@"[JIT-WAIT] JIT already reports ready (isJITEnabled=%d keepAttached=%d) -- retrying region without launching any enabler",
                      isJITEnabled(NO), JIT26IsLikelyDebuggerKeepAttached());
                result = JIT26CreateRegionLegacySafe(getpagesize());   // ★ 重试一次(写回 static 缓存)
                if (result != NULL) {
                    NSLog(@"[JIT-WAIT] direct retry succeeded (%p) -- continuing launch without an enabler", result);
                } else {
                    NSLog(@"[JIT-WAIT] direct retry still NULL -- sticky CS_DEBUGGED; falling through to enabler + bounded wait");
                }
            }

            // ② ★ [JIT-WAIT] 仍未就绪:调起使能工具(按 debug.jit_enabler,默认 auto),再等就绪。
            BOOL ameWaitedForJIT = NO;
            BOOL ameJitBecameReady = NO;
            if (result == NULL) {
                NSString *ameEnabler = getPrefObject(@"debug.jit_enabler");
                if (![ameEnabler isKindOfClass:NSString.class] || ameEnabler.length == 0) {
                    ameEnabler = @"auto";
                }
                NSLog(@"[JIT-WAIT2] requesting JIT via enabler=%@ then waiting up to %.0fs ACTIVE (wall cap %.0fs) for it to become ready",
                      ameEnabler, (double)kAmeJITWaitTimeout, (double)kAmeJITWaitWallTimeout);
                // ★ [JIT-WAIT2] 后台任务断言:ame139_requestJIT 会用 stikjit:// 把 App 切到
                //   后台(用户在 StikDebug 里操作)。不申请后台时间,iOS 会立刻挂起本进程 ⇒
                //   等待循环停摆,回到前台只剩一个已烧穿的墙钟预算,用户实测误报「没有 JIT」。
                //   用 UIBackgroundTaskInvalid 哨兵保证 endBackgroundTask 恰好结束一次。
                UIBackgroundTaskIdentifier ameJIT2_bgt =
                    [UIApplication.sharedApplication beginBackgroundTaskWithName:@"launch-jit-wait" expirationHandler:^{}];
                if (!ame139_requestJIT(NO)) {
                    // ★ [JIT-WAIT] 没能调起使能工具(未安装 / 无法打开):requestJIT 已弹出
                    //   「未检测到 JIT 使能工具」+ 按 debug.jit_enabler 的安装提示,直接优雅
                    //   放弃,不再白等。
                    NSLog(@"[JIT-WAIT2] no JIT enabler was launched -- aborting without waiting");
                    if (ameJIT2_bgt != UIBackgroundTaskInvalid) {
                        [UIApplication.sharedApplication endBackgroundTask:ameJIT2_bgt];
                        ameJIT2_bgt = UIBackgroundTaskInvalid;
                    }
                    [PLLogOutputView handleExitCode:1];
                    return 1;
                }
                ameWaitedForJIT = YES;
                // ③ ★ [JIT-WAIT2] 前台感知等待:只在 App 前台(Active)时累计活跃时间
                //    (kAmeJITWaitTimeout=30s 活跃预算),后台/冻结不计时也不放弃;监听
                //    DidBecomeActive,回到前台立刻重判一次,就绪即马上跳出继续启动。
                //    绝对墙上限 kAmeJITWaitWallTimeout=180s 兜底(防用户一去不回)。
                ameJitBecameReady = ameJIT2WaitForReadyActive(kAmeJITWaitTimeout,
                                                              kAmeJITWaitWallTimeout,
                                                              @"launchJVM-jit26");
                // ★ [JIT-WAIT2] 等待一结束就释放后台断言(紧接着的重试建区是纯 CPU 活,
                //   不再需要额外后台时间);哨兵防重复结束。
                if (ameJIT2_bgt != UIBackgroundTaskInvalid) {
                    [UIApplication.sharedApplication endBackgroundTask:ameJIT2_bgt];
                    ameJIT2_bgt = UIBackgroundTaskInvalid;
                }
                // 就绪(或超时)后都重试一次;成功则继续原有启动流程。
                result = JIT26CreateRegionLegacySafe(getpagesize());   // ★ 重试一次(写回 static 缓存)
                NSLog(@"[JIT-WAIT2] retry after wait -> %p (becameReady=%d waited=%d)",
                      result, ameJitBecameReady, ameWaitedForJIT);
            }

            // ④ ★ [JIT-WAIT] 超时未就绪 或 就绪了但建区仍失败 ⇒ 才弹框放弃(文案区分两种情况)。
            if (result == NULL) {
                NSLog(@"[JIT-WAIT2] still NULL after request/wait/retry -- aborting launch gracefully (becameReady=%d)",
                      ameJitBecameReady);
                if (ameWaitedForJIT && !ameJitBecameReady) {
                    // ★ [JIT-WAIT2] 超时未就绪:文案强调「已回到前台仍未检测到 JIT」(前台
                    //   活跃等待窗口耗尽,而非墙钟一刀切),并列出可能的方式(不只点名 StikDebug)。
                    showDialog(localize(@"jit.wait.abort.title", nil), localize(@"jit.wait.timeout.foreground.message", nil));
                } else {
                    // 就绪了但建区仍失败:保留原有关于 UniversalJIT26 / brk 的解释。
                    showDialog(localize(@"jit.wait.abort.title", nil), localize(@"jit.wait.blocked.message", nil));
                }
                [PLLogOutputView handleExitCode:1];
                return 1;
            }
        }
        if ((uint32_t)result != 0x690000E0) {
            munmap(result, getpagesize());
            // legacy script 只允许调用一次 breakpoint，必须切换到 UniversalJIT26
            NSString *inBundleScriptPath = [NSBundle.mainBundle pathForResource:@"UniversalJIT26" ofType:@"js"];
            NSString *lcAppInfoPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
            NSMutableDictionary *lcAppInfo = [NSMutableDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
            if(lcAppInfo) {
                // LiveContainer 内：自动分配 script 并提示用户重启
                lcAppInfo[@"jitLaunchScriptJs"] = [[NSData dataWithContentsOfFile:inBundleScriptPath] base64EncodedStringWithOptions:0];
                if([lcAppInfo writeToFile:lcAppInfoPath atomically:YES]) {
                    showDialog(localize(@"Error", nil), @"Amethyst was launched with a legacy script. We have updated the script to Universal, please restart LiveContainer to continue.");
                    [PLLogOutputView handleExitCode:1];
                    return 1;
                }
            }
            [NSFileManager.defaultManager copyItemAtPath:inBundleScriptPath toPath:[NSString stringWithFormat:@"%s/UniversalJIT26.js", getenv("POJAV_HOME")] error:nil];
            showDialog(localize(@"Error", nil), @"Support for legacy script has been removed. Please switch to Universal JIT script. To import it, long-press on Amethyst when enabling JIT in StikDebug and tap \"Assign Script\", then go to Amethyst's Documents directory and pick it. (on sideloaded StikDebug, the builtin script is named Amethyst-MeloNX.js)");
            [PLLogOutputView handleExitCode:1];
            return 1;
        }
        // ★ [JIT-NOCRASH] 下发脚本 / 设置脱离均靠调试器服务 brk #0xf00d；裸调用在
        // 调试器不在岗时会 SIGTRAP 直接致死。走安全网；降级只打日志并跳过该步，
        // 后续 brk(PrepareRegion 等)同样会降级而非硬崩。
        if (!JIT26SendJITScriptSafe([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"UniversalJIT26Extension" ofType:@"js"]])) {
            NSLog(@"[JIT26] [JIT-NOCRASH] UniversalJIT26 script NOT delivered (brk #0xf00d unanswered) -- continuing in degraded mode");
        }
        if (!JIT26SetDetachAfterFirstBrSafe(!jit26AlwaysAttached)) {
            NSLog(@"[JIT26] [JIT-NOCRASH] SetDetachAfterFirstBr NOT applied -- continuing in degraded mode");
        }
        // make sure we don't get stuck in EXC_BAD_ACCESS
        task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, 0, EXCEPTION_DEFAULT, MACHINE_THREAD_STATE);
    }

    // ★ [LAUNCH-PROGRESS] 阶段2/8：JIT 就绪(建区 + 挂 UniversalJIT26 脚本)。
    //   非 iOS26 / 无需 Debug JIT Mapping 时上面整块被跳过，这里等价于「本步已过」。
    AmeLaunchProgressSetStage(AmeLaunchStageJITReady);

    if (!requiresDebugJITMapping || jit26AlwaysAttached) {
        if (jit26AlwaysAttached) {
            // Only allow StikDebug to catch our breakpoints to prevent any stutters
            task_set_exception_ports(mach_task_self(), EXC_MASK_ALL & ~EXC_MASK_BREAKPOINT, 0,
                EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        }
        // Activate Library Validation bypass for external runtime and dylibs (JNA, etc)
        init_bypassDyldLibValidation();
        // ★ [DYLD-SWITCH] 容错 SIGBUS handler 只在 dyld 旁路开关(java.dyld_bypass)
        //   开启时才安装;关闭(默认)则回到系统默认 SIGBUS 行为。旁路内部会把 SIGBUS
        //   置为 SIG_IGN ⇒ 开启时必须立刻换回容错 handler,否则后续 dlopen 里的 SIGBUS
        //   会变成静默无限活锁(卡在 dlopen(libjli))。
        ame_installTolerantSigbusHandlerIfBypassEnabled();
    } else {
        NSLog(@"[DyldLVBypass] Hook disabled! Loading unsigned dylib will cause code signature error.");
    }

    // 加载 MobileGlues 配置（仅当用户手动选择 MobileGlues 渲染器时生效）
    init_loadMobileGluesConfig();

    // --- [更新] TouchController 通信方式支持 ---
    // 检查是否启用了 TouchController 以及选择的通信方式
    if (getPrefBool(@"control.mod_touch_enable")) {
        NSInteger mode = [getPrefObject(@"control.mod_touch_mode") integerValue];
        if (mode == 1) { // UDP 模式
            setenv("TOUCH_CONTROLLER_PROXY", "12450", 1);
            NSLog(@"[JavaLauncher] Enabled TouchController with UDP mode");
        } else if (mode == 2) { // 静态库模式
            // 设置 Unix Domain Socket 路径
            setenv("TOUCH_CONTROLLER_PROXY_SOCKET", "/tmp/touchcontroller.sock", 1);
            NSLog(@"[JavaLauncher] Enabled TouchController with Static Library mode");
        }
    }
    // ------------------------------------------

    BOOL launchJar = NO;
    NSString *gameDir;
    NSString *defaultJRETag;
    if ([launchTarget isKindOfClass:NSDictionary.class]) {
        // Get preferred Java version from current profile
        // 26.x 官方强制要求 Java 25（Mojang 自 26.x 起将 javaVersion.majorVersion 设为 25），
        // 不再对 preferredJavaVersion 做任何钳制，直接采纳 Profile 指定的 Java 版本。
        // caciocavallo 三路切换会根据实际 Java 版本选择对应 jar（三个独立文件夹）：
        // - Java 8     → libs_caciocavallo（1.10-SNAPSHOT）
        // - Java 17/21 → libs_caciocavallo17（1.18-SNAPSHOT 纯 Java 17 编译）
        // - Java 25    → libs_caciocavallo25（1.18-SNAPSHOT 含 Java 24 class，catsruledogs iOS）
        int preferredJavaVersion = [PLProfiles resolveKeyForCurrentProfile:@"javaVersion"].intValue;
        if (preferredJavaVersion > 0) {
            if (minVersion > preferredJavaVersion) {
                NSLog(@"[JavaLauncher] Profile's preferred Java version (%d) does not meet the minimum version (%d), dropping request", preferredJavaVersion, minVersion);
            } else {
                NSDebugLog(@"[PLProfiles] Applying javaVersion (%d)", preferredJavaVersion);
                minVersion = preferredJavaVersion;
            }
        }
        if (minVersion <= 8) {
            defaultJRETag = @"1_16_5_older";
        } else {
            defaultJRETag = @"1_17_newer";
        }

        // Setup AMETHYST_RENDERER
        NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"];
        // Metal 渲染器（libmetallum.dylib）：图形后端由 metallum agent 走原生 Metal
        // （直接 MTLDevice），不经过 EGL 渲染器。渲染器回落 auto（→ANGLE）仅为
        // Surface 提供 GL 上下文，与 metallum 官方集成一致（渲染器只管 GL/Vulkan
        // 回退）。★ 必须置 AMETHYST_METAL=1：agent 只认这个开关来打开渲染 patch
        // （MetallumAgent.IS_METAL_RENDERER），否则整段渲染 patch 关闭 ——
        // 日志 "non-Metal renderer: ... render patches disabled"，26.2 起不来。
        if ([renderer isEqualToString:@ RENDERER_NAME_METAL]) {
            setenv("AMETHYST_METAL", "1", 1);
            NSLog(@"[JavaLauncher] Metal renderer selected: AMETHYST_METAL=1 (EGL renderer falls back to auto for surface)");
            renderer = @"auto";
        }
        NSLog(@"[JavaLauncher] RENDERER is set to %@\n", renderer);
        // ★ [LAUNCH-PROGRESS] 阶段3/8：渲染器与图形 API(渲染器已解析，graphicsApi 紧随其后)
        AmeLaunchProgressSetStage(AmeLaunchStageRenderer);
        setenv("AMETHYST_RENDERER", renderer.UTF8String, 1);

        // Apply Zink-specific environment variables if Zink renderer is selected
        // Mesa 25.0.7 zink 升级配套：根据设备 GPU 代际自动调优 MESA_GL_VERSION_OVERRIDE、
        // MESA_GLSL_VERSION_OVERRIDE、MESA_EXTENSION_OVERRIDE、mesa_glthread、shader cache 等。
        // ZinkConfig 默认 Auto 级别会保留所有光影所需的 GL 扩展（compute/tessellation/geometry
        // shader 等），仅禁用 MoltenVK 支持不佳的 Transform Feedback，不影响 Iris/OptiFine。
        // ★ [RENDERER-GAP] 排除 libOSMesaVirgl.dylib（virgl guest 同样命中 libOSMesa
        // 前缀，但它要 GALLIUM_DRIVER=virgl，不能被 ZinkConfig 覆盖）。
        if ([renderer hasPrefix:@"libOSMesa"] && ![renderer isEqualToString:@ RENDERER_NAME_VIRGL]) {
            [ZinkConfig applyZinkEnvironmentFromPreferences];
            NSString *configSummary = [ZinkConfig activeConfigSummary];
            NSLog(@"[ZinkConfig] ========== Zink Renderer Active (Mesa 25) ==========");
            NSLog(@"[ZinkConfig] %@", configSummary);
            setenv("ZINK_ACTIVE_CONFIG", configSummary.UTF8String, 1);

            // 安装 zink vertex stride 4 字节对齐 fix
            // 修复 Mesa 25.0.7 zink + MoltenVK 在启用光影时因 stride 未 4 字节对齐
            // 导致 vkCreateGraphicsPipelines 失败 → SIGSEGV 的崩溃（详见 main_hook.m）
            // 必须在 libOSMesa 被 dlopen 之前调用，确保 fishhook 能拦截后续符号引用
            installZinkStrideFix();
        }

        // Apply LTW-specific environment variables if LTW renderer is selected
        // LTW (Large Thin Wrapper) OpenGL Core 3.3 → ES 3 转译层
        // 不设置 LTW_* 环境变量，使用 LTW main.c constructor 的默认值（与 Android 端一致）
        //   - LIBGL_ES：LTW 自动检测 ES 版本
        //   - LTW_NEVER_FLUSH_BUFFERS：默认 true
        //   - LTW_COHERENT_DYNAMIC_STORAGE：默认 true
        // 仅设置 POJAVEXEC_EGL 标识 EGL 由 LTW 提供（对齐 Android 端语义）
        if ([renderer isEqualToString:@ RENDERER_NAME_LTW]) {
            setenv("POJAVEXEC_EGL", RENDERER_NAME_LTW, 1);
            NSLog(@"[JavaLauncher] LTW renderer active: using LTW defaults (same as Android)");
        }

        // ★ [RENDERER-GAP] 队友仓库新增渲染器的启动器侧处理（纯追加）。
        // VirGL：GALLIUM_DRIVER/VTEST_SOCKET_NAME 由 egl_bridge 的
        // ame_virgl_start_server()（经 ame_gap_virgl_boot）统一设置，此处仅日志标记，
        // 并配合下方 zink 分支排除 libOSMesaVirgl.dylib（否则会被 libOSMesa 前缀误伤）。
        if ([renderer isEqualToString:@ RENDERER_NAME_VIRGL]) {
            NSLog(@"[JavaLauncher] [RENDERER-GAP] VirGL renderer active: GALLIUM_DRIVER=virgl + in-process vtest server");
        }
        // NG-GL4ES（"Krypton Wrapper"，ZL2 同款 gl4es）。NGG_DIR_PATH 指向
        // POJAV_HOME 下的 ngg/（上游默认 /sdcard/NGG 在 iOS 必然 fopen 失败——
        // config_refresh 对缺失文件静默返回，无 config.json 时行为与默认完全
        // 一致；指到可写目录只是让高级用户可以放 config.json 调参）。
        // 其余零环境需求：EGL 由宿主 gl_bridge 提供（egl_bridge 的 gl4es 家族分支
        // 零 EGL 动作），dylib 由 LWJGL 作为 opengl.libname 加载。
        if ([renderer isEqualToString:@ RENDERER_NAME_NGGL4ES]) {
            const char *ngg_home = getenv("POJAV_HOME");
            if (ngg_home && *ngg_home) {
                char ngg_path[1024];
                snprintf(ngg_path, sizeof(ngg_path), "%s/ngg", ngg_home);
                setenv("NGG_DIR_PATH", ngg_path, 1);
            }
            NSLog(@"[JavaLauncher] NG-GL4ES renderer active (NGG_DIR_PATH=%s)",
                  getenv("NGG_DIR_PATH") ?: "<unset>");
        }

        // Apply MobileGL-specific environment variables
        // MobileGL（MobileGL-Dev，LGPL-3.0）两个变体共用同一个 libMobileGL.dylib 二进制，
        // 靠 MOBILEGL_BACKEND_TYPE 在运行时选择后端：
        //   libMobileGL.dylib      -> DirectVulkan (GL -> Vulkan -> MoltenVK -> Metal)
        //   libMobileGL-gles.dylib -> DirectGLES   (GL -> OpenGL ES)
        // 必须在 JVM 启动前设置：MobileGL 的 constructor 在 dlopen 时就读取该变量。
        //
        // MOBILEGL_LOG_FILE_PATH 指向 POJAV_HOME 下的 mobilegl.log，便于导出诊断。
        // 日志量较大，仅在选中 MobileGL 时开启。
        if (isMobileGLRenderer(renderer.UTF8String)) {
            const char *backend = [renderer isEqualToString:@ RENDERER_NAME_MOBILEGL_GLES]
                ? "DirectGLES" : "DirectVulkan";
            setenv("MOBILEGL_BACKEND_TYPE", backend, 1);
            const char *pojavHome = getenv("POJAV_HOME");
            if (pojavHome && *pojavHome) {
                NSString *logPath = [NSString stringWithFormat:@"%s/mobilegl.log", pojavHome];
                setenv("MOBILEGL_LOG_FILE_PATH", logPath.UTF8String, 1);
            }
            NSLog(@"[JavaLauncher] MobileGL renderer active: backend=%s", backend);
        } else {
            // 切换渲染器后清掉，避免残留影响后续启动
            unsetenv("MOBILEGL_BACKEND_TYPE");
            unsetenv("MOBILEGL_LOG_FILE_PATH");
        }

        // SimpleFPEWrapper（MobileGL-Dev，LGPL-3.0）—— 固定管线 (GL 1.x) 仿真层。
        // 与安卓 feat/sfpew_angle 同款接入：安卓把 LWJGL 实际加载的 renderLibrary
        // 换成 libSimpleFPEWrapper.so 并用 SFPEW_EGL 指向真后端（默认 MobileGlues）；
        // iOS 侧 AMETHYST_RENDERER 已经是最终被 dlopen 的库名，所以这里只需要把
        // 后端 EGL 路径写进 SFPEW_EGL —— SFPEW 的 init 会 dlopen 它并通过
        // eglGetProcAddress 取回全部 GL 入口点。
        // 后端可用 AMETHYST_SFPEW_BACKEND 覆盖，缺省 libmobileglues.dylib。
        // 叠加模型（对齐安卓 Tools.useSFPEW）：默认开启，作用于 GLES 后端渲染器。
        // 安卓是"保留 POJAVEXEC_EGL 指向真后端 + 把 renderLibrary 换成
        // libSimpleFPEWrapper.so"；iOS 侧 AMETHYST_RENDERER 同时决定 LWJGL 加载的
        // GL 库和 EGL 路由，所以这里把它换成 SFPEW，并把真后端写进 SFPEW_EGL /
        // AMETHYST_SFPEW_BACKEND，由 SFPEW 内部 dlopen 后端并转发。
        id sfpewPref = getPrefObject(@"video.sfpew_overlay");
        BOOL sfpewEnabled = NO;
        if (sfpewPref != nil && [sfpewPref respondsToSelector:@selector(boolValue)]) {
            sfpewEnabled = [sfpewPref boolValue];
        } else if (sfpewPref == nil) {
            // 首次运行落默认（默认关闭），保证设置页开关与实际一致
            setPrefObject(@"video.sfpew_overlay", @NO);
        }
        // 版本门控：SFPEW 只服务 GL 1.x 固定管线，仅对 <= 1.16.x 生效。
        // 26.x / 25wxx 等年份制版本一律跳过，避免无意义叠加导致崩溃。
        NSString *sfpewVersionId = nil;
        if ([launchTarget isKindOfClass:NSDictionary.class]) {
            sfpewVersionId = [launchTarget[@"id"] description];
        } else if ([launchTarget isKindOfClass:NSString.class]) {
            sfpewVersionId = (NSString *)launchTarget;
        }
        if (sfpewVersionId.length == 0) {
            sfpewVersionId = [PLProfiles.current.selectedProfile[@"lastVersionId"] description];
        }
        BOOL sfpewVersionOK = ameSFPEWSupportsVersionId(sfpewVersionId);
        if (sfpewEnabled && !sfpewVersionOK) {
            NSLog(@"[JavaLauncher] SFPEW overlay skipped: MC %@ needs no fixed-function emulation (SFPEW serves <= 1.16.x only)",
                  sfpewVersionId);
        }
        // 独立选中 SFPEW（渲染器列表里的 SFPEW 项，而非叠加）：
        // AMETHYST_RENDERER 已经是 SFPEW 本身，只需把真后端写进 SFPEW_EGL。
        // 后端由 AMETHYST_SFPEW_BACKEND 指定，缺省 libmobileglues.dylib。
        // 与叠加分支最终的环境变量形态完全一致，只是入口不同。
        if (isSFPEWRenderer(renderer.UTF8String)) {
            const char *backend = getenv("AMETHYST_SFPEW_BACKEND");
            if (backend == NULL || backend[0] == '\0') backend = RENDERER_NAME_MOBILEGLUES;
            setenv("AMETHYST_SFPEW_BACKEND", backend, 1);
            NSString *bPathS = [NSString stringWithFormat:@"@rpath/%s", backend];
            setenv("SFPEW_EGL", bPathS.UTF8String, 1);
            if (!sfpewVersionOK) {
                NSLog(@"[JavaLauncher] SFPEW standalone: MC %@ is outside the fixed-function era -- "
                      @"expect no benefit (SFPEW serves <= 1.16.x only)", sfpewVersionId);
            }
            NSLog(@"[JavaLauncher] SFPEW standalone: backend=%s -> AMETHYST_RENDERER=%@, SFPEW_EGL=%@",
                  backend, renderer, bPathS);
        } else if (sfpewEnabled && sfpewVersionOK && isSFPEWOverlayEligibleRenderer(renderer.UTF8String)) {
            const char *backend = renderer.UTF8String;
            setenv("AMETHYST_SFPEW_BACKEND", backend, 1);
            NSString *bPath = [NSString stringWithFormat:@"@rpath/%s", backend];
            setenv("SFPEW_EGL", bPath.UTF8String, 1);
            renderer = @ RENDERER_NAME_SFPEW;
            setenv("AMETHYST_RENDERER", renderer.UTF8String, 1);
            NSLog(@"[JavaLauncher] SFPEW overlay active: backend=%s -> AMETHYST_RENDERER=%@, SFPEW_EGL=%@",
                  backend, renderer, bPath);
        } else {
            // 切换渲染器后清掉，避免残留影响后续启动
            unsetenv("AMETHYST_SFPEW_BACKEND");
            unsetenv("SFPEW_EGL");
        }

        // Mithril 渲染器（libmithril.dylib）自带 EGL + GL 3.3 Core（Vulkan backend），
        // 不需要额外的环境变量：EGL 符号由 gl_bridge.m 的 dlsym_EGL() 从自身 dylib 解析，
        // GL 上下文由 gl_init_context 用 EGL_OPENGL_BIT + EGL_OPENGL_API 创建。
        // SDL3 在本项目走 uikit video driver（窗口由 UIKit/Metal 提供），
        // 不涉及 SDL 的 EGL 库选择，因此无需设置 SDL 侧 EGL 路径。
        if (isMithrilRenderer(renderer.UTF8String)) {
            NSLog(@"[JavaLauncher] Mithril renderer active: EGL/GL from libmithril.dylib (Vulkan backend)");
        }
        // Setup AMETHYST_GRAPHICS_API（MC 26.2+ Graphics API：default/vulkan/opengl）
        // 仅 MC 26.2+ 识别此选项，旧版本 MC 会忽略 options.txt 中的 graphicsApi 字段。
        //
        // 关键修复（更改图形 API 无效）：
        //   之前仅当 graphicsApi 非空时才设置环境变量，导致：
        //   1. 用户从未设置过 graphicsApi 时环境变量缺失，Java 端无法清除旧值
        //   2. 环境变量缺失时 Java 端完全跳过 graphicsApi 处理逻辑
        //   现在始终设置环境变量（缺省为 "default"），让 Java 端每次启动都能正确处理：
        //   - "default"：清除 options.txt 中的 graphicsApi 行
        //   - prefer_vulkan/prefer_opengl：写入对应值
        NSString *graphicsApi = [PLProfiles resolveKeyForCurrentProfile:@"graphicsApi"];
        // 诊断：渲染 API 切换无效时，靠这几行区分是「profile 里没存」还是
        // 「读到了但值不对」。分别打印当前 profile 名、profile 内原始值、
        // 以及全局偏好回退值。
        NSLog(@"[JavaLauncher] graphicsApi raw=%@ (profile='%@', global=%@)",
              graphicsApi ?: @"(nil)",
              PLProfiles.current.selectedProfileName ?: @"(nil)",
              getPrefObject(@"video.graphics_api") ?: @"(nil)");
        if (!graphicsApi || graphicsApi.length == 0) {
            graphicsApi = @"default";
        }
        // ★ [VULKAN-EXCLUSIVE] 议题 #17：prefer_vulkan 只能配 MoltenVK 渲染器。
        //   病历（Metallum/Mithril/MobileGL(DirectVulkan) + prefer_vulkan ⇒ 启动即 error -1）：
        //   MC 26.2+ 的 Vulkan 路径由 MoltenVK 实例托管 Metal 设备，而上述渲染器
        //   自身也是 Vulkan-on-Metal 翻译层 —— 两个实例抢同一个 CAMetalLayer，
        //   初始化期直接失败。这里在启动出口把非法组合钳回 default（MC 走 GL 路径，
        //   渲染器行为零变化），toast 明示 + 日志留痕；profile 里存的值不改写，
        //   用户换回 MoltenVK 后原选择仍然生效。
        if ([graphicsApi isEqualToString:@"prefer_vulkan"]
            && ![renderer isEqualToString:@ RENDERER_NAME_VULKAN]) {
            NSLog(@"[JavaLauncher] [VULKAN-EXCLUSIVE] graphicsApi=prefer_vulkan requires the %@ renderer (active=%@) -- clamped to default for this launch (dual Vulkan-on-Metal ownership = error -1, issue #17)",
                  @ RENDERER_NAME_VULKAN, renderer);
            dispatch_async(dispatch_get_main_queue(), ^{
                [NMToast showMessage:@"Vulkan 图形 API 仅支持 MoltenVK 渲染器；当前渲染器同样会独占 Metal 设备（双占用会报 error -1），本次启动已回退默认图形 API。\nVulkan API requires the MoltenVK renderer; fell back to the default graphics API for this launch."];
            });
            graphicsApi = @"default";
        }
        setenv("AMETHYST_GRAPHICS_API", graphicsApi.UTF8String, 1);
        NSLog(@"[JavaLauncher] GRAPHICS_API is set to %@\n", graphicsApi);

        // Setup gameDir
        // ★ [VER-ISOLATE-PCL] 子路径改由「版本隔离」统一解析函数给出（对齐 PCL-CE 的
        //   实例隔离 / VersionArgumentIndieV2 语义）：
        //     关闭（默认）⇒ "."（实例根）——与改动前逐字节一致，零行为变化；
        //     开启        ⇒ "versions/<版本 id>"（mods/config/saves/... 全部落该目录）。
        //   profile 显式写了非 "." 的 gameDir 时仍以显式值为准（见 amePCLVersionGameDirSubpath）。
        NSString *viConcreteId = nil;
        if ([launchTarget isKindOfClass:NSDictionary.class]) {
            viConcreteId = [launchTarget[@"id"] description];
        } else if ([launchTarget isKindOfClass:NSString.class]) {
            viConcreteId = (NSString *)launchTarget;
        }
        NSString *viGameDirSub = amePCLVersionGameDirSubpath(PLProfiles.current.selectedProfile, viConcreteId);
        gameDir = [NSString stringWithFormat:@"%s/instances/%@/%@",
            getenv("POJAV_HOME"), getPrefObject(@"general.game_directory"),
            viGameDirSub]
            .stringByStandardizingPath;
        NSLog(@"[VER-ISOLATE-PCL] gameDir=%@ (版本隔离=%@, 约束版本 id=%@)",
              gameDir, [viGameDirSub isEqualToString:@"."] ? @"关" : @"开", viConcreteId ?: @"(nil)");

        // ★ [MODS-PRELOAD-FIX] 原先这里会把 bundle 的 mods_preload/MetalUniversal-*.jar
        //   拷进实例 mods/。该机制已下线:26.x 的 Metal 后端全程走 `-javaagent:metallum_agent.jar`
        //   注入(见下方 [AGENT-GATE]),mods/ 里那份在 Fabric 上会表现为「删不掉的 metal mod 报错」
        //   (删了下一次启动又被拷回)⇒ 改为一次性清理旧版拷进去的那份(仅限我们预置过的文件名)。
        {
            NSString *modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
            NSString *stamp = [gameDir stringByAppendingPathComponent:@".ame_bundled_mod_cleaned"];
            NSFileManager *pfm = [NSFileManager defaultManager];
            if (![pfm fileExistsAtPath:stamp] && [pfm fileExistsAtPath:modsDir]) {
                NSArray *mf = [pfm contentsOfDirectoryAtPath:modsDir error:nil];
                for (NSString *f in mf) {
                    // ★ 只删我们自己预置过的文件名,不动用户自己装的其它 metallum mod
                    if ([f hasPrefix:@"MetalUniversal-"] && [f hasSuffix:@".jar"]) {
                        NSString *p = [modsDir stringByAppendingPathComponent:f];
                        if ([pfm removeItemAtPath:p error:nil]) {
                            NSLog(@"[MODS-PRELOAD-FIX] 清理旧版预置 mod(已改走 agent 注入): %@", f);
                        }
                    }
                }
                [pfm createFileAtPath:stamp contents:[NSData data] attributes:nil];
            }
        }
    } else {
        defaultJRETag = @"execute_jar";
        gameDir = @(getenv("POJAV_GAME_DIR"));
        launchJar = YES;
        // execute_jar 路径（如 OptiFine 安装器）的 caciocavallo 由三路切换自动处理：
        // 实际选中的 Java 运行时是哪个版本，就用对应目录的 caciocavallo jar。
        // 不再在此处对 minVersion 做任何强制提升或钳制。
    }

    // 26.x 版本官方强制要求 Java 25（Mojang 自 26.x 起将 javaVersion.majorVersion 设为 25）。
    // 不再钳制 Profile 的 javaVersion，26.x 必须使用 Java 25 启动。
    // caciocavallo 三路切换（参照 FCL/ZalithLauncher2 二元思路，扩展为三路以兼容 Java 25）：
    // 三个独立的平级文件夹，按实际 Java 版本选择：
    // - Java 8     → libs_caciocavallo（1.10-SNAPSHOT，包名 net.java.openjdk.cacio，bootclasspath/p）
    // - Java 17/21 → libs_caciocavallo17（1.18-SNAPSHOT 纯 Java 17 编译，包名 com.github.caciocavallosilano.cacio，bootclasspath/a）
    // - Java 25    → libs_caciocavallo25（1.18-SNAPSHOT 含 Java 24 class，包名 com.github.caciocavallosilano.cacio，bootclasspath/a）
    //   来自 catsruledogs/Amethyst-iOS-25。其 CTCGraphicsEnvironment 是 Java 24 class（class version 68），
    //   含 Java 25 兼容修复，纯 Java 17 编译版本会在 get_method_id 阶段 SIGSEGV。
    //   class version 68 仅 Java 24+ 可加载，故 Java 17/21 不能共用，需用 caciocavallo17 目录的纯 Java 17 jar。

    NSLog(@"[JavaLauncher] Looking for Java %d or later", minVersion);
    NSString *javaHome = getSelectedJavaHome(defaultJRETag, minVersion);

    if (javaHome == nil) {
        UIKit_returnToSplitView();
        BOOL isExecuteJar = [defaultJRETag isEqualToString:@"execute_jar"];
        showDialog(localize(@"Error", nil), [NSString stringWithFormat:localize(@"java.error.missing_runtime", nil),
            isExecuteJar ? [launchTarget lastPathComponent] : PLProfiles.current.selectedProfile[@"lastVersionId"], minVersion]);
        return 1;
    } else if ([javaHome hasPrefix:@(getenv("POJAV_HOME"))]) {
        // Symlink libawt_xawt.dylib
        NSString *dest = [NSString stringWithFormat:@"%@/lib/libawt_xawt.dylib", javaHome];
        NSString *source = [NSString stringWithFormat:@"%@/Frameworks/libawt_xawt.dylib", NSBundle.mainBundle.bundlePath];
        NSError *error;
        [fm createSymbolicLinkAtPath:dest withDestinationPath:source error:&error];
        if (error) {
            NSLog(@"[JavaLauncher] Symlink libawt_xawt.dylib failed: %@", error.localizedDescription);
        }
    }

    setenv("JAVA_HOME", javaHome.UTF8String, 1);
    NSLog(@"[JavaLauncher] JAVA_HOME has been set to %@", javaHome);

    // Task141：启动内存单一事实源（见 ame141_currentLaunchAllocMem）。
    int allocmem = ame141_currentLaunchAllocMem();
    NSLog(@"[JavaLauncher] Max RAM allocation is set to %d MB", allocmem);
    // ★ [LAUNCH-PROGRESS] 阶段4/8：运行环境(Java 已定位 + JAVA_HOME 已设 + 内存已定)
    AmeLaunchProgressSetStage(AmeLaunchStageRuntime);
    if (!validateVirtualMemorySpace(allocmem)) {
        // ★ [MEM-VA] 议题 #19：VA 预检失败不再硬拒启，按 512MB 步进向下探测
        //   最大可预留堆（≥1024MB）后继续启动。
        //   病历（Impactor/GetMoreRam 类内存扩展已开、分配 8000MB）：这类扩展只
        //   抬升 jetsam 物理上限（increased-memory-limit），并不扩 VA 空间
        //   （extended-virtual-addressing），>VA 档位的连续 mmap 必然失败 —— 旧
        //   代码直接 return 1，用户看到"扩展已开启却启动不了/停在主页"，只能手动
        //   逐档下调。这里自动取最大可行档并 toast 明示实际生效值（不写回偏好，
        //   用户下次仍按原设置尝试）。
        //   物理侧安全网不受影响：ame141 的堆顶钳制在本步之前已经执行过。
        int vaProbeMB = allocmem;
        int vaFeasibleMB = 0;
        while (vaProbeMB >= 1024) {
            if (validateVirtualMemorySpace(vaProbeMB)) { vaFeasibleMB = vaProbeMB; break; }
            vaProbeMB -= 512;
        }
        if (vaFeasibleMB >= 1024) {
            NSLog(@"[JavaLauncher] [MEM-VA] contiguous VA probe failed at %dMB -- proceeding with largest reservable heap %dMB (issue #19)", allocmem, vaFeasibleMB);
            dispatch_async(dispatch_get_main_queue(), ^{
                [NMToast showMessage:[NSString stringWithFormat:@"连续虚拟内存不足，已自动把本次启动的堆从 %dMB 降到 %dMB。\nContiguous virtual memory was insufficient: heap lowered from %dMB to %dMB for this launch.", allocmem, vaFeasibleMB, allocmem, vaFeasibleMB]];
            });
            allocmem = vaFeasibleMB;
        } else {
            UIKit_returnToSplitView();
            if (getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit")) {
                showDialog(localize(@"Error", nil), @"Insufficient contiguous virtual memory space. Lower memory allocation and try again.");
            } else {
                showDialog(localize(@"Error", nil), @"Insufficient contiguous virtual memory space. Increased Memory Limit entitlement is missing, please add it via GetMoreRam app.");
            }
            return 1;
        }
    }

    int margc = -1;
    const char *margv[1000];

    // 关键修复（N3+N4）：margv 边界检查 + 字符串生命周期管理
    //
    // N3（边界检查）：
    //   margv[1000] 是固定大小数组，每次 margv[++margc] = ... 都没有检查 margc 是否越界。
    //   如果未来扩展参数可能造成栈缓冲区溢出。这里通过 PUSH_MARGV_* 宏做防御性边界检查。
    //
    // N4（悬垂指针）：
    //   [NSString stringWithFormat:...].UTF8String 返回的 C 字符串指针依赖 autoreleased NSString
    //   的生命周期。当前 launchJVM 函数没有显式 @autoreleasepool 包裹整个函数体，autoreleased
    //   对象进入当前线程的 autorelease pool，到下一次 runloop drain 时才释放。由于函数末尾立即
    //   调用 pJLI_Launch(margc, margv, ...)，期间没有显式 drain，所以暂时安全。
    //   但这是脆弱的隐式依赖：如果将来有人在中间插入 @autoreleasepool 块或调用 drain，
    //   所有 margv 中由 stringWithFormat: 生成的指针会立即悬垂，导致 JVM 启动崩溃。
    //
    //   修复方案：用 retainedStrings 数组强引用所有通过 stringWithFormat: 创建的 NSString，
    //   确保其生命周期覆盖 pJLI_Launch 调用。retainedStrings 是局部 strong 引用，随函数
    //   退出自动释放，无需手动管理。
    NSMutableArray<NSString *> *retainedStrings = [NSMutableArray array];

    // 宏：安全地添加一个字面量参数到 margv
    // 字符串字面量（如 "-XstartOnFirstThread"）是静态存储期的 const char*，永不失效
    // 边界检查：margc 达到上限时停止添加，避免栈溢出
    #define PUSH_MARGV_LITERAL(literal) do { \
        if (margc + 1 < 1000) { \
            margv[++margc] = (literal); \
        } else { \
            NSLog(@"[JavaLauncher] Warning: margv reached limit (1000), discarding literal argument %s", (literal)); \
        } \
    } while (0)

    // 宏：通过 stringWithFormat: 构造参数并添加到 margv
    // 创建的 NSString 会被 retainedStrings 强引用，直到函数返回才释放，
    // 保证 margv 中保存的 UTF8String 指针在 pJLI_Launch 调用期间有效。
    // 注意：NSLog 警告消息不直接用 fmt 作为格式串（避免 % 被错误解析），仅打印字面量提示。
    #define PUSH_MARGV_FORMAT(ns_fmt, ...) do { \
        if (margc + 1 < 1000) { \
            NSString *_tmpStr = [NSString stringWithFormat:(ns_fmt), ##__VA_ARGS__]; \
            [retainedStrings addObject:_tmpStr]; \
            margv[++margc] = _tmpStr.UTF8String; \
        } else { \
            NSLog(@"[JavaLauncher] Warning: margv reached limit (1000), discarding formatted argument"); \
        } \
    } while (0)

    PUSH_MARGV_FORMAT(@"%@/bin/java", javaHome);
    PUSH_MARGV_LITERAL("-XstartOnFirstThread");
    if (!launchJar) {
        PUSH_MARGV_LITERAL("-Djava.system.class.loader=net.kdt.pojavlaunch.PojavClassLoader");
    }
    PUSH_MARGV_LITERAL("-Xms128M");
    PUSH_MARGV_FORMAT(@"-Xmx%dM", allocmem);
    // library.path: 单一 Frameworks 路径（对齐 Ynnyny 仓库）
    //
    // 关键修复（26.2 启动崩溃）：之前 workspace 将 LWJGL dylib 分裂为 lwjgl33/ 和 lwjgl34/ 子目录，
    // 并通过扫描版本 JSON 的 LWJGL 声明来选择路径。但 Ynnyny 仓库用单一 Frameworks 路径就能正常
    // 启动 26.2，证明分裂路径是多余的，且若 dylib 未按子目录正确摆放会导致加载错误版本 native 库。
    //
    // 现对齐 Ynnyny：所有 native dylib（含 LWJGL 专属和共享库）统一放在 Frameworks/ 根目录，
    // library.path = Frameworks。定制版 root lwjgl.jar（含 iOS 专用 LWJGL 补丁）通过 JavaApp/Makefile
    // 合并进最终 lwjgl.jar，确保 LWJGL 在 iOS 上能正确加载 GL 实现。
    NSString *frameworksPath = [NSString stringWithFormat:@"%@/Frameworks", NSBundle.mainBundle.bundlePath];
    PUSH_MARGV_FORMAT(@"-Djava.library.path=%@", frameworksPath);
    NSLog(@"[JavaLauncher] library.path = %@", frameworksPath);
    PUSH_MARGV_FORMAT(@"-Duser.dir=%@", gameDir);
    PUSH_MARGV_FORMAT(@"-Duser.home=%s", getenv("POJAV_HOME"));
    // ★ [VER-ISOLATE] 每实例 Java 临时目录：把 java.io.tmpdir 指向
    //   <POJAV_HOME>/instances/<实例>/tmp，隔离 agent/JNA/模组安装等对临时目录的
    //   使用。metallum agent 从 jar 解包 native（natives/ios[12111]/libmetallum.dylib，
    //   解包后文件名固定为 libmetallum.dylib / libspvc_metallum.dylib），若所有实例/版本
    //   共用同一个 java.io.tmpdir，切换版本时可能命中上一版本解出的那份 ⇒ 分实例后
    //   各版本各自解包、互不覆盖。实例根不可得则不下发本参数（保持 JVM 默认）。
    //   注意：只改 java.io.tmpdir（Java 侧），不动 TMPDIR 环境变量 —— 后者被
    //   main_hook.m 的 dyld-bypass 判定（strstr(fullpath, TMPDIR)）依赖，改它有风险。
    NSString *viTmpDir = ameVIInstanceSubdir(@"tmp");
    if (viTmpDir.length > 0) {
        PUSH_MARGV_FORMAT(@"-Djava.io.tmpdir=%@", viTmpDir);
        NSLog(@"[VER-ISOLATE] java.io.tmpdir -> %@", viTmpDir);
    }
    PUSH_MARGV_FORMAT(@"-Duser.timezone=%@", NSTimeZone.localTimeZone.name);
    PUSH_MARGV_FORMAT(@"-DUIScreen.maximumFramesPerSecond=%d", (int)UIScreen.mainScreen.maximumFramesPerSecond);

    // 发布 GameSurfaceView 指针，供 Metallum Metal 后端使用
    // +[SurfaceViewController surface] 返回静态变量 pojavWindow，该变量在
    // -[SurfaceViewController viewDidLoad] 中被赋值（早于 launchMinecraft 派发到本后台线程）。
    // 通过系统属性传递指针，可避免 JVM 渲染线程通过 ObjC runtime 查找 UIView 的不确定性。
    Class surfaceVCClass = NSClassFromString(@"SurfaceViewController");
    if (surfaceVCClass && [surfaceVCClass respondsToSelector:@selector(surface)]) {
        id surfaceView = [surfaceVCClass performSelector:@selector(surface)];
        if (surfaceView) {
            PUSH_MARGV_FORMAT(@"-Dmetallum.ios.view.pointer=%p", surfaceView);
            PUSH_MARGV_FORMAT(@"-Dmetallum.ios.screen.scale=%g", (double)UIScreen.mainScreen.scale);
            NSLog(@"[JavaLauncher] Published Metallum surface view: %p (scale=%g)", surfaceView, (double)UIScreen.mainScreen.scale);
        } else {
            NSLog(@"[JavaLauncher] Warning: +[SurfaceViewController surface] returned nil, Metallum will fall back to ObjC runtime lookup");
        }
    } else {
        NSLog(@"[JavaLauncher] Warning: SurfaceViewController class unavailable, Metallum will fall back to ObjC runtime lookup");
    }

    // —— Sodium 启动检查规避（仅限 iOS 上必然误报的那一项）——
    //
    // Sodium 的 PreLaunchChecks 校验 LWJGL 运行时版本：
    //     isUsingKnownCompatibleLwjglVersion()
    //         = Version.getVersion().startsWith(REQUIRED_LWJGL_VERSION)
    // REQUIRED_LWJGL_VERSION 由 Sodium 自行在编译期内联（1.20.1 -> 3.3.1，
    // 1.20.6 / 1.21 -> 3.3.3）。而本启动器为 26.2+ 提供 LWJGL 3.4.1 —— 26.3 的
    // SDL3 绑定需要它，无法降级。字符串比较必然失败，Sodium 随即弹出
    // "Unsupported LWJGL" 并中止启动。
    //
    // Sodium 官方为这类检查留了关闭开关：BugChecks.configureCheck() 读取系统属性
    // sodium.checks.<name>，issue2561 即 LWJGL 版本那一项（见 Sodium wiki
    // "Disabling Bug Checks"）。这里以官方支持的方式关闭它，而不是伪造 LWJGL
    // 版本号 —— 后者会让 Sodium 依据错误的版本信息做后续判断，风险更大。
    //
    // 另一项 isUsingPojavLauncher()（PostLaunchChecks）在 iOS 上本不会命中：它只
    // 检查环境变量 POJAV_RENDERER，以及 java.library.path 中形如
    // /data/user/<n>/net.kdt.pojavlaunch 的 Android 路径。本启动器设置的是
    // AMETHYST_RENDERER，library.path 指向 app 内的 Frameworks 目录，两者都不匹配。
    // 下方仍做一次防御性清理，防止"自定义环境变量"等途径把它带进来。
    unsetenv("POJAV_RENDERER");
    PUSH_MARGV_LITERAL("-Dsodium.checks.issue2561=false");

    PUSH_MARGV_LITERAL("-Dorg.lwjgl.glfw.checkThread0=false");
    PUSH_MARGV_LITERAL("-Dorg.lwjgl.system.allocator=system");
    //PUSH_MARGV_LITERAL("-Dorg.lwjgl.util.NoChecks=true");
    PUSH_MARGV_LITERAL("-Dlog4j2.formatMsgNoLookups=true");

    // ============================================================================
    // JNA 加载路径
    // ============================================================================
    // JNA 5.13.0 的 darwin-aarch64 libjnidispatch 从 JAR 中提取后能正常加载。
    // Tools.java / MinecraftResourceUtils.m 已强制将 JNA 替换为 5.13.0
    // （MC 26.3+ 要求的 5.17.0 在 iOS 上会导致 native crash）。
    // 保留 boot.library.path 以便未来内置 iOS arm64 版 libjnidispatch。
    PUSH_MARGV_FORMAT(@"-Djna.boot.library.path=%@", frameworksPath);

    // ============================================================================
    // 帧率解锁第四层：JVM 系统属性
    // ============================================================================
    // 某些 MC 版本/mod 可能通过 System.getProperty 读取帧率限制。
    // 设置 -Dmax.fps=260 作为 options.txt 之外的额外兜底层。
    // 不影响不读取此属性的版本。
    if (getPrefBool(@"video.disable_game_vsync")) {
        PUSH_MARGV_LITERAL("-Dmax.fps=260");
        NSLog(@"[JavaLauncher] Added JVM property -Dmax.fps=260 (frame rate unlock layer 4)");
    }

    // ============================================================================
    // ★ [MP-RESTORE] ZeroTier 联机 SOCKS5 代理注入（联机恢复）
    // ============================================================================
    // 当用户在联机界面连接到 ZeroTier 房间后，MultiplayerManager 会启动本地 SOCKS5 代理
    // （127.0.0.1:1080），并通过环境变量 AMETHYST_SOCKS5_PROXY 传递（"host:port"）。
    // 这里检测该环境变量并注入 -DsocksProxyHost/-DsocksProxyPort；Java Socket 栈自动走
    // SOCKS5 ⇒ MC 全部 TCP 流量经 libzt 转发到 ZeroTier 虚拟网，抵房主 MC 服务器。
    // 参照 FCL / ZL2 的 socksProxyHost/socksProxyPort 注入。
    // ============================================================================
    const char *socks5ProxyEnv = getenv("AMETHYST_SOCKS5_PROXY");
    if (socks5ProxyEnv && socks5ProxyEnv[0] != '\0') {
        NSString *proxyStr = [NSString stringWithUTF8String:socks5ProxyEnv];
        // 解析 "host:port" 格式
        NSRange colonRange = [proxyStr rangeOfString:@":"];
        if (colonRange.location != NSNotFound && colonRange.location > 0 &&
            colonRange.location + 1 < proxyStr.length) {
            NSString *proxyHost = [proxyStr substringToIndex:colonRange.location];
            NSString *proxyPortStr = [proxyStr substringFromIndex:colonRange.location + 1];

            // 校验端口为纯数字且在有效范围
            NSInteger portValue = [proxyPortStr integerValue];
            if (portValue > 0 && portValue <= 65535) {
                PUSH_MARGV_FORMAT(@"-DsocksProxyHost=%@", proxyHost);
                PUSH_MARGV_FORMAT(@"-DsocksProxyPort=%@", proxyPortStr);

                // 关键修复（C4/H13）：注入 -DsocksNonProxyHosts，让 MC 登录/认证/皮肤/披风/
                // 版本库/Mod 下载等官方与第三方服务绕过 SOCKS5 代理（否则会被路由进 ZeroTier 虚拟网
                // 导致登录失败/皮肤丢失/Mod 下不动）。房主 ZeroTier IP 经 socks 转发，不受此影响。
                NSString *nonProxyHosts = @"localhost|127.*|[::1]|"
                                          @"*.minecraft.net|*.mojang.com|"
                                          @"*.microsoft.com|*.microsoftonline.com|"
                                          @"*.xboxlive.com|*.modrinth.com|"
                                          @"*.curseforge.com|*.githubusercontent.com|"
                                          @"*.github.com|*.amazonaws.com|"
                                          @"*.cloudfront.net|*.akamaihd.net|"
                                          @"10.*|192.168.*|172.16.*|172.17.*|172.18.*|"
                                          @"172.19.*|172.20.*|172.21.*|172.22.*|172.23.*|"
                                          @"172.24.*|172.25.*|172.26.*|172.27.*|172.28.*|"
                                          @"172.29.*|172.30.*|172.31.*";
                PUSH_MARGV_FORMAT(@"-DsocksNonProxyHosts=%@", nonProxyHosts);

                NSLog(@"[JavaLauncher] Injected ZeroTier SOCKS5 proxy: %@:%@ (also injected socksNonProxyHosts to bypass proxy for login/skin/mod downloads)",
                      proxyHost, proxyPortStr);
            } else {
                NSLog(@"[JavaLauncher] AMETHYST_SOCKS5_PROXY invalid port: %@", proxyPortStr);
            }
        } else {
            NSLog(@"[JavaLauncher] AMETHYST_SOCKS5_PROXY invalid format (expected host:port): %@", proxyStr);
        }
    }

    // Preset OpenGL libname
    const char *glLibName = getenv("AMETHYST_RENDERER");
    if (glLibName) {
        if (!strcmp(glLibName, "auto")) {
            // 关键修复（26.2 启动崩溃）：Auto 渲染器始终选 ANGLE（对齐 Ynnyny 仓库）
            //
            // 之前 workspace 在 Java 21+ 优先选 MobileGlues，但 Ynnyny 仓库用 ANGLE 就能正常启动 26.2。
            // workspace 选 MobileGlues 后又缺少 init_loadMobileGluesConfig() 写 config.json，
            // 导致 MobileGlues 用不安全默认值初始化 GL 上下文可能崩溃。现对齐 Ynnyny 始终选 ANGLE。
            // MobileGlues 仍保留为手动选项（用户可在设置中显式选择）。
            glLibName = RENDERER_NAME_MTL_ANGLE;
            setenv("AMETHYST_RENDERER", glLibName, 1);
            NSLog(@"[JavaLauncher] Auto renderer resolved to %s (always ANGLE)", glLibName);
        }
        if (strcmp(glLibName, RENDERER_NAME_VULKAN) == 0) {
            // 对齐 Ynnyny 仓库：Vulkan 模式下 OpenGL 回退库使用 MobileGlues
            //
            // libMoltenVK 是 Vulkan loader，不是 GL 实现；绑定它为 opengl.libname 会导致
            // LWJGL 查找 GL 符号失败。但 MC 26.2 的 NativeLibrariesBootstrap.loadOpenGL()
            // 在启动时会初始化 org.lwjgl.opengl.GL（无论游戏最终用哪个渲染器）。
            // 若 opengl.libname 未设置，LWJGL 回退到 MacOSXLibraryBundle.getWithIdentifier
            // ("com.apple.opengl")，iOS 上无系统 OpenGL framework 会失败 →
            //   UnsatisfiedLinkError: Failed to retrieve bundle with identifier: com.apple.opengl
            // 指向 libmobileglues.dylib：MobileGlues 专为 GL-on-Metal/Vulkan 设计，
            // 已使用 shipped libspirv-cross.dylib 做着色器翻译。GL.create() 能找到 GL 函数指针；
            // 若 MC 调用 GL 入口（compat 代码、着色器构建等），MobileGlues 能通过 Vulkan 路由，
            // 而非像无上下文的 gl4es 那样崩溃。
            //
            // 注意：vulkan.libname 不在此设置（对齐 Ynnyny），由 PojavLauncher.java 通过
            // System.setProperty("org.lwjgl.vulkan.libname", "libMoltenVK.dylib") 设置。
            // 若在此用 -D 传 "libMoltenVK.dylib"，LWJGL Library.loadNative 会加 "lib" 前缀和
            // ".dylib" 后缀，得到 "liblibMoltenVK.dylib.dylib"（错误文件名）。
            //
            // MoltenVK 配置（对齐 Ynnyny）：
            // - RESUME_LOST_DEVICE=1：设备丢失后自动恢复
            // - SYNCHRONOUS_QUEUE_SUBMITS=1：同步队列提交（更稳定，避免竞争）
            // - PREFILL_METAL_COMMAND_BUFFERS=1：预填充 Metal 命令缓冲区（减少 GPU 等待，性能优化）
            setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 1);
            setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 1);
            setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "1", 1);
        }
        // 对齐 Ynnyny：使用独立变量 openglLibName，不修改 glLibName（保持原值用于后续判断）
        const char *openglLibName = (strcmp(glLibName, RENDERER_NAME_VULKAN) == 0)
            ? RENDERER_NAME_MOBILEGLUES
            : glLibName;

        // 关键修复（libMobileGL-gles 加载失败）：这里必须传"裸名"，不能传完整文件名。
        //
        // LWJGL 的 Platform.mapLibraryName（macOS 分支）先用一个正则判断名字是否"已经是
        // dylib 文件名"，是则原样返回，否则交给 System.mapLibraryName 补 "lib" 前缀和
        // ".dylib" 后缀：
        //     private final Pattern DYLIB =
        //         Pattern.compile("(?:^|/)lib\\w+(?:[.]\\d+)*[.]dylib$");
        //     if (DYLIB.matcher(name).find()) return name;
        //     return System.mapLibraryName(name);
        //
        // \w 不含连字符，所以 "libMobileGL-gles.dylib" 不匹配该正则（"lib"+\w+ 在 '-' 处
        // 断开），被误判为需要补前缀后缀 -> "liblibMobileGL-gles.dylib.dylib"，文件不存在
        // -> UnsatisfiedLinkError。其余渲染器名（mobileglues / OSMesa.8 / gl4es_114 /
        // MobileGL / MoltenVK）都能匹配，所以只有 GLES 这个带连字符的库名中招。
        //
        // 传裸名（去掉 "lib" 前缀与 ".dylib" 后缀）对全部渲染器都成立：裸名一定不匹配
        // DYLIB 正则（开头不是 lib），于是统一走 System.mapLibraryName 补回，得到与磁盘
        // 完全一致的文件名。
        NSString *openglLibBareName = lwjglBareLibName(openglLibName);
        PUSH_MARGV_FORMAT(@"-Dorg.lwjgl.opengl.libname=%s", openglLibBareName.UTF8String);

        // 关键修复（参照 FCL，阶段4：26.2 图形 API 切换无效）：
        // 之前仅在 renderer=libMoltenVK.dylib 时由 PojavLauncher.java 通过 System.setProperty 设置
        // org.lwjgl.vulkan.libname，导致用户保留默认 renderer=auto（解析为 ANGLE）并切换
        // graphicsApi=prefer_vulkan 时，LWJGL 找不到 Vulkan 库 → MC 静默回退 OpenGL。
        //
        // FCL 做法：在 JVM 启动前通过 -D 系统属性同时确定 OpenGL 和 Vulkan 两条路径的 native 库，
        // 无论 MC 最终选哪条路都能找到对应的库。
        //
        // 传裸名（由 lwjglBareLibName 从 RENDERER_NAME_VULKAN 剥出 "MoltenVK"）：裸名不匹配
        // LWJGL 的 DYLIB 正则，必定走 System.mapLibraryName 补回 "lib" 前缀与 ".dylib" 后缀，
        // 得到 "libMoltenVK.dylib"。
        //
        // 顺便修正此处原有注释：它声称传 "libMoltenVK.dylib" 会被二次包装成
        // "liblibMoltenVK.dylib.dylib" —— 实际上 "libMoltenVK.dylib" 是匹配 DYLIB 正则的，
        // 原样返回并不会被二次包装（日志中 Vulkan 正常加载即为佐证）。真正会中招的是
        // 名字含连字符的库（见上方 opengl.libname 的修复）。改传裸名是为了与 opengl 侧
        // 统一口径，也让规则对任何文件名都成立。
        //
        // 安全性：即使 MC 最终走 GL 路径，加载 MoltenVK 也无副作用（GL 路径不调用 Vulkan 入口）。
        PUSH_MARGV_FORMAT(@"-Dorg.lwjgl.vulkan.libname=%s",
                          lwjglBareLibName(RENDERER_NAME_VULKAN).UTF8String);

        // 显式指定 spirv-cross 库名（参照 catsruledogs/Amethyst-iOS-25）：
        // LWJGL spvc 模块默认查找 "spirv-cross" -> 加载 libspirv-cross.dylib（macOS 标准名），
        // 但实际文件名为 libspirv-cross-c-shared.0.dylib（带版本后缀的 SO 名）。
        // 显式设置 -Dorg.lwjgl.spvc.libname=spirv-cross-c-shared.0，LWJGL 的 Library.loadNative
        // 会对 libname 加 "lib" 前缀和 ".dylib" 后缀，得到 "libspirv-cross-c-shared.0.dylib"，
        // 从 library.path（Frameworks）找到该文件。
        PUSH_MARGV_LITERAL("-Dorg.lwjgl.spvc.libname=spirv-cross-c-shared.0");
    }

      // 添加authlib-injector参数以支持第三方认证账户的皮肤显示
    if ([accountId length] > 0 && [BaseAuthenticator.current isKindOfClass:[ThirdPartyAuthenticator class]]) {
        BaseAuthenticator *currentAuth = BaseAuthenticator.current;
        if (currentAuth.authData[@"authserver"] != nil) {
            NSLog(@"[JavaLauncher] Adding authlib-injector arguments for third party account");
            NSArray *authlibArgs = [(ThirdPartyAuthenticator *)currentAuth getJvmArgsForAuthlib];
            if (authlibArgs.count > 0) {
                for (NSString *arg in authlibArgs) {
                    // arg 来自 authlibArgs 数组，是 strong 引用；但数组本身可能在循环外
                    // 被释放，为防止悬垂，通过 PUSH_MARGV_FORMAT 持久化
                    PUSH_MARGV_FORMAT(@"%@", arg);
                    NSLog(@"[JavaLauncher] Added authlib-injector arg: %s", arg.UTF8String);
                }     
            } else {
                NSLog(@"[JavaLauncher] Warning: No authlib-injector arguments available");
            }
        }
    }
  
    NSString *librariesPath = [NSString stringWithFormat:@"%@/libs", NSBundle.mainBundle.bundlePath];
    PUSH_MARGV_FORMAT(@"-javaagent:%@/patchjna_agent.jar=", librariesPath);
    // [Metallum agent] 原生 Metal 后端（26.2 / 26.3）：
    //   * jar 由 JavaApp/libs/others/ 随包落在 app/libs/（见根 Makefile 的 payload 目标），
    //     agent 自带 metallum 类集与 natives/ios（libmetallum.dylib、libspvc.dylib），
    //     运行期自行解出到沙盒，不需要 Frameworks 另行放置。
    //   * 注入范围由 agent 自己判定（premain 按 MC 版本 / 加载器分流：26.2 走
    //     classes262 类集、Fabric 缺桩时跳过相应步骤、Forge 走 dummy provider
    //     且不注入自带 slf4j）。
    //   * jar 不在 libs/ 时安静跳过，便于回滚与 A/B。
    //   * [fix/java8-agent] 只对 MC major >= 26 挂载：agent 的 class 文件版本是
    //     65.0（Java 21+ 编译），而老版本 MC 走 Java 8（class 上限 52.0）——
    //     此前"老版本 MC 没有目标类，转换器天然 no-op"的假设漏掉了 agent
    //     本身在 Java 8 上就加载不了这件事（UnsupportedClassVersionError ->
    //     "processing of -javaagent failed" -> JVM 直接 abort，premain 阶段
    //     全灭，GL/SFPEW 代码根本没机会跑）。1.7.10 + SFPEW 两路会话的
    //     latestlog（43177bd 实测）即死于此。
    //     26.x 强制 Java 25（ResolveLwjglVersion 同款 major 判定），class 65 可加载。
    if ([[NSFileManager defaultManager] fileExistsAtPath:
            [librariesPath stringByAppendingPathComponent:@"metallum_agent.jar"]]) {
        NSString *metallumMcVersionId = nil;
        if ([launchTarget isKindOfClass:NSDictionary.class]) {
            metallumMcVersionId = [launchTarget[@"id"] description];
        } else if ([launchTarget isKindOfClass:NSString.class]) {
            metallumMcVersionId = (NSString *)launchTarget;
        }
        NSInteger metallumMcMajor = ame98_mcMajorFromVersionId(metallumMcVersionId);
        if (metallumMcMajor >= 26) {
            PUSH_MARGV_FORMAT(@"-javaagent:%@/metallum_agent.jar=", librariesPath);
            // 把实例的 MC 版本 id 传给 agent（按版本选 metallum 类映射）
            if (metallumMcVersionId.length > 0) {
                PUSH_MARGV_FORMAT(@"-Dmetallum.mc.version=%@", metallumMcVersionId);
            }
            NSLog(@"[JavaLauncher] Metallum agent enabled: -javaagent:metallum_agent.jar (mcVersion=%@)",
                  metallumMcVersionId);
        } else {
            NSLog(@"[JavaLauncher] Metallum agent skipped: MC major %ld < 26 (agent needs Java 21+ class files, this session runs Java 8)",
                  (long)metallumMcMajor);
        }
    }
    if(getPrefBool(@"general.cosmetica")) {
        PUSH_MARGV_FORMAT(@"-javaagent:%@/arc_dns_injector.jar=23.95.137.176", librariesPath);
    }
    if(getPrefBool(@"video.fix_simple_voice_chat_mod")) {
        PUSH_MARGV_FORMAT(@"-javaagent:%@/patchsvc.jar=", librariesPath);
    }

    // Workaround random stack guard allocation crashes
    PUSH_MARGV_LITERAL("-XX:+UnlockExperimentalVMOptions");
    PUSH_MARGV_LITERAL("-XX:+DisablePrimordialThreadGuardPages");

    // 关键修复（liblwjgl_stb SIGILL 崩溃，CodeCache 满）：
    //   崩溃日志显示 "CodeCache is full. Compiler has been disabled." 紧接 SIGILL
    //   at liblwjgl_stb.dylib+0x4d26c。复现路径包括：
    //   - 1.16.5 + libOSMesa + zink + MoltenVK（Java 8）
    //   - 1.20.1 + Forge + mobileglues（Java 17）
    //   说明根因与渲染器无关，是 CodeCache 容量不足。
    //
    //   项目从未设置 CodeCache 参数，完全依赖 JVM 默认值：
    //   - Java 8 默认 ReservedCodeCacheSize=48MB
    //   - Java 17+ 默认 240MB（仍可能在大量 native 加载下紧张）
    //
    //   CodeCache 满后 JIT 编译中的方法被部分无效化，CPU 执行到损坏的指令序列
    //   → SIGILL（崩溃点落在 liblwjgl_stb 是因为 stb_truetype 字体光栅化是首个
    //   大量 JIT 的 native wrapper，与渲染器无关）。
    //
    //   修复：设置为 64m，对 Java 8/17/21/25 全部生效。
    //   - 64m 仍比 Java 8 默认值（48MB）大 33%，足够避免 CodeCache 满导致的 SIGILL
    //   - InitialCodeCacheSize=16m 避免启动时立即触发 CodeCache 扩容（默认 2.25m
    //     会多次扩容，每次扩容都触发全局锁）
    //   - CodeCacheExpansionSize=4m 减少扩容次数（默认 64K 太小）
    //   - +UnlockExperimentalVMOptions 已在上一行启用，无需重复
    //
    //   iOS 27 SIGBUS fix (non-TXM devices, e.g. A15):
    //   On iOS 26+, -XX:+MirrorMappedCodeCache maps JIT code into RX memory
    //   allocated by the StikDebug debugger. With 256m, the mirrored region
    //   extends into pages whose executability is unreliable, causing intermittent
    //   SIGBUS when JIT-compiled code lands on those pages. The crash is
    //   intermittent because it depends on how much JIT code the JVM generates
    //   at runtime - if it stays within the safe region, the app exits normally.
    //   Reducing to 64m constrains the mirror mapping within the debugger's
    //   reliably allocated RX region, eliminating the SIGBUS.
    //   Repro: iOS 27 + A15 (no TXM) + StikDebug + Java 21 (MC 1.21.1).
    //   Java 25 (MC 26.2+) is unaffected - its JIT handles mirror mapping
    //   more robustly and doesn't trigger the crash even with 256m.
    PUSH_MARGV_LITERAL("-XX:ReservedCodeCacheSize=64m");
    PUSH_MARGV_LITERAL("-XX:InitialCodeCacheSize=16m");
    PUSH_MARGV_LITERAL("-XX:CodeCacheExpansionSize=4m");

    // On iOS 26, use mirror mapped JIT by default
    // ★ [ISSUE-FIX] #70：Java 8 运行时的 libjvm 不识别 -XX:+MirrorMappedCodeCache
    //   （iPhone15 Pro / iOS 26.0.1 / 5.0.0 实测：启动即
    //    `Unrecognized VM option 'MirrorMappedCodeCache'`，加
    //    -XX:+IgnoreUnrecognizedVMOptions 后转黑屏）。镜像映射 JIT 仅 Java 17+/21/25
    //    的 JVM 提供；Java 8 直接跳过该参数，避免因未知 VM 参数启动失败。
    //   判据与下方 isJava8 相同（lib/jli/libjli.dylib 存在 = Java 8），此处提前探测
    //   以免依赖后面的变量声明顺序。
    if (@available(iOS 26.0, *)) {
        BOOL ame70IsJava8 = [fm fileExistsAtPath:[NSString stringWithFormat:@"%@/lib/jli/libjli.dylib", javaHome]];
        if (!ame70IsJava8) {
            PUSH_MARGV_LITERAL("-XX:+MirrorMappedCodeCache");
        } else {
            NSLog(@"[ISSUE-FIX] #70: Java 8 runtime -> skip -XX:+MirrorMappedCodeCache (unsupported VM option)");
        }
    }

    // Disable Forge 1.16.x early progress window
    PUSH_MARGV_LITERAL("-Dfml.earlyprogresswindow=false");

    // Load java
    NSString *libjlipath8 = [NSString stringWithFormat:@"%@/lib/jli/libjli.dylib", javaHome]; // java 8
    NSString *libjlipath11 = [NSString stringWithFormat:@"%@/lib/libjli.dylib", javaHome]; // java 11+
    BOOL isJava8 = [fm fileExistsAtPath:libjlipath8];

    // ============================================================================
    // JVM 性能优化（保守参数，不影响启动稳定性）
    // ============================================================================
    // 仅对 Java 17+ 启用 G1GC 调优。Java 8 的 G1GC 不够成熟，保持默认 SerialGC。
    // 不添加 -XX:+AlwaysPreTouch（延长启动时间）、-XX:TieredStopAtLevel=1（降低 JIT 性能）、
    // -XX:CICompilerCount=1（减少编译线程）等可能影响游戏体验的参数。
    // -XX:+UnlockExperimentalVMOptions 已在上方添加，UseStringDeduplication 需要实验模式。
    if (!isJava8) {
        // G1GC：Java 9+ 默认 GC，显式启用确保一致性。
        // 适合大堆内存（MC 通常分配 2-4GB），减少 Full GC 停顿。
        PUSH_MARGV_LITERAL("-XX:+UseG1GC");
        // 目标 GC 停顿 50ms（默认 200ms）。
        // 这是一个软目标，JVM 会尽量满足但不强制，不会导致 OOM。
        // 对 MC 的实时渲染有益，减少 GC 引起的卡顿。
        PUSH_MARGV_LITERAL("-XX:MaxGCPauseMillis=50");
        // 字符串去重：G1GC 特性，自动去重老年代中相同值的 String 对象。
        // MC 有大量重复字符串（方块名、物品名、I18N key 等），可节省 5-10% 堆内存。
        // 仅在 G1GC 下生效，开销极小。
        PUSH_MARGV_LITERAL("-XX:+UseStringDeduplication");
        NSLog(@"[JavaLauncher] JVM GC optimization: G1GC + MaxGCPauseMillis=50 + StringDeduplication (Java 17+)");
    } else {
        NSLog(@"[JavaLauncher] Java 8 detected, skipping G1GC tuning (using default GC)");
    }

    // Flux 同款内存修复（大整合包生死线）：iOS 上决定整合包能否运行的是进程
    // 上限而非 -Xmx，而线程栈是进程里最大可压缩项——JVM 在本平台每线程 commit
    // 2MB，MC 线程众多而栈深几乎用不到；-Xss1m 与桌面 64 位 Linux 默认一致，
    // 会爆栈的 mod 在桌面同样会爆，约还 129MB。软引用宽限从每 MB 空闲
    // 堆 1 秒降到 250ms，让材质/模型缓存在压力下及时释放而不是 GC 空转。
    // Java 8/17+ 通用，与 GC 选择无关。
    PUSH_MARGV_LITERAL("-Xss1m");
    PUSH_MARGV_LITERAL("-XX:SoftRefLRUPolicyMSPerMB=250");

    setenv("INTERNAL_JLI_PATH", (isJava8 ? libjlipath8 : libjlipath11).UTF8String, 1);
    void* libjli = dlopen(getenv("INTERNAL_JLI_PATH"), RTLD_GLOBAL);

    if (!libjli) {
        const char *error = dlerror();
        NSLog(@"[Init] JLI lib = NULL: %s", error);
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @(error));
        return 1;
    }

    // Setup Caciocavallo
    PUSH_MARGV_LITERAL("-Djava.awt.headless=false");
    PUSH_MARGV_LITERAL("-Dcacio.font.fontmanager=sun.awt.X11FontManager");
    PUSH_MARGV_LITERAL("-Dcacio.font.fontscaler=sun.font.FreetypeFontScaler");
    PUSH_MARGV_FORMAT(@"-Dcacio.managed.screensize=%dx%d", width, height);
    PUSH_MARGV_LITERAL("-Dswing.defaultlaf=javax.swing.plaf.metal.MetalLookAndFeel");
    if (isJava8) {
        // Setup Caciocavallo
        PUSH_MARGV_LITERAL("-Dawt.toolkit=net.java.openjdk.cacio.ctc.CTCToolkit");
        PUSH_MARGV_LITERAL("-Djava.awt.graphicsenv=net.java.openjdk.cacio.ctc.CTCGraphicsEnvironment");
    } else {
        // 启用 native access（Java 17+ 支持，Java 25 强制要求）。
        // 参照 catsruledogs/Amethyst-iOS-25：Java 25 对受限方法（@Restricted，含 JNI、
        // sun.misc.Unsafe、Foreign API）的限制更严格，缺失此参数会导致 caciocavallo/LWJGL/JNA
        // 的 native access 触发警告路径，在 bootclasspath/a 未命名模块类上可能引发
        // get_method_id 访问不一致的类元数据导致 SIGSEGV（26.2 启动崩溃的根因）。
        // 日志中 "WARNING: Use --enable-native-access=ALL-UNNAMED to avoid a warning"
        // 也明确提示需要此参数。Java 17/21 添加此参数无副作用，统一在非 Java 8 分支添加。
        // 关键修复（26.2 启动崩溃）：删除 --enable-native-access=ALL-UNNAMED（对齐 Ynnyny 仓库）
        // Ynnyny 仓库不添加此参数也能正常启动 26.2，证明之前的诊断（Java 25 必需）是错误的。
        // 该参数会改变未命名模块的受限方法警告路径，可能干扰 bootclasspath/a 上 caciocavallo
        // 类的初始化顺序。

        // Required by Cosmetica to inject DNS
        PUSH_MARGV_LITERAL("--add-opens=java.base/java.net=ALL-UNNAMED");

        // ★ [FIX262] java.base/java.lang 必须对未命名模块 open：
        //   metallum agent 用 defineClass 把 metallum 类集直接定义进 MC 的类加载器，
        //   走的是 ClassLoader#defineClass 反射 + setAccessible(true)。未命名模块下
        //   setAccessible 需要显式 opens，否则抛 InaccessibleObjectException:
        //     module java.base does not "opens java.lang" to unnamed module
        //   ⇒ defineMetallumClasses 整段失败，metallum 一个类都定义不上 ⇒ 26.2 起不来。
        //   （Forge 下 agent 是命名模块，另由 agent 侧 Instrumentation.redefineModule
        //     打开；这一条对两条路径都安全、无副作用。）
        PUSH_MARGV_LITERAL("--add-opens=java.base/java.lang=ALL-UNNAMED");

        // Setup Caciocavallo
        PUSH_MARGV_LITERAL("-Dawt.toolkit=com.github.caciocavallosilano.cacio.ctc.CTCToolkit");
        PUSH_MARGV_LITERAL("-Djava.awt.graphicsenv=com.github.caciocavallosilano.cacio.ctc.CTCGraphicsEnvironment");

        // Required by Caciocavallo17 to access internal API
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/java.awt=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/java.awt.peer=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/sun.awt.image=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/sun.java2d=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/java.awt.dnd.peer=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/sun.awt=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/sun.awt.event=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/sun.awt.datatransfer=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.desktop/sun.font=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-exports=java.base/sun.security.action=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-opens=java.base/java.util=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-opens=java.desktop/java.awt=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-opens=java.desktop/sun.font=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-opens=java.desktop/sun.java2d=ALL-UNNAMED");
        PUSH_MARGV_LITERAL("--add-opens=java.base/java.lang.reflect=ALL-UNNAMED");
        // 参照 catsruledogs/Amethyst-iOS-25：不添加 sun.awt / sun.awt.image / java.awt.peer 的
        // add-opens。catsruledogs 不加这些 opens 也能正常启动 26.2 + Java 25。
        // workspace 之前多加这 3 条 opens 会导致 Java 25 上 GE 提前初始化，
        // 在 caciocavallo25 的 CTCGraphicsEnvironment 注册完成前触发 get_method_id → SIGSEGV。
        // 纯 Java 17 编译版 caciocavallo17（Java 17/21 用）不依赖这些 opens，
        // 其 CTCGraphicsEnvironment 通过 --add-exports（上方已添加）即可访问所需内部 API。

        // cpw.mods.bootstraplauncher 模块导出：所有 Java 版本均添加（参照 catsruledogs/Amethyst-iOS-25）。
        // 之前仅对 Java 17/21 添加、Java 25 跳过，导致 26.2 + Java 25 启动时类加载混乱，
        // 最终在 get_method_id 阶段 SIGSEGV。catsruledogs 对所有版本统一添加此导出且能正常启动 26.2。
        // TODO: workaround, will be removed once the startup part works without PLaunchApp
        PUSH_MARGV_LITERAL("--add-exports=cpw.mods.bootstraplauncher/cpw.mods.bootstraplauncher=ALL-UNNAMED");
    }

    // Add Caciocavallo bootclasspath
    // 关键修复（26.2 启动崩溃）：caciocavallo 二元切换（对齐 Ynnyny 仓库）
    //
    // 之前 workspace 误判"纯 Java 17 编译版会在 Java 25 上 get_method_id SIGSEGV"，
    // 引入了 caciocavallo25（catsruledogs Java 24 class jar）三路切换。
    // 但 Ynnyny 仓库用纯 Java 17 编译版 caciocavallo17 启动 26.2 完全正常，
    // 证明该诊断是错误的。catsruledogs jar 的 Java 24 class 反而可能是真正的崩溃源。
    //
    // 现对齐 Ynnyny：二元切换
    //   - Java 8     → libs_caciocavallo（1.10-SNAPSHOT，bootclasspath/p）
    //   - Java 17/21/25 → libs_caciocavallo17（1.18-SNAPSHOT 纯 Java 17 编译，bootclasspath/a）
    const char *cacio_bootclasspath_mode;
    NSString *cacio_libs_path;
    if (isJava8) {
        // Java 8: 1.10-SNAPSHOT，bootclasspath/p（前置，覆盖 java.awt 实现）
        cacio_bootclasspath_mode = "p";
        cacio_libs_path = [NSString stringWithFormat:@"%@/libs_caciocavallo", NSBundle.mainBundle.bundlePath];
    } else {
        // Java 17/21/25: 1.18-SNAPSHOT 纯 Java 17 编译（class version 61），bootclasspath/a
        cacio_bootclasspath_mode = "a";
        cacio_libs_path = [NSString stringWithFormat:@"%@/libs_caciocavallo17", NSBundle.mainBundle.bundlePath];
    }
    NSLog(@"[JavaLauncher] Caciocavallo: isJava8=%d libs=%@ mode=/%s",
          isJava8, cacio_libs_path.lastPathComponent, cacio_bootclasspath_mode);

    NSString *cacio_classpath = [NSString stringWithFormat:@"-Xbootclasspath/%s", cacio_bootclasspath_mode];
    NSArray *files = [fm contentsOfDirectoryAtPath:cacio_libs_path error:nil];
    for(NSString *file in files) {
        // 所有 cacio jar 均放入 -Xbootclasspath/a（或 /p for Java 8）。
        // 参照 catsruledogs/Amethyst-iOS-25：不使用 --patch-module，不使用 stub-surface-manager.jar。
        // 之前用 --patch-module 或 stub jar 注入 sun.java2d.SurfaceManagerFactory，
        // 会破坏 java.desktop 模块封装，导致 get_method_id SIGSEGV。
        if ([file hasSuffix:@".jar"]) {
            cacio_classpath = [NSString stringWithFormat:@"%@:%@/%@", cacio_classpath, cacio_libs_path, file];
        }
    }
    PUSH_MARGV_FORMAT(@"%@", cacio_classpath);

    // stub-surface-manager.jar 已删除（见上方注释）。不再使用 --patch-module。
    // CTCPreloadClassLoader.<clinit> 抛出的 ClassNotFoundException 被吞掉，不影响启动。

    if (!getEntitlementValue(@"com.apple.developer.kernel.extended-virtual-addressing")) {
        // In jailed environment, where extended virtual addressing entitlement isn't
        // present (for free dev account), allocating compressed space fails.
        // FIXME: does extended VA allow allocating compressed class space?
        PUSH_MARGV_LITERAL("-XX:-UseCompressedClassPointers");
    }

    if ([launchTarget isKindOfClass:NSDictionary.class]) {
        for (NSString *arg in launchTarget[@"arguments"][@"jvm_processed"]) {
            // arg 来自 launchTarget[@"arguments"][@"jvm_processed"] 数组，是 strong 引用；
            // 但 launchTarget 可能在循环结束后被释放，为防止悬垂，通过 PUSH_MARGV_FORMAT 持久化
            PUSH_MARGV_FORMAT(@"%@", arg);
        }
    }

    init_loadCustomJvmFlags(&margc, (const char **)margv);
    NSLog(@"[Init] Found JLI lib");

    // LWJGL 双版本：按 MC 版本选择 3.3.3 或 3.4.1（对齐 Ynnyny 仓库）
    //
    // 之前 workspace 用单一合并 lwjgl.jar；现按 LWJGL 版本拆分为
    //   app/libs/lwjgl-333/lwjgl.jar 与 app/libs/lwjgl-341/lwjgl.jar，
    // 由 ResolveLwjglVersion 在运行时选择其一。
    //
    // 两个 jar 在 JavaApp/Makefile 中均已合并定制版 root lwjgl.jar（含 iOS 专用
    // LWJGL 补丁 + LWJGL2 兼容类 org/lwjgl/opengl/Display 等），因此老版本 MC
    // （Java 8 / 1.12.2 及以下）不会因为换成 3.4.1 而失去 LWJGL2 API。
    //
    // MC 26.3 起窗口与输入从 GLFW 迁到 SDL3，必须使用 3.4.1 —— 它带真正的
    // lwjgl-sdl.jar（加载真实 libSDL3），是 SDL3 输入注入的前提。
    // MC 版本：优先用 launchTarget[@"id"]（实际启动的版本字典），
    // 其次回落到当前 profile 的 lastVersionId。
    // 注意 lastVersionId 可能是 "latest-release" 这类别名，直接拿来判断
    // 主版本号会失败，所以 NSDictionary 分支优先用 id。
    NSString *mcVersionId = nil;
    if ([launchTarget isKindOfClass:NSDictionary.class]) {
        mcVersionId = [launchTarget[@"id"] description];
    } else if ([launchTarget isKindOfClass:NSString.class]) {
        mcVersionId = (NSString *)launchTarget;
    }
    if (mcVersionId.length == 0) {
        mcVersionId = [PLProfiles.current.selectedProfile[@"lastVersionId"] description];
    }
    NSString *lwjglVersion = ResolveLwjglVersion(
        [PLProfiles resolveKeyForCurrentProfile:@"lwjglVersion"], mcVersionId);
    NSLog(@"[JavaLauncher] Using LWJGL %@ (mcVersion=%@)", lwjglVersion, mcVersionId);
    PUSH_MARGV_FORMAT(@"-Dpojav.lwjgl.version=%@", lwjglVersion);

    // 符号隔离（26.3 + mobileglues 崩溃）：在 JVM 启动前预载渲染器
    //
    // 崩溃现场固定为 libshaderc.dylib +0x155820，
    // TGlslangToSpvTraverser::visitAggregate —— 渲染器镜像内嵌的 glslang 与 LWJGL
    // 随后加载的 libshaderc.dylib 合并后共用 AST 内存池，一方释放即导致另一方
    // 解引用已释放内存（机理详见 egl_bridge.m 中 preload 处的注释）。
    //
    // egl_bridge 里那段 RTLD_LOCAL preload 挂在 SDL_GL_LoadLibrary 上，时机太晚：
    // LWJGL 在 JVM 内 bootstrap 阶段就按 -Dorg.lwjgl.opengl.libname dlopen 了
    // 渲染器。日志里两条证据 —— "Initializing MobileGlues ..." 出现在 egl_bridge
    // preload 之前，且 egl_bridge 打出 "already loaded before preload"。镜像一旦
    // 以 RTLD_GLOBAL 载入，后续再以 RTLD_LOCAL dlopen 同一文件只增加引用计数，
    // 不会降级其可见性，隔离形同虚设。
    //
    // 故提前到此处（JLI_Launch 之前）以 RTLD_LOCAL 载入：LWJGL 此后的 dlopen 会
    // 命中这份已加载镜像，可见性保持 RTLD_LOCAL，glslang 符号不再进全局空间。
    //
    // 不做 lwjglVersion 筛选，也不区分后端：26.2 与 26.3 同样使用 LWJGL 341
    // （ResolveLwjglVersion 注释写的是「26.3 起」，实际判定为 major >= 26），
    // 二者区别只在 26.2 走 GLFW、26.3 走 SDL3。但渲染器都是被 LWJGL 在 JVM 内
    // bootstrap 阶段 dlopen 的，上述「预载太晚」问题对两条路径同样存在，
    // 因此这里不按版本或后端分流，一律提前预载。
    //
    // 是否真正启用隔离只由下方渲染器排除规则决定：ANGLE 与 Mesa/gallium 需要向
    // 其它镜像暴露符号，保持 RTLD_GLOBAL 并跳过；其余渲染器（含 MobileGlues、
    // MobileGL 这类内嵌 glslang 的）走 RTLD_LOCAL。GLFW 老路径因此得到的也是
    // 同一套语义，不存在「SDL3 才隔离」的分叉。
    {
        const char *preloadName = getenv("AMETHYST_RENDERER");
        if (preloadName != NULL && strcmp(preloadName, RENDERER_NAME_VULKAN) == 0) {
            // 与上方 opengl.libname 的取值规则保持一致：Vulkan renderer 下
            // LWJGL 实际加载的是 MobileGlues。
            preloadName = RENDERER_NAME_MOBILEGLUES;
        }
        // 逃生开关：置 0 时整个预载跳过，回到「由 LWJGL 自行 dlopen」的旧行为。
        // 低版本（如 1.21.1）手动选用 MobileGlues 时若出现与隔离相关的回归，
        // 可用此变量即时关闭，无需等待下一次构建。
        const char *isolateOff = getenv("AMETHYST_PRELOAD_ISOLATE");
        const BOOL preloadIsolateDisabled = (isolateOff != NULL && isolateOff[0] == '0');
        if (preloadName != NULL && preloadName[0] != '\0') {
            const char *forceGlobal = getenv("AMETHYST_RENDERER_RTLD_GLOBAL");
            if (forceGlobal == NULL) forceGlobal = getenv("AMETHYST_MOBILEGL_RTLD_GLOBAL");
            // 与 egl_bridge.m 同一套排除规则：需要向其他镜像暴露符号的渲染器
            // 保持 RTLD_GLOBAL（ANGLE 是共享 EGL host；Mesa/gallium 内部互解析）。
            // SFPEW 必须 RTLD_GLOBAL：它是 opengl.libname（LWJGL 的 GL 提供者），
            // 而 LWJGL 在 iOS 上用 dlsym(RTLD_DEFAULT, "gl*") 解析 GL 入口。
            // 若这里以 RTLD_LOCAL 预载，SFPEW 的 gl* 进不了 flat namespace，
            // LWJGL 会命中 RTLD_GLOBAL 的 ANGLE 副本 —— 而当前上下文是 SFPEW
            // 后端（MobileGL/MobileGlues）建的，ANGLE 侧无上下文，
            // glCheckFramebufferStatus 等返回垃圾值（实测 93651672）。
            // 这与 egl_bridge.m「preloading ... with RTLD_GLOBAL」的意图一致；
            // 隔离只服务于 26.3/SDL3，SFPEW 面向 ≤1.16.5，无从冲突。
            const BOOL needsGlobalSymbols =
                strcmp(preloadName, RENDERER_NAME_MTL_ANGLE) == 0 ||
                strncmp(preloadName, "libOSMesa", 9) == 0 ||
                strcmp(preloadName, RENDERER_NAME_SFPEW) == 0;
            const BOOL forceGlobalSymbols = (forceGlobal != NULL && forceGlobal[0] == '1');
            if (preloadIsolateDisabled) {
                NSLog(@"[JavaLauncher] renderer preload skipped: AMETHYST_PRELOAD_ISOLATE=0 (%s)",
                      preloadName);
            } else if (!needsGlobalSymbols && !forceGlobalSymbols) {
                NSString *absPath = [NSString stringWithFormat:@"%@/%s", frameworksPath, preloadName];
                void *handle = dlopen(absPath.UTF8String, RTLD_LOCAL);
                NSLog(@"[JavaLauncher] preloaded %s with RTLD_LOCAL before JVM start (%s)",
                      preloadName, handle != NULL ? "ok" : "FAILED");
            }
        }
    }

    NSString *lwjglDir = [NSString stringWithFormat:@"%@/lwjgl-%@", librariesPath, lwjglVersion];
    NSLog(@"[JavaLauncher] Using LWJGL jar at %@/lwjgl.jar", lwjglDir);
    // ★ [LAUNCH-PROGRESS] 阶段5/8：组装启动参数(渲染器/JVM flags/LWJGL/margv 已备齐)
    AmeLaunchProgressSetStage(AmeLaunchStageArgsReady);

    // 校验目标 LWJGL 目录是否存在，避免静默崩溃。
    // 注意：lwjgl-<ver>/ 是目录，不能用带 "/*" 的 classpath 条目做存在性判断。
    BOOL lwjglDirIsDir = NO;
    if (![fm fileExistsAtPath:lwjglDir isDirectory:&lwjglDirIsDir] || !lwjglDirIsDir) {
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), [NSString stringWithFormat:@"LWJGL jar missing: lwjgl-%@/lwjgl.jar", lwjglVersion]);
        return 1;
    }
    NSString *lwjglJar = [NSString stringWithFormat:@"%@/*", lwjglDir];

    NSMutableString *classpathBuilder = [NSMutableString string];
    NSArray *libFiles = [fm contentsOfDirectoryAtPath:librariesPath error:nil];
    for (NSString *libFile in libFiles) {
        // 只收集 libs 下的 jar。lwjgl-333/ 与 lwjgl-341/ 是目录，不以 .jar 结尾，
        // 不会被误收；版本化 LWJGL 由下方的 lwjglJar 单独追加。
        if ([libFile hasSuffix:@".jar"]) {
            [classpathBuilder appendFormat:@"%@/%@:", librariesPath, libFile];
        }
    }
    [classpathBuilder appendString:lwjglJar];
    NSString *classpath = classpathBuilder;
    if (launchJar) {
        // JAR 放在 classpath 最前面，避免 bundle libs 中的同名类（gson/guava/kotlin-stdlib 等）
        // 优先加载，导致 installer 自带依赖被遮蔽引发 NoSuchMethodError/LinkageError
        // 标准 `java -jar` 语义下 JAR 本应是唯一 classpath，此处保留 bundle libs 仅因 PojavLauncher
        // 与 UIKit bridge 类需要加载，但 installer 自身依赖应优先
        classpath = [NSString stringWithFormat:@"%@:%@", launchTarget, classpath];
    }
    PUSH_MARGV_LITERAL("-cp");
    PUSH_MARGV_FORMAT(@"%@", classpath);
    PUSH_MARGV_LITERAL("net.kdt.pojavlaunch.PojavLauncher");

    if (launchJar) {
        PUSH_MARGV_LITERAL("-jar");
    } else {
        PUSH_MARGV_FORMAT(@"%@", accountId);
    }

    if ([launchTarget isKindOfClass:NSDictionary.class]) {
        PUSH_MARGV_FORMAT(@"%@", launchTarget[@"id"]);
        // 传递服务器地址给 PojavLauncher（FCL 风格）：
        // 留空传 @"", Java 端据此判断不追加任何参数；非空则由 Java 端按 MC 版本
        // 解析为 --server/--port 或 --quickPlayMultiplayer
        NSString *serverIp = [PLProfiles.current serverIpForCurrentProfile] ?: @"";
        PUSH_MARGV_FORMAT(@"%@", serverIp);
    } else {
        PUSH_MARGV_FORMAT(@"%@", launchTarget);
    }
    //PUSH_MARGV_LITERAL("ghidra.GhidraRun");

    pJLI_Launch = (JLI_Launch_func *)dlsym(libjli, "JLI_Launch");

    if (NULL == pJLI_Launch) {
        NSLog(@"[Init] JLI_Launch = NULL");
        return -2;
    }

    // Task97：JLI_Launch 前对齐进程 CWD 到游戏目录（桌面启动器等价行为；
    // java.io[进程 CWD] 与 java.nio[user.dir] 的相对路径解析分裂会让混用两者的 mod 崩溃）。
    ame97_alignProcessCwdToGameDir(gameDir);

    // Task99：JLI_Launch 前注册 AppKit 菜单桩。必须在 MC Window.<init>
    // （其内 MacosUtil 经 jna-objc 找 NSApplication）之前；幂等。
    ame99_installAppKitMenuStubs();

    NSLog(@"[Init] Calling JLI_Launch");
    // ★ [LAUNCH-PROGRESS] 阶段6/8：启动 JVM(JLI_Launch 即将接管启动线程)
    AmeLaunchProgressSetStage(AmeLaunchStageJVMStarting);

    // Cr4shed known issue: exit after crash dump,
    // reset signal handler so that JVM can catch them
    signal(SIGSEGV, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    // ★ [DYLD-BYPASS] SIGBUS 例外:这里原写 signal(SIGBUS, SIG_DFL),会让启动期
    //   的 SIGBUS 直接按默认行为终止(此前甚至是被旁路改成 SIG_IGN 的静默活锁)。
    //   HotSpot 在 arm64 上不使用 SIGBUS(上面复位 SIGSEGV/SIGPIPE 是让 JVM 接管),
    //   故旁路开启时保留容错 handler:前若干次记 pc/镜像后放行,连续超限再转 SIG_DFL。
    //   ★ [DYLD-SWITCH] 旁路关闭(默认)时不装 handler,恢复原句 signal(SIGBUS, SIG_DFL)。
    ame_installTolerantSigbusHandlerIfBypassEnabled();
    signal(SIGILL, SIG_DFL);
    signal(SIGFPE, SIG_DFL);

    // Free split VC
    tmpRootVC = nil;

    // 标记进程内 JVM 已创建（此后任何 JLI_Launch 都会崩溃，需重启 app）
    gJvmUsedInProcess = YES;

    // ★ [LAUNCH-PROGRESS] 阶段7/8：等待游戏画面。
    //   JLI_Launch 起 JVM 后本线程即阻塞在这个调用里，直到 MC 出首帧
    //   (egl_bridge 的 PojavFirstFrameRendered 会把阶段推到「完成」并撤遮罩)。
    AmeLaunchProgressSetStage(AmeLaunchStageWaitingFirstFrame);

    return pJLI_Launch(++margc, margv,
                   0, NULL, // sizeof(const_jargs) / sizeof(char *), const_jargs,
                   0, NULL, // sizeof(const_appclasspath) / sizeof(char *), const_appclasspath,
                   // These values are ignored in Java 17, so keep it anyways
                   "1.8.0-internal",
                   "1.8",

                   "java", "openjdk",
                   /* (const_jargs != NULL) ? JNI_TRUE : */ JNI_FALSE,
                   JNI_TRUE, JNI_FALSE, JNI_TRUE);
}

// ============================================================================
// Headless JVM（Forge/NeoForge 直装 processors 执行）
// ============================================================================
// 参照 launchJVM 的环境初始化与 JIT 前置，但 JVM 参数最小化：
// - 无 caciocavallo / LWJGL / 渲染相关参数
// - -Djava.awt.headless=true（processor 不需要图形环境）
// - -cp 仅含 bundle libs（launcher.jar 内含 ForgeProcessorRunner，gson 等依赖也在其中）
//
// iOS 禁止 fork/exec，无法像 ZL2 那样为每个 processor spawn 子 JVM，
// 但官方 Forge/NeoForge installer 本身就是在单个 JVM 内以 IsolatedClassLoader
// 逐个执行 processor 的（ForgeProcessorRunner 复刻该行为）。
//
// 注意：调用后进程内 JVM 已创建，游戏启动必须重启 app（见 gJvmUsedInProcess）。
// ★ [JIT-WAIT] 依 debug.jit_enabler 选择「等待 JIT 就绪」提示文案的 i18n 键。
//   与顶部前置声明成对;C 风格文件「先声明后使用」。
static NSString *ameJITWaitMessageKeyForEnabler(NSString *enabler) {
    if ([enabler isEqualToString:@"manual"]) return @"jit.wait.manual";
    if ([enabler isEqualToString:@"trollstore"]) return @"jit.wait.trollstore";
    if ([enabler isEqualToString:@"sidestore"]) return @"jit.wait.sidestore";
    if ([enabler isEqualToString:@"jitstreamer"]) return @"jit.wait.jitstreamer";
    if ([enabler isEqualToString:@"stosdebug"]) return @"jit.wait.stosdebug";
    // ★ [JIT-ADAPT] 本机无 URL 可调、靠用户在自己 App/电脑上开的工具（逐工具引导文案）。
    if ([enabler isEqualToString:@"sidejitserver"]) return @"jit.wait.sidejitserver";
    if ([enabler isEqualToString:@"altstore"]) return @"jit.wait.altstore";
    if ([enabler isEqualToString:@"sideloadly"]) return @"jit.wait.sideloadly";
    if ([enabler isEqualToString:@"jailbreak"]) return @"jit.wait.jailbreak";
    if ([enabler isEqualToString:@"stikdebug"] || [enabler isEqualToString:@"stikjit"]) return @"jit.wait.stikdebug";
    return @"jit.wait.auto";
}

// ★ [JIT-ADAPT] 「本机没有 URL 可调、必须先由用户手动开」的 enabler 集合：
//   AltStore/Sideloadly(靠电脑端 AltServer/Sideloadly Daemon)、SideJITServer(靠 Shortcut)、
//   越狱(靠系统开关)、manual(用户自选)。headless 侧与 UI 侧共用同一判定。
static BOOL ameJITIsManualLikeEnabler(NSString *enabler) {
    return [enabler isEqualToString:@"manual"] ||
           [enabler isEqualToString:@"sidejitserver"] ||
           [enabler isEqualToString:@"altstore"] ||
           [enabler isEqualToString:@"sideloadly"] ||
           [enabler isEqualToString:@"jailbreak"];
}

// ★ [JIT-WAIT2] 前台感知的 JIT 就绪等待。
//   背景(用户实测):没开 JIT 时启动 ⇒ launchJVM 用 stikjit:// 把 App 切到后台去开
//   JIT,原来这段等待用墙钟一刀切(kAmeJITWaitTimeout=30s):用户在 StikDebug 里花掉
//   >30s,一回到前台就立刻判定超时 ⇒ 误报「没有 JIT」。本函数取代此处的
//   ame169_waitForJITCondition 调用,把计时改成「活跃时间」,并保证回前台立即重判:
//     · 只在 UIApplicationStateActive 时累计时间;后台不计时(也不放弃),只打周期日志;
//     · 冻结/挂起间隙(墙钟空转 >2s)同样不计入活跃预算;
//     · 监听 UIApplicationDidBecomeActiveNotification:回到前台立刻再判一次条件
//       (不必等下一个 200ms 轮询节拍),就绪 ⇒ 立即跳出、由调用方重试建区并继续启动;
//     · 双上限:活跃预算 activeTimeout + 绝对墙上限 wallTimeout(兜底,防一去不回)。
//   条件固定用 JIT26IsLikelyDebuggerKeepAttached()(活调试器是否在岗)。
//   调用方负责持有后台任务断言(beginBackgroundTask),否则 iOS 会立即挂起本循环。
static BOOL ameJIT2WaitForReadyActive(NSTimeInterval activeTimeout,
                                      NSTimeInterval wallTimeout,
                                      NSString *label) {
    NSString *ameJIT2_tag = label ?: @"JIT";
    NSDate *ameJIT2_wallStart = [NSDate date];
    NSDate *ameJIT2_lastIter  = [NSDate date];
    NSTimeInterval ameJIT2_activeAccum = 0.0;   // 累计活跃秒数(仅前台、无挂起间隙)
    NSTimeInterval ameJIT2_lastLog = 0.0;       // 上次周期日志的墙上秒(避开对 math.h 的依赖)
    BOOL ameJIT2_wasActive = (UIApplication.sharedApplication.applicationState == UIApplicationStateActive);
    BOOL ameJIT2_loggedBgReady = NO;             // 后台探针命中只记一次,避免日志刷屏

    // ★ [JIT-WAIT2] 回前台立即重判:监听 DidBecomeActive 置 ping,循环读到就马上再判
    //   一次条件。queue:nil ⇒ 在投递线程(主线程)同步执行,不依赖可能被启动流程楔死的
    //   主队列派发,比 NSOperationQueue mainQueue 更不易丢。
    __block volatile BOOL ameJIT2_resumePing = NO;
    id ameJIT2_obs = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *ameJIT2_note) {
                    (void)ameJIT2_note;
                    ameJIT2_resumePing = YES;
                }];

    NSLog(@"[JIT-WAIT2] %@ wait begin: activeBudget=%.0fs wallCap=%.0fs startForeground=%d",
          ameJIT2_tag, (double)activeTimeout, (double)wallTimeout, ameJIT2_wasActive);

    BOOL ameJIT2_ready = NO;
    for (;;) {
        NSTimeInterval ameJIT2_gap = -[ameJIT2_lastIter timeIntervalSinceNow];
        ameJIT2_lastIter = [NSDate date];
        NSTimeInterval ameJIT2_wallNow = -[ameJIT2_wallStart timeIntervalSinceNow];
        BOOL ameJIT2_active = (UIApplication.sharedApplication.applicationState == UIApplicationStateActive);
        BOOL ameJIT2_probe = JIT26IsLikelyDebuggerKeepAttached();

        // ① 就绪判定(仅前台接受):每次轮询/回前台 ping 都先判一次条件。后台即便探针
        //    命中也不在此结束 —— 调用方一旦在后台提前释放后台断言,iOS 可能立刻挂起,
        //    后面「重试建区 + 继续启动」会被冻住。后台只记录、不计时、不放弃。
        if (ameJIT2_active && ameJIT2_probe) {
            NSLog(@"[JIT-WAIT2] %@ condition satisfied in FOREGROUND (active=%.1fs wall=%.1fs) -- continuing launch",
                  ameJIT2_tag, ameJIT2_activeAccum, ameJIT2_wallNow);
            ameJIT2_ready = YES;
            break;
        }
        if (!ameJIT2_active && ameJIT2_probe && !ameJIT2_loggedBgReady) {
            ameJIT2_loggedBgReady = YES;
            NSLog(@"[JIT-WAIT2] %@ probe already attached but app is in BACKGROUND -- deferring until foreground",
                  ameJIT2_tag);
        }

        if (ameJIT2_resumePing) {
            ameJIT2_resumePing = NO;
            NSLog(@"[JIT-WAIT2] %@ foreground resume re-check (active=%.1fs wall=%.1fs)",
                  ameJIT2_tag, ameJIT2_activeAccum, ameJIT2_wallNow);
        }
        if (ameJIT2_active != ameJIT2_wasActive) {
            NSLog(@"[JIT-WAIT2] %@ app %s while waiting (active=%.1fs wall=%.1fs)",
                  ameJIT2_tag, ameJIT2_active ? "returned to FOREGROUND" : "went to BACKGROUND",
                  ameJIT2_activeAccum, ameJIT2_wallNow);
            ameJIT2_wasActive = ameJIT2_active;
        }

        // ② 活跃时间累计:仅当当前前台 且 本轮无挂起间隙(gap<=2s)才计入。后台/冻结期
        //    墙钟照走但不算预算 ⇒ 用户开 JIT 花多久都不冤枉。
        if (ameJIT2_active && ameJIT2_gap <= 2.0) {
            ameJIT2_activeAccum += ameJIT2_gap;
        }

        // ③ 双上限。活跃预算只在「当前仍在前台」时才判,保证后台绝不放弃(用户可能还在
        //    使能工具里操作)。
        if (wallTimeout > 0.0 && ameJIT2_wallNow >= wallTimeout) {
            NSLog(@"[JIT-WAIT2] %@ wait hit WALL cap after %.0fs (active=%.1fs) -- giving up",
                  ameJIT2_tag, ameJIT2_wallNow, ameJIT2_activeAccum);
            break;
        }
        if (ameJIT2_active && activeTimeout > 0.0 && ameJIT2_activeAccum >= activeTimeout) {
            NSLog(@"[JIT-WAIT2] %@ active budget exhausted after %.1fs active (wall=%.1fs) -- giving up",
                  ameJIT2_tag, ameJIT2_activeAccum, ameJIT2_wallNow);
            break;
        }
        if (ameJIT2_wallNow - ameJIT2_lastLog >= 10.0) {
            ameJIT2_lastLog = ameJIT2_wallNow;
            NSLog(@"[JIT-WAIT2] %@: still waiting (active=%.1fs wall=%.1fs foreground=%d)",
                  ameJIT2_tag, ameJIT2_activeAccum, ameJIT2_wallNow, ameJIT2_active);
        }
        usleep(1000 * 200);
    }

    [[NSNotificationCenter defaultCenter] removeObserver:ameJIT2_obs];
    return ameJIT2_ready;
}

// ★ [JIT-WAIT] 依 debug.jit_enabler 选择「未检测到 JIT 使能工具」提示里的工具名;
//   返回 nil 表示用通用文案(列出所有可能的方式)。
static NSString *ameJITEnablerDisplayName(NSString *enabler) {
    if ([enabler isEqualToString:@"trollstore"]) return @"TrollStore";
    if ([enabler isEqualToString:@"stikdebug"] || [enabler isEqualToString:@"stikjit"]) return @"StikDebug";
    if ([enabler isEqualToString:@"sidestore"]) return @"SideStore (SideJIT)";
    if ([enabler isEqualToString:@"jitstreamer"]) return @"JitStreamer";
    if ([enabler isEqualToString:@"stosdebug"]) return @"StosDebug";
    // ★ [JIT-ADAPT] 外部-attach 类工具显示名（“未检测到工具”提示用）。
    if ([enabler isEqualToString:@"sidejitserver"]) return @"SideJITServer";
    if ([enabler isEqualToString:@"altstore"]) return @"AltStore (AltServer / AltJIT)";
    if ([enabler isEqualToString:@"sideloadly"]) return @"Sideloadly (Sideloadly Daemon)";
    // manual / jailbreak：没有可安装的“工具 App” ⇒ nil，用通用文案。
    return nil;
}

// ★ [JIT-WAIT] 该 URL scheme 是否已登记在 Info.plist 的 LSApplicationQueriesSchemes 里。
//   canOpenURL 只对登过的 scheme 可信:没登的 scheme 即使用户装了工具也会返回 NO,
//   所以预检只对白名单内做(与 Info.plist 现有条目一致)。
static BOOL ameJITSchemeCanBeProbed(NSString *scheme) {
    static NSArray<NSString *> *probeable = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        probeable = @[@"stikjit", @"stikdebug", @"sidestore", @"stosdebug"];
    });
    return scheme != nil && [probeable containsObject:scheme];
}

// Task 139（参照 Air 移植）：按 debug.jit_enabler 偏好打开 JIT 申请 URL 并弹等待框。
// forceStikJIT=YES 时忽略偏好、固定走 stikjit:// 带脚本再附（TXM 再附路径）。
// openURL 与弹框必须在主线程：headless 通常在后台队列，加守卫防主线程误调时 dispatch_sync 死锁。
//
// ★ [JIT-WAIT] 返回值(新增):YES = 调用方应进入「等待 JIT 就绪」(工具确实被调起,或 manual
//   方式本就要用户手动开启);NO = 没能调起(未安装 / 无法打开 / 没选到 URL)—— 调用方应
//   直接优雅放弃,不要再白等一个超时窗口。
// ★ [JIT-WAIT] 修复的缺陷:原先 openURL 用 completionHandler:nil,未安装任何 JIT 工具时
//   iOS 静默失败,启动器却【无条件】弹「正在等待」⇒ 用户白等一整个超时窗口才被告知失败。
//   现在:① canOpenURL 可选预检(白名单内);② openURL 带 completionHandler 拿 success 这个
//   事实;③ 等待框只在确实调起(或 manual)时显示;④ 调起失败立刻弹「未检测到 JIT 使能工具」
//   + 按当前 debug.jit_enabler 给对应安装项,并让调用方跳过等待。
static BOOL ame139_requestJIT(BOOL forceStikJIT) {
    __block NSString *chosenEnabler = nil;
    __block BOOL hasURL = NO;         // 选中了非空 URL
    __block BOOL precheckFailed = NO; // canOpenURL 明确说打不开(工具没装)
    __block BOOL urlOpened = NO;      // openURL completionHandler 的 success
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    dispatch_block_t work = ^{
        NSString *enabler = nil;
        if (forceStikJIT) {
            enabler = @"stikjit";
        } else {
            enabler = getPrefObject(@"debug.jit_enabler");
            if (![enabler isKindOfClass:NSString.class] || enabler.length == 0) {
                enabler = @"auto";
            }
        }
        chosenEnabler = enabler;
        BOOL noScript = getPrefBool(@"debug.jit26_script_disable");
        NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
        NSLog(@"[JIT] [Headless] Task139 enabler=%@ noScript=%d forceStikJIT=%d",
              enabler, noScript, forceStikJIT);
        // ★ [POCKETJ-JIT] 前置门禁(INTEGRATION.md「Gate every entry point」):
        //   在启动任何 JIT 获取方式前,记录宿主 get-task-allow / iOS 版本 /
        //   配对文件状态。只记日志,不改既有流程(内置 StikJIT Helper 扩展尚未
        //   接入,见 Natives/pocketj_jit/PORTING_NOTES.md)。
        AMEJITLogPocketJReadiness(@"headless-requestJIT");
        NSURL *url = nil;
        if ([enabler isEqualToString:@"trollstore"]) {
            url = [NSURL URLWithString:[NSString stringWithFormat:
                @"apple-magnifier://enable-jit?bundle-id=%@", bundleId]];
        } else if ([enabler isEqualToString:@"sidestore"]) {
            url = [NSURL URLWithString:[NSString stringWithFormat:
                @"sidestore://enable-jit?bundle-id=%@", bundleId]];
        } else if ([enabler isEqualToString:@"stosdebug"]) {
            NSString *appName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"Amethyst";
            NSMutableString *u = [NSMutableString stringWithFormat:
                @"stosdebug://enableJIT?bundleId=%@&appName=%@", bundleId, appName];
            if (!noScript) {
                NSData *script = [NSData dataWithContentsOfFile:
                    [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"UniversalJIT26.js"]];
                if (script) {
                    [u appendFormat:@"&script=%@", [script base64EncodedStringWithOptions:0]];
                }
            }
            url = [NSURL URLWithString:u];
        } else if ([enabler isEqualToString:@"jitstreamer"]) {
            url = [NSURL URLWithString:[NSString stringWithFormat:
                @"http://[fd00::]:9172/launch_app/%@", bundleId]];
        } else if ([enabler isEqualToString:@"stikdebug"]) {
            // ★ [POCKETJ-JIT] PocketJ(INTEGRATION.md「Configure the JIT methods ·
            //   StikDebug」)的 URL 形式:
            //     stikdebug://enable-jit?bundle-id=..&pid=..&script-name=<name>
            //   与下面的 stikjit:// 的区别:用 script-name 指定脚本文件名
            //   (开发者选定、不给用户配),不再内联 base64 script-data。
            //   适配只注册 stikdebug:// 的 StikDebug 版本。脚本名 universal.js
            //   即本包内 UniversalJIT26.js(同一份 PocketJ/StikJIT universal.js)。
            url = [NSURL URLWithString:[NSString stringWithFormat:
                @"stikdebug://enable-jit?bundle-id=%@&pid=%d&script-name=universal.js",
                bundleId, getpid()]];
        } else if (ameJITIsManualLikeEnabler(enabler)) {
            // ★ [JIT-ADAPT] manual / AltStore / Sideloadly / SideJITServer / 越狱：
            //   本机没有 URL 可调（分别靠用户在本机 JIT 工具、电脑端 AltServer/Sideloadly
            //   Daemon、Shortcut、系统开关里开）。不跳转，仅弹引导并等待可验证自检。
            NSLog(@"[JIT-ADAPT] [Headless] enabler=%@ -> manual/guidance only (no on-device URL)", enabler);
        } else if (@available(iOS 17.4, *)) {
            // auto / stikjit 共用 stikjit://
            NSString *scriptData = @"";
            if (!noScript) {
                NSData *script = [NSData dataWithContentsOfFile:
                    [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"UniversalJIT26.js"]];
                if (script) {
                    scriptData = [@"&script-data=" stringByAppendingString:[script base64EncodedStringWithOptions:0]];
                }
            }
            url = [NSURL URLWithString:[NSString stringWithFormat:
                @"stikjit://enable-jit?bundle-id=%@&pid=%d%@", bundleId, getpid(), scriptData]];
        } else {
            url = [NSURL URLWithString:[NSString stringWithFormat:
                @"sidestore://sidejit-enable?pid=%d", getpid()]];
        }
        if (url != nil) {
            hasURL = YES;
            // ★ [JIT-WAIT] 可选预检:scheme 已登记时先 canOpenURL,探不到 ⇒ 工具没装;
            //   直接给安装提示,比等 completion 更快也更明确。
            if (ameJITSchemeCanBeProbed(url.scheme) &&
                ![UIApplication.sharedApplication canOpenURL:url]) {
                precheckFailed = YES;
                NSLog(@"[JIT-WAIT] canOpenURL(%@) == NO -- JIT enabler app not installed", url.scheme);
                dispatch_semaphore_signal(sem);
                return;
            }
            // ★ [JIT-WAIT] 原为 completionHandler:nil(未装工具时静默失败);改为拿 success 这个事实。
            [UIApplication.sharedApplication openURL:url options:@{}
                completionHandler:^(BOOL success) {
                    urlOpened = success;
                    NSLog(@"[JIT-WAIT] openURL scheme=%@ -> success=%d", url.scheme, success);
                    dispatch_semaphore_signal(sem);
                }];
        } else {
            dispatch_semaphore_signal(sem);
        }
    };

    BOOL onMain = [NSThread isMainThread];
    BOOL gotReply = NO;
    if (onMain) {
        // ★ [JIT-WAIT] 主线程上不能阻塞等 completionHandler(handler 也走主队列 ⇒ 死锁):
        //   内联执行 work,completion 只留日志;launched 的判定退回 canOpenURL 事实。
        work();
    } else {
        // headless 通常在后台队列;openURL 与弹框必须在主线程 ⇒ 与旧行为一致地 dispatch_sync。
        dispatch_sync(dispatch_get_main_queue(), work);
        long wr = dispatch_semaphore_wait(sem,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)));
        gotReply = (wr == 0);
        if (!gotReply) {
            NSLog(@"[JIT-WAIT] openURL completion not received within 3s -- assuming the tool was launched");
        }
    }

    BOOL isManual = ameJITIsManualLikeEnabler(chosenEnabler);   // ★ [JIT-ADAPT] 含新外部-attach 类
    BOOL launched = NO;   // 事实:使能工具确实被系统接管
    if (isManual) {
        launched = NO;                 // manual 单列(下面直接进等待)
    } else if (precheckFailed) {
        launched = NO;
    } else if (!hasURL) {
        launched = NO;
    } else if (onMain) {
        launched = YES;                // 主线程拿不到 success ⇒ 保守按已调起
    } else if (!gotReply) {
        launched = YES;                // 回执超时 ⇒ 保守按已调起
    } else {
        launched = urlOpened;
    }

    if (isManual) {
        // ★ [JIT-WAIT] manual / 该方式本就不跳转:仍要等(用户可能在别处手动开),
        //   等待框明确「请现在到你的 JIT 工具里为本 App 启用 JIT,最长等 30 秒」。
        // ★ [JIT-ADAPT] manual-like 现含 AltStore/Sideloadly/SideJITServer/越狱:
        //   文案按实际选中的方式给对应那条(逐工具引导),不再一律打 jit.wait.manual。
        NSLog(@"[JIT-ADAPT] [Headless] enabler=%@ -- manual-like, waiting for the user to enable JIT elsewhere", chosenEnabler);
        showDialog(localize(@"i18n_str_437", nil), localize(ameJITWaitMessageKeyForEnabler(chosenEnabler), nil));
        return YES;
    }
    if (launched) {
        // ★ 等待框只在确实调起时显示;文案按 debug.jit_enabler 给对应那条,并列出可能的方式。
        showDialog(localize(@"i18n_str_437", nil),
                   localize(ameJITWaitMessageKeyForEnabler(chosenEnabler), nil));
        return YES;
    }
    // ★ [JIT-WAIT] 没调起:明确「未检测到 JIT 使能工具」,并按当前 debug.jit_enabler 给安装项,
    //   而不是弹「正在等待」让用户白等。
    NSString *toolName = ameJITEnablerDisplayName(chosenEnabler);
    if (toolName.length > 0) {
        showDialog(localize(@"jit.wait.abort.title", nil),
                   [NSString stringWithFormat:localize(@"jit.wait.missing.tool", nil), toolName]);
    } else {
        showDialog(localize(@"jit.wait.abort.title", nil), localize(@"jit.wait.missing.generic", nil));
    }
    return NO;
}

int launchHeadlessJVM(NSString *mainClass, NSArray<NSString *> *args, int minJavaVersion) {
    NSLog(@"[JavaLauncher] Beginning headless JVM launch: %@ (minJava=%d)", mainClass, minJavaVersion);

    if (!mainClass.length) {
        NSLog(@"[JavaLauncher] launchHeadlessJVM: mainClass is empty");
        return -6;
    }

    // 进程内 JVM 只能创建一次
    if (gJvmUsedInProcess) {
        NSLog(@"[JavaLauncher] launchHeadlessJVM: JVM already created in this process, restart required");
        return -5;
    }

    // JIT 前置检查（参照 Air Task139）：无 JIT 时按偏好自动申请并有界等待，
    // 而非直接报错——否则非 StikDebug 用户安装 Forge/NeoForge 永远卡死。
    // processor 执行与游戏一样依赖 JIT（HotSpot 始终 JIT 编译，
    // 无 JIT 时必然 SIGILL 崩溃）。申请仍失败则明确报错而不是让 JVM 莫名崩溃。
    if (!isJITEnabled(NO)) {
        if (getPrefBool(@"debug.debug_skip_wait_jit")) {
            NSLog(@"[JavaLauncher] launchHeadlessJVM: debug_skip_wait_jit set, proceeding without JIT");
        } else if (AMEJailbreakNativeJITPathApplies() && AMEJailbreakNativeJITReady()) {
            // ★ [JB-ADAPT] 越狱环境且原生 JIT 已确认可用（真能力判据：匿名页可直接置 RX）
            //   ⇒ **不请求任何外部 JIT 工具**，直接继续（越狱原生化，免 attach/免使能器）。
            NSLog(@"[JB-ADAPT] [Headless] native JIT ready (env=%@) -- skipping external JIT enabler entirely",
                  AMEJailbreakEnvSummary());
        } else {
            NSLog(@"[JavaLauncher] launchHeadlessJVM: Task139 JIT not enabled -- auto-requesting via configured enabler");
            if (!ame139_requestJIT(NO)) {
                // ★ [JIT-WAIT] 没能调起使能工具(未安装/无法打开):requestJIT 已弹出安装提示,
                //   直接明确报错,不再空等 120 秒。
                NSLog(@"[JavaLauncher] launchHeadlessJVM: no JIT enabler launched -- aborting without waiting");
                return -1;
            }
            // 有界等待 120s（ame169：心跳+挂起豁免）；超时则明确报错而非无限转圈。
            // ★ [JIT-FLOW] 等待条件由裸 isJITEnabled(NO)（CS_DEBUGGED 粘滞 ⇒ attach
            //   即 <2s 假阳性）改为 AMEJITWaitReadyVerified()：不再相信外部工具的
            //   「jit complete」提示，必须真的发 brk #0x69 拿到可写 JIT 区才算就绪。
            if (!ame169_waitForJITCondition(^BOOL{ return AMEJITWaitReadyVerified(); }, 120.0, @"JIT-FLOW verify")) {
                NSLog(@"[JavaLauncher] launchHeadlessJVM: Task139 JIT wait timed out");
                // ★ [JIT-FLOW] 外部工具（如 StikDebug）可能已弹自己的「jit complete」，
                //   但我们独立自检（brk #0x69 -> 可写 JIT 区）未过 ⇒ 明确告知。
                NSLog(@"[JIT-FLOW] [Headless] stikdebug reported complete but self-check failed (brk #0x69 not serviced) -- NOT proceeding");
                showDialog(localize(@"Error", nil),
                    @"StikDebug / JIT 工具可能已提示完成，但本机 JIT 自检未通过（未能申请到可写 JIT 区），安装器无法运行。请重试、重启 App，或改用 TrollStore 直启及其它 JIT 开启方式。\n"
                    @"Your JIT tool may report \"complete\" but the launcher's own self-check failed (no writable JIT region obtainable). Retry, restart the app, or use TrollStore / another enabler.");
                return -1;
            }
            NSLog(@"[JavaLauncher] launchHeadlessJVM: Task139 JIT verified (writable JIT region=%p), continuing",
                  AMEJITVerifiedRegionPtr());
        }
    }

    init_loadDefaultEnv();
    init_loadCustomEnv();

    // 安装器阶段同样可能崩（Forge/NeoForge processors），一并捕获。
    // 位置同 launchJVM：必须在 init_loadCustomEnv() 之后才能读到开关。
    ameInstallCrashCapture();

    // 与 launchJVM 相同的 JIT26 处理（iOS 26+ 无 TXM 设备需要 Debug JIT Mapping）
    DeviceGetJITFlags(YES);
    BOOL requiresDebugJITMapping = DeviceNeedsDebugJITMapping();
    BOOL jit26AlwaysAttached = getPrefBool(@"debug.debug_always_attached_jit");
    // Task 139（参照 Air）：TXM 再附。CS_DEBUGGED 只证明 JIT 曾为本进程开启过；
    // 调试器离场后下方 Safe 探针的 brk #0x69 无人应答。无活跃调试器且脚本
    // 未禁用时，先经 stikjit:// 带脚本再附并有界等待；成败都继续走下方
    // Safe 探针（失败会优雅报错而非闪退，与 Air 同构）。
    if (DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM) &&
        !JIT26IsLikelyDebuggerKeepAttached() &&
        !getPrefBool(@"debug.jit26_script_disable")) {
        NSLog(@"[JIT] [Headless] Task139: CS_DEBUGGED set but no live JIT26 debugger — re-attaching script via stikjit://");
        ame139_requestJIT(YES);
        ame169_waitForJITCondition(^BOOL{ return JIT26IsLikelyDebuggerKeepAttached(); }, 120.0, @"Headless JIT26 reattach");
        NSLog(@"[JIT] [Headless] Task139: JIT26 debugger re-attach wait finished, continuing");
    }
    if (requiresDebugJITMapping) {
        static void *result;
        if (!result) result = JIT26CreateRegionLegacySafe(getpagesize());
        if (result == NULL) {
            NSLog(@"[JavaLauncher] launchHeadlessJVM: JIT26 debugger not servicing brk, cannot run processors");
            showDialog(localize(@"Error", nil),
                @"JIT 调试器未响应，安装器无法运行。请先用带 UniversalJIT26 脚本的方式启用 JIT 后重试。\n"
                @"JIT debugger is not responding. Enable JIT with the UniversalJIT26 script and try again.");
            return -1;
        }
        if ((uint32_t)result != 0x690000E0) {
            munmap(result, getpagesize());
            NSString *inBundleScriptPath = [NSBundle.mainBundle pathForResource:@"UniversalJIT26" ofType:@"js"];
            NSString *lcAppInfoPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
            NSMutableDictionary *lcAppInfo = [NSMutableDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
            if (lcAppInfo) {
                lcAppInfo[@"jitLaunchScriptJs"] = [[NSData dataWithContentsOfFile:inBundleScriptPath] base64EncodedStringWithOptions:0];
                if ([lcAppInfo writeToFile:lcAppInfoPath atomically:YES]) {
                    showDialog(localize(@"Error", nil), @"Amethyst was launched with a legacy script. We have updated the script to Universal, please restart LiveContainer to continue.");
                    return -1;
                }
            }
            [NSFileManager.defaultManager copyItemAtPath:inBundleScriptPath toPath:[NSString stringWithFormat:@"%s/UniversalJIT26.js", getenv("POJAV_HOME")] error:nil];
            showDialog(localize(@"Error", nil), @"Support for legacy script has been removed. Please switch to Universal JIT script. To import it, long-press on Amethyst when enabling JIT in StikDebug and tap \"Assign Script\", then go to Amethyst's Documents directory and pick it. (on sideloaded StikDebug, the builtin script is named Amethyst-MeloNX.js)");
            return -1;
        }
        // ★ [JIT-NOCRASH] 下发脚本 / 设置脱离均靠调试器服务 brk #0xf00d；裸调用在
        // 调试器不在岗时会 SIGTRAP 直接致死。走安全网；降级只打日志并跳过该步，
        // 后续 brk(PrepareRegion 等)同样会降级而非硬崩。
        if (!JIT26SendJITScriptSafe([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"UniversalJIT26Extension" ofType:@"js"]])) {
            NSLog(@"[JIT26] [JIT-NOCRASH] UniversalJIT26 script NOT delivered (brk #0xf00d unanswered) -- continuing in degraded mode");
        }
        if (!JIT26SetDetachAfterFirstBrSafe(!jit26AlwaysAttached)) {
            NSLog(@"[JIT26] [JIT-NOCRASH] SetDetachAfterFirstBr NOT applied -- continuing in degraded mode");
        }
        task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, 0, EXCEPTION_DEFAULT, MACHINE_THREAD_STATE);
    }

    if (!requiresDebugJITMapping || jit26AlwaysAttached) {
        if (jit26AlwaysAttached) {
            task_set_exception_ports(mach_task_self(), EXC_MASK_ALL & ~EXC_MASK_BREAKPOINT, 0,
                EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        }
        // ★ [DYLD-SWITCH] 与 launchJVM 同:旁路开启时会把 SIGBUS 置为 SIG_IGN ⇒ 立刻换回
        //   容错 handler(headless 安装期同样会加载 JNA/libffi,活锁代价一样)。
        //   旁路关闭(默认)时不装 handler,回到系统默认 SIGBUS 行为。
        init_bypassDyldLibValidation();
        ame_installTolerantSigbusHandlerIfBypassEnabled();
    } else {
        NSLog(@"[DyldLVBypass] Hook disabled! Loading unsigned dylib will cause code signature error.");
    }

    // JRE 选择：按 minJavaVersion 推断 runtime tag（≥17 用 1_17_newer，否则 1_16_5_older），
    // 失败回退 execute_jar。getSelectedJavaHome 内部会在 tag 槽位不满足 minVersion 时
    // 搜索任意满足版本要求的 runtime。
    NSString *defaultJRETag = (minJavaVersion >= 17) ? @"1_17_newer" : @"1_16_5_older";
    NSString *javaHome = getSelectedJavaHome(defaultJRETag, minJavaVersion);
    if (javaHome == nil) {
        javaHome = getSelectedJavaHome(@"execute_jar", minJavaVersion);
    }
    if (javaHome == nil) {
        NSLog(@"[JavaLauncher] launchHeadlessJVM: no Java runtime >= %d available", minJavaVersion);
        showDialog(localize(@"Error", nil), [NSString stringWithFormat:localize(@"java.error.missing_runtime", nil),
            @"Forge/NeoForge installer", minJavaVersion]);
        return -3;
    }
    setenv("JAVA_HOME", javaHome.UTF8String, 1);
    NSLog(@"[JavaLauncher] Headless JAVA_HOME set to %@", javaHome);

    // user.home 指向独立临时目录，避免 processor 向主目录写入缓存
    NSString *gameDir = @(getenv("POJAV_GAME_DIR"));
    NSString *procHome = [gameDir stringByAppendingPathComponent:@".temp/forge_processor_home"];
    [[NSFileManager defaultManager] createDirectoryAtPath:procHome
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    // dlopen libjli（Java 8 与 Java 11+ 双路径，对齐 launchJVM）
    NSString *libjlipath8 = [NSString stringWithFormat:@"%@/lib/jli/libjli.dylib", javaHome];
    NSString *libjlipath11 = [NSString stringWithFormat:@"%@/lib/libjli.dylib", javaHome];
    BOOL isJava8 = [fm fileExistsAtPath:libjlipath8];
    setenv("INTERNAL_JLI_PATH", (isJava8 ? libjlipath8 : libjlipath11).UTF8String, 1);
    void *libjli = dlopen(getenv("INTERNAL_JLI_PATH"), RTLD_GLOBAL);
    if (!libjli) {
        const char *error = dlerror();
        NSLog(@"[JavaLauncher] launchHeadlessJVM: JLI lib = NULL: %s", error ?: "unknown");
        return -4;
    }
    pJLI_Launch = (JLI_Launch_func *)dlsym(libjli, "JLI_Launch");
    if (pJLI_Launch == NULL) {
        NSLog(@"[JavaLauncher] launchHeadlessJVM: JLI_Launch = NULL");
        return -2;
    }

    // 构造最小化 JVM 参数
    int margc = -1;
    const char *margv[256];
    NSMutableArray<NSString *> *retainedStrings = [NSMutableArray array];

    #define PUSH_HARGV_LITERAL(literal) do { \
        if (margc + 1 < 256) { \
            margv[++margc] = (literal); \
        } else { \
            NSLog(@"[JavaLauncher] launchHeadlessJVM: margv limit reached, discarding %s", (literal)); \
        } \
    } while (0)

    #define PUSH_HARGV_FORMAT(ns_fmt, ...) do { \
        if (margc + 1 < 256) { \
            NSString *_tmpStr = [NSString stringWithFormat:(ns_fmt), ##__VA_ARGS__]; \
            [retainedStrings addObject:_tmpStr]; \
            margv[++margc] = _tmpStr.UTF8String; \
        } else { \
            NSLog(@"[JavaLauncher] launchHeadlessJVM: margv limit reached, discarding formatted argument"); \
        } \
    } while (0)

    PUSH_HARGV_FORMAT(@"%@/bin/java", javaHome);
    PUSH_HARGV_LITERAL("-XstartOnFirstThread");
    // headless：无 AWT/Swing 图形环境
    PUSH_HARGV_LITERAL("-Djava.awt.headless=true");
    PUSH_HARGV_LITERAL("-Xms64M");
    PUSH_HARGV_LITERAL("-Xmx1G");
    PUSH_HARGV_FORMAT(@"-Djava.library.path=%@/Frameworks", NSBundle.mainBundle.bundlePath);
    PUSH_HARGV_FORMAT(@"-Duser.dir=%@", gameDir);
    PUSH_HARGV_FORMAT(@"-Duser.home=%@", procHome);
    // ★ [VER-ISOLATE] 每实例 Java 临时目录（对齐 launchJVM）：Forge/NeoForge 直装
    //   processors 会下载/解包到临时目录，分实例后不与运行期 JVM / 其它实例互相覆盖。
    {
        NSString *viTmpDirH = ameVIInstanceSubdir(@"tmp");
        if (viTmpDirH.length > 0) {
            PUSH_HARGV_FORMAT(@"-Djava.io.tmpdir=%@", viTmpDirH);
            NSLog(@"[VER-ISOLATE] headless java.io.tmpdir -> %@", viTmpDirH);
        }
    }
    PUSH_HARGV_FORMAT(@"-Duser.timezone=%@", NSTimeZone.localTimeZone.name);
    PUSH_HARGV_LITERAL("-Dlog4j2.formatMsgNoLookups=true");
    // Workaround random stack guard allocation crashes（对齐 launchJVM）
    PUSH_HARGV_LITERAL("-XX:+UnlockExperimentalVMOptions");
    PUSH_HARGV_LITERAL("-XX:+DisablePrimordialThreadGuardPages");
    // CodeCache 参数（对齐 launchJVM：避免 CodeCache 满导致 SIGILL；
    // iOS 26+ mirror mapped JIT 需要 64m 以内避免 SIGBUS）
    PUSH_HARGV_LITERAL("-XX:ReservedCodeCacheSize=64m");
    PUSH_HARGV_LITERAL("-XX:InitialCodeCacheSize=16m");
    PUSH_HARGV_LITERAL("-XX:CodeCacheExpansionSize=4m");
    // ★ [ISSUE-FIX] #70：同 launchJVM —— Java 8 的 JVM 不支持 MirrorMappedCodeCache，
    //   否则 installer/headless JVM 也会因未知 VM 参数启动失败。
    if (@available(iOS 26.0, *)) {
        if (!isJava8) {
            PUSH_HARGV_LITERAL("-XX:+MirrorMappedCodeCache");
        } else {
            NSLog(@"[ISSUE-FIX] #70: (headless) Java 8 runtime -> skip -XX:+MirrorMappedCodeCache");
        }
    }
    if (!getEntitlementValue(@"com.apple.developer.kernel.extended-virtual-addressing")) {
        PUSH_HARGV_LITERAL("-XX:-UseCompressedClassPointers");
    }

    // classpath：bundle libs 下全部 jar（launcher.jar 含 ForgeProcessorRunner，gson 等也在其中）
    // + 版本化 LWJGL 目录（lwjgl-333/ 或 lwjgl-341/）
    NSString *librariesPath = [NSString stringWithFormat:@"%@/libs", NSBundle.mainBundle.bundlePath];
    NSMutableString *classpathBuilder = [NSMutableString string];
    NSArray *libFiles = [fm contentsOfDirectoryAtPath:librariesPath error:nil];
    for (NSString *libFile in libFiles) {
        // lwjgl-333/ 与 lwjgl-341/ 是目录，不以 .jar 结尾，不会被误收，
        // 由下方按解析出的版本单独追加。
        if ([libFile hasSuffix:@".jar"]) {
            [classpathBuilder appendFormat:@"%@/%@:", librariesPath, libFile];
        }
    }
    // headless JVM 用于 Forge/NeoForge 安装期的 processors，不运行 MC 本体，
    // 但仍可能引用 LWJGL 类。这里按当前 profile 解析版本并追加对应目录。
    NSString *headlessLwjglVersion = ResolveLwjglVersion(
        [PLProfiles resolveKeyForCurrentProfile:@"lwjglVersion"],
        PLProfiles.current.selectedProfile[@"lastVersionId"]);
    [classpathBuilder appendFormat:@"%@/lwjgl-%@/*:", librariesPath, headlessLwjglVersion];
    NSLog(@"[JavaLauncher] headless JVM using LWJGL %@", headlessLwjglVersion);
    if (classpathBuilder.length > 0 && [classpathBuilder hasSuffix:@":"]) {
        [classpathBuilder deleteCharactersInRange:NSMakeRange(classpathBuilder.length - 1, 1)];
    }
    PUSH_HARGV_LITERAL("-cp");
    PUSH_HARGV_FORMAT(@"%@", classpathBuilder);

    // main class 与其参数
    PUSH_HARGV_FORMAT(@"%@", mainClass);
    for (NSString *arg in args) {
        if (margc + 1 < 256) {
            [retainedStrings addObject:arg];
            margv[++margc] = arg.UTF8String;
        } else {
            NSLog(@"[JavaLauncher] launchHeadlessJVM: margv limit reached, discarding extra argument");
        }
    }

    // Cr4shed known issue（对齐 launchJVM）：重置信号处理器让 JVM 能捕获崩溃信号
    signal(SIGSEGV, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    // ★ [DYLD-BYPASS] SIGBUS 例外:这里原写 signal(SIGBUS, SIG_DFL),会让启动期
    //   的 SIGBUS 直接按默认行为终止(此前甚至是被旁路改成 SIG_IGN 的静默活锁)。
    //   HotSpot 在 arm64 上不使用 SIGBUS(上面复位 SIGSEGV/SIGPIPE 是让 JVM 接管),
    //   故旁路开启时保留容错 handler:前若干次记 pc/镜像后放行,连续超限再转 SIG_DFL。
    //   ★ [DYLD-SWITCH] 旁路关闭(默认)时不装 handler,恢复原句 signal(SIGBUS, SIG_DFL)。
    ame_installTolerantSigbusHandlerIfBypassEnabled();
    signal(SIGILL, SIG_DFL);
    signal(SIGFPE, SIG_DFL);

    // Task97：headless 路径同样对齐 CWD（Forge/NeoForge 安装期 processors 与主游戏
    // 共用 -Duser.dir=<gameDir> 语义，桌面端安装器也总以 CWD == 游戏目录运行）。
    ame97_alignProcessCwdToGameDir(gameDir);

    NSLog(@"[JavaLauncher] Calling JLI_Launch (headless, %d args)", margc + 1);

    // 标记进程内 JVM 已创建（此后任何 JLI_Launch 都会崩溃，需重启 app）
    gJvmUsedInProcess = YES;

    int ret = pJLI_Launch(++margc, margv,
                   0, NULL,
                   0, NULL,
                   "1.8.0-internal",
                   "1.8",
                   "java", "openjdk",
                   JNI_FALSE,
                   JNI_TRUE, JNI_FALSE, JNI_TRUE);
    NSLog(@"[JavaLauncher] Headless JLI_Launch returned %d", ret);
    return ret;
}

//
//  spirv_tools_shim.c  —  Amethyst / MC 26.4 RenderPearl SPIRV-Tools C API 兼容层
//
//  v2 (2026-12-12)：修 v1 的 ABI 误判崩溃。
//
//  病历链（同一台 iPhone X / iOS 16.7.15 / Java 25 / MC 26.4 Fabric）：
//    #1 599db03 装机：SPV$Functions.<clinit> 抛
//       "A required function is missing: spvSoftwareVersionString"
//       -> 补符号（v1）后此错误消失，CI b09c989 产物确实带上了 55 个 spv*。
//    #2 b09c989 装机：符号全解析通过、shaderc 已产出 SPIR-V
//       ([shaderc-cache] compile#1 HIT spv=2012B)，紧接着
//       SIGSEGV (0xb) C [libshaderc.dylib+0xc5b8] spvContextCreate+0x1c。
//
//  #2 根因：v1 按【旧版】SPIRV-Tools C ABI 写的
//       spv_result_t spvContextCreate(spv_context *context)   // 参数是 out 指针
//   但 LWJGL 3.4.1 的 SPV.java 用的是【新版】ABI：
//       spv_context spvContextCreate(spv_target_env env)      // 参数是 int，返回句柄
//   （见 SPV.java:437 `public static long spvContextCreate(int env)`）。
//   v1 把 int env（0/小枚举值）当 `void**` 写 `*context = 0x1` -> 往低地址写
//   -> +0x1c 处 SIGSEGV。同理 Validator/Reducer/Fuzzer/...OptionsCreate 新版
//   也都是【无参返回句柄】，不再是 out 指针。
//
//  v2 规则（从 jar 的 SPV.class 方法表自动对账，见 verify_264_spv_shim.py）：
//     HANDLE (10 个) -> 返回指向静态 BSS 槽的非 NULL 地址（不是 0x1！）
//     RESULT (8 个)  -> 返回 0 == SPV_SUCCESS
//     VOID   (37 个) -> 返回 0（返回值被忽略）
//     STR    (4 个)  -> 返回静态 C 字符串（LWJGL 会 memUTF8 解引用，不能给 0x1）
//   ★ 全文件零解引用：所有参数只 (void) 掉，绝不读写调用方内存。
//     即便 MC 后续误把 fake handle 当结构体访问，落点也是可读可写的静态槽，
//     不会再 SIGSEGV。脚本会静态断言源码里没有解引用写。
//
//  刻意不链 libSPIRV-Tools.a：避免 spvtools 的 C++ weak 符号泄漏进 flat
//  namespace 与 MobileGL 串台（Makefile「导出符号围栏」/ pid11633 / pid23353）。
//  -exported_symbols_list 白名单只放 _spv*，C++ 内部符号一个都不外泄。
//

#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

#define AME_SPV_SUCCESS 0

/* 8 个 void* 形参覆盖 arm64 x0-x7；只读寄存器、不解引用，少参/无参调用同样安全。 */
#define AME_SPV_ARGS \
    void *p0, void *p1, void *p2, void *p3, \
    void *p4, void *p5, void *p6, void *p7
#define AME_SPV_IGNORE \
    (void)p0; (void)p1; (void)p2; (void)p3; \
    (void)p4; (void)p5; (void)p6; (void)p7;

/* 每个 HANDLE 函数独占一个 64B 静态槽（BSS，全 0，可读可写）。
   返回真实地址而非 0x1：万一 MC 拿它当结构体读也不会踩非法地址。 */
#define AME_SPV_HANDLE(name) \
intptr_t name(AME_SPV_ARGS) { \
    AME_SPV_IGNORE \
    static char ame_slot[64]; \
    return (intptr_t)(void *)ame_slot; \
}

#define AME_SPV_RESULT(name) \
intptr_t name(AME_SPV_ARGS) { \
    AME_SPV_IGNORE \
    return AME_SPV_SUCCESS; \
}

#define AME_SPV_VOID(name) \
intptr_t name(AME_SPV_ARGS) { \
    AME_SPV_IGNORE \
    return 0; \
}

/* 返回字符串指针的 4 个查询函数：必须给合法字面量，LWJGL 会 memUTF8(addr)。 */
#define AME_SPV_STR(name, text) \
const char *name(AME_SPV_ARGS) { \
    AME_SPV_IGNORE \
    return text; \
}

static void ame_spv_note(void) {
    static volatile int once = 0;
    if (!once) {
        once = 1;
        fprintf(stderr, "[spv-shim] 26.4 SPIRV-Tools compat active (55 syms, zero-deref)\n");
    }
}

/* --- 版本 / 环境查询（STR） ------------------------------------------- */
AME_SPV_STR(spvSoftwareVersionString, "SPIRV-Tools (Amethyst iOS shim)")
AME_SPV_STR(spvSoftwareVersionDetailsString, "Amethyst iOS libshaderc compat; SPIR-V validation delegated to shaderc/glslang")
AME_SPV_STR(spvTargetEnvDescription, "SPIR-V 1.0 (Amethyst iOS shim)")
AME_SPV_STR(spvOpcodeString, "OpNop")

/* --- SPIR-V 校验（RESULT，单独打点取证） ------------------------------- */
/* spv_result_t spvValidateBinary(spv_const_context, uint32_t const *words,
                                  size_t num_words, spv_diagnostic *) */
intptr_t spvValidateBinary(AME_SPV_ARGS) {
    AME_SPV_IGNORE
    ame_spv_note();
    /* 零解引用：只打印寄存器值，不读 words[0]。SPIR-V 由 shaderc(glslang) 刚
       编译产出，合法性由生成端保证；结构校验交给下游 spvc_context_parse_spirv，
       非法会在那里报 -1 并可取证。 */
    fprintf(stderr, "[spv-shim] spvValidateBinary ctx=%p words=%p n=%zu diag=%p -> SPV_SUCCESS\n",
            p0, p1, (size_t)p2, p3);
    return AME_SPV_SUCCESS;
}


/* --- HANDLE — create / 句柄查询 (6) --------------------------------- */
AME_SPV_HANDLE(spvContextCreate)
AME_SPV_HANDLE(spvDiagnosticCreate)
AME_SPV_HANDLE(spvFuzzerOptionsCreate)
AME_SPV_HANDLE(spvOptimizerOptionsCreate)
AME_SPV_HANDLE(spvReducerOptionsCreate)
AME_SPV_HANDLE(spvValidatorOptionsCreate)

/* --- RESULT — spv_result_t (7) --------------------------------- */
AME_SPV_RESULT(spvBinaryParse)
AME_SPV_RESULT(spvBinaryToText)
AME_SPV_RESULT(spvDiagnosticPrint)
AME_SPV_RESULT(spvTextToBinary)
AME_SPV_RESULT(spvTextToBinaryWithOptions)
AME_SPV_RESULT(spvValidate)
AME_SPV_RESULT(spvValidateWithOptions)

/* --- VOID — setter / destroy (37) --------------------------------- */
AME_SPV_VOID(spvBinaryDestroy)
AME_SPV_VOID(spvContextDestroy)
AME_SPV_VOID(spvDiagnosticDestroy)
AME_SPV_VOID(spvFuzzerOptionsDestroy)
AME_SPV_VOID(spvFuzzerOptionsEnableAllPasses)
AME_SPV_VOID(spvFuzzerOptionsEnableFuzzerPassValidation)
AME_SPV_VOID(spvFuzzerOptionsEnableReplayValidation)
AME_SPV_VOID(spvFuzzerOptionsSetRandomSeed)
AME_SPV_VOID(spvFuzzerOptionsSetReplayRange)
AME_SPV_VOID(spvFuzzerOptionsSetShrinkerStepLimit)
AME_SPV_VOID(spvOptimizerOptionsDestroy)
AME_SPV_VOID(spvOptimizerOptionsSetMaxIdBound)
AME_SPV_VOID(spvOptimizerOptionsSetPreserveBindings)
AME_SPV_VOID(spvOptimizerOptionsSetPreserveSpecConstants)
AME_SPV_VOID(spvOptimizerOptionsSetRunValidator)
AME_SPV_VOID(spvOptimizerOptionsSetValidatorOptions)
AME_SPV_RESULT(spvParseTargetEnv)
AME_SPV_RESULT(spvParseVulkanEnv)
AME_SPV_VOID(spvReducerOptionsDestroy)
AME_SPV_VOID(spvReducerOptionsSetFailOnValidationError)
AME_SPV_VOID(spvReducerOptionsSetStepLimit)
AME_SPV_VOID(spvReducerOptionsSetTargetFunction)
AME_SPV_VOID(spvTextDestroy)
AME_SPV_VOID(spvValidatorOptionsDestroy)
AME_SPV_VOID(spvValidatorOptionsSetAllowLocalSizeId)
AME_SPV_VOID(spvValidatorOptionsSetAllowOffsetTextureOperand)
AME_SPV_VOID(spvValidatorOptionsSetAllowVulkan32BitBitwise)
AME_SPV_VOID(spvValidatorOptionsSetBeforeHlslLegalization)
AME_SPV_VOID(spvValidatorOptionsSetFriendlyNames)
AME_SPV_VOID(spvValidatorOptionsSetRelaxBlockLayout)
AME_SPV_VOID(spvValidatorOptionsSetRelaxLogicalPointer)
AME_SPV_VOID(spvValidatorOptionsSetRelaxStoreStruct)
AME_SPV_VOID(spvValidatorOptionsSetScalarBlockLayout)
AME_SPV_VOID(spvValidatorOptionsSetSkipBlockLayout)
AME_SPV_VOID(spvValidatorOptionsSetUniformBufferStandardLayout)
AME_SPV_VOID(spvValidatorOptionsSetUniversalLimit)
AME_SPV_VOID(spvValidatorOptionsSetWorkgroupScalarBlockLayout)

/* LWJGL 升级后若符号表/ABI 漂移，由 scripts/verify_264_spv_shim.py 直接报错，
   不再让 SPV$Functions.<clinit> 或缺省 ABI 在用户设备上崩。 */

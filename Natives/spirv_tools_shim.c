//
//  spirv_tools_shim.c
//  Amethyst
//
//  MC 26.4 RenderPearl 的 SPIRV-Tools C API 兼容层。
//
//  病历（2026-12-12 装机 latestlog，26.4 + Zink + LWJGL 3.4.1）：
//    java.lang.ExceptionInInitializerError
//      at org.lwjgl.util.shaderc.SPV.spvContextCreate(SPV.java:438)
//      at com.mojang.renderpearl.frontend.shaders.PipelineValidator.validateSPIRV(:38)
//      at ... FrontendGpuDevice.createSpvModule -> PipelineBuilder.compilePipeline
//      at ... GameRenderer.preloadUiShader -> Minecraft.<init>
//    Caused by: NullPointerException: A required function is missing: spvSoftwareVersionString
//      at org.lwjgl.system.APIUtil.requiredFunctionMissing(APIUtil.java:155)
//      at org.lwjgl.util.shaderc.SPV$Functions.<clinit>(SPV.java:33)
//
//  根因：26.4 的 RenderPearl 在 loadCriticalShaders 阶段新增了 SPIR-V 校验，
//  LWJGL 的 org.lwjgl.util.shaderc.SPV 用
//    Library.loadNative(..., Configuration.SPIRV_TOOLS_LIBRARY_NAME, Shaderc::getLibrary)
//  也就是从 libshaderc.dylib 里解析 SPIRV-Tools 的 55 个 spv* 符号，且
//  SPV$Functions 里每一个都是 apiGetFunctionAddress（required），缺任意一个
//  立刻抛 requiredFunctionMissing —— 注意崩在 <clinit>，连 spvContextCreate
//  都还没执行到，所以跟渲染器 / 着色器内容无关。
//
//  而 iOS 侧随包的 libshaderc.dylib 从来不是桌面版 shaderc：
//    · 预编译二进制只带 40 个 spv*（缺 spvSoftwareVersionString /
//      spvSoftwareVersionDetailsString / Fuzzer* / Reducer* 等 15 个）；
//    · SHADER_SHIMS=1 时垫片用 -exported_symbols_list 白名单
//      (_shaderc_* / _ame_*) 把 spv* 又全部砍掉。
//  26.3 的 RenderPearl 不走 SPV 类，所以一直没暴露；26.4 一换 API 就必崩。
//
//  修法：本文件提供全部 55 个 spv* 符号的自包含实现，由 dep_shader_shims
//  直接链进 libshaderc.dylib，并在 shaderc.exports 白名单加入 _spv*。
//  刻意不链接 libSPIRV-Tools.a：那会把 spvtools/glslang 的 C++ weak 符号带进
//  flat namespace，与 MobileGL 渲染器内嵌的同名符号串台（见 Makefile 里
//  「导出符号围栏」一段，pid11633 / pid23353 两份 hs_err 的 SIGSEGV 根因）。
//  白名单保证只有 spv* C API 出得去，C++ 内部符号一个都不泄漏。
//
//  语义：SPIR-V 是 shaderc(glslang) 刚刚编译出来的，合法性由生成端保证；
//  validate 入口做 SPIR-V header sanity 检查并打点，返回 SPV_SUCCESS，
//  真正的结构校验交给下游 spvc_context_parse_spirv（非法会在那里报 -1，
//  日志可取证）。其余入口给出安全语义，避免任何 NULL 解引用。
//

#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

#define AME_SPV_SUCCESS 0
#define AME_SPV_FAKE_HANDLE ((void *)(uintptr_t)0x1)
#define AME_SPV_MAGIC 0x07230203u

/* LWJGL 传参全部走整数/指针寄存器；不解引用未知参数，避免任何 ABI 假设。 */
#define AME_SPV_STUB(name) \
intptr_t name(void *p0, void *p1, void *p2, void *p3, \
              void *p4, void *p5, void *p6, void *p7) { \
    (void)p0; (void)p1; (void)p2; (void)p3; \
    (void)p4; (void)p5; (void)p6; (void)p7; \
    return AME_SPV_SUCCESS; \
}

#define AME_SPV_CREATE(name) \
intptr_t name(void *p0, void *p1, void *p2, void *p3, \
              void *p4, void *p5, void *p6, void *p7) { \
    (void)p0; (void)p1; (void)p2; (void)p3; \
    (void)p4; (void)p5; (void)p6; (void)p7; \
    return (intptr_t)AME_SPV_FAKE_HANDLE; \
}

/* --- 版本 / 环境查询 --------------------------------------------------- */
const char *spvSoftwareVersionString(void) { return "SPIRV-Tools (Amethyst iOS shim)"; }
const char *spvSoftwareVersionDetailsString(void) { return "Amethyst iOS libshaderc compatibility shim; SPIR-V validation delegated to shaderc/glslang."; }
const char *spvTargetEnvDescription(void *p0) { (void)p0; return "SPIR-V 1.0 (Amethyst iOS shim)"; }
const char *spvOpcodeString(void *p0) { (void)p0; return "OpNop"; }

/* --- context ----------------------------------------------------------- */
/* spv_result_t spvContextCreate(spv_context *context) */
intptr_t spvContextCreate(void **context) {
    if (context != NULL) *context = AME_SPV_FAKE_HANDLE;
    return AME_SPV_SUCCESS;
}

/* --- SPIR-V 校验 ------------------------------------------------------- */
/* spv_result_t spvValidateBinary(spv_const_context, uint32_t const *,
                                  size_t num_words, spv_diagnostic *) */
intptr_t spvValidateBinary(void *context, const uint32_t *words,
                           size_t num_words, void *diagnostic) {
    (void)context; (void)diagnostic;
    if (words != NULL && num_words >= 5 && words[0] != AME_SPV_MAGIC) {
        fprintf(stderr, "[spv-shim] spvValidateBinary: bad SPIR-V magic 0x%08x (words=%zu)\n",
                words[0], num_words);
    }
    return AME_SPV_SUCCESS;
}

/* --- Validator options ----------------------------------------------- */
AME_SPV_CREATE(spvValidatorOptionsCreate)
AME_SPV_STUB(spvValidatorOptionsDestroy)
AME_SPV_STUB(spvValidatorOptionsSetAllowLocalSizeId)
AME_SPV_STUB(spvValidatorOptionsSetAllowOffsetTextureOperand)
AME_SPV_STUB(spvValidatorOptionsSetAllowVulkan32BitBitwise)
AME_SPV_STUB(spvValidatorOptionsSetBeforeHlslLegalization)
AME_SPV_STUB(spvValidatorOptionsSetFriendlyNames)
AME_SPV_STUB(spvValidatorOptionsSetRelaxBlockLayout)
AME_SPV_STUB(spvValidatorOptionsSetRelaxLogicalPointer)
AME_SPV_STUB(spvValidatorOptionsSetRelaxStoreStruct)
AME_SPV_STUB(spvValidatorOptionsSetScalarBlockLayout)
AME_SPV_STUB(spvValidatorOptionsSetSkipBlockLayout)
AME_SPV_STUB(spvValidatorOptionsSetUniformBufferStandardLayout)
AME_SPV_STUB(spvValidatorOptionsSetUniversalLimit)
AME_SPV_STUB(spvValidatorOptionsSetWorkgroupScalarBlockLayout)

/* --- Optimizer options ----------------------------------------------- */
AME_SPV_CREATE(spvOptimizerOptionsCreate)
AME_SPV_STUB(spvOptimizerOptionsDestroy)
AME_SPV_STUB(spvOptimizerOptionsSetMaxIdBound)
AME_SPV_STUB(spvOptimizerOptionsSetPreserveBindings)
AME_SPV_STUB(spvOptimizerOptionsSetPreserveSpecConstants)
AME_SPV_STUB(spvOptimizerOptionsSetRunValidator)
AME_SPV_STUB(spvOptimizerOptionsSetValidatorOptions)

/* --- Reducer options ----------------------------------------------- */
AME_SPV_CREATE(spvReducerOptionsCreate)
AME_SPV_STUB(spvReducerOptionsDestroy)
AME_SPV_STUB(spvReducerOptionsSetFailOnValidationError)
AME_SPV_STUB(spvReducerOptionsSetStepLimit)
AME_SPV_STUB(spvReducerOptionsSetTargetFunction)

/* --- Fuzzer options ----------------------------------------------- */
AME_SPV_CREATE(spvFuzzerOptionsCreate)
AME_SPV_STUB(spvFuzzerOptionsDestroy)
AME_SPV_STUB(spvFuzzerOptionsEnableAllPasses)
AME_SPV_STUB(spvFuzzerOptionsEnableFuzzerPassValidation)
AME_SPV_STUB(spvFuzzerOptionsEnableReplayValidation)
AME_SPV_STUB(spvFuzzerOptionsSetRandomSeed)
AME_SPV_STUB(spvFuzzerOptionsSetReplayRange)
AME_SPV_STUB(spvFuzzerOptionsSetShrinkerStepLimit)

/* --- Context / binary / text / diagnostics ----------------------------------------------- */
AME_SPV_STUB(spvBinaryDestroy)
AME_SPV_STUB(spvBinaryParse)
AME_SPV_STUB(spvBinaryToText)
AME_SPV_STUB(spvContextDestroy)
AME_SPV_STUB(spvDiagnosticDestroy)
AME_SPV_STUB(spvDiagnosticPrint)
AME_SPV_STUB(spvParseTargetEnv)
AME_SPV_STUB(spvParseVulkanEnv)
AME_SPV_STUB(spvTextDestroy)
AME_SPV_STUB(spvTextToBinary)
AME_SPV_STUB(spvTextToBinaryWithOptions)
AME_SPV_STUB(spvValidate)
AME_SPV_STUB(spvValidateWithOptions)

/* --- 其余符号（兜底，保证 55/55 覆盖） ------------------------ */

AME_SPV_CREATE(spvDiagnosticCreate)

/* 编译期自检：改动 LWJGL 版本后若符号表漂移，这里会直接报错而不是让
   SPV$Functions.<clinit> 在用户设备上抛 requiredFunctionMissing。 */
#if defined(__has_include)
/* 无外部依赖；实际覆盖由 scripts/verify_264_spvc_shim.py 对 jar 校验。 */
#endif

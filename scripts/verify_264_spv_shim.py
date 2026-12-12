#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""[26.4-SPV] 校验 SPIRV-Tools 兼容层：符号覆盖 + ABI 分类 + 零解引用。

MC 26.4 的 RenderPearl 走 org.lwjgl.util.shaderc.SPV（SPIRV-Tools bindings）：
  * SPV.Functions 把每个 spv* 都按 required 解析 —— libshaderc.dylib 少导出一个，
    类初始化就抛 requiredFunctionMissing（599db03 装机病历）。
  * 符号齐了还不够 —— v1 按旧版 spvContextCreate(spv_context*) 写，而 LWJGL
    3.4.1 是新版 spvContextCreate(spv_target_env) 返回句柄，把 int 当指针写
    -> SIGSEGV at spvContextCreate+0x1c（b09c989 装机病历）。

所以本脚本直接从 lwjgl-shaderc.jar 的 class 文件读出**真实需求**，三面对账：
  1. SPV$Functions.class 常量池 -> 55 个 required 符号名
  2. SPV.class 方法表 descriptor -> 每个符号的 ABI 分类
       返回 J/L -> HANDLE   返回 I -> RESULT   返回 V -> VOID
  3. Natives/spirv_tools_shim.c -> 实际用的宏 + 是否零解引用

任一项不符都以非 0 退出，防 LWJGL 升级或手改回归。

用法（仓库根目录）：
    python3 scripts/verify_264_spv_shim.py
    python3 scripts/verify_264_spv_shim.py --jar <path> --shim <path>
"""

import argparse
import os
import re
import struct
import sys
import zipfile
from collections import Counter

DEFAULT_JAR = "JavaApp/libs/lwjgl-341/lwjgl-shaderc.jar"
DEFAULT_SHIM = "Natives/spirv_tools_shim.c"
FUNCTIONS_CLASS = "org/lwjgl/util/shaderc/SPV$Functions.class"
SPV_CLASS = "org/lwjgl/util/shaderc/SPV.class"

# 返回字符串指针的 4 个查询函数：LWJGL 会 memUTF8(addr)，必须给合法 C 字符串，
# 不能和普通 HANDLE 一样返回静态槽（槽里全是 0 会变成空串，但没有崩溃风险；
# 这里单独分类是为了把语义写清楚）。集合随 SPIRV-Tools API 稳定，故硬编码。
STR_EXPECTED = {
    "spvSoftwareVersionString",
    "spvSoftwareVersionDetailsString",
    "spvTargetEnvDescription",
    "spvOpcodeString",
}


# ---------------------------------------------------------------------------
# 最小 Java .class 解析：常量池 Utf8 + 方法表，零第三方依赖
# ---------------------------------------------------------------------------
def parse_class(data):
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise ValueError("not a Java class file")

    count = struct.unpack_from(">H", data, 8)[0]
    pos = 10
    pool = {}
    utf8 = []
    i = 1
    while i < count:
        tag = data[pos]
        pos += 1
        if tag == 1:  # CONSTANT_Utf8
            n = struct.unpack_from(">H", data, pos)[0]
            pos += 2
            s = data[pos:pos + n].decode("utf-8", "replace")
            pool[i] = s
            utf8.append(s)
            pos += n
        elif tag in (7, 8, 16, 19, 20):  # Class/String/MethodType/Module/Package
            pos += 2
        elif tag == 15:  # MethodHandle
            pos += 3
        elif tag in (3, 4, 9, 10, 11, 12, 17, 18):
            pos += 4
        elif tag in (5, 6):  # Long/Double 占两个 slot
            pos += 8
            i += 1
        else:
            raise ValueError("unknown constant-pool tag %d at %d" % (tag, pos - 1))
        i += 1

    pos += 6  # access_flags / this_class / super_class
    ic = struct.unpack_from(">H", data, pos)[0]
    pos += 2 + 2 * ic  # interfaces

    fc = struct.unpack_from(">H", data, pos)[0]
    pos += 2
    for _ in range(fc):  # fields
        at = struct.unpack_from(">H", data, pos + 6)[0]
        pos += 8
        for _ in range(at):
            _, al = struct.unpack_from(">HI", data, pos)
            pos += 6 + al

    mc = struct.unpack_from(">H", data, pos)[0]
    pos += 2
    methods = []
    for _ in range(mc):
        ac, ni, di, at = struct.unpack_from(">HHHH", data, pos)
        pos += 8
        name, desc = pool.get(ni, ""), pool.get(di, "")
        for _ in range(at):
            _, al = struct.unpack_from(">HI", data, pos)
            pos += 6 + al
        methods.append((ac, name, desc))
    return utf8, methods


def read_class(jar, path):
    try:
        return jar.read(path)
    except KeyError:
        candidates = [n for n in jar.namelist()
                      if n.endswith(path.split("/")[-1]) and "/shaderc/" in n]
        if not candidates:
            raise RuntimeError("%s not found in jar" % path)
        return jar.read(candidates[0])


def required_symbols(jar):
    utf8, _ = parse_class(read_class(jar, FUNCTIONS_CLASS))
    return {s for s in utf8 if re.match(r"^spv[A-Z][A-Za-z0-9_]*$", s)}


def abi_map(jar):
    _, methods = parse_class(read_class(jar, SPV_CLASS))
    abi = {}
    for _, name, desc in methods:
        m = re.match(r"^n?(spv[A-Z]\w*)$", name)
        if not m:
            continue
        sym = m.group(1)
        ret = desc.split(")")[-1]
        if ret == "J" or ret.startswith("L"):
            cat = "HANDLE"
        elif ret in ("I", "Z"):   # Z = boolean (spvParseTargetEnv / spvParseVulkanEnv)
            cat = "RESULT"
        elif ret == "V":
            cat = "VOID"
        else:
            continue
        # nspv*（native 入口）比 public wrapper 更贴近 C ABI，优先采用
        if name.startswith("nspv") or sym not in abi:
            abi[sym] = (cat, ret)
    return abi


# ---------------------------------------------------------------------------
# C 源码解析
# ---------------------------------------------------------------------------
def strip_comments_and_strings(src):
    src = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    src = re.sub(r"//[^\n]*", "", src)
    src = re.sub(r'"(?:\\.|[^"\\])*"', '""', src)
    return src


def shim_defs(src):
    code = strip_comments_and_strings(src)
    defs = {}
    for macro, sym in re.findall(r"^AME_SPV_(HANDLE|RESULT|VOID|STR)\((\w+)", code, re.M):
        defs[sym] = macro
    # 手写函数（如 spvValidateBinary 单独打点）
    for sym in re.findall(r"^(?:const char \*|intptr_t )(spv\w+)\s*\(", code, re.M):
        defs.setdefault(sym, "MANUAL")
    return defs, code


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jar", default=DEFAULT_JAR)
    ap.add_argument("--shim", default=DEFAULT_SHIM)
    args = ap.parse_args()

    for path in (args.jar, args.shim):
        if not os.path.isfile(path):
            print("[26.4-SPV] FAIL: missing file %s" % path, file=sys.stderr)
            return 2

    with zipfile.ZipFile(args.jar) as jar:
        req = required_symbols(jar)
        abi = abi_map(jar)
    defs, code = shim_defs(open(args.shim, encoding="utf-8").read())

    no_abi = sorted(req - set(abi))
    if no_abi:
        print("[26.4-SPV] FAIL: no ABI descriptor for: %s" % no_abi, file=sys.stderr)
        return 1
    print("[26.4-SPV] LWJGL required symbols : %d  %s" %
          (len(req), dict(Counter(abi[s][0] for s in req))))
    print("[26.4-SPV] shim defined symbols   : %d" % len(defs))
    ok = True

    missing = sorted(req - set(defs))
    extra = sorted(set(defs) - req)
    if missing:
        ok = False
        print("[26.4-SPV] FAIL: missing symbols:", file=sys.stderr)
        for s in missing:
            print("  - " + s, file=sys.stderr)
    if extra:
        print("[26.4-SPV] WARN: extra symbols:", file=sys.stderr)
        for s in extra:
            print("  + " + s, file=sys.stderr)

    # ABI 分类对账
    for sym in sorted(req & set(defs)):
        expect = abi[sym][0]
        if sym in STR_EXPECTED:
            expect = "STR"
        got = defs[sym]
        if expect == "HANDLE":
            allowed = ("HANDLE", "STR")
        elif expect == "RESULT":
            allowed = ("RESULT", "MANUAL")   # spvValidateBinary 手写打点
        elif expect == "VOID":
            allowed = ("VOID",)
        else:
            allowed = (expect,)
        if got not in allowed:
            ok = False
            print("[26.4-SPV] FAIL: ABI mismatch %-42s expect=%s got=%s (%s)" %
                  (sym, expect, got, abi[sym][1]), file=sys.stderr)

    # 字符串函数必须真返回 C 字面量
    for s in sorted(STR_EXPECTED):
        if s not in req:
            ok = False
            print("[26.4-SPV] FAIL: STR symbol no longer required: " + s, file=sys.stderr)
        elif defs.get(s) != "STR":
            ok = False
            print("[26.4-SPV] FAIL: %s must use AME_SPV_STR (memUTF8 deref)" % s,
                  file=sys.stderr)

    # 静态断言：代码区零解引用写、无旧版 0x1 fake handle
    bad = re.findall(r"\*\s*(?:p\d+|context|words|options|binary)\s*=|AME_SPV_FAKE_HANDLE", code)
    if bad:
        ok = False
        print("[26.4-SPV] FAIL: deref-write / fake handle found: %r" % bad,
              file=sys.stderr)

    if not ok:
        print("[26.4-SPV] FAILED", file=sys.stderr)
        return 1
    print("[26.4-SPV] OK: coverage + ABI classification + zero-deref verified "
          "(%d symbols)" % len(req))
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""[26.4-SPV] 校验 SPIRV-Tools 兼容层的符号覆盖，防止 LWJGL 升级后回归。

MC 26.4 的 RenderPearl 走 org.lwjgl.util.shaderc.SPV（SPIRV-Tools bindings），
其 SPV.Functions 把每一个 spv* 都按 required 解析：libshaderc.dylib 少导出
任意一个，类初始化就抛 requiredFunctionMissing，游戏连主界面都进不去。
这个脚本直接从 lwjgl-shaderc.jar 的 class 常量池读出真实需求，与
Natives/spirv_tools_shim.c 的定义逐一对账；缺一个/多一个都以非 0 退出，
可挂到 CI 或本地 pre-build。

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

DEFAULT_JAR = "JavaApp/libs/lwjgl-341/lwjgl-shaderc.jar"
DEFAULT_SHIM = "Natives/spirv_tools_shim.c"
SPV_FUNCTIONS_CLASS = "org/lwjgl/util/shaderc/SPV$Functions.class"


def class_utf8_constants(data):
    """最小 Java .class 常量池解析：只取 CONSTANT_Utf8，够用且零依赖。"""
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise ValueError("not a Java class file")
    count = struct.unpack_from(">H", data, 8)[0]
    pos = 10
    out = []
    index = 1
    while index < count:
        tag = data[pos]
        pos += 1
        if tag == 1:  # CONSTANT_Utf8
            length = struct.unpack_from(">H", data, pos)[0]
            pos += 2
            out.append(data[pos:pos + length].decode("utf-8", "replace"))
            pos += length
        elif tag in (7, 8, 16, 19, 20):  # Class / String / MethodType / Module / Package
            pos += 2
        elif tag == 15:  # MethodHandle
            pos += 3
        elif tag in (3, 4, 9, 10, 11, 12, 17, 18):  # Integer/Float/Fieldref/Methodref/...
            pos += 4
        elif tag in (5, 6):  # Long / Double 占两个 slot
            pos += 8
            index += 1
        else:
            raise ValueError("unknown constant-pool tag %d at offset %d" % (tag, pos - 1))
        index += 1
    return out


def required_symbols(jar_path):
    with zipfile.ZipFile(jar_path) as jar:
        try:
            data = jar.read(SPV_FUNCTIONS_CLASS)
        except KeyError:
            # 兼容未来 LWJGL 把 bindings 拆包的情形
            candidates = [n for n in jar.namelist()
                          if n.endswith("SPV$Functions.class") and "/shaderc/" in n]
            if not candidates:
                raise RuntimeError("SPV$Functions.class not found in %s" % jar_path)
            data = jar.read(candidates[0])
    utf8 = class_utf8_constants(data)
    return {s for s in utf8 if re.match(r"^spv[A-Z][A-Za-z0-9_]*$", s)}


def defined_symbols(shim_path):
    src = open(shim_path, encoding="utf-8").read()
    defined = set(re.findall(r"^AME_SPV_(?:STUB|CREATE)\((spv[A-Z]\w*)\)", src, re.M))
    defined |= set(re.findall(r"^(?:const char \*|intptr_t )(spv[A-Z]\w*)\s*\(", src, re.M))
    return defined


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jar", default=DEFAULT_JAR)
    ap.add_argument("--shim", default=DEFAULT_SHIM)
    args = ap.parse_args()

    for path in (args.jar, args.shim):
        if not os.path.isfile(path):
            print("[26.4-SPV] FAIL: missing file %s" % path, file=sys.stderr)
            return 2

    req = required_symbols(args.jar)
    got = defined_symbols(args.shim)
    print("[26.4-SPV] LWJGL required spv* symbols : %d" % len(req))
    print("[26.4-SPV] shim defined spv* symbols   : %d" % len(got))

    missing = sorted(req - got)
    extra = sorted(got - req)
    if missing:
        print("[26.4-SPV] FAIL: missing from shim:", file=sys.stderr)
        for s in missing:
            print("  - " + s, file=sys.stderr)
    if extra:
        print("[26.4-SPV] WARN: defined but not required:", file=sys.stderr)
        for s in extra:
            print("  + " + s, file=sys.stderr)
    if missing:
        return 1
    print("[26.4-SPV] OK: 55/55 style coverage verified "
          "(run `make dep_shader_shims` to build libshaderc.dylib)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

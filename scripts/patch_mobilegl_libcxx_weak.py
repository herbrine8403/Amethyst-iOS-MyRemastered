#!/usr/bin/env python3
"""把 MobileGL dylib 对新增 libc++ 符号的硬导入改成 weak import。

背景（iOS 16.7.15 日志）：
  MobileGL 以 C++23 + Xcode 26 SDK 编译（minOS 14.0），并定义了
  _LIBCPP_DISABLE_AVAILABILITY，链接器因此不会把新 libc++ 符号标成弱引用。
  而 C++23 std::expected 的 std::bad_expected_access<void>（vtable / typeinfo /
  what()）在 iOS 16 及更早系统的 /usr/lib/libc++.1.dylib 里不存在，dlopen 时
  dyld 直接报错：

    Symbol not found: __ZTVNSt3__119bad_expected_accessIvEE
      Expected in: /usr/lib/libc++.1.dylib

  该符号只在 std::expected::value() 的"无值"异常分支才会被使用，MobileGL 自身
  调用点均先判 has_value()，正常路径不会触碰它。

做法：
  解析 LC_DYLD_CHAINED_FIXUPS 的 imports 表，把名字含 bad_expected_access 的
  导入项置 weak_import=1（仅改 4 字节中的 1 个 bit，不改变文件大小与布局）：
  - iOS 16 及以下：dyld 把弱引用解析为 NULL，dylib 可正常加载；
  - iOS 17+：符号存在时仍按正常路径绑定到系统实现，行为不变。

用法：
  python3 scripts/patch_mobilegl_libcxx_weak.py <dylib> [--verify]
  --verify 只检查状态、不写文件（全部已弱化则退出 0，否则退出 1）。
  幂等：对已处理的二进制重复运行安全。
"""
import mmap
import struct
import sys

LC_DYLD_CHAINED_FIXUPS = 0x80000034
MH_MAGIC_64 = 0xFEEDFACF
DYLD_CHAINED_IMPORT = 1
DYLD_CHAINED_IMPORT_ADDEND = 2

TARGET_MARKER = b"bad_expected_access"


def _find_fixups(data):
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_DYLD_CHAINED_FIXUPS:
            dataoff, datasize = struct.unpack_from("<II", data, off + 8)
            return dataoff, datasize
        off += cmdsize
    return None


def _iter_imports(data, fix):
    dataoff, _ = fix
    ver, starts_off, imports_off, symbols_off, imports_count, imports_format, symbols_format = struct.unpack_from(
        "<7I", data, dataoff
    )
    if ver != 0 or symbols_format != 0 or imports_format not in (DYLD_CHAINED_IMPORT, DYLD_CHAINED_IMPORT_ADDEND):
        raise RuntimeError(
            f"unsupported chained fixups layout: version={ver} imports_format={imports_format} symbols_format={symbols_format}"
        )
    stride = 4 if imports_format == DYLD_CHAINED_IMPORT else 8
    symbase = dataoff + symbols_off
    for index in range(imports_count):
        entry_off = dataoff + imports_off + index * stride
        raw = struct.unpack_from("<I", data, entry_off)[0]
        lib_ordinal = raw & 0xFF
        weak = (raw >> 8) & 1
        name_off = (raw >> 9) & 0x7FFFFF
        start = symbase + name_off
        end = data.find(b"\0", start, min(len(data), start + 4096))
        if end < 0:
            raise RuntimeError(f"unterminated import name at entry {index}")
        name = bytes(data[start:end]).decode("utf-8", errors="replace")
        yield index, entry_off, raw, lib_ordinal, weak, name


def _iter_undefined_nlists(data, target_names):
    """遍历 LC_SYMTAB，产出名称命中 target_names 的未定义外部符号 nlist。"""
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    symtab = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x2:  # LC_SYMTAB
            symtab = struct.unpack_from("<IIII", data, off + 8)
            break
        off += cmdsize
    if symtab is None:
        return
    symoff, nsyms, stroff, _ = symtab
    for index in range(nsyms):
        entry_off = symoff + index * 16
        strx, ntype, nsect, ndesc, nval = struct.unpack_from("<IBBHQ", data, entry_off)
        # N_UNDF (N_TYPE mask 0x0e == 0) | N_EXT, 且值必须为 0（真·外部导入）
        if ntype != 0x01 or nval != 0 or strx == 0:
            continue
        start = stroff + strx
        end = data.find(b"\0", start, min(len(data), start + 4096))
        if end < 0:
            continue
        name = bytes(data[start:end]).decode("utf-8", errors="replace")
        if name in target_names:
            yield index, entry_off, ndesc, name


def process(path, verify_only=False):
    with open(path, "rb") as f:
        data = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        if len(data) < 32 or struct.unpack_from("<I", data, 0)[0] != MH_MAGIC_64:
            raise RuntimeError("not a thin 64-bit Mach-O file")
        fix = _find_fixups(data)
        if fix is None:
            raise RuntimeError("LC_DYLD_CHAINED_FIXUPS not found (unexpected linker output)")
        entries = list(_iter_imports(data, fix))
        target_names = {e[5] for e in entries if TARGET_MARKER in e[5].encode()}
        nlists = list(_iter_undefined_nlists(data, target_names))
    data.close()

    targets = [e for e in entries if TARGET_MARKER in e[5].encode()]
    if not targets:
        print(f"[patch_mobilegl_libcxx_weak] no bad_expected_access imports in {path}, nothing to do")
        return True

    pending = [e for e in targets if not e[4]]
    pending_nlists = [n for n in nlists if not (n[2] & 0x0040)]  # N_WEAK_REF
    if verify_only:
        if pending:
            for index, _, _, ordinal, _, name in pending:
                print(f"[patch_mobilegl_libcxx_weak] NOT weak: import[{index}] ordinal={ordinal} {name}")
        if pending_nlists:
            for index, _, ndesc, name in pending_nlists:
                print(f"[patch_mobilegl_libcxx_weak] NOT weak: symtab[{index}] desc=0x{ndesc:x} {name}")
        if pending or pending_nlists:
            return False
        print(f"[patch_mobilegl_libcxx_weak] verified: {len(targets)} bad_expected_access import(s) are weak")
        return True

    if not pending and not pending_nlists:
        print(f"[patch_mobilegl_libcxx_weak] already applied ({len(targets)} weak import(s)), skipping")
        return True

    with open(path, "r+b") as f:
        for index, entry_off, raw, ordinal, _, name in pending:
            f.seek(entry_off)
            f.write(struct.pack("<I", raw | 0x100))
            print(f"[patch_mobilegl_libcxx_weak] weak import[{index}] ordinal={ordinal} {name}")
        for index, entry_off, ndesc, name in pending_nlists:
            f.seek(entry_off + 6)
            f.write(struct.pack("<H", ndesc | 0x0040))
            print(f"[patch_mobilegl_libcxx_weak] weak symtab[{index}] {name}")
    print(f"[patch_mobilegl_libcxx_weak] patched {len(pending)}/{len(targets)} import(s) in {path}")
    return True


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    verify_only = "--verify" in sys.argv[1:]
    if len(args) != 1:
        print(f"Usage: {sys.argv[0]} <dylib> [--verify]", file=sys.stderr)
        return 2
    try:
        ok = process(args[0], verify_only=verify_only)
    except Exception as e:  # noqa: BLE001 - CLI 顶层错误需要可读退出
        print(f"[patch_mobilegl_libcxx_weak] ERROR: {e}", file=sys.stderr)
        return 1
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

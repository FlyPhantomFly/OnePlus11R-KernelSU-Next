#!/usr/bin/env python3
"""Compare vendor module MODVERSIONS CRCs against a built Module.symvers.

Usage:
  python3 kernel_build/check_vendor_crcs.py \
      --symvers kernel_build/artifacts/<tag>/Module.symvers \
      --modules-dir /path/to/vendor_modules

Each module's __versions section is an array of
  struct modversion_info { unsigned long crc; char name[56]; }  (64 bytes on arm64).
A symbol present in Module.symvers with a different CRC means the vendor module
will fail to load (or misbehave) on the new kernel.
"""
import argparse
import os
import struct
import sys

try:
    from elftools.elf.elffile import ELFFile
except ImportError:
    sys.exit("pyelftools is required (install python3-pyelftools or use a venv that has it)")

REC = struct.Struct("<Q56s")

def parse_symvers(path):
    crcs = {}
    with open(path, errors="ignore") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            try:
                crc = int(parts[0], 16)
            except ValueError:
                continue
            # common layouts: crc symbol module export  OR  crc module symbol export
            # kernel 5.10 writes: <crc hex>\t<symbol>\t<module>\t<export>
            crcs[parts[1]] = crc
    return crcs

def module_versions(path):
    with open(path, "rb") as f:
        elf = ELFFile(f)
        if not elf.has_section("__versions"):
            return []
        data = elf.get_section_by_name("__versions").data()
    out = []
    for off in range(0, len(data) - REC.size + 1, REC.size):
        crc, name = REC.unpack_from(data, off)
        name = name.split(b"\0", 1)[0].decode("ascii", "replace")
        if name:
            out.append((name, crc))
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--symvers", required=True)
    ap.add_argument("--modules-dir", required=True)
    args = ap.parse_args()

    symvers = parse_symvers(args.symvers)
    print(f"symvers symbols: {len(symvers)}")
    files = sorted(f for f in os.listdir(args.modules_dir) if f.endswith(".ko"))
    print(f"vendor modules: {len(files)}")
    bad, missing, checked_syms, no_versions = [], [], 0, 0
    for fn in files:
        path = os.path.join(args.modules_dir, fn)
        vers = module_versions(path)
        if not vers:
            no_versions += 1
            continue
        for name, crc in vers:
            checked_syms += 1
            if name in symvers:
                if symvers[name] != crc:
                    bad.append((fn, name, crc, symvers[name]))
            else:
                missing.append((fn, name))
    print(f"modules without __versions: {no_versions}")
    print(f"version records checked against vmlinux symvers: {checked_syms}")
    print(f"CRC mismatches: {len(bad)}")
    for x in bad[:50]:
        print("  MISMATCH %s: %s module_crc=%08x kernel_crc=%08x" % x)
    # missing symbols are usually exports of other vendor .ko modules; report count only
    uniq = sorted({n for _, n in missing})
    print(f"version records not in vmlinux symvers (likely vendor-module exports): {len(missing)} ({len(uniq)} unique names)")
    for n in uniq[:20]:
        print("  not-in-vmlinux:", n)
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main())

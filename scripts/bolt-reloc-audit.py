#!/usr/bin/env python3
"""Check a BOLT rewrite for calls whose displacement it patched in the wrong place.

BOLT writes new PC-relative immediates for the calls it moved. For a call it
takes the instruction to be the usual `opcode, disp32`, so the displacement goes
one byte into the instruction and is measured from there. A call that carries a
prefix byte in front of the opcode does not have that shape: `-fno-plt` plus
linker relaxation produces `rex / call / disp32` for every GOT-indirect call
(the 6-byte form is kept and the extra byte becomes a prefix), and the assembler
pads a direct call with the same prefix for alignment. BOLT then writes the
displacement over the opcode, and the instruction no longer decodes as a call.

Only the relaxed form is affected, because it keeps an R_X86_64_PC32 relocation
while an ordinary direct call has R_X86_64_PLT32. The relocation table of the
pre-BOLT binary records where every displacement lives, so the pre-BOLT binary
and the rewrite can be compared at each of those offsets: a mis-patched site has
lost its call opcode, while a site BOLT left alone still starts with one.

The byte in front of the opcode is not evidence either way. A relaxed call has a
REX prefix there, but so does any call that happens to follow an instruction
ending in an immediate byte of 0x40..0x4f, and BOLT overwrites that immediate
with int3 padding when it moves the enclosing function and turns the old entry
into a jump stub.

Usage: bolt-reloc-audit.py <pre-bolt binary> <bolt output>

Exit status is 0 when every patched call still starts with an opcode, 1 when any
of them was corrupted (the pre-BOLT binary should be shipped instead), and 2
when the inputs could not be compared.
"""
import re
import subprocess
import sys

SECTION_RE = re.compile(r"^\s*\[\s*(\d+)\]\s+(\S+)\s+(\S+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)")
RELOCATION_RE = re.compile(r"^([0-9a-f]{16})\s+([0-9a-f]{16})\s+(\S+)\s+")
# Every one-byte x86 prefix a linker or assembler can pad an instruction with.
PREFIXES = {
    0x26, 0x2E, 0x36, 0x3E, 0x64, 0x65, 0x66, 0x67,
    0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47,
    0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F,
}
CALL_OPCODES = {0xE8, 0xE9}


def sections(path):
    out = subprocess.run(["readelf", "-S", "-W", path], capture_output=True, text=True).stdout
    found = {}
    for line in out.splitlines():
        m = SECTION_RE.match(line)
        if m:
            found[m.group(2)] = (int(m.group(4), 16), int(m.group(5), 16), int(m.group(6), 16))
    return found


def relocations(path):
    out = subprocess.run(["readelf", "-rW", path], capture_output=True, text=True).stdout
    for line in out.splitlines():
        m = RELOCATION_RE.match(line.strip())
        if m:
            yield int(m.group(1), 16), m.group(3)


def main(original, bolted):
    orig_sections = sections(original)
    bolt_sections = sections(bolted)
    if ".text" not in orig_sections:
        print(f"{original}: no .text section", file=sys.stderr)
        return 2

    # BOLT keeps the code it rewrote in place under one of these names.
    for name in (".bolt.org.text", ".text"):
        if name in bolt_sections:
            bolt_section = name
            break
    else:
        print(f"{bolted}: no code section", file=sys.stderr)
        return 2

    orig_addr, orig_off, orig_size = orig_sections[".text"]
    bolt_addr, bolt_off, bolt_size = bolt_sections[bolt_section]
    if (orig_addr, orig_size) != (bolt_addr, bolt_size):
        print(
            f"{bolted}: {bolt_section} at {bolt_addr:#x}+{bolt_size:#x} does not match "
            f"the original .text at {orig_addr:#x}+{orig_size:#x}",
            file=sys.stderr,
        )
        return 2

    with open(original, "rb") as handle:
        orig_code = handle.read()[orig_off:orig_off + orig_size]
    with open(bolted, "rb") as handle:
        bolt_code = handle.read()[bolt_off:bolt_off + bolt_size]

    patched = prefixed = corrupted = 0
    examples = []
    for offset, kind in relocations(original):
        # A direct call is R_X86_64_PLT32 on a modern link; the relaxed
        # GOT-indirect form the bug needs is R_X86_64_PC32.
        if kind not in ("R_X86_64_PC32", "R_X86_64_PLT32"):
            continue
        index = offset - orig_addr
        if not 2 <= index < orig_size - 6:
            continue
        # The relocation points at the displacement; the opcode is just before
        # it, possibly with a prefix byte in front.
        if orig_code[index - 1] not in CALL_OPCODES:
            continue
        patched += 1
        if orig_code[index - 2] not in PREFIXES:
            continue
        prefixed += 1
        # BOLT measures the new displacement from the prefix, so when it patches
        # a site it writes over the opcode: that is the damage to look for, and
        # the byte in front of the call survives. Checking both bytes instead
        # reported a false positive for every call that follows an instruction
        # whose last immediate happened to be 0x40..0x4f: BOLT replacing a moved
        # function's entry with `jmp` plus int3 padding overwrites that immediate
        # while leaving the call opcode alone.
        if bolt_code[index - 1] != orig_code[index - 1]:
            corrupted += 1
            if len(examples) < 8:
                examples.append(
                    f"  {offset:#x}: {orig_code[index - 2:index + 4].hex()} -> "
                    f"{bolt_code[index - 2:index + 4].hex()}"
                )

    print(
        f"{bolted}: {patched} patched call sites, {prefixed} prefix-padded, "
        f"{corrupted} corrupted"
    )
    if corrupted:
        print("\n".join(examples))
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        raise SystemExit(2)
    raise SystemExit(main(sys.argv[1], sys.argv[2]))

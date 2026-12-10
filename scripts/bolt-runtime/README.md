# BOLT instrumentation runtime

`instr.cpp`, `common.h` and `sys_x86_64.h` are copied verbatim from LLVM
23.1.5 (`llvmorg-23.1.5`, commit
`604d7ddfacefc074968a9ba0d88c667ab31b42bd`), path `bolt/runtime/`, under the
Apache License v2.0 with LLVM Exceptions. `config.h` is the file LLVM's CMake
generates for this platform.

`scripts/profile.sh` compiles `instr.cpp` with Clang instead of using Arch's
prebuilt `libbolt_rt_instr.a`. Arch builds LLVM with GCC, and that runtime
object contains `R_X86_64_GOTPCRELX` relocations that BOLT's JITLink cannot
lower while instrumenting a binary:

```
BOLT-ERROR: JITLink failed: In graph instr.cpp.o, section .text
  unsupported edge kind RequestGOTAndTransformToPCRel32GOTLoadRelaxable
```

Clang emits no such relocations, so the same runtime compiled with Clang works.
The archive is passed with `--runtime-instrumentation-lib`.

The runtime ABI is version-coupled to `llvm-bolt`. When Arch's LLVM major
version changes, refresh these files from the matching tag.

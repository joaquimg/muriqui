#!/usr/bin/env bash
# Build muriqui. Run from the repository root, after
# `julia --project=.github/julia .github/julia/configure.jl .` has written the
# dependency paths into make.inc.
set -euo pipefail

NPROC=$( (nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2) )

# make.inc keys its tools off $(OS), which is Windows_NT under MSYS2 too, and
# there it selects the MSVC spellings -- `lib -out:` for the archiver, `del` for
# rm. Those are wrong for mingw, so override them. The trailing space in AR_CMD
# matters: the Makefile expands "$(AR_CMD)$(LIBNAME)".
#
# Written as a wrapper rather than an array because macOS still ships bash 3.2,
# where expanding an empty array under `set -u` aborts with "unbound variable".
mrq_make() {
    if [[ "${OS:-}" == "Windows_NT" ]]; then
        make "$@" AR_CMD="ar rv " RM_CMD="rm -rf" COPY_CMD="cp" MKDIR_CMD="mkdir -p"
    else
        make "$@"
    fi
}

# Build the internal subpackages explicitly rather than through `all`: that
# target chains "lib cleanexe muriqui", and the executable rule also depends on
# `sublibs`, which races under -j. codspm is header-only.
for d in codminlpp codbb codopt codnumcomp; do
    mrq_make -C "$d" -j"$NPROC"
done
mrq_make -j"$NPROC" lib
mrq_make muriqui

# The PE linker appends .exe itself, so the produced name differs per platform.
if [[ -f muriqui.exe ]]; then
    echo "built muriqui.exe"
else
    echo "built muriqui"
fi

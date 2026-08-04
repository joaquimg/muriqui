# Point muriqui's make.inc at the dependencies and switch on the features that
# need them. Run from the repository root before `make`.
#
#   julia --project=.github/julia .github/julia/configure.jl [repo-root]

include(joinpath(@__DIR__, "deps.jl"))
using .MuriquiDeps: mp, linkdir, incdir, library_dirs
using ASL_jll, Ipopt_jll, Cbc_jll, Cgl_jll, Clp_jll, CoinUtils_jll, GLPK_jll, Osi_jll

const ROOT = abspath(length(ARGS) >= 1 ? ARGS[1] : pwd())

################################################################################
# 1. Feature flags.
#
# WAXM_config.h is muriqui's master switchboard and every flag in it defaults to
# 0. Leaving them there still produces a binary, but one that refuses every input
# at run time -- "Error! AMPL Solver Library was not available in the compilation
# time!" -- so a silent failure here would be worse than a loud one.
################################################################################
const FEATURES = ["WAXM_HAVE_ASL", "WAXM_HAVE_IPOPT", "WAXM_HAVE_CBC", "WAXM_HAVE_GLPK"]

function set_feature_flags(root)
    master = joinpath(root, "WAXM_config.h")
    text = read(master, String)
    for flag in FEATURES
        text = replace(text, Regex("^#define $flag\\s+.*\$", "m") => "#define $flag 1")
    end
    write(master, text)
    verify = read(master, String)
    for flag in FEATURES
        occursin(Regex("^#define $flag 1\$", "m"), verify) ||
            error("failed to enable $flag in $master")
    end
    println("  enabled ", join(FEATURES, ", "))
end

################################################################################
# 2. Subdirectory copies of WAXM_config.h.
#
# In git these are symlinks to the one in the repository root, so on Unix step 1
# already covers them. Windows checks symlinks out as ordinary ~16-byte text
# files holding the target path (core.symlinks defaults to false), so every
# `#include "WAXM_config.h"` under codbb/ codopt/ ... would read that stub
# instead of the header -- and since the flags would then be absent rather than
# set, the build silently produces a solver with every feature switched off.
#
# Runs *after* step 1 so the copies carry the flags.
################################################################################
function materialize_symlinked_headers(root)
    master = joinpath(root, "WAXM_config.h")
    contents = read(master, String)
    n = 0
    for (dir, _, files) in walkdir(root)
        for f in files
            f == "WAXM_config.h" || continue
            path = joinpath(dir, f)
            (path == master || islink(path)) && continue
            stub = strip(read(path, String))
            # A symlink checked out as text is a single line naming its target.
            if !occursin('\n', stub) && endswith(stub, "WAXM_config.h")
                write(path, contents)
                n += 1
            end
        end
    end
    n > 0 && println("  materialized $n symlinked header(s) (Windows checkout)")
end

################################################################################
# 3. make.inc.
#
# Every dependency block in make.inc ships commented out. Rather than uncomment a
# dozen of them, append overrides: GNU make honours the last assignment, and the
# aggregate variables (OPTSINC, MINLPPROBLIB, ...) use recursive `=`, so they
# pick these up.
################################################################################
function write_make_inc(root)
    # ASL's extras are platform dependent: -lrt is Linux-only, mingw has no
    # libdl, and there clock_gettime -- used by the inline timers in
    # codbb/BBL_tools.hpp and codopt/OPT_tools.hpp -- comes from winpthreads.
    asl_extra = Sys.iswindows() ? "-lpthread" : Sys.isapple() ? "-ldl" : "-lrt -ldl"

    # muriqui drives Cbc through its C++ API (CbcModel + OsiClpSolverInterface),
    # so the whole COIN-OR stack is needed at link time. Each of these is its own
    # artifact directory with its own include/coin, so all of them go on the
    # include path: OsiSolverInterface.hpp lives in Osi_jll, not Cbc_jll.
    coin = [Cbc_jll, Cgl_jll, Clp_jll, Osi_jll, CoinUtils_jll]

    dirs = library_dirs()
    # On Windows, deliberately do NOT put the whole artifact closure on the link
    # line. Those directories contain import libraries from the toolchain that
    # built the JLLs, and with ~34 of them ahead of the compiler's own paths ld
    # picks up a foreign C runtime -- the build then fails in crt2.o with
    # undefined references to __p___initenv, _crt_atexit, _initterm_e, round and
    # strnlen. Nothing is lost: the -L flags actually needed are the per-library
    # ones below, and DLLs are found through PATH at run time (see deps.jl),
    # since PE has no rpath.
    linkflags = Sys.iswindows() ? "" : join("-L" .* dirs, " ")
    if !Sys.iswindows()
        linkflags *= " " * join(["-Wl,-rpath,$d" for d in dirs], " ")
    end
    if Sys.islinux()
        # -rpath-link lets ld resolve the dependencies-of-dependencies it is
        # shown but never asked to link.
        linkflags *= " " * join(["-Wl,-rpath-link,$d" for d in dirs], " ")
        # Emit DT_RPATH rather than DT_RUNPATH. RUNPATH applies only to the
        # direct dependencies of the object carrying it, so with it libCbcSolver
        # cannot find libClp through *our* search path and the binary dies at
        # startup with "libClp.so.1: cannot open shared object file".
        linkflags *= " -Wl,--disable-new-dtags"
        # Those same libraries have undefined symbols of their own (BLAS behind
        # libblastrampoline, the gfortran runtime). They are satisfied at run
        # time; without this ld refuses to finish the link.
        linkflags *= " -Wl,--allow-shlib-undefined"
    end

    open(joinpath(root, "make.inc"), "a") do io
        println(io, """

        ######################## appended by .github/julia/configure.jl ########################
        # The stock CXXFLAGS are "-O3 -m64 -march=native -Wall": -march=native makes
        # the binary non-portable and -m64 breaks 32-bit builds, so neither is used
        # here. OpenMP is not needed -- WAXM_OMP_MULTITHREADING is never defined, so
        # MRQ_OMP_MULTITHREADING evaluates to 0 and threading is C++11 std::thread.
        #
        # -include cstdint works around a portability problem this CI found on its
        # first run. codopt/OPT_basesolvers.hpp declares
        #     std::map<std::string, int64_t> intParams;
        # without including <cstdint>. Compilers up to roughly GCC 12 pulled that
        # header in via another include, but GCC 13 and newer -- MSYS2 currently
        # ships 16 -- do not, so int64_t is unknown, the member degrades to a
        # non-class `int`, and every later use fails with "request for member
        # 'count' in ... which is of non-class type 'int'". Forcing the header from
        # the command line keeps this workaround inside .github/; the real fix is a
        # one-line #include in that header.
        CXXFLAGS = -O2 -std=c++11 -fPIC -w -include cstdint
        CXXLINKFLAGS = $linkflags
        PARALEL =

        ASLDIR = $(mp(ASL_jll.artifact_dir))
        ASLINC = -I$(incdir(ASL_jll))
        ASLLIB = -L$(linkdir(ASL_jll)) -lasl $asl_extra

        IPOPTDIR = $(mp(Ipopt_jll.artifact_dir))
        IPOPTINC = -I$(incdir(Ipopt_jll))/coin-or
        IPOPTLIB = -L$(linkdir(Ipopt_jll)) -lipopt

        CBCDIR = $(mp(Cbc_jll.artifact_dir))
        CBCINC = $(join(["-I$(incdir(m))/coin" for m in coin], " "))
        CBCLIB = $(join(unique("-L" .* linkdir.(coin)), " ")) -lCbcSolver -lCbc -lOsiCbc -lCgl -lOsiClp -lClpSolver -lClp -lOsi -lCoinUtils

        GLPKDIR = $(mp(GLPK_jll.artifact_dir))
        GLPKINC = -I$(incdir(GLPK_jll))
        GLPKLIB = -L$(linkdir(GLPK_jll)) -lglpk
        """)
    end
    println("  wrote make.inc against $(length(dirs)) artifact directories")
end

println("Configuring muriqui in $ROOT")
set_feature_flags(ROOT)
materialize_symlinked_headers(ROOT)
write_make_inc(ROOT)
for (name, m) in ("ASL" => ASL_jll, "Ipopt" => Ipopt_jll, "Cbc" => Cbc_jll, "GLPK" => GLPK_jll)
    println("  ", rpad(name, 6), " ", m.artifact_dir)
end

# Locating muriqui's dependencies.
#
# ASL, Ipopt, Cbc and GLPK are fetched as Julia JLL artifacts rather than from
# apt/brew/vcpkg. They are the only source that offers all four, built
# consistently, on Linux, macOS and Windows alike -- ASL in particular is
# packaged by none of the three -- and they are the same binaries the muriqui_jll
# Julia package ships, so CI links what users actually run.
#
# Shared by configure.jl (build time) and runtests.jl (run time).

module MuriquiDeps

using Pkg
using ASL_jll, Ipopt_jll, Cbc_jll, Cgl_jll, Clp_jll, CoinUtils_jll, GLPK_jll, Osi_jll
using CompilerSupportLibraries_jll, OpenBLAS32_jll, libblastrampoline_jll

"""Rewrite a path for make/gcc: GNU make reads `\\` as an escape and as a line
continuation, and mingw's gcc is perfectly happy with forward slashes."""
mp(p) = replace(p, '\\' => '/')

"""Directory holding the linkable files of a JLL. BinaryBuilder puts shared
libraries in `lib/` on Unix but in `bin/` on Windows (next to the executables),
where `lib/` holds only import libraries -- and some JLLs ship no `lib/` at all
there, in which case GNU ld links directly against the `.dll`."""
function linkdir(m)
    lib = joinpath(m.artifact_dir, "lib")
    return isdir(lib) ? mp(lib) : mp(joinpath(m.artifact_dir, "bin"))
end

incdir(m) = mp(joinpath(m.artifact_dir, "include"))

"""Every directory in this project that holds shared libraries.

The four direct dependencies drag in a deep transitive closure of their own --
Ipopt needs MUMPS, SPRAL, METIS and a BLAS behind libblastrampoline; Clp needs
libmpiseq; several need the gfortran runtime from CompilerSupportLibraries. Each
is a separate artifact directory, whereas inside a BinaryBuilder sandbox they are
all merged into a single prefix, which is why muriqui's own Yggdrasil recipe
never has to think about this. Walking `Pkg.dependencies()` picks up the whole
closure, and scoping it to the active project keeps unrelated artifacts out."""
function library_dirs()
    dirs = String[]
    for (uuid, dep) in Pkg.dependencies()
        endswith(dep.name, "_jll") || continue
        try
            m = Base.require(Base.PkgId(uuid, dep.name))
            isdefined(m, :artifact_dir) || continue
            # "lib/julia" matters for libblastrampoline_jll, which is not a
            # downloaded artifact at all: its artifact_dir is the Julia
            # installation itself, whose lib/ holds only libjulia while the
            # private libraries -- libblastrampoline among them -- live one
            # level deeper.
            for sub in ("lib", joinpath("lib", "julia"), "bin")
                d = joinpath(getproperty(m, :artifact_dir), sub)
                isdir(d) && push!(dirs, mp(d))
            end
        catch err
            @warn "could not resolve $(dep.name)" exception = err
        end
    end
    # libblastrampoline_jll and CompilerSupportLibraries_jll are stdlib JLLs
    # living inside the Julia installation rather than in a downloaded artifact,
    # and their LIBPATH is authoritative where the guesswork above is not. Ipopt
    # and the whole COIN-OR stack link against libblastrampoline, and MUMPS and
    # SPRAL need libgfortran, for which macOS has no system copy at all.
    for m in (libblastrampoline_jll, CompilerSupportLibraries_jll)
        try
            push!(dirs, mp(m.LIBPATH[]))
        catch err
            @warn "could not resolve LIBPATH for $m" exception = err
        end
    end
    return unique!(dirs)
end

"""Put the dependency libraries on the dynamic loader's search path for any
process we launch. The built binary also carries an rpath covering these, but
that only helps when the loader honours it for indirect dependencies, so set the
environment too."""
function set_library_path!()
    dirs = library_dirs()
    var = Sys.iswindows() ? "PATH" : Sys.isapple() ? "DYLD_FALLBACK_LIBRARY_PATH" :
                                                     "LD_LIBRARY_PATH"
    sep = Sys.iswindows() ? ";" : ":"
    existing = get(ENV, var, "")
    parts = if Sys.iswindows()
        # Append rather than prepend on Windows. These directories include
        # Julia's own bin, which ships libstdc++-6.dll, libgcc_s_seh-1.dll and
        # libwinpthread-1.dll from the toolchain Julia was built with. Putting
        # them first shadows the MSYS2 runtime that muriqui.exe was just compiled
        # against, and the executable then fails to start at all. The JLL DLLs we
        # do need have unique names, so being later on PATH costs nothing.
        vcat(isempty(existing) ? String[] : [existing], dirs)
    else
        vcat(dirs, isempty(existing) ? String[] : [existing])
    end
    ENV[var] = join(parts, sep)

    # Ipopt reaches its BLAS through libblastrampoline, which resolves the
    # backend at run time and jumps to a null pointer if nothing is registered --
    # Ipopt_jll's own `ipopt` binary segfaults the same way. AmplNLWriter sets
    # this itself for JLL-backed solvers; muriqui is a plain path here, so set it.
    if isempty(get(ENV, "LBT_DEFAULT_LIBS", ""))
        ENV["LBT_DEFAULT_LIBS"] = OpenBLAS32_jll.libopenblas
    end
    return dirs
end

end # module

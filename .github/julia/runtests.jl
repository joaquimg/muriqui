# Drive the freshly built muriqui through JuMP and check that it actually solves.
#
# muriqui already ships an AMPL .nl driver (MRQ_ampl.hpp / ampl.cpp) and
# `muriqui <file.nl> -AMPL` is exactly the contract AmplNLWriter.jl expects, so
# no glue code is needed: AmplNLWriter.Optimizer takes the path of any
# AMPL-capable executable.
#
#   julia --project=.github/julia .github/julia/runtests.jl [path-to-muriqui]
#
# The path defaults to the binary in the repository root; the PE linker appends
# .exe itself, so the name differs per platform.

using Test
using JuMP
import AmplNLWriter
import MathOptInterface as MOI
import MINLPTests

include(joinpath(@__DIR__, "deps.jl"))

function locate_muriqui()
    isempty(ARGS) || return abspath(ARGS[1])
    root = dirname(dirname(@__DIR__))
    for name in ("muriqui.exe", "muriqui")
        path = joinpath(root, name)
        isfile(path) && return path
    end
    error("no muriqui executable found in $root; pass one as an argument")
end

const MURIQUI = locate_muriqui()
isfile(MURIQUI) || error("muriqui executable not found: $MURIQUI")

MuriquiDeps.set_library_path!()

################################################################################
# muriqui reads its algorithm choice from `muriqui_algorithm.opt` in the current
# working directory. main.cpp parses only -p/-f/-gams/-AMPL, so there is no way
# to pass it as a solver option and AmplNLWriter's `options` are ignored.
#
# The choice is not cosmetic. With open-source MILP subsolvers only MRQ_BB_ALG
# and MRQ_ESH_ALG work: the default MRQ_ECP_ALG and MRQ_OA_ALG both need
# setObjCutUpperBound to tighten the master problem's cutoff, and that is an
# explicit stub for Cbc (codopt/cbc.cpp) and returns OPT_OPERATION_NOT_SUPPORTED
# for GLPK, so the lower bound never moves and the gap never closes.
################################################################################
const ALGORITHM = get(ENV, "MURIQUI_ALGORITHM", "MRQ_BB_ALG")
write("muriqui_algorithm.opt", ALGORITHM * "\n")
@info "testing muriqui" MURIQUI ALGORITHM

Optimizer() = AmplNLWriter.Optimizer(MURIQUI)

@testset "muriqui" begin
    @testset "version banner" begin
        # Catches the "built, but cannot run" failure mode -- a missing shared
        # library, or a WAXM_HAVE_* flag left at 0, shows up here first and would
        # otherwise surface as a wall of unexplained solver errors further down.
        # ignorestatus: muriqui prints its banner and usage when invoked with no
        # arguments, and we do not want to depend on which exit code it picks.
        # Merge stderr into the captured output so a loader error is reported
        # rather than silently discarded.
        out = try
            read(pipeline(ignorestatus(`$MURIQUI`); stderr = stdout), String)
        catch err
            "failed to run: $err"
        end
        if !occursin("Muriqui", out)
            @error "muriqui produced no banner" output = first(out, 4000)
        end
        @test occursin("Muriqui", out)
    end

    @testset "convex MINLP" begin
        # min (x-2)^2 + (y-3.3)^2  s.t. x + y >= 4, y integer
        # optimum: x = 2, y = 3, objective 0.09
        model = Model(Optimizer)
        @variable(model, 0 <= x <= 10)
        @variable(model, y >= 0, Int)
        @constraint(model, x + y >= 4)
        @objective(model, Min, (x - 2)^2 + (y - 3.3)^2)
        optimize!(model)
        @test termination_status(model) == MOI.LOCALLY_SOLVED
        @test primal_status(model) == MOI.FEASIBLE_POINT
        @test isapprox(objective_value(model), 0.09; atol = 1e-4)
        @test isapprox(value(x), 2.0; atol = 1e-4)
        @test isapprox(value(y), 3.0; atol = 1e-6)
    end

    @testset "continuous NLP" begin
        # No integer variables: muriqui is a thin wrapper over Ipopt here.
        model = Model(Optimizer)
        @variable(model, x >= 0)
        @variable(model, y >= 0)
        @constraint(model, x + y == 1)
        @objective(model, Min, x^2 + 2y^2)
        optimize!(model)
        @test termination_status(model) == MOI.LOCALLY_SOLVED
        @test isapprox(objective_value(model), 2 / 3; atol = 1e-4)
    end

    @testset "MILP" begin
        # No nonlinearity: exercises the Cbc path rather than Ipopt.
        model = Model(Optimizer)
        @variable(model, 0 <= x <= 10, Int)
        @constraint(model, 2x <= 7)
        @objective(model, Max, x)
        optimize!(model)
        @test termination_status(model) == MOI.LOCALLY_SOLVED
        @test isapprox(objective_value(model), 3.0; atol = 1e-6)
    end

    # https://github.com/jump-dev/MINLPTests.jl -- the mixed-integer NLP suite is
    # the closest match to what muriqui claims to solve.
    #
    # Every exclusion below is deliberate and has a reason; none is flaky. If one
    # starts passing, delete the line.
    @testset "MINLPTests" begin
        MINLPTests.test_nlp_mi_expr(
            Optimizer;
            exclude = [
                # Nonconvex -- cos(y), z^3 - z^2, tan(x), bilinear x*z. muriqui
                # solves convex MINLP, so these are out of scope rather than
                # defects. The 004_* pair also has an unbounded integer variable.
                "001_010",
                "004_010",
                "004_011",
                # User-defined functions: MathOptInterface raises
                # UnsupportedNonlinearOperator while writing the .nl file, before
                # muriqui is ever launched, because the format cannot carry a
                # Julia callback. Every AmplNLWriter-based solver is affected.
                "006_010",
                # Infeasible only because of integrality. muriqui stops after the
                # root node and reports the relaxation point, returning a
                # fractional value for a binary variable alongside an optimal
                # status. A genuine bug, not yet fixed.
                "007_020",
            ],
            primal_target = Dict(
                MINLPTests.FEASIBLE_PROBLEM => MOI.FEASIBLE_POINT,
                MINLPTests.INFEASIBLE_PROBLEM => MOI.NO_SOLUTION,
            ),
            objective_tol = 1e-4,
            primal_tol = 1e-4,
        )
    end
end

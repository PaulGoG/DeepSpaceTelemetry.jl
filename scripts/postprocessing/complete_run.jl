include(joinpath(@__DIR__, "..", "activate.jl"))
using DeepSpaceTelemetry

# Completes a run whose supervisor died during post-processing: recomputes the
# products from the data on disk and settles RUN_ACTIVE into RUN_COMPLETE, or
# into RUN_ABORTED when the mission itself was cut short. --force skips the
# tests for a living owner and for recent writes under the run directory.

const USAGE = "Usage: julia scripts/postprocessing/complete_run.jl <RUN_ID> [--force]"

positional = filter(a -> !startswith(a, "--"), ARGS)
unknown = filter(a -> startswith(a, "--") && a != "--force", ARGS)
if length(positional) != 1 || !isempty(unknown)
    isempty(unknown) || println(stderr, "Unknown option: ", join(unknown, ", "))
    println(stderr, USAGE)
    exit(1)
end
run_id = only(positional)
run_dir = DeepSpaceTelemetry.Supervisor.complete_run(run_id; force = "--force" in ARGS)
standing = filter(name -> isfile(joinpath(run_dir, name)), ("RUN_COMPLETE", "RUN_ABORTED"))
println(
    isempty(standing) ? "Run not settled, another process holds the directory: " :
    "Run settled: ",
    run_dir,
)

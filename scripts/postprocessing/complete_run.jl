include(joinpath(@__DIR__, "..", "activate.jl"))
using DeepSpaceTelemetry

# Completes a run whose supervisor died during post-processing: recomputes the
# products from the data on disk and settles RUN_ACTIVE into RUN_COMPLETE, or
# into RUN_ABORTED when the mission itself was cut short. --force skips the
# tests for a living owner and for recent writes under the run directory.
# Exit status: 0 when a terminal sentinel stands on return; 2 when the
# directory was left to another process that took it during the settlement;
# 1 for a wrong call, and for a settlement that was refused or failed (a
# directory that is not stranded, a living owner, a recent write, a deadline
# that has not passed), which ends in the error of `complete_run`. The call
# is judged, and the status decided, by `Supervisor.complete_run_command`.

exit(DeepSpaceTelemetry.Supervisor.complete_run_command(ARGS))

"""
    Supervisor

The mission orchestration layer: assembles a validated [`MissionPlan`](@ref)
from the configuration, runs the emitter and the receiver as supervised
tasks on the tick driver (abort / continue / restart policies, the
single-writer `component_events.csv`), keeps the lifecycle sentinels
consistent on every exit path, and drives the failure-isolated
post-processing stages. The headless entry point `scripts/run_full_sim.jl`
is argument parsing plus one call to [`run_mission`](@ref). The figures are
drawn by a figure backend that adds methods to
`TelemetryCore.render_figure_product` ([`figure_backend_loaded`](@ref)):
`DeepSpaceTelemetry` does; the headless package alone writes the tables only.
"""
module Supervisor

using ..TelemetryCore: TelemetryCore
using ..ChannelEffects
using ..VirtualInstrument
using ..Emitter
using ..Receiver
using ..Masks
using ..Metrology
using ..Export
using DataFrames: DataFrame
using Dates: Dates, DateTime, Millisecond, now
using Logging: Logging, current_logger, with_logger
using LoggingExtras: TeeLogger
using SHA: sha256
using TOML: TOML

# Entry points of the driver, versioned with the file contract (Design Principles).
public run_mission, complete_run, figure_backend_loaded

# --- Component logging ---

"""
    CleanFileLogger(path::AbstractString, rotate_bytes::Real)

Component log sink: one `[Level] message` line per record, structured
keyword values on indented lines, exceptions rendered compactly, no
`└ @ Module file:line` suffix, and ANSI escape sequences stripped. Each
record opens the file anew (a few lines per batch), so the file can rotate
to `name#k.log` at `retention.log_rotate_mb` between records. A record
whose rotation or write fails is dropped with a line on `stderr`, since a
throwing logger would terminate the task it logs for. A record with
`maxlog = n` is written at most `n` times per logger, as by `ConsoleLogger`,
and its `maxlog` is not printed.
"""
struct CleanFileLogger <: Logging.AbstractLogger
    path::String
    rotate_bytes::Int
    message_limits::Dict{Any,Int}
    lock::ReentrantLock
end

function CleanFileLogger(path::AbstractString, rotate_bytes::Real)
    return CleanFileLogger(
        String(path),
        Int(rotate_bytes),
        Dict{Any,Int}(),
        ReentrantLock(),
    )
end

Logging.min_enabled_level(::CleanFileLogger) = Logging.Info
Logging.shouldlog(::CleanFileLogger, level, _module, group, id) = true
Logging.catch_exceptions(::CleanFileLogger) = true

"""
    strip_ansi(text::AbstractString) -> String

Removes ANSI escape sequences (colors, cursor motion) from a log message.
"""
strip_ansi(text::AbstractString) = replace(text, r"\e\[[0-9;]*[a-zA-Z]" => "")

"""
    render_log_value(v) -> String

Text of one structured log value for [`CleanFileLogger`](@ref): exceptions
(also the exception of an `(exception, backtrace)` tuple) through
`showerror`, everything else through `string`; a value whose rendering
throws yields a `<unprintable T>` placeholder, so the logger itself never
throws.
"""
function render_log_value(v)
    return try
        if v isa Exception
            sprint(showerror, v)
        elseif v isa Tuple && !isempty(v) && first(v) isa Exception
            sprint(showerror, first(v))
        else
            string(v)
        end
    catch
        "<unprintable $(typeof(v))>"
    end
end

function Logging.handle_message(
    logger::CleanFileLogger,
    level,
    message,
    _module,
    group,
    id,
    file,
    line;
    kwargs...,
)
    maxlog = get(kwargs, :maxlog, nothing)
    if maxlog isa Integer
        remaining = lock(logger.lock) do
            n = get!(logger.message_limits, id, Int(maxlog))
            logger.message_limits[id] = n - 1
            n
        end
        remaining <= 0 && return nothing
    end
    text = message isa AbstractString ? strip_ansi(message) : string(message)
    try
        if isfile(logger.path) && filesize(logger.path) > logger.rotate_bytes
            TelemetryCore.backup_existing(logger.path)
        end
        open(logger.path, "a") do stream
            try
                println(stream, "[", level, "] ", text)
                for (k, v) in kwargs
                    k === :maxlog && continue
                    println(stream, "    ", k, " = ", render_log_value(v))
                end
            catch e
                e isa Union{Base.IOError,SystemError} && rethrow()
                println(stream, "[Warn] <log record could not be formatted>")
            end
        end
    catch e
        # The record is lost, not the component: report on stderr.
        e isa Union{Base.IOError,SystemError} || rethrow()
        println(stderr, "[CleanFileLogger] $(logger.path): ", sprint(showerror, e))
    end
    return nothing
end

# --- Mission plan ---

"""
    with_supervisor_log(f, run_dir::String, rotate_bytes::Int; append::Bool = false)

Runs `f()` with the current logger teed into `<run_dir>/supervisor.log`
([`CleanFileLogger`](@ref), rotated at `rotate_bytes`), so the
`[SUPERVISOR]`, `[POST]`, and `[CONFIG]` records of the mission and its
post-processing are on disk beside the component logs, where the console
output of a detached run is not. The file is truncated at entry unless
`append` is set, in which case the new records follow the existing ones.
"""
function with_supervisor_log(f, run_dir::String, rotate_bytes::Int; append::Bool = false)
    path = joinpath(run_dir, "supervisor.log")
    append || write(path, "")
    return with_logger(f, TeeLogger(current_logger(), CleanFileLogger(path, rotate_bytes)))
end

"""
    MissionPlan

Everything derived from a validated configuration before the mission clock
starts: the run ID, the `[simulation]` scalars, the payload origin
([`Emitter.instrument_epoch`](@ref)), the typed `[telemetry]`,
`[physics]`, `[supervision]`, `[post_processing]`,
`[post_processing.publication]`, `[ground]`, `[dashboard]`, and `[contacts]`
settings, the composite link model, the
loss channel (seeded with `simulation.rng_seed`), the retry limit, and the
retention policy. Built by [`mission_plan`](@ref); nothing on disk depends
on it until [`run_mission`](@ref) creates the run directory.
"""
struct MissionPlan{
    T<:NamedTuple,
    P<:NamedTuple,
    S<:NamedTuple,
    L<:ChannelEffects.LossModel,
    PP<:NamedTuple,
    PB<:NamedTuple,
    G<:NamedTuple,
    D<:NamedTuple,
}
    cfg::Dict{String,Any}
    run_id::String
    speed_up::Float64
    start_sim::DateTime
    mission_wall_seconds::Float64
    mode::String
    mission_days::Float64
    initial_downtime_days::Float64
    payload_origin::DateTime
    telemetry::T
    physics::P
    supervision::S
    link::ChannelEffects.LinkModel
    loss_model::L
    max_retries::Int
    retention::TelemetryCore.RetentionPolicy
    markers::Vector{TelemetryCore.EventMarker}
    generation_gaps::Vector{Tuple{DateTime,DateTime}}
    onboard_capacity_batches::Int
    post_processing::PP
    publication::PB
    ground::G
    dashboard::D
    contacts::TelemetryCore.ContactsSettings
end

"""
    stamp_external_provenance!(cfg, physics, needed_days)

Adds `external_data_path`, `external_data_rows`, `external_data_sha256`,
`declared_sample_rate`, and `external_data_columns` (the names of the
payload columns, `["Amplitude"]` when `physics.external_data_columns` is
empty) to `cfg["provenance"]`, and logs whether the input covers
`needed_days`, the days of payload from the payload origin on: the initial
downtime and the mission. The rows are those under the header as the parser counts
them ([`TelemetryCore.csv_row_count`](@ref)), the rows the reader ingests:
an empty line is none, and a line may end in a carriage return alone. Row
count and SHA-256 are computed before any directory exists: exhaustion is
reported at startup, and the snapshot pins the input by its bytes alone. A
file the parser cannot count is a `[CONFIG]` error that names
`physics.external_data_path`.
"""
function stamp_external_provenance!(
    cfg::AbstractDict,
    physics::NamedTuple,
    needed_days::Float64,
)
    path = physics.external_data_path::String
    resolved = isabspath(path) ? path : joinpath(TelemetryCore.PROJECT_ROOT[], path)
    rows = try
        TelemetryCore.csv_row_count(resolved)
    catch e
        TelemetryCore.file_fault(e) || rethrow()
        TelemetryCore.config_error(
            "[CONFIG] physics.external_data_path cannot be read as a table ($resolved): $(first(split(sprint(showerror, e), '\n')))",
        )
    end
    digest = open(io -> bytes2hex(sha256(io)), resolved)
    covered_days = rows / physics.sample_rate / 86_400.0
    if covered_days + 1e-9 < needed_days
        @warn "[INPUT] External data covers ≈ $(round(covered_days, digits=2)) of the $(round(needed_days, digits=2)) days of payload the run needs (initial downtime and mission) at the declared $(physics.sample_rate) Hz: the stream is padded with zeros from $(round(covered_days, digits=2)) days after the payload origin on."
    else
        @info "[INPUT] External data covers ≈ $(round(covered_days, digits=2)) days of payload at the declared $(physics.sample_rate) Hz (the run needs $(round(needed_days, digits=2)), initial downtime and mission)."
    end
    merge!(
        get!(Dict{String,Any}, cfg, "provenance"),
        Dict{String,Any}(
            "external_data_path" => resolved,
            "external_data_rows" => rows,
            "external_data_sha256" => digest,
            "declared_sample_rate" => physics.sample_rate,
            "external_data_columns" => (
                isempty(physics.external_data_columns) ?
                [TelemetryCore.PAYLOAD_COLUMN_DEFAULT] :
                copy(physics.external_data_columns)
            ),
        ),
    )
    return cfg
end

"""
    embed_schedule_csv!(cfg::AbstractDict) -> AbstractDict

Replaces a `contacts.schedule_csv` of `cfg` by the passes it lists; the
function mutates its argument (`mission_plan` copies the configuration
first). The file is validated first (`TelemetryCore.contacts_settings`: a
`[CONFIG]` error for a file it cannot read). The run's snapshot then holds
the passes it used as `[[contacts.passes]]` (`start` as read,
`duration_hours`, in file order), `schedule_csv` emptied, and under
`[provenance]`, created when absent, the absolute path of the file
(`schedule_csv_path`), its size in bytes (`schedule_csv_bytes`) and its
SHA-256 (`schedule_csv_sha256`); post-processing and readers use the passes
of the run, and the configuration hash identifies the pass list.
`cfg["contacts"]` is replaced by a copy, so a `contacts` table shared with
the caller is not mutated. Without a schedule CSV, `cfg` is returned
unchanged.
"""
function embed_schedule_csv!(cfg::AbstractDict)
    name = get(get(cfg, "contacts", Dict{String,Any}()), "schedule_csv", "")
    (name isa AbstractString && !isempty(name)) || return cfg
    TelemetryCore.contacts_settings(cfg)
    section = get!(cfg, "provenance", Dict{String,Any}())
    prov = section isa Dict{String,Any} ? section : Dict{String,Any}(section)
    cfg["provenance"] = prov
    path = abspath(TelemetryCore.schedule_csv_path(name))
    table = TelemetryCore.read_schedule_csv(path)
    passes = Any[
        Dict{String,Any}(
            "start" => String(r.Start),
            "duration_hours" =>
                Float64(TelemetryCore.schedule_duration(r.DurationHours)),
        ) for r in eachrow(table)
    ]
    cfg["contacts"] = merge(
        Dict{String,Any}(cfg["contacts"]),
        Dict{String,Any}("passes" => passes, "schedule_csv" => ""),
    )
    prov["schedule_csv_path"] = path
    prov["schedule_csv_bytes"] = filesize(path)
    prov["schedule_csv_sha256"] = bytes2hex(sha256(read(path)))
    return cfg
end

"""
    mission_plan(cfg::Dict{String,Any}; run_id = "") -> MissionPlan

Validates `cfg` (safe intervals, then the storage budget), builds the
channel models, and fixes the run ID (generated when empty); the loss
channel, the run's only random stream, is seeded with
`simulation.rng_seed`. Writes nothing to disk and leaves `cfg` unmodified:
the plan carries a shallow copy, which becomes the run's configuration
snapshot and receives in `cfg["provenance"]` the payload origin
(`payload_origin`, the content instant of payload row 1 as an ISO-8601
string) and, when `physics.data_source = "external"`, the external-input
provenance.
"""
function mission_plan(cfg::Dict{String,Any}; run_id::AbstractString = "")
    TelemetryCore.validate_config(cfg)
    TelemetryCore.check_storage_limits(cfg)
    # Shallow copy: the provenance stamp below adds a top-level section and
    # must not surface in the caller's dictionary.
    cfg = Dict{String,Any}(cfg)
    # The wall scalars are NaN in tick mode: unusable rather than silently wrong.
    sim = TelemetryCore.simulation_settings(cfg)
    mode = sim.mode
    speed_up = sim.speed_up
    start_sim = sim.start_sim_time
    wall_seconds = sim.mission_wall_seconds
    mission_days = sim.mission_days
    downtime_days = sim.initial_downtime_days
    seed = sim.rng_seed
    physics = TelemetryCore.physics_settings(cfg)
    payload_origin = Emitter.instrument_epoch(start_sim, downtime_days)
    cfg["provenance"] = Dict{String,Any}("payload_origin" => string(payload_origin))
    embed_schedule_csv!(cfg)
    if physics.data_source == "external"
        stamp_external_provenance!(cfg, physics, mission_days + downtime_days)
    end
    return MissionPlan(
        cfg,
        isempty(run_id) ? TelemetryCore.generate_run_id(cfg) : String(run_id),
        speed_up,
        start_sim,
        wall_seconds,
        mode,
        mission_days,
        downtime_days,
        payload_origin,
        TelemetryCore.telemetry_settings(cfg),
        physics,
        TelemetryCore.supervision_settings(cfg),
        ChannelEffects.build_link_model(cfg),
        ChannelEffects.build_loss_model(cfg, seed),
        ChannelEffects.loss_retry_limit(cfg),
        TelemetryCore.retention_settings(cfg),
        TelemetryCore.event_marker_settings(cfg),
        ChannelEffects.generation_gaps(cfg, start_sim),
        TelemetryCore.onboard_capacity(cfg).batches,
        TelemetryCore.post_processing_settings(cfg),
        TelemetryCore.publication_settings(cfg),
        TelemetryCore.ground_settings(cfg),
        TelemetryCore.dashboard_settings(cfg),
        TelemetryCore.contacts_settings(cfg),
    )
end

# --- Supervision ---

"""
    record_generation_gap!(run_dir, clock, resume; origin, sample_rate,
                           points_per_batch, hole_feed = nothing)

Bounds an emitter outage in `events_tx.csv` (Batch = `STREAM`): `gap_start`
at the content end of the last finalized batch, `gap_end` at `resume`, the
content instant at which the replacement instrument resumes. The content end
is the instant of row `payload_row + points_per_batch` of the highest
`payload_row` stamp, on the payload grid of `origin` and `sample_rate`, or
`origin` when no batch has been finalized. The gap thus covers the rows of
the partial batch the failed emitter held. With a `hole_feed`, the same
interval is appended to the declared-hole feed as a `stream` hole declared
at the current mission time. Called before the replacement emitter is
spawned, while no `events_tx` writer is live.
"""
function record_generation_gap!(
    run_dir::String,
    clock::TelemetryCore.MissionClock,
    resume::DateTime;
    origin::DateTime,
    sample_rate::Float64,
    points_per_batch::Int,
    hole_feed::Union{TelemetryCore.HoleFeed,Nothing} = nothing,
)
    stamped = TelemetryCore.batch_payload_rows(run_dir)
    last_gen =
        isempty(stamped) ? origin :
        TelemetryCore.payload_row_time(
            origin,
            sample_rate,
            maximum(values(stamped)) + points_per_batch,
        )
    TelemetryCore.log_tx_event(run_dir, last_gen, "STREAM", "gap_start")
    TelemetryCore.log_tx_event(run_dir, resume, "STREAM", "gap_end")
    hole_feed === nothing || TelemetryCore.declare_gap_hole!(
        hole_feed,
        TelemetryCore.get_current_sim_time(clock),
        "stream",
        last_gen,
        resume,
    )
    return nothing
end

"""
    log_component_event!(run_dir, clock, component, event)

Appends one row to the single-writer `component_events.csv`
(`SimTime,Component,Event`; events `down`, `restart`, and `stop`) through
[`TelemetryCore.write_table`](@ref), the header with the first row.
Instants are written in the form of [`TelemetryCore.timestamp_text`](@ref).
"""
function log_component_event!(
    run_dir::String,
    clock::TelemetryCore.MissionClock,
    component::Symbol,
    event::String,
)
    path = joinpath(run_dir, "component_events.csv")
    df = DataFrame(
        SimTime = [TelemetryCore.get_current_sim_time(clock)],
        Component = [String(component)],
        Event = [event],
    )
    TelemetryCore.write_table(path, df; append = isfile(path))
    return nothing
end

"""
    apply_failure_policy!(name, task, run_dir, clock, stop_flag, policy, restart_counts, spawners, on_restart) -> Union{Task,Nothing}

The supervisor's response to a component task that ended with an
exception, applied by [`supervise_ticks!`](@ref).
The failure is reported and recorded as `down`; `policy.on_component_failure`
then decides. `"restart"` calls `on_restart(name, attempt)`, relaunches
through `spawners[name]`, and returns the replacement task, up to
`policy.max_restarts` times; an exhausted budget is treated as `"abort"`.
`"continue"` leaves the partner running one-sided. `"abort"` raises
`stop_flag` so the partner stops cooperatively. Returns `nothing` when the
component stays down.
"""
function apply_failure_policy!(
    name::Symbol,
    task::Task,
    run_dir::String,
    clock::TelemetryCore.MissionClock,
    stop_flag::Threads.Atomic{Bool},
    policy::NamedTuple,
    restart_counts::Dict{Symbol,Int},
    spawners,
    on_restart::Function,
)
    stack = current_exceptions(task)
    failure = isempty(stack) ? task.result : (stack[end].exception, stack[end].backtrace)
    @error "[SUPERVISOR] Component $name failed." exception = failure
    log_component_event!(run_dir, clock, name, "down")
    if policy.on_component_failure == "restart" &&
       restart_counts[name] < policy.max_restarts
        restart_counts[name] += 1
        on_restart(name, restart_counts[name])
        replacement = spawners[name](restart_counts[name])
        log_component_event!(run_dir, clock, name, "restart")
        @warn "[SUPERVISOR] Restarted $name (attempt $(restart_counts[name]) of $(policy.max_restarts))."
        return replacement
    elseif policy.on_component_failure == "continue"
        @warn "[SUPERVISOR] Policy continue: $name stays down."
    else
        stop_flag[] = true
        @error "[SUPERVISOR] Policy abort: stopping the partner component."
    end
    return nothing
end

"""
    supervise_ticks!(spawners, run_dir, clock::TelemetryCore.TickClock, stop_flag, policy;
                     on_restart = (name, attempt) -> nothing,
                     heartbeats = Dict{Symbol,String}(),
                     halt_path = joinpath(run_dir, "HALT")) -> Dict{Symbol,Int}

Runs the components until all of them have finished and returns the restart
count per component; drives both modes, the paced wall mode and the
unpaced tick mode, through the pace of `clock`. `spawners[name](attempt)`
returns the component's task, created through
[`TelemetryCore.tick_spawn`](@ref) (attempt 0 is the primary launch,
attempt ≥ 1 a supervised restart). The tasks are driven by
[`TelemetryCore.run_ticks!`](@ref) on the calling thread; a task that ends
with an exception meets `policy.on_component_failure` through
[`apply_failure_policy!`](@ref), a restart calling
`on_restart(name, attempt)` first, up to `policy.max_restarts` times. A
task that never parks holds the clock. The driver touches the files of
`heartbeats` while it releases wakeups and removes them when it ends, by
return or by exception. A paced driver stops sleeping once `stop_flag` is
raised or `halt_path` exists. Lifecycle transitions are appended to
`component_events.csv`; when
the clock stops before its horizon (the `HALT` sentinel, the stop flag of
the abort policy), one `stop` row per component that was not down is appended
at the clock's final instant. Failures, policy decisions, and restarts are
logged as `[SUPERVISOR]` records through the logger of the calling task
(the global logger under [`run_mission`](@ref); the component tasks log to
their own files).
"""
function supervise_ticks!(
    spawners::Dict{Symbol,<:Function},
    run_dir::String,
    clock::TelemetryCore.TickClock,
    stop_flag::Threads.Atomic{Bool},
    policy::NamedTuple;
    on_restart::Function = (name, attempt) -> nothing,
    heartbeats::AbstractDict{Symbol,String} = Dict{Symbol,String}(),
    halt_path::AbstractString = joinpath(run_dir, "HALT"),
)
    tasks = Dict{Symbol,Task}(name => spawn(0) for (name, spawn) in spawners)
    restart_counts = Dict{Symbol,Int}(name => 0 for name in keys(spawners))
    stayed_down = Set{Symbol}()
    TelemetryCore.run_ticks!(
        clock,
        tasks;
        on_task_failed = (name, task) -> begin
            result = apply_failure_policy!(
                name,
                task,
                run_dir,
                clock,
                stop_flag,
                policy,
                restart_counts,
                spawners,
                on_restart,
            )
            result === nothing && push!(stayed_down, name)
            result
        end,
        heartbeats = heartbeats,
        should_stop = () -> stop_flag[] || isfile(halt_path),
    )
    # A clock stopped before its horizon: a stop row per component not down.
    if !TelemetryCore.horizon_reached(clock)
        for name in sort!(collect(keys(spawners)))
            name in stayed_down || log_component_event!(run_dir, clock, name, "stop")
        end
    end
    return restart_counts
end

"""
    build_instrument(physics::NamedTuple, origin::DateTime, markers) -> VirtualInstrument.InstrumentState

The payload instrument of `[physics]` with payload origin `origin`, the
start of the initial blind spot ([`Emitter.instrument_epoch`](@ref)), where
the pre-population begins.
"""
function build_instrument(
    physics::NamedTuple,
    origin::DateTime,
    markers::Vector{TelemetryCore.EventMarker},
)
    return VirtualInstrument.InstrumentState(
        origin,
        physics.sample_rate,
        physics.segment_duration_sec,
        physics.data_source,
        physics.external_data_path;
        markers = markers,
        columns = physics.external_data_columns,
    )
end

"""
    component_spawners(plan, run_dir, clock, stop_flag, instrument,
                       pending_segments, emitter_logger, receiver_logger,
                       orig_stdout; spawn, hole_feed = nothing)
        -> Dict{Symbol,Function}

The emitter and receiver launchers consumed by [`supervise_ticks!`](@ref).
`spawn(name, f)` turns a component body into its task on the mission's tick
clock ([`TelemetryCore.tick_spawn`](@ref)). Attempt 0 continues the pre-populated
instrument and partial batch. A restarted emitter (attempt ≥ 1) starts
without a partial batch, on the instrument [`VirtualInstrument.resumed`](@ref)
from its predecessor at the current mission time; the generation gap this
leaves is bounded in `events_tx.csv` by [`record_generation_gap!`](@ref) at
the resumption instant, before the replacement task starts. `hole_feed` is
the run's declared-hole feed ([`TelemetryCore.HoleFeed`](@ref)), shared by
the emitter, the receiver, and the outage record; `nothing` writes no feed.
Both components share one on-board count, seeded from `onboard/` here and
rebuilt from its census by every emitter, restarted or not.
"""
function component_spawners(
    plan::MissionPlan,
    run_dir::String,
    clock::TelemetryCore.MissionClock,
    stop_flag::Threads.Atomic{Bool},
    instrument::VirtualInstrument.InstrumentState,
    pending_segments::Vector{TelemetryCore.DataSegment},
    emitter_logger::CleanFileLogger,
    receiver_logger::CleanFileLogger,
    orig_stdout::IO;
    spawn::Function,
    hole_feed::Union{TelemetryCore.HoleFeed,Nothing} = nothing,
)
    physics = plan.physics
    telemetry = plan.telemetry
    dashboard = plan.dashboard
    # The emitter keeps it; the receiver reads it for the metrics. Seeded
    # from the pre-populated buffer, in case no emitter reaches its census.
    onboard_path = joinpath(run_dir, "onboard")
    onboard_count = Threads.Atomic{Int}(
        count(
            f -> TelemetryCore.is_batch_name(f) && isdir(joinpath(onboard_path, f)),
            readdir(onboard_path),
        ),
    )
    run_emitter_logged(vi, pending) = with_logger(emitter_logger) do
        Emitter.run_emitter(
            clock,
            plan.link,
            run_dir,
            vi;
            batch_size = physics.batch_size,
            pending_segments = pending,
            markers = plan.markers,
            generation_gaps = plan.generation_gaps,
            onboard_capacity_batches = plan.onboard_capacity_batches,
            max_inflight_batches = telemetry.max_inflight_batches,
            stop = stop_flag,
            hole_feed = hole_feed,
            onboard_count = onboard_count,
        )
    end
    run_receiver_logged(attempt::Int) = with_logger(receiver_logger) do
        Receiver.run_receiver(
            clock,
            plan.link,
            run_dir;
            orig_stdout = orig_stdout,
            status_panel = dashboard.receiver_status_panel,
            batch_transfer_sec = telemetry.nominal_batch_transfer_sec,
            loss_model = plan.loss_model,
            max_retries = plan.max_retries,
            retention = plan.retention,
            min_link_factor = telemetry.min_link_factor,
            round_trip_light_time_sec = telemetry.round_trip_light_time_sec,
            stop = stop_flag,
            hole_feed = hole_feed,
            onboard_count = onboard_count,
        )
    end
    latest = Ref(instrument)
    function spawn_emitter(attempt::Int)
        attempt == 0 &&
            return spawn(:emitter, () -> run_emitter_logged(instrument, pending_segments))
        latest[] =
            VirtualInstrument.resumed(latest[], TelemetryCore.get_current_sim_time(clock))
        record_generation_gap!(
            run_dir,
            clock,
            latest[].last_t;
            origin = plan.payload_origin,
            sample_rate = physics.sample_rate,
            points_per_batch = TelemetryCore.points_per_batch(physics),
            hole_feed = hole_feed,
        )
        return spawn(
            :emitter,
            () -> run_emitter_logged(latest[], TelemetryCore.DataSegment[]),
        )
    end
    return Dict{Symbol,Function}(
        :emitter => spawn_emitter,
        :receiver => attempt -> spawn(:receiver, () -> run_receiver_logged(attempt)),
    )
end

# --- Post-processing ---

"""
    figure_backend_loaded() -> Bool

Whether a figure backend is loaded: a package that draws the mission summary
through a method of `TelemetryCore.render_figure_product` for
`Val(:mission_summary)`, as `DeepSpaceTelemetry` does. Without one,
[`post_process!`](@ref) writes the tables and skips the figures.
"""
figure_backend_loaded() = hasmethod(
    TelemetryCore.render_figure_product,
    Tuple{Val{:mission_summary},String,NamedTuple,NamedTuple},
)

"""
    TIMELINE_PRODUCTS

Flags of the figure products drawn from the mask timeline; [`post_process!`](@ref)
renders them after it and the other products before it.
"""
const TIMELINE_PRODUCTS = (:state_raster,)

"""
    render_products!(plan, run_dir::String, orig_stdout::IO, selected)

Renders the flagged figure products of [`TelemetryCore.FIGURE_PRODUCTS`](@ref)
for which `selected(product)` holds, in table order, each failure-isolated.
A stage of [`post_process!`](@ref).
"""
function render_products!(plan, run_dir::String, orig_stdout::IO, selected)
    post_processing = plan.post_processing
    for product in TelemetryCore.FIGURE_PRODUCTS
        selected(product) || continue
        getproperty(post_processing.figures, product.flag) || continue
        println(orig_stdout, "\n", product.announcement)
        try
            TelemetryCore.render_figure_product(
                Val(product.flag),
                run_dir,
                post_processing,
                plan.ground,
            )
        catch e
            @error "[POST] $(product.title) failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    return nothing
end

"""
    post_process!(plan, run_dir; orig_stdout = stdout, figures = true)

The derived products after both components have finished. Each stage is
failure-isolated: the simulation data is already on disk, so an error is
reported but does not abort the remaining stages, and every product can be
regenerated by calling this function or its stage again. In order:

 1. the gap table ([`Masks.gap_table`](@ref), derived once and written by
    [`Masks.write_gap_table`](@ref)), the declared-hole feed `holes.csv`
    settled from it ([`Masks.settle_hole_feed!`](@ref)), and a warning for
    any feed row the table does not derive ([`Masks.hole_feed_excess`](@ref));
 2. the label-span table ([`Masks.write_label_spans`](@ref)), only when
    absent (it is written at mission start);
 3. the metrology tables ([`Metrology.write_metrology_tables`](@ref)),
    whatever the figure flags;
 4. the flagged figure products of [`TelemetryCore.FIGURE_PRODUCTS`](@ref)
    that do not read the mask timeline (alert latency and delivery delay);
 5. the 2D batch-state timeline (`post_processing.generate_mask_timeline`)
    and the flagged products drawn from it ([`TIMELINE_PRODUCTS`](@ref), the
    batch-state raster);
 6. the mission summary and session figures (the figure backend's method
    for `Val(:mission_summary)`);
 7. the HDF5 product export (`hdf5_export`) and the publication figure
    export (`[post_processing.publication]`);
 8. the run descriptor ([`TelemetryCore.write_run_descriptor`](@ref)), last
    because its hashes cover the products above.

The figure stages (4, the products of 5, and 6) and the publication export
run only when `figures` is set; the tables, the mask timeline, the HDF5
export, and the descriptor do not depend on it. The cheap tables come
first, so a failure of the mask replay or of a figure stage leaves them
written.

`plan` is a [`MissionPlan`](@ref) or any object with the properties read
here: `post_processing`, `ground`, `publication`, `physics`, `mission_days`,
and `initial_downtime_days`, such as the result of
[`post_processing_plan`](@ref).
"""
function post_process!(
    plan,
    run_dir::String;
    orig_stdout::IO = stdout,
    figures::Bool = true,
)
    post_processing = plan.post_processing
    if figures && !figure_backend_loaded()
        @warn "[POST] No figure backend is loaded (DeepSpaceTelemetry draws the figures): the tables are written, the figures skipped."
        figures = false
    end
    # The gap table is data only and comes first, with the metrology tables.
    println(orig_stdout, "\nWriting the gap table")
    gaps = try
        Masks.gap_table(run_dir)
    catch e
        @error "[POST] Gap table failed — run data is intact." exception =
            (e, catch_backtrace())
        nothing
    end
    if gaps !== nothing
        try
            Masks.write_gap_table(run_dir; table = gaps)
        catch e
            @error "[POST] Gap table failed — run data is intact." exception =
                (e, catch_backtrace())
        end
        try
            Masks.settle_hole_feed!(run_dir; table = gaps)
            excess = Masks.hole_feed_excess(run_dir; table = gaps)
            isempty(excess) || @warn(
                "[POST] Hole feed disagrees with the gap table: $(size(excess, 1)) rows of holes.csv the table does not derive; the table is the reference.",
                rows = join(
                    (
                        "$(r.Cause) $(coalesce(r.Batch, "")) $(r.RowFirst):$(r.RowLast)"
                        for r in Iterators.take(eachrow(excess), 5)
                    ),
                    "; ",
                ),
            )
        catch e
            @error "[POST] Hole feed settlement failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    if !isfile(joinpath(run_dir, "label_spans.csv"))
        println(orig_stdout, "\nWriting the label spans")
        try
            Masks.write_label_spans(run_dir)
        catch e
            @error "[POST] Label spans failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    println(orig_stdout, "\nWriting the metrology tables")
    try
        Metrology.write_metrology_tables(
            run_dir;
            lookback_hours = post_processing.alert_lookback_hours,
        )
    catch e
        @error "[POST] Metrology tables failed — run data is intact." exception =
            (e, catch_backtrace())
    end
    if figures
        render_products!(plan, run_dir, orig_stdout, p -> !(p.flag in TIMELINE_PRODUCTS))
    end
    if post_processing.generate_mask_timeline
        println(orig_stdout, "\nGenerating the post-processing telemetry masks")
        try
            Masks.generate_telemetry_masks(run_dir)
        catch e
            @error "[POST] Mask-matrix generation failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    if figures
        render_products!(plan, run_dir, orig_stdout, p -> p.flag in TIMELINE_PRODUCTS)
        println(orig_stdout, "\nRendering the mission and session figures")
        try
            TelemetryCore.render_figure_product(
                Val(:mission_summary),
                run_dir,
                post_processing,
                plan.ground,
            )
        catch e
            @error "[POST] Mission figure rendering failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    if post_processing.hdf5_export
        println(orig_stdout, "\nExporting the run products to HDF5")
        try
            Export.export_hdf5(run_dir)
        catch e
            @error "[POST] HDF5 export failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    publication = plan.publication
    if figures && publication.enabled
        println(orig_stdout, "\nExporting the publication figures")
        try
            TelemetryCore.render_figure_product(
                Val(:publication),
                run_dir,
                post_processing,
                plan.ground;
                format = publication.format,
                column_width_mm = publication.column_width_mm,
                export_dir = publication.export_dir,
            )
        catch e
            @error "[POST] Publication export failed — run data is intact." exception =
                (e, catch_backtrace())
        end
    end
    # The descriptor comes last: its hashes cover the products above.
    println(orig_stdout, "\nWriting the run descriptor")
    try
        TelemetryCore.write_run_descriptor(run_dir)
    catch e
        @error "[POST] Run descriptor failed — run data is intact." exception =
            (e, catch_backtrace())
    end
    return nothing
end

"""
    post_processing_plan(cfg::AbstractDict) -> NamedTuple

What [`post_process!`](@ref) reads, taken from a configuration or a run
snapshot without building the mission models: `post_processing`, `ground`,
`publication`, `physics`, and the `[simulation]` scalars `mode`,
`mission_days` (the span in either mode), and `initial_downtime_days`. The
`retention` policy rides along for the log rotation size of
[`complete_run`](@ref).
"""
function post_processing_plan(cfg::AbstractDict)
    sim = TelemetryCore.simulation_settings(cfg)
    return (
        post_processing = TelemetryCore.post_processing_settings(cfg),
        ground = TelemetryCore.ground_settings(cfg),
        publication = TelemetryCore.publication_settings(cfg),
        physics = TelemetryCore.physics_settings(cfg),
        mode = sim.mode,
        mission_days = sim.mission_days,
        initial_downtime_days = sim.initial_downtime_days,
        retention = TelemetryCore.retention_settings(cfg),
    )
end

"""
    STRANDED_IDLE_SEC

Seconds without a write anywhere under the run directory
([`newest_write`](@ref)) after which [`complete_run`](@ref) takes a stranded
run for abandoned; the default of its `idle_sec`. A living owner on this
host refuses the settlement whatever the idle time.
"""
const STRANDED_IDLE_SEC = 60.0

"""
    CLOCK_GRANULARITY_SEC

Seconds by which a write may be dated ahead of the clock of the calling
process before [`complete_run`](@ref) takes the two clocks to differ. File
times and `time()` are not read from one source: a file written a moment ago
can be dated a fraction of a second ahead of the process's reading of the
clock, as observed on Windows. A write dated ahead by no more than this
counts as written at this moment.
"""
const CLOCK_GRANULARITY_SEC = 1.0

"""
    HEARTBEAT_FILES

Names of the liveness files of the mission driver in a run directory, the
emitter's first. [`TelemetryCore.run_ticks!`](@ref) removes them when it
ends, by return or by exception, so one that is left in a directory without
a process belongs to a driver that was killed inside the mission phase,
unless its removal failed: the driver then reports the file in the log, and
a supervisor that had ended its mission phase says so in
`RUN_POSTPROCESSING` ([`complete_run`](@ref)).
"""
const HEARTBEAT_FILES = ("emitter_alive", "receiver_alive")

"""
    owner_record() -> String

The content of `RUN_ACTIVE`: the host name and the ID of the process that
holds the run directory, as the two TOML keys `host` and `pid`.
[`run_mission`](@ref) writes it when it creates the sentinel and
[`complete_run`](@ref) when it takes a stranded directory;
[`run_owner`](@ref) reads it. The supervisor writes the same record into
`RUN_POSTPROCESSING` when its mission phase has ended
([`execute_mission!`](@ref)).
"""
owner_record() = sprint(
    io -> TOML.print(io, Dict{String,Any}("host" => gethostname(), "pid" => getpid())),
)

# The owner a record text names, as (; host, pid), or `nothing` for a text
# that is not of the form owner_record writes: `host` a string, `pid` a
# positive integer that an `Int` holds, a Boolean not being one. The TOML
# parser returns a longer integer as an Int128 or a BigInt, and a
# hexadecimal one as a UInt64.
function parsed_owner(text::AbstractString)
    record = TOML.tryparse(text)
    record isa AbstractDict || return nothing
    host = get(record, "host", nothing)
    pid = get(record, "pid", nothing)
    (
        host isa AbstractString &&
        pid isa Integer &&
        !(pid isa Bool) &&
        0 < pid <= typemax(Int)
    ) || return nothing
    return (; host = String(host), pid = Int(pid))
end

# The owner of `record`, and an ArgumentError for a text that names none: a
# record handed over by a caller is checked before anything is written.
function checked_owner(record::AbstractString)
    owner = parsed_owner(record)
    owner === nothing && throw(
        ArgumentError(
            "[RUN] Not an owner record (host, pid), as owner_record writes it: $(repr(first(record, 80))).",
        ),
    )
    return owner
end

"""
    run_owner(run_dir::String) -> Union{Nothing,NamedTuple}

The owner recorded in `<run_dir>/RUN_ACTIVE` as `(; host, pid)`
([`owner_record`](@ref)). `nothing` when the sentinel is absent, cannot be
read, is empty or is not of that form (`host` a string, `pid` a positive
integer that an `Int` holds, a Boolean not being one): a run of a release
before 3.6.0, or a sentinel placed by hand.
"""
function run_owner(run_dir::String)
    path = joinpath(run_dir, "RUN_ACTIVE")
    isfile(path) || return nothing
    # A sentinel removed since the test above, or one this process may not
    # read, names no owner.
    text = try
        read(path, String)
    catch e
        e isa SystemError || rethrow()
        return nothing
    end
    return parsed_owner(text)
end

"""
    process_alive(pid::Integer) -> Bool

Whether a process with the ID `pid` exists among the processes this caller
sees: on its host and, in a container, in its process namespace. Signal 0
of `uv_kill` tests the ID and sends nothing; a process of another user
counts as alive. A process that has ended and that its parent has not yet
reaped counts as alive too.
"""
process_alive(pid::Integer) =
    0 < pid <= typemax(Cint) && ccall(:uv_kill, Cint, (Cint, Cint), pid, 0) != Base.UV_ESRCH

"""
    newest_write(run_dir::String) -> Float64

The modification time [s since the Unix epoch] of the most recently written
file anywhere under `run_dir`; `0.0` for a tree without files. The
components write below the run directory (`onboard/`, `link/`, `ground/`,
`lost/`), the post-processing into `masks/` and `plots/`, so the whole tree
is read. A subdirectory that is a symbolic link is followed, so that
figures written through a linked `plots/` count as writes of the run; a
link that leads out of the tree is followed like any other. Every
directory is read once, at its resolved path, so a link that leads back
into the tree adds nothing to the walk. A directory that disappears during
the walk is skipped, and a link that resolves to nothing (to itself, to a
missing target) holds no write; a directory that cannot be read ends the
walk with the error of the system (`Base.IOError`), so that an unreadable
tree is not taken for a silent one.
"""
function newest_write(run_dir::String)
    newest = 0.0
    visited = Set{String}()
    pending = String[run_dir]
    while !isempty(pending)
        dir = pop!(pending)
        entries = try
            resolved = realpath(dir)
            resolved in visited && continue
            push!(visited, resolved)
            readdir(resolved; join = true)
        catch e
            # A directory that vanished during the walk is skipped. Any other
            # error ends the walk: a part of the tree that cannot be read is
            # not silent.
            (e isa Base.IOError && e.code == Base.UV_ENOENT) || rethrow()
            continue
        end
        for entry in entries
            status = try
                stat(entry)
            catch e
                # A link that resolves to nothing holds no write.
                (e isa Base.IOError && e.code == Base.UV_ELOOP) || rethrow()
                continue
            end
            if isdir(status)
                push!(pending, entry)
            else
                newest = max(newest, mtime(status))
            end
        end
    end
    return newest
end

"""
    remove_heartbeats(run_dir::String)

Removes the heartbeat files ([`HEARTBEAT_FILES`](@ref)) of `run_dir`. One
that cannot be removed is reported with a warning and left.
"""
function remove_heartbeats(run_dir::String)
    for name in HEARTBEAT_FILES
        try
            rm(joinpath(run_dir, name); force = true)
        catch e
            e isa Base.IOError || rethrow()
            @warn "[RUN] The heartbeat file $name could not be removed." exception = e
        end
    end
    return nothing
end

# Whether RUN_ACTIVE of `run_dir` names a process other than the one that
# wrote `record` (owner_record), by default this process under the name its
# host has now. A process passes the record it wrote, so that a host renamed
# since then does not make it a stranger to its own directory. An absent,
# empty or unreadable sentinel names none. A `record` that names no owner is
# an ArgumentError.
function held_by_another(run_dir::String, record::AbstractString = owner_record())
    mine = checked_owner(record)
    owner = run_owner(run_dir)
    return owner !== nothing && owner != mine
end

"""
    reclaim_run!(run_dir::String, record::AbstractString = owner_record())

The sentinels of a run directory when the mission phase of its supervisor
ends. `record` is the owner record the supervisor wrote into `RUN_ACTIVE`
when it took the directory ([`owner_record`](@ref)); it goes into
`RUN_POSTPROCESSING`, the statement, by the process that ran it, that the
driver returned. A terminal sentinel found there was placed by a settlement
that took the run for dead ([`complete_run`](@ref) with `force`, or from
where this process is not seen). Under `RUN_ABORTED` the post-processing
would end the run at the last instant of its record (`Metrology.run_end`),
so the sentinel is withdrawn, `RUN_ACTIVE` is written again under the
supervisor's record, and a warning names the event in the supervisor log;
the tables of the settlement are kept as `#1` copies. Where no terminal
sentinel stands but `RUN_ACTIVE` names another process, a settlement holds
the directory: `RUN_ACTIVE` is written again, with a warning, and the
settlement leaves the directory when it ends ([`finish_settlement!`](@ref)).
The rows a settlement added to the hole feed remain in either case. A
`record` that names no owner is an `ArgumentError`, before anything is
written.
"""
function reclaim_run!(run_dir::String, record::AbstractString = owner_record())
    checked_owner(record)
    sentinel(name) = joinpath(run_dir, name)
    write(sentinel("RUN_POSTPROCESSING"), record)
    settled = filter(name -> isfile(sentinel(name)), ["RUN_ABORTED", "RUN_COMPLETE"])
    held = held_by_another(run_dir, record)
    (isempty(settled) && !held) && return nothing
    if isempty(settled)
        @warn "[RUN] A settlement holds this directory while its run is alive (complete_run with force, or from where this process is not seen): RUN_ACTIVE named another process. It is written again under the supervisor, and the run is post-processed as the supervisor ended it. The rows the settlement adds to the hole feed remain." owner =
            run_owner(run_dir)
    else
        @warn "[RUN] A settlement took this directory while its run was alive (complete_run with force, or from where this process is not seen). Its terminal sentinel is withdrawn and the run is post-processed as the supervisor ended it. The rows the settlement added to the hole feed remain, and its tables are kept as #1 copies." withdrawn =
            join(settled, ", ")
    end
    write(sentinel("RUN_ACTIVE"), record)
    foreach(name -> rm(sentinel(name); force = true), settled)
    return nothing
end

"""
    finish_supervised!(run_dir::String, completed::Bool)

The sentinels a supervisor leaves when its lifecycle ends: `RUN_COMPLETE`,
or `RUN_ABORTED` when `completed` is false, written first so that a
consumer always finds a terminal sentinel; then the other terminal sentinel,
`RUN_ACTIVE`, `RUN_POSTPROCESSING` and the heartbeat files removed. The
verdict of the process that ran the mission stands alone, also when a
settlement by another process wrote the other sentinel meanwhile.
"""
function finish_supervised!(run_dir::String, completed::Bool)
    sentinel(name) = joinpath(run_dir, name)
    touch(sentinel(completed ? "RUN_COMPLETE" : "RUN_ABORTED"))
    rm(sentinel(completed ? "RUN_ABORTED" : "RUN_COMPLETE"), force = true)
    rm(sentinel("RUN_ACTIVE"), force = true)
    rm(sentinel("RUN_POSTPROCESSING"), force = true)
    remove_heartbeats(run_dir)
    return nothing
end

"""
    finish_settlement!(run_dir::String, ended::Bool, record::AbstractString = owner_record()) -> Symbol

The sentinels [`complete_run`](@ref) leaves: `RUN_COMPLETE` when the
mission phase had `ended`, `RUN_ABORTED` otherwise, written first; then
`RUN_ACTIVE`, `RUN_POSTPROCESSING` and the heartbeat files removed. Returns
`:settled`. A settlement never removes the other terminal sentinel: when
that one stands, it appeared while the directory was settled, as the
supervisor of a live run leaves it, and a settlement of a live run is
possible (a forced one, or one of a run that was silent for the idle time
and whose owner the caller cannot see: another host, another process
namespace, a sentinel of an earlier release); the settlement cannot tell who
left it, withdraws its own and returns `:withdrawn`. With [`finish_supervised!`](@ref) this
leaves the supervisor's sentinel alone in whatever order the two finalizers
interleave. A settlement acts only while `RUN_ACTIVE` does not name a
process other than the one that wrote `record`, the owner record the
settlement wrote when it took the directory: where a supervisor that reached
the end of its mission phase ([`reclaim_run!`](@ref)), or a second
settlement, has written its own record meanwhile, the directory is left to
that process as it stands, with a warning, and `:left` is returned. A
`record` that names no owner is an `ArgumentError`, before anything is
written.
"""
function finish_settlement!(
    run_dir::String,
    ended::Bool,
    record::AbstractString = owner_record(),
)
    sentinel(name) = joinpath(run_dir, name)
    if held_by_another(run_dir, record)
        @warn "[RUN] Another process took the directory during the settlement: it is left to that process, without a sentinel of the settlement." owner =
            run_owner(run_dir)
        return :left
    end
    mine, other = ended ? ("RUN_COMPLETE", "RUN_ABORTED") : ("RUN_ABORTED", "RUN_COMPLETE")
    touch(sentinel(mine))
    withdrawn = isfile(sentinel(other))
    withdrawn && rm(sentinel(mine), force = true)
    rm(sentinel("RUN_ACTIVE"), force = true)
    rm(sentinel("RUN_POSTPROCESSING"), force = true)
    remove_heartbeats(run_dir)
    return withdrawn ? :withdrawn : :settled
end

"""
Share of the span of a mission, in simulated time or, for an anchor without
horizon, in wall time, that the last row of the metrics profile may lie
before the end for [`mission_ended`](@ref) to hold.
"""
const MISSION_END_TOLERANCE = 0.01

"""
Least tolerance of [`mission_ended`](@ref) [ms].
"""
const MISSION_END_TOLERANCE_FLOOR_MS = 1000

"""
    mission_ended(run_dir::String, anchor) -> Bool

Whether the record of a run reaches the end of its mission, `anchor` being
the result of `TelemetryCore.load_clock_anchor`, or `nothing`. The last
complete row of `mission_profile.csv` (a line without its newline is not
read) must lie within one second, or one percent of the
respective span if that is longer, of the end: its `SimTime` against the
horizon, or, for an anchor without one (wall runs before 2.8.0), its
`WallTime` against `deadline_wall`. `false` without an anchor or a profile,
and for an anchor with neither a horizon nor a wall deadline. A profile
that stops earlier belongs to a process that died during the mission.
[`complete_run`](@ref) asks only for a directory without a heartbeat file:
within the tolerance the profile cannot tell a mission that ended from a
process killed shortly before the horizon.
"""
function mission_ended(run_dir::String, anchor)
    anchor === nothing && return false
    path = joinpath(run_dir, "mission_profile.csv")
    isfile(path) || return false
    # Up to the last newline: a line being written when the process died is
    # no row of the record.
    text = read(path, String)
    stop = findlast('\n', text)
    stop === nothing && return false
    lines = filter(l -> !isempty(strip(l)), split(SubString(text, 1, stop), '\n'))
    length(lines) >= 2 || return false
    header = strip.(split(lines[1], ','))
    fields = split(lines[end], ',')
    # Instant of the named column in the last row, `nothing` when unreadable.
    function last_instant(name::String)
        column = findfirst(==(name), header)
        column === nothing && return nothing
        length(fields) >= column || return nothing
        return try
            DateTime(strip(fields[column]))
        catch
            nothing
        end
    end
    if anchor.horizon !== nothing
        horizon = anchor.horizon
        last_sim = last_instant("SimTime")
        last_sim === nothing && return false
        span_ms = (horizon - anchor.start_sim_time).value
        tolerance = Millisecond(
            max(
                MISSION_END_TOLERANCE_FLOOR_MS,
                round(Int, MISSION_END_TOLERANCE * span_ms),
            ),
        )
        return last_sim >= horizon - tolerance
    end
    deadline_wall = anchor.deadline_wall
    deadline_wall === nothing && return false
    last_wall = last_instant("WallTime")
    last_wall === nothing && return false
    span_ms = (deadline_wall - anchor.wall_epoch).value
    tolerance = Millisecond(
        max(MISSION_END_TOLERANCE_FLOOR_MS, round(Int, MISSION_END_TOLERANCE * span_ms)),
    )
    return last_wall >= deadline_wall - tolerance
end

"""
    complete_run(run_id::AbstractString; force = false,
                 idle_sec = STRANDED_IDLE_SEC, orig_stdout = stdout,
                 data_root = TelemetryCore.DATA_ROOT[]) -> String

Completes a stranded run: a run directory that holds `RUN_ACTIVE` and neither
`RUN_COMPLETE` nor `RUN_ABORTED` because its supervisor process was killed.
The run ID is resolved under `data_root`. The post-processing is run again
from the data on disk ([`post_process!`](@ref), with the settings of the
run's own snapshot) and the sentinels are settled: `RUN_COMPLETE` when the
mission phase had ended, `RUN_ABORTED` when the process died before the end
of its mission and the record is truncated.

A heartbeat file left in the directory ([`HEARTBEAT_FILES`](@ref)) decides
first. The driver removes both files when it ends, so one that remains
belongs to a process killed inside the mission phase: the run is settled as
`RUN_ABORTED` whatever its profile holds, and a `RUN_POSTPROCESSING` beside
the heartbeat, which only an earlier settlement can have left, is removed. A
`RUN_POSTPROCESSING` with content is another matter: since 3.6.0 the
supervisor writes its record into the marker when its driver has returned,
so a heartbeat file beside such a marker is one that could not be removed,
and the mission phase had ended. Without a heartbeat file the mission phase
counts as ended when `RUN_POSTPROCESSING` is present or, failing that, when
[`mission_ended`](@ref) holds for `clock_anchor.toml`: the metrics profile
reaches the horizon (or, for a wall anchor written before 2.8.0, the wall
deadline) within its tolerance. The profile rule serves a process killed
between the end of the mission phase and its marker, and the tick runs made
before 2.8.0, which wrote no heartbeats. An ended mission phase is marked
with `RUN_POSTPROCESSING` during the post-processing, as
[`run_mission`](@ref) does; an interrupted one is post-processed without it,
so that the metrology ends it at the last instant of its record
(`Metrology.run_end`). The heartbeat files leave the directory with
`RUN_ACTIVE`.

Refuses, with an `ArgumentError`, a directory that is not stranded, a paced
run whose nominal wall deadline (`deadline_wall`) has not passed, and,
unless `force` is set, a directory that a living process holds or may hold.
Two tests stand side by side. `RUN_ACTIVE` names the process that holds the
directory ([`owner_record`](@ref)): a directory whose owner is a process
alive on this host is live, however long it has been silent. And the time
of the last write anywhere under the directory is read
([`newest_write`](@ref)): within `idle_sec` seconds, by default
[`STRANDED_IDLE_SEC`](@ref), a supervisor may still be at work. The second
test applies also where the recorded owner is gone, because a process ID is
evidence only among the processes the caller sees: a supervisor in another
container of the same host name looks gone. Each test has its limit. The
first compares the recorded host name with the present one, so a host renamed
since the run began leaves its supervisor to the second. The second compares
the times of the files with the clock of the caller: a write dated more than
[`CLOCK_GRANULARITY_SEC`](@ref) ahead of that clock refuses the settlement,
and on a data root shared by machines whose clocks differ by `idle_sec` or
more it does not guard. `force` skips both
tests and is the caller's statement that no process owns the directory. A
settlement of a run that is alive adds its rows to the hole feed of that run
and closes its directory, as `RUN_ABORTED` when the run is in its mission
phase. The supervisor of that run withdraws the sentinel when its mission
phase ends, post-processes the run as it ended it and names the settlement in
its log ([`reclaim_run!`](@ref)); the rows in the hole feed stay, and a
consumer that acted on the `RUN_ABORTED` while it stood has read a record cut
short, so a run that was settled while alive is repeated where a consumer
follows it. This hand-over is made of file operations without a lock: it
limits the damage of a settlement forced on a run that is alive and does not
exclude it. Each side reads the sentinels and then acts on what it read.
Before it takes the directory a settlement reads them a second time, and
refuses a directory that is no longer stranded, or in which the record of
the supervisor appeared in `RUN_POSTPROCESSING` since it was found stranded.
Where the taking of a settlement, or its end ([`finish_settlement!`](@ref)),
falls within the same milliseconds as the end of the mission phase or as the
end of the supervisor's post-processing, the settlement can still write its
record, remove the marker of the supervisor or place its sentinel, and the
tables left are then those of an interrupted run, written by the supervisor
or by the settlement, under `RUN_COMPLETE`. A settlement begun while the
supervisor post-processes is not handed back: both write the products of the
run as it ended, and `RUN_COMPLETE` can stand while either still writes. A
settlement still at work when the supervisor has written its tables writes
its own over them: the hand-over returns the sentinels, not what was
written. An owner record names a host and a process ID: a settlement made in
the process of the supervisor itself, or by a process of another container
that shares the host name and the process ID, carries an equal record and is
not told apart. A settlement made by release 3.6.0 or earlier does not look
at the owner when it ends. What the supervisor does not write itself, the
figures of a run started without them, stays that of the settlement. The
snapshot of the run is read before anything is judged or written, and the
end of the mission phase is judged before anything is written, so a
directory whose snapshot cannot be read, or whose profile cannot be read
where the judgment turns on it (no heartbeat file, no `RUN_POSTPROCESSING`),
stays as it was found. The settlement then holds the
directory under its own owner record and leaves its sentinels through
[`finish_settlement!`](@ref). Should it fail in between, in a directory
that cannot be written, that record remains in `RUN_ACTIVE`: the same
process then settles the directory with `force`, another one once this
process has ended. Two settlements started within the time the guards take
are not kept apart: both post-process, and the one whose record stands in
`RUN_ACTIVE` when they end leaves the sentinels. A `clock_anchor.toml` that
cannot be read counts as absent. Returns the run directory.
"""
function complete_run(
    run_id::AbstractString;
    force::Bool = false,
    idle_sec::Real = STRANDED_IDLE_SEC,
    orig_stdout::IO = stdout,
    data_root::AbstractString = TelemetryCore.DATA_ROOT[],
)
    idle_sec >= 0 || throw(ArgumentError("[RUN] idle_sec must be ≥ 0 (got $idle_sec)."))
    run_dir = TelemetryCore.run_directory(String(run_id), String(data_root))
    isdir(run_dir) || throw(ArgumentError("[RUN] No run directory $run_dir."))
    sentinel(name) = joinpath(run_dir, name)
    stranded =
        isfile(sentinel("RUN_ACTIVE")) &&
        !isfile(sentinel("RUN_COMPLETE")) &&
        !isfile(sentinel("RUN_ABORTED"))
    stranded || throw(
        ArgumentError(
            "[RUN] $run_id is not stranded: complete_run settles a run directory that holds RUN_ACTIVE and neither RUN_COMPLETE nor RUN_ABORTED.",
        ),
    )
    # The marker is read here, with the stranded test, and again before
    # anything is written: a record that appears in between is that of a
    # supervisor whose mission phase ended while the directory was judged.
    marker = sentinel("RUN_POSTPROCESSING")
    returned = isfile(marker) && filesize(marker) > 0
    # The snapshot first: a directory whose snapshot cannot be read is left
    # as it was found, before anything is judged or written.
    cfg = TelemetryCore.load_run_config(run_dir)
    plan = post_processing_plan(cfg)
    owner = run_owner(run_dir)
    local_owner = owner !== nothing && owner.host == gethostname()
    if !force && local_owner && process_alive(owner.pid)
        holder =
            owner.pid == getpid() ?
            "this process ($(owner.pid)), in which a mission or an earlier settlement took it" :
            "process $(owner.pid) on this host, which is alive"
        throw(
            ArgumentError(
                "[RUN] $run_id is held by $holder: the run may be live. Pass force = true if no supervisor of this run is running.",
            ),
        )
    end
    anchor = try
        TelemetryCore.load_clock_anchor(run_dir)
    catch e
        e isa ArgumentError || rethrow()
        nothing
    end
    if anchor !== nothing && anchor.deadline_wall !== nothing
        deadline_wall = anchor.deadline_wall
        now() < deadline_wall && throw(
            ArgumentError(
                "[RUN] The deadline of $run_id ($deadline_wall) has not passed: the run may be live.",
            ),
        )
    end
    # The last write under the directory is asked whoever the owner: a
    # process ID is evidence only among the processes this caller sees, and
    # a supervisor in another container of the same host name looks gone.
    if !force
        # A write dated ahead of this clock by no more than the granularity
        # of the two clocks is a write of this moment.
        idle = time() - newest_write(run_dir)
        idle < -CLOCK_GRANULARITY_SEC && throw(
            ArgumentError(
                "[RUN] $run_id holds a write dated $(round(Int, -idle)) s ahead of the clock of this process: the clocks of its writer and of this process differ. Pass force = true once no process owns the directory.",
            ),
        )
        idle = max(idle, 0.0)
        idle < idle_sec && throw(
            ArgumentError(
                "[RUN] $run_id was written to $(round(Int, idle)) s ago: a supervisor may still be at work. Pass force = true once no process owns the directory.",
            ),
        )
    end
    # The mission phase is judged before anything is written: a record that
    # cannot be read leaves the directory as it was found. A heartbeat file
    # left behind: the driver never returned, so the mission phase did not
    # end, whatever the profile or an empty marker says. A marker with
    # content is the supervisor's own record that its driver had returned: a
    # heartbeat file beside it is one that could not be removed.
    driver_killed = !returned && any(name -> isfile(sentinel(name)), HEARTBEAT_FILES)
    ended = !driver_killed && (isfile(marker) || mission_ended(run_dir, anchor))
    # Before anything is written the sentinels are read a second time. A
    # directory that is no longer stranded was settled while it was judged,
    # by its supervisor or by another settlement.
    still_stranded =
        isfile(sentinel("RUN_ACTIVE")) &&
        !isfile(sentinel("RUN_COMPLETE")) &&
        !isfile(sentinel("RUN_ABORTED"))
    still_stranded || throw(
        ArgumentError(
            "[RUN] $run_id is no longer stranded: it was settled while the directory was judged.",
        ),
    )
    # A supervisor that reached the end of its mission phase while the
    # directory was judged has written its record into the marker: the run
    # is alive, and nothing has been written here yet.
    if !returned && isfile(marker) && filesize(marker) > 0
        throw(
            ArgumentError(
                "[RUN] The supervisor of $run_id ended its mission phase while the directory was judged: the run is alive.",
            ),
        )
    end
    # The directory is this process's from here on, so that a second
    # settlement finds a living owner.
    record = owner_record()
    write(sentinel("RUN_ACTIVE"), record)
    if ended
        touch(marker)
    else
        rm(marker; force = true)
    end
    with_supervisor_log(run_dir, plan.retention.log_rotate_bytes; append = true) do
        @info "[RUN] Completing a stranded run: post-processing from the data on disk." run_id mission_phase =
            ended ? "ended" : "interrupted"
        outcome = :left
        try
            post_process!(plan, run_dir; orig_stdout = orig_stdout)
        finally
            outcome = finish_settlement!(run_dir, ended, record)
        end
        # A settlement that left the directory to another process has said so.
        if outcome === :withdrawn
            @warn "[RUN] The other terminal sentinel appeared while the directory was settled, as a rule left by the supervisor of this run: that sentinel stands, and the settlement has withdrawn its own."
        elseif outcome === :settled && ended
            @info "[RUN] Settled as RUN_COMPLETE."
        elseif outcome === :settled
            @warn "[RUN] The mission phase did not end: settled as RUN_ABORTED." evidence =
                driver_killed ? "a heartbeat file left by the driver" :
                "the record stops before the horizon"
        end
    end
    return run_dir
end

"""
    COMPLETE_RUN_USAGE

The usage line of `scripts/postprocessing/complete_run.jl`, which
[`complete_run_command`](@ref) prints for a wrong call.
"""
const COMPLETE_RUN_USAGE = "Usage: julia scripts/postprocessing/complete_run.jl <RUN_ID> [--force]"

"""
    complete_run_command(args; out = stdout, err = stderr,
                         idle_sec = STRANDED_IDLE_SEC, orig_stdout = stdout,
                         data_root = TelemetryCore.DATA_ROOT[]) -> Int

The command-line form of [`complete_run`](@ref), as
`scripts/postprocessing/complete_run.jl` calls it with `ARGS`: one run ID and
the optional `--force`, which skips the tests for a living owner and for
recent writes under the run directory. Returns the exit status of the
script: 0 when a terminal sentinel stands in the run directory on return,
with the directory named on `out`; 2 when none does, the settlement having
left the directory to another process that took it meanwhile, with that said
on `err`; 1, with the usage line on `err`, for a call without exactly one run
ID or with an option it does not know, before anything is read. A settlement
that is refused or fails throws the error of `complete_run`, which ends the
script with status 1 as well. `idle_sec`, `orig_stdout` and `data_root` are
passed on to `complete_run`; `force` comes from the arguments alone and is
no keyword of this function.
"""
function complete_run_command(
    args::AbstractVector{<:AbstractString};
    out::IO = stdout,
    err::IO = stderr,
    idle_sec::Real = STRANDED_IDLE_SEC,
    orig_stdout::IO = stdout,
    data_root::AbstractString = TelemetryCore.DATA_ROOT[],
)
    positional = filter(a -> !startswith(a, "--"), args)
    unknown = filter(a -> startswith(a, "--") && a != "--force", args)
    if length(positional) != 1 || !isempty(unknown)
        isempty(unknown) || println(err, "Unknown option: ", join(unknown, ", "))
        println(err, COMPLETE_RUN_USAGE)
        return 1
    end
    run_dir = complete_run(
        only(positional);
        force = "--force" in args,
        idle_sec = idle_sec,
        orig_stdout = orig_stdout,
        data_root = data_root,
    )
    standing =
        filter(name -> isfile(joinpath(run_dir, name)), ("RUN_COMPLETE", "RUN_ABORTED"))
    if isempty(standing)
        println(err, "Run not settled, another process holds the directory: ", run_dir)
        return 2
    end
    println(out, "Run settled: ", run_dir)
    return 0
end

# --- Mission ---

"""
    contact_summary(plan::MissionPlan) -> String

One-line description of the contact schedule for the mission banner: the
daily window with its seasonal extension and exception count, or the
explicit pass count, plus the low-latency periods and whether they are
enabled.
"""
function contact_summary(plan::MissionPlan)
    contacts = plan.contacts
    line = if !isempty(contacts.passes)
        "explicit schedule, $(length(contacts.passes)) passes"
    else
        start = Dates.format(plan.telemetry.session_start, "HH:MM")
        hours = round(plan.telemetry.session_duration.value / 3600, digits = 1)
        seasonal =
            contacts.seasonal_extension_hours > 0 ?
            ", seasonal extension up to $(contacts.seasonal_extension_hours) h" : ""
        exceptions =
            isempty(contacts.exceptions) ? "" :
            ", $(length(contacts.exceptions)) exception(s)"
        "daily window $start + $hours h$seasonal$exceptions"
    end
    n_periods = length(contacts.low_latency_periods)
    n_periods == 0 && return line
    return line *
           "; $n_periods low-latency period(s)" *
           (contacts.low_latency_enabled ? "" : " disabled")
end

"""
    print_banner(io::IO, plan::MissionPlan, run_dir::String)

Writes the mission-start banner to `io`: run ID, mission span and speed-up,
link capacity and the daily capacity balance, the contact schedule
([`contact_summary`](@ref)), markers, generation gaps, the on-board
recorder ceiling, and the log location.
"""
function print_banner(io::IO, plan::MissionPlan, run_dir::String)
    println(io, "="^55)
    println(io, lpad("DEEP-SPACE TELEMETRY MISSION START", 44))
    println(io, "="^55)
    println(io, rpad("Run ID:", 20), plan.run_id)
    if plan.mode == "tick"
        println(
            io,
            rpad("Mission span:", 20),
            "$(plan.mission_days) mission days on the tick clock (logical time)",
        )
    else
        println(
            io,
            rpad("Mission span:", 20),
            "$(plan.mission_wall_seconds) wall-clock seconds (nominal duration)",
        )
        println(io, rpad("Speed-up:", 20), "$(plan.speed_up)x")
    end
    link_line =
        isnan(plan.telemetry.catch_up_ratio) ?
        "$(round(plan.telemetry.max_batches_per_hour, digits = 1)) batches/h at full capacity" :
        "catch-up ratio $(round(plan.telemetry.catch_up_ratio, digits = 2)) (downlink over production), " *
        "$(round(plan.telemetry.max_batches_per_hour, digits = 1)) batches/h at full capacity"
    println(io, rpad("Link:", 20), link_line)
    balance = TelemetryCore.capacity_balance(plan.cfg)
    println(
        io,
        rpad("Capacity:", 20),
        "profile mean $(round(balance.profile_mean, digits = 2)) ($(plan.telemetry.bandwidth_profile)); " *
        "$(TelemetryCore.count_text(balance.capacity_per_pass)) batches per $(balance.pass_hours) h nominal pass, " *
        "$(TelemetryCore.count_text(balance.produced_per_day)) produced per day",
    )
    println(io, rpad("Contacts:", 20), contact_summary(plan))
    isempty(plan.markers) || println(
        io,
        rpad("Markers:", 20),
        join(("$(m.label) at $(m.time)" for m in plan.markers), "; "),
    )
    isempty(plan.generation_gaps) || println(
        io,
        rpad("Generation gaps:", 20),
        join(("$g0 – $g1" for (g0, g1) in plan.generation_gaps), "; "),
    )
    capacity = TelemetryCore.onboard_capacity(plan.cfg)
    println(
        io,
        rpad("Recorder:", 20),
        "$(capacity.days) days of production = $(capacity.batches) batches" *
        (isnan(capacity.gigabit) ? "" : " ≈ $(round(capacity.gigabit, digits = 1)) Gbit"),
    )
    println(io, rpad("Logs:", 20), "$run_dir/*.log")
    println(io, "="^55)
    return nothing
end

"""
    execute_mission!(plan, run_dir, orig_stdout; figures = true, owner = owner_record(),
                     payload = build_instrument(plan.physics, plan.payload_origin, plan.markers))

The mission proper inside an existing run directory: fresh component logs,
the sequential pre-population of the onboard buffer, the mission phase on
the tick clock, and the post-processing stages ([`post_process!`](@ref),
which receives `figures`). Both modes run one path: a
[`TelemetryCore.TickClock`](@ref) spanning the mission (`plan.mission_days`
in tick mode, `speed_up · mission_wall_seconds` in wall mode), with its
persisted anchor, and the cooperative component tasks driven on this thread
([`supervise_ticks!`](@ref)), with the heartbeat files `emitter_alive` and
`receiver_alive`. Writes the supervisor's record into `RUN_POSTPROCESSING`
at the end of the mission phase ([`reclaim_run!`](@ref)); the other
lifecycle sentinels belong to [`run_mission`](@ref), its caller. `owner` is
the record that caller wrote into `RUN_ACTIVE`, and `payload` the payload
instrument it built before the directory existed, at the payload origin and
not yet pre-populated: an instrument on another origin or sampling grid than
the plan's, or one already advanced, is an `ArgumentError` before anything is
written.
"""
function execute_mission!(
    plan::MissionPlan,
    run_dir::String,
    orig_stdout::IO;
    figures::Bool = true,
    owner::AbstractString = owner_record(),
    payload::VirtualInstrument.InstrumentState = build_instrument(
        plan.physics,
        plan.payload_origin,
        plan.markers,
    ),
)
    # The hole feed and the markers take the grid of the plan: the instrument
    # stands on it, at the payload origin.
    (
        payload.origin == plan.payload_origin &&
        payload.last_t == plan.payload_origin &&
        payload.sample_rate == plan.physics.sample_rate &&
        payload.segment_duration_sec == plan.physics.segment_duration_sec
    ) || throw(
        ArgumentError(
            "[RUN] The payload instrument (origin $(payload.origin), content instant $(payload.last_t), $(payload.sample_rate) Hz, segments of $(payload.segment_duration_sec) s) is not that of the plan at its payload origin ($(plan.payload_origin), $(plan.physics.sample_rate) Hz, segments of $(plan.physics.segment_duration_sec) s).",
        ),
    )
    emitter_log = joinpath(run_dir, "emitter.log")
    receiver_log = joinpath(run_dir, "receiver.log")
    write(emitter_log, "")
    write(receiver_log, "") # fresh logs for this run
    rotate_bytes = plan.retention.log_rotate_bytes
    emitter_logger = CleanFileLogger(emitter_log, rotate_bytes)
    receiver_logger = CleanFileLogger(receiver_log, rotate_bytes)
    physics = plan.physics
    # The declared-hole feed, shared by the pre-population, both components,
    # and the outage record.
    hole_feed = TelemetryCore.HoleFeed(
        run_dir,
        plan.payload_origin,
        physics.sample_rate,
        TelemetryCore.points_per_batch(physics),
    )

    # Pre-populate the onboard buffer sequentially before the clock starts;
    # the returned instrument and partial batch continue into the main loop.
    println(
        orig_stdout,
        "Pre-populating the onboard buffer for $(plan.initial_downtime_days) days",
    )
    instrument, pending_segments = with_logger(emitter_logger) do
        Emitter.pre_populate(
            payload,
            plan.start_sim,
            run_dir;
            batch_size = physics.batch_size,
            markers = plan.markers,
            generation_gaps = plan.generation_gaps,
            onboard_capacity_batches = plan.onboard_capacity_batches,
            hole_feed = hole_feed,
            progress = orig_stdout !== devnull,
        )
    end

    stop_flag = Threads.Atomic{Bool}(false)
    # One clock for both modes; in wall mode the driver paces its wakeups at
    # `speed_up`.
    span_days =
        plan.mode == "wall" ? plan.speed_up * plan.mission_wall_seconds / 86_400 :
        plan.mission_days
    horizon = plan.start_sim + Millisecond(round(Int, span_days * TelemetryCore.MS_PER_DAY))
    clock = TelemetryCore.TickClock(
        plan.start_sim,
        horizon;
        pace = plan.mode == "wall" ? plan.speed_up : nothing,
    )
    TelemetryCore.save_clock_anchor(run_dir, clock)
    TelemetryCore.save_markers(
        run_dir,
        plan.markers;
        origin = plan.payload_origin,
        sample_rate = plan.physics.sample_rate,
    )
    Masks.write_label_spans(run_dir)
    print_banner(orig_stdout, plan, run_dir)
    priority = Dict(
        :emitter => TelemetryCore.EMITTER_PRIORITY,
        :receiver => TelemetryCore.RECEIVER_PRIORITY,
    )
    spawners = component_spawners(
        plan,
        run_dir,
        clock,
        stop_flag,
        instrument,
        pending_segments,
        emitter_logger,
        receiver_logger,
        orig_stdout;
        spawn = (name, f) -> TelemetryCore.tick_spawn(clock, priority[name], f),
        hole_feed = hole_feed,
    )
    supervise_ticks!(
        spawners,
        run_dir,
        clock,
        stop_flag,
        plan.supervision;
        heartbeats = Dict(
            :emitter => joinpath(run_dir, HEARTBEAT_FILES[1]),
            :receiver => joinpath(run_dir, HEARTBEAT_FILES[2]),
        ),
    )
    rm(joinpath(run_dir, "HALT"), force = true) # consumed if an operator halted the run

    # Mission phase over: payload and event logs are final; only derived
    # products are written from here on.
    # The marker carries the supervisor's record: the statement, by the
    # process that ran it, that the driver returned.
    reclaim_run!(run_dir, owner)
    post_process!(plan, run_dir; orig_stdout = orig_stdout, figures = figures)
    println(orig_stdout, "\n=== MISSION COMPLETE ===")
    println(orig_stdout, "Results saved in: $run_dir")
    figures &&
        figure_backend_loaded() &&
        println(orig_stdout, "Summary plots available in: $(joinpath(run_dir, "plots"))")
    return nothing
end

"""
    run_mission(cfg::Dict{String,Any}; run_id = "", orig_stdout = stdout,
                figures = true, data_root = TelemetryCore.DATA_ROOT[]) -> String

The headless pipeline end to end: [`mission_plan`](@ref) (validation,
storage gate, models, provenance), the payload instrument
([`build_instrument`](@ref): an external series is read here, and one the
reader refuses stops the run before any directory exists), the run directory
`<data_root>/runs/<run_id>` with its configuration snapshot, and
[`execute_mission!`](@ref) under [`with_supervisor_log`](@ref). Returns the
run directory. `figures = false` skips every figure stage and the
publication export (the sweep driver uses it); the tables are written
regardless.

Lifecycle sentinels: `RUN_ACTIVE` while the pipeline may still write,
holding the host name and the ID of this process ([`owner_record`](@ref)),
with `RUN_POSTPROCESSING` beside it from the end of the mission phase to the
end of the lifecycle; then `RUN_COMPLETE` at lifecycle end or `RUN_ABORTED`
on any escaping exception. `RUN_COMPLETE` marks the end of the lifecycle, not
success: a failed component still reaches it after the failure-isolated
post-processing. A directory left with `RUN_ACTIVE` and no process is
settled by [`complete_run`](@ref).
"""
function run_mission(
    cfg::Dict{String,Any};
    run_id::AbstractString = "",
    orig_stdout::IO = stdout,
    figures::Bool = true,
    data_root::AbstractString = TelemetryCore.DATA_ROOT[],
)
    plan = mission_plan(cfg; run_id = run_id)
    plan.post_processing.hdf5_export &&
        !Export.hdf5_available() &&
        throw(
            ArgumentError(
                "[CONFIG] post_processing.hdf5_export = true needs the HDF5 package loaded (using HDF5); DeepSpaceTelemetry loads it.",
            ),
        )
    # The payload is read before any directory exists: a series the reader
    # refuses (a column that is no number, a value beyond Float32) stops the
    # run as a configuration error and leaves nothing behind.
    payload = build_instrument(plan.physics, plan.payload_origin, plan.markers)
    run_dir = TelemetryCore.setup_run_dir(
        plan.run_id;
        cfg = plan.cfg,
        data_root = String(data_root),
    )
    rm(joinpath(run_dir, "RUN_COMPLETE"), force = true)
    rm(joinpath(run_dir, "RUN_POSTPROCESSING"), force = true)
    record = owner_record()
    write(joinpath(run_dir, "RUN_ACTIVE"), record)
    completed = false
    try
        with_supervisor_log(run_dir, plan.retention.log_rotate_bytes) do
            execute_mission!(
                plan,
                run_dir,
                orig_stdout;
                figures = figures,
                owner = record,
                payload = payload,
            )
        end
        completed = true
    finally
        # Sentinels consistent on every exit path: an abort before lifecycle
        # end must not strand RUN_ACTIVE (a consumer would see a live run
        # with no process).
        finish_supervised!(run_dir, completed)
    end
    return run_dir
end

end # module Supervisor

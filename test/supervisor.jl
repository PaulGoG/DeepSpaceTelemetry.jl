# Supervisor: file loggers, supervision policies, the headless mission, the scenario library.

# A stream that writes `record` into the file `path` when it is first written
# to: another process taking a run directory while a settlement, which
# prints its stages to this stream, post-processes it.
mutable struct TakingStream <: IO
    path::String
    record::String
    taken::Bool
end

function seize!(io::TakingStream)
    io.taken || write(io.path, io.record)
    io.taken = true
    return nothing
end
Base.unsafe_write(io::TakingStream, ::Ptr{UInt8}, n::UInt) = (seize!(io); n)
Base.write(io::TakingStream, ::UInt8) = (seize!(io); 1)

# An idle time whose comparison with the measured one acts first and then
# lets the settlement go on. `complete_run` asks `idle < idle_sec` after the
# stranded test, the first reading of the marker, the owner test and the walk
# of the tree, so that `action` falls inside its judgment.
struct Interleaving <: Real
    action::Function
end
Base.:<(::Float64, d::Interleaving) = (d.action(); false)
Base.:<=(::Int, ::Interleaving) = true

@testset "CleanFileLogger" begin
    mktempdir() do tmp
        path = joinpath(tmp, "component.log")
        with_logger(Supervisor.CleanFileLogger(path, 10_000)) do
            @info "\e[32mcolored\e[0m message"
            @warn "trouble" exception = (ErrorException("boom"), backtrace())
        end
        lines = readlines(path)
        @test lines[1] == "[Info] colored message"
        @test lines[2] == "[Warn] trouble"
        @test occursin("exception = boom", lines[3])
        # Rotation: a file beyond the cap is moved aside before the next record.
        with_logger(Supervisor.CleanFileLogger(path, 10)) do
            @info "after rotation"
        end
        @test readlines(path) == ["[Info] after rotation"]
        @test count(f -> startswith(f, "component"), readdir(tmp)) == 2
    end
end

@testset "Clean file logger honours maxlog" begin
    mktempdir() do dir
        path = joinpath(dir, "x.log")
        logger = Supervisor.CleanFileLogger(path, 10^6)
        with_logger(logger) do
            for _ in 1:3
                @warn "repeated" maxlog = 1
            end
            for _ in 1:3
                @warn "twice" maxlog = 2
            end
        end
        text = read(path, String)
        @test count("[Warn] repeated", text) == 1
        @test count("[Warn] twice", text) == 2
        @test !occursin("maxlog", text)
        with_logger(logger) do
            @info "plain" k = 1
        end
        text2 = read(path, String)
        @test occursin("    k = 1", text2)
        # A maxlog that is no integer limits nothing and is not printed, as
        # with ConsoleLogger; a rotation limit given as a float is converted.
        other = joinpath(dir, "y.log")
        with_logger(Supervisor.CleanFileLogger(other, 1.0e6)) do
            for _ in 1:3
                @warn "unlimited" maxlog = 1.5
            end
        end
        text3 = read(other, String)
        @test count("[Warn] unlimited", text3) == 3 && !occursin("maxlog", text3)
        # Through the tee of the supervisor log, each sink counts on its own:
        # one record in supervisor.log for three with maxlog = 1.
        with_logger(NullLogger()) do
            Supervisor.with_supervisor_log(dir, 10^6) do
                for _ in 1:3
                    @warn "tee once" maxlog = 1
                end
            end
        end
        @test count("tee once", read(joinpath(dir, "supervisor.log"), String)) == 1
    end
end

@testset "Supervisor log tee" begin
    mktempdir() do dir
        with_logger(NullLogger()) do
            Supervisor.with_supervisor_log(dir, 10_000) do
                @error "[POST] forced post-processing failure"
                @info "[SUPERVISOR] record"
            end
        end
        text = read(joinpath(dir, "supervisor.log"), String)
        @test occursin("forced post-processing failure", text)
        @test occursin("[SUPERVISOR] record", text)
    end
end

@testset "Supervisor policies (synthetic components)" begin
    policy(p; restarts = 2) = (on_component_failure = p, max_restarts = restarts)
    new_clock() = TelemetryCore.TickClock(DateTime(2035), DateTime(2035) + Hour(1))
    events(dir) = TelemetryCore.read_table(joinpath(dir, "component_events.csv"))
    # A failing component errors after its first park; a healthy one parks
    # once per mission minute until the horizon or the stop flag.
    failing(clock, message) =
        () -> begin
            TelemetryCore.wait_until!(clock, clock.now_sim + Minute(1))
            error(message)
        end
    healthy(clock, stop) =
        () -> begin
            while !stop[] && !TelemetryCore.horizon_reached(clock)
                TelemetryCore.wait_until!(clock, clock.now_sim + Minute(1))
            end
            :stopped
        end
    # The [SUPERVISOR] failure and policy records go to the active logger.
    with_logger(NullLogger()) do
        mktempdir() do tmp
            # abort: a failure raises the stop flag and the partner stops.
            dir = mkpath(joinpath(tmp, "abort"))
            stop = Threads.Atomic{Bool}(false)
            clock = new_clock()
            spawners = Dict{Symbol,Function}(
                :a =>
                    attempt -> TelemetryCore.tick_spawn(
                        clock,
                        0,
                        failing(clock, "component a failed"),
                    ),
                :b =>
                    attempt -> TelemetryCore.tick_spawn(clock, 0, healthy(clock, stop)),
            )
            t0 = time()
            counts =
                Supervisor.supervise_ticks!(spawners, dir, clock, stop, policy("abort"))
            @test stop[] && time() - t0 < 5.0
            @test counts == Dict(:a => 0, :b => 0)
            ev = events(dir)
            @test any((ev.Component .== "a") .& (ev.Event .== "down"))
            # The partner is recorded as stopped at the instant the clock
            # stopped, before the horizon.
            @test nrow(ev) == 2
            @test [String(e) for e in ev[ev.Component .== "b", :Event]] == ["stop"]
            t_down = only(ev[ev.Component .== "a", :SimTime])
            t_stop = only(ev[ev.Component .== "b", :SimTime])
            @test t_down == DateTime(2035) + Minute(1)
            @test t_down <= t_stop <= t_down + Minute(1)
            @test t_stop == clock.now_sim

            # restart: the failed component is relaunched after the hook ran.
            dir = mkpath(joinpath(tmp, "restart"))
            stop = Threads.Atomic{Bool}(false)
            clock = new_clock()
            hook_calls = Tuple{Symbol,Int}[]
            spawners = Dict{Symbol,Function}(
                :a =>
                    attempt -> TelemetryCore.tick_spawn(
                        clock,
                        0,
                        attempt == 0 ? failing(clock, "first launch fails") :
                        healthy(clock, stop),
                    ),
                :b =>
                    attempt -> TelemetryCore.tick_spawn(clock, 0, healthy(clock, stop)),
            )
            counts = Supervisor.supervise_ticks!(
                spawners,
                dir,
                clock,
                stop,
                policy("restart");
                on_restart = (name, attempt) -> push!(hook_calls, (name, attempt)),
            )
            @test counts[:a] == 1 && counts[:b] == 0 && !stop[]
            @test hook_calls == [(:a, 1)]
            ev = events(dir)
            @test [String(e) for e in ev[ev.Component .== "a", :Event]] == ["down", "restart"]
            @test !any(==("stop"), ev.Event)

            # continue: the partner keeps running one-sided.
            dir = mkpath(joinpath(tmp, "continue"))
            stop = Threads.Atomic{Bool}(false)
            clock = new_clock()
            spawners = Dict{Symbol,Function}(
                :a =>
                    attempt -> TelemetryCore.tick_spawn(
                        clock,
                        0,
                        failing(clock, "down for good"),
                    ),
                :b =>
                    attempt -> TelemetryCore.tick_spawn(clock, 0, healthy(clock, stop)),
            )
            counts =
                Supervisor.supervise_ticks!(spawners, dir, clock, stop, policy("continue"))
            @test !stop[] && counts[:a] == 0
            ev = events(dir)
            @test all(==("down"), ev.Event) && nrow(ev) == 1

            # a stop before the horizon: both components are recorded at the
            # instant the clock stopped
            dir = mkpath(joinpath(tmp, "stop"))
            stop = Threads.Atomic{Bool}(false)
            clock = new_clock()
            stopper =
                () -> begin
                    while clock.now_sim < DateTime(2035) + Minute(5)
                        TelemetryCore.wait_until!(clock, clock.now_sim + Minute(1))
                    end
                    stop[] = true
                    :stopped
                end
            spawners = Dict{Symbol,Function}(
                :a => attempt -> TelemetryCore.tick_spawn(clock, 0, stopper),
                :b =>
                    attempt -> TelemetryCore.tick_spawn(clock, 0, healthy(clock, stop)),
            )
            Supervisor.supervise_ticks!(spawners, dir, clock, stop, policy("abort"))
            ev = events(dir)
            @test [String(c) for c in ev.Component] == ["a", "b"]
            @test all(==("stop"), ev.Event)
            @test ev.SimTime[1] == ev.SimTime[2] == clock.now_sim
            @test DateTime(2035) + Minute(5) <= clock.now_sim <= DateTime(2035) + Minute(6)
            @test !TelemetryCore.horizon_reached(clock)
        end
    end
end

@testset "Headless mission through Supervisor.run_mission" begin
    mktempdir() do tmp
        ext_path = joinpath(tmp, "ext.csv")
        CSV.write(ext_path, DataFrame(Amplitude = Float32.(1:200_000)))
        cfg = valid_test_cfg()
        cfg["simulation"]["mission_wall_seconds"] = 4.0
        cfg["simulation"]["speed_up"] = 1800.0
        cfg["simulation"]["initial_downtime_days"] = 0.01
        cfg["physics"]["data_source"] = "external"
        cfg["physics"]["external_data_path"] = ext_path
        cfg["physics"]["batch_size"] = 3
        cfg["telemetry"]["session_start"] = "00:00:00"
        cfg["telemetry"]["session_duration_hours"] = 24.0
        cfg["telemetry"]["bandwidth_profile"] = "flat"
        cfg["telemetry"]["max_batches_per_hour"] = 1800.0
        cfg["post_processing"] = Dict{String,Any}(
            "generate_mask_timeline" => true,
            "session_figures" => false,
            "state_raster" => false,
        )
        # A scheduled generation gap 06:28:48–06:43:48, ending off the
        # segment grid of the payload origin 05:45:36.
        cfg["disruption"] = Dict{String,Any}(
            "events" => Any[Dict{String,Any}(
                "type" => "maintenance",
                "affects" => "generation",
                "start_day" => 0.02,
                "duration_hours" => 0.25,
            ),],
        )
        run_id = "TEST_RUN_mission_pid$(getpid())"
        tick_id = "TEST_RUN_mission_tick_pid$(getpid())"
        # mission_plan leaves the caller's configuration untouched: the
        # provenance stamp lands on the plan's own copy.
        original = deepcopy(cfg)
        plan = with_logger(NullLogger()) do
            Supervisor.mission_plan(cfg; run_id = run_id)
        end
        @test cfg == original && !haskey(cfg, "provenance")
        @test haskey(plan.cfg, "provenance") && plan.cfg !== cfg
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(cfg; run_id = run_id, orig_stdout = devnull)
        end
        try
            assert_clean_run(run_dir)
            @test run_dir == TelemetryCore.run_directory(run_id)
            @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
            @test !isfile(joinpath(run_dir, "RUN_ACTIVE")) &&
                  !isfile(joinpath(run_dir, "RUN_ABORTED"))
            @test isfile(joinpath(run_dir, "clock_anchor.toml"))
            @test isfile(joinpath(run_dir, "mission_profile.csv"))
            @test isfile(joinpath(run_dir, "masks", "telemetry_mask_timeline.csv"))
            @test filesize(joinpath(run_dir, "emitter.log")) > 0
            @test filesize(joinpath(run_dir, "receiver.log")) > 0
            @test occursin("[POST]", read(joinpath(run_dir, "supervisor.log"), String))
            snapshot = TOML.parsefile(joinpath(run_dir, "config_snapshot.toml"))
            @test haskey(snapshot["provenance"], "external_data_sha256")
            @test snapshot["provenance"]["external_data_rows"] == 200_000
            @test snapshot["provenance"]["external_data_columns"] == ["Amplitude"]
            origin = DateTime(snapshot["provenance"]["payload_origin"])
            @test origin == DateTime(2035, 1, 1, 5, 45, 36) == plan.payload_origin
            @test !isfile(joinpath(run_dir, "component_events.csv"))
            tx = TelemetryCore.read_table(joinpath(run_dir, "events_tx.csv"))
            @test count(==("gen"), tx.Event) > 5
            # The paced run and the unpaced run of the same configuration
            # write the same transmission log.
            tick_dir = with_logger(NullLogger()) do
                Supervisor.run_mission(
                    TelemetryCore.tick_configuration(cfg);
                    run_id = tick_id,
                    orig_stdout = devnull,
                )
            end
            @test read(joinpath(tick_dir, "events_tx.csv"), String) ==
                  read(joinpath(run_dir, "events_tx.csv"), String)
            scheduled = tx[tx.Batch .== "SCHEDULED", :]
            @test String.(scheduled.Event) == ["gap_start", "gap_end"]
            @test DateTime(scheduled.SimTime[2]) == DateTime(2035, 1, 1, 6, 44, 36)
            alignment = ramp_alignment(run_dir, origin, 4.0)
            @test alignment.checked == count(==("gen"), tx.Event)
            @test isempty(alignment.misaligned) && isempty(alignment.repeated)
            # The gap table declares the scheduled gap on the payload grid and
            # the unreached tail of the external record, and its rows are
            # exactly the rows no delivered batch covers.
            gaps = TelemetryCore.read_table(joinpath(run_dir, "masks", "gaps.csv"))
            @test all(in(Masks.GAP_CAUSES), gaps.Cause)
            @test issorted(gaps.RowFirst)
            sched = gaps[gaps.Cause .== "scheduled", :]
            @test nrow(sched) == 1 &&
                  sched.ContentStart[1] == DateTime(scheduled.SimTime[1]) &&
                  sched.ContentEnd[1] == DateTime(scheduled.SimTime[2])
            row_of(t) = round(Int, Dates.value(t - origin) * 4.0 / 1000) + 1
            @test sched.RowFirst[1] == row_of(DateTime(scheduled.SimTime[1])) &&
                  sched.RowLast[1] == row_of(DateTime(scheduled.SimTime[2])) - 1
            tail = gaps[gaps.Cause .== "not_generated", :]
            @test nrow(tail) == 1 && tail.RowLast[1] == 200_000
            rx = TelemetryCore.read_table(joinpath(run_dir, "events_rx.csv"))
            delivered = Set(String.(rx.Batch[rx.Event .== "ingested"]))
            first_row = TelemetryCore.batch_payload_rows(run_dir)
            points = 4 * 60 * 3
            covered = falses(200_000)
            for name in delivered
                covered[first_row[name]:(first_row[name]+points-1)] .= true
            end
            declared = falses(200_000)
            for r in eachrow(gaps)
                declared[r.RowFirst:r.RowLast] .= true
            end
            @test declared == .!covered
            # The declared-hole feed holds the holes of the gap table; the end-of-run tail carries the nominal mission end.
            holes = TelemetryCore.read_hole_feed(run_dir)
            key(t) = Set(
                (String(r.Cause), coalesce(r.Batch, ""), r.RowFirst, r.RowLast) for
                r in eachrow(t)
            )
            @test key(holes) == key(gaps)
            @test isempty(Masks.hole_feed_excess(run_dir))
            @test issorted(holes.DeclaredAt)
            sched_hole = holes[holes.Cause .== "scheduled", :]
            @test nrow(sched_hole) == 1 &&
                  sched_hole.ContentStart[1] <= sched_hole.DeclaredAt[1]
            t_end = TelemetryCore.mission_end(TelemetryCore.load_run_config(run_dir))
            @test all(holes.DeclaredAt[holes.Cause .== "not_generated"] .== t_end)
            n_feed = nrow(holes)
            @test isfile(joinpath(run_dir, "alert_latency.csv"))
            @test isfile(joinpath(run_dir, "plots", "alert_latency.png"))
            # A stranded run: the sentinels of a supervisor killed during
            # post-processing, with a product missing. complete_run
            # recomputes the products and settles the sentinels.
            @test !isfile(joinpath(run_dir, "RUN_POSTPROCESSING"))
            function strand!(marker::Bool)
                rm(joinpath(run_dir, "RUN_COMPLETE"); force = true)
                rm(joinpath(run_dir, "RUN_ABORTED"); force = true)
                touch(joinpath(run_dir, "RUN_ACTIVE"))
                rm(joinpath(run_dir, "RUN_POSTPROCESSING"); force = true)
                marker && touch(joinpath(run_dir, "RUN_POSTPROCESSING"))
                rm(joinpath(run_dir, "delivery_delay.csv"); force = true)
                return nothing
            end
            complete(force::Bool) = with_logger(NullLogger()) do
                Supervisor.complete_run(run_id; force = force, orig_stdout = devnull)
            end
            @test_throws ArgumentError complete(true)   # settled, not stranded
            strand!(true)
            @test_throws ArgumentError complete(false)  # written to a moment ago
            @test complete(true) == run_dir
            @test isfile(joinpath(run_dir, "RUN_COMPLETE")) &&
                  !isfile(joinpath(run_dir, "RUN_ACTIVE")) &&
                  !isfile(joinpath(run_dir, "RUN_POSTPROCESSING"))
            @test isfile(joinpath(run_dir, "delivery_delay.csv"))
            @test occursin(
                "Completing a stranded run",
                read(joinpath(run_dir, "supervisor.log"), String),
            )
            # Without the sentinel, as in a run of an earlier version, the
            # verdict comes from the record: the profile reaches the horizon.
            strand!(false)
            complete(true)
            @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
            # A profile that stops well before the horizon is a mission that
            # did not end: the products are computed, the run is aborted.
            # The profile is written on state and bandwidth changes, so a
            # short mission holds few rows, and the first may fall within the
            # tolerance of the horizon; the kept row is therefore stamped at
            # the clock's start, in mission and in wall time.
            strand!(false)
            profile = joinpath(run_dir, "mission_profile.csv")
            rows = readlines(profile)
            header = strip.(split(rows[1], ','))
            fields = split(rows[2], ',')
            anchor = TelemetryCore.load_clock_anchor(run_dir)
            @test anchor.horizon !== nothing && anchor.deadline_wall !== nothing
            fields[findfirst(==("SimTime"), header)] = string(anchor.start_sim_time)
            fields[findfirst(==("WallTime"), header)] = string(anchor.wall_epoch)
            write(profile, rows[1] * "\n" * join(fields, ',') * "\n")
            @test !Supervisor.mission_ended(run_dir, anchor)
            complete(true)
            @test isfile(joinpath(run_dir, "RUN_ABORTED")) &&
                  !isfile(joinpath(run_dir, "RUN_ACTIVE")) &&
                  !isfile(joinpath(run_dir, "RUN_COMPLETE"))
            # Settlement is idempotent across the re-runs of post-processing.
            @test nrow(TelemetryCore.read_hole_feed(run_dir)) == n_feed
            # A feed row the table does not derive and a repeat of a held hole
            # are the excess: post-processing reports them and leaves both
            # files as they are.
            feed = TelemetryCore.hole_feed(run_dir)
            held = TelemetryCore.read_hole_feed(run_dir)
            TelemetryCore.declare_hole!(feed, t_end, "lost", "ARCH_batch_999999", 1:3)
            TelemetryCore.declare_hole!(
                feed,
                held.DeclaredAt[1],
                held.Cause[1],
                held.Batch[1],
                held.RowFirst[1]:held.RowLast[1],
            )
            excess = Masks.hole_feed_excess(run_dir)
            @test nrow(excess) == 2
            @test excess.Batch[1] == "ARCH_batch_999999" && excess.RowLast[1] == 3
            @test excess.RowFirst[2] == held.RowFirst[1] &&
                  isequal(excess.Batch[2], held.Batch[1])
            @test_logs (:warn, r"Hole feed disagrees with the gap table: 2 rows") match_mode =
                :any Supervisor.post_process!(
                plan,
                run_dir;
                orig_stdout = devnull,
                figures = false,
            )
            @test nrow(TelemetryCore.read_hole_feed(run_dir)) == n_feed + 2
            @test isequal(
                Masks.gap_table(run_dir),
                TelemetryCore.read_table(joinpath(run_dir, "masks", "gaps.csv")),
            )
        finally
            rm(run_dir; recursive = true, force = true)
            rm(TelemetryCore.run_directory(tick_id); recursive = true, force = true)
        end
    end
end

@testset "Emitter restart through the supervisor (external payload)" begin
    # The production restart path: the first emitter fails after two mission
    # minutes, the supervisor records the STREAM gap and spawns a replacement with the
    # payload origin of the first start. Geometry of the consumer report
    # (0.2 Hz, 50 s segments, 10 per batch), ramp payload.
    mktempdir() do tmp
        ramp = joinpath(tmp, "ramp.csv")
        CSV.write(ramp, DataFrame(Amplitude = Float32.(1:100_000)))
        cfg = valid_test_cfg()
        cfg["simulation"]["speed_up"] = 3600.0
        cfg["simulation"]["mission_wall_seconds"] = 5.0
        cfg["simulation"]["initial_downtime_days"] = 0.05
        cfg["simulation"]["start_sim_time"] = "2035-03-07T00:00:00"
        cfg["physics"] = Dict{String,Any}(
            "data_source" => "external",
            "external_data_path" => ramp,
            "sample_rate" => 0.2,
            "segment_duration_sec" => 50.0,
            "batch_size" => 10,
        )
        cfg["telemetry"]["session_start"] = "00:00:00"
        cfg["telemetry"]["session_duration_hours"] = 24.0
        cfg["telemetry"]["bandwidth_profile"] = "flat"
        cfg["telemetry"]["max_batches_per_hour"] = 1800.0
        cfg["supervision"] =
            Dict{String,Any}("on_component_failure" => "restart", "max_restarts" => 1)
        plan = with_logger(NullLogger()) do
            Supervisor.mission_plan(cfg; run_id = "TEST_RUN_restart_pid$(getpid())")
        end
        run_dir = TelemetryCore.setup_run_dir(plan.run_id; cfg = plan.cfg)
        feed = TelemetryCore.HoleFeed(run_dir, plan.payload_origin, 0.2, 100)
        try
            instrument, pending = with_logger(NullLogger()) do
                Emitter.pre_populate(
                    Supervisor.build_instrument(
                        plan.physics,
                        plan.payload_origin,
                        plan.markers,
                    ),
                    plan.start_sim,
                    TelemetryCore.run_directory(plan.run_id);
                    batch_size = plan.physics.batch_size,
                )
            end
            # Five wall seconds at the plan's speed-up: 5 h of mission time.
            clock = TelemetryCore.TickClock(
                plan.start_sim,
                plan.start_sim + Second(5 * round(Int, plan.speed_up)),
            )
            stop_flag = Threads.Atomic{Bool}(false)
            loggers = (
                Supervisor.CleanFileLogger(joinpath(run_dir, "emitter.log"), 10^8),
                Supervisor.CleanFileLogger(joinpath(run_dir, "receiver.log"), 10^8),
            )
            priority = Dict(
                :emitter => TelemetryCore.EMITTER_PRIORITY,
                :receiver => TelemetryCore.RECEIVER_PRIORITY,
            )
            launches = Supervisor.component_spawners(
                plan,
                run_dir,
                clock,
                stop_flag,
                instrument,
                pending,
                loggers...,
                devnull;
                spawn = (name, f) -> TelemetryCore.tick_spawn(clock, priority[name], f),
                hole_feed = feed,
            )
            # The faulting first launch parks once, so that the receiver has
            # run, and then fails.
            injected_fault() = begin
                TelemetryCore.wait_until!(clock, clock.now_sim + Second(2 * 60))
                error("injected emitter fault")
            end
            spawn_emitter(attempt) =
                attempt == 0 ?
                TelemetryCore.tick_spawn(clock, priority[:emitter], injected_fault) :
                launches[:emitter](attempt)
            spawners = Dict{Symbol,Function}(
                :emitter => spawn_emitter,
                :receiver => launches[:receiver],
            )
            restarts = with_logger(NullLogger()) do
                Supervisor.supervise_ticks!(
                    spawners,
                    run_dir,
                    clock,
                    stop_flag,
                    plan.supervision;
                    heartbeats = Dict{Symbol,String}(),
                )
            end
            @test restarts == Dict(:emitter => 1, :receiver => 0)
            components = TelemetryCore.read_table(joinpath(run_dir, "component_events.csv"))
            @test String.(components[components.Component .== "emitter", :Event]) ==
                  ["down", "restart"]

            # A consumer's view: the origin from the snapshot, the gap from
            # the event log, the payload from the batches.
            snapshot = TOML.parsefile(joinpath(run_dir, "config_snapshot.toml"))
            origin = DateTime(snapshot["provenance"]["payload_origin"])
            @test origin == plan.start_sim - Minute(72)
            tx = TelemetryCore.read_table(joinpath(run_dir, "events_tx.csv"))
            stream = tx[tx.Batch .== "STREAM", :]
            @test String.(stream.Event) == ["gap_start", "gap_end"]
            resume = DateTime(stream.SimTime[2])
            @test (resume - origin).value % 50_000 == 0
            epochs = collect(values(TelemetryCore.batch_content_epochs(run_dir)))
            @test resume in epochs # the replacement's first batch opens at the gap end
            @test !isempty(readdir(joinpath(run_dir, "ground")))
            alignment = ramp_alignment(run_dir, origin, 0.2)
            @test alignment.checked == count(==("gen"), tx.Event)
            @test isempty(alignment.misaligned) && isempty(alignment.repeated)
            # The STREAM gap opens at the content end of the last batch finalized before the outage, so the gap table covers every row no delivered batch does.
            gap_start = DateTime(stream.SimTime[1])
            @test gap_start == maximum(e + Second(500) for e in epochs if e < resume)
            @test (gap_start - origin).value % 5_000 == 0
            gaps = Masks.gap_table(run_dir)
            stream_gap = gaps[gaps.Cause .== "stream", :]
            @test nrow(stream_gap) == 1 &&
                  stream_gap.ContentStart[1] == gap_start &&
                  stream_gap.ContentEnd[1] == resume
            rx = TelemetryCore.read_table(joinpath(run_dir, "events_rx.csv"))
            delivered = Set(String.(rx.Batch[rx.Event .== "ingested"]))
            first_row = TelemetryCore.batch_payload_rows(run_dir)
            covered = falses(100_000)
            for name in delivered
                covered[first_row[name]:(first_row[name]+99)] .= true
            end
            declared = falses(100_000)
            for r in eachrow(gaps)
                declared[r.RowFirst:r.RowLast] .= true
            end
            @test declared == .!covered
            holes = TelemetryCore.read_hole_feed(run_dir)
            stream_hole = holes[holes.Cause .== "stream", :]
            @test nrow(stream_hole) == 1 &&
                  stream_hole.RowFirst[1] == stream_gap.RowFirst[1] &&
                  stream_hole.RowLast[1] == stream_gap.RowLast[1]
            # Declared after the gap opened and before the replacement produced
            # anything: the resumption instant itself is not an upper bound on a
            # wall clock, where the metadata scan before the stamp elapses as
            # mission time.
            first_gen_after = minimum(
                r.SimTime for r in eachrow(tx) if r.Event == "gen" && r.SimTime >= resume
            )
            @test stream_hole.ContentStart[1] <=
                  stream_hole.DeclaredAt[1] <=
                  first_gen_after
        finally
            rm(run_dir; recursive = true, force = true)
        end
    end
end

@testset "Scenario library" begin
    scenario_dir = joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios")
    files = sort(filter(f -> endswith(f, ".toml"), readdir(scenario_dir)))
    @test length(files) >= 11
    @test "smoke_1d.toml" in files && "recovery_12h_seasonal.toml" in files
    mktempdir() do tmp
        ext_path = joinpath(tmp, "ext.csv")
        CSV.write(ext_path, DataFrame(Amplitude = Float32.(1:10_000)))
        for f in files
            cfg = TelemetryCore.load_config(joinpath(scenario_dir, f))
            if cfg["physics"]["data_source"] == "external"
                cfg["physics"]["external_data_path"] = ext_path
            end
            # Every key of a shipped scenario is a key the schema knows.
            logs = Test.TestLogger(min_level = Logging.Warn)
            validated = with_logger(logs) do
                TelemetryCore.validate_config(cfg)
            end
            @test validated isa AbstractDict
            @test !any(r -> occursin("Unrecognized", string(r.message)), logs.logs)
        end
    end
    # The root configuration is the reference scenario: the whole file is
    # compared, apart from its comments, which TOML parsing drops.
    root = TelemetryCore.load_config(joinpath(TelemetryCore.PROJECT_ROOT[], "config.toml"))
    ref = TelemetryCore.load_config(joinpath(scenario_dir, "recovery_12h_seasonal.toml"))
    @test root == ref
    # The smoke scenario runs end to end as shipped.
    cfg = TelemetryCore.load_config(joinpath(scenario_dir, "smoke_1d.toml"))
    run_id = "TEST_RUN_smoke_pid$(getpid())"
    run_dir = with_logger(NullLogger()) do
        Supervisor.run_mission(cfg; run_id = run_id, orig_stdout = devnull)
    end
    try
        assert_clean_run(run_dir)
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test isfile(joinpath(run_dir, "delivery_delay.csv"))
        @test isfile(joinpath(run_dir, "plots", "mission_summary_global.png"))
        rx = TelemetryCore.read_table(joinpath(run_dir, "events_rx.csv"))
        # A floor: the exact count belongs to the scenario, not to the code.
        @test count(==("ingested"), rx.Event) > 10
    finally
        rm(run_dir; recursive = true, force = true)
    end
end

@testset "Mission banner at a transfer rate beyond the integer range" begin
    # 1e30 batches per hour over the 8 h of a flat pass: 8.0e30 batches.
    cfg = TelemetryCore.load_config(
        joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml"),
    )
    delete!(cfg["telemetry"], "downlink_kbps")
    delete!(cfg["telemetry"], "onboard_data_rate_kbps")
    cfg["telemetry"]["max_batches_per_hour"] = 1.0e30
    plan = with_logger(NullLogger()) do
        Supervisor.mission_plan(cfg; run_id = "TEST_RUN_banner_pid$(getpid())")
    end
    io = IOBuffer()
    mktempdir() do dir
        Supervisor.print_banner(io, plan, dir)
    end
    text = String(take!(io))
    @test occursin("8.0e30 batches per", text)
    # Tick runs at 1e30 and 1e300 batches per hour: a batch needs less than a
    # millisecond of link time at either rate, so the arrival instants on the
    # millisecond grid cannot differ.
    rx_files = Vector{UInt8}[]
    for (label, rate) in (("e30", 1.0e30), ("e300", 1.0e300))
        run_cfg = TelemetryCore.load_config(
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml"),
        )
        delete!(run_cfg["telemetry"], "downlink_kbps")
        delete!(run_cfg["telemetry"], "onboard_data_rate_kbps")
        run_cfg["telemetry"]["max_batches_per_hour"] = rate
        run_cfg = TelemetryCore.tick_configuration(run_cfg)
        run_cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        mktempdir() do root
            run_dir = with_logger(NullLogger()) do
                Supervisor.run_mission(
                    run_cfg;
                    run_id = "TEST_RUN_rate_$(label)_pid$(getpid())",
                    orig_stdout = devnull,
                    figures = false,
                    data_root = root,
                )
            end
            assert_clean_run(run_dir)
            @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
            rx_path = joinpath(run_dir, "events_rx.csv")
            @test length(readlines(rx_path)) >= 2
            push!(rx_files, read(rx_path))
        end
    end
    @test length(rx_files) == 2 && rx_files[1] == rx_files[2]
end

@testset "Schedule CSV in the run snapshot" begin
    # The run's snapshot holds the passes it used, so post-processing and
    # readers do not depend on the file as it is later.
    mktempdir() do dir
        csv_path = joinpath(dir, "passes.csv")
        write(
            csv_path,
            "Start,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
        )
        cfg = valid_test_cfg()
        cfg["contacts"] = Dict{String,Any}("schedule_csv" => csv_path)
        plan = with_logger(NullLogger()) do
            Supervisor.mission_plan(cfg)
        end
        @test plan.cfg["contacts"]["schedule_csv"] == ""
        @test plan.cfg["contacts"]["passes"] == Any[
            Dict{String,Any}("start" => "2035-01-01T08:00:00", "duration_hours" => 6.0),
            Dict{String,Any}("start" => "2035-01-02T09:30:00", "duration_hours" => 4.5),
        ]
        @test plan.cfg["provenance"]["schedule_csv_path"] == csv_path
        @test plan.cfg["provenance"]["schedule_csv_sha256"] ==
              bytes2hex(TelemetryCore.SHA.sha256(read(csv_path)))
        @test isabspath(plan.cfg["provenance"]["schedule_csv_path"])
        @test plan.cfg["provenance"]["schedule_csv_bytes"] == filesize(csv_path)
        @test cfg["contacts"] == Dict{String,Any}("schedule_csv" => csv_path)
        @test TelemetryCore.visibility_model(plan.cfg).schedule ==
              TelemetryCore.visibility_model(cfg).schedule

        # The snapshot written to disk reads back to the same two passes.
        mktempdir() do root
            run_dir = TelemetryCore.setup_run_dir(
                "SCHEDULE_ROUND_TRIP";
                cfg = plan.cfg,
                data_root = root,
            )
            snapshot = TelemetryCore.load_run_config(run_dir)
            @test length(TelemetryCore.visibility_model(snapshot).schedule) == 2
            @test TelemetryCore.visibility_model(snapshot).schedule ==
                  TelemetryCore.visibility_model(cfg).schedule
        end

        # The same two passes in files with a quoted header, and with the
        # header and the cells all quoted.
        two_passes = Any[
            Dict{String,Any}("start" => "2035-01-01T08:00:00", "duration_hours" => 6.0),
            Dict{String,Any}("start" => "2035-01-02T09:30:00", "duration_hours" => 4.5),
        ]
        for (label, text) in (
            (
                "quoted_header",
                "\"Start\",\"DurationHours\"\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
            ),
            (
                "quoted_cells",
                "\"Start\",\"DurationHours\"\n\"2035-01-01T08:00:00\",\"6.0\"\n\"2035-01-02T09:30:00\",\"4.5\"\n",
            ),
        )
            quoted_path = joinpath(dir, "$label.csv")
            write(quoted_path, text)
            quoted = valid_test_cfg()
            quoted["contacts"] = Dict{String,Any}("schedule_csv" => quoted_path)
            quoted_plan = with_logger(NullLogger()) do
                Supervisor.mission_plan(quoted)
            end
            @test quoted_plan.cfg["contacts"]["passes"] == two_passes
        end

        # An instant given as a date is kept as the file has it.
        dated_path = joinpath(dir, "dated.csv")
        write(dated_path, "Start,DurationHours\n2035-01-01,6.0\n")
        dated = valid_test_cfg()
        dated["contacts"] = Dict{String,Any}("schedule_csv" => dated_path)
        dated_plan = with_logger(NullLogger()) do
            Supervisor.mission_plan(dated)
        end
        @test dated_plan.cfg["contacts"]["passes"] ==
              [Dict{String,Any}("start" => "2035-01-01", "duration_hours" => 6.0)]

        # A file the contacts reader refuses is refused before the run.
        bad_path = joinpath(dir, "bad_passes.csv")
        write(bad_path, "Start\n2035-01-01T08:00:00\n")
        bad = valid_test_cfg()
        bad["contacts"] = Dict{String,Any}("schedule_csv" => bad_path)
        @test_throws "[CONFIG] contacts.schedule_csv lacks the column DurationHours" Supervisor.embed_schedule_csv!(
            bad,
        )

        plain = with_logger(NullLogger()) do
            Supervisor.mission_plan(valid_test_cfg())
        end
        @test !haskey(plain.cfg["provenance"], "schedule_csv_sha256")
    end
end

@testset "Completing a stranded run under another data root" begin
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        run_id = "TEST_RUN_other_root_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        @test startswith(run_dir, root)
        # The sentinels of a supervisor killed during post-processing.
        rm(joinpath(run_dir, "RUN_COMPLETE"); force = true)
        touch(joinpath(run_dir, "RUN_ACTIVE"))
        touch(joinpath(run_dir, "RUN_POSTPROCESSING"))
        with_logger(NullLogger()) do
            Supervisor.complete_run(
                run_id;
                force = true,
                orig_stdout = devnull,
                data_root = root,
            )
        end
        # The marker stands and no heartbeat file is left, so the mission
        # phase had ended.
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test !isfile(joinpath(run_dir, "RUN_ABORTED"))
        @test !isfile(joinpath(run_dir, "RUN_ACTIVE"))
    end

    # A process killed after the mission phase but before post-processing:
    # `RUN_ACTIVE` alone, the record at the horizon.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        run_id = "TEST_RUN_active_only_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        rm(joinpath(run_dir, "RUN_COMPLETE"); force = true)
        touch(joinpath(run_dir, "RUN_ACTIVE"))
        @test !isfile(joinpath(run_dir, "RUN_POSTPROCESSING"))
        with_logger(NullLogger()) do
            Supervisor.complete_run(
                run_id;
                force = true,
                orig_stdout = devnull,
                data_root = root,
            )
        end
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test Metrology.run_end(run_dir) ==
              TelemetryCore.mission_end(TelemetryCore.load_run_config(run_dir))
        # The record stops short of the horizon (the profile is written on
        # change), so the products of the settlement equal those of the run
        # only because RUN_POSTPROCESSING marks the mission phase as ended.
        @test Metrology.record_end(run_dir) <
              TelemetryCore.mission_end(TelemetryCore.load_run_config(run_dir))
        for product in ("alert_latency", "delivery_delay")
            @test read(joinpath(run_dir, "$product.csv")) ==
                  read(joinpath(run_dir, "$product#1.csv"))
        end
    end
end

@testset "A stranded run with heartbeat files is settled as aborted" begin
    # deterministic_1d on the tick clock, then the state a process killed five
    # minutes before the horizon leaves: the logs end there, the settlement
    # rows of the hole feed and the derived products are absent.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        run_id = "TEST_RUN_killed_driver_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        horizon = TelemetryCore.mission_end(TelemetryCore.load_run_config(run_dir))
        cut = horizon - Minute(5)
        for (name, column) in (
            ("mission_profile.csv", "SimTime"),
            ("events_tx.csv", "SimTime"),
            ("events_rx.csv", "SimTime"),
            ("holes.csv", "DeclaredAt"),
        )
            path = joinpath(run_dir, name)
            lines = readlines(path)
            col = findfirst(==(column), split(lines[1], ','))
            kept = [l for l in lines[2:end] if DateTime(split(l, ',')[col]) <= cut]
            # The feed is created at the first declared hole: a run killed
            # before any hole has no such file.
            if name == "holes.csv" && isempty(kept)
                rm(path)
            else
                write(path, join([lines[1]; kept], '\n') * '\n')
            end
        end
        for name in ("delivery_delay.csv", "alert_latency.csv", "descriptor.toml")
            rm(joinpath(run_dir, name); force = true)
        end
        rm(joinpath(run_dir, "masks"); recursive = true, force = true)
        pristine = joinpath(root, "pristine")
        cp(run_dir, pristine)
        # Every case starts from the directory a killed process leaves, not
        # from one that an earlier case settled.
        function strand!(; heartbeats::Bool, marker::Bool = false)
            rm(run_dir; recursive = true)
            cp(pristine, run_dir)
            for name in (
                "RUN_COMPLETE",
                "RUN_ABORTED",
                "RUN_POSTPROCESSING",
                Supervisor.HEARTBEAT_FILES...,
            )
                rm(joinpath(run_dir, name); force = true)
            end
            touch(joinpath(run_dir, "RUN_ACTIVE"))
            marker && touch(joinpath(run_dir, "RUN_POSTPROCESSING"))
            heartbeats &&
                foreach(name -> touch(joinpath(run_dir, name)), Supervisor.HEARTBEAT_FILES)
            return nothing
        end
        complete() = with_logger(NullLogger()) do
            Supervisor.complete_run(
                run_id;
                force = true,
                orig_stdout = devnull,
                data_root = root,
            )
        end
        # The sentinels and heartbeat files of the directory.
        state() = filter(
            name -> startswith(name, "RUN_") || endswith(name, "_alive"),
            readdir(run_dir),
        )

        # A line the process was writing when it died is no row of the record.
        strand!(heartbeats = false)
        profile = joinpath(run_dir, "mission_profile.csv")
        open(io -> write(io, first(last(readlines(profile)), 13)), profile; append = true)
        @test Supervisor.mission_ended(run_dir, TelemetryCore.load_clock_anchor(run_dir))

        # The profile alone takes the mission for ended: its last row lies
        # within 1 % of the span (14.4 min) of the horizon.
        strand!(heartbeats = true)
        anchor = TelemetryCore.load_clock_anchor(run_dir)
        @test Supervisor.mission_ended(run_dir, anchor)
        record_end = Metrology.record_end(run_dir)
        @test record_end <= cut

        # Heartbeat files left: the driver was killed. Aborted, ended at the
        # record end, the heartbeat files removed, the products computed.
        complete()
        @test state() == ["RUN_ABORTED"]
        @test Metrology.run_end(run_dir) == record_end
        # The products are those of a run that ended at 05:50. The content of
        # the 36 batches of the pre-population ends every 10 min from 00:10
        # to 06:00, and a batch is due when its content end plus 24 h falls
        # within the run: 35 of them at 05:50, all 36 at the horizon.
        due() = count(TelemetryCore.read_table(joinpath(run_dir, "delivery_delay.csv")).Due)
        @test record_end == horizon - Minute(10)
        @test due() == 35

        # A marker beside the heartbeat files, as a settlement by 3.5.0 that
        # was itself killed leaves it, does not change the verdict.
        strand!(heartbeats = true, marker = true)
        complete()
        @test state() == ["RUN_ABORTED"]
        @test Metrology.run_end(run_dir) == record_end
        @test due() == 35

        # A marker with the supervisor's record beside a heartbeat file: the
        # driver had returned and the file could not be removed. The mission
        # phase had ended.
        strand!(heartbeats = true)
        write(joinpath(run_dir, "RUN_POSTPROCESSING"), Supervisor.owner_record())
        complete()
        @test state() == ["RUN_COMPLETE"]
        @test Metrology.run_end(run_dir) == horizon
        @test due() == 36

        # One heartbeat file is evidence enough: a process killed while the
        # driver touched or removed the pair leaves a single file.
        strand!(heartbeats = false)
        touch(joinpath(run_dir, "receiver_alive"))
        complete()
        @test state() == ["RUN_ABORTED"]
        @test due() == 35

        # The same record without heartbeat files, as a tick run made before
        # 2.8.0 leaves it: the profile rule decides, and the run is complete.
        strand!(heartbeats = false)
        complete()
        @test state() == ["RUN_COMPLETE"]
        @test Metrology.run_end(run_dir) == horizon
        @test due() == 36

        # A directory that 3.5.0 settled as complete with the heartbeat files
        # left is not stranded; with RUN_ACTIVE in place of RUN_COMPLETE it
        # is settled again, as aborted.
        foreach(name -> touch(joinpath(run_dir, name)), Supervisor.HEARTBEAT_FILES)
        @test_throws ArgumentError complete()
        rm(joinpath(run_dir, "RUN_COMPLETE"))
        touch(joinpath(run_dir, "RUN_ACTIVE"))
        complete()
        @test state() == ["RUN_ABORTED"]
        @test Metrology.run_end(run_dir) == record_end
        @test due() == 35

        # A marker without heartbeat files decides alone. With the profile
        # cut 20 min before the horizon, outside the 14.4 min the profile
        # rule allows, the mission phase had ended all the same, for an
        # empty marker and for one with the supervisor's record; without the
        # marker the same record is that of an interrupted run.
        function cut_profile!()
            lines = readlines(profile)
            col = findfirst(==("SimTime"), split(lines[1], ','))
            kept = [
                l for l in lines[2:end] if
                DateTime(split(l, ',')[col]) <= horizon - Minute(20)
            ]
            write(profile, join([lines[1]; kept], '\n') * '\n')
            return nothing
        end
        for record in ("", Supervisor.owner_record())
            strand!(heartbeats = false)
            cut_profile!()
            write(joinpath(run_dir, "RUN_POSTPROCESSING"), record)
            @test !Supervisor.mission_ended(run_dir, anchor)
            complete()
            @test state() == ["RUN_COMPLETE"]
            @test Metrology.run_end(run_dir) == horizon
            @test due() == 36
        end
        strand!(heartbeats = false)
        cut_profile!()
        complete()
        @test state() == ["RUN_ABORTED"]
        @test due() == 35

        # A clock anchor that cannot be read, as a process stopped while
        # writing it leaves it, counts as absent: the profile rule does not
        # apply, and without marker or heartbeat file the run is settled as
        # aborted.
        for text in ("", "mode = \"tick\"\nwall_ep", "mode = \"tick\"\n")
            strand!(heartbeats = false)
            write(joinpath(run_dir, "clock_anchor.toml"), text)
            @test_throws "clock_anchor.toml in $run_dir cannot be read" TelemetryCore.load_clock_anchor(
                run_dir,
            )
            complete()
            @test state() == ["RUN_ABORTED"]
        end

        # A write dated ahead of this clock refuses a settlement that is not
        # forced, whatever the idle time asked for: the clocks of the writer
        # and of the caller differ. The directory stays as it was.
        strand!(heartbeats = false)
        ahead = time() + 3600
        file = Base.Filesystem.open(profile, Base.Filesystem.JL_O_WRONLY)
        try
            Base.Filesystem.futime(file, ahead, ahead)
        finally
            close(file)
        end
        @test_throws "ahead of the clock of this process" Supervisor.complete_run(
            run_id;
            idle_sec = 0.0,
            orig_stdout = devnull,
            data_root = root,
        )
        @test state() == ["RUN_ACTIVE"]
        # File times and the clock of the process are not read from one
        # source, and a file written a moment ago can be dated a fraction of
        # a second ahead. Within one second a write counts as one of this
        # moment: the idle rule refuses it as written 0 s ago, and from two
        # seconds on it is a write dated ahead.
        for (lead, message) in (
            (0.5, "was written to 0 s ago"),
            (2.25, "holds a write dated 2 s ahead of the clock of this process"),
        )
            strand!(heartbeats = false)
            dated = time() + lead
            file = Base.Filesystem.open(profile, Base.Filesystem.JL_O_WRONLY)
            try
                Base.Filesystem.futime(file, dated, dated)
            finally
                close(file)
            end
            @test_throws message Supervisor.complete_run(
                run_id;
                orig_stdout = devnull,
                data_root = root,
            )
            @test state() == ["RUN_ACTIVE"]
        end
        # With no idle time asked for, a write dated half a second ahead is a
        # write of this moment and the directory is settled: complete, since
        # the profile ends within 1 % of the mission span of the horizon.
        strand!(heartbeats = false)
        dated = time() + 0.5
        file = Base.Filesystem.open(profile, Base.Filesystem.JL_O_WRONLY)
        try
            Base.Filesystem.futime(file, dated, dated)
        finally
            close(file)
        end
        with_logger(NullLogger()) do
            Supervisor.complete_run(
                run_id;
                idle_sec = 0.0,
                orig_stdout = devnull,
                data_root = root,
            )
        end
        @test state() == ["RUN_COMPLETE"]

        # Another process takes the directory while the settlement
        # post-processes it: the stream the settlement prints its stages to
        # writes a foreign record into RUN_ACTIVE. The settlement leaves the
        # directory as it stands and says so; it reports no settled run. So
        # for a mission phase that did not end and for one that did.
        taken = sprint(
            io -> TOML.print(
                io,
                Dict{String,Any}("host" => gethostname(), "pid" => getpid() + 1),
            ),
        )
        log_path = joinpath(run_dir, "supervisor.log")
        for (heartbeats, left) in (
            (true, ["RUN_ACTIVE", "emitter_alive", "receiver_alive"]),
            (false, ["RUN_ACTIVE", "RUN_POSTPROCESSING"]),
        )
            strand!(heartbeats = heartbeats)
            before = filesize(log_path)
            stream = TakingStream(joinpath(run_dir, "RUN_ACTIVE"), taken, false)
            with_logger(NullLogger()) do
                Supervisor.complete_run(
                    run_id;
                    force = true,
                    orig_stdout = stream,
                    data_root = root,
                )
            end
            @test stream.taken
            @test state() == left
            @test read(joinpath(run_dir, "RUN_ACTIVE"), String) == taken
            added = String(read(log_path)[(before+1):end])
            @test occursin(
                "Another process took the directory during the settlement",
                added,
            )
            @test !occursin("ettled as", added)
        end
        # The supervisor ends while the settlement post-processes: the stream
        # places the terminal sentinel of the supervisor, the one the
        # settlement is not about to write. The settlement withdraws its own
        # and says so; it reports no settled run. So for a mission phase
        # that did not end and for one that did.
        for (heartbeats, other) in ((true, "RUN_COMPLETE"), (false, "RUN_ABORTED"))
            strand!(heartbeats = heartbeats)
            before = filesize(log_path)
            stream = TakingStream(joinpath(run_dir, other), "", false)
            with_logger(NullLogger()) do
                Supervisor.complete_run(
                    run_id;
                    force = true,
                    orig_stdout = stream,
                    data_root = root,
                )
            end
            @test stream.taken
            @test state() == [other]
            added = String(read(log_path)[(before+1):end])
            @test occursin("the settlement has withdrawn its own", added)
            @test occursin(
                "The other terminal sentinel appeared while the directory was settled",
                added,
            )
            @test !occursin("Another process left", added)
            @test !occursin("The supervisor of this run ended", added)
            @test !occursin("ettled as", added)
        end
        # Events inside the judgment of a settlement, placed by an idle time
        # whose comparison acts first. The record of a supervisor appears in
        # the marker after the directory was found stranded: the settlement
        # refuses and writes nothing.
        elsewhere = sprint(
            io -> TOML.print(
                io,
                Dict{String,Any}("host" => gethostname() * "-elsewhere", "pid" => getpid()),
            ),
        )
        marker = joinpath(run_dir, "RUN_POSTPROCESSING")
        strand!(heartbeats = true)
        before = filesize(log_path)
        @test_throws "ended its mission phase while the directory was judged" Supervisor.complete_run(
            run_id;
            idle_sec = Interleaving(() -> write(marker, elsewhere)),
            orig_stdout = devnull,
            data_root = root,
        )
        @test state() ==
              ["RUN_ACTIVE", "RUN_POSTPROCESSING", "emitter_alive", "receiver_alive"]
        @test read(joinpath(run_dir, "RUN_ACTIVE"), String) == ""
        @test read(marker, String) == elsewhere
        @test filesize(log_path) == before
        # The supervisor ends its post-processing inside the judgment: the
        # directory is no longer stranded, and the settlement refuses it. The
        # record of the supervisor stood in the marker when the directory was
        # found stranded, and the profile, cut 20 min before the horizon,
        # would have had the settlement write the tables of an interrupted
        # run under the RUN_COMPLETE of the supervisor.
        strand!(heartbeats = false)
        cut_profile!()
        write(marker, elsewhere)
        before = filesize(log_path)
        @test_throws "is no longer stranded" Supervisor.complete_run(
            run_id;
            idle_sec = Interleaving(() -> Supervisor.finish_supervised!(run_dir, true)),
            orig_stdout = devnull,
            data_root = root,
        )
        @test state() == ["RUN_COMPLETE"]
        @test !isfile(joinpath(run_dir, "delivery_delay.csv"))
        @test filesize(log_path) == before
        # Each condition of the stranded test refuses by itself: a terminal
        # sentinel placed, or the sentinel of the owner removed, inside the
        # judgment. Nothing else changes in the directory.
        for (change, left) in (
            (() -> touch(joinpath(run_dir, "RUN_ABORTED")), ["RUN_ABORTED", "RUN_ACTIVE"]),
            (
                () -> touch(joinpath(run_dir, "RUN_COMPLETE")),
                ["RUN_ACTIVE", "RUN_COMPLETE"],
            ),
            (() -> rm(joinpath(run_dir, "RUN_ACTIVE")), String[]),
        )
            strand!(heartbeats = false)
            unchanged = filesize(log_path)
            @test_throws "is no longer stranded" Supervisor.complete_run(
                run_id;
                idle_sec = Interleaving(change),
                orig_stdout = devnull,
                data_root = root,
            )
            @test state() == left
            @test !isfile(joinpath(run_dir, "delivery_delay.csv"))
            @test filesize(log_path) == unchanged
        end
        # A sentinel this process may neither read nor write names no owner
        # and stops a forced settlement where it takes the directory, with
        # the error of the system; nothing is written before. (Skipped where
        # the system does not deny it: on Windows, and for the superuser.)
        strand!(heartbeats = false)
        closed = joinpath(run_dir, "RUN_ACTIVE")
        chmod(closed, 0o000)
        refused = try
            read(closed)
            false
        catch e
            e isa SystemError
        end
        if refused
            unchanged = filesize(log_path)
            @test_throws SystemError Supervisor.complete_run(
                run_id;
                force = true,
                orig_stdout = devnull,
                data_root = root,
            )
            @test state() == ["RUN_ACTIVE"]
            @test filesize(log_path) == unchanged
        else
            @info "A sentinel that cannot be written: skipped, the permission bits do not deny it here."
        end
        chmod(closed, 0o600)
    end
end

@testset "A living owner holds its run directory" begin
    # Liveness of a process ID: this process, an ID no host has, and IDs
    # outside the positive range of a C int.
    @test Supervisor.process_alive(getpid())
    @test !Supervisor.process_alive(typemax(Int32))
    @test !Supervisor.process_alive(0)
    @test !Supervisor.process_alive(-1)
    @test !Supervisor.process_alive(Int64(typemax(Int32)) + 1)

    # The owner recorded in RUN_ACTIVE, by the content of the sentinel.
    mktempdir() do dir
        sentinel = joinpath(dir, "RUN_ACTIVE")
        @test Supervisor.run_owner(dir) === nothing
        for (text, expected) in (
            ("", nothing),
            (Supervisor.owner_record(), (; host = gethostname(), pid = getpid())),
            ("host = \"alpha\"\npid = 4242\n", (; host = "alpha", pid = 4242)),
            ("pid = 0\nhost = \"alpha\"\n", nothing),
            ("pid = \"12\"\nhost = \"alpha\"\n", nothing),
            ("host = \"alpha\"\npid = true\n", nothing),
            ("host = \"alpha\"\n", nothing),
            ("][", nothing),
            (
                "host = \"alpha\"\npid = 9223372036854775807\n",
                (; host = "alpha", pid = typemax(Int)),
            ),
            ("host = \"alpha\"\npid = 9223372036854775808\n", nothing),
            ("host = \"alpha\"\npid = 0xffffffffffffffff\n", nothing),
            ("host = \"alpha\"\npid = 1180591620717411303424\n", nothing),
        )
            write(sentinel, text)
            @test Supervisor.run_owner(dir) == expected
        end
        # A sentinel this process may not read names no owner. (Skipped
        # where the system does not deny the read: on Windows, and for the
        # superuser.)
        write(sentinel, Supervisor.owner_record())
        chmod(sentinel, 0o000)
        denied = try
            read(sentinel)
            false
        catch e
            e isa SystemError
        end
        if denied
            @test Supervisor.run_owner(dir) === nothing
            @test !Supervisor.held_by_another(dir)
        else
            @info "A sentinel that cannot be read: skipped, the permission bits do not deny the read here."
        end
        chmod(sentinel, 0o600)
    end

    # The newest write anywhere under the directory, subdirectories included.
    mktempdir() do dir
        @test Supervisor.newest_write(dir) == 0.0
        write(joinpath(dir, "a"), "a")
        sleep(2.1)
        mkdir(joinpath(dir, "sub"))
        write(joinpath(dir, "sub", "b"), "b")
        @test Supervisor.newest_write(dir) == mtime(joinpath(dir, "sub", "b"))
        @test Supervisor.newest_write(dir) > mtime(joinpath(dir, "a"))
        # A subdirectory that is a symbolic link is followed: a file written
        # through it is a write of the tree. (Skipped where the system
        # refuses the link, as Windows does without the privilege.)
        mktempdir() do elsewhere
            linked = try
                symlink(elsewhere, joinpath(dir, "linked"))
                true
            catch e
                e isa Base.IOError || rethrow()
                false
            end
            if linked
                # The file is rewritten in place after the wait: its own time
                # moves, the time of its directory, all a walk that stops at
                # the link would see, does not.
                write(joinpath(elsewhere, "c"), "c")
                sleep(2.1)
                write(joinpath(elsewhere, "c"), "cc")
                @test mtime(joinpath(elsewhere, "c")) > mtime(elsewhere)
                @test Supervisor.newest_write(dir) == mtime(joinpath(elsewhere, "c"))
                @test Supervisor.newest_write(dir) > mtime(joinpath(dir, "sub", "b"))
            else
                @info "newest_write through a linked directory: skipped, no symbolic link here."
            end
        end
    end
    # Links that lead back into the tree: every directory is read once, and
    # the walk ends. The targets are absolute paths, which Windows links as
    # junctions. A path that is not there holds no write.
    mktempdir() do dir
        write(joinpath(dir, "a"), "a")
        mkdir(joinpath(dir, "sub"))
        write(joinpath(dir, "sub", "b"), "b")
        newest = max(mtime(joinpath(dir, "a")), mtime(joinpath(dir, "sub", "b")))
        linked = try
            symlink(dir, joinpath(dir, "loop"))
            symlink(dir, joinpath(dir, "again"))
            symlink(dir, joinpath(dir, "sub", "up"))
            true
        catch e
            e isa Base.IOError || rethrow()
            false
        end
        if linked
            @test Supervisor.newest_write(dir) == newest
        else
            @info "newest_write over links back into the tree: skipped, no symbolic link here."
        end
        @test Supervisor.newest_write(joinpath(dir, "absent")) == 0.0
    end
    # A link to itself and a link to a missing target resolve to nothing and
    # hold no write.
    if !Sys.iswindows()
        mktempdir() do dir
            write(joinpath(dir, "a"), "a")
            symlink("me", joinpath(dir, "me"))
            symlink("nowhere", joinpath(dir, "dangling"))
            @test Supervisor.newest_write(dir) == mtime(joinpath(dir, "a"))
        end
    end

    # Refusals of complete_run by the owner record, on a run directory
    # without RUN_COMPLETE.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        run_id = "TEST_RUN_owner_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        rm(joinpath(run_dir, "RUN_COMPLETE"))
        sentinel = joinpath(run_dir, "RUN_ACTIVE")
        complete(;
            force::Bool = false,
            idle_sec::Float64 = Supervisor.STRANDED_IDLE_SEC,
            logger = NullLogger(),
        ) = with_logger(logger) do
            Supervisor.complete_run(
                run_id;
                force = force,
                idle_sec = idle_sec,
                orig_stdout = devnull,
                data_root = root,
            )
        end
        refused(; kwargs...) =
            try
                complete(; kwargs...)
                nothing
            catch e
                e isa ArgumentError || rethrow()
                e.msg
            end
        refusal(text) = begin
            write(sentinel, text)
            refused()
        end
        unsettled() =
            isfile(sentinel) &&
            !isfile(joinpath(run_dir, "RUN_COMPLETE")) &&
            !isfile(joinpath(run_dir, "RUN_ABORTED"))
        # A process that is alive on this host holds the directory.
        message = refusal(Supervisor.owner_record())
        @test message !== nothing &&
              occursin("is held by this process ($(getpid()))", message)
        @test unsettled()
        # Another process of this host that is alive holds it as well.
        child = run(`$(Base.julia_cmd()) --startup-file=no -e "sleep(60)"`; wait = false)
        try
            message = refusal("host = \"$(gethostname())\"\npid = $(getpid(child))\n")
            @test message !== nothing && occursin(
                "is held by process $(getpid(child)) on this host, which is alive",
                message,
            )
            @test unsettled()
        finally
            kill(child)
        end
        # No such process on this host, another host, no owner, no record: the
        # idle rule refuses a directory written to a moment ago, whoever its
        # recorded owner.
        for text in (
            "host = \"$(gethostname())\"\npid = $(typemax(Int32))\n",
            "host = \"$(gethostname())-elsewhere\"\npid = $(getpid())\n",
            "",
            "][",
        )
            message = refusal(text)
            @test message !== nothing &&
                  occursin("was written to", message) &&
                  !occursin("is held by", message)
            @test unsettled()
        end
        # A negative limit is no limit.
        @test_throws "idle_sec" Supervisor.complete_run(
            run_id;
            idle_sec = -1.0,
            orig_stdout = devnull,
            data_root = root,
        )
        # A snapshot that cannot be read is found before the owner is
        # judged and leaves the sentinel as found, even under force.
        snapshot = joinpath(run_dir, "config_snapshot.toml")
        saved = read(snapshot)
        write(snapshot, "not a = [snapshot")
        message = refusal(Supervisor.owner_record())
        @test message !== nothing && !occursin("is held by", message)
        @test read(sentinel, String) == Supervisor.owner_record()
        @test unsettled()
        @test_throws ArgumentError complete(; force = true)
        @test read(sentinel, String) == Supervisor.owner_record()
        write(snapshot, saved)
        # A wall deadline that has not passed: the run may be live, and the
        # settlement is refused, with force as without.
        anchor_path = joinpath(run_dir, "clock_anchor.toml")
        saved_anchor = read(anchor_path, String)
        write(anchor_path, saved_anchor * "deadline_wall = \"$(now() + Hour(1))\"\n")
        write(sentinel, "")
        for force in (false, true)
            message = refused(; force = force, idle_sec = 0.0)
            @test message !== nothing && occursin("has not passed", message)
            @test unsettled()
        end
        write(anchor_path, saved_anchor)
        # A profile that cannot be read is found before the directory is
        # taken: the sentinel stays as it was found. (Where the permission
        # bits bind: not on Windows, not for the superuser.)
        if removal_blocked()
            profile = joinpath(run_dir, "mission_profile.csv")
            write(sentinel, "")
            try
                chmod(profile, 0o000)
                @test_throws SystemError complete(; idle_sec = 0.0)
                @test read(sentinel, String) == ""
                @test unsettled()
            finally
                chmod(profile, 0o644)
            end
        end
        # An owner of this host that is gone, and no wait asked: the
        # settlement runs without force and holds the directory under its own
        # record while it works. A link that leads back into the directory
        # does not stop the scan of its tree.
        write(sentinel, "host = \"$(gethostname())\"\npid = $(typemax(Int32))\n")
        looped = try
            symlink(run_dir, joinpath(run_dir, "loop"))
            true
        catch e
            e isa Base.IOError || rethrow()
            false
        end
        probe = FileProbeLogger(sentinel)
        @test complete(; idle_sec = 0.0, logger = probe) == run_dir
        @test probe.seen[] == Supervisor.owner_record()
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test !isfile(joinpath(run_dir, "RUN_ABORTED"))
        @test !isfile(sentinel)
        looped && rm(joinpath(run_dir, "loop"))
        # The idle rule without an owner: every file directly in the
        # directory is older than the limit.
        rm(joinpath(run_dir, "RUN_COMPLETE"))
        write(sentinel, "")
        sleep(3.5)
        # The newest file of the tree is younger than the limit, although
        # no file directly in the directory is.
        fresh = joinpath(run_dir, "ground", "fresh.tmp")
        write(fresh, "x")
        message = refused(; idle_sec = 3.0)
        @test message !== nothing && occursin("was written to", message)
        @test unsettled()
        # Once the newest file is older than the limit the settlement runs.
        rm(fresh)
        @test complete(; idle_sec = 3.0) == run_dir
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test !isfile(joinpath(run_dir, "RUN_ABORTED"))
        @test !isfile(sentinel)
        # With force the caller vouches that no supervisor runs: a record
        # that names a living process of this host, here this one, does not
        # stop the settlement.
        rm(joinpath(run_dir, "RUN_COMPLETE"))
        write(sentinel, Supervisor.owner_record())
        message = refused()
        @test message !== nothing &&
              occursin("is held by this process ($(getpid()))", message)
        @test complete(; force = true) == run_dir
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test !isfile(joinpath(run_dir, "RUN_ABORTED"))
        @test !isfile(sentinel)
    end

    # The sentinel of a running mission names its supervisor: a paced run of
    # two seconds, the sentinel polled while it runs.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.load_config(scenario)
        sim = cfg["simulation"]
        sim["mode"] = "wall"
        delete!(sim, "mission_days")
        sim["speed_up"] = 43200.0
        sim["mission_wall_seconds"] = 2.0
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        run_id = "TEST_RUN_owner_paced_pid$(getpid())"
        path = joinpath(TelemetryCore.run_directory(run_id, root), "RUN_ACTIVE")
        seen = Ref("")
        marker = FileProbeLogger(
            joinpath(TelemetryCore.run_directory(run_id, root), "RUN_POSTPROCESSING"),
        )
        done = Ref(false)
        watcher = @async while !done[]
            text = isfile(path) ? read(path, String) : ""
            isempty(text) || (seen[] = text)
            sleep(0.02)
        end
        run_dir = try
            with_logger(marker) do
                Supervisor.run_mission(
                    cfg;
                    run_id = run_id,
                    orig_stdout = devnull,
                    figures = false,
                    data_root = root,
                )
            end
        finally
            done[] = true
            wait(watcher)
        end
        @test seen[] == Supervisor.owner_record()
        # The marker of the post-processing phase carries the same record.
        @test marker.seen[] == Supervisor.owner_record()
        @test !isfile(joinpath(run_dir, "RUN_ACTIVE"))
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
    end
end

@testset "A settlement forced on a run that is alive" begin
    # deterministic_1d on the tick clock in this task; a watcher task forces a
    # settlement once the mission phase is under way. The settlement closes
    # the directory as RUN_ABORTED. When its mission phase ends, the
    # supervisor withdraws that sentinel, names the settlement in its log and
    # post-processes the run as it ended it: its tables are those of a twin
    # that nobody settled. The rows the settlement added to the hole feed
    # stay, and its tables are kept as copies.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        sentinels(dir) = filter(
            name -> startswith(name, "RUN_") || endswith(name, "_alive"),
            readdir(dir),
        )
        profile_rows(dir) = begin
            path = joinpath(dir, "mission_profile.csv")
            isfile(path) ? countlines(path) - 1 : 0
        end
        function mission(run_id; settle_after_rows = nothing)
            cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
            cfg["post_processing"] =
                Dict{String,Any}("session_figures" => false, "state_raster" => false)
            run_dir = TelemetryCore.run_directory(run_id, root)
            seen = Ref{Any}(nothing)
            # The watcher ends with the mission: a run that never holds the
            # rows asked for fails the assertions below instead of waiting.
            over = Ref(false)
            watcher = @async begin
                settle_after_rows === nothing && return
                while !over[] && !(
                    isfile(joinpath(run_dir, "emitter_alive")) &&
                    profile_rows(run_dir) >= settle_after_rows
                )
                    yield()
                end
                over[] && return
                with_logger(NullLogger()) do
                    Supervisor.complete_run(
                        run_id;
                        force = true,
                        orig_stdout = devnull,
                        data_root = root,
                    )
                end
                seen[] = sentinels(run_dir)
            end
            try
                with_logger(NullLogger()) do
                    Supervisor.run_mission(
                        cfg;
                        run_id = run_id,
                        orig_stdout = devnull,
                        figures = false,
                        data_root = root,
                    )
                end
            finally
                over[] = true
            end
            wait(watcher)
            return run_dir, seen[]
        end
        twin, _ = mission("TEST_RUN_unsettled_twin_pid$(getpid())")
        live, after_settlement =
            mission("TEST_RUN_settled_alive_pid$(getpid())"; settle_after_rows = 40)
        @test after_settlement == ["RUN_ABORTED"]
        @test sentinels(live) == sentinels(twin) == ["RUN_COMPLETE"]
        horizon = TelemetryCore.mission_end(TelemetryCore.load_run_config(live))
        @test Metrology.run_end(live) == horizon
        due(dir) = count(TelemetryCore.read_table(joinpath(dir, "delivery_delay.csv")).Due)
        @test due(live) == due(twin) == 36
        for name in ("delivery_delay.csv", "alert_latency.csv")
            @test read(joinpath(live, name)) == read(joinpath(twin, name))
        end
        @test isfile(joinpath(live, "delivery_delay#1.csv"))
        @test !isfile(joinpath(twin, "delivery_delay#1.csv"))
        holes(dir) = readlines(joinpath(dir, "holes.csv"))
        @test !isempty(setdiff(holes(live), holes(twin)))
        @test isempty(setdiff(holes(twin), holes(live)))
        log = read(joinpath(live, "supervisor.log"), String)
        @test occursin("settled as RUN_ABORTED", log)
        @test occursin("A settlement took this directory while its run was alive", log)
        @test !occursin("[Error]", log)
        @test !occursin(
            "A settlement took this directory",
            read(joinpath(twin, "supervisor.log"), String),
        )
    end
end

@testset "The mission phase ends under the record the supervisor wrote" begin
    # execute_mission! hands the record of its caller to the reclaim. A
    # supervisor whose host was renamed after it took the directory finds its
    # own record in RUN_ACTIVE: it warns of no settlement, leaves RUN_ACTIVE
    # as it wrote it and writes that record into the marker.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        plan = with_logger(NullLogger()) do
            Supervisor.mission_plan(cfg; run_id = "TEST_RUN_owner_pid$(getpid())")
        end
        run_dir = TelemetryCore.setup_run_dir(plan.run_id; cfg = plan.cfg, data_root = root)
        renamed = sprint(
            io -> TOML.print(
                io,
                Dict{String,Any}("host" => gethostname() * "-before", "pid" => getpid()),
            ),
        )
        write(joinpath(run_dir, "RUN_ACTIVE"), renamed)
        logs = Test.TestLogger(min_level = Logging.Warn)
        with_logger(logs) do
            Supervisor.execute_mission!(
                plan,
                run_dir,
                devnull;
                figures = false,
                owner = renamed,
            )
        end
        @test !any(r -> occursin("A settlement", string(r.message)), logs.logs)
        @test read(joinpath(run_dir, "RUN_ACTIVE"), String) == renamed
        @test read(joinpath(run_dir, "RUN_POSTPROCESSING"), String) == renamed
        @test !isfile(joinpath(run_dir, "RUN_ABORTED"))
    end
end

@testset "Terminal sentinels of a run directory" begin
    state(dir) = sort(readdir(dir))
    # The supervisor's verdict stands alone, whatever else the directory held.
    mktempdir() do dir
        foreach(
            name -> touch(joinpath(dir, name)),
            (
                "RUN_ABORTED",
                "RUN_ACTIVE",
                "RUN_POSTPROCESSING",
                "emitter_alive",
                "receiver_alive",
            ),
        )
        Supervisor.finish_supervised!(dir, true)
        @test state(dir) == ["RUN_COMPLETE"]
    end
    mktempdir() do dir
        foreach(name -> touch(joinpath(dir, name)), ("RUN_COMPLETE", "RUN_ACTIVE"))
        Supervisor.finish_supervised!(dir, false)
        @test state(dir) == ["RUN_ABORTED"]
    end
    # A settlement writes its verdict and removes the working sentinels.
    for (ended, verdict) in ((true, "RUN_COMPLETE"), (false, "RUN_ABORTED"))
        mktempdir() do dir
            foreach(
                name -> touch(joinpath(dir, name)),
                ("RUN_ACTIVE", "RUN_POSTPROCESSING", "emitter_alive"),
            )
            Supervisor.finish_settlement!(dir, ended)
            @test state(dir) == [verdict]
        end
    end
    # A supervisor that ended while a forced settlement ran has the last
    # word: the settlement withdraws its own sentinel and leaves the other.
    for (ended, standing) in ((false, "RUN_COMPLETE"), (true, "RUN_ABORTED"))
        mktempdir() do dir
            touch(joinpath(dir, standing))
            Supervisor.finish_settlement!(dir, ended)
            @test state(dir) == [standing]
        end
    end
    # A settlement acts only while RUN_ACTIVE does not name another process.
    # Under the record of another process of this host, or of this process
    # ID on another host, it leaves the directory as it stands and says so;
    # under its own record it settles.
    record(host, pid) =
        sprint(io -> TOML.print(io, Dict{String,Any}("host" => host, "pid" => pid)))
    foreign = record(gethostname(), getpid() + 1)
    for taken in (foreign, record(gethostname() * "-other", getpid())),
        ended in (true, false)

        mktempdir() do dir
            write(joinpath(dir, "RUN_ACTIVE"), taken)
            foreach(
                name -> touch(joinpath(dir, name)),
                ("RUN_POSTPROCESSING", "emitter_alive"),
            )
            @test_logs (:warn, r"Another process took the directory during the settlement") Supervisor.finish_settlement!(
                dir,
                ended,
            )
            @test state(dir) == ["RUN_ACTIVE", "RUN_POSTPROCESSING", "emitter_alive"]
            @test read(joinpath(dir, "RUN_ACTIVE"), String) == taken
        end
    end
    for (ended, verdict) in ((true, "RUN_COMPLETE"), (false, "RUN_ABORTED"))
        mktempdir() do dir
            write(joinpath(dir, "RUN_ACTIVE"), Supervisor.owner_record())
            touch(joinpath(dir, "RUN_POSTPROCESSING"))
            @test_logs Supervisor.finish_settlement!(dir, ended)
            @test state(dir) == [verdict]
        end
    end
    # The end of the mission phase of a supervisor. In a directory nobody
    # else touched it leaves its record in the marker and nothing else, with
    # or without RUN_ACTIVE, and says nothing.
    own = (; host = gethostname(), pid = getpid())
    for held in (true, false)
        mktempdir() do dir
            held && write(joinpath(dir, "RUN_ACTIVE"), Supervisor.owner_record())
            @test_logs Supervisor.reclaim_run!(dir)
            @test state(dir) ==
                  (held ? ["RUN_ACTIVE", "RUN_POSTPROCESSING"] : ["RUN_POSTPROCESSING"])
            @test read(joinpath(dir, "RUN_POSTPROCESSING"), String) ==
                  Supervisor.owner_record()
        end
    end
    # A terminal sentinel found there is that of a settlement which took the
    # run for dead: it is withdrawn, RUN_ACTIVE is written under this
    # process, and the run is not an interrupted one. The same where a
    # settlement still holds the directory under its record.
    for placed in ("RUN_ABORTED", "RUN_COMPLETE", "RUN_ACTIVE")
        mktempdir() do dir
            if placed == "RUN_ACTIVE"
                write(joinpath(dir, placed), foreign)
            else
                touch(joinpath(dir, placed))
            end
            message =
                placed == "RUN_ACTIVE" ?
                r"A settlement holds this directory while its run is alive" :
                r"A settlement took this directory while its run was alive"
            @test_logs (:warn, message) Supervisor.reclaim_run!(dir)
            @test state(dir) == ["RUN_ACTIVE", "RUN_POSTPROCESSING"]
            @test Supervisor.run_owner(dir) == own
            @test !Metrology.interrupted(dir)
        end
    end
    # A process is no stranger to a directory it took under another host
    # name: the record it wrote is the one compared, by the supervisor and by
    # a settlement. Compared with the name the host has now, the same
    # directory is another's.
    renamed = record(gethostname() * "-before", getpid())
    mktempdir() do dir
        write(joinpath(dir, "RUN_ACTIVE"), renamed)
        @test_logs Supervisor.reclaim_run!(dir, renamed)
        @test state(dir) == ["RUN_ACTIVE", "RUN_POSTPROCESSING"]
        @test read(joinpath(dir, "RUN_ACTIVE"), String) == renamed
        @test read(joinpath(dir, "RUN_POSTPROCESSING"), String) == renamed
        @test Supervisor.finish_settlement!(dir, true, renamed) === :settled
        @test state(dir) == ["RUN_COMPLETE"]
    end
    mktempdir() do dir
        write(joinpath(dir, "RUN_ACTIVE"), renamed)
        @test_logs (:warn, r"A settlement holds this directory") Supervisor.reclaim_run!(
            dir,
        )
    end
    # What a settlement reports of its end: settled, its sentinel withdrawn
    # under the other one, or the directory left to another process.
    mktempdir() do dir
        write(joinpath(dir, "RUN_ACTIVE"), Supervisor.owner_record())
        @test Supervisor.finish_settlement!(dir, false) === :settled
        @test state(dir) == ["RUN_ABORTED"]
    end
    mktempdir() do dir
        touch(joinpath(dir, "RUN_COMPLETE"))
        @test Supervisor.finish_settlement!(dir, false) === :withdrawn
        @test state(dir) == ["RUN_COMPLETE"]
    end
    mktempdir() do dir
        write(joinpath(dir, "RUN_ACTIVE"), foreign)
        left = with_logger(NullLogger()) do
            Supervisor.finish_settlement!(dir, false)
        end
        @test left === :left
        @test state(dir) == ["RUN_ACTIVE"]
    end
    # A text that names no owner is refused before anything is written: no
    # marker, no sentinel, and RUN_ACTIVE as it stood. So whether or not the
    # directory holds a RUN_ACTIVE.
    for text in (
        "x = ",
        "host = \"a\"\n",
        "host = \"a\"\npid = true\n",
        "host = \"a\"\npid = 0\n",
        "host = \"a\"\npid = 9223372036854775808\n",
        "",
    )
        mktempdir() do dir
            write(joinpath(dir, "RUN_ACTIVE"), foreign)
            @test_throws "[RUN] Not an owner record" Supervisor.reclaim_run!(dir, text)
            @test_throws "[RUN] Not an owner record" Supervisor.finish_settlement!(
                dir,
                false,
                text,
            )
            @test state(dir) == ["RUN_ACTIVE"]
            @test read(joinpath(dir, "RUN_ACTIVE"), String) == foreign
        end
        mktempdir() do dir
            @test_throws "[RUN] Not an owner record" Supervisor.reclaim_run!(dir, text)
            @test_throws "[RUN] Not an owner record" Supervisor.held_by_another(dir, text)
            @test isempty(readdir(dir))
        end
    end

    if removal_blocked()
        # Heartbeat files that cannot be removed are reported and left.
        mktempdir() do dir
            foreach(name -> touch(joinpath(dir, name)), Supervisor.HEARTBEAT_FILES)
            try
                chmod(dir, 0o555)
                logs = Test.TestLogger(min_level = Logging.Warn)
                result = with_logger(logs) do
                    Supervisor.remove_heartbeats(dir)
                end
                @test result === nothing
                @test count(
                    r ->
                        r.level == Logging.Warn &&
                        occursin(r"could not be removed", string(r.message)),
                    logs.logs,
                ) == 2
                @test all(name -> isfile(joinpath(dir, name)), Supervisor.HEARTBEAT_FILES)
            finally
                chmod(dir, 0o755)
            end
        end
        # A directory that cannot be read fails the scan of the tree.
        mktempdir() do dir
            sub = joinpath(dir, "sub")
            mkdir(sub)
            write(joinpath(sub, "f"), "x")
            try
                chmod(sub, 0o000)
                @test_throws Base.IOError Supervisor.newest_write(dir)
            finally
                chmod(sub, 0o755)
            end
        end
    else
        @info "Removal under a read-only directory: skipped, the permission bits do not forbid a removal here."
    end
end

@testset "Rows of an external series in the provenance" begin
    # The provenance records the rows the reader ingests, as the parser
    # counts them: an empty line is no row, wherever it stands, and a line
    # may end in a carriage return alone.
    mktempdir() do tmp
        eight = join(("$(k),$(k + 5)" for k in 0:7), "\n") * "\n"
        for (i, text) in enumerate((
            "Time,Amplitude\n" * eight,
            "\nTime,Amplitude\n" * eight,
            "Time,Amplitude\n" * eight * "\n\n",
            "Time,Amplitude\n0,5\n1,6\n\n2,7\n3,8\n4,9\n5,10\n6,11\n7,12\n",
            replace("Time,Amplitude\n" * eight, "\n" => "\r"),
            replace("Time,Amplitude\n" * eight, "," => ";"),
        ))
            path = joinpath(tmp, "series_$i.csv")
            write(path, text)
            physics = (;
                external_data_path = path,
                sample_rate = 1.0,
                external_data_columns = String[],
            )
            cfg = with_logger(NullLogger()) do
                Supervisor.stamp_external_provenance!(Dict{String,Any}(), physics, 0.0)
            end
            @test cfg["provenance"]["external_data_rows"] == 8
            @test size(first(VirtualInstrument.read_external_series(path)), 1) == 8
        end
        # A file the parser cannot count is a fault of the file.
        short = joinpath(tmp, "short.csv")
        write(short, "Time,Amplitude\n1\n2,3\n")
        physics = (;
            external_data_path = short,
            sample_rate = 1.0,
            external_data_columns = String[],
        )
        @test_throws "[CONFIG] physics.external_data_path cannot be read as a table ($short)" Supervisor.stamp_external_provenance!(
            Dict{String,Any}(),
            physics,
            0.0,
        )
    end
end

@testset "Coverage of an external series in the log" begin
    # Eight samples three hours apart cover one day of payload.
    mktempdir() do dir
        path = joinpath(dir, "series.csv")
        write(path, "Time,Amplitude\n" * join(("$(k),$(k + 5)" for k in 0:7), "\n") * "\n")
        physics = (;
            external_data_path = path,
            sample_rate = 1 / 10_800,
            external_data_columns = String[],
        )
        function stamped(needed_days)
            logger = Test.TestLogger(; min_level = Logging.Info)
            with_logger(logger) do
                Supervisor.stamp_external_provenance!(
                    Dict{String,Any}(),
                    physics,
                    needed_days,
                )
            end
            return only(logger.logs)
        end
        # A series shorter than the run is padded with zeros.
        record = stamped(2.0)
        message = String(record.message)
        @test record.level == Logging.Warn
        @test occursin(
            "1.0 of the 2.0 days of payload the run needs (initial downtime and mission)",
            message,
        )
        @test occursin(
            "padded with zeros from 1.0 days after the payload origin on",
            message,
        )
        @test !occursin("mission days", message)
        # A series that covers the run is reported at Info level.
        record = stamped(0.5)
        message = String(record.message)
        @test record.level == Logging.Info
        @test occursin("1.0 days of payload at the declared", message)
        @test occursin("(the run needs 0.5, initial downtime and mission)", message)
        @test !occursin("mission days", message)
    end
end

@testset "Command-line form of complete_run" begin
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        run_id = "TEST_RUN_command_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        sentinel(name) = joinpath(run_dir, name)
        state() = filter(
            name -> isfile(sentinel(name)),
            ["RUN_ABORTED", "RUN_ACTIVE", "RUN_COMPLETE", "RUN_POSTPROCESSING"],
        )
        # The sentinels of a supervisor killed during post-processing, RUN_ACTIVE
        # without an owner record.
        function strand!()
            foreach(
                name -> rm(sentinel(name); force = true),
                ("RUN_COMPLETE", "RUN_ABORTED"),
            )
            write(sentinel("RUN_ACTIVE"), "")
            write(sentinel("RUN_POSTPROCESSING"), "")
            return nothing
        end
        # Status, standard output and standard error of one call.
        function command(args; stream = devnull, kwargs...)
            out, err = IOBuffer(), IOBuffer()
            status = with_logger(NullLogger()) do
                Supervisor.complete_run_command(
                    args;
                    out = out,
                    err = err,
                    orig_stdout = stream,
                    data_root = root,
                    kwargs...,
                )
            end
            return status, String(take!(out)), String(take!(err))
        end
        usage = "Usage: julia scripts/postprocessing/complete_run.jl <RUN_ID> [--force]"

        @test Supervisor.COMPLETE_RUN_USAGE == usage

        # Wrong calls end with status 1 and the usage line, before anything is read.
        @test command(String[]) == (1, "", usage * "\n")
        @test command(["A", "B"]) == (1, "", usage * "\n")
        @test command(["--force"]) == (1, "", usage * "\n")
        @test command(["NO_SUCH_RUN", "--frce"]) ==
              (1, "", "Unknown option: --frce\n" * usage * "\n")
        @test command(["NO_SUCH_RUN", "--frce", "--quiet"]) ==
              (1, "", "Unknown option: --frce, --quiet\n" * usage * "\n")
        # A force keyword is no argument of the function: --force alone decides.
        @test_throws MethodError Supervisor.complete_run_command(
            [run_id];
            force = true,
            data_root = root,
        )

        # A directory written to a moment ago is refused without --force.
        strand!()
        @test_throws "was written to" command([run_id])
        @test state() == ["RUN_ACTIVE", "RUN_POSTPROCESSING"]

        @test command([run_id, "--force"]) == (0, "Run settled: $run_dir\n", "")
        @test state() == ["RUN_COMPLETE"]

        # The directory is settled.
        @test_throws "is not stranded" command([run_id, "--force"])

        # The keyword arguments reach complete_run.
        strand!()
        @test command([run_id]; idle_sec = 0.0) == (0, "Run settled: $run_dir\n", "")
        @test state() == ["RUN_COMPLETE"]

        # A settlement that ends as RUN_ABORTED is also status 0: a heartbeat
        # file left in the directory means the driver was killed inside the
        # mission phase.
        strand!()
        touch(sentinel("emitter_alive"))
        @test command([run_id, "--force"]) == (0, "Run settled: $run_dir\n", "")
        @test state() == ["RUN_ABORTED"]
        @test !isfile(sentinel("emitter_alive"))

        # Status 2: another process takes the directory while the settlement
        # post-processes.
        strand!()
        taken = sprint(
            io -> TOML.print(
                io,
                Dict{String,Any}("host" => gethostname(), "pid" => getpid() + 1),
            ),
        )
        stream = TakingStream(sentinel("RUN_ACTIVE"), taken, false)
        @test command([run_id, "--force"]; stream = stream) ==
              (2, "", "Run not settled, another process holds the directory: $run_dir\n")
        @test stream.taken
        @test state() == ["RUN_ACTIVE", "RUN_POSTPROCESSING"]
        @test read(sentinel("RUN_ACTIVE"), String) == taken

        # A snapshot value that the configuration reader refuses stops the
        # settlement before the directory is judged: the plan of the
        # post-processing reads the retention settings. 1e10 h lie beyond the
        # bound of a duration.
        snapshot = sentinel("config_snapshot.toml")
        held = TOML.parsefile(snapshot)
        get!(Dict{String,Any}, held, "retention")["grace_hours"] = 1.0e10
        open(io -> TOML.print(io, held), snapshot, "w")
        strand!()
        @test_throws "[CONFIG] retention.grace_hours = 1.0e10 h is beyond the millisecond grid" command([
            run_id,
            "--force",
        ])
        @test state() == ["RUN_ACTIVE", "RUN_POSTPROCESSING"]
    end
end

@testset "A series the reader refuses stops the run before its directory" begin
    # The series is read before the run directory is made: a refusal leaves
    # the data root empty.
    for (label, text, fragment) in (
        ("beyond", "Amplitude\n1.0\n1e39\n", "beyond the range of Float32"),
        ("text", "Amplitude\n1.0\nabc\n", "must be numeric"),
    )
        mktempdir() do root
            mktempdir() do dir
                series = joinpath(dir, "series.csv")
                write(series, text)
                scenario = joinpath(
                    TelemetryCore.PROJECT_ROOT[],
                    "scenarios",
                    "deterministic_1d.toml",
                )
                cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
                cfg["post_processing"] =
                    Dict{String,Any}("session_figures" => false, "state_raster" => false)
                merge!(
                    cfg["physics"],
                    Dict{String,Any}(
                        "data_source" => "external",
                        "external_data_path" => series,
                    ),
                )
                run_id = "TEST_RUN_refused_$(label)_pid$(getpid())"
                err = try
                    with_logger(NullLogger()) do
                        Supervisor.run_mission(
                            cfg;
                            run_id = run_id,
                            orig_stdout = devnull,
                            figures = false,
                            data_root = root,
                        )
                    end
                    nothing
                catch e
                    e
                end
                @test err isa ArgumentError
                @test startswith(err.msg, "[CONFIG] External data column")
                @test occursin(fragment, err.msg)
                @test !isdir(TelemetryCore.run_directory(run_id, root))
                @test isempty(readdir(root))
            end
        end
    end
end

@testset "A generation gap that ends after the year 9999" begin
    # One mission day of deterministic_1d on the tick clock (it starts at
    # 2035-01-01T06:00:00 after 6 h of initial downtime) with a gap in
    # generation from mission day 0.5 over 7.0e7 h: the emitter logs the end of
    # the gap ahead of the clock, at 2035-01-01T18:00 plus 7.0e7 h, in the year 10 020.
    mktempdir() do root
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        cfg["disruption"] = Dict{String,Any}(
            "events" => Any[Dict{String,Any}(
                "type" => "antenna_repointing",
                "affects" => "generation",
                "start_day" => 0.5,
                "duration_hours" => 7.0e7,
            )],
        )
        run_id = "TEST_RUN_long_gap_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        @test !isfile(joinpath(run_dir, "component_events.csv"))
        # No stage of the post-processing failed.
        assert_clean_run(run_dir)
        events = TelemetryCore.read_table(joinpath(run_dir, "events_tx.csv"))
        gap = events[events.Batch .== "SCHEDULED", :]
        @test gap.Event == ["gap_start", "gap_end"]
        @test gap.SimTime ==
              [DateTime(2035, 1, 1, 18), DateTime(2035, 1, 1, 18) + Hour(70_000_000)]
        # The table is written with the whole year.
        @test "10020-07-25T10:00:00.0,SCHEDULED,gap_end" in
              readlines(joinpath(run_dir, "events_tx.csv"))
        # The gap table, rebuilt from the transmit log, and the hole feed, written
        # live by the emitter, hold the same gap (rows 259 201 to 1 008 000 259 200).
        resume = DateTime(2035, 1, 1, 18) + Hour(70_000_000)
        for name in (joinpath("masks", "gaps.csv"), "holes.csv")
            table = TelemetryCore.read_table(joinpath(run_dir, name))
            row = only(eachrow(table[table.Cause .== "scheduled", :]))
            @test row.RowFirst == 259_201
            @test row.RowLast == 1_008_000_259_200
            @test row.ContentStart == DateTime(2035, 1, 1, 18)
            @test row.ContentEnd == resume
        end
        @test isempty(Masks.hole_feed_excess(run_dir))
    end
end

@testset "A run whose record leaves the years 0000 to 9999" begin
    # One mission day of deterministic_1d on the tick clock (6 h of initial
    # downtime, batches of 10 min) starting on the last day of the year 9999 and
    # on the first day of the year 0000: the payload origin of the second lies in
    # the year -0001.
    cases = (
        (
            label = "late",
            start_sim_time = "9999-12-31T12:00:00",
            origin = DateTime(9999, 12, 31, 6),
        ),
        (
            label = "early",
            start_sim_time = "0000-01-01T03:00:00",
            origin = DateTime(0, 1, 1, 3) - Hour(6),
        ),
    )
    for case in cases
        mktempdir() do root
            scenario =
                joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
            cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
            cfg["simulation"]["start_sim_time"] = case.start_sim_time
            cfg["post_processing"] =
                Dict{String,Any}("session_figures" => false, "state_raster" => false)
            run_id = "TEST_RUN_record_$(case.label)_pid$(getpid())"
            run_dir = with_logger(NullLogger()) do
                Supervisor.run_mission(
                    cfg;
                    run_id = run_id,
                    orig_stdout = devnull,
                    figures = false,
                    data_root = root,
                )
            end
            origin = case.origin
            start = DateTime(cfg["simulation"]["start_sim_time"])
            @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
            @test !isfile(joinpath(run_dir, "component_events.csv"))
            # No stage of the post-processing failed, and no batch arrives
            # before its content ends.
            assert_clean_run(run_dir)
            delays = TelemetryCore.read_table(joinpath(run_dir, "delivery_delay.csv"))
            @test count(!ismissing, delays.Delay_Hours) > 100
            @test all(d -> d > 0, skipmissing(delays.Delay_Hours))
            # The record is read back as it was written.
            @test Supervisor.mission_ended(
                run_dir,
                TelemetryCore.load_clock_anchor(run_dir),
            )
            tx = TelemetryCore.read_table(joinpath(run_dir, "events_tx.csv"))
            # The first batch is finalized ten minutes after the origin.
            @test first(tx.SimTime) == origin + Minute(10)
            @test maximum(tx.SimTime) > start + Hour(23)
            profile = TelemetryCore.read_table(joinpath(run_dir, "mission_profile.csv"))
            @test issorted(profile.SimTime)
            @test first(profile.SimTime) == start
            @test last(profile.SimTime) > start + Hour(23)
            spans = TelemetryCore.read_table(joinpath(run_dir, "label_spans.csv"))
            span = only(eachrow(spans[spans.Class .== "initial_downtime", :]))
            @test span.ContentStart == origin
            @test span.ContentEnd == start
            # The text of the files holds the whole year.
            if case.label == "late"
                @test any(
                    l -> startswith(l, "10000-01-01T"),
                    readlines(joinpath(run_dir, "mission_profile.csv")),
                )
            else
                @test readlines(joinpath(run_dir, "events_tx.csv"))[2] ==
                      "-0001-12-31T21:10:00.0,ARCH_batch_1,gen"
            end
        end
    end
end

@testset "A generation gap whose end leaves the rows of an integer" begin
    # The emitter logs the end of a gap in generation when the gap opens, and
    # the hole feed and the gap table record its payload row. 3.456 s of
    # deterministic_1d on the tick clock in segments of 1 s, without downtime,
    # with a gap from 1.728 s over 2.4e9 h (8.64e15 ms): at 1.1e6 Hz its end
    # lies 9.5e18 rows after the origin, beyond 2^63 = 9.22e18; at 1.0e6 Hz
    # 8.64e18 rows.
    scenario = joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
    # `further` holds (start_day, duration_hours) pairs of further gaps in
    # generation, appended after the first event.
    function gapped(
        sample_rate;
        start_day = 2.0e-5,
        affects = "generation",
        downtime_days = 0.0,
        further = (),
    )
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        cfg["post_processing"] =
            Dict{String,Any}("session_figures" => false, "state_raster" => false)
        cfg["simulation"]["mission_days"] = 4.0e-5
        cfg["simulation"]["initial_downtime_days"] = downtime_days
        merge!(
            cfg["physics"],
            Dict{String,Any}(
                "sample_rate" => sample_rate,
                "segment_duration_sec" => 1.0,
                "batch_size" => 1,
            ),
        )
        cfg["disruption"] = Dict{String,Any}(
            "events" => Any[Dict{String,Any}(
                "type" => "antenna_repointing",
                "affects" => affects,
                "start_day" => start_day,
                "duration_hours" => 2.4e9,
            )],
        )
        for (day, hours) in further
            push!(
                cfg["disruption"]["events"],
                Dict{String,Any}(
                    "type" => "antenna_repointing",
                    "affects" => "generation",
                    "start_day" => day,
                    "duration_hours" => hours,
                ),
            )
        end
        return cfg
    end
    refusal(cfg) =
        try
            with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger())
            nothing
        catch e
            e
        end
    err = refusal(gapped(1.1e6))
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] disruption.events[1]: the end of the gap in generation, taken one segment later as the emitter rounds it up to the segment grid, lies 9.504000000003e18 payload rows after the payload origin at physics.sample_rate = 1.1e6 Hz.",
    )
    # 2^63 rows over 8.64e15 ms are 1.0675e6 Hz.
    @test refusal(gapped(1.07e6)) isa ArgumentError
    @test refusal(gapped(1.06e6)) === nothing
    # An event that starts a day after the mission is out of reach of the
    # content clock, and the blackout of a link event is no gap in generation.
    @test refusal(gapped(1.1e6; start_day = 1.0)) === nothing
    @test refusal(gapped(1.1e6; affects = "link")) === nothing

    # The mission ends 3.456 s after the epoch, so a gap is in reach up to
    # 4.456 s (day 5.157e-5): from 3.888 s (day 4.5e-5) it is refused, from
    # 5.184 s (day 6.0e-5) out of reach and accepted.
    @test refusal(gapped(1.1e6; start_day = 4.5e-5)) isa ArgumentError
    @test refusal(gapped(1.1e6; start_day = 6.0e-5)) === nothing

    # A second gap from the end of the mission (3.456 s) over 2.5e9 h
    # (9.0e15 ms) is in reach; with the segment its end lies 9.54e18 rows
    # after the origin at 1.06e6 Hz, beyond 2^63, while the first stays below.
    err = refusal(gapped(1.06e6; further = ((4.0e-5, 2.5e9),)))
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] disruption.events[2]: the end of the gap in generation",
    )

    # A second gap from day 1.0 (86 400 s) over 2.5e9 h is out of reach alone,
    # but the first gap, in reach from 1.728 s, ends 8.64e12 s after the epoch:
    # the second starts before that end and is in reach. With the segment its
    # end lies 9.000000086401e15 ms after the origin, 9.54e18 rows at
    # 1.06e6 Hz, beyond 2^63, while the first stays at 9.16e18. Shortened to
    # 1.0e-3 h (3.6 s), the first gap ends at 5.328 s, so the chain reaches up
    # to 6.328 s and the mission up to 4.456 s: the second gap is out of reach
    # and the configuration is accepted.
    err = refusal(gapped(1.06e6; further = ((1.0, 2.5e9),)))
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] disruption.events[2]: the end of the gap in generation",
    )
    cfg = gapped(1.06e6; further = ((1.0, 2.5e9),))
    cfg["disruption"]["events"][1]["duration_hours"] = 1.0e-3
    @test refusal(cfg) === nothing

    # The gaps are walked in the order of their starts, whatever the order of
    # the events: listed first, the gap from day 1.0 over 2.5e9 h is still
    # reached from the end of the one listed second, and refused under its
    # own index.
    cfg = gapped(1.06e6; start_day = 1.0, further = ((2.0e-5, 2.4e9),))
    cfg["disruption"]["events"][1]["duration_hours"] = 2.5e9
    err = refusal(cfg)
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] disruption.events[1]: the end of the gap in generation",
    )
    # A short gap inside the first one (from 2.592 s over 3.6 s) does not
    # draw the reach back to its own end: the third gap, from day 1.0, is
    # reached from the end of the first and refused.
    err = refusal(gapped(1.06e6; further = ((3.0e-5, 1.0e-3), (1.0, 2.5e9))))
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] disruption.events[3]: the end of the gap in generation",
    )

    # The reach extends one segment past the end of a judged gap, since the
    # content clock resumes on the segment grid: behind a first gap that
    # ends at 5.328 s (resumption at 6 s), a second gap from 5.530 s (day
    # 6.4e-5) is in reach and refused; its end lies 9.504e18 rows after the
    # origin at 1.1e6 Hz.
    cfg = gapped(1.1e6; further = ((6.4e-5, 2.4e9),))
    cfg["disruption"]["events"][1]["duration_hours"] = 1.0e-3
    err = refusal(cfg)
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] disruption.events[2]: the end of the gap in generation",
    )
    # At 1.0e3 Hz the emitter opens both: the first from 2 s to its
    # resumption at 6 s (rows 2 001 to 6 000), the second, which starts
    # after the end of the first and before that resumption, from 6 s to
    # 8 640 000 000 006 s (rows 6 001 to 8 640 000 000 006 000).
    mktempdir() do root
        cfg = gapped(1.0e3; further = ((6.4e-5, 2.4e9),))
        cfg["disruption"]["events"][1]["duration_hours"] = 1.0e-3
        run_id = "TEST_RUN_gap_segment_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                cfg;
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        assert_clean_run(run_dir)
        table = TelemetryCore.read_table(joinpath(run_dir, "holes.csv"))
        rows = sort(table[table.Cause .== "scheduled", :], :RowFirst)
        @test rows.RowFirst == [2_001, 6_001]
        @test rows.RowLast == [6_000, 8_640_000_000_006_000]
    end

    # The warnings of an event at or after the end of the mission (3.456 s):
    # a gap in generation in reach of the content clock (from 3.888 s) is
    # announced as such, one out of reach (from 5.184 s) and a link event
    # never fire. At 1.0e3 Hz every end lies far below the bound.
    function warnings(cfg)
        logs, _ = Test.collect_test_logs(; min_level = Logging.Warn) do
            TelemetryCore.validate_config(cfg)
        end
        return [string(log.message) for log in logs]
    end
    in_reach = warnings(gapped(1.0e3; start_day = 4.5e-5))
    @test any(contains("within reach of the content clock"), in_reach)
    @test !any(contains("never fires"), in_reach)
    out_of_reach = warnings(gapped(1.0e3; start_day = 6.0e-5))
    @test any(contains("never fires"), out_of_reach)
    @test !any(contains("within reach of the content clock"), out_of_reach)
    link = warnings(gapped(1.0e3; start_day = 4.5e-5, affects = "link"))
    @test any(contains("never fires"), link)
    @test !any(contains("within reach of the content clock"), link)
    # A gap a day after the mission, in reach behind the first gap.
    chained = warnings(gapped(1.0e3; further = ((1.0, 1.0),)))
    @test any(
        m ->
            contains(m, "disruption.events[2]") &&
            contains(m, "within reach of the content clock"),
        chained,
    )

    # 1.0e8 days of downtime put the origin 8.64e15 ms before the epoch; the
    # end of the gap and the segment lie 1.728e16 ms + 2728 ms after it, and
    # 2^63 rows are reached at 5.3376e5 Hz.
    @test refusal(gapped(5.39e5; downtime_days = 1.0e8)) isa ArgumentError
    @test refusal(gapped(5.28e5; downtime_days = 1.0e8)) === nothing

    # At 1.0e6 Hz the run completes, and the hole feed and the gap table hold
    # the gap: from row 2 000 001 (2 s after the origin) to the row before
    # its end, 8 640 000 000 002 s after the origin on the segment grid. A
    # row beyond 2^53 is counted to the last place of a Float64, 1024 rows
    # here.
    mktempdir() do root
        run_id = "TEST_RUN_far_gap_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                gapped(1.0e6);
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        assert_clean_run(run_dir)
        origin = DateTime(2035, 1, 1, 6)
        for name in (joinpath("masks", "gaps.csv"), "holes.csv")
            table = TelemetryCore.read_table(joinpath(run_dir, name))
            row = only(eachrow(table[table.Cause .== "scheduled", :]))
            @test row.RowFirst == 2_000_001
            @test abs(row.RowLast - 8_640_000_000_002_000_000) <= 1024
            @test row.ContentStart == origin + Second(2)
            @test row.ContentEnd == origin + Millisecond(8_640_000_000_002_000)
        end
    end

    # At 1.0e3 Hz the chain opens both gaps: the first from 2 s to
    # 8 640 000 000 002 s on the segment grid, rows 2 001 to
    # 8 640 000 000 002 000; the second, which starts before that resumption
    # and ends after it, from there to 9 000 000 000 004 s, rows
    # 8 640 000 000 002 001 to 9 000 000 000 004 000.
    mktempdir() do root
        run_id = "TEST_RUN_gap_chain_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(
                gapped(1.0e3; further = ((4.0e-5, 2.5e9),));
                run_id = run_id,
                orig_stdout = devnull,
                figures = false,
                data_root = root,
            )
        end
        @test isfile(joinpath(run_dir, "RUN_COMPLETE"))
        assert_clean_run(run_dir)
        origin = DateTime(2035, 1, 1, 6)
        for name in (joinpath("masks", "gaps.csv"), "holes.csv")
            table = TelemetryCore.read_table(joinpath(run_dir, name))
            rows = sort(table[table.Cause .== "scheduled", :], :RowFirst)
            @test nrow(rows) == 2
            @test rows.RowFirst == [2_001, 8_640_000_000_002_001]
            @test rows.RowLast == [8_640_000_000_002_000, 9_000_000_000_004_000]
            @test rows.ContentStart ==
                  [origin + Millisecond(2_000), origin + Millisecond(8_640_000_000_002_000)]
            @test rows.ContentEnd == [
                origin + Millisecond(8_640_000_000_002_000),
                origin + Millisecond(9_000_000_000_004_000),
            ]
        end
    end
end

@testset "The payload instrument of a mission stands at the origin of its plan" begin
    scenario = joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
    cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
    plan = with_logger(() -> Supervisor.mission_plan(cfg), NullLogger())
    mktempdir() do run_dir
        # An instrument on another origin, and one already advanced, are
        # refused before anything is written.
        elsewhere = Supervisor.build_instrument(
            plan.physics,
            plan.payload_origin + Hour(1),
            plan.markers,
        )
        @test_throws "is not that of the plan at its payload origin" Supervisor.execute_mission!(
            plan,
            run_dir,
            devnull;
            figures = false,
            payload = elsewhere,
        )
        advanced =
            Supervisor.build_instrument(plan.physics, plan.payload_origin, plan.markers)
        VirtualInstrument.advance_to!(advanced, plan.payload_origin + Hour(1))
        @test_throws "is not that of the plan at its payload origin" Supervisor.execute_mission!(
            plan,
            run_dir,
            devnull;
            figures = false,
            payload = advanced,
        )
        # The plan samples at 4 Hz in segments of 60 s: an instrument at its
        # origin at 8 Hz, and one in segments of 120 s, are refused as well.
        faster = VirtualInstrument.InstrumentState(
            plan.payload_origin,
            8.0,
            60.0,
            "synthetic",
            "",
        )
        @test_throws "is not that of the plan at its payload origin" Supervisor.execute_mission!(
            plan,
            run_dir,
            devnull;
            figures = false,
            payload = faster,
        )
        longer = VirtualInstrument.InstrumentState(
            plan.payload_origin,
            4.0,
            120.0,
            "synthetic",
            "",
        )
        @test_throws "is not that of the plan at its payload origin" Supervisor.execute_mission!(
            plan,
            run_dir,
            devnull;
            figures = false,
            payload = longer,
        )
        @test isempty(readdir(run_dir))
    end
end

@testset "Days of payload a planned run needs from its series" begin
    # One mission day of deterministic_1d after 6 h of initial downtime needs
    # 1.25 days of payload from the payload origin on; a series of ten
    # samples at 4 Hz covers none of it to two places.
    mktempdir() do dir
        series = joinpath(dir, "series.csv")
        write(series, "Amplitude\n" * "0.5\n"^10)
        scenario =
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml")
        cfg = TelemetryCore.tick_configuration(TelemetryCore.load_config(scenario))
        merge!(
            cfg["physics"],
            Dict{String,Any}("data_source" => "external", "external_data_path" => series),
        )
        logger = Test.TestLogger(; min_level = Logging.Info)
        with_logger(() -> Supervisor.mission_plan(cfg), logger)
        @test any(
            record -> occursin(
                "0.0 of the 1.25 days of payload the run needs (initial downtime and mission)",
                String(record.message),
            ),
            logger.logs,
        )
    end
end

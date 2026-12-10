# Masks: batch-state replay from the event logs and its tolerance to pruned and unknown events.

@testset "Exact batch-state reconstruction from event logs" begin
    mktempdir() do tmp
        t0 = DateTime(2035, 1, 1)
        tx = DataFrame(
            SimTime = [t0 - Hour(1), t0 + Minute(1), t0 + Minute(2), t0 + Minute(3)],
            Batch = ["ARCH_batch_1", "LIVE_batch_2", "ARCH_batch_1", "LIVE_batch_2"],
            Event = ["gen", "gen", "tx", "tx"],
        )
        rx = DataFrame(
            SimTime = [t0 + Minute(4), t0 + Minute(5), t0 + Minute(6)],
            Batch = ["ARCH_batch_1", "LIVE_batch_2", "LIVE_batch_2"],
            Event = ["ingested", "retry", "lost"],
            Attempt = [0, 1, 2],
        )
        CSV.write(joinpath(tmp, "events_tx.csv"), tx)
        CSV.write(joinpath(tmp, "events_rx.csv"), rx)

        df = DataFrame(SimTime = [t0, t0 + Minute(2) + Second(30), t0 + Minute(10)])
        states = Masks.reconstruct_batch_states(tmp, df)
        @test length(states) == 3

        # Row 1 (t0): batch 1 pre-populated onboard, batch 2 not yet generated
        @test states[1].onboard_archive == [1]
        @test isempty(states[1].onboard_live) && isempty(states[1].lost)
        # Row 2 (t0+2.5 min): batch 1 on the link, batch 2 onboard (retry events preserve state)
        @test states[2].link_archive == [1]
        @test states[2].onboard_live == [2]
        # Row 3 (t0+10 min): batch 1 grounded, batch 2 permanently lost
        @test states[3].ground_archive == [1]
        @test states[3].lost == [2]
        @test isempty(states[3].link_live) && isempty(states[3].link_archive)

        # The dispatcher picks the exact reconstruction when logs exist
        vis = TelemetryCore.VisibilityModel(Time(8, 0, 0), Second(8 * 3600), "flat")
        @test Masks.batch_states(tmp, df) == states

        # The streaming replay carries the same states as the records
        last_codes = Int8[]
        max_id = Masks.replay_batch_states(tmp, df) do i, codes, _
            i == nrow(df) && append!(last_codes, codes)
            return nothing
        end
        final = states[end]
        @test all(last_codes[id] == 1 for id in [final.onboard_live; final.onboard_archive])
        @test all(last_codes[id] == 2 for id in [final.link_live; final.link_archive])
        @test all(last_codes[id] == 3 for id in [final.ground_live; final.ground_archive])
        @test all(last_codes[id] == 4 for id in final.lost)
        @test max_id == maximum(reduce(vcat, values(final)); init = 0)
    end
end

@testset "Event-replay tolerance (pruned + unknown events)" begin
    # Replay of a newer run's event log: `pruned` keeps the batch state, and
    # an unknown event name is skipped with a warning.
    mktempdir() do tmp
        t0 = DateTime(2035, 1, 1, 8, 0, 0)
        tx = DataFrame(
            SimTime = [t0, t0 + Minute(1), t0 + Minute(9)],
            Batch = ["LIVE_batch_1", "LIVE_batch_1", "LIVE_batch_1"],
            Event = ["gen", "tx", "future_tx_event"],
        )
        rx = DataFrame(
            SimTime = [t0 + Minute(2), t0 + Minute(3), t0 + Minute(4)],
            Batch = ["LIVE_batch_1", "LIVE_batch_1", "LIVE_batch_1"],
            Event = ["ingested", "pruned", "future_rx_event"],
            Attempt = [0, 0, 0],
        )
        CSV.write(joinpath(tmp, "events_tx.csv"), tx)
        CSV.write(joinpath(tmp, "events_rx.csv"), rx)
        df = DataFrame(SimTime = [t0 + Minute(30)])
        states = with_logger(NullLogger()) do
            Masks.reconstruct_batch_states(tmp, df)
        end
        @test length(states) == 1
        @test states[1].ground_live == [1]  # delivery state unperturbed
        @test isempty(states[1].lost)
    end

    # Runs made before 2.8.0 stamped emitter and receiver milestones from
    # separate wall-clock reads, so an `ingested` record could precede its
    # own `tx` record. Per-batch causal order wins: the state never regresses.
    mktempdir() do tmp
        t0 = DateTime(2035, 1, 1, 8, 0, 0)
        tx = DataFrame(
            SimTime = [t0, t0 + Minute(5)],
            Batch = ["LIVE_batch_1", "LIVE_batch_1"],
            Event = ["gen", "tx"], # tx recorded AFTER the receiver's ingested
        )
        rx = DataFrame(
            SimTime = [t0 + Minute(3)],
            Batch = ["LIVE_batch_1"],
            Event = ["ingested"],
            Attempt = [0],
        )
        CSV.write(joinpath(tmp, "events_tx.csv"), tx)
        CSV.write(joinpath(tmp, "events_rx.csv"), rx)
        df = DataFrame(
            SimTime = [t0 + Minute(1), t0 + Minute(4), t0 + Minute(6), t0 + Minute(8)],
        )
        states = with_logger(NullLogger()) do
            Masks.reconstruct_batch_states(tmp, df)
        end
        @test states[2].ground_live == [1] # delivered at the ingested record
        @test states[3].ground_live == [1] # the late-stamped tx cannot regress it
        @test states[4].ground_live == [1]
        @test isempty(states[3].link_live)
    end
end

@testset "Label spans of events far beyond the mission" begin
    # A directory that holds the snapshot of a mission of one day on the tick
    # clock, at `rate` samples per second, with the sections given.
    function snapshot_dir(rate, sections::Pair...; validate = true)
        cfg = valid_test_cfg()
        delete!(cfg["simulation"], "speed_up")
        delete!(cfg["simulation"], "mission_wall_seconds")
        cfg["simulation"]["mode"] = "tick"
        cfg["simulation"]["mission_days"] = 1.0
        merge!(
            cfg["physics"],
            Dict{String,Any}("sample_rate" => rate, "segment_duration_sec" => 1.0),
        )
        for (section, content) in sections
            cfg[section] = content
        end
        validate && with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger())
        dir = mktempdir()
        open(io -> TOML.print(io, cfg), joinpath(dir, "config_snapshot.toml"), "w")
        return dir
    end
    event_dir(rate, event) =
        snapshot_dir(rate, "disruption" => Dict{String,Any}("events" => Any[event]))
    spans(dir) = [
        (String(r.Class), r.RowFirst, r.RowLast) for
        r in eachrow(with_logger(() -> Masks.label_span_table(dir), NullLogger()))
    ]

    # Disruption events
    dir = event_dir(
        4.0,
        Dict{String,Any}(
            "start_day" => 0.25,
            "duration_hours" => 2.0,
            "recovery_hours" => 1.0,
        ),
    )
    @test spans(dir) == [
        ("contact", 28801, 144000),
        ("blackout", 86401, 115200),
        ("recovery", 115201, 129600),
    ]

    # Blackout clipped to the mission, recovery beyond it
    long_event = Dict{String,Any}(
        "start_day" => 0.25,
        "duration_hours" => 2.5e9,
        "recovery_hours" => 2.5e9,
    )
    dir = event_dir(4.0, long_event)
    @test spans(dir) == [("contact", 28801, 144000), ("blackout", 86401, 345600)]

    # The instants must be clipped to the mission before they are converted to rows
    dir = event_dir(1.0e6, long_event)
    @test spans(dir) == [
        ("contact", 7_200_000_001, 36_000_000_000),
        ("blackout", 21_600_000_001, 86_400_000_000),
    ]

    # A generation gap beyond the mission leaves no span
    dir = event_dir(
        1.0e6,
        Dict{String,Any}(
            "start_day" => 1.0e8,
            "duration_hours" => 2.5e9,
            "affects" => "generation",
        ),
    )
    @test spans(dir) == [("contact", 7_200_000_001, 36_000_000_000)]

    # Passes and low-latency periods of 2.4e9 h, at 4 Hz and at 1.1e6 Hz
    contacts_low_latency = Dict{String,Any}(
        "low_latency_periods" => Any[Dict{String,Any}(
            "start" => "2035-01-01T06:00:00",
            "duration_hours" => 2.4e9,
        )],
    )
    dir = snapshot_dir(4.0, "contacts" => contacts_low_latency)
    @test spans(dir) == [("low_latency", 1, 345600), ("contact", 28801, 144000)]
    dir = snapshot_dir(1.1e6, "contacts" => contacts_low_latency)
    @test spans(dir) ==
          [("low_latency", 1, 95_040_000_000), ("contact", 7_920_000_001, 39_600_000_000)]

    contacts_pass = Dict{String,Any}(
        "passes" => Any[Dict{String,Any}(
            "start" => "2035-01-01T08:00:00",
            "duration_hours" => 2.4e9,
        )],
    )
    dir = snapshot_dir(4.0, "contacts" => contacts_pass)
    @test spans(dir) == [("contact", 28801, 345600)]
    dir = snapshot_dir(1.1e6, "contacts" => contacts_pass)
    @test spans(dir) == [("contact", 7_920_000_001, 95_040_000_000)]

    events_marker = Dict{String,Any}(
        "markers" => Any[Dict{String,Any}(
            "time" => "2035-01-01T07:00:00",
            "label" => "m",
            "low_latency_after_hours" => 1.0,
            "low_latency_duration_hours" => 2.4e9,
        )],
    )
    dir = snapshot_dir(4.0, "events" => events_marker)
    @test spans(dir) == [("contact", 28801, 144000), ("low_latency", 28801, 345600)]
    dir = snapshot_dir(1.1e6, "events" => events_marker)
    @test spans(dir) == [
        ("contact", 7_920_000_001, 39_600_000_000),
        ("low_latency", 7_920_000_001, 95_040_000_000),
    ]

    # A label span beyond the year 9999: a snapshot may hold it, and the table
    # is written with the whole year, where the format would have written its
    # last four digits
    dir = snapshot_dir(
        4.0,
        "labels" => Any[Dict{String,Any}(
            "label" => "span",
            "label_start_index" => 1,
            "label_end_index" => 10^16,
        )];
        validate = false,
    )
    @test ("label", 1, 10^16) in spans(dir)
    path = with_logger(() -> Masks.write_label_spans(dir), NullLogger())
    @test isfile(path)
    row = only(filter(r -> r.Class == "label", eachrow(TelemetryCore.read_table(path))))
    @test row.ContentStart == DateTime(2035, 1, 1, 6)
    # 10^16 rows at 4 Hz are 2.5e15 s.
    @test row.ContentEnd == DateTime(2035, 1, 1, 6) + Millisecond(2_500_000_000_000_000_000)
    @test any(l -> endswith(l, ",79223881-04-08T10:26:40.0"), readlines(path))

    # A span that ends at the turn of the year 10000: the mission ends one
    # millisecond before it, and the end of the blackout span is the instant of
    # the row after the last, which rounds to the first instant of the year 10000.
    dir = snapshot_dir(
        4.0,
        "simulation" => Dict{String,Any}(
            "mode" => "tick",
            "start_sim_time" => "9999-12-31T00:00:00",
            "mission_days" => 86_399_999 / 86_400_000,
            "initial_downtime_days" => 0.0,
            "rng_seed" => 1,
        ),
        "disruption" => Dict{String,Any}(
            "events" =>
                Any[Dict{String,Any}("start_day" => 0.5, "duration_hours" => 24.0)],
        ),
    )
    @test spans(dir) == [("contact", 115201, 230400), ("blackout", 172801, 345600)]
    path = with_logger(() -> Masks.write_label_spans(dir), NullLogger())
    blackout =
        only(filter(r -> r.Class == "blackout", eachrow(TelemetryCore.read_table(path))))
    @test blackout.ContentStart == DateTime(9999, 12, 31, 12)
    @test blackout.ContentEnd == DateTime(10000)
    @test any(
        l -> endswith(l, ",9999-12-31T12:00:00.0,10000-01-01T00:00:00.0"),
        readlines(path),
    )
end

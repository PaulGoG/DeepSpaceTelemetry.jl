# TelemetryCore: clock and visibility models, configuration validation and accessors, storage governance, batch I/O.

@testset "TickClock pacing fields" begin
    start = DateTime(2035, 1, 1, 6)
    clock = TelemetryCore.TickClock(start, start + Hour(1); pace = 2.0)
    @test clock.pace == 2.0
    @test_throws ArgumentError TelemetryCore.TickClock(start, start + Hour(1); pace = 0.0)
    @test_throws ArgumentError TelemetryCore.TickClock(start, start + Hour(1); pace = -1.0)
    @test TelemetryCore.TickClock(start, start + Hour(1)).pace === nothing
end

@testset "VisibilityModel" begin
    start = Time(12, 0, 0)
    dur = Second(8 * 3600)

    # 1. Sine profile
    model = TelemetryCore.VisibilityModel(start, dur, "sine")
    @test TelemetryCore.is_visible(model, DateTime(2030, 1, 1, 14, 0, 0)) == true
    @test TelemetryCore.is_visible(model, DateTime(2030, 1, 1, 10, 0, 0)) == false

    # Test values in [0,1] for all profiles
    profiles = ["sine", "sigmoid", "gaussian", "flat"]
    test_dt = DateTime(2030, 1, 1, 16, 0, 0) # Midpoint

    for p in profiles
        m = TelemetryCore.VisibilityModel(start, dur, p)
        val = TelemetryCore.get_bandwidth_factor(m, test_dt)
        @test 0.0 <= val <= 1.0

        # Sine should peak near midpoint
        if p == "sine"
            @test isapprox(val, 1.0, atol = 0.01)
        end
    end
end

@testset "Storage safety (budget gate)" begin
    cfg_oversized = Dict(
        "simulation" => Dict("speed_up" => 1.0, "mission_wall_seconds" => 1000000.0),
        "storage" => Dict("max_storage_gb" => 0.0001),
        "physics" => Dict(
            "segment_duration_sec" => 60.0,
            "sample_rate" => 1024.0,
            "batch_size" => 15,
        ),
    )
    @test_throws TelemetryCore.StorageBudgetError TelemetryCore.check_storage_limits(
        cfg_oversized,
    )
    @test TelemetryCore.storage_budget(cfg_oversized).max_gb == 0.0001

    cfg_safe = Dict(
        "simulation" => Dict("speed_up" => 1.0, "mission_wall_seconds" => 100.0),
        "storage" => Dict("max_storage_gb" => 10.0),
        "physics" => Dict(
            "segment_duration_sec" => 60.0,
            "sample_rate" => 1024.0,
            "batch_size" => 15,
        ),
    )
    @test TelemetryCore.check_storage_limits(cfg_safe) === nothing
    # Without the key the default budget applies; the simulation key of
    # releases before 1.0.0 is not read.
    @test TelemetryCore.storage_budget(Dict{String,Any}()).max_gb == 5.0
    @test TelemetryCore.storage_budget(
        Dict{String,Any}("simulation" => Dict{String,Any}("max_storage_gb" => 1.0)),
    ).max_gb == 5.0
end

@testset "Config validation: hard errors" begin
    @test TelemetryCore.validate_config(valid_test_cfg()) isa AbstractDict

    broken = [
        ("simulation", "speed_up", 0.0),
        ("simulation", "mission_wall_seconds", -1.0),
        ("simulation", "initial_downtime_days", -0.5),
        ("storage", "max_storage_gb", 0.0),
        ("simulation", "rng_seed", "not-an-int"),
        ("telemetry", "session_duration_hours", 0.0),
        ("telemetry", "session_duration_hours", 25.0),
        ("telemetry", "max_batches_per_hour", 0.0),
        ("physics", "sample_rate", -4.0),
        ("physics", "segment_duration_sec", 0.0),
        ("physics", "batch_size", 0),
        ("physics", "data_source", "unsupported_source"),
        ("telemetry", "max_inflight_batches", 0),
        ("telemetry", "min_link_factor", 1.0),
        ("telemetry", "sigmoid_steepness", 0.0),
    ]
    for (section, key, val) in broken
        cfg = valid_test_cfg()
        cfg[section][key] = val
        @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    end

    # Missing required keys are configuration errors, never invented defaults
    for (section, key) in [
        ("simulation", "speed_up"),
        ("telemetry", "session_start"),
        ("physics", "batch_size"),
    ]
        cfg = valid_test_cfg()
        delete!(cfg[section], key)
        @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    end

    # A sample period longer than the segment: less than one sample per segment
    cfg = valid_test_cfg()
    cfg["physics"]["sample_rate"] = 0.01
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)

    # external source requires an existing file
    cfg = valid_test_cfg()
    cfg["physics"]["data_source"] = "external"
    cfg["physics"]["external_data_path"] = "definitely/not/a/file.csv"
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)

    # packet-loss corner cases
    for (key, val) in [("p_loss", 1.5), ("p_loss", -0.1), ("max_retries", -1)]
        cfg = valid_test_cfg()
        cfg["packet_loss"] =
            Dict{String,Any}("enabled" => true, "model" => "bernoulli", key => val)
        @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    end
    cfg = valid_test_cfg()
    cfg["packet_loss"] = Dict{String,Any}("enabled" => true, "model" => "unsupported_model")
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    cfg = valid_test_cfg()
    cfg["packet_loss"] =
        Dict{String,Any}("enabled" => true, "on_loss" => "unsupported_policy")
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)

    # disruption corner cases
    for ev in [
        Dict("start_day" => -1.0),
        Dict("start_day" => 0.1, "duration_hours" => 0.0),
        Dict("start_day" => 0.1, "recovery_hours" => -2.0),
        Dict("start_day" => 0.1, "severity" => 1.5),
    ]
        cfg = valid_test_cfg()
        cfg["disruption"] = Dict{String,Any}("events" => [ev])
        @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    end

    # A malformed [packet_loss] section is rejected while disabled as well.
    cfg = valid_test_cfg()
    cfg["packet_loss"] =
        Dict{String,Any}("enabled" => false, "model" => "unsupported_model")
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)

    # an unknown capacity profile is rejected by the accessor and by the model
    cfg = valid_test_cfg()
    cfg["telemetry"]["bandwidth_profile"] = "trapezoid"
    @test_throws r"telemetry\.bandwidth_profile" TelemetryCore.validate_config(cfg)
    @test_throws ArgumentError TelemetryCore.VisibilityModel(
        Time(8),
        Second(8 * 3600),
        "trapezoid",
    )

    # [[labels]] corner cases: rows below 1, a missing bound, an entry that is
    # not a table, a non-integer row
    for labels in (
        Any[Dict{String,Any}(
            "label" => "x",
            "label_start_index" => 0,
            "label_end_index" => 3,
        )],
        Any[Dict{String,Any}("label" => "x", "label_start_index" => 1)],
        Any["not a table"],
        Any[Dict{String,Any}(
            "label" => "x",
            "label_start_index" => 2.5,
            "label_end_index" => 3,
        )],
    )
        cfg = valid_test_cfg()
        cfg["labels"] = labels
        @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    end

    # external_data_columns: external source only; a list of unique, non-empty
    # names, each present in the file's header.
    cfg = valid_test_cfg()
    cfg["physics"]["external_data_columns"] = ["A"]
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    mktempdir() do tmp
        path = joinpath(tmp, "two_columns.csv")
        CSV.write(path, DataFrame(A = Float32[1, 2], E = Float32[3, 4]))
        for columns in (["A", "Q"], ["A", "A"], ["A", ""], "A", [1])
            cfg = valid_test_cfg()
            cfg["physics"]["data_source"] = "external"
            cfg["physics"]["external_data_path"] = path
            cfg["physics"]["external_data_columns"] = columns
            @test_throws ArgumentError TelemetryCore.validate_config(cfg)
        end
        cfg = valid_test_cfg()
        cfg["physics"]["data_source"] = "external"
        cfg["physics"]["external_data_path"] = path
        cfg["physics"]["external_data_columns"] = ["E", "A"]
        @test (TelemetryCore.validate_config(cfg); true)
        @test TelemetryCore.physics_settings(cfg).external_data_columns == ["E", "A"]
        @test TelemetryCore.csv_header(path) == ["A", "E"]
        # The header is the first row as the parser reads it: a byte-order
        # mark, padding and quotes dropped, a column without a name empty,
        # the delimiter detected, empty lines before the row passed over, a
        # line ended by a carriage return alone. Repeated names are returned
        # as they stand, and a file without rows has no header.
        for (i, (text, expected)) in enumerate((
            ("\U0000feff\"Time\", Amplitude ,\n1,2,3\n", ["Time", "Amplitude", ""]),
            ("\n\nTime;Amplitude\n1;2\n", ["Time", "Amplitude"]),
            ("Time\tAmplitude\r1\t2\r", ["Time", "Amplitude"]),
            ("\"Amplitude, raw\",Amplitude\n1,2\n", ["Amplitude, raw", "Amplitude"]),
            ("A,A,\"\"\"A\"\"\"\n1,2,3\n", ["A", "A", "A"]),
            ("Time,Amplitude" * Char(0xa0) * "\n1,2\n", ["Time", "Amplitude"]),
            ("Amplitude\n", ["Amplitude"]),
            ("", String[]),
            ("\n\n", String[]),
        ))
            form = joinpath(tmp, "form_$i.csv")
            write(form, text)
            @test TelemetryCore.csv_header(form) == expected
        end
        # Malformed quoting in the header row is an error of the parser, for
        # the callers to report.
        open_quote = joinpath(tmp, "open_quote.csv")
        write(open_quote, "\"Time,Amplitude\n1,2\n")
        @test_throws CSV.ParseError TelemetryCore.csv_header(open_quote)
        # The rows under the header as the parser counts them: an empty line
        # is no row, wherever it stands, and a line ends at a line feed, at a
        # carriage return or at both.
        eight = join(("$(k),$(k + 5)" for k in 0:7), "\n") * "\n"
        for (i, (text, rows)) in enumerate((
            ("Time,Amplitude\n" * eight, 8),
            (chomp("Time,Amplitude\n" * eight), 8),
            ("\nTime,Amplitude\n" * eight, 8),
            ("Time,Amplitude\n" * eight * "\n\n", 8),
            ("Time,Amplitude\n0,5\n1,6\n\n2,7\n3,8\n4,9\n5,10\n6,11\n7,12\n", 8),
            (replace("Time,Amplitude\n" * eight, "\n" => "\r\n"), 8),
            (replace("Time,Amplitude\n" * eight, "\n" => "\r"), 8),
            (replace("Time,Amplitude\n" * eight, "," => ";"), 8),
            ("\"Time\n[s]\",Amplitude\n" * eight, 8),
            ("Time,Amplitude\n", 0),
            ("", 0),
        ))
            counted = joinpath(tmp, "rows_$i.csv")
            write(counted, text)
            @test TelemetryCore.csv_row_count(counted) == rows
        end
        short_row = joinpath(tmp, "short_row.csv")
        write(short_row, "Time,Amplitude\n1\n2,3\n")
        @test_throws CSV.ParseError TelemetryCore.csv_row_count(short_row)
    end
end

@testset "Config validation: warnings" begin
    # Disruption scheduled after mission end never fires
    cfg = valid_test_cfg()
    cfg["disruption"] =
        Dict{String,Any}("events" => [Dict{String,Any}("start_day" => 100.0)])
    @test_logs (:warn,) match_mode=:any TelemetryCore.validate_config(cfg)

    # Gilbert–Elliott channel that never recovers
    cfg = valid_test_cfg()
    cfg["packet_loss"] = Dict{String,Any}(
        "enabled" => true,
        "model" => "gilbert_elliott",
        "p_bad_to_good" => 0.0,
    )
    @test_logs (:warn,) match_mode=:any TelemetryCore.validate_config(cfg)
end

@testset "Silent-failure guards" begin
    # Unrecognized keys and sections warn instead of silently defaulting
    cfg = valid_test_cfg()
    cfg["simulation"]["speedup"] = 7200.0 # typo'd key
    @test_logs (:warn, r"Unrecognized key simulation\.speedup") match_mode = :any TelemetryCore.validate_config(
        cfg,
    )
    cfg = valid_test_cfg()
    cfg["simulaton"] = Dict{String,Any}("speed_up" => 2.0) # typo'd section
    @test_logs (:warn, r"Unrecognized section") match_mode = :any TelemetryCore.validate_config(
        cfg,
    )
    cfg = valid_test_cfg()
    cfg["disruption"] = Dict{String,Any}(
        "events" => [Dict{String,Any}("start_day" => 0.1, "duration_hurs" => 5.0)],
    ) # typo'd event key
    @test_logs (:warn, r"Unrecognized key disruption\.events\[1\]\.duration_hurs") match_mode =
        :any TelemetryCore.validate_config(cfg)
    cfg = valid_test_cfg()
    cfg["labels"] = Any[Dict{String,Any}(
        "label" => "x",
        "label_start_index" => 1,
        "label_end_index" => 2,
        "colour" => 1,
    )] # unknown label key
    @test_logs (:warn, r"Unrecognized key labels\[1\]\.colour") match_mode = :any TelemetryCore.validate_config(
        cfg,
    )
    # The [payload] section is free-form, like [provenance]: no warning.
    cfg = valid_test_cfg()
    cfg["payload"] = Dict{String,Any}("source" => "exporter", "n_rows" => 10)
    logs, _ = Test.collect_test_logs(() -> TelemetryCore.validate_config(cfg))
    @test !any(l -> occursin("Unrecognized section", string(l.message)), logs)
    @test !any(l -> occursin("payload", string(l.message)), logs)

    # Never-fires boundary is inclusive: an event at the exact final instant warns
    cfg = valid_test_cfg() # 10 s × 3600 → 10 mission hours
    mission_days = 10.0 * 3600.0 / 86_400.0
    cfg["disruption"] =
        Dict{String,Any}("events" => [Dict{String,Any}("start_day" => mission_days)])
    @test_logs (:warn, r"never fires") match_mode = :any TelemetryCore.validate_config(cfg)

    # Blackout + recovery tail truncated by mission end warns
    cfg = valid_test_cfg()
    cfg["disruption"] = Dict{String,Any}(
        "events" => [
            Dict{String,Any}(
                "start_day" => 0.2,
                "duration_hours" => 2.0,
                "recovery_hours" => 24.0,
                "severity" => 0.5,
            ),
        ],
    )
    @test_logs (:warn, r"truncated") match_mode = :any TelemetryCore.validate_config(cfg)

    # Overlapping events warn and state the composition semantics
    cfg = valid_test_cfg()
    cfg["disruption"] = Dict{String,Any}(
        "events" => [
            Dict{String,Any}(
                "start_day" => 0.05,
                "duration_hours" => 3.0,
                "severity" => 0.5,
            ),
            Dict{String,Any}(
                "start_day" => 0.1,
                "duration_hours" => 2.0,
                "severity" => 0.9,
            ),
        ],
    )
    @test_logs (:warn, r"overlap") match_mode = :any TelemetryCore.validate_config(cfg)

    # Loss saturation: worst-state per-attempt loss × largest disruption
    # multiplier ≥ 1 warns (0.4 × 3 ≥ 1 here)
    cfg = valid_test_cfg()
    cfg["packet_loss"] =
        Dict{String,Any}("enabled" => true, "model" => "bernoulli", "p_loss" => 0.4)
    cfg["disruption"] = Dict{String,Any}(
        "events" => [
            Dict{String,Any}(
                "start_day" => 0.01,
                "duration_hours" => 1.0,
                "loss_multiplier" => 3.0,
            ),
        ],
    )
    @test_logs (:warn, r"Loss saturation") match_mode = :any TelemetryCore.validate_config(
        cfg,
    )

    # Run-ID reuse guard: a second setup on a non-empty run directory refuses
    reuse_id = "TEST_RUN_reuse_pid$(getpid())"
    run_dir = TelemetryCore.setup_run_dir(reuse_id; cfg = valid_test_cfg())
    try
        @test_throws ArgumentError TelemetryCore.setup_run_dir(reuse_id)
        # Platform provenance is stamped into every snapshot
        snap = TOML.parsefile(joinpath(run_dir, "config_snapshot.toml"))
        @test haskey(snap, "provenance") && haskey(snap["provenance"], "platform")
        @test haskey(snap["provenance"]["platform"], "hostname")
        @test snap["provenance"]["platform"]["julia_version"] == string(VERSION)
        @test snap["provenance"]["config_sha256"] == TelemetryCore.config_sha256(snap)
    finally
        rm(run_dir; recursive = true, force = true)
    end
end

@testset "Storage governance (estimator + mitigation-aware gate)" begin
    base = Dict{String,Any}(
        "simulation" => Dict{String,Any}(
            "speed_up" => 1.0,
            "mission_wall_seconds" => 100.0,
            "initial_downtime_days" => 0.0,
        ),
        "physics" => Dict{String,Any}(
            "segment_duration_sec" => 10.0,
            "sample_rate" => 2.0,
            "batch_size" => 5,
        ),
        "post_processing" => Dict{String,Any}("generate_mask_timeline" => false),
        "storage" => Dict{String,Any}("max_storage_gb" => 10.0),
    )

    # Closed-form artifact counts
    est = TelemetryCore.estimate_artifacts(base)
    @test est.n_segments == 10                 # 100 s / 10 s segments
    @test est.n_batches == 2                   # 10 segments / 5 per batch
    @test est.n_points == 200                  # 10 × 10 s × 2 Hz
    @test est.payload_bytes ≈ 200 * 15.0 rtol = 1e-12
    # Each payload column adds one full column of samples.
    base["physics"]["external_data_columns"] = ["A", "E", "T"]
    est3 = TelemetryCore.estimate_artifacts(base)
    @test est3.n_columns == 3
    @test est3.payload_bytes ≈ 3 * 200 * 15.0 rtol = 1e-12
    delete!(base["physics"], "external_data_columns")
    @test TelemetryCore.estimate_artifacts(base).n_columns == 1
    @test est.prunable_bytes == est.payload_bytes
    @test est.mask_bytes == 0.0
    @test est.file_count > 0

    # The synthetic flag series is sized by its own calibration constant
    base["physics"]["data_source"] = "synthetic"
    @test TelemetryCore.estimate_artifacts(base).payload_bytes ≈ 200 * 4.0 rtol = 1e-12
    delete!(base["physics"], "data_source")

    # Gate matrix — under budget, retention off: pass
    @test TelemetryCore.check_storage_limits(deepcopy(base)) === nothing

    # Over budget, retention off: hard stop
    over = deepcopy(base)
    over["storage"]["max_storage_gb"] = 1.0e-8
    @test_throws TelemetryCore.StorageBudgetError TelemetryCore.check_storage_limits(over)

    # Over budget, retention on, steady state also over: hard stop
    over_steady = deepcopy(over)
    over_steady["retention"] =
        Dict{String,Any}("enabled" => true, "high_watermark_gb" => 1.0e-9)
    @test_throws TelemetryCore.StorageBudgetError TelemetryCore.check_storage_limits(
        over_steady,
    )

    # Unbounded projection over budget, retention bounds the steady state: pass
    mitigated = deepcopy(base)
    mitigated["storage"]["max_storage_gb"] =
        (est.total_bytes - est.prunable_bytes + 1000.0) / 1024^3
    mitigated["retention"] = Dict{String,Any}(
        "enabled" => true,
        "high_watermark_gb" => 500.0 / 1024^3,
        "grace_hours" => 1.0e-9,
    )
    @test_logs (:warn, r"retention bounds the steady state") match_mode = :any TelemetryCore.check_storage_limits(
        mitigated,
    )

    # File-count budget, retention off: hard stop
    over_files = deepcopy(base)
    over_files["storage"]["max_file_count"] = 3
    @test_throws TelemetryCore.StorageBudgetError TelemetryCore.check_storage_limits(
        over_files,
    )

    # retention_settings defaults (disabled custodian, 75 % watermark)
    r = TelemetryCore.retention_settings(base)
    @test r isa TelemetryCore.RetentionPolicy
    @test r.enabled == false
    @test r.grace == Millisecond(Dates.Hour(24))
    @test r.watermark_bytes ≈ 0.75 * 10.0 * 1024^3 rtol = 1e-12

    # validate_config rejects a watermark above the storage budget
    bad = valid_test_cfg()
    bad["storage"] = Dict{String,Any}("max_storage_gb" => 1.0)
    bad["retention"] = Dict{String,Any}("enabled" => true, "high_watermark_gb" => 2.0)
    @test_throws ArgumentError TelemetryCore.validate_config(bad)

    # The calibration overrides were removed in 3.0.
    removed = valid_test_cfg()
    removed["storage"]["bytes_per_sample"] = 20.0
    @test_throws r"storage.bytes_per_sample was removed at 3.0.0" TelemetryCore.validate_config(
        removed,
    )
end

@testset "Config guardrails (malformed inputs)" begin
    # Type-mismatched values abort with a clean [CONFIG] error, not a raw
    # conversion stacktrace
    for (sec, key, val) in [
        ("simulation", "speed_up", "3600"),
        ("simulation", "rng_seed", true),
        ("physics", "batch_size", 2.5),
        ("physics", "data_source", 5),
        ("telemetry", "max_batches_per_hour", "many"),
    ]
        cfg = valid_test_cfg()
        cfg[sec][key] = val
        @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    end
    cfg = valid_test_cfg()
    cfg["packet_loss"] = Dict{String,Any}("enabled" => true, "p_loss" => "high")
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)
    cfg = valid_test_cfg()
    cfg["disruption"] =
        Dict{String,Any}("events" => [Dict{String,Any}("start_day" => "ten")])
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)

    # The builders re-check defensively (reachable via legacy run snapshots
    # that never pass through validate_config)
    start = DateTime(2035, 1, 1)
    bad_ev = Dict{String,Any}(
        "disruption" =>
            Dict{String,Any}("events" => [Dict{String,Any}("start_day" => "ten")]),
    )
    @test_throws ArgumentError ChannelEffects.build_disruption_timeline(bad_ev, start)
    @test_throws ArgumentError ChannelEffects.build_loss_model(
        Dict{String,Any}(
            "packet_loss" => Dict{String,Any}("enabled" => true, "p_loss" => "high"),
        ),
        1,
    )

    # Relative config paths resolve against PROJECT_ROOT[] (the test process
    # does not run from the package root)
    @test TelemetryCore.load_config("config.toml") isa AbstractDict

    # Malformed TOML: hard stop for the live config and for a run snapshot;
    # a run without its own snapshot is refused, not read through config.toml
    mktempdir() do dir
        bad_toml = joinpath(dir, "config.toml")
        write(bad_toml, "[simulation\nspeed_up = ")
        @test_throws ArgumentError TelemetryCore.load_config(bad_toml)

        run_dir = joinpath(dir, "run")
        mkpath(run_dir)
        write(joinpath(run_dir, "config_snapshot.toml"), "[simulation\nspeed_up = ")
        @test_throws ArgumentError TelemetryCore.load_run_config(run_dir)
        err = try
            TelemetryCore.load_run_config(run_dir)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError && occursin("config_snapshot.toml", err.msg)
        rm(joinpath(run_dir, "config_snapshot.toml"))
        @test_throws ArgumentError TelemetryCore.load_run_config(run_dir)
        write(joinpath(run_dir, "config_snapshot.toml"), "[simulation]\nspeed_up = 5.0\n")
        cfg_snap, source = TelemetryCore.load_run_config_with_source(run_dir)
        @test source == "snapshot" && cfg_snap["simulation"]["speed_up"] == 5.0
        # Mask-timeline reader.
        mkpath(joinpath(run_dir, "masks"))
        write(
            TelemetryCore.mask_timeline_path(run_dir),
            "SimTime,Batch_1,Batch_2\n2030-01-01T00:00:00,1,0\n2030-01-01T01:00:00,3,1\n",
        )
        @test nrow(TelemetryCore.read_mask_timeline(run_dir)) == 2
    end
end

@testset "Batch I/O" begin
    mktempdir() do tmp
        seg1 = TelemetryCore.DataSegment(1, DateTime(2030, 1, 1), Float32[1.0, 2.0, 3.0])
        seg2 =
            TelemetryCore.DataSegment(2, DateTime(2030, 1, 1, 0, 1), Float32[4.0, 5.0, 6.0])
        batch = TelemetryCore.DataBatch(100, [seg1, seg2], now())

        batch_dir = joinpath(tmp, "batch_100")
        TelemetryCore.save_batch(batch_dir, batch)

        @test isfile(joinpath(batch_dir, "metadata.json"))
        @test isfile(joinpath(batch_dir, "seg_1.csv"))
        @test isfile(joinpath(batch_dir, "seg_2.csv"))

        loaded_seg = TelemetryCore.load_segment(joinpath(batch_dir, "seg_1.csv"))
        @test loaded_seg.id == 1
        @test vec(loaded_seg.data) == Float32[1.0, 2.0, 3.0] &&
              loaded_seg.columns == ["Amplitude"]

        # Several payload columns: one file column per payload column under its name; the vector form is one Amplitude column.
        wide = TelemetryCore.DataSegment(
            3,
            DateTime(2030, 1, 1, 0, 2),
            Float32[1 10; 2 20; 3 30],
            ["A", "E"],
        )
        @test wide.columns == ["A", "E"] && size(wide.data) == (3, 2)
        @test TelemetryCore.segment_column(wide, "E") == Float32[10, 20, 30]
        @test TelemetryCore.segment_column(wide, 1) == Float32[1, 2, 3]
        @test_throws ArgumentError TelemetryCore.segment_column(wide, "T")
        @test_throws ArgumentError TelemetryCore.segment_column(wide, 3)
        @test_throws DimensionMismatch TelemetryCore.DataSegment(
            4,
            DateTime(2030),
            Float32[1 2; 3 4],
            ["A"],
        )
        @test_throws ArgumentError TelemetryCore.DataSegment(
            4,
            DateTime(2030),
            Matrix{Float32}(undef, 2, 0),
            String[],
        )
        wide_path = joinpath(tmp, "seg_3.csv")
        TelemetryCore.save_segment(wide_path, wide)
        @test readline(wide_path) == "A,E"
        back = TelemetryCore.load_segment(wide_path)
        @test back.id == 3 && back.columns == ["A", "E"] && back.data == wide.data
        @test seg1.columns == ["Amplitude"] && size(seg1.data) == (3, 1)
        @test readline(joinpath(batch_dir, "seg_1.csv")) == "Amplitude"
        # A one-column file of an earlier release reads and rewrites byte for byte.
        legacy = joinpath(tmp, "seg_9.csv")
        write(legacy, "Amplitude\n0.0\n1.0\n8.2780985e-5\n")
        TelemetryCore.save_segment(
            joinpath(tmp, "seg_9_copy.csv"),
            TelemetryCore.load_segment(legacy),
        )
        @test read(legacy) == read(joinpath(tmp, "seg_9_copy.csv"))
        text_path = joinpath(tmp, "seg_8.csv")
        write(text_path, "A,B\n1.0,x\n")
        @test_throws ArgumentError TelemetryCore.load_segment(text_path)
        # A corrupt metadata.json is an error; a directory without one is not a batch.
        corrupt = mkpath(joinpath(tmp, "batch_101"))
        write(joinpath(corrupt, "metadata.json"), "{not json")
        @test_throws ArgumentError TelemetryCore.read_batch_metadata(corrupt)
        bare = mkpath(joinpath(tmp, "batch_102"))
        @test TelemetryCore.read_batch_metadata(bare) == Dict{String,Any}()
    end
end

@testset "Retired configuration keys (2.0.0)" begin
    for (section, key, value) in (
        ("physics", "confusion_observation_years", 1.0),
        ("physics", "noise_f_min_hz", 1.0e-5),
        ("post_processing", "payload_spectrum", true),
    )
        cfg = valid_test_cfg()
        get!(cfg, section, Dict{String,Any}())[key] = value
        err = try
            TelemetryCore.validate_config(cfg)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("removed at 2.0.0", sprint(showerror, err))
        # The snapshot of a run made before the removal still reads.
        section == "physics" && @test TelemetryCore.physics_settings(cfg).sample_rate > 0
    end

    cfg = valid_test_cfg()
    cfg["physics"]["segment_duration_sec"] = 0.0005
    @test_throws ArgumentError TelemetryCore.physics_settings(cfg)

    # A fractional rotation limit gives a whole byte count.
    cfg = valid_test_cfg()
    cfg["retention"] = Dict{String,Any}("log_rotate_mb" => 0.3)
    @test TelemetryCore.retention_settings(cfg).log_rotate_bytes == round(Int, 0.3 * 1024^2)
end

@testset "Midnight-wrapping visibility" begin
    m = TelemetryCore.VisibilityModel(Time(20, 0, 0), Second(8 * 3600), "flat")
    @test TelemetryCore.is_visible(m, DateTime(2030, 1, 1, 23, 0, 0))
    @test TelemetryCore.is_visible(m, DateTime(2030, 1, 2, 3, 0, 0))
    @test !TelemetryCore.is_visible(m, DateTime(2030, 1, 1, 12, 0, 0))
    @test TelemetryCore.get_bandwidth_factor(m, DateTime(2030, 1, 2, 2, 0, 0)) ≈ 1.0 rtol =
        1e-12
    ms = TelemetryCore.VisibilityModel(Time(20, 0, 0), Second(8 * 3600), "sine")
    # Sine profile peaks at the session midpoint (midnight)
    @test isapprox(
        TelemetryCore.get_bandwidth_factor(ms, DateTime(2030, 1, 2, 0, 0, 0)),
        1.0,
        atol = 0.01,
    )
end

@testset "Pass opening on the previous calendar day" begin
    # session_start 00:00 with a 4 h extension at the peak day (30 March 2035
    # is day 89): the pass anchored on 30 March is [29 March 22:00, 30 March
    # 10:00]. The pass anchored on 29 March closes before 10:00 that day.
    cfg = valid_test_cfg()
    cfg["telemetry"]["session_start"] = "00:00:00"
    cfg["telemetry"]["bandwidth_profile"] = "flat"
    cfg["contacts"] = Dict{String,Any}(
        "seasonal_extension_hours" => 4.0,
        "season_peak_day_of_year" => 89.0,
        "season_period_days" => 365.25,
    )
    m = TelemetryCore.visibility_model(cfg)
    opening = DateTime(2035, 3, 29, 22)
    closing = DateTime(2035, 3, 30, 10)
    w = TelemetryCore.active_window(m, DateTime(2035, 3, 29, 23))
    @test w !== nothing && w.start == opening && w.stop == closing
    @test TelemetryCore.is_visible(m, opening)
    @test TelemetryCore.get_bandwidth_factor(m, DateTime(2035, 3, 29, 23, 30)) == 1.0
    @test !TelemetryCore.is_visible(m, DateTime(2035, 3, 29, 21, 59))
    @test TelemetryCore.is_visible(m, DateTime(2035, 3, 30, 9, 59))
    @test !TelemetryCore.is_visible(m, DateTime(2035, 3, 30, 10, 1))
    # The window list of an interval that ends before midnight holds it too.
    listed = TelemetryCore.contact_windows(
        m,
        DateTime(2035, 3, 29, 12),
        DateTime(2035, 3, 29, 23, 30),
    )
    @test [(x.start, x.stop) for x in listed] == [(opening, closing)]
end

@testset "Text columns keep their text" begin
    # Labels are free strings. A column whose labels all read as numbers or
    # as booleans stays text, digit for digit.
    for labels in (["1", "2"], ["007", "010"], ["true", "false"], ["1.50"])
        mktempdir() do dir
            markers = [
                TelemetryCore.EventMarker(DateTime(2035, 1, i, 10), label) for
                (i, label) in enumerate(labels)
            ]
            TelemetryCore.save_markers(dir, markers)
            @test [m.label for m in TelemetryCore.load_markers(dir)] == labels
            table = TelemetryCore.read_table(joinpath(dir, "markers.csv"))
            @test eltype(table.Label) == String
        end
    end
end

@testset "Payload columns named like contract columns" begin
    # A payload column carries the name it has in the external file; it is
    # numeric under any name, a text or a timestamp column of the tables too.
    mktempdir() do dir
        path = joinpath(dir, "seg_1.csv")
        columns = ["Class", "Marker", "Amplitude"]
        data = Float32[1 2 3; 4 5 6]
        segment = TelemetryCore.DataSegment(1, DateTime(2035), data, columns)
        TelemetryCore.save_segment(path, segment)
        loaded = TelemetryCore.load_segment(path)
        @test loaded.columns == columns
        @test loaded.data == data
    end
end

# The warnings validate_config raises for a configuration.
function config_warnings(cfg)
    logs, _ = Test.collect_test_logs(; min_level = Logging.Warn) do
        TelemetryCore.validate_config(cfg)
    end
    return [string(l.message) for l in logs]
end

@testset "Disruption warnings by event kind" begin
    # The mission of valid_test_cfg spans 3600 × 10 s = 10 h.
    event(; kwargs...) = Dict{String,Any}(string(k) => v for (k, v) in kwargs)
    link_event = event(;
        start_day = 0.1,
        duration_hours = 1.0,
        severity = 0.5,
        recovery_hours = 0.5,
        loss_multiplier = 2.0,
    )
    # A multiplier below 1 is announced as inert.
    cfg = valid_test_cfg()
    cfg["disruption"] =
        Dict{String,Any}("events" => [merge(link_event, event(; loss_multiplier = 0.5))])
    @test any(contains("loss_multiplier < 1 has no effect"), config_warnings(cfg))
    # A multiplier that is not a number disables the loss; it is reported.
    cfg["disruption"] =
        Dict{String,Any}("events" => [merge(link_event, event(; loss_multiplier = NaN))])
    @test any(contains("loss_multiplier is NaN"), config_warnings(cfg))
    # A generation gap that reaches the mission end is no link blackout, and
    # its overlap with a link event composes nothing.
    cfg = valid_test_cfg()
    gap = event(; start_day = 0.12, duration_hours = 24.0, affects = "generation")
    cfg["disruption"] = Dict{String,Any}("events" => [link_event, gap])
    messages = config_warnings(cfg)
    @test !any(contains("blacks out the link"), messages)
    @test !any(contains("overlap in time"), messages)
    # A generation gap ignores its loss multiplier: neither warning applies.
    for multiplier in (NaN, 0.5)
        ignored = merge(gap, event(; loss_multiplier = multiplier))
        cfg["disruption"] = Dict{String,Any}("events" => [link_event, ignored])
        @test !any(contains("loss_multiplier"), config_warnings(cfg))
    end
    # A NaN multiplier does not hide the saturation of another link event.
    cfg["packet_loss"] =
        Dict{String,Any}("enabled" => true, "model" => "bernoulli", "p_loss" => 0.2)
    saturating = event(;
        start_day = 0.3,
        duration_hours = 1.0,
        severity = 0.5,
        recovery_hours = 0.0,
        loss_multiplier = 10.0,
    )
    not_a_number = merge(link_event, event(; loss_multiplier = NaN))
    cfg["disruption"] = Dict{String,Any}("events" => [not_a_number, saturating])
    @test any(contains("Loss saturation"), config_warnings(cfg))
    delete!(cfg, "packet_loss")
    # The same span as a link blackout raises both warnings.
    blackout = event(;
        start_day = 0.12,
        duration_hours = 24.0,
        severity = 1.0,
        recovery_hours = 0.0,
        loss_multiplier = 1.0,
    )
    cfg["disruption"] = Dict{String,Any}("events" => [link_event, blackout])
    messages = config_warnings(cfg)
    @test any(contains("blacks out the link"), messages)
    @test any(contains("overlap in time"), messages)
    # An event inside a long one overlaps it whatever lies between: A covers
    # hours 0.0 to 8.0, B hours 1.0 to 1.5, C hours 5.0 to 5.5. A–B and A–C
    # overlap; B and C do not.
    short(start_hours) = event(;
        start_day = start_hours / 24,
        duration_hours = 0.5,
        severity = 0.5,
        recovery_hours = 0.0,
        loss_multiplier = 2.0,
    )
    long = merge(short(0.0), event(; duration_hours = 8.0))
    cfg["disruption"] = Dict{String,Any}("events" => [long, short(1.0), short(5.0)])
    overlaps = filter(contains("overlap in time"), config_warnings(cfg))
    @test length(overlaps) == 2
    @test any(contains("events[1] and disruption.events[2]"), overlaps)
    @test any(contains("events[1] and disruption.events[3]"), overlaps)
end

@testset "In-flight window against the emitter step" begin
    # The emitter refills the link once per 60 s segment. valid_test_cfg
    # transfers a batch in 3600 / 20 = 180 s: one batch in flight leaves the
    # link empty after each transfer, two keep it served ((2 − 1) × 180 ≥ 60).
    cfg = valid_test_cfg()
    cfg["telemetry"]["max_inflight_batches"] = 1
    @test any(contains("max_inflight_batches = 1"), config_warnings(cfg))
    cfg["telemetry"]["max_inflight_batches"] = 2
    @test !any(contains("max_inflight_batches"), config_warnings(cfg))
    # Transfers of 3600 / 360 = 10 s: five batches are served in 50 s and
    # the link idles 10 s; seven cover the segment ((7 − 1) × 10 ≥ 60).
    cfg["telemetry"]["max_batches_per_hour"] = 360.0
    cfg["telemetry"]["max_inflight_batches"] = 5
    @test any(contains("At least 7 batches in flight"), config_warnings(cfg))
    cfg["telemetry"]["max_inflight_batches"] = 7
    @test !any(contains("max_inflight_batches"), config_warnings(cfg))
    # 660 batches per hour: transfers of 3600 / 660 s, eleven of which fill
    # a segment exactly, so twelve in flight suffice, although
    # 11 × (3600 / 660) rounds to 59.99999999999999 s.
    cfg["telemetry"]["max_batches_per_hour"] = 660.0
    cfg["telemetry"]["max_inflight_batches"] = 12
    @test !any(contains("max_inflight_batches"), config_warnings(cfg))
    cfg["telemetry"]["max_inflight_batches"] = 11
    @test any(contains("At least 12 batches in flight"), config_warnings(cfg))
    # 780 batches per hour: thirteen transfers fill a segment and fourteen
    # in flight suffice, although 60 / (3600 / 780) rounds to
    # 13.000000000000002.
    cfg["telemetry"]["max_batches_per_hour"] = 780.0
    cfg["telemetry"]["max_inflight_batches"] = 14
    @test !any(contains("max_inflight_batches"), config_warnings(cfg))
    cfg["telemetry"]["max_inflight_batches"] = 13
    @test any(contains("At least 14 batches in flight"), config_warnings(cfg))
    # A transfer time far below a segment gives a ratio beyond the integer
    # range; the check compares the count in floating point.
    for rate in (1e30, 1e300)
        cfg = valid_test_cfg()
        cfg["telemetry"]["max_batches_per_hour"] = rate
        @test (@test_logs (:warn, r"max_inflight_batches") match_mode = :any TelemetryCore.validate_config(
            cfg,
        )) isa AbstractDict
    end
    # A count as text: the nearest integer below the integer range of Float64,
    # the default form of the number beyond it and for Inf.
    @test TelemetryCore.count_text(13.2) == "13"
    @test TelemetryCore.count_text(1.0e30) == "1.0e30"
    @test TelemetryCore.count_text(Inf) == "Inf"
    @test TelemetryCore.count_text(9.0e15) == "9000000000000000"
    # The in-flight warning carries the count in floating point. The segment
    # of valid_test_cfg lasts S = 60 s and the transfer time is
    # T = 3600 / 1e30 s, so the count is ⌈S / T⌉ + 1, that is 1e30 / 60 ≈
    # 1.67e28; the + 1 is below the resolution of the number.
    cfg = valid_test_cfg()
    cfg["telemetry"]["max_batches_per_hour"] = 1e30
    warning = only(filter(contains("batches in flight"), config_warnings(cfg)))
    named = parse(Float64, match(r"At least (\S+) batches in flight", warning)[1])
    @test named ≈ 1e30 / 60 rtol = 1e-12
    # A shaped profile on the rate pair raises the profile warning with counts
    # beyond the integer range; the configuration is still returned.
    cfg = valid_test_cfg()
    delete!(cfg["telemetry"], "max_batches_per_hour")
    cfg["telemetry"]["downlink_kbps"] = 1.0e19
    cfg["telemetry"]["onboard_data_rate_kbps"] = 1.0
    cfg["telemetry"]["bandwidth_profile"] = "sine"
    @test (@test_logs (:warn, r"physical link rate") match_mode = :any TelemetryCore.validate_config(
        cfg,
    )) isa AbstractDict
    # A rate ratio that underflows gives a transfer time of zero, which is refused.
    cfg["telemetry"]["downlink_kbps"] = 1.0e300
    cfg["telemetry"]["onboard_data_rate_kbps"] = 1.0e-300
    err = try
        TelemetryCore.telemetry_settings(cfg)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin(r"transfer time of 0\.0 s", err.msg)
    @test_throws ArgumentError TelemetryCore.telemetry_settings(cfg)
    # An infinite transfer time delivers nothing; a subnormal one gives an
    # infinite rate.
    for (downlink, onboard) in ((230.0, Inf), (1.0e300, 1.0e-10))
        cfg = valid_test_cfg()
        delete!(cfg["telemetry"], "max_batches_per_hour")
        cfg["telemetry"]["downlink_kbps"] = downlink
        cfg["telemetry"]["onboard_data_rate_kbps"] = onboard
        err = try
            TelemetryCore.telemetry_settings(cfg)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin(r"transfer time", err.msg)
        @test occursin("telemetry.downlink_kbps = $downlink and", err.msg)
        @test_throws ArgumentError TelemetryCore.telemetry_settings(cfg)
    end
    # A max_batches_per_hour below 3600 / floatmax gives an infinite transfer
    # time; the message names the key.
    err = try
        TelemetryCore.telemetry_settings(
            Dict{String,Any}(
                "telemetry" => Dict{String,Any}("max_batches_per_hour" => 1e-306),
            ),
        )
        nothing
    catch e
        e
    end
    @test err isa ArgumentError &&
          occursin("telemetry.max_batches_per_hour = 1.0e-306 gives", err.msg)
end

@testset "Non-finite configuration values" begin
    # TOML reads `inf` as a float. Where the value is converted to an
    # instant, a period or a count, an infinite one is refused by name at
    # the configuration check; it used to end in an InexactError: before the
    # run, in the receiver (the range) or in the metrology tables (the two
    # post-processing spans).
    for (section, key) in (
        ("telemetry", "max_batches_per_hour"),
        ("telemetry", "onboard_capacity_days"),
        ("telemetry", "range_million_km"),
        ("simulation", "initial_downtime_days"),
        ("simulation", "speed_up"),
        ("physics", "sample_rate"),
        ("post_processing", "alert_lookback_hours"),
        ("post_processing", "delivery_requirement_hours"),
    )
        cfg = valid_test_cfg()
        get!(Dict{String,Any}, cfg, section)[key] = Inf
        err = try
            with_logger(NullLogger()) do
                TelemetryCore.validate_config(cfg)
            end
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("$section.$key must be finite", err.msg)
    end
    @test TelemetryCore.checked_number(Inf, "x") == Inf
    @test_throws ArgumentError TelemetryCore.checked_number(Inf, "x"; finite = true)
    # The keys that ran with an infinite value keep it. An infinite disk or
    # RAM budget switches its gate off, and the default watermark, three
    # quarters of the budget, follows it.
    unbounded = valid_test_cfg()
    unbounded["storage"] = Dict{String,Any}("max_storage_gb" => Inf, "max_ram_gb" => Inf)
    @test TelemetryCore.storage_budget(unbounded).max_gb == Inf
    @test TelemetryCore.retention_settings(unbounded).watermark_bytes == Inf
    @test with_logger(() -> TelemetryCore.validate_config(unbounded), NullLogger()) isa
          AbstractDict
    @test_throws ArgumentError TelemetryCore.checked_number(-Inf, "x"; finite = true)
    # An infinite loss multiplier clamps a positive loss probability to 1.
    cfg = valid_test_cfg()
    cfg["disruption"] = Dict{String,Any}(
        "events" => [
            Dict{String,Any}(
                "start_day" => 0.1,
                "duration_hours" => 1.0,
                "loss_multiplier" => Inf,
            ),
        ],
    )
    @test TelemetryCore.disruption_event_settings(cfg)[1].loss_multiplier == Inf
    # The steepness of the sigmoid profile: tanh(k·0) is NaN for an infinite
    # k, and with it the capacity of a pass. Under another profile the
    # capacity model does not read the key, and the value passes as before.
    cfg = valid_test_cfg()
    cfg["telemetry"]["bandwidth_profile"] = "sigmoid"
    cfg["telemetry"]["sigmoid_steepness"] = Inf
    @test_throws "telemetry.sigmoid_steepness must be finite" with_logger(
        () -> TelemetryCore.validate_config(cfg),
        NullLogger(),
    )
    cfg["telemetry"]["bandwidth_profile"] = "flat"
    @test with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger()) isa
          AbstractDict
    # The delay of a marker without a low-latency period, and the recovery
    # of a gap in generation, are not read: an infinite value passes there
    # and is refused where the key places a period or a ramp.
    check(cfg) = with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger())
    cfg = valid_test_cfg()
    marker = Dict{String,Any}(
        "time" => "2035-01-01T07:00:00",
        "low_latency_after_hours" => Inf,
        "low_latency_duration_hours" => 0.0,
    )
    cfg["events"] = Dict{String,Any}("markers" => Any[marker])
    @test check(cfg) isa AbstractDict
    marker["low_latency_duration_hours"] = 2.0
    @test_throws "low_latency_after_hours must be finite" check(cfg)
    cfg = valid_test_cfg()
    gap = Dict{String,Any}(
        "start_day" => 0.1,
        "duration_hours" => 1.0,
        "recovery_hours" => Inf,
        "affects" => "generation",
    )
    cfg["disruption"] = Dict{String,Any}("events" => Any[gap])
    @test check(cfg) isa AbstractDict
    gap["affects"] = "link"
    @test_throws "recovery_hours must be finite" check(cfg)
    # The storage estimate reads three of the keys itself and refuses them
    # when called without the configuration check.
    for (section, key) in (
        ("physics", "segment_duration_sec"),
        ("physics", "sample_rate"),
        ("simulation", "initial_downtime_days"),
    )
        cfg = valid_test_cfg()
        cfg[section][key] = Inf
        @test_throws "$section.$key must be finite" TelemetryCore.estimate_artifacts(cfg)
    end
    # Each accessor that converts such a key refuses it by itself, whichever
    # reads the configuration first.
    set(cfg, section, key, value) = (get!(Dict{String,Any}, cfg, section)[key] = value; cfg)
    entry(pairs...) = Any[Dict{String,Any}(pairs...)]
    rates = valid_test_cfg()
    delete!(rates["telemetry"], "max_batches_per_hour")
    rates["telemetry"]["onboard_data_rate_kbps"] = 75.0
    opening = "2035-01-01T08:00:00"
    for (name, accessor, cfg) in (
        (
            "simulation.mission_wall_seconds",
            TelemetryCore.mission_wall_seconds,
            set(valid_test_cfg(), "simulation", "mission_wall_seconds", Inf),
        ),
        (
            "simulation.mission_days",
            TelemetryCore.mission_days_setting,
            set(valid_test_cfg(), "simulation", "mission_days", Inf),
        ),
        (
            "simulation.speed_up",
            TelemetryCore.mission_span_days,
            set(valid_test_cfg(), "simulation", "speed_up", Inf),
        ),
        (
            "simulation.speed_up",
            TelemetryCore.simulation_settings,
            set(valid_test_cfg(), "simulation", "speed_up", Inf),
        ),
        (
            "simulation.initial_downtime_days",
            TelemetryCore.simulation_settings,
            set(valid_test_cfg(), "simulation", "initial_downtime_days", Inf),
        ),
        (
            "telemetry.downlink_kbps",
            TelemetryCore.telemetry_settings,
            set(rates, "telemetry", "downlink_kbps", Inf),
        ),
        (
            "physics.sample_rate",
            TelemetryCore.physics_settings,
            set(valid_test_cfg(), "physics", "sample_rate", Inf),
        ),
        (
            "physics.segment_duration_sec",
            TelemetryCore.physics_settings,
            set(valid_test_cfg(), "physics", "segment_duration_sec", Inf),
        ),
        (
            "events.markers[1].low_latency_duration_hours",
            TelemetryCore.event_marker_settings,
            set(
                valid_test_cfg(),
                "events",
                "markers",
                entry("time" => opening, "low_latency_duration_hours" => Inf),
            ),
        ),
        (
            "disruption.events[1].start_day",
            TelemetryCore.disruption_event_settings,
            set(
                valid_test_cfg(),
                "disruption",
                "events",
                entry("start_day" => Inf, "duration_hours" => 1.0),
            ),
        ),
        (
            "disruption.events[1].duration_hours",
            TelemetryCore.disruption_event_settings,
            set(
                valid_test_cfg(),
                "disruption",
                "events",
                entry("start_day" => 0.1, "duration_hours" => Inf),
            ),
        ),
        (
            "contacts.passes[1].duration_hours",
            TelemetryCore.contacts_settings,
            set(
                valid_test_cfg(),
                "contacts",
                "passes",
                entry("start" => opening, "duration_hours" => Inf),
            ),
        ),
        (
            "contacts.low_latency_periods[1].duration_hours",
            TelemetryCore.contacts_settings,
            set(
                valid_test_cfg(),
                "contacts",
                "low_latency_periods",
                entry("start" => opening, "duration_hours" => Inf),
            ),
        ),
        (
            "retention.grace_hours",
            TelemetryCore.retention_settings,
            set(valid_test_cfg(), "retention", "grace_hours", Inf),
        ),
        (
            "retention.log_rotate_mb",
            TelemetryCore.retention_settings,
            set(valid_test_cfg(), "retention", "log_rotate_mb", Inf),
        ),
    )
        @test_throws "$name must be finite" accessor(cfg)
    end
    mktempdir() do dir
        path = joinpath(dir, "passes.csv")
        write(path, "Start,DurationHours\n$opening,Inf\n")
        cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
        @test_throws "contacts.schedule_csv row 1 DurationHours must be finite" TelemetryCore.contacts_settings(
            cfg,
        )
    end
    # The header and the fields of a schedule may be quoted, the header
    # padded with spaces, outside its quotes or inside them, or preceded by
    # a byte-order mark, alone or together, and the columns in either order.
    mktempdir() do dir
        feeds = (
            "Start,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
            "\"Start\",\"DurationHours\"\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
            "\"Start\",\"DurationHours\"\n\"2035-01-01T08:00:00\",\"6.0\"\n" *
            "\"2035-01-02T09:30:00\",\"4.5\"\n",
            "\ufeffStart,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
            "Start, DurationHours\n2035-01-01T08:00:00, 6.0\n2035-01-02T09:30:00, 4.5\n",
            "DurationHours, Start\n6.0, 2035-01-01T08:00:00\n4.5, 2035-01-02T09:30:00\n",
            "\ufeff\"Start\", \"DurationHours\"\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
            "\" Start \",\"DurationHours\"\n2035-01-01T08:00:00,6.0\n2035-01-02T09:30:00,4.5\n",
        )
        for (i, text) in enumerate(feeds)
            path = joinpath(dir, "quoted_$i.csv")
            write(path, text)
            cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
            passes = TelemetryCore.contacts_settings(cfg).passes
            @test length(passes) == 2
            @test passes[1].start == DateTime(2035, 1, 1, 8) &&
                  passes[1].stop == DateTime(2035, 1, 1, 14)
            @test passes[2].start == DateTime(2035, 1, 2, 9, 30) &&
                  passes[2].stop == DateTime(2035, 1, 2, 14)
            @test TelemetryCore.read_schedule_csv(path).Start ==
                  ["2035-01-01T08:00:00", "2035-01-02T09:30:00"]
        end
    end
    # What the reader refuses, each with a [CONFIG] message that names the
    # key: a file without rows (an empty pass list would run the daily
    # window), a row with more or fewer fields than the header (a decimal
    # comma), another delimiter, a header that does not name the columns, and
    # cells that are no instant or no duration.
    mktempdir() do dir
        refused = (
            ("Start,DurationHours\n", "contacts.schedule_csv holds no pass"),
            ("Start,DurationHours", "contacts.schedule_csv holds no pass"),
            ("", "contacts.schedule_csv lacks the column Start"),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6,5\n",
                "contacts.schedule_csv cannot be read as a comma-separated table",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00\n",
                "contacts.schedule_csv cannot be read as a comma-separated table",
            ),
            (
                "Start;DurationHours\n2035-01-01T08:00:00;6.0\n",
                "contacts.schedule_csv lacks the column Start",
            ),
            (
                "Start\tDurationHours\n2035-01-01T08:00:00\t6.0\n",
                "contacts.schedule_csv lacks the column Start",
            ),
            (
                "\"Pass,Start\",DurationHours\n2035-01-01T08:00:00,6.0\n",
                "contacts.schedule_csv lacks the column Start",
            ),
            (
                "Start\u00a0,DurationHours\n2035-01-01T08:00:00,6.0\n",
                "contacts.schedule_csv lacks the column Start",
            ),
            (
                "Begin,DurationHours\n2035-01-01T08:00:00,6.0\n",
                "contacts.schedule_csv lacks the column Start",
            ),
            (
                "Start,Hours\n2035-01-01T08:00:00,6.0\n",
                "contacts.schedule_csv lacks the column DurationHours",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,six\n",
                "contacts.schedule_csv row 1 DurationHours must be a number",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,0\n",
                "contacts.schedule_csv row 1 DurationHours must be > 0",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,1e16\n",
                "contacts.schedule_csv row 1 DurationHours = 1.0e16 h is beyond the millisecond grid",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,3e9\n",
                "contacts.schedule_csv row 1 DurationHours = 3.0e9 h is beyond the millisecond grid",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-02T08:00:00,six\n",
                "contacts.schedule_csv row 2 DurationHours must be a number",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,0x6\n",
                "contacts.schedule_csv row 1 DurationHours must be a number",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-02T08:00:00,0x1p3\n",
                "contacts.schedule_csv row 2 DurationHours must be a number",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,1e400\n2035-01-02T08:00:00,six\n",
                "contacts.schedule_csv row 1 DurationHours must be a number",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,\u0666\n2035-01-02T08:00:00,six\n",
                "contacts.schedule_csv row 1 DurationHours must be a number",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-02T08:00:00,4.5\n2035-01-03T08:00:00,6,5\n",
                "contacts.schedule_csv cannot be read as a comma-separated table",
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6.0\n2035-01-01T10:00:00,6.0\n",
                "contact passes overlap",
            ),
            (
                "Start,DurationHours\nnoon,6.0\n",
                "contacts.schedule_csv row 1 Start is not a parseable ISO-8601 datetime",
            ),
        )
        for (i, (text, message)) in enumerate(refused)
            path = joinpath(dir, "refused_$i.csv")
            write(path, text)
            cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
            err = try
                TelemetryCore.contacts_settings(cfg)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError
            @test err isa ArgumentError &&
                  startswith(err.msg, "[CONFIG]") &&
                  occursin(message, err.msg)
        end
        # The cells of a duration column the parser left as text: a decimal
        # literal is a number, and what only `tryparse(Float64, cell)` reads
        # (hexadecimal floats, Inf, NaN) or what is no number stays text, for
        # the caller to refuse; so do digits outside ASCII, a cell that ends
        # in a line feed and a literal beyond the range of Float64. A cell
        # that is no text is returned as it is.
        for (cell, hours) in (
            ("6", 6.0),
            ("6.", 6.0),
            (".5", 0.5),
            ("+6.25", 6.25),
            ("-1", -1.0),
            ("1e1", 10.0),
            ("2.5E-1", 0.25),
        )
            @test TelemetryCore.schedule_duration(cell) === hours
        end
        for cell in (
            "0x10",
            "0x1p3",
            "Inf",
            "NaN",
            "6 h",
            " 6",
            "6,5",
            "1_000",
            "",
            ".",
            "e3",
            "1e",
            "\u0666",
            "\uff16",
            "6\n",
            "1e400",
            "-1e400",
            "1e-400",
        )
            @test TelemetryCore.schedule_duration(cell) == cell
            @test TelemetryCore.schedule_duration(cell) isa String
        end
        @test TelemetryCore.schedule_duration(6) === 6
        @test TelemetryCore.schedule_duration(4.5) === 4.5
        @test TelemetryCore.schedule_duration(missing) === missing
        # The names a header holds more than once; columns without a name
        # are not among them.
        @test TelemetryCore.repeated_names(["a", "b", "a", "", "", "b", "c", "a"]) ==
              ["a", "b"]
        @test isempty(TelemetryCore.repeated_names(["a", "b", "", ""]))
        @test isempty(TelemetryCore.repeated_names(String[]))
        # The names looked up that a header holds more than once: those of
        # the list, or `Amplitude` under an empty list, each once and in the
        # order of the list. A repeated name among the other columns is none
        # of them.
        for (header, columns, expected) in (
            (["Time", "Time", "Amplitude"], String[], String[]),
            (["Time", "Time", "Amplitude"], ["Time"], ["Time"]),
            (["Amplitude", "Amplitude", "N", "N"], String[], ["Amplitude"]),
            (
                ["Amplitude", "Amplitude", "N", "N"],
                ["N", "Amplitude", "N"],
                ["N", "Amplitude"],
            ),
            (["Amplitude", "Amplitude", "N", "N"], ["Other"], String[]),
            (["A", "B"], ["A"], String[]),
            (["", "", "A"], [""], String[]),
            (String[], String[], String[]),
        )
            @test TelemetryCore.ambiguous_names(header, columns) == expected
        end
        # A row cut by a decimal comma is refused, not read as its integer
        # part under a warning of the parser.
        path = joinpath(dir, "comma.csv")
        write(path, "Start,DurationHours\n2035-01-01T08:00:00,6,5\n")
        cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
        @test_logs min_level = Logging.Warn (@test_throws ArgumentError TelemetryCore.contacts_settings(
            cfg,
        ))
        # What it reads: Windows line ends, an empty first line, an instant
        # given as a date (midnight), a column it does not use, a duration
        # without decimals, an empty line between rows.
        accepted = (
            (
                "Start,DurationHours\r\n2035-01-01T08:00:00,6.0\r\n",
                [(DateTime(2035, 1, 1, 8), DateTime(2035, 1, 1, 14))],
            ),
            (
                "\nStart,DurationHours\n2035-01-01T08:00:00,6.0\n",
                [(DateTime(2035, 1, 1, 8), DateTime(2035, 1, 1, 14))],
            ),
            (
                "Start,DurationHours\n2035-01-01,6.0\n",
                [(DateTime(2035, 1, 1), DateTime(2035, 1, 1, 6))],
            ),
            (
                "Start,DurationHours,Station\n2035-01-01T08:00:00,6.0,DSS-35\n",
                [(DateTime(2035, 1, 1, 8), DateTime(2035, 1, 1, 14))],
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6\n",
                [(DateTime(2035, 1, 1, 8), DateTime(2035, 1, 1, 14))],
            ),
            (
                "Start,DurationHours\n2035-01-01T08:00:00,6.0\n\n2035-01-02T08:00:00,4.5\n",
                [
                    (DateTime(2035, 1, 1, 8), DateTime(2035, 1, 1, 14)),
                    (DateTime(2035, 1, 2, 8), DateTime(2035, 1, 2, 12, 30)),
                ],
            ),
        )
        for (i, (text, windows)) in enumerate(accepted)
            path = joinpath(dir, "accepted_$i.csv")
            write(path, text)
            cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
            passes = TelemetryCore.contacts_settings(cfg).passes
            @test [(w.start, w.stop) for w in passes] == windows
        end
        # A duration is held to the millisecond below 2⁵³ ms, 2.5·10⁹ h: two
        # thousand million hours are read, and three are refused by key, in a
        # schedule file as in a pass of the configuration.
        path = joinpath(dir, "long.csv")
        write(path, "Start,DurationHours\n2035-01-01T08:00:00,2e9\n")
        cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
        pass = only(TelemetryCore.contacts_settings(cfg).passes)
        @test pass.stop - pass.start == Millisecond(7_200_000_000_000_000)
        listed = set(
            valid_test_cfg(),
            "contacts",
            "passes",
            Any[Dict{String,Any}(
                "start" => "2035-01-01T08:00:00",
                "duration_hours" => 3.0e9,
            )],
        )
        @test_throws "[CONFIG] contacts.passes[1].duration_hours = 3.0e9 h is beyond the millisecond grid" TelemetryCore.contacts_settings(
            listed,
        )
        # The same bound by key for a low-latency period of the
        # configuration, and for the period and the delay of a marker, each
        # under the index of its entry.
        periods = set(
            valid_test_cfg(),
            "contacts",
            "low_latency_periods",
            entry("start" => opening, "duration_hours" => 3.0e9),
        )
        @test_throws "[CONFIG] contacts.low_latency_periods[1].duration_hours = 3.0e9 h is beyond the millisecond grid" TelemetryCore.contacts_settings(
            periods,
        )
        for (key, marker) in (
            (
                "low_latency_duration_hours",
                entry(
                    "time" => opening,
                    "label" => "A",
                    "low_latency_duration_hours" => 3.0e9,
                ),
            ),
            (
                "low_latency_after_hours",
                entry(
                    "time" => opening,
                    "label" => "A",
                    "low_latency_duration_hours" => 1.0,
                    "low_latency_after_hours" => 3.0e9,
                ),
            ),
        )
            marked = set(valid_test_cfg(), "events", "markers", marker)
            @test_throws "[CONFIG] events.markers[1].$key = 3.0e9 h is beyond the millisecond grid" TelemetryCore.event_marker_settings(
                marked,
            )
        end
        # A delay is not read where the marker opens no period.
        idle = set(
            valid_test_cfg(),
            "events",
            "markers",
            entry("time" => opening, "label" => "A", "low_latency_after_hours" => 3.0e9),
        )
        @test only(TelemetryCore.event_marker_settings(idle)).low_latency_duration_hours ==
              0.0
        # Which exceptions are faults of a configured file: the rows the
        # parser refuses, a file that cannot be opened, a header or an
        # encoding the parser cannot take. Anything else is rethrown as it
        # is.
        parse_error = try
            CSV.read(IOBuffer("a,b\n1,2,3\n"), DataFrame; on_error = :error)
            nothing
        catch e
            e
        end
        @test parse_error isa CSV.ParseError
        @test TelemetryCore.file_fault(parse_error)
        @test TelemetryCore.file_fault(SystemError("opening file", 13))
        @test TelemetryCore.file_fault(ArgumentError("Symbol name may not contain \\0"))
        @test !TelemetryCore.file_fault(InterruptException())
        @test !TelemetryCore.file_fault(OutOfMemoryError())
        @test !TelemetryCore.file_fault(MethodError(sin, ("x",)))
        @test !TelemetryCore.file_fault(ErrorException("other"))
        # A path that is no file, and a file in an encoding the parser cannot
        # take (UTF-16 with a byte-order mark), are reported under the key.
        @test_throws "[CONFIG] contacts.schedule_csv cannot be read as a comma-separated table" TelemetryCore.read_schedule_csv(
            dir,
        )
        utf16 = joinpath(dir, "utf16.csv")
        open(utf16, "w") do io
            write(io, 0xff, 0xfe)
            for c in "Start,DurationHours\n2035-01-01T08:00:00,6.0\n"
                write(io, htol(UInt16(c)))
            end
        end
        @test_throws "[CONFIG] contacts.schedule_csv cannot be read as a comma-separated table" TelemetryCore.contacts_settings(
            set(valid_test_cfg(), "contacts", "schedule_csv", utf16),
        )
    end
end

@testset "Arrays of tables" begin
    # `[[disruption.events]]` and its like are arrays of tables. A string
    # iterates as well, and an empty one read as no entries; a single table,
    # `[disruption.events]`, is the likely slip; a TOML date does not
    # iterate at all.
    check(cfg) = with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger())
    for (section, key) in (
            ("disruption", "events"),
            ("events", "markers"),
            ("contacts", "passes"),
            ("contacts", "exceptions"),
            ("contacts", "low_latency_periods"),
        ),
        value in ("", Dict{String,Any}(), DateTime(2035, 1, 2))

        cfg = valid_test_cfg()
        get!(Dict{String,Any}, cfg, section)[key] = value
        @test_throws "$section.$key must be an array of tables" check(cfg)
    end
    for value in ("", Dict{String,Any}(), DateTime(2035, 1, 2))
        cfg = valid_test_cfg()
        cfg["labels"] = value
        @test_throws "labels must be an array of tables" check(cfg)
    end
    # A section is a table: `[[disruption]]` written for
    # `[[disruption.events]]` makes an array of the section itself.
    for (section, value) in (
        "disruption" => Any[Dict{String,Any}("start_day" => 0.1)],
        "contacts" => Any[Dict{String,Any}()],
        "simulation" => 3,
        "provenance" => "first",
    )
        cfg = valid_test_cfg()
        cfg[section] = value
        @test_throws "[$section] must be a table" check(cfg)
        # The conversion to the tick clock reads [simulation] before the
        # check and refuses the same way.
        @test_throws "[$section] must be a table" TelemetryCore.tick_configuration(cfg)
    end
    # An empty array is a configuration without entries.
    cfg = valid_test_cfg()
    cfg["disruption"] = Dict{String,Any}("events" => Any[])
    cfg["events"] = Dict{String,Any}("markers" => Any[])
    cfg["labels"] = Any[]
    @test check(cfg) isa AbstractDict
    @test isempty(TelemetryCore.disruption_event_settings(cfg))
    # The accessors read the snapshot of an earlier run, which was not
    # checked this way when it ran: they take the value as they did.
    cfg["disruption"]["events"] = ""
    @test isempty(TelemetryCore.disruption_event_settings(cfg))
end

@testset "Samples per segment" begin
    # 0.3 Hz × 5 s = 1.5 samples: refused, since the rows of the payload would
    # no longer lie at (r − 1) / sample_rate; 0.4 Hz × 5 s = 2 is accepted.
    cfg = valid_test_cfg()
    cfg["physics"]["sample_rate"] = 0.3
    cfg["physics"]["segment_duration_sec"] = 5.0
    err = try
        TelemetryCore.validate_config(cfg)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError && occursin("is not an integer", err.msg)
    cfg["physics"]["sample_rate"] = 0.4
    @test !any(contains("not an integer"), config_warnings(cfg))

    # The bound is 10⁻⁹ on the product. On 1 s segments the product is the
    # sample rate itself: 4 Hz + 5·10⁻¹⁰ lies within the bound, 4 Hz + 2·10⁻⁹
    # beyond it. 4.35 Hz × 100 s = 434.99999999999994 is an integer to
    # rounding and is accepted.
    function grid_error(rate, segment)
        c = valid_test_cfg()
        c["physics"]["sample_rate"] = rate
        c["physics"]["segment_duration_sec"] = segment
        return try
            with_logger(() -> TelemetryCore.validate_config(c), NullLogger())
            nothing
        catch e
            e
        end
    end
    @test grid_error(4.0 + 5e-10, 1.0) === nothing
    beyond = grid_error(4.0 + 2e-9, 1.0)
    @test beyond isa ArgumentError && occursin("is not an integer", beyond.msg)
    @test 4.35 * 100.0 != 435.0 && grid_error(4.35, 100.0) === nothing
    # From 2²² samples per segment on the bound is two units in the last
    # place of the product: the decimal products 30000035 and 12000006 are
    # one unit off in Float64 and accepted, half a sample at 2²³ and 2²⁴ and
    # a millionth of a sample beyond 3·10⁷ (far above 7.5·10⁻⁹) are not.
    @test 300000.35 * 100.0 != 3.0000035e7
    @test grid_error(300000.35, 100.0) === nothing
    @test grid_error(20000.01, 600.0) === nothing
    for (rate, segment) in ((8388608.5, 1.0), (16777216.5, 1.0), (3.0e7 + 1.0e-6, 1.0))
        err = grid_error(rate, segment)
        @test err isa ArgumentError && occursin("is not an integer", err.msg)
    end
    # The allowance is two units in the last place, not more: at 3·10⁷
    # samples a product two units above the integer is accepted and one
    # three units above it refused. The bound takes over from 10⁻⁹ at 2²²
    # samples, where two units reach 1.9·10⁻⁹.
    @test grid_error(nextfloat(3.0e7, 2), 1.0) === nothing
    three = grid_error(nextfloat(3.0e7, 3), 1.0)
    @test three isa ArgumentError && occursin("is not an integer", three.msg)
    @test grid_error(nextfloat(4194304.0, 2), 1.0) === nothing
    @test grid_error(prevfloat(4194304.0, 2), 1.0) === nothing
    low = grid_error(prevfloat(4194304.0, 3), 1.0)
    @test low isa ArgumentError && occursin("is not an integer", low.msg)
    # The allowance never reaches half a sample: from 2⁵⁰ samples on two
    # units in the last place are one half, and the bound stays at a
    # quarter. A half-integer product at 2⁵⁰ is refused; a quarter there,
    # one unit from the integer, is accepted.
    half = grid_error(2.0^50 + 0.5, 1.0)
    @test 2.0^50 + 0.5 != round(2.0^50 + 0.5)
    @test half isa ArgumentError && occursin("is not an integer", half.msg)
    @test grid_error(2.0^50 + 0.25, 1.0) === nothing
    # From 2⁵¹ samples on one unit in the last place of the product is half
    # a sample, and the product of two decimal inputs lies up to one unit
    # from its integer: 70368744177665.1 Hz on segments of 60 s is
    # 4 222 124 650 659 906 samples, and half a sample less in Float64. The
    # grid test would refuse such a product although it is an integer, and
    # from 2⁵² on it could refuse nothing; an infinite product has no count.
    # All are refused before the grid test, with a message of their own.
    # 900719925474099.3 Hz on segments of 5 s is 2⁵² + 0.5 samples, which
    # Float64 holds as 2⁵². The largest integer below 2⁵¹ passes.
    @test 70368744177665.1 * 60.0 == 4222124650659905.5
    for (rate, segment) in (
        (2.0^51, 1.0),
        (2.0^51 + 0.5, 1.0),
        (70368744177665.1, 60.0),
        (2.0^52 - 1.0, 1.0),
        (2.0^52, 1.0),
        (900719925474099.3, 5.0),
        (2.0^53, 1.0),
        (2.0^62, 4.0),
        (1.0e300, 1.0e9),
    )
        err = grid_error(rate, segment)
        @test err isa ArgumentError
        @test err isa ArgumentError &&
              startswith(err.msg, "[CONFIG]") &&
              occursin("a segment holds fewer than 2⁵¹ samples", err.msg)
    end
    @test grid_error(2.0^51 - 1.0, 1.0) === nothing
    # The storage estimate judges the samples and the segments of the run
    # as Float64 before it converts them: from 2⁵³ on it refuses, where it
    # ended in an error of the conversion to an integer from 2⁶³. One day of
    # segments of 1 s holds 9 006 336 000 000 000 samples at 1.0424·10¹¹ Hz,
    # below 2⁵³ = 9 007 199 254 740 992, and 9 008 064 000 000 000 at
    # 1.0426·10¹¹ Hz, above it.
    crowded(rate; speed_up = 8640.0) = begin
        cfg = valid_test_cfg()
        cfg["physics"]["sample_rate"] = rate
        cfg["physics"]["segment_duration_sec"] = 1.0
        cfg["simulation"]["speed_up"] = speed_up
        cfg
    end
    counted = with_logger(NullLogger()) do
        TelemetryCore.estimate_artifacts(crowded(1.0424e11))
    end
    @test counted.n_segments == 86_400
    @test counted.n_points == 9_006_336_000_000_000
    @test_throws "[CONFIG] The run would hold 9.008064e15 samples" TelemetryCore.estimate_artifacts(
        crowded(1.0426e11),
    )
    @test_throws "[CONFIG] The run would hold 8.64e19 samples" TelemetryCore.check_storage_limits(
        crowded(1.0e15),
    )
    # A mission span beyond the millisecond grid is refused by its keys
    # before the estimate counts anything.
    @test_throws "[CONFIG] simulation.mission_wall_seconds × simulation.speed_up = 1.0e31 s of mission time is beyond the millisecond grid" TelemetryCore.check_storage_limits(
        crowded(4.0; speed_up = 1.0e30),
    )
    # A span of more segments than the estimate counts lies within the grid:
    # a mission of 9.0·10¹² s after an initial downtime of 10⁸ days, each
    # below 2⁵³ ms, holds 1.764·10¹⁶ segments of 1 ms.
    lengthy(rate) = begin
        cfg = crowded(rate; speed_up = 9.0e11)
        cfg["physics"]["segment_duration_sec"] = 0.001
        cfg["simulation"]["initial_downtime_days"] = 1.0e8
        cfg
    end
    @test_throws "[CONFIG] The run would hold 1.764e16 samples in 1.764e16 segments, more than the storage estimate counts" TelemetryCore.check_storage_limits(
        lengthy(1000.0),
    )
    # So for a run whose samples could be counted and whose segments cannot.
    @test_throws "[CONFIG] The run would hold 1.764e15 samples in 1.764e16 segments, more than the storage estimate counts" TelemetryCore.estimate_artifacts(
        lengthy(100.0),
    )
end

@testset "Data root inside a package depot" begin
    mktempdir() do depot
        installed = joinpath(depot, "packages", "DeepSpaceTelemetry", "abcde")
        @test TelemetryCore.inside_depot(joinpath(installed, "data"), [depot])
        @test TelemetryCore.inside_depot(joinpath(depot, "packages"), [depot])
        @test !TelemetryCore.inside_depot(joinpath(depot, "packages-of-mine"), [depot])
        @test !TelemetryCore.inside_depot(joinpath(depot, "dev", "X", "data"), [depot])
        @test !TelemetryCore.inside_depot(joinpath(installed, "data"), ["", tempname()])
    end
end

@testset "Seasonal extension without a peak day" begin
    cfg = valid_test_cfg()
    cfg["contacts"] = Dict{String,Any}("seasonal_extension_hours" => 4.0)
    @test any(contains("season_peak_day_of_year"), config_warnings(cfg))
    cfg["contacts"]["season_peak_day_of_year"] = 89.0
    @test !any(contains("season_peak_day_of_year"), config_warnings(cfg))
    cfg["contacts"] = Dict{String,Any}("seasonal_extension_hours" => 0.0)
    @test !any(contains("season_peak_day_of_year"), config_warnings(cfg))
end

@testset "A season period without a finite seasonal phase" begin
    base = valid_test_cfg()
    function seasonal(pairs...)
        cfg = deepcopy(base)
        cfg["contacts"] = Dict{String,Any}(pairs...)
        return cfg
    end
    refusal = "[CONFIG] contacts.season_period_days = "
    # Peak day 172 (the default): the phase is taken up to 194 days from it
    # and overflows below 2 pi 194 / floatmax = 6.78e-306 days.
    for period in (6.7e-306, 1.0e-306, 5.0e-324)
        cfg = seasonal("season_period_days" => period, "seasonal_extension_hours" => 1.0)
        # The accessor also reads the snapshot of a finished run and takes
        # the period: the validation of a live configuration refuses it.
        @test TelemetryCore.contacts_settings(cfg).season_period_days == period
        @test_throws refusal * string(period) TelemetryCore.validate_config(cfg)
    end
    for period in (6.9e-306, 1.0e-300, 365.25, Inf)
        cfg = seasonal("season_period_days" => period, "seasonal_extension_hours" => 1.0)
        @test TelemetryCore.contacts_settings(cfg).season_period_days == period
        @test TelemetryCore.validate_config(cfg) isa AbstractDict
    end
    # Peak day 1: up to 365 days, 2 pi 365 / floatmax = 1.2757e-305 days.
    peak_first(period) = seasonal(
        "season_period_days" => period,
        "seasonal_extension_hours" => 1.0,
        "season_peak_day_of_year" => 1.0,
    )
    @test_throws refusal * "1.27e-305" TelemetryCore.validate_config(peak_first(1.27e-305))
    @test TelemetryCore.validate_config(peak_first(1.28e-305)) isa AbstractDict
    # The message names the days and the peak day.
    @test_throws "194.0 days from season_peak_day_of_year = 172.0" TelemetryCore.validate_config(
        seasonal("season_period_days" => 1.0e-306, "seasonal_extension_hours" => 1.0),
    )
    # Where the generator takes no phase the period is not judged: no
    # extension, an extension that rounds to 0 s, an explicit schedule.
    for cfg in (
        seasonal("season_period_days" => 1.0e-306),
        seasonal("season_period_days" => 1.0e-306, "seasonal_extension_hours" => 1.0e-5),
        seasonal(
            "season_period_days" => 1.0e-306,
            "seasonal_extension_hours" => 1.0,
            "passes" => Any[Dict{String,Any}(
                "start" => "2035-01-01T08:00:00",
                "duration_hours" => 8.0,
            ),],
        ),
    )
        @test TelemetryCore.validate_config(cfg) isa AbstractDict
    end
    # An extension of half a second rounds to 1 s: the phase is taken.
    @test_throws refusal TelemetryCore.validate_config(
        seasonal("season_period_days" => 1.0e-306, "seasonal_extension_hours" => 1.4e-4),
    )
end

@testset "Bandwidth profile shapes and edges" begin
    start = Time(8, 0, 0)
    dur = Second(8 * 3600)
    mid = DateTime(2030, 1, 1, 12, 0, 0)
    edge = DateTime(2030, 1, 1, 8, 0, 0)

    # The sigmoid profile opens at (tanh(0) + tanh(k)) / 2 ≈ 0.5, not at zero.
    sig = TelemetryCore.VisibilityModel(start, dur, "sigmoid")
    @test isapprox(TelemetryCore.get_bandwidth_factor(sig, edge), 0.5, atol = 0.01)

    # Steepness monotonicity: a steeper sigmoid is closer to saturation at
    # quarter-session than a shallow one.
    quarter = DateTime(2030, 1, 1, 10, 0, 0)
    shallow = TelemetryCore.VisibilityModel(start, dur, "sigmoid", 3.0, 0.15)
    steep = TelemetryCore.VisibilityModel(start, dur, "sigmoid", 50.0, 0.15)
    @test TelemetryCore.get_bandwidth_factor(steep, quarter) >
          TelemetryCore.get_bandwidth_factor(shallow, quarter)

    # Gaussian: unit peak at mid-session; smaller sigma → narrower pass.
    narrow = TelemetryCore.VisibilityModel(start, dur, "gaussian", 10.0, 0.05)
    wide = TelemetryCore.VisibilityModel(start, dur, "gaussian", 10.0, 0.30)
    @test isapprox(TelemetryCore.get_bandwidth_factor(narrow, mid), 1.0, atol = 1e-6)
    @test TelemetryCore.get_bandwidth_factor(narrow, quarter) <
          TelemetryCore.get_bandwidth_factor(wide, quarter)

    # Three-argument constructor carries the documented default shapes.
    default_model = TelemetryCore.VisibilityModel(start, dur, "gaussian")
    @test default_model.sigmoid_steepness == 10.0
    @test default_model.gaussian_sigma == 0.15
end

@testset "Safe CSV write (backup rotation)" begin
    mktempdir() do tmp
        p = joinpath(tmp, "res.csv")
        TelemetryCore.safe_csv_write(p, DataFrame(a = [1]))
        TelemetryCore.safe_csv_write(p, DataFrame(a = [2]))
        TelemetryCore.safe_csv_write(p, DataFrame(a = [3]))
        @test isfile(joinpath(tmp, "res#1.csv"))
        @test isfile(joinpath(tmp, "res#2.csv"))
        @test TelemetryCore.read_table(p).a == [3]
        @test TelemetryCore.read_table(joinpath(tmp, "res#1.csv")).a == [1]
    end
end

@testset "Batch wire format and run discovery" begin
    @test TelemetryCore.batch_name(7, true) == "LIVE_batch_7"
    @test TelemetryCore.batch_name(1200, false) == "ARCH_batch_1200"
    @test TelemetryCore.batch_id("LIVE_batch_42") == 42
    @test TelemetryCore.batch_id("ARCH_batch_9#1") == 0 # backup copy: not a batch
    @test TelemetryCore.batch_id("stray") == 0
    @test TelemetryCore.is_live_batch("LIVE_batch_3")
    @test !TelemetryCore.is_live_batch("ARCH_batch_3")
    @test TelemetryCore.is_archive_batch("ARCH_batch_3")
    @test TelemetryCore.is_batch_name("LIVE_batch_3") &&
          TelemetryCore.is_batch_name("ARCH_batch_3")
    @test !TelemetryCore.is_batch_name("events_tx.csv")

    # latest_run_id: only directories carrying a snapshot count; newest by mtime wins.
    saved_root = TelemetryCore.DATA_ROOT[]
    mktempdir() do tmp
        TelemetryCore.DATA_ROOT[] = tmp
        try
            @test TelemetryCore.latest_run_id() === nothing
            root = TelemetryCore.runs_root()
            mkpath(joinpath(root, "stray_dir")) # no snapshot: never a candidate
            for name in ("RUN_old", "RUN_new")
                mkpath(joinpath(root, name))
                touch(joinpath(root, name, "config_snapshot.toml"))
                sleep(0.05) # distinct directory mtimes
            end
            @test TelemetryCore.latest_run_id() == "RUN_new"
        finally
            TelemetryCore.DATA_ROOT[] = saved_root
        end
    end
end

@testset "Configuration accessors (single-sourced bounds)" begin
    # Defaults for an absent section, and the builders reading through the
    # same accessor the validator uses.
    tel = TelemetryCore.telemetry_settings(Dict{String,Any}())
    @test tel.session_start == Time(8) && tel.session_duration == Second(8 * 3600)
    @test tel.max_inflight_batches == 5 && tel.min_link_factor == 0.05
    vm = TelemetryCore.visibility_model(
        Dict{String,Any}(
            "telemetry" => Dict{String,Any}(
                "session_start" => "20:00:00",
                "session_duration_hours" => 6.0,
                "bandwidth_profile" => "gaussian",
                "gaussian_sigma" => 0.2,
            ),
        ),
    )
    @test vm.session_start == Time(20) &&
          vm.profile == "gaussian" &&
          vm.gaussian_sigma == 0.2
    @test_throws ArgumentError TelemetryCore.telemetry_settings(
        Dict{String,Any}("telemetry" => Dict{String,Any}("max_inflight_batches" => 0)),
    )

    loss = TelemetryCore.loss_channel_settings(Dict{String,Any}())
    @test !loss.enabled && loss.model == "bernoulli" && loss.max_retries == 3
    # A malformed-but-disabled section fails fast through every consumer.
    disabled_bad = Dict{String,Any}(
        "packet_loss" => Dict{String,Any}("enabled" => false, "p_loss_bad" => 2.0),
    )
    @test_throws ArgumentError TelemetryCore.loss_channel_settings(disabled_bad)
    @test_throws ArgumentError ChannelEffects.build_loss_model(disabled_bad, 1)
    @test_throws ArgumentError ChannelEffects.loss_retry_limit(disabled_bad)

    events = TelemetryCore.disruption_event_settings(
        Dict{String,Any}(
            "disruption" => Dict{String,Any}(
                "events" => Any[Dict{String,Any}(
                    "start_day" => 1.5,
                    "duration_hours" => 2.0,
                ),],
            ),
        ),
    )
    @test length(events) == 1 && events[1].start_day == 1.5 && events[1].severity == 1.0
    @test events[1].type == "link_disruption" && events[1].loss_multiplier == 1.0
    @test_throws ArgumentError TelemetryCore.disruption_event_settings(
        Dict{String,Any}("disruption" => Dict{String,Any}("events" => Any["not a table"])),
    )
end

@testset "Retired configuration keys (3.0.0)" begin
    # validate_config rejects every key retired at 3.0.0 with its remedy
    # named; the accessors read a snapshot that still holds one, as the
    # snapshots of earlier runs do.
    message_of(f) =
        try
            f()
            ""
        catch e
            sprint(showerror, e)
        end
    retired = (
        ("post_processing", "expand_to_pointwise_masks", true, "RunAdapter.delivered_rows"),
        ("post_processing", "target_event_rows", Any[-1], "RunAdapter.delivered_rows"),
        ("supervision", "watchdog_sec", 30.0, "no effect since 2.8.0"),
        ("storage", "onboard_capacity_days", 14.0, "telemetry.onboard_capacity_days"),
        ("storage", "bytes_plot", 1.0e6, "implementation calibration"),
        ("storage", "bytes_pointwise_cell", 10.0, "implementation calibration"),
    )
    for (section, key, value, remedy) in retired
        cfg = valid_test_cfg()
        get!(Dict{String,Any}, cfg, section)[key] = value
        message = message_of(() -> TelemetryCore.validate_config(cfg))
        @test occursin("$section.$key was removed at 3.0.0", message)
        @test occursin(remedy, message)
    end
    snapshot = valid_test_cfg()
    snapshot["post_processing"] = Dict{String,Any}("expand_to_pointwise_masks" => true)
    snapshot["supervision"] = Dict{String,Any}("watchdog_sec" => 30.0)
    snapshot["storage"]["onboard_capacity_days"] = 7.0
    @test TelemetryCore.post_processing_settings(snapshot).generate_mask_timeline
    @test TelemetryCore.supervision_settings(snapshot).max_restarts == 3
    @test TelemetryCore.onboard_capacity(snapshot).days == 7.0
    snapshot["telemetry"]["onboard_capacity_days"] = 7.0
    @test_throws ArgumentError TelemetryCore.onboard_capacity(snapshot)
    # The removals of 1.0.0 are pruned: such a key is an unknown key now.
    old = valid_test_cfg()
    old["physics"]["signal_injection_probability"] = 0.02
    @test_logs (:warn, r"Unrecognized key physics.signal_injection_probability") match_mode =
        :any TelemetryCore.validate_config(old)
    @test TelemetryCore.reject_removed_key(
        Dict{String,Any}(),
        "supervision",
        "watchdog_sec",
    ) === nothing
    @test TelemetryCore.validate_config(valid_test_cfg()) isa AbstractDict
end

@testset "Configuration accessors: physics and supervision" begin
    phys = TelemetryCore.physics_settings(valid_test_cfg())
    @test phys.data_source == "synthetic" && phys.batch_size == 10
    bad = valid_test_cfg()
    bad["physics"]["data_source"] = "tape"
    @test_throws ArgumentError TelemetryCore.physics_settings(bad)
    @test_throws ArgumentError TelemetryCore.physics_settings(
        Dict{String,Any}("physics" => Dict{String,Any}("sample_rate" => 4.0)),
    ) # required keys
    geometry = (sample_rate = 0.3, segment_duration_sec = 5.0, batch_size = 10)
    @test TelemetryCore.samples_per_segment(0.3, 5.0) == 2
    @test TelemetryCore.points_per_batch(geometry) == 20
    @test_throws ArgumentError TelemetryCore.samples_per_segment(0.1, 5.0)
    sup = TelemetryCore.supervision_settings(Dict{String,Any}())
    @test sup == (on_component_failure = "abort", max_restarts = 3)
    @test_throws ArgumentError TelemetryCore.supervision_settings(
        Dict{String,Any}("supervision" => Dict{String,Any}("max_restarts" => -1)),
    )
end

@testset "Configuration accessors: label spans and the payload grid" begin
    # [[labels]] entries come back in file order with a default label; an
    # empty span (start > end) is returned as declared.
    cfg = valid_test_cfg()
    cfg["labels"] = Any[
        Dict{String,Any}(
            "label" => "mbhb_1",
            "label_start_index" => 100,
            "label_end_index" => 2500,
        ),
        Dict{String,Any}("label_start_index" => 50, "label_end_index" => 10),
    ]
    spans = TelemetryCore.label_settings(cfg)
    @test spans isa Vector{TelemetryCore.LabelSpan} && length(spans) == 2
    @test spans[1] == TelemetryCore.LabelSpan("mbhb_1", 100, 2500)
    @test spans[2].label == "label 2"
    @test spans[2].row_first > spans[2].row_last
    @test isempty(TelemetryCore.label_settings(valid_test_cfg()))

    # Row 1 sits at the origin; 4 Hz puts row 17281 at origin + 4320 s.
    origin = DateTime(2035, 1, 1, 4, 48)
    fs = 4.0
    @test TelemetryCore.payload_row_time(origin, fs, 1) == origin
    @test TelemetryCore.payload_row_time(origin, fs, 17281) == DateTime(2035, 1, 1, 6)
    @test TelemetryCore.payload_time_row(origin, fs, DateTime(2035, 1, 1, 6)) == 17281
    @test TelemetryCore.payload_time_row(
        origin,
        fs,
        TelemetryCore.payload_row_time(origin, fs, 4801),
    ) == 4801
    @test TelemetryCore.mission_epoch(valid_test_cfg()) == DateTime(2035, 1, 1, 6)
    downtime = valid_test_cfg()
    downtime["simulation"]["initial_downtime_days"] = 0.05
    @test TelemetryCore.payload_origin(downtime) ==
          DateTime(2035, 1, 1, 6) - Hour(1) - Minute(12)
    downtime["provenance"] = Dict{String,Any}("payload_origin" => "2035-01-01T03:00:00")
    @test TelemetryCore.payload_origin(downtime) == DateTime(2035, 1, 1, 3)
    # 10 s × 3600 → 10 mission hours after the epoch
    @test TelemetryCore.mission_end(valid_test_cfg()) == DateTime(2035, 1, 1, 16)
end

@testset "Configuration accessors: dashboard" begin
    # Absent section: the launcher terminals default open, the receiver
    # status panel default off; every flag is validated as a boolean.
    db = TelemetryCore.dashboard_settings(Dict{String,Any}())
    @test db.open_live_viewer && db.open_receiver_log && db.open_emitter_log
    @test db.receiver_status_panel == false
    cfg = valid_test_cfg()
    cfg["dashboard"] = Dict{String,Any}("receiver_status_panel" => true)
    @test TelemetryCore.dashboard_settings(cfg).receiver_status_panel
    @test TelemetryCore.validate_config(cfg) isa AbstractDict
    cfg["dashboard"]["receiver_status_panel"] = "yes"
    err = try
        TelemetryCore.dashboard_settings(cfg)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError &&
          occursin("[CONFIG] dashboard.receiver_status_panel", err.msg)
    @test_throws ArgumentError TelemetryCore.validate_config(cfg)
end

@testset "Capacity balance and profile-mean guardrail" begin
    start, dur = Time(8), Second(8 * 3600)
    mean_of(profile; k = 10.0, σ = 0.15) =
        TelemetryCore.profile_mean(TelemetryCore.VisibilityModel(start, dur, profile, k, σ))
    @test mean_of("flat") ≈ 1.0 atol = 1e-12
    @test mean_of("sine") ≈ 0.5 atol = 1e-9
    @test mean_of("sigmoid") ≈ log(cosh(10.0)) / 10 rtol = 1e-9
    @test mean_of("sigmoid"; k = 4.0) ≈ log(cosh(4.0)) / 4 rtol = 1e-9
    # σ √(2π) erf(1 / (2√2 σ)) at σ = 0.15, evaluated to 12 digits offline.
    @test mean_of("gaussian") ≈ 0.375671592766 rtol = 1e-9
    @test mean_of("gaussian"; σ = 0.3) > mean_of("gaussian")

    # Abstraction form: 20 batches/h × 0.5 × 8 h = 80 batches per pass against
    # 600 s batches, 144 per day.
    base = valid_test_cfg()
    balance = TelemetryCore.capacity_balance(base)
    @test !balance.rate_form
    @test balance.pass_hours ≈ 8.0 rtol = 1e-12
    @test balance.capacity_per_pass ≈ 80.0 rtol = 1e-9
    @test balance.produced_per_day ≈ 144.0 rtol = 1e-12

    # Rate pair under a shaped profile: the validator warns with the profile
    # mean and the balance; under the flat profile it stays silent.
    rates = deepcopy(base)
    delete!(rates["telemetry"], "max_batches_per_hour")
    rates["telemetry"]["downlink_kbps"] = 230.0
    rates["telemetry"]["onboard_data_rate_kbps"] = 75.0
    shaped = TelemetryCore.capacity_balance(rates)
    @test shaped.rate_form
    @test shaped.capacity_per_pass ≈ 3600 / (600 * 75 / 230) * 0.5 * 8 rtol = 1e-9
    @test_logs (:warn, r"mean 0\.5 over the pass") match_mode=:any TelemetryCore.validate_config(
        rates,
    )
    rates["telemetry"]["bandwidth_profile"] = "flat"
    records, _ = Test.collect_test_logs(() -> TelemetryCore.validate_config(rates))
    @test !any(occursin("pass profile", string(r.message)) for r in records)
    @test TelemetryCore.capacity_balance(rates).profile_mean ≈ 1.0 rtol = 1e-12
end

@testset "Run identifier and configuration hash" begin
    cfg = valid_test_cfg()
    h = TelemetryCore.config_sha256(cfg)
    @test length(h) == 64
    # The provenance section is not part of the parameter identity.
    stamped = deepcopy(cfg)
    stamped["provenance"] =
        Dict{String,Any}("platform" => Dict{String,Any}("hostname" => "x"))
    @test TelemetryCore.config_sha256(stamped) == h
    changed = deepcopy(cfg)
    changed["simulation"]["speed_up"] = 2 * cfg["simulation"]["speed_up"]
    @test TelemetryCore.config_sha256(changed) != h
    id = TelemetryCore.generate_run_id(cfg)
    @test occursin(r"^RUN_cfg=[0-9a-f]{8}_pid=\d+_t=\d{8}_\d{6}$", id)
    @test startswith(id, "RUN_cfg=" * first(h, 8))
end

@testset "Manifest resolution" begin
    mktempdir() do dir
        project = joinpath(dir, "Project.toml")
        write(project, "")
        @test TelemetryCore.manifest_beside(project) === nothing
        plain = joinpath(dir, "Manifest.toml")
        touch(plain)
        @test TelemetryCore.manifest_beside(project) == plain
        versioned = joinpath(dir, "Manifest-v$(VERSION.major).$(VERSION.minor).toml")
        touch(versioned)
        @test TelemetryCore.manifest_beside(project) == versioned
        resolved = TelemetryCore.active_manifest_path(project)
        expected =
            isdefined(Base, :project_file_manifest_path) ?
            Base.project_file_manifest_path(project) :
            TelemetryCore.manifest_beside(project)
        @test resolved isa String && endswith(resolved, ".toml") && resolved == expected
    end
end

@testset "Session-figure keys and the figure-stage RAM estimate" begin
    base = valid_test_cfg()
    pp = TelemetryCore.post_processing_settings(base)
    @test pp.session_figures === true && pp.session_figures_max === 0
    for (key, value) in (
        ("session_figures", "yes"),
        ("session_figures_max", -1),
        ("session_figures_max", 2.5),
    )
        bad = valid_test_cfg()
        bad["post_processing"] = Dict{String,Any}(key => value)
        @test_throws ArgumentError TelemetryCore.post_processing_settings(bad)
        @test_throws ArgumentError TelemetryCore.validate_config(bad)
    end
    for key in ("session_figures", "session_figures_max")
        @test key in TelemetryCore.KNOWN_CONFIG_KEYS["post_processing"]
    end

    # The estimator counts two files (PNG and PDF) per session figure.
    est = TelemetryCore.estimate_artifacts(base)
    off = valid_test_cfg()
    off["post_processing"] = Dict{String,Any}("session_figures" => false)
    windows = (est.file_count - TelemetryCore.estimate_artifacts(off).file_count) ÷ 2
    @test windows >= 1
    capped = valid_test_cfg()
    capped["post_processing"] = Dict{String,Any}("session_figures_max" => 1)
    @test est.file_count - TelemetryCore.estimate_artifacts(capped).file_count ==
          2 * (windows - 1)
    loose = valid_test_cfg()
    loose["post_processing"] = Dict{String,Any}("session_figures_max" => 10_000)
    @test TelemetryCore.estimate_artifacts(loose).file_count == est.file_count

    # The figure stage enters the RAM gate with a fixed term and one per
    # metrics row.
    calibration = TelemetryCore.STORAGE_CALIBRATION
    @test est.figure_ram_bytes ≈
          calibration.bytes_figure_stage +
          min(est.metrics_rows, 3 * est.n_batches) * calibration.bytes_figure_row
    tight = valid_test_cfg()
    tight["storage"] = merge(
        get(tight, "storage", Dict{String,Any}()),
        Dict{String,Any}("max_ram_gb" => 0.1),
    )
    @test_throws TelemetryCore.StorageBudgetError with_logger(NullLogger()) do
        TelemetryCore.check_storage_limits(tight)
    end
end

@testset "Table I/O: stated column types and the timestamp form" begin
    mktempdir() do dir
        path = joinpath(dir, "events.csv")
        table = DataFrame(
            SimTime = [
                DateTime(2035, 1, 4, 12, 0, 36),
                DateTime(2035, 1, 1, 6, 18, 21, 600),
                DateTime(2026, 9, 24, 2, 1, 17, 51),
            ],
            Batch = ["ARCH_batch_1", "LIVE_batch_2", "SCHEDULED"],
            AvailableAt = [missing, DateTime(2035, 1, 4, 13), missing],
            Delay_Hours = [missing, 1.5, missing],
            Live = [false, true, false],
        )
        @test TelemetryCore.write_table(path, table) == path
        @test readlines(path) == [
            "SimTime,Batch,AvailableAt,Delay_Hours,Live",
            "2035-01-04T12:00:36.0,ARCH_batch_1,,,false",
            "2035-01-01T06:18:21.6,LIVE_batch_2,2035-01-04T13:00:00.0,1.5,true",
            "2026-09-24T02:01:17.051,SCHEDULED,,,false",
        ]
        back = TelemetryCore.read_table(path)
        @test eltype(back.SimTime) === DateTime && eltype(back.Batch) === String
        @test eltype(back.AvailableAt) === Union{Missing,DateTime}
        @test back.SimTime == table.SimTime && isequal(back.AvailableAt, table.AvailableAt)
        @test back.Live == table.Live && isequal(back.Delay_Hours, table.Delay_Hours)
        # Appending keeps one header and the same form.
        TelemetryCore.write_table(path, table[1:1, :]; append = true)
        @test length(readlines(path)) == 5
        @test last(readlines(path)) == "2035-01-04T12:00:36.0,ARCH_batch_1,,,false"
        # A second round trip reproduces the file byte for byte.
        again = joinpath(dir, "again.csv")
        TelemetryCore.write_table(again, TelemetryCore.read_table(path))
        @test read(again) == read(path)
        @test TelemetryCore.timestamp_text(missing) === missing
    end
end

@testset "Declared-hole feed writer" begin
    mktempdir() do dir
        origin = DateTime(2035, 1, 1, 4, 48)
        feed = TelemetryCore.HoleFeed(dir, origin, 4.0, 2400)
        t = DateTime(2035, 1, 1, 9)
        # Rows given directly; an empty range writes nothing.
        @test TelemetryCore.declare_hole!(feed, t, "lost", "LIVE_batch_3", 4801:7200)
        @test !TelemetryCore.declare_hole!(feed, t, "lost", "LIVE_batch_4", 10:9)
        @test countlines(joinpath(dir, "holes.csv")) == 2
        # A generation gap on the payload grid; an empty gap writes nothing.
        @test TelemetryCore.declare_gap_hole!(
            feed,
            t,
            "scheduled",
            DateTime(2035, 1, 1, 6),
            DateTime(2035, 1, 1, 6, 10),
        )
        @test !TelemetryCore.declare_gap_hole!(
            feed,
            t,
            "scheduled",
            DateTime(2035, 1, 1, 6),
            DateTime(2035, 1, 1, 6),
        )
        # A batch: rows from its payload_row stamp; a batch without one is refused.
        stamped = joinpath(dir, "ground", "LIVE_batch_5")
        mkpath(stamped)
        write(
            joinpath(stamped, "metadata.json"),
            """{"batch_id":5,"payload_row":7201,"segment_count":1,""" *
            """"content_epoch":"2035-01-01T05:18:00","created_at":"2035-01-01T05:19:00"}""",
        )
        @test TelemetryCore.declare_batch_hole!(feed, t, "pruned", stamped)
        unstamped = joinpath(dir, "ground", "ARCH_batch_2")
        mkpath(unstamped)
        @test_throws ArgumentError TelemetryCore.declare_batch_hole!(
            feed,
            t,
            "pruned",
            unstamped,
        )

        held = TelemetryCore.read_hole_feed(dir)
        @test nrow(held) == 3
        @test names(held) == [
            "DeclaredAt",
            "Cause",
            "Batch",
            "RowFirst",
            "RowLast",
            "ContentStart",
            "ContentEnd",
        ]
        @test eltype(held.DeclaredAt) == DateTime
        @test held.Cause == ["lost", "scheduled", "pruned"]
        @test ismissing(held.Batch[2])
        @test held.RowFirst[2] == 17281 && held.RowLast[2] == 19680
        @test held.ContentStart[2] == DateTime(2035, 1, 1, 6) &&
              held.ContentEnd[2] == DateTime(2035, 1, 1, 6, 10)
        @test held.ContentStart[1] == TelemetryCore.payload_row_time(origin, 4.0, 4801)
        @test held.RowFirst[3] == 7201 && held.RowLast[3] == 9600
        # The cursor: rows beyond the first `after`; an absent feed is an empty table.
        @test nrow(TelemetryCore.read_hole_feed(dir; after = 2)) == 1
        @test nrow(TelemetryCore.read_hole_feed(dir; after = 9)) == 0
        absent = TelemetryCore.read_hole_feed(joinpath(dir, "none"))
        @test nrow(absent) == 0 && names(absent) == names(held)

        # The start of an open recorder gap, nothing once it has closed.
        rec = joinpath(dir, "rec")
        mkpath(rec)
        TelemetryCore.log_tx_event(rec, DateTime(2035, 1, 1, 5), "RECORDER", "gap_start")
        @test TelemetryCore.open_recorder_gap_start(rec) == DateTime(2035, 1, 1, 5)
        @test TelemetryCore.open_recorder_gap(rec)
        TelemetryCore.log_tx_event(rec, DateTime(2035, 1, 1, 6), "RECORDER", "gap_end")
        @test TelemetryCore.open_recorder_gap_start(rec) === nothing
        @test !TelemetryCore.open_recorder_gap(rec)
        empty_dir = joinpath(dir, "empty")
        mkpath(empty_dir)
        @test TelemetryCore.open_recorder_gap_start(empty_dir) === nothing
    end
end

@testset "Public driver entry points" begin
    for (mod, names) in (
        (
            TelemetryCore,
            (
                :load_config,
                :tick_configuration,
                :validate_config,
                :run_directory,
                :DATA_ROOT,
            ),
        ),
        (Supervisor, (:run_mission, :complete_run, :figure_backend_loaded)),
        (Sweeps, (:run_sweep, :summarize_run)),
        (Masks, (:gap_table,)),
        (Export, (:export_hdf5, :hdf5_available)),
        (Publication, (:export_publication_figures,)),
        (
            Metrology,
            (:run_end, :record_end, :generation_end, :receiver_end, :discarded_batches),
        ),
    )
        for name in names
            @test Base.ispublic(mod, name)
        end
    end
end

@testset "Default data root of installed copies" begin
    # An installed copy writes outside the `packages` directory that `Pkg.gc`
    # removes with its version.
    mktempdir() do depot
        root = joinpath(depot, "packages", "DeepSpaceTelemetry", "abcde")
        other = joinpath(depot, "dev", "DeepSpaceTelemetry")
        withenv("DEEPSPACETELEMETRY_DATA" => nothing) do
            saved = copy(DEPOT_PATH)
            try
                empty!(DEPOT_PATH)
                push!(DEPOT_PATH, depot)
                @test TelemetryCore.default_data_root(root) ==
                      joinpath(depot, "deepspacetelemetry", "data")
                @test TelemetryCore.default_data_root(other) == joinpath(other, "data")
            finally
                empty!(DEPOT_PATH)
                append!(DEPOT_PATH, saved)
            end
        end
        withenv("DEEPSPACETELEMETRY_DATA" => joinpath(depot, "mine")) do
            @test TelemetryCore.default_data_root(root) == joinpath(depot, "mine")
        end
    end
end

@testset "Spans and counts bounded at their keys" begin
    quiet(f) = with_logger(f, NullLogger())
    set(cfg, section, key, value) = (get!(Dict{String,Any}, cfg, section)[key] = value; cfg)
    function tick_cfg()
        cfg = valid_test_cfg()
        delete!(cfg["simulation"], "speed_up")
        delete!(cfg["simulation"], "mission_wall_seconds")
        cfg["simulation"]["mode"] = "tick"
        cfg["simulation"]["mission_days"] = 1.0
        return cfg
    end
    # The error of the whole validation, or `nothing`.
    refusal(cfg) =
        try
            quiet(() -> TelemetryCore.validate_config(cfg))
            nothing
        catch e
            e
        end
    # The error of a call, or `nothing`.
    caught(f) =
        try
            f()
            nothing
        catch e
            e
        end

    # Non-ASCII signs of the messages, from their code points: middle dot, multiplication sign, 2^53.
    dot = Char(0x00b7)
    times = Char(0x00d7)
    sup53 = "$(Char(0x2075))$(Char(0x00b3))"
    days_bound = "1.04$(dot)10$(Char(0x2078)) days"
    seconds_bound = "9.0$(dot)10$(Char(0x00b9))$(Char(0x00b2)) s"
    hours_bound = "2.5$(dot)10$(Char(0x2079)) h"
    mib_bound = "8.6$(dot)10$(Char(0x2079)) MiB"
    grid(subject, bound) =
        subject * " is beyond the millisecond grid: a duration is below 2$sup53 ms ($bound)"

    # Group A: spans beyond the millisecond grid, each refused value also by the validation.
    # Each is stored with the key the message of the validation must name.
    refused = Tuple{Dict{String,Any},String}[]
    function refuse!(cfg, f, msg, key::String)
        @test_throws msg f(cfg)
        push!(refused, (cfg, key))
        return nothing
    end

    @test TelemetryCore.mission_days_setting(
        set(tick_cfg(), "simulation", "mission_days", 1.0e8),
    ) == 1.0e8
    refuse!(
        set(tick_cfg(), "simulation", "mission_days", 1.1e8),
        TelemetryCore.mission_days_setting,
        grid("[CONFIG] simulation.mission_days = 1.1e8 days", days_bound),
        "simulation.mission_days",
    )
    # An integer value times the unit must not wrap.
    @test TelemetryCore.checked_span(2, :h, "x") === 2.0
    @test_throws "[CONFIG] x = 4611686018427387904 h is beyond the millisecond grid" TelemetryCore.checked_span(
        2^62,
        :h,
        "x",
    )
    @test_throws ArgumentError TelemetryCore.checked_span(1.0, :weeks, "x")

    @test TelemetryCore.mission_wall_seconds(
        set(valid_test_cfg(), "simulation", "mission_wall_seconds", 9.0e12),
    ) == 9.0e12
    refuse!(
        set(valid_test_cfg(), "simulation", "mission_wall_seconds", 9.1e12),
        TelemetryCore.mission_wall_seconds,
        grid("[CONFIG] simulation.mission_wall_seconds = 9.1e12 s", seconds_bound),
        "simulation.mission_wall_seconds",
    )

    @test TelemetryCore.mission_span_days(
        set(valid_test_cfg(), "simulation", "mission_wall_seconds", 2.5e9),
    ) == 2.5e9 * 3600.0 / 86_400.0
    refuse!(
        set(valid_test_cfg(), "simulation", "mission_wall_seconds", 2.6e9),
        TelemetryCore.mission_span_days,
        "[CONFIG] simulation.mission_wall_seconds $times simulation.speed_up = 9.36e12 s of mission time is beyond the millisecond grid: a mission spans less than 2$sup53 ms ($days_bound)",
        "simulation.speed_up",
    )

    @test TelemetryCore.simulation_settings(
        set(valid_test_cfg(), "simulation", "initial_downtime_days", 1.0e8),
    ).initial_downtime_days == 1.0e8
    refuse!(
        set(valid_test_cfg(), "simulation", "initial_downtime_days", 1.1e8),
        TelemetryCore.simulation_settings,
        grid("[CONFIG] simulation.initial_downtime_days = 1.1e8 days", days_bound),
        "simulation.initial_downtime_days",
    )

    # The recorder capacity is a count of batches, not a span on the clock:
    # 6.0e13 days of batches of 600 s are 8.64e15 batches, below 2^53, and
    # 7.0e13 days are 1.008e16.
    capacity = TelemetryCore.onboard_capacity(
        set(valid_test_cfg(), "telemetry", "onboard_capacity_days", 6.0e13),
    )
    @test capacity.days == 6.0e13
    @test capacity.batches == 8_640_000_000_000_000
    refuse!(
        set(valid_test_cfg(), "telemetry", "onboard_capacity_days", 7.0e13),
        TelemetryCore.onboard_capacity,
        "[CONFIG] telemetry.onboard_capacity_days = 7.0e13 days is the production of 1.008e16 batches of 600.0 s: the recorder capacity is counted in batches, fewer than 2$sup53",
        "telemetry.onboard_capacity_days",
    )

    telemetry = TelemetryCore.telemetry_settings(
        set(valid_test_cfg(), "telemetry", "range_million_km", 1.3e12),
    )
    @test isapprox(
        telemetry.round_trip_light_time_sec,
        2 * 1.3e12 * 1e9 / 299_792_458;
        rtol = 1e-12,
    )
    far = set(valid_test_cfg(), "telemetry", "range_million_km", 1.4e12)
    refuse!(
        far,
        TelemetryCore.telemetry_settings,
        "[CONFIG] telemetry.range_million_km = 1.4e12 gives a round-trip light time of",
        "telemetry.range_million_km",
    )
    far_err = caught(() -> TelemetryCore.telemetry_settings(far))
    @test occursin(
        "s, beyond the millisecond grid: a delay is below 2$sup53 ms ($seconds_bound)",
        far_err.msg,
    )

    function physics_cfg(r, s, b)
        cfg = valid_test_cfg()
        merge!(
            cfg["physics"],
            Dict{String,Any}(
                "sample_rate" => r,
                "segment_duration_sec" => s,
                "batch_size" => b,
            ),
        )
        return cfg
    end
    @test TelemetryCore.physics_settings(physics_cfg(1.0e-3, 1.0e9, 9000)).batch_size ==
          9000
    refuse!(
        physics_cfg(1.0e-3, 1.0e9, 9008),
        TelemetryCore.physics_settings,
        "[CONFIG] physics.batch_size $times physics.segment_duration_sec = 9.008e12 s is beyond the millisecond grid: a batch spans less than 2$sup53 ms ($seconds_bound)",
        "physics.segment_duration_sec",
    )
    # The rows of a batch are an integer product, judged by the validation
    # after the sample grid: 2^40 samples per segment in batches of 2^23 - 1
    # segments stay below 2^63 rows, and 2^23 segments reach it.
    most = physics_cfg(2.0^40, 1.0, 2^23 - 1)
    @test refusal(most) === nothing
    @test TelemetryCore.points_per_batch(TelemetryCore.physics_settings(most)) ==
          (2^23 - 1) * 2^40
    wrapped = refusal(physics_cfg(2.0^40, 1.0, 2^23))
    @test wrapped isa ArgumentError
    @test wrapped.msg ==
          "[CONFIG] physics.batch_size $times physics.sample_rate $times physics.segment_duration_sec = 9.223372036854776e18: a batch holds fewer than 2$(Char(0x2076))$(Char(0x00b3)) payload rows."
    # A sample count two units in the last place below 2^40 passes the grid
    # test and is counted as 2^40 samples.
    near = physics_cfg(2.0^40 - 2.0^-12, 1.0, 2^23)
    err = refusal(near)
    @test err isa ArgumentError
    @test err.msg ==
          "[CONFIG] physics.batch_size $times physics.sample_rate $times physics.segment_duration_sec = 9.223372036854776e18: a batch holds fewer than 2$(Char(0x2076))$(Char(0x00b3)) payload rows."
    below = physics_cfg(2.0^40 - 2.0^-12, 1.0, 2^23 - 1)
    @test refusal(below) === nothing
    @test TelemetryCore.points_per_batch(TelemetryCore.physics_settings(below)) ==
          (2^23 - 1) * 2^40

    # The ground processing budget annotates a figure and is not placed on
    # the clock: it has no bound of this kind.
    @test TelemetryCore.ground_settings(
        set(valid_test_cfg(), "ground", "processing_latency_hours", 2.6e9),
    ).processing_latency_hours == 2.6e9

    for key in ("alert_lookback_hours", "delivery_requirement_hours")
        settings = TelemetryCore.post_processing_settings(
            set(valid_test_cfg(), "post_processing", key, 2.5e9),
        )
        @test getproperty(settings, Symbol(key)) == 2.5e9
        refuse!(
            set(valid_test_cfg(), "post_processing", key, 2.6e9),
            TelemetryCore.post_processing_settings,
            grid("[CONFIG] post_processing.$key = 2.6e9 h", hours_bound),
            "post_processing.$key",
        )
    end

    function event_cfg(pairs...)
        cfg = valid_test_cfg()
        event = Dict{String,Any}("start_day" => 0.25, "duration_hours" => 2.0, pairs...)
        cfg["disruption"] = Dict{String,Any}("events" => Any[event])
        return cfg
    end
    result = TelemetryCore.disruption_event_settings(event_cfg("start_day" => 1.0e8))
    @test only(result).start_day == 1.0e8
    refuse!(
        event_cfg("start_day" => 1.1e8),
        TelemetryCore.disruption_event_settings,
        grid("[CONFIG] disruption.events[1].start_day = 1.1e8 days", days_bound),
        "disruption.events[1].start_day",
    )
    result = TelemetryCore.disruption_event_settings(event_cfg("duration_hours" => 2.5e9))
    @test only(result).duration_hours == 2.5e9
    refuse!(
        event_cfg("duration_hours" => 2.6e9),
        TelemetryCore.disruption_event_settings,
        grid("[CONFIG] disruption.events[1].duration_hours = 2.6e9 h", hours_bound),
        "disruption.events[1].duration_hours",
    )
    result = TelemetryCore.disruption_event_settings(event_cfg("recovery_hours" => 2.5e9))
    @test only(result).recovery_hours == 2.5e9
    refuse!(
        event_cfg("recovery_hours" => 2.6e9),
        TelemetryCore.disruption_event_settings,
        grid("[CONFIG] disruption.events[1].recovery_hours = 2.6e9 h", hours_bound),
        "disruption.events[1].recovery_hours",
    )
    # The recovery is not read for a gap in generation.
    result = TelemetryCore.disruption_event_settings(
        event_cfg("affects" => "generation", "recovery_hours" => 2.6e9),
    )
    @test only(result).recovery_hours == 2.6e9
    result = TelemetryCore.disruption_event_settings(
        event_cfg("affects" => "generation", "recovery_hours" => Inf),
    )
    @test only(result).recovery_hours == Inf

    grace = TelemetryCore.retention_settings(
        set(valid_test_cfg(), "retention", "grace_hours", 2.5e9),
    )
    @test grace.grace == Millisecond(9_000_000_000_000_000)
    refuse!(
        set(valid_test_cfg(), "retention", "grace_hours", 2.6e9),
        TelemetryCore.retention_settings,
        grid("[CONFIG] retention.grace_hours = 2.6e9 h", hours_bound),
        "retention.grace_hours",
    )
    rotate = TelemetryCore.retention_settings(
        set(valid_test_cfg(), "retention", "log_rotate_mb", 8.5e9),
    )
    @test rotate.log_rotate_bytes == 8_912_896_000_000_000
    refuse!(
        set(valid_test_cfg(), "retention", "log_rotate_mb", 9.0e9),
        TelemetryCore.retention_settings,
        "[CONFIG] retention.log_rotate_mb = 9.0e9 is beyond the size a log is counted to: below 2$sup53 bytes ($mib_bound)",
        "retention.log_rotate_mb",
    )

    for (cfg, key) in refused
        err = refusal(cfg)
        @test err isa ArgumentError
        @test startswith(err.msg, "[CONFIG]")
        @test occursin(key, err.msg)
    end

    # Group B: integers beyond the range of Int.
    @test TelemetryCore.checked_integer(Int128(typemax(Int)), "x") === typemax(Int)
    @test TelemetryCore.checked_integer(Int128(typemin(Int)), "x") === typemin(Int)
    @test_throws "[CONFIG] x = 9223372036854775808 is beyond the range of a 64-bit integer" TelemetryCore.checked_integer(
        Int128(2)^63,
        "x",
    )
    @test_throws "[CONFIG] x = -9223372036854775809 is beyond the range of a 64-bit integer" TelemetryCore.checked_integer(
        -Int128(2)^63 - 1,
        "x",
    )
    @test_throws "[CONFIG] x = 1180591620717411303424 is beyond the range of a 64-bit integer" TelemetryCore.checked_integer(
        big(2)^70,
        "x",
    )

    large = TOML.parse("v = 9223372036854775808")["v"]
    @test large isa Integer && !(large isa Int)
    for (section, key) in (
        ("physics", "batch_size"),
        ("simulation", "rng_seed"),
        ("telemetry", "max_inflight_batches"),
        ("supervision", "max_restarts"),
        ("storage", "max_file_count"),
        ("post_processing", "session_figures_max"),
    )
        err = refusal(set(valid_test_cfg(), section, key, large))
        @test err isa ArgumentError
        @test err.msg ==
              "[CONFIG] $section.$key = 9223372036854775808 is beyond the range of a 64-bit integer."
    end
    retries_cfg = valid_test_cfg()
    retries_cfg["packet_loss"] = Dict{String,Any}(
        "enabled" => true,
        "model" => "bernoulli",
        "p_loss" => 0.1,
        "max_retries" => large,
    )
    err = refusal(retries_cfg)
    @test err isa ArgumentError
    @test err.msg ==
          "[CONFIG] packet_loss.max_retries = 9223372036854775808 is beyond the range of a 64-bit integer."
    label_cfg = valid_test_cfg()
    label_cfg["labels"] = Any[Dict{String,Any}(
        "label" => "a",
        "label_start_index" => 1,
        "label_end_index" => large,
    )]
    err = refusal(label_cfg)
    @test err isa ArgumentError
    @test err.msg ==
          "[CONFIG] labels[1].label_end_index = 9223372036854775808 is beyond the range of a 64-bit integer."
    @test TelemetryCore.simulation_settings(
        set(valid_test_cfg(), "simulation", "rng_seed", typemax(Int)),
    ).rng_seed === typemax(Int)

    # Group C: a duration that rounds to 0 ms (half a millisecond is 1.39e-7 h).
    @test TelemetryCore.hours_period(1.4e-7, "x"; positive = true) == Millisecond(1)
    @test_throws "[CONFIG] x = 1.38e-7 h rounds to 0 ms" TelemetryCore.hours_period(
        1.38e-7,
        "x";
        positive = true,
    )
    # Without `positive`, a delay may round to zero.
    @test TelemetryCore.hours_period(1.38e-7, "x") == Millisecond(0)
    pass_cfg(h) = set(
        valid_test_cfg(),
        "contacts",
        "passes",
        Any[Dict{String,Any}("start" => "2035-01-01T08:00:00", "duration_hours" => h)],
    )
    @test_throws "[CONFIG] contacts.passes[1].duration_hours = 1.0e-7 h rounds to 0 ms: a duration is at least 1 ms on the millisecond grid" TelemetryCore.contacts_settings(
        pass_cfg(1.0e-7),
    )
    w = only(TelemetryCore.contacts_settings(pass_cfg(1.5e-7)).passes)
    @test w.stop - w.start == Millisecond(1)

    period_cfg(h) = set(
        valid_test_cfg(),
        "contacts",
        "low_latency_periods",
        Any[Dict{String,Any}("start" => "2035-01-01T20:00:00", "duration_hours" => h)],
    )
    @test_throws "[CONFIG] contacts.low_latency_periods[1].duration_hours = 1.0e-7 h rounds to 0 ms" TelemetryCore.contacts_settings(
        period_cfg(1.0e-7),
    )
    period = only(TelemetryCore.contacts_settings(period_cfg(1.5e-7)).low_latency_periods)
    @test period.stop - period.start == Millisecond(1)

    mktempdir() do dir
        path = joinpath(dir, "schedule.csv")
        write(path, "Start,DurationHours\n2035-01-01T08:00:00,1e-7\n")
        cfg = set(valid_test_cfg(), "contacts", "schedule_csv", path)
        @test_throws "[CONFIG] contacts.schedule_csv row 1 DurationHours = 1.0e-7 h rounds to 0 ms" TelemetryCore.contacts_settings(
            cfg,
        )
        write(path, "Start,DurationHours\n2035-01-01T08:00:00,1.5e-7\n")
        row = only(TelemetryCore.contacts_settings(cfg).passes)
        @test row.stop - row.start == Millisecond(1)
    end

    markers(pairs...) = set(
        valid_test_cfg(),
        "events",
        "markers",
        Any[Dict{String,Any}("time" => "2035-01-01T07:00:00", "label" => "A", pairs...)],
    )
    @test_throws "[CONFIG] events.markers[1].low_latency_duration_hours = 1.0e-7 h rounds to 0 ms" TelemetryCore.event_marker_settings(
        markers("low_latency_duration_hours" => 1.0e-7),
    )
    # No period is asked for at zero duration.
    result =
        TelemetryCore.event_marker_settings(markers("low_latency_duration_hours" => 0.0))
    @test only(result).low_latency_duration_hours == 0.0
    # A delay may round to zero.
    delayed =
        markers("low_latency_duration_hours" => 1.0, "low_latency_after_hours" => 1.0e-7)
    marker_period = only(TelemetryCore.contacts_settings(delayed).low_latency_periods)
    @test marker_period.start == DateTime(2035, 1, 1, 7)
    @test marker_period.stop - marker_period.start == Millisecond(3_600_000)

    # Group D: the storage estimate with counts near the integer range.
    for r in (2^62, typemax(Int))
        cfg = valid_test_cfg()
        cfg["packet_loss"] = Dict{String,Any}(
            "enabled" => true,
            "model" => "bernoulli",
            "p_loss" => 0.1,
            "on_loss" => "retransmit",
            "max_retries" => r,
        )
        est = quiet(() -> TelemetryCore.estimate_artifacts(cfg))
        # Each batch has r rows of failed attempts and a handful of others
        # (generation, transmission, the last attempt, ingestion): between
        # r and r + 10 rows of one size per batch.
        rows = est.event_bytes / Float64(TelemetryCore.STORAGE_CALIBRATION.bytes_event_row)
        @test 0.999999 * est.n_batches * Float64(r) <=
              rows <=
              est.n_batches * (Float64(r) + 10.0)
        # A loss probability of 0.1 to the power r + 1 is zero: every segment is delivered.
        @test est.prunable_files == est.n_segments
        @test_throws TelemetryCore.StorageBudgetError quiet(
            () -> TelemetryCore.check_storage_limits(cfg),
        )
    end

    cfg = tick_cfg()
    cfg["simulation"]["mission_days"] = 20.0
    merge!(
        cfg["physics"],
        Dict{String,Any}(
            "sample_rate" => 1000.0,
            "segment_duration_sec" => 0.001,
            "batch_size" => 1,
        ),
    )
    est = quiet(() -> TelemetryCore.estimate_artifacts(cfg))
    @test est.n_batches == 1_728_000_000
    # Four metrics rows per batch at least, one cell per row and batch; the product of the counts exceeds 2^63.
    @test est.replay_ram_bytes >=
          4 * 1.728e9^2 * Float64(TelemetryCore.STORAGE_CALIBRATION.bytes_replay_cell)
    # And little more: the rows of the bandwidth steps are a few thousand.
    @test est.replay_ram_bytes <=
          4.01 * 1.728e9^2 * Float64(TelemetryCore.STORAGE_CALIBRATION.bytes_replay_cell)
    @test_throws "Post-processing replay RAM estimate" quiet(
        () -> TelemetryCore.check_storage_limits(cfg),
    )

    # Group E: a series in UTF-16 or UTF-32 is refused, not read as garbage.
    mktempdir() do dir
        text = "Time,Amplitude\n0,5\n1,6\n"
        path = joinpath(dir, "series.csv")
        write(path, vcat(UInt8[0xef, 0xbb, 0xbf], Vector{UInt8}(text)))
        @test TelemetryCore.csv_header(path) == ["Time", "Amplitude"]
        encodings = (
            vcat(UInt8[0xff, 0xfe], reinterpret(UInt8, htol.(transcode(UInt16, text)))),
            vcat(UInt8[0xfe, 0xff], reinterpret(UInt8, hton.(transcode(UInt16, text)))),
            collect(reinterpret(UInt8, htol.(transcode(UInt16, text)))),
            vcat(
                UInt8[0xff, 0xfe, 0x00, 0x00],
                reinterpret(UInt8, htol.(UInt32.(collect(text)))),
            ),
            # UTF-16LE without a byte-order mark and a name that holds a code
            # unit with a line-feed byte: the parser ends its first row inside
            # the name, and the NUL stands in the first cell of the second row,
            # not at its head.
            UInt8[
                0x2f,
                0x63,
                0x0a,
                0x4e,
                0x41,
                0x00,
                0x0a,
                0x00,
                0x30,
                0x00,
                0x0a,
                0x00,
                0x31,
                0x00,
                0x0a,
                0x00,
            ],
            # UTF-16LE without a byte-order mark and a name of two CJK characters:
            # the header row holds no NUL, the first data row does.
            UInt8[
                0x2f,
                0x63,
                0x45,
                0x5e,
                0x0a,
                0x00,
                0x30,
                0x00,
                0x0a,
                0x00,
                0x31,
                0x00,
                0x0a,
                0x00,
            ],
        )
        for bytes in encodings
            write(path, bytes)
            @test_throws ArgumentError TelemetryCore.csv_header(path)
            @test_throws "not UTF-8 text" TelemetryCore.csv_header(path)
            cfg = valid_test_cfg()
            merge!(
                cfg["physics"],
                Dict{String,Any}(
                    "data_source" => "external",
                    "external_data_path" => path,
                    "sample_rate" => 1.0,
                    "segment_duration_sec" => 2.0,
                ),
            )
            err = refusal(cfg)
            @test err isa ArgumentError
            @test startswith(
                err.msg,
                "[CONFIG] physics.external_data_path cannot be read ($path)",
            )
            @test occursin("not UTF-8 text", err.msg)
        end
        write(path, last(encodings))
        @test TelemetryCore.wide_encoding(path) == true
        write(path, encodings[end-1])
        @test TelemetryCore.wide_encoding(path) == true
        write(path, text)
        @test TelemetryCore.wide_encoding(path) == false

        # A NUL in a cell of a column that is not read is no sign of another encoding.
        write(path, "Time,Note,Amplitude\n0,\0,1.0\n1,a,2.0\n")
        @test TelemetryCore.wide_encoding(path) == false
        @test TelemetryCore.csv_header(path) == ["Time", "Note", "Amplitude"]
        cfg = valid_test_cfg()
        merge!(
            cfg["physics"],
            Dict{String,Any}(
                "data_source" => "external",
                "external_data_path" => path,
                "sample_rate" => 1.0,
                "segment_duration_sec" => 2.0,
            ),
        )
        @test refusal(cfg) === nothing

        # Stated limit: a NUL in the first cell of the first data row is taken
        # for the sign of another encoding, in a UTF-8 file too.
        write(path, "Note,Amplitude\na\0b,1.0\nc,2.0\n")
        @test TelemetryCore.wide_encoding(path) == true
        @test_throws "not UTF-8 text" TelemetryCore.csv_header(path)

        # A gzipped series: its raw bytes hold NUL bytes, the parser reads it
        # after decompression.
        packed = joinpath(dir, "packed.csv.gz")
        write(
            packed,
            hex2bytes(
                "1f8b08000000000002ff0bc9cc4dd571cc2dc8c92c294d49e532d031e432d431e202007b450da517000000",
            ),
        )
        @test 0x00 in read(packed)
        @test TelemetryCore.wide_encoding(packed) == false
        @test TelemetryCore.csv_header(packed) == ["Time", "Amplitude"]
        @test TelemetryCore.csv_row_count(packed) == 2
    end

    # Group F: label rows, marker instants and the years of an instant.
    # 10^16 rows at 1e9 Hz are 1e7 s; a thousand times the row leaves Int64.
    @test TelemetryCore.payload_row_time(DateTime(2035), 1.0e9, 10^16 + 1) ==
          DateTime(2035) + Millisecond(10_000_000_000)

    function labelled(first, last)
        cfg = valid_test_cfg()
        cfg["labels"] = Any[Dict{String,Any}(
            "label" => "a",
            "label_start_index" => first,
            "label_end_index" => last,
        )]
        return cfg
    end
    # The valid configuration samples at 4 Hz; the bound of a row is the
    # millisecond grid. 9.0e12 s after the origin are 9.0e15 ms, below 2^53;
    # the instant lies in the year 287 233, which a table writes in full.
    @test refusal(labelled(1, 36_000_000_000_000)) === nothing
    err = refusal(labelled(1, 36_100_000_000_000))
    @test err isa ArgumentError
    @test err.msg ==
          "[CONFIG] labels[1].label_end_index = 36100000000000 lies 9.025e12 s after the payload origin at physics.sample_rate = 4.0 Hz, beyond the millisecond grid: a payload row lies below 2$sup53 ms ($seconds_bound)."
    err = refusal(labelled(10^16, 10^16))
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] labels[1].label_start_index = 10000000000000000 lies 2.5e15 s after the payload origin at physics.sample_rate = 4.0 Hz",
    )

    function marked(time)
        cfg = valid_test_cfg()
        merge!(
            cfg["physics"],
            Dict{String,Any}("sample_rate" => 1.0e8, "segment_duration_sec" => 1.0),
        )
        cfg["events"] = Dict{String,Any}(
            "markers" => Any[Dict{String,Any}("time" => time, "label" => "far")],
        )
        return cfg
    end
    @test refusal(marked("2035-01-02T00:00:00")) === nothing
    err = refusal(marked("9999-12-31T00:00:00"))
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] events.markers: the time of the marker \"far\" (9999-12-31T00:00:00) lies ",
    )
    @test occursin(
        "payload rows from the payload origin at physics.sample_rate = 1.0e8 Hz: a payload row is counted below 2$sup53.",
        err.msg,
    )

    # The years of an instant.
    @test TelemetryCore.parsed_datetime("9999-12-31T23:59:59", "x") ==
          DateTime(9999, 12, 31, 23, 59, 59)
    @test TelemetryCore.parsed_datetime("0000-01-01T00:00:00", "x") == DateTime(0)
    @test_throws "[CONFIG] x = 10000-01-01T00:00:00 lies outside the years 0000 to 9999" TelemetryCore.parsed_datetime(
        "10000-01-01T00:00:00",
        "x",
    )
    @test_throws "lies outside the years 0000 to 9999" TelemetryCore.parsed_datetime(
        "-0001-01-01T00:00:00",
        "x",
    )
    err = refusal(
        set(valid_test_cfg(), "simulation", "start_sim_time", "292277025-01-01T00:00:00"),
    )
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] simulation.start_sim_time = 292277025-01-01T00:00:00 lies outside the years 0000 to 9999",
    )
    # A year of nine digits passes the range of DateTime and comes back near
    # 2034: it is judged as written. So is a year of five digits.
    @test_throws "[CONFIG] x = 584556084-01-01T00:00:00 writes its year with a sign or with more than four digits" TelemetryCore.parsed_datetime(
        "584556084-01-01T00:00:00",
        "x",
    )
    @test_throws "[CONFIG] x = 02035-01-01T00:00:00 writes its year with a sign or with more than four digits" TelemetryCore.parsed_datetime(
        "02035-01-01T00:00:00",
        "x",
    )
    # The parser reads a sign; the year is judged as written.
    @test_throws "[CONFIG] x = +2035-01-01T00:00:00 writes its year with a sign or with more than four digits" TelemetryCore.parsed_datetime(
        "+2035-01-01T00:00:00",
        "x",
    )
    @test TelemetryCore.parsed_datetime(DateTime(2035), "x") == DateTime(2035)
    @test TelemetryCore.parsed_datetime("2035-01-01", "x") == DateTime(2035)

    # (e) The record of a run may leave the years 0000 to 9999: 10 s of wall
    # time at a speed-up of 3600 are a mission of 10 h, 100 s are 100 h.
    late = set(valid_test_cfg(), "simulation", "start_sim_time", "9999-12-31T00:00:00")
    set(late, "simulation", "mission_wall_seconds", 100.0)
    # The mission ends on 10000-01-04; its tables write that year in full.
    @test refusal(late) === nothing
    early = set(valid_test_cfg(), "simulation", "start_sim_time", "0000-01-01T00:00:00")
    set(early, "simulation", "initial_downtime_days", 1.0)
    # The payload origin lies in the year before 0000.
    @test refusal(early) === nothing

    # (f) The text of an instant in a table.
    @test TelemetryCore.timestamp_text(DateTime(9999, 12, 31, 23, 59, 59, 999)) ==
          "9999-12-31T23:59:59.999"
    @test TelemetryCore.timestamp_text(DateTime(0)) == "0000-01-01T00:00:00.0"
    @test TelemetryCore.timestamp_text(DateTime(2035, 1, 4, 12, 0, 36)) ==
          "2035-01-04T12:00:36.0"
    # Outside the years 0000 to 9999 the whole year is written, with a sign
    # before the year 0000.
    @test TelemetryCore.timestamp_text(DateTime(10000)) == "10000-01-01T00:00:00.0"
    @test TelemetryCore.timestamp_text(DateTime(287234)) == "287234-01-01T00:00:00.0"
    @test TelemetryCore.timestamp_text(DateTime(10020, 7, 25, 10)) ==
          "10020-07-25T10:00:00.0"
    @test TelemetryCore.timestamp_text(DateTime(-1, 12, 31)) == "-0001-12-31T00:00:00.0"
    @test TelemetryCore.timestamp_text(DateTime(-5, 3, 4, 5, 6, 7, 89)) ==
          "-0005-03-04T05:06:07.089"
    # The format of the standard library writes the last four digits of the year.
    @test Dates.format(DateTime(287234), Dates.ISODateTimeFormat) == "7234-01-01T00:00:00.0"
    for t in (
        DateTime(9999, 12, 31, 23, 59, 59, 999),
        DateTime(0),
        DateTime(2035, 1, 4, 12, 0, 36),
        DateTime(10000),
        DateTime(287234),
        DateTime(10020, 7, 25, 10),
        DateTime(-1, 12, 31),
        DateTime(-5, 3, 4, 5, 6, 7, 89),
    )
        @test DateTime(TelemetryCore.timestamp_text(t)) == t
    end
    @test TelemetryCore.timestamp_text(missing) === missing
    mktempdir() do dir
        instants = [
            DateTime(2035, 1, 1, 18),
            DateTime(10020, 7, 25, 10),
            DateTime(-5),
            DateTime(287233, 8, 24, 22),
        ]
        path = joinpath(dir, "events_tx.csv")
        TelemetryCore.write_table(
            path,
            (SimTime = instants, Batch = fill("SCHEDULED", 4), Event = fill("gap_end", 4)),
        )
        @test TelemetryCore.read_table(path).SimTime == instants
        @test readlines(path)[3] == "10020-07-25T10:00:00.0,SCHEDULED,gap_end"
    end
end

@testset "Bounds and instants after the review of the whole range" begin
    quiet(f) = with_logger(f, NullLogger())
    function tick_cfg()
        cfg = valid_test_cfg()
        delete!(cfg["simulation"], "speed_up")
        delete!(cfg["simulation"], "mission_wall_seconds")
        cfg["simulation"]["mode"] = "tick"
        cfg["simulation"]["mission_days"] = 1.0
        return cfg
    end
    # The error of the whole validation, or `nothing`.
    refusal(cfg) =
        try
            quiet(() -> TelemetryCore.validate_config(cfg))
            nothing
        catch e
            e
        end

    # An instant written as a year alone, or as a year and a month, is read
    # as the parser reads it: the year is judged by its digits.
    @test TelemetryCore.parsed_datetime("2035", "x") == DateTime(2035)
    @test TelemetryCore.parsed_datetime("0035", "x") == DateTime(35)
    @test TelemetryCore.parsed_datetime("35", "x") == DateTime(35)
    @test TelemetryCore.parsed_datetime("2035-06", "x") == DateTime(2035, 6)
    # Eight digits without a hyphen are a year of eight digits to the parser.
    @test_throws "[CONFIG] x = 20350101 lies outside the years 0000 to 9999" TelemetryCore.parsed_datetime(
        "20350101",
        "x",
    )
    cfg = valid_test_cfg()
    cfg["simulation"]["start_sim_time"] = "2035"
    @test refusal(cfg) === nothing
    @test TelemetryCore.mission_epoch(cfg) == DateTime(2035)

    # A mission span that rounds to 0 ms has no horizon after its epoch:
    # half a millisecond is 5.787e-9 days.
    cfg = tick_cfg()
    cfg["simulation"]["mission_days"] = 5.7e-9
    err = refusal(cfg)
    @test err isa ArgumentError
    @test startswith(
        err.msg,
        "[CONFIG] The mission spans 5.7e-9 days, which rounds to 0 ms: the mission clock needs a horizon at least 1 ms after its epoch",
    )
    cfg["simulation"]["mission_days"] = 1.0e-12
    @test refusal(cfg) isa ArgumentError
    cfg["simulation"]["mission_days"] = 5.9e-9
    @test refusal(cfg) === nothing
    # Wall mode: 1e-7 s at a speed-up of 3600 are 0.36 ms of mission time.
    cfg = valid_test_cfg()
    cfg["simulation"]["mission_wall_seconds"] = 1.0e-7
    err = refusal(cfg)
    @test err isa ArgumentError && occursin("which rounds to 0 ms", err.msg)
    cfg["simulation"]["mission_wall_seconds"] = 1.5e-7
    @test refusal(cfg) === nothing

    # A daily window that rounds to 0 s (it is counted in whole seconds:
    # half a second is 1.389e-4 h) is taken, with a warning under the daily
    # generator: the window has no length on a date where neither the
    # seasonal extension nor an exception gives it one.
    zero_session = "telemetry.session_duration_hours rounds to 0 s"
    cfg = valid_test_cfg()
    cfg["telemetry"]["session_duration_hours"] = 1.0e-4
    @test refusal(cfg) === nothing
    @test any(contains(zero_session), config_warnings(cfg))
    @test TelemetryCore.visibility_model(cfg).session_duration == Second(0)
    # With an extension of 1 h the window of the peak day is that hour,
    # centred on the session start at 08:00.
    extended = deepcopy(cfg)
    extended["contacts"] = Dict{String,Any}(
        "seasonal_extension_hours" => 1.0,
        "season_peak_day_of_year" => 1.0,
    )
    @test refusal(extended) === nothing
    window = TelemetryCore.nominal_window(
        TelemetryCore.visibility_model(extended),
        Date(2035, 1, 1),
    )
    @test (window.start, window.stop) ==
          (DateTime(2035, 1, 1, 7, 30), DateTime(2035, 1, 1, 8, 30))
    cfg["telemetry"]["session_duration_hours"] = 1.4e-4
    @test refusal(cfg) === nothing
    @test !any(contains(zero_session), config_warnings(cfg))
    @test TelemetryCore.visibility_model(cfg).session_duration == Second(1)
    # An explicit pass list replaces the daily window: no warning.
    cfg["telemetry"]["session_duration_hours"] = 1.0e-4
    cfg["contacts"] = Dict{String,Any}(
        "passes" => Any[Dict{String,Any}(
            "start" => "2035-01-01T08:00:00",
            "duration_hours" => 8.0,
        ),],
    )
    @test refusal(cfg) === nothing
    @test !any(contains(zero_session), config_warnings(cfg))

    # The marker bound between 2^53 and 2^63 rows: at 1e8 Hz a marker three
    # years after the origin lies 9.47e15 rows from it, one of two years
    # 6.3e15.
    function marked(time)
        cfg = valid_test_cfg()
        merge!(
            cfg["physics"],
            Dict{String,Any}("sample_rate" => 1.0e8, "segment_duration_sec" => 1.0),
        )
        cfg["events"] = Dict{String,Any}(
            "markers" => Any[Dict{String,Any}("time" => time, "label" => "far")],
        )
        return cfg
    end
    @test refusal(marked("2037-01-01T06:00:00")) === nothing
    err = refusal(marked("2038-01-01T06:00:00"))
    @test err isa ArgumentError
    @test occursin("lies 9.46944e15 payload rows from the payload origin", err.msg)

    # The bounds of label and marker rows are taken against the origin of
    # the run to come, not against the [provenance] of a snapshot reused as
    # a configuration: its plan computes the origin anew.
    cfg = marked("9000-01-01T00:00:05")
    cfg["simulation"]["start_sim_time"] = "9000-01-01T00:00:00"
    @test refusal(cfg) === nothing
    cfg["provenance"] = Dict{String,Any}("payload_origin" => "2035-01-01T00:00:00")
    @test refusal(cfg) === nothing
    @test TelemetryCore.payload_origin(cfg) == DateTime(2035)
    @test TelemetryCore.configured_payload_origin(cfg) == DateTime(9000)
    cfg["simulation"]["initial_downtime_days"] = 0.25
    @test TelemetryCore.configured_payload_origin(cfg) == DateTime(8999, 12, 31, 18)
    cfg["provenance"]["payload_origin"] = "not an instant"
    @test refusal(cfg) === nothing

    # An integer literal beyond the range of Float64 is infinite as a
    # number of the configuration.
    @test_throws "[CONFIG] x must be finite" TelemetryCore.checked_number(
        big(10)^400,
        "x";
        finite = true,
    )
    @test_throws "[CONFIG] x must be finite" TelemetryCore.checked_number(
        -big(10)^400,
        "x";
        finite = true,
    )
    @test TelemetryCore.checked_number(big(10)^400, "x") == Inf
    @test TelemetryCore.checked_number(big(10)^30, "x"; finite = true) == 1.0e30

    # Payload bytes are proportional to samples times columns, also where
    # that product leaves the integers: 7.9e15 samples in 2048 columns.
    function wide(days)
        cfg = tick_cfg()
        cfg["simulation"]["mission_days"] = days
        merge!(
            cfg["physics"],
            Dict{String,Any}(
                "data_source" => "external",
                "external_data_columns" => Any["c$i" for i in 1:2048],
                "sample_rate" => 1.0e9,
                "segment_duration_sec" => 1.0,
                "batch_size" => 1,
            ),
        )
        return quiet(() -> TelemetryCore.estimate_artifacts(cfg))
    end
    small, large = wide(1.0), wide(92.0)
    @test large.n_points == 7_948_800_000_000_000
    @test large.n_columns == 2048
    @test large.payload_bytes > 0
    @test isapprox(
        large.payload_bytes / large.n_points,
        small.payload_bytes / small.n_points;
        rtol = 1e-12,
    )

    # A byte-order mark alone decides for a header without a line end, a
    # delimiter or an ASCII character: UTF-16LE of two letters beyond U+00FF.
    mktempdir() do dir
        path = joinpath(dir, "marked.csv")
        write(path, UInt8[0xff, 0xfe, 0x01, 0x01, 0x02, 0x02])
        @test TelemetryCore.wide_encoding(path) == true
        @test_throws "not UTF-8 text" TelemetryCore.csv_header(path)
        # Without the mark, a line end leaves its NUL at the head of the
        # second row (little-endian) or at the end of the first (big-endian).
        write(path, UInt8[0x01, 0x01, 0x0a, 0x00, 0x02, 0x02, 0x0a, 0x00])
        @test TelemetryCore.wide_encoding(path) == true
        write(path, UInt8[0x01, 0x01, 0x00, 0x0a, 0x02, 0x02, 0x00, 0x0a])
        @test TelemetryCore.wide_encoding(path) == true
        # Stated limit: a header alone, without a mark, a line end or an
        # ASCII character, is not recognised.
        write(path, UInt8[0x01, 0x01, 0x02, 0x02])
        @test TelemetryCore.wide_encoding(path) == false
    end
end

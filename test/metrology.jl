# Metrology: alert latency, delivery delay, contact schedule and low-latency periods, event markers.

@testset "Alert-latency metrology (synthetic schedule)" begin
    # Four archive batches of blind-spot backlog, then two live batches;
    # realized deliveries follow the live-first / archive-newest-first
    # doctrine, the counterfactual FIFO drain re-assigns the same completions.
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3) # 3 segments × 60 s
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                """,
            )
        end
        epochs = Dict(
            "ARCH_batch_1" => t0 - 4D,
            "ARCH_batch_2" => t0 - 3D,
            "ARCH_batch_3" => t0 - 2D,
            "ARCH_batch_4" => t0 - D,
            "LIVE_batch_5" => t0,
            "LIVE_batch_6" => t0 + D,
        )
        for (name, epoch) in epochs
            bdir = mkpath(joinpath(dir, "ground", name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        completions = [
            ("LIVE_batch_5", t0 + Minute(4)),
            ("ARCH_batch_4", t0 + Minute(5)),
            ("ARCH_batch_3", t0 + Minute(6)),
            ("LIVE_batch_6", t0 + Minute(7)),
            ("ARCH_batch_2", t0 + Minute(8)),
            ("ARCH_batch_1", t0 + Minute(9)),
        ]
        for (name, t) in completions
            TelemetryCore.log_rx_event(dir, t, name, "ingested", 0)
        end

        schedule = Metrology.delivery_schedule(dir)
        @test [b.name for b in schedule] == ["ARCH_batch_$i" for i in 1:4] ∪ ["LIVE_batch_5", "LIVE_batch_6"]
        fifo = Dict(b.name => b.fifo_available_at for b in schedule)
        @test fifo["ARCH_batch_1"] == t0 + Minute(4) &&
              fifo["ARCH_batch_4"] == t0 + Minute(7)
        @test fifo["LIVE_batch_5"] == t0 + Minute(8) &&
              fifo["LIVE_batch_6"] == t0 + Minute(9)
        @test Metrology.batch_containing(schedule, t0 - Millisecond(1)).name ==
              "ARCH_batch_4"
        @test Metrology.batch_containing(schedule, t0 - 4D - Millisecond(1)) === nothing

        table = Metrology.alert_latency_table(dir; lookback_hours = 0.25)
        @test table.Lookback_Hours ≈ [0.0, 0.05, 0.1, 0.15, 0.2, 0.25] rtol = 1e-12
        @test table.N_Alerts == fill(2, 6)
        minutes = x -> x / 60
        # Window-completeness medians over the two alerts (LIVE_5 at
        # t0 + 3 min, LIVE_6 at t0 + 6 min): realized completions 4, 5, 6, 7,
        # 8, 9 min for LIVE_5, ARCH_4, ARCH_3, LIVE_6, ARCH_2, ARCH_1; the
        # FIFO drain hands the same instants to ARCH_1 … LIVE_6 in order. The
        # window [t_m − δ, t_m) holds only the alert batch for δ ≤ D and one
        # older batch per further D.
        @test table.LIFO_Median_Hours ≈ minutes.([1.0, 1.0, 1.5, 2.0, 3.0, 4.0]) rtol =
            1e-12
        @test table.FIFO_Median_Hours ≈ minutes.(fill(4.0, 6)) rtol = 1e-12
        @test issorted(table.LIFO_Median_Hours)
        @test all(table.LIFO_Q25_Hours .<= table.LIFO_Median_Hours .<= table.LIFO_Q75_Hours)

        with_logger(NullLogger()) do
            @test endswith(
                MetrologyFigures.plot_alert_latency(dir; lookback_hours = 0.25),
                "alert_latency.png",
            )
            Metrology.write_metrology_tables(dir; lookback_hours = 0.25)
        end
        @test isfile(joinpath(dir, "alert_latency.csv"))
        @test isfile(joinpath(dir, "plots", "alert_latency.pdf"))
    end
end

@testset "Alert latency over a look-back far beyond the record" begin
    # Four archive batches and two live ones of 3 min each; the table ends
    # where the windows of the last alert stop reaching new batches.
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3) # 3 segments x 60 s
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                """,
            )
        end
        epochs = Dict(
            "ARCH_batch_1" => t0 - 4D,
            "ARCH_batch_2" => t0 - 3D,
            "ARCH_batch_3" => t0 - 2D,
            "ARCH_batch_4" => t0 - D,
            "LIVE_batch_5" => t0,
            "LIVE_batch_6" => t0 + D,
        )
        for (name, epoch) in epochs
            bdir = mkpath(joinpath(dir, "ground", name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        completions = [
            ("LIVE_batch_5", t0 + Minute(4)),
            ("ARCH_batch_4", t0 + Minute(5)),
            ("ARCH_batch_3", t0 + Minute(6)),
            ("LIVE_batch_6", t0 + Minute(7)),
            ("ARCH_batch_2", t0 + Minute(8)),
            ("ARCH_batch_1", t0 + Minute(9)),
        ]
        for (name, t) in completions
            TelemetryCore.log_rx_event(dir, t, name, "ingested", 0)
        end

        full = Metrology.alert_latency_table(dir; lookback_hours = 0.3)
        @test isapprox(
            full.Lookback_Hours,
            [0.0, 0.05, 0.1, 0.15, 0.2, 0.25, 0.3];
            rtol = 1e-12,
        )
        @test full.N_Alerts == [2, 2, 2, 2, 2, 2, 1]
        @test isapprox(
            full.LIFO_Median_Hours,
            [1.0, 1.0, 1.5, 2.0, 3.0, 4.0, 3.0] ./ 60;
            rtol = 1e-12,
        )
        @test isapprox(
            full.FIFO_Median_Hours,
            [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 3.0] ./ 60;
            rtol = 1e-12,
        )
        # A look-back beyond the record adds no row and changes none.
        far = Metrology.alert_latency_table(dir; lookback_hours = 1.0e5)
        @test isequal(far, full)
        # The work follows the record, not the look-back asked: the grid of
        # 1e5 h holds two million steps of 3 min, the record seven.
        allocated(h) = @allocated Metrology.alert_latency_table(dir; lookback_hours = h)
        allocated(0.3)
        allocated(1.0e5)
        @test allocated(1.0e5) <= 2 * allocated(0.3)
    end
    # A record without a live batch has no alert: the table is empty at any
    # look-back.
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3)
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                """,
            )
        end
        for (k, name) in enumerate(("ARCH_batch_1", "ARCH_batch_2", "ARCH_batch_3"))
            epoch = t0 + (k - 1) * D
            bdir = mkpath(joinpath(dir, "ground", name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
            TelemetryCore.log_rx_event(dir, epoch + D + Minute(1), name, "ingested", 0)
        end
        @test length(Metrology.delivery_schedule(dir)) == 3
        @test isempty(Metrology.alert_latency_table(dir; lookback_hours = 0.25))
        @test isempty(Metrology.alert_latency_table(dir; lookback_hours = 1.0e5))
    end
end

@testset "Kaplan–Meier quantiles" begin
    q = Metrology.km_quantile
    # Complete data: Ŝ falls by 1/4 at each of 1, 2, 3, 4.
    t = [1.0, 2.0, 3.0, 4.0]
    all_observed = trues(4)
    @test q(t, all_observed, 0.25) == 1.0
    @test q(t, all_observed, 0.5) == 2.0
    @test q(t, all_observed, 0.75) == 3.0
    # One censoring at 3: Ŝ(1) = 4/5, Ŝ(2) = 3/5, three at risk after 2 and
    # two after the censoring, Ŝ(4) = 3/5 · 1/2 = 3/10, Ŝ(5) = 0.
    t = [1.0, 2.0, 3.0, 4.0, 5.0]
    observed = [true, true, false, true, true]
    @test q(t, observed, 0.25) == 2.0
    @test q(t, observed, 0.5) == 4.0
    @test q(t, observed, 0.75) == 5.0
    # A tie of an event and a censoring at 2: the event comes first,
    # Ŝ(2) = 2/3, then Ŝ(3) = 0.
    @test q([2.0, 2.0, 3.0], [true, false, true], 0.25) == 2.0
    @test q([2.0, 2.0, 3.0], [true, false, true], 0.5) == 3.0
    # Windows that never complete stay at risk: the median is not reached.
    @test q([1.0, Inf, Inf, Inf], [true, false, false, false], 0.25) == 1.0
    @test isnan(q([1.0, Inf, Inf, Inf], [true, false, false, false], 0.5))
    @test isnan(q([1.0, 2.0], [false, false], 0.5))
    @test isnan(q(Float64[], Bool[], 0.5))
    @test_throws ArgumentError q([1.0], [true], 1.0)
    @test_throws ArgumentError q([1.0, NaN], [true, true], 0.5)
end

@testset "Delivery compliance with pending and discarded batches" begin
    # Four batches against a 24 h requirement: two delivered within it, one
    # delivered late, one undelivered and not yet due at the run end.
    table = DataFrame(
        Batch = ["LIVE_batch_1", "ARCH_batch_2", "ARCH_batch_3", "LIVE_batch_4"],
        Live = [true, false, false, true],
        Delay_Hours = Union{Missing,Float64}[2.0, 20.0, 30.0, missing],
        LowLatency = [false, false, false, false],
        Due = [true, true, true, false],
    )
    s = Metrology.delivery_compliance(table, 24.0)
    @test s.within == 2 && s.generated == 4
    @test s.fraction_within == 2 / 4
    @test s.pending == 1 && s.due == 3
    @test s.fraction_within_resolved == 2 / 3
    s = Metrology.delivery_compliance(table, 24.0; discarded = 2)
    @test s.fraction_within_resolved == 2 / 5
end

@testset "Alert latency with censored windows (synthetic schedule)" begin
    # The schedule of the testset above with ARCH_batch_1 never delivered;
    # the run ends at t0 + 1 h (60 s × 60). Realized: LIVE_5 (t_m = t0 + 3
    # min) completes its windows at 1, 1, 2, 3, 5 min for k = 0 … 4, and its
    # window at k = 5 holds ARCH_1, censored at 57 min; LIVE_6 (t_m = t0 + 6
    # min) completes at 1, 1, 1, 1, 1, 2 min. The FIFO drain hands the five
    # completions 4 … 8 min to ARCH_1 … LIVE_5, so LIVE_5 arrives at 8 min
    # (latency 5 min at every k) and LIVE_6 never (censored at 54 min).
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3)
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                """,
            )
        end
        epochs = Dict(
            "ARCH_batch_1" => t0 - 4D,
            "ARCH_batch_2" => t0 - 3D,
            "ARCH_batch_3" => t0 - 2D,
            "ARCH_batch_4" => t0 - D,
            "LIVE_batch_5" => t0,
            "LIVE_batch_6" => t0 + D,
        )
        for (name, epoch) in epochs
            stage = name == "ARCH_batch_1" ? "link" : "ground"
            bdir = mkpath(joinpath(dir, stage, name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch","payload_row":$(1 + 720 * (TelemetryCore.batch_id(name) - 1))}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        for (name, t) in (
            ("LIVE_batch_5", t0 + Minute(4)),
            ("ARCH_batch_4", t0 + Minute(5)),
            ("ARCH_batch_3", t0 + Minute(6)),
            ("LIVE_batch_6", t0 + Minute(7)),
            ("ARCH_batch_2", t0 + Minute(8)),
        )
            TelemetryCore.log_rx_event(dir, t, name, "ingested", 0)
        end
        table = Metrology.alert_latency_table(dir; lookback_hours = 0.25)
        minutes = x -> x / 60
        @test table.N_Alerts_All == fill(2, 6)
        @test table.N_Censored_LIFO == [0, 0, 0, 0, 0, 1]
        @test table.N_Censored_FIFO == fill(1, 6)
        # Kaplan–Meier median: the smaller of two observed latencies; with
        # one of two censored beyond the other, the observed one.
        @test table.LIFO_KM_Median_Hours ≈ minutes.([1.0, 1.0, 1.0, 1.0, 1.0, 2.0]) rtol =
            1e-12
        @test table.FIFO_KM_Median_Hours ≈ minutes.(fill(5.0, 6)) rtol = 1e-12
        # The upper quartile is not reached where a censored window remains.
        @test isnan(table.LIFO_KM_Q75_Hours[6]) && all(isnan, table.FIFO_KM_Q75_Hours)
        @test table.LIFO_KM_Q75_Hours[1:5] ≈ minutes.([1.0, 1.0, 2.0, 3.0, 5.0]) rtol =
            1e-12
        # Complete cases: LIVE_5 alone (LIVE_6 has no FIFO delivery), and no
        # alert at k = 5, where LIVE_5's window is incomplete.
        @test table.N_Alerts == [1, 1, 1, 1, 1, 0]
        @test table.LIFO_Median_Hours[1:5] ≈ minutes.([1.0, 1.0, 2.0, 3.0, 5.0]) rtol =
            1e-12
        @test isnan(table.LIFO_Median_Hours[6])
        # The run stopped at t0 + 9 min: under the counterfactual drain LIVE_6
        # (t_m = t0 + 6 min) is censored at 3 min, before the 5 min of LIVE_5,
        # so the product-limit estimate falls to zero at 5 min and the upper
        # quartile is reached.
        component_event(dir, t, component, event) = TelemetryCore.write_table(
            joinpath(dir, "component_events.csv"),
            DataFrame(SimTime = [t], Component = [component], Event = [event]);
            append = isfile(joinpath(dir, "component_events.csv")),
        )
        for component in ("emitter", "receiver")
            component_event(dir, t0 + Minute(9), component, "stop")
        end
        stopped = Metrology.alert_latency_table(dir; lookback_hours = 0.25)
        @test stopped.FIFO_KM_Q75_Hours ≈ fill(5 / 60, nrow(stopped)) rtol = 1e-12
        @test stopped.N_Censored_FIFO == table.N_Censored_FIFO
        @test stopped.FIFO_KM_Median_Hours ≈ table.FIFO_KM_Median_Hours rtol = 1e-12
        @test stopped.LIFO_KM_Median_Hours ≈ table.LIFO_KM_Median_Hours rtol = 1e-12
    end
end

@testset "Recorder spans and lost batches in the metrology" begin
    # Batches of 3 min (3 segments of 60 s); the run ends at t0 + 30 min.
    snapshot(dir) = open(joinpath(dir, "config_snapshot.toml"), "w") do io
        write(
            io,
            """
            [simulation]
            speed_up = 60.0
            start_sim_time = "2035-01-01T06:00:00"
            mission_wall_seconds = 30.0
            [physics]
            data_source = "synthetic"
            sample_rate = 4.0
            segment_duration_sec = 60.0
            batch_size = 3
            """,
        )
    end
    t0 = DateTime(2035, 1, 1, 6)
    # Two recorder gaps: 9 min, three batches; and one still open at the end
    # of the run, 10 min, whose batches are finalized 3, 6 and 9 min after
    # it opens: three more.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, t0, "RECORDER", "gap_start")
        TelemetryCore.log_tx_event(dir, t0 + Minute(9), "RECORDER", "gap_end")
        TelemetryCore.log_tx_event(dir, t0 + Minute(20), "RECORDER", "gap_start")
        @test Metrology.recorder_spans(dir) ==
              [(t0, t0 + Minute(9)), (t0 + Minute(20), t0 + Minute(30))]
        @test Metrology.discarded_batches(dir) == 6
        # A scheduled generation gap inside the first span produced no data:
        # one batch before it and one after, five batches in all.
        TelemetryCore.log_tx_event(dir, t0 + Minute(3), "SCHEDULED", "gap_start")
        TelemetryCore.log_tx_event(dir, t0 + Minute(6), "SCHEDULED", "gap_end")
        @test Metrology.recorder_spans(dir) == [
            (t0, t0 + Minute(3)),
            (t0 + Minute(6), t0 + Minute(9)),
            (t0 + Minute(20), t0 + Minute(30)),
        ]
        @test Metrology.discarded_batches(dir) == 5
        # A stream gap (an emitter outage) is not taken out: during an
        # overflow it starts where the recorder began to discard.
        TelemetryCore.log_tx_event(dir, t0 + Minute(20), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, t0 + Minute(25), "STREAM", "gap_end")
        @test Metrology.discarded_batches(dir) == 5
    end
    # A gap still open at the mission end counts the batches finalized
    # before it: the batch whose content span ends at the mission end is not
    # generated, nor one left incomplete there. Opened 10 min before the
    # end, batches are finalized after 3, 6 and 9 min; opened 6 min before,
    # after 3 min (the next would be finalized at the end); opened 5 min
    # before, after 3 min; opened 3 min before, none.
    for (minutes_open, expected) in ((10, 3), (6, 1), (5, 1), (3, 0))
        mktempdir() do dir
            snapshot(dir)
            opened = t0 + Minute(30 - minutes_open)
            TelemetryCore.log_tx_event(dir, opened, "RECORDER", "gap_start")
            @test Metrology.discarded_batches(dir) == expected
        end
    end
    # A scheduled gap inside the span still open at the end, opened 10 min
    # before it: the batch finalized after 3 min, none over the 3 min of the
    # gap, and of the 4 min left the batch finalized 1 min before the end.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, t0 + Minute(20), "RECORDER", "gap_start")
        TelemetryCore.log_tx_event(dir, t0 + Minute(23), "SCHEDULED", "gap_start")
        TelemetryCore.log_tx_event(dir, t0 + Minute(26), "SCHEDULED", "gap_end")
        @test Metrology.discarded_batches(dir) == 2
    end
    # A window that holds a batch lost for good never completes under the
    # realized doctrine. ARCH_1, ARCH_2 and LIVE_3 arrive (LIVE_3's window
    # back to δ = 6 min completes 11 min after its event); ARCH_7 is lost, so
    # LIVE_8's window back to δ = 6 min never completes. Censored at the run
    # end instead (6 min), it would leave LIVE_3 alone at risk and put the
    # upper quartile at 11 min; never completing, it keeps Ŝ(11 min) = 1/2.
    mktempdir() do dir
        snapshot(dir)
        D = Minute(3)
        batches = (
            ("ARCH_batch_1", t0, "ground", t0 + Minute(5)),
            ("ARCH_batch_2", t0 + D, "ground", t0 + Minute(19)),
            ("LIVE_batch_3", t0 + 2D, "ground", t0 + Minute(20)),
            ("ARCH_batch_7", t0 + 6D, "lost", nothing),
            ("LIVE_batch_8", t0 + 7D, "ground", t0 + Minute(25)),
        )
        for (name, epoch, stage, _) in batches
            bdir = mkpath(joinpath(dir, stage, name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch","payload_row":$(1 + 720 * (TelemetryCore.batch_id(name) - 1))}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        TelemetryCore.log_rx_event(dir, t0 + Minute(5), "ARCH_batch_1", "ingested", 0)
        TelemetryCore.log_rx_event(dir, t0 + Minute(19), "ARCH_batch_2", "ingested", 0)
        TelemetryCore.log_rx_event(dir, t0 + Minute(20), "LIVE_batch_3", "ingested", 0)
        TelemetryCore.log_rx_event(dir, t0 + Minute(23), "ARCH_batch_7", "lost", 1)
        TelemetryCore.log_rx_event(dir, t0 + Minute(25), "LIVE_batch_8", "ingested", 0)
        table = Metrology.alert_latency_table(dir; lookback_hours = 0.1)
        minutes = x -> x / 60
        @test table.Lookback_Hours ≈ [0.0, 0.05, 0.1]
        @test table.N_Alerts_All == [2, 2, 2]
        @test table.N_Censored_LIFO == [0, 0, 1]
        # Below δ = 6 min both windows hold the alert batch alone: 11 and
        # 1 min. At δ = 6 min, LIVE_3 observed at 11 min, LIVE_8 never.
        @test table.LIFO_KM_Median_Hours ≈ minutes.([1.0, 1.0, 11.0]) rtol = 1e-12
        @test table.LIFO_KM_Q75_Hours[1:2] ≈ minutes.([11.0, 11.0]) rtol = 1e-12
        @test isnan(table.LIFO_KM_Q75_Hours[3])
        # The counterfactual drain hands the 25 min completion to ARCH_7, so
        # LIVE_8 has no FIFO arrival: censored at the run end (6 min), not
        # never complete.
        @test table.N_Censored_FIFO == [1, 1, 1]
        @test table.FIFO_KM_Median_Hours ≈ minutes.(fill(11.0, 3)) rtol = 1e-12
        # The figure renders from these rows.
        path = with_logger(NullLogger()) do
            MetrologyFigures.plot_alert_latency(dir; plots_dir = joinpath(dir, "plots"))
        end
        @test path !== nothing && isfile(path)
    end
end

@testset "Discarded batches on a run that stopped early or lost its emitter" begin
    # Batches of 3 min; the nominal mission end is t0 + 30 min.
    # `origin` is the content instant of the first payload row, for a run
    # with content before the epoch (an initial downtime).
    snapshot(dir; origin = nothing) = open(joinpath(dir, "config_snapshot.toml"), "w") do io
        write(
            io,
            """
            [simulation]
            speed_up = 60.0
            start_sim_time = "2035-01-01T06:00:00"
            mission_wall_seconds = 30.0
            [physics]
            data_source = "synthetic"
            sample_rate = 4.0
            segment_duration_sec = 60.0
            batch_size = 3
            """,
        )
        origin === nothing || write(io, "[provenance]\npayload_origin = \"$origin\"\n")
    end
    t0 = DateTime(2035, 1, 1, 6)
    m(k) = t0 + Minute(k)
    component_event(dir, t, component, event) = TelemetryCore.write_table(
        joinpath(dir, "component_events.csv"),
        DataFrame(SimTime = [t], Component = [component], Event = [event]);
        append = isfile(joinpath(dir, "component_events.csv")),
    )
    # Halt of the clock inside an overflow open since 06:10: the batch whose
    # content span ends at the stop is not generated.
    for (stop_minute, expected) in ((15, 1), (16, 1), (17, 2))
        mktempdir() do dir
            snapshot(dir)
            TelemetryCore.log_tx_event(dir, m(10), "RECORDER", "gap_start")
            for component in ("emitter", "receiver")
                component_event(dir, m(stop_minute), component, "stop")
            end
            @test Metrology.run_end(dir) == m(stop_minute)
            @test Metrology.generation_end(dir) == m(stop_minute)
            @test Metrology.recorder_spans(dir) == [(m(10), m(stop_minute))]
            @test Metrology.discarded_batches(dir) == expected
        end
    end
    # Emitter down for good inside an overflow open since 06:10, the run
    # continuing to the mission end; the batch completing at the failure is
    # counted.
    for (down_minute, expected) in ((14, 1), (16, 2))
        mktempdir() do dir
            snapshot(dir)
            TelemetryCore.log_tx_event(dir, m(10), "RECORDER", "gap_start")
            component_event(dir, m(down_minute), "emitter", "down")
            @test Metrology.run_end(dir) == m(30)
            @test Metrology.generation_end(dir) == m(down_minute)
            @test Metrology.recorder_spans(dir) == [(m(10), m(down_minute))]
            @test Metrology.discarded_batches(dir) == expected
        end
    end
    # Emitter down at 06:14, receiver stopped at 06:20 (overflow open since 06:10).
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(10), "RECORDER", "gap_start")
        component_event(dir, m(14), "emitter", "down")
        component_event(dir, m(20), "receiver", "stop")
        @test Metrology.run_end(dir) == m(20)
        @test Metrology.generation_end(dir) == m(14)
        @test Metrology.recorder_spans(dir) == [(m(10), m(14))]
        @test Metrology.discarded_batches(dir) == 1
    end
    # Both components down, the run ended at the later failure.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(3), "LIVE_batch_1", "gen")
        component_event(dir, m(14), "emitter", "down")
        component_event(dir, m(20), "receiver", "down")
        @test Metrology.run_end(dir) == m(20)
        @test Metrology.generation_end(dir) == m(14)
    end
    # Emitter outage 06:10–06:18 inside an overflow 06:06–06:27, restarted
    # immediately: the outage is taken out of the recorder span.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(6), "RECORDER", "gap_start")
        component_event(dir, m(10), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(6), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(18), "STREAM", "gap_end")
        component_event(dir, m(18), "emitter", "restart")
        TelemetryCore.log_tx_event(dir, m(27), "RECORDER", "gap_end")
        @test Metrology.run_end(dir) == m(30)
        @test Metrology.generation_end(dir) == m(30)
        @test Metrology.recorder_spans(dir) == [(m(6), m(10)), (m(18), m(27))]
        @test Metrology.discarded_batches(dir) == 4
    end
    # No component record: the run lasted to the mission end.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(20), "RECORDER", "gap_start")
        @test Metrology.run_end(dir) == m(30)
        @test Metrology.generation_end(dir) == m(30)
        @test Metrology.recorder_spans(dir) == [(m(20), m(30))]
        @test Metrology.discarded_batches(dir) == 3
    end
    # A span that opens after the stop does not exist.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(20), "RECORDER", "gap_start")
        for component in ("emitter", "receiver")
            component_event(dir, m(15), component, "stop")
        end
        @test isempty(Metrology.recorder_spans(dir))
        @test Metrology.discarded_batches(dir) == 0
    end
    # Two emitter restarts inside one recorder gap 06:03–06:27: three pieces.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(3), "RECORDER", "gap_start")
        component_event(dir, m(6), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(3), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(9), "STREAM", "gap_end")
        component_event(dir, m(9), "emitter", "restart")
        component_event(dir, m(15), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(3), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(18), "STREAM", "gap_end")
        component_event(dir, m(18), "emitter", "restart")
        TelemetryCore.log_tx_event(dir, m(27), "RECORDER", "gap_end")
        @test Metrology.recorder_spans(dir) == [(m(3), m(6)), (m(9), m(15)), (m(18), m(27))]
        @test Metrology.discarded_batches(dir) == 6
        @test Metrology.generation_end(dir) == m(30)
    end
    # The restart budget exhausted: the second failure at 06:15 is final and the
    # recorder gap stays open.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(3), "RECORDER", "gap_start")
        component_event(dir, m(6), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(3), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(9), "STREAM", "gap_end")
        component_event(dir, m(9), "emitter", "restart")
        component_event(dir, m(15), "emitter", "down")
        @test Metrology.generation_end(dir) == m(15)
        @test Metrology.run_end(dir) == m(30)
        @test Metrology.recorder_spans(dir) == [(m(3), m(6)), (m(9), m(15))]
        @test Metrology.discarded_batches(dir) == 3
    end
    # A restart without a stream pair in the log: the span resumes at the
    # restart instant.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(3), "RECORDER", "gap_start")
        component_event(dir, m(6), "emitter", "down")
        component_event(dir, m(10), "emitter", "restart")
        TelemetryCore.log_tx_event(dir, m(27), "RECORDER", "gap_end")
        @test Metrology.recorder_spans(dir) == [(m(3), m(6)), (m(10), m(27))]
        @test Metrology.discarded_batches(dir) == 6
    end
    # A record of a run before 2.8.0: stall rows only, the run lasted to the
    # mission end.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(20), "RECORDER", "gap_start")
        component_event(dir, m(21), "emitter", "stalled")
        component_event(dir, m(22), "emitter", "recovered")
        @test Metrology.run_end(dir) == m(30)
        @test Metrology.generation_end(dir) == m(30)
        @test Metrology.recorder_spans(dir) == [(m(20), m(30))]
        @test Metrology.discarded_batches(dir) == 3
    end
    # A failure, a restart and a stop at one instant: the batch completing at
    # the failure is counted.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(10), "RECORDER", "gap_start")
        component_event(dir, m(16), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(10), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(16), "STREAM", "gap_end")
        component_event(dir, m(16), "emitter", "restart")
        component_event(dir, m(16), "emitter", "stop")
        component_event(dir, m(16), "receiver", "stop")
        @test Metrology.run_end(dir) == m(16)
        @test Metrology.generation_end(dir) == m(16)
        @test Metrology.recorder_spans(dir) == [(m(10), m(16))]
        @test Metrology.discarded_batches(dir) == 2
    end
    # An emitter failure inside an overflow open since 06:10, as a run on the
    # tick clock records it: `down`, `restart` and the end of the stream gap
    # share the instant 06:15, the recorder gap stays open across them, and
    # the clock halts at 06:21. The replacement opens its first batch at
    # 06:15. [06:10, 06:13) was discarded before the failure and
    # [06:15, 06:18) after it; the batch that would end at the stop is not
    # generated. Two batches, where one grid across the failure would hold
    # three. The span itself is one.
    restart_rows(dir) = begin
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(10), "RECORDER", "gap_start")
        component_event(dir, m(15), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(10), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(15), "STREAM", "gap_end")
        component_event(dir, m(15), "emitter", "restart")
    end
    for (stop_minute, expected) in ((20, 2), (21, 2), (22, 3), (24, 3), (25, 4))
        mktempdir() do dir
            restart_rows(dir)
            for component in ("emitter", "receiver")
                component_event(dir, m(stop_minute), component, "stop")
            end
            @test Metrology.run_end(dir) == m(stop_minute)
            @test Metrology.generation_end(dir) == m(stop_minute)
            @test Metrology.recorder_spans(dir) == [(m(10), m(stop_minute))]
            @test Metrology.discarded_batches(dir) == expected
        end
    end
    # The same failure on a run whose process was killed, its record ending
    # at 06:22: the batch before the failure, then [06:15, 06:18) and
    # [06:18, 06:21).
    mktempdir() do dir
        restart_rows(dir)
        TelemetryCore.log_tx_event(dir, m(22), "LIVE_batch_2", "tx")
        touch(joinpath(dir, "RUN_ABORTED"))
        @test Metrology.run_end(dir) == m(22)
        @test Metrology.discarded_batches(dir) == 3
    end
    # Two failures, at 06:14 and at 06:19, in an overflow from 06:10 that
    # ends when the recorder finds room for the batch from 06:25:
    # [06:10, 06:13), [06:14, 06:17), [06:19, 06:22) and [06:22, 06:25).
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(10), "RECORDER", "gap_start")
        for minute in (14, 19)
            component_event(dir, m(minute), "emitter", "down")
            TelemetryCore.log_tx_event(dir, m(10), "STREAM", "gap_start")
            TelemetryCore.log_tx_event(dir, m(minute), "STREAM", "gap_end")
            component_event(dir, m(minute), "emitter", "restart")
        end
        TelemetryCore.log_tx_event(dir, m(25), "RECORDER", "gap_end")
        @test Metrology.recorder_spans(dir) == [(m(10), m(25))]
        @test Metrology.discarded_batches(dir) == 4
    end
    # A replacement that resumes later than its restart row: `down` and
    # `restart` at 06:10, the stream gap ends at 06:12, in an overflow from
    # 06:06 on a run halted at 06:21. The outage [06:10, 06:12) is taken out
    # of the span, and the grid of the replacement starts at 06:12:
    # [06:06, 06:09) before the failure, [06:12, 06:15) and [06:15, 06:18)
    # after it.
    mktempdir() do dir
        snapshot(dir)
        TelemetryCore.log_tx_event(dir, m(6), "RECORDER", "gap_start")
        component_event(dir, m(10), "emitter", "down")
        TelemetryCore.log_tx_event(dir, m(6), "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(12), "STREAM", "gap_end")
        component_event(dir, m(10), "emitter", "restart")
        for component in ("emitter", "receiver")
            component_event(dir, m(21), component, "stop")
        end
        @test Metrology.recorder_spans(dir) == [(m(6), m(10)), (m(12), m(21))]
        @test Metrology.discarded_batches(dir) == 3
    end
    # A halt at the mission epoch, 06:00, after a pre-population that ended
    # in overflow: the recorder gap is open since 05:51 of content, and the
    # three batches that end by 06:00 were discarded before the clock
    # started. A halt after the epoch leaves out the batch that would end at
    # the stop, as everywhere: three batches at 06:01 and at 06:03, four at
    # 06:04.
    for (stop_minute, expected) in ((0, 3), (1, 3), (3, 3), (4, 4))
        mktempdir() do dir
            snapshot(dir; origin = "2035-01-01T05:51:00")
            TelemetryCore.log_tx_event(dir, m(-9), "RECORDER", "gap_start")
            for component in ("emitter", "receiver")
                component_event(dir, m(stop_minute), component, "stop")
            end
            @test Metrology.run_end(dir) == m(stop_minute)
            @test Metrology.recorder_spans(dir) == [(m(-9), m(stop_minute))]
            @test Metrology.discarded_batches(dir) == expected
        end
    end
    # A mission epoch off the segment grid: the payload starts at 05:51:30,
    # so the pre-population ends at 06:00:30, and the overflow opens at
    # 05:54:30. The pre-population discarded [05:54:30, 05:57:30) and
    # [05:57:30, 06:00:30), whatever stops the emitter at the epoch: a halt,
    # a failure for good, or a failure with a restart, whose replacement
    # resumes at 06:00:30 and discards [06:00:30, 06:03:30) before the halt
    # at 06:06:30.
    overflow = m(0) - Second(330)
    off_grid(dir) = begin
        snapshot(dir; origin = "2035-01-01T05:51:30")
        TelemetryCore.log_tx_event(dir, overflow, "RECORDER", "gap_start")
    end
    mktempdir() do dir
        off_grid(dir)
        for component in ("emitter", "receiver")
            component_event(dir, m(0), component, "stop")
        end
        @test Metrology.recorder_spans(dir) == [(overflow, m(0))]
        @test Metrology.discarded_batches(dir) == 2
    end
    mktempdir() do dir
        off_grid(dir)
        component_event(dir, m(0), "emitter", "down")
        component_event(dir, m(0), "receiver", "stop")
        @test Metrology.generation_end(dir) == m(0)
        @test Metrology.recorder_spans(dir) == [(overflow, m(0))]
        @test Metrology.discarded_batches(dir) == 2
    end
    mktempdir() do dir
        off_grid(dir)
        component_event(dir, m(0), "emitter", "down")
        TelemetryCore.log_tx_event(dir, overflow, "STREAM", "gap_start")
        TelemetryCore.log_tx_event(dir, m(0) + Second(30), "STREAM", "gap_end")
        component_event(dir, m(0), "emitter", "restart")
        for component in ("emitter", "receiver")
            component_event(dir, m(6) + Second(30), component, "stop")
        end
        @test Metrology.recorder_spans(dir) ==
              [(overflow, m(0)), (m(0) + Second(30), m(6) + Second(30))]
        @test Metrology.discarded_batches(dir) == 3
    end
    # The count rounds down to the content end of the pre-population, and a
    # batch that is not complete there is not counted. With the payload from
    # 05:52:30 the pre-population ends at 06:00:30, and an overflow open
    # since 05:55:30 has discarded [05:55:30, 05:58:30) alone. With the
    # payload from 05:50:00 it ends at the epoch, and an overflow open since
    # 05:53:00 has discarded two batches, the third reaching to 06:02:00. So
    # for a halt and for an emitter failure at the epoch.
    for (origin, opened, expected) in
        (("2035-01-01T05:52:30", m(0) - Second(270), 1), ("2035-01-01T05:50:00", m(-7), 2)),
        ending in ("stop", "down")

        mktempdir() do dir
            snapshot(dir; origin = origin)
            TelemetryCore.log_tx_event(dir, opened, "RECORDER", "gap_start")
            component_event(dir, m(0), "emitter", ending)
            component_event(dir, m(0), "receiver", "stop")
            @test Metrology.recorder_spans(dir) == [(opened, m(0))]
            @test Metrology.discarded_batches(dir) == expected
        end
    end
end

# The recorder of 0.55 days is full from 07:10 and discards batches of 10 min.
# The twin with a recorder of 14 days generates the same stream and discards
# nothing, so the batches it generated and the first run did not are the
# discarded ones. The HALT file appears before the emitter's turn at the
# instant, or inside it, after its stop check: the emitter then generates the
# segment due there and leaves at its next wakeup, 60 s later.
@testset "Discarded batches of a halted run against a twin without overflow" begin
    # The mission phase of Supervisor.execute_mission! on a clock held here; a
    # watcher task touches HALT once the clock is at `halt_at`, at once or
    # after one more yield (inside the emitter's turn).
    function halted_run(
        root,
        capacity_days,
        halt_at,
        inside;
        fault_at = nothing,
        downtime_days = 0.5,
    )
        cfg = TelemetryCore.load_config(
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml"),
        )
        cfg["simulation"]["initial_downtime_days"] = downtime_days
        cfg["telemetry"]["onboard_capacity_days"] = capacity_days
        cfg["packet_loss"]["enabled"] = false
        fault_at === nothing || (
            cfg["supervision"] = Dict{String,Any}(
                "on_component_failure" => "restart",
                "max_restarts" => 1,
            )
        )
        plan = Supervisor.mission_plan(
            cfg;
            run_id = "TEST_RUN_halt_twin_$(capacity_days)_pid$(getpid())",
        )
        run_dir = TelemetryCore.setup_run_dir(plan.run_id; cfg = plan.cfg, data_root = root)
        physics = plan.physics
        emitter_logger = Supervisor.CleanFileLogger(joinpath(run_dir, "emitter.log"), 10^9)
        receiver_logger =
            Supervisor.CleanFileLogger(joinpath(run_dir, "receiver.log"), 10^9)
        hole_feed = TelemetryCore.HoleFeed(
            run_dir,
            plan.payload_origin,
            physics.sample_rate,
            TelemetryCore.points_per_batch(physics),
        )
        instrument, pending = with_logger(emitter_logger) do
            Emitter.pre_populate(
                Supervisor.build_instrument(physics, plan.payload_origin, plan.markers),
                plan.start_sim,
                run_dir;
                batch_size = physics.batch_size,
                markers = plan.markers,
                generation_gaps = plan.generation_gaps,
                onboard_capacity_batches = plan.onboard_capacity_batches,
                hole_feed = hole_feed,
                progress = false,
            )
        end
        stop_flag = Threads.Atomic{Bool}(false)
        horizon =
            plan.start_sim +
            Millisecond(round(Int, plan.mission_days * TelemetryCore.MS_PER_DAY))
        clock = TelemetryCore.TickClock(plan.start_sim, horizon)
        priority = Dict(
            :emitter => TelemetryCore.EMITTER_PRIORITY,
            :receiver => TelemetryCore.RECEIVER_PRIORITY,
        )
        halt = joinpath(run_dir, "HALT")
        # With `fault_at` the first emitter fails at that instant: it leaves
        # on the HALT sentinel the watcher places for it, and its launch
        # removes the sentinel within the same turn, before the receiver's,
        # and throws.
        faulted = Ref(false)
        function spawn(name, f)
            if name === :emitter && fault_at !== nothing && !faulted[]
                faulted[] = true
                return TelemetryCore.tick_spawn(
                    clock,
                    priority[name],
                    () -> begin
                        f()
                        rm(halt)
                        error("injected emitter fault")
                    end,
                )
            end
            return TelemetryCore.tick_spawn(clock, priority[name], f)
        end
        spawners = Supervisor.component_spawners(
            plan,
            run_dir,
            clock,
            stop_flag,
            instrument,
            pending,
            emitter_logger,
            receiver_logger,
            devnull;
            spawn = spawn,
            hole_feed = hole_feed,
        )
        # A sentinel due at the first instant of the clock stands before the
        # driver starts.
        due = fault_at === nothing ? halt_at : fault_at
        placed = due <= clock.now_sim
        placed && touch(halt)
        watcher = @async begin
            if fault_at !== nothing
                while clock.now_sim < fault_at
                    yield()
                end
                placed || touch(halt)
                while isfile(halt)
                    yield()
                end
            elseif placed
                return
            end
            while clock.now_sim < halt_at
                yield()
            end
            inside && yield()
            touch(halt)
        end
        Supervisor.supervise_ticks!(spawners, run_dir, clock, stop_flag, plan.supervision)
        wait(watcher)
        return run_dir, clock.now_sim
    end
    gen_count(run_dir) =
        count(==("gen"), TelemetryCore.read_table(joinpath(run_dir, "events_tx.csv")).Event)
    for (halt_at, inside, discarded, stopped) in (
        (DateTime(2035, 1, 1, 7, 20), false, 0, DateTime(2035, 1, 1, 7, 20)),
        (DateTime(2035, 1, 1, 7, 20), true, 1, DateTime(2035, 1, 1, 7, 21)),
        (DateTime(2035, 1, 1, 7, 23), false, 1, DateTime(2035, 1, 1, 7, 23)),
        (DateTime(2035, 1, 1, 7, 23), true, 1, DateTime(2035, 1, 1, 7, 24)),
        (DateTime(2035, 1, 1, 7, 30), false, 1, DateTime(2035, 1, 1, 7, 30)),
        (DateTime(2035, 1, 1, 7, 30), true, 2, DateTime(2035, 1, 1, 7, 31)),
    )
        mktempdir() do root
            small, t_small = with_logger(NullLogger()) do
                halted_run(root, 0.55, halt_at, inside)
            end
            large, t_large = with_logger(NullLogger()) do
                halted_run(root, 14.0, halt_at, inside)
            end
            @test t_small == t_large == stopped
            @test gen_count(large) - gen_count(small) == discarded
            @test Metrology.discarded_batches(small) == discarded
            @test Metrology.discarded_batches(large) == 0
            @test Metrology.run_end(small) == stopped
            rows = TelemetryCore.read_table(joinpath(small, "component_events.csv"))
            @test String.(rows.Component) == ["emitter", "receiver"]
            @test all(==("stop"), rows.Event)
            @test all(==(stopped), rows.SimTime)
        end
    end
    # An emitter failure inside the overflow under the restart policy, then a
    # halt. The supervisor records `down` and `restart` at the instant of the
    # failure and the replacement ends the stream gap there; the recorder
    # gap, open since 07:10, runs on. The twin fails at the same instant and
    # discards nothing. Batches of 10 min: a failure at 07:25 loses the five
    # segments since 07:20, and the replacement discards the batches from
    # 07:25, 07:35, ... that end before the halt.
    for (fault_at, halt_at, discarded) in (
        (DateTime(2035, 1, 1, 7, 25), DateTime(2035, 1, 1, 7, 45), 2),
        (DateTime(2035, 1, 1, 7, 25), DateTime(2035, 1, 1, 7, 55), 3),
        (DateTime(2035, 1, 1, 7, 28), DateTime(2035, 1, 1, 7, 51), 3),
    )
        mktempdir() do root
            small, t_small = with_logger(NullLogger()) do
                halted_run(root, 0.55, halt_at, false; fault_at)
            end
            large, t_large = with_logger(NullLogger()) do
                halted_run(root, 14.0, halt_at, false; fault_at)
            end
            @test t_small == t_large == halt_at
            @test gen_count(large) - gen_count(small) == discarded
            @test Metrology.discarded_batches(small) == discarded
            @test Metrology.discarded_batches(large) == 0
            rows = TelemetryCore.read_table(joinpath(small, "component_events.csv"))
            @test String.(rows.Component) == ["emitter", "emitter", "emitter", "receiver"]
            @test String.(rows.Event) == ["down", "restart", "stop", "stop"]
            @test rows.SimTime == [fault_at, fault_at, halt_at, halt_at]
            tx = TelemetryCore.read_table(joinpath(small, "events_tx.csv"))
            gaps = tx[(tx.Event .== "gap_start") .| (tx.Event .== "gap_end"), :]
            @test String.(gaps.Batch) == ["RECORDER", "STREAM", "STREAM"]
            @test String.(gaps.Event) == ["gap_start", "gap_start", "gap_end"]
            @test gaps.SimTime ==
                  [DateTime(2035, 1, 1, 7, 10), DateTime(2035, 1, 1, 7, 10), fault_at]
            @test Metrology.recorder_spans(small) ==
                  [(DateTime(2035, 1, 1, 7, 10), halt_at)]
        end
    end
    # A mission epoch off the segment grid: a downtime of 719.5 min puts the
    # payload origin at 18:00:30 and the content end of the pre-population at
    # 06:00:30; a recorder of 0.42 days is full from 04:00:30, twelve batches
    # of 10 min before that end. A halt at the epoch finds those twelve
    # discarded. An emitter failure at the epoch, under the restart policy,
    # resumes at 06:00:30, and the replacement discards the batches from
    # 06:00:30 and 06:10:30 before the halt at 06:25:30.
    epoch = DateTime(2035, 1, 1, 6)
    for (fault_at, halt_at, discarded) in
        ((nothing, epoch, 12), (epoch, epoch + Minute(25) + Second(30), 14))
        mktempdir() do root
            small, t_small = with_logger(NullLogger()) do
                halted_run(root, 0.42, halt_at, false; fault_at, downtime_days = 719.5 / 1440)
            end
            large, t_large = with_logger(NullLogger()) do
                halted_run(root, 14.0, halt_at, false; fault_at, downtime_days = 719.5 / 1440)
            end
            @test t_small == t_large == halt_at
            @test gen_count(large) - gen_count(small) == discarded
            @test Metrology.discarded_batches(small) == discarded
            @test Metrology.discarded_batches(large) == 0
            overflow = epoch - Minute(119) - Second(30)
            spans =
                fault_at === nothing ? [(overflow, epoch)] :
                [(overflow, epoch), (epoch + Second(30), halt_at)]
            @test Metrology.recorder_spans(small) == spans
        end
    end
end

@testset "Marker latency over data the recorder discarded" begin
    # One mission day from 06:00 with a 12-hour backlog (72 batches of
    # 10 min) and a recorder of 0.55 days, 79 batches. The buffer reaches the
    # ceiling at 07:10, and the batches of [07:10, 08:00) are discarded until
    # the 08:00 pass makes room. A marker at 10:05 lies in the batch of
    # [10:00, 10:10). Its look-back window holds discarded data once it
    # starts before 08:00: 10:05 − 13 × 10 min = 07:55. The look-backs up to
    # 2 h are therefore complete, and every longer one never completes,
    # under either doctrine. A second marker at 10:00, the epoch of its
    # batch, has the window of 2 h start at 08:00, where the discarded span
    # ends: the span is half-open, and that window is complete too.
    cfg = TelemetryCore.load_config(
        joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml"),
    )
    cfg["simulation"]["initial_downtime_days"] = 0.5
    cfg["telemetry"]["onboard_capacity_days"] = 0.55
    cfg["packet_loss"]["enabled"] = false
    cfg["events"] = Dict{String,Any}(
        "markers" => Any[
            Dict{String,Any}(
                "time" => "2035-01-01T10:05:00",
                "label" => "after the recorder gap",
            ),
            Dict{String,Any}(
                "time" => "2035-01-01T10:00:00",
                "label" => "at a batch epoch",
            ),
        ],
    )
    for key in ("session_figures", "state_raster", "generate_mask_timeline")
        cfg["post_processing"][key] = false
    end
    run_dir = with_logger(NullLogger()) do
        Supervisor.run_mission(
            cfg;
            run_id = "TEST_RUN_marker_recorder_pid$(getpid())",
            orig_stdout = devnull,
            figures = false,
        )
    end
    try
        @test first(Metrology.recorder_spans(run_dir)) ==
              (DateTime(2035, 1, 1, 7, 10), DateTime(2035, 1, 1, 8))
        whole = Metrology.marker_latency_table(run_dir; lookback_hours = 4.0)
        table = whole[whole.Label .== "after the recorder gap", :]
        @test table.Lookback_Hours ≈ (0:24) ./ 6
        @test .!ismissing.(table.LIFO_Hours) == [k <= 12 for k in 0:24]
        @test ismissing.(table.FIFO_Hours) == ismissing.(table.LIFO_Hours)
        edge = whole[whole.Label .== "at a batch epoch", :]
        @test .!ismissing.(edge.LIFO_Hours[13:14]) == [true, false]
        @test ismissing.(edge.FIFO_Hours) == ismissing.(edge.LIFO_Hours)
    finally
        rm(run_dir; recursive = true, force = true)
    end
end

@testset "Link-rate parameterization and delivery-delay metric" begin
    base = valid_test_cfg()
    # Physical rates: one 10-minute batch at 75 kbit/s production over a
    # 230 kbit/s downlink takes 600 · 75 / 230 s; capacity 18.4 batches/h.
    rates = deepcopy(base)
    delete!(rates["telemetry"], "max_batches_per_hour")
    rates["telemetry"]["downlink_kbps"] = 230.0
    rates["telemetry"]["onboard_data_rate_kbps"] = 75.0
    tel = TelemetryCore.telemetry_settings(rates)
    @test tel.nominal_batch_transfer_sec ≈ 600 * 75 / 230 rtol = 1e-12
    @test tel.max_batches_per_hour ≈ 3600 / (600 * 75 / 230) rtol = 1e-12
    @test tel.catch_up_ratio ≈ 230 / 75 rtol = 1e-12
    rates["telemetry"]["bandwidth_profile"] = "flat"  # the profile guardrail has its own testset
    @test TelemetryCore.validate_config(rates) isa AbstractDict
    both = deepcopy(rates)
    both["telemetry"]["max_batches_per_hour"] = 60.0
    @test_throws ArgumentError TelemetryCore.telemetry_settings(both)
    neither = deepcopy(base)
    delete!(neither["telemetry"], "max_batches_per_hour")
    @test_throws ArgumentError TelemetryCore.validate_config(neither)
    abstraction = TelemetryCore.telemetry_settings(base)
    @test isapprox(abstraction.nominal_batch_transfer_sec, 180.0; rtol = 1e-12) &&
          isnan(abstraction.catch_up_ratio)

    # Delivery delay on a synthetic schedule: three batches, one undelivered.
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3)
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                """,
            )
        end
        for (name, epoch) in
            (("ARCH_batch_1", t0 - 2D), ("ARCH_batch_2", t0 - D), ("LIVE_batch_3", t0))
            bdir = mkpath(joinpath(dir, "ground", name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        # ARCH_batch_1 ends at t0 − D, so ingestion at t0 + 30 h is a 30 h + D delay.
        TelemetryCore.log_rx_event(dir, t0 + Hour(30), "ARCH_batch_1", "ingested", 0)
        TelemetryCore.log_rx_event(dir, t0 + Minute(10), "LIVE_batch_3", "ingested", 0)
        table = Metrology.delivery_delay_table(dir)
        @test table.Batch == ["ARCH_batch_1", "ARCH_batch_2", "LIVE_batch_3"]
        @test ismissing(table.Delay_Hours[2])
        @test table.Delay_Hours[1] ≈ 30 + 3 / 60 rtol = 1e-12
        @test table.Delay_Hours[3] ≈ 7 / 60 rtol = 1e-12
        summary = Metrology.delivery_compliance(table, 24.0)
        @test summary.generated == 3 && summary.delivered == 2 && summary.within == 1
        @test summary.fraction_within ≈ 1 / 3 rtol = 1e-12
        with_logger(NullLogger()) do
            @test endswith(
                MetrologyFigures.plot_delivery_delay(dir; requirement_hours = 24.0),
                "delivery_delay.png",
            )
            Metrology.write_metrology_tables(dir)
        end
        @test isfile(joinpath(dir, "delivery_delay.csv"))
        @test isfile(joinpath(dir, "plots", "delivery_delay.pdf"))
    end

    # Due is judged against the end of the run: content ends 05:57, 06:00 and
    # 06:03, the requirement is 30 min, the mission ends at 07:00.
    component_event(dir, t, component, event) = TelemetryCore.write_table(
        joinpath(dir, "component_events.csv"),
        DataFrame(SimTime = [t], Component = [component], Event = [event]);
        append = isfile(joinpath(dir, "component_events.csv")),
    )
    for (stop_minute, expected) in (
        (nothing, [true, true, true]),
        (31, [true, true, false]),
        (27, [true, false, false]),
    )
        mktempdir() do dir
            t0 = DateTime(2035, 1, 1, 6)
            D = Minute(3)
            open(joinpath(dir, "config_snapshot.toml"), "w") do io
                write(
                    io,
                    """
                    [simulation]
                    speed_up = 60.0
                    start_sim_time = "2035-01-01T06:00:00"
                    mission_wall_seconds = 60.0
                    [physics]
                    data_source = "synthetic"
                    sample_rate = 4.0
                    segment_duration_sec = 60.0
                    batch_size = 3
                    [post_processing]
                    delivery_requirement_hours = 0.5
                    """,
                )
            end
            for (name, epoch) in
                (("ARCH_batch_1", t0 - 2D), ("ARCH_batch_2", t0 - D), ("LIVE_batch_3", t0))
                bdir = mkpath(joinpath(dir, "ground", name))
                write(
                    joinpath(bdir, "metadata.json"),
                    """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
                )
                TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
            end
            TelemetryCore.log_rx_event(dir, t0 + Hour(30), "ARCH_batch_1", "ingested", 0)
            TelemetryCore.log_rx_event(dir, t0 + Minute(10), "LIVE_batch_3", "ingested", 0)
            if stop_minute !== nothing
                for component in ("emitter", "receiver")
                    component_event(dir, t0 + Minute(stop_minute), component, "stop")
                end
            end
            @test Metrology.delivery_delay_table(dir).Due == expected
        end
    end

    @testset "Requirement label at a free slot beside its rule" begin
        anchor = MetrologyFigures.requirement_label_anchor
        none = Tuple{Float64,Float64}[]
        level(h...) = [(v, v) for v in h]                 # curves flat across the footprint
        y, h, s = anchor(level(0.36, 0.53), none, 0.0, 0.0, 0.35)   # room above the highest curve
        @test y ≈ 0.98 && h === :right && s === :left
        y, h, s = anchor(level(0.85, 0.95), none, 0.0, 0.0, 0.35)   # room only below the lowest
        @test y ≈ 0.02 && h === :left && s === :left
        y, h, s = anchor(level(0.1, 0.9), none, 0.0, 0.0, 0.35)     # widest gap between curves
        @test y ≈ 0.5 && h === :center && s === :left
        y, h, s = anchor([(0.1, 0.4), (0.9, 0.9)], none, 0.0, 0.0, 0.35)  # a curve climbing across the footprint narrows the gap
        @test y ≈ 0.65 && h === :center && s === :left
        y, h, s = anchor(level(0.3, 0.6, 0.9), level(0.3), 0.0, 0.0, 0.35)  # the left side is full, the right free above
        @test y ≈ 0.98 && h === :right && s === :right
        y, h, s = anchor(level(0.3, 0.6, 0.9), level(0.3, 0.6, 0.9), 0.0, 0.0, 0.35)  # nothing holds it: the top left
        @test y ≈ 0.98 && h === :right && s === :left
        y, h, s = anchor(none, none, 0.3, 0.3, 0.35)        # no curve reaches the rule
        @test y ≈ 0.98 && h === :right && s === :left
        y, h, s = anchor(level(0.9), none, 0.3, 0.0, 0.35)  # rule hidden below the block
        @test y ≈ 0.32 && h === :left && s === :left
        # A curve ending beside the rule (a live family delivered in full
        # before the requirement) fills the top of the left side; the
        # right side, where it is absent, holds the label.
        left = [(0.35, 0.40), (0.48, 0.55), (0.83, 0.95)]
        right = [(0.40, 0.40), (0.55, 0.55)]
        y, h, s = anchor(left, right, 0.0, 0.0, 0.40)
        @test y ≈ 0.98 && h === :right && s === :right
    end

    @testset "Occupancy of step curves across a band" begin
        occupancy = MetrologyFigures.requirement_label_occupancy
        Y = MetrologyFigures.Y_HEADROOM
        x = [0.0, 2.0, 4.0, 6.0]
        y = [0.0, 0.25, 0.5, 1.0]
        curves = ((x, y, true), (x, y, false))
        @test occupancy(curves, 8.0, 10.0) == []            # the curve ended before the band
        @test occupancy(curves, 3.0, 5.0) == [(0.25 / Y, 0.5 / Y)]
        @test occupancy(curves, 5.0, 9.0) == [(0.5 / Y, 1.0 / Y)]   # ends inside the band
        @test occupancy(curves, -1.0, 1.0) == [(0.0, 0.0)]          # band clipped at the origin, before the first step
    end

    @testset "Upper limit of the alert-latency figure" begin
        top = MetrologyFigures.latency_axis_top
        style = PlotTheme.PlotStyle()
        # Reference values: the limit drawn up to 3.3.0, y_max / (1.05 b - 0.05)
        # with b = 0.95 - 9 n / 190 the bottom of an n-line block, in exact
        # fractions (a line advance is 9/190 of the axis height).
        @test top(1.0, 4, style) ≈ 7600 / 5689 rtol = 1e-9
        @test top(30.0, 4, style) ≈ 30 * 7600 / 5689 rtol = 1e-9
        @test top(1.0, 4, PlotTheme.style_for_width(88)) ≈ 7600 / 5689 rtol = 1e-9
        @test top(1.0, 13, style) ≈ 7600 / 2287 rtol = 1e-9
        @test top(1.0, 14, style) ≈ 7600 / 1909 rtol = 1e-9 # the last line count held
        # Fifteen lines leave the curves 0.20 of the limit: refused instead of
        # drawn into the block (the clamp of 3.3.0 returned 4.0 here).
        @test_throws ArgumentError top(1.0, 15, style)
        @test_throws ArgumentError top(1.0, 16, style)
        @test_throws ArgumentError top(0.0, 4, style)
        @test_throws ArgumentError top(-1.0, 4, style)
        @test_throws ArgumentError top(Inf, 4, style)
        @test_throws ArgumentError top(NaN, 4, style)
        @test_throws ArgumentError top(1.0, 0, style)
        @test_throws ArgumentError top(1.0, -1, style)
    end
end

@testset "Contact schedule and low-latency periods" begin
    daily(; kwargs...) = TelemetryCore.VisibilityModel(
        Time(8),
        Second(8 * 3600),
        "flat",
        10.0,
        0.15,
        get(kwargs, :extension, Second(0)),
        365.25,
        172.0,
        get(kwargs, :exceptions, Dict{Date,Tuple{Time,Second}}()),
        get(kwargs, :schedule, TelemetryCore.ContactWindow[]),
        get(kwargs, :low_latency, TelemetryCore.ContactWindow[]),
    )

    # Seasonal extension: +4 h at the peak day of year (symmetric about the
    # window center), none half a year away, the plain window elsewhere.
    season = daily(extension = Second(4 * 3600))
    peak = TelemetryCore.nominal_window(season, Date(2035, 6, 21))
    trough = TelemetryCore.nominal_window(season, Date(2035, 12, 21))
    @test peak.start == DateTime(2035, 6, 21, 6) && peak.stop == DateTime(2035, 6, 21, 18)
    @test (trough.stop - trough.start).value / 3.6e6 ≈ 8.0 atol = 0.02
    @test TelemetryCore.is_visible(season, DateTime(2035, 6, 21, 6, 30))
    @test !TelemetryCore.is_visible(season, DateTime(2035, 12, 21, 6, 30))
    plain = TelemetryCore.nominal_window(daily(), Date(2035, 6, 21))
    @test plain.start == DateTime(2035, 6, 21, 8) && plain.stop == DateTime(2035, 6, 21, 16)

    # Exceptions: a shortened, shifted pass and a missed pass.
    exc = daily(
        exceptions = Dict(
            Date(2035, 1, 4) => (Time(10), Second(4 * 3600)),
            Date(2035, 1, 5) => (Time(8), Second(0)),
        ),
    )
    @test TelemetryCore.is_visible(exc, DateTime(2035, 1, 4, 13))
    @test !TelemetryCore.is_visible(exc, DateTime(2035, 1, 4, 15))
    @test TelemetryCore.nominal_window(exc, Date(2035, 1, 5)) === nothing
    @test !TelemetryCore.is_visible(exc, DateTime(2035, 1, 5, 12))
    @test TelemetryCore.is_visible(exc, DateTime(2035, 1, 6, 12))
    @test length(
        TelemetryCore.contact_windows(exc, DateTime(2035, 1, 3), DateTime(2035, 1, 7)),
    ) == 3

    # Explicit schedule replaces the daily generator; passes may cross
    # midnight and the profile is evaluated within the scheduled window.
    sched = TelemetryCore.VisibilityModel(
        Time(8),
        Second(8 * 3600),
        "sine",
        10.0,
        0.15,
        Second(0),
        365.25,
        172.0,
        Dict{Date,Tuple{Time,Second}}(),
        [
            TelemetryCore.ContactWindow(DateTime(2035, 1, 2, 22), DateTime(2035, 1, 3, 4)),
            TelemetryCore.ContactWindow(DateTime(2035, 1, 4, 8), DateTime(2035, 1, 4, 14)),
        ],
        TelemetryCore.ContactWindow[],
    )
    @test TelemetryCore.is_visible(sched, DateTime(2035, 1, 3, 1))
    @test TelemetryCore.get_bandwidth_factor(sched, DateTime(2035, 1, 3, 1)) ≈ 1.0 rtol =
        1e-12
    @test !TelemetryCore.is_visible(sched, DateTime(2035, 1, 3, 12))
    @test TelemetryCore.nominal_window(sched, Date(2035, 1, 3)) === nothing
    @test length(
        TelemetryCore.contact_windows(sched, DateTime(2035, 1, 1), DateTime(2035, 1, 10)),
    ) == 2

    # Low-latency periods: constant capacity fraction, visible outside the
    # nominal pass, transmittable for the link model.
    llp = daily(
        low_latency = [
            TelemetryCore.ContactWindow(
                DateTime(2035, 1, 5, 20),
                DateTime(2035, 1, 5, 23),
                0.5,
                true,
                "follow-up",
            ),
        ],
    )
    @test TelemetryCore.is_visible(llp, DateTime(2035, 1, 5, 21))
    @test TelemetryCore.get_bandwidth_factor(llp, DateTime(2035, 1, 5, 21)) ≈ 0.5 rtol =
        1e-12
    @test !TelemetryCore.is_visible(llp, DateTime(2035, 1, 5, 19))
    @test ChannelEffects.is_transmittable(
        ChannelEffects.LinkModel(llp),
        DateTime(2035, 1, 5, 21),
    )
    windows = TelemetryCore.contact_windows(llp, DateTime(2035, 1, 5), DateTime(2035, 1, 6))
    @test count(w -> w.low_latency, windows) == 1 && windows[end].label == "follow-up"
    stems = MissionFigures.session_figure_stems(
        llp,
        DateTime(2035, 1, 5, 6),
        DateTime(2035, 1, 7, 6),
    )
    @test first.(stems) == ["day00", "day00_low_latency", "day01"]

    # Configuration accessor: defaults, validation, CSV schedule, the
    # enabled flag, and the shipped configuration.
    base = valid_test_cfg()
    defaults = TelemetryCore.contacts_settings(base)
    @test defaults.seasonal_extension_hours == 0.0 &&
          isempty(defaults.passes) &&
          isempty(defaults.low_latency_periods) &&
          defaults.low_latency_enabled
    cfg = deepcopy(base)
    cfg["contacts"] = Dict{String,Any}(
        "seasonal_extension_hours" => 4.0,
        "exceptions" =>
            Any[Dict{String,Any}("date" => "2035-01-04", "duration_hours" => 0.0)],
        "low_latency_periods" => Any[Dict{String,Any}(
            "start" => "2035-01-02T20:00:00",
            "duration_hours" => 2.0,
            "capacity_fraction" => 0.4,
        ),],
    )
    settings = TelemetryCore.contacts_settings(cfg)
    @test haskey(settings.exceptions, Date(2035, 1, 4)) &&
          settings.exceptions[Date(2035, 1, 4)] == (Time(8), Second(0))
    @test settings.low_latency_periods[1].capacity ≈ 0.4 rtol = 1e-12
    model = TelemetryCore.visibility_model(cfg)
    @test TelemetryCore.get_bandwidth_factor(model, DateTime(2035, 1, 2, 21)) ≈ 0.4 rtol =
        1e-12
    @test !TelemetryCore.is_visible(model, DateTime(2035, 1, 4, 12))
    @test TelemetryCore.validate_config(cfg) isa AbstractDict
    disabled = deepcopy(cfg)
    disabled["contacts"]["low_latency_enabled"] = false
    @test !TelemetryCore.is_visible(
        TelemetryCore.visibility_model(disabled),
        DateTime(2035, 1, 2, 21),
    )
    for (key, value) in (
        ("seasonal_extension_hours", 17.0),
        ("seasonal_extension_hours", -1.0),
        ("season_period_days", 0.0),
        ("season_peak_day_of_year", 400.0),
        ("low_latency_capacity_fraction", 0.0),
        ("low_latency_capacity_fraction", 1.5),
    )
        bad = deepcopy(base)
        bad["contacts"] = Dict{String,Any}(key => value)
        @test_throws ArgumentError TelemetryCore.contacts_settings(bad)
    end
    overlapping = deepcopy(base)
    overlapping["contacts"] = Dict{String,Any}(
        "passes" => Any[
            Dict{String,Any}("start" => "2035-01-02T08:00:00", "duration_hours" => 8.0),
            Dict{String,Any}("start" => "2035-01-02T12:00:00", "duration_hours" => 8.0),
        ],
    )
    @test_throws ArgumentError TelemetryCore.contacts_settings(overlapping)
    mixed = deepcopy(base)
    mixed["contacts"] = Dict{String,Any}(
        "passes" => Any[Dict{String,Any}(
            "start" => "2035-01-02T08:00:00",
            "duration_hours" => 8.0,
        ),],
        "exceptions" => Any[Dict{String,Any}("date" => "2035-01-04")],
    )
    @test_throws ArgumentError TelemetryCore.contacts_settings(mixed)
    mktempdir() do dir
        csv_path = joinpath(dir, "passes.csv")
        write(
            csv_path,
            "Start,DurationHours\n2035-01-03T22:00:00,6.0\n2035-01-02T08:00:00,8.0\n",
        )
        from_csv = deepcopy(base)
        from_csv["contacts"] = Dict{String,Any}("schedule_csv" => csv_path)
        passes = TelemetryCore.contacts_settings(from_csv).passes
        @test length(passes) == 2 && passes[1].start == DateTime(2035, 1, 2, 8)
        @test TelemetryCore.is_visible(
            TelemetryCore.visibility_model(from_csv),
            DateTime(2035, 1, 4, 2),
        )
        both = deepcopy(from_csv)
        both["contacts"]["passes"] =
            Any[Dict{String,Any}("start" => "2035-01-05T08:00:00", "duration_hours" => 1.0)]
        @test_throws ArgumentError TelemetryCore.contacts_settings(both)
    end
    # The default configuration (the seasonal-peak reference scenario) carries
    # one marker-triggered period on the evening of 3 April 2035.
    shipped = TelemetryCore.load_config(joinpath(dirname(@__DIR__), "config.toml"))
    @test length(TelemetryCore.contacts_settings(shipped).low_latency_periods) == 1
    @test TelemetryCore.is_visible(
        TelemetryCore.visibility_model(shipped),
        DateTime(2035, 4, 3, 21),
    )

    # Delivery-delay table: a batch ingested inside a low-latency period is
    # flagged and counted, also inside the nominal pass (09:00, in the second
    # period); `Due` is true when the content end plus the requirement
    # (0.96 h) falls at or before the mission end (07:00).
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3)
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [telemetry]
                session_start = "08:00:00"
                session_duration_hours = 8.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                [post_processing]
                delivery_requirement_hours = 0.96
                [[contacts.low_latency_periods]]
                start = "2035-01-01T06:00:00"
                duration_hours = 1.0
                [[contacts.low_latency_periods]]
                start = "2035-01-01T09:00:00"
                duration_hours = 1.0
                """,
            )
        end
        for (name, epoch) in (("ARCH_batch_1", t0 - D), ("LIVE_batch_2", t0))
            bdir = mkpath(joinpath(dir, "ground", name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        TelemetryCore.log_rx_event(dir, t0 + Minute(30), "LIVE_batch_2", "ingested", 0)
        TelemetryCore.log_rx_event(dir, t0 + Hour(3), "ARCH_batch_1", "ingested", 0)
        table = Metrology.delivery_delay_table(dir)
        @test table.LowLatency == [true, true]
        @test Metrology.delivery_compliance(table, 24.0).via_low_latency == 2
        @test table.Due == [true, false]
    end
end

@testset "Event markers and marker latency" begin
    # Accessor: sorting, defaults, validation, and the triggered period.
    base = valid_test_cfg()
    cfg = deepcopy(base)
    cfg["events"] = Dict{String,Any}(
        "markers" => Any[
            Dict{String,Any}(
                "time" => "2035-01-02T14:00:00",
                "label" => "late",
                "low_latency_after_hours" => 2.0,
                "low_latency_duration_hours" => 1.0,
                "low_latency_capacity_fraction" => 0.3,
            ),
            Dict{String,Any}("time" => "2035-01-01T09:00:00"),
        ],
    )
    markers = TelemetryCore.event_marker_settings(cfg)
    @test [m.label for m in markers] == ["marker 2", "late"]
    @test markers[1].time == DateTime(2035, 1, 1, 9) &&
          markers[1].low_latency_duration_hours == 0.0
    periods = TelemetryCore.contacts_settings(cfg).low_latency_periods
    @test length(periods) == 1 &&
          periods[1].start == DateTime(2035, 1, 2, 16) &&
          periods[1].stop == DateTime(2035, 1, 2, 17) &&
          isapprox(periods[1].capacity, 0.3; rtol = 1e-12) &&
          periods[1].label == "late"
    @test TelemetryCore.get_bandwidth_factor(
        TelemetryCore.visibility_model(cfg),
        DateTime(2035, 1, 2, 16, 30),
    ) ≈ 0.3 rtol = 1e-12
    @test TelemetryCore.validate_config(cfg) isa AbstractDict
    @test TelemetryCore.ground_settings(base).processing_latency_hours == 1.0
    for entry in (
        Dict{String,Any}("label" => "no time"),
        Dict{String,Any}("time" => "not a date"),
        Dict{String,Any}(
            "time" => "2035-01-01T09:00:00",
            "low_latency_after_hours" => -1.0,
        ),
        Dict{String,Any}(
            "time" => "2035-01-01T09:00:00",
            "low_latency_duration_hours" => 1.0,
            "low_latency_capacity_fraction" => 0.0,
        ),
    )
        bad = deepcopy(base)
        bad["events"] = Dict{String,Any}("markers" => Any[entry])
        @test_throws ArgumentError TelemetryCore.event_marker_settings(bad)
    end
    duplicate = deepcopy(base)
    duplicate["events"] = Dict{String,Any}(
        "markers" => Any[
            Dict{String,Any}("time" => "2035-01-01T09:00:00", "label" => "x"),
            Dict{String,Any}("time" => "2035-01-01T10:00:00", "label" => "x"),
        ],
    )
    @test_throws ArgumentError TelemetryCore.event_marker_settings(duplicate)
    negative = deepcopy(base)
    negative["ground"] = Dict{String,Any}("processing_latency_hours" => -0.5)
    @test_throws ArgumentError TelemetryCore.ground_settings(negative)
    hits = TelemetryCore.batch_markers(
        markers,
        DateTime(2035, 1, 1, 8),
        DateTime(2035, 1, 1, 9),
    )
    @test isempty(hits) # half-open span: the 09:00 marker belongs to the next batch
    @test length(
        TelemetryCore.batch_markers(
            markers,
            DateTime(2035, 1, 1, 9),
            DateTime(2035, 1, 1, 10),
        ),
    ) == 1

    # Emitter stamping during pre-population: the marker lands in the
    # metadata of the holding batch and in events_tx.csv, and the batch
    # replay treats the marker row as state-preserving.
    stamp_id = "TEST_RUN_markers_pid$(getpid())"
    stamp_dir = TelemetryCore.setup_run_dir(
        stamp_id;
        cfg = Dict{String,Any}(
            "simulation" => Dict{String,Any}(
                "speed_up" => 600.0,
                "start_sim_time" => "2035-01-01T10:00:00",
            ),
        ),
    )
    try
        start_sim = DateTime(2035, 1, 1, 10)
        marker = TelemetryCore.EventMarker(start_sim - Minute(10), "glitch")
        with_logger(NullLogger()) do
            Emitter.pre_populate(
                VirtualInstrument.InstrumentState(
                    Emitter.instrument_epoch(start_sim, 0.01),
                    4.0,
                    60.0,
                    "synthetic",
                    "";
                    markers = [marker],
                ),
                start_sim,
                TelemetryCore.run_directory(stamp_id);
                batch_size = 3,
                markers = [marker],
            )
        end
        # Batches span 3 min from 10:00 − 14.4 min: the second one holds −10 min.
        meta = TelemetryCore.read_batch_metadata(
            joinpath(stamp_dir, "onboard", "ARCH_batch_2"),
        )
        @test meta["markers"] == ["glitch"]
        @test !haskey(
            TelemetryCore.read_batch_metadata(
                joinpath(stamp_dir, "onboard", "ARCH_batch_1"),
            ),
            "markers",
        )
        tx = TelemetryCore.read_table(joinpath(stamp_dir, "events_tx.csv"))
        marker_rows = tx[tx.Event .== "marker", :]
        @test nrow(marker_rows) == 1 &&
              String(marker_rows.Batch[1]) == "ARCH_batch_2" &&
              DateTime(marker_rows.SimTime[1]) == marker.time
        @test TelemetryCore.max_logged_batch_id(stamp_dir) == 5 # 15 segments of 60 s in 0.01 d
        TelemetryCore.save_markers(stamp_dir, [marker])
        loaded = TelemetryCore.load_markers(stamp_dir)
        @test length(loaded) == 1 &&
              loaded[1].label == "glitch" &&
              loaded[1].time == marker.time
        @test isempty(TelemetryCore.load_markers(mktempdir()))
        # No rx events: every batch stays onboard through the replay.
        states = with_logger(NullLogger()) do
            Masks.reconstruct_batch_states(
                stamp_dir,
                DataFrame(SimTime = [start_sim + Minute(1)]),
            )
        end
        @test length(states) == 1 && length(states[1].onboard_archive) == 5
    finally
        rm(stamp_dir; recursive = true, force = true)
    end

    # Marker latency on the synthetic schedule of the alert-latency test:
    # a marker inside LIVE_batch_5 counts from its own instant, a marker
    # before the first batch yields a missing row.
    mktempdir() do dir
        t0 = DateTime(2035, 1, 1, 6)
        D = Minute(3)
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(
                io,
                """
                [simulation]
                speed_up = 60.0
                start_sim_time = "2035-01-01T06:00:00"
                mission_wall_seconds = 60.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                """,
            )
        end
        epochs =
            Dict("ARCH_batch_1" => t0 - 2D, "ARCH_batch_2" => t0 - D, "LIVE_batch_3" => t0)
        for (name, epoch) in epochs
            bdir = mkpath(joinpath(dir, "ground", name))
            write(
                joinpath(bdir, "metadata.json"),
                """{"batch_id":$(TelemetryCore.batch_id(name)),"segment_count":3,"created_at":"$(epoch + D)","content_epoch":"$epoch"}""",
            )
            TelemetryCore.log_tx_event(dir, epoch + D, name, "gen")
        end
        for (name, t) in (
            ("LIVE_batch_3", t0 + Minute(4)),
            ("ARCH_batch_2", t0 + Minute(5)),
            ("ARCH_batch_1", t0 + Minute(6)),
        )
            TelemetryCore.log_rx_event(dir, t, name, "ingested", 0)
        end
        TelemetryCore.save_markers(
            dir,
            [
                TelemetryCore.EventMarker(t0 + Minute(1), "inside"),
                TelemetryCore.EventMarker(t0 - Hour(1), "before"),
            ],
        )
        table = Metrology.marker_latency_table(dir; lookback_hours = 0.1)
        inside = table[table.Label .== "inside", :]
        # δ = 0 and D: the alert batch alone (4 min − 1 min), then ARCH_2
        # (5 min − 1 min); the FIFO drain hands 4, 5, 6 min to ARCH_1,
        # ARCH_2, LIVE_3 in order.
        @test inside.Batch == fill("LIVE_batch_3", 3)
        @test inside.Lookback_Hours ≈ [0.0, 0.05, 0.1] rtol = 1e-12
        @test collect(inside.LIFO_Hours) ≈ [3.0, 4.0, 5.0] ./ 60 rtol = 1e-12
        @test collect(inside.FIFO_Hours) ≈ [5.0, 5.0, 5.0] ./ 60 rtol = 1e-12
        before = table[table.Label .== "before", :]
        @test nrow(before) == 1 && before.Batch[1] == "" && ismissing(before.LIFO_Hours[1])
        with_logger(NullLogger()) do
            @test endswith(
                MetrologyFigures.plot_alert_latency(
                    dir;
                    lookback_hours = 0.1,
                    processing_latency_hours = 0.5,
                ),
                "alert_latency.png",
            )
            Metrology.write_metrology_tables(dir; lookback_hours = 0.1)
        end
        @test isfile(joinpath(dir, "alert_latency_markers.csv"))
    end
end

# The run adapter against a lossy tick run with a marker, a scheduled
# generation gap and two label spans.

@testset "Run adapter" begin
    cfg = TelemetryCore.load_config(
        joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml"),
    )
    cfg["simulation"]["mission_days"] = 0.2
    cfg["simulation"]["initial_downtime_days"] = 0.05
    cfg["packet_loss"]["p_loss"] = 0.3
    cfg["post_processing"]["session_figures"] = false
    cfg["post_processing"]["state_raster"] = false
    cfg["post_processing"]["alert_latency"] = false
    cfg["events"] = Dict{String,Any}(
        "markers" => Any[Dict{String,Any}(
            "time" => "2035-01-01T07:30:00",
            "label" => "transient",
            "low_latency_after_hours" => 1.0,
            "low_latency_duration_hours" => 0.5,
        ),],
    )
    cfg["disruption"] = Dict{String,Any}(
        "events" => Any[Dict{String,Any}(
            "type" => "antenna_repointing",
            "label" => "repoint",
            "affects" => "generation",
            "start_day" => 0.08,
            "duration_hours" => 0.25,
        ),],
    )
    cfg["labels"] = Any[
        Dict{String,Any}(
            "label" => "mbhb_1",
            "label_start_index" => 100,
            "label_end_index" => 2500,
        ),
        Dict{String,Any}(
            "label" => "mbhb_2",
            "label_start_index" => 50,
            "label_end_index" => 10,
        ),
    ]
    run_id = "TEST_RUN_adapter_pid$(getpid())"
    run_dir = with_logger(NullLogger()) do
        Supervisor.run_mission(cfg; run_id = run_id, orig_stdout = devnull)
    end
    try
        assert_clean_run(run_dir)
        run = RunAdapter.open_run(run_id)          # by identifier
        @test RunAdapter.open_run(run_dir).run_dir == run.run_dir   # by path
        g = RunAdapter.run_geometry(run)
        @test g.points_per_batch == 2400 &&
              g.mode == "tick" &&
              g.payload_rows === nothing &&
              g.columns == ["Amplitude"]
        @test g.payload_origin == DateTime(2035, 1, 1, 6) - Hour(1) - Minute(12)
        @test RunAdapter.run_state(run) === :complete && RunAdapter.record_final(run)
        @test RunAdapter.time_row(g, RunAdapter.row_time(g, 4801)) == 4801
        batches = RunAdapter.list_batches(run)
        @test issorted(b.index for b in batches)
        @test all(length(b.rows) == g.points_per_batch for b in batches)
        rx = TelemetryCore.read_table(joinpath(run_dir, "events_rx.csv"))
        lost = Set(String.(rx.Batch[rx.Event .== "lost"]))
        @test !isempty(lost)
        @test Set(b.name for b in batches if b.state === :lost) == lost
        @test all(b.content_epoch == RunAdapter.row_time(g, first(b.rows)) for b in batches)
        # One batch by name: the record and state rule of list_batches; nothing
        # for a batch in neither ground/ nor lost/, an error for a non-name.
        @test all(RunAdapter.batch_record(run, b.name) == b for b in batches)
        @test RunAdapter.batch_record(run, "LIVE_batch_999999") === nothing
        @test RunAdapter.batch_record(run, SubString(first(batches).name, 1)) ==
              first(batches)
        for bad in ("LIVE_batch_", "LIVE_batch_1/..", "../ground", "seg_1.csv")
            @test_throws ArgumentError RunAdapter.batch_record(run, bad)
        end
        # A batch on both sides of the scheduled gap keeps its stamped rows.
        tx = TelemetryCore.read_table(joinpath(run_dir, "events_tx.csv"))
        @test count(==("gap_start"), tx.Event) == 1
        payload = RunAdapter.read_batch(
            run,
            first(b.name for b in batches if b.state === :ground),
        )
        @test payload isa Vector{Float32} && length(payload) == g.points_per_batch
        @test_throws ArgumentError RunAdapter.read_batch(run, "LIVE_batch_999999")
        # Delivered-only reads: a ground batch as before; a lost one is served
        # from lost/ for diagnostics and refused under delivered = true.
        ground_name = first(b.name for b in batches if b.state === :ground)
        lost_name = first(b.name for b in batches if b.state === :lost)
        @test RunAdapter.read_batch_matrix(run, ground_name; delivered = true) ==
              RunAdapter.read_batch_matrix(run, ground_name)
        @test RunAdapter.read_batch(run, ground_name; delivered = true) == payload
        @test size(RunAdapter.read_batch_matrix(run, lost_name)) == (g.points_per_batch, 1)
        @test_throws ArgumentError RunAdapter.read_batch_matrix(
            run,
            lost_name;
            delivered = true,
        )
        # A name that is no batch name is refused before a path is formed.
        for bad in ("../ground", "LIVE_batch_1#1", "seg_1.csv")
            @test_throws ArgumentError RunAdapter.read_batch_matrix(run, bad)
            @test_throws ArgumentError RunAdapter.batch_rows(run, "ground", bad)
        end
        # A stage other than the four stage directories is refused.
        @test_throws ArgumentError RunAdapter.batch_rows(run, "..", ground_name)
        # An absent batch is reported as absent.
        @test_throws "No batch" RunAdapter.batch_rows(run, "ground", "LIVE_batch_999999")
        @test_throws ArgumentError RunAdapter.read_batch(run, lost_name; delivered = true)
        @test_throws ArgumentError RunAdapter.read_batch(
            run,
            "LIVE_batch_999999";
            delivered = true,
        )
        events = RunAdapter.arrival_events(run)
        @test length(events) == nrow(rx)
        @test events[1].event in (:ingested, :retry, :lost) && events[1].attempt >= 0
        @test length(RunAdapter.arrival_events(run; after = length(events) - 3)) == 3
        @test isempty(RunAdapter.arrival_events(run; after = length(events)))
        # Markers carry their payload row, in the file and through the adapter.
        marks = RunAdapter.markers(run)
        @test length(marks) == 1 && marks[1].label == "transient"
        @test marks[1].row == RunAdapter.time_row(g, DateTime(2035, 1, 1, 7, 30))
        @test "PayloadRow" in
              names(TelemetryCore.read_table(joinpath(run_dir, "markers.csv")))
        # The label spans of the scenario sit beside the markers, on the payload grid.
        spans = RunAdapter.label_spans(run)
        by_class(c) = [s for s in spans if s.class == c]
        @test isfile(joinpath(run_dir, "label_spans.csv"))
        @test all(s.class in Masks.LABEL_SPAN_CLASSES for s in spans)
        @test issorted(first(s.rows) for s in spans)
        @test by_class("initial_downtime")[1].rows == 1:17280
        labeled = by_class("label")
        @test length(labeled) == 1 &&
              labeled[1].label == "mbhb_1" &&
              labeled[1].rows == 100:2500
        gap = by_class("generation_gap")
        @test length(gap) == 1 &&
              gap[1].type == "antenna_repointing" &&
              gap[1].label == "repoint"
        @test gap[1].rows == 44929:48528
        ll = by_class("low_latency")
        @test length(ll) == 1 && ll[1].type == "triggered" && ll[1].label == "transient"
        @test ll[1].rows == 53281:60480
        pass = by_class("contact")
        @test length(pass) == 1 && pass[1].type == "pass" && pass[1].rows == 46081:86400
        @test all(
            s.content_start == RunAdapter.row_time(g, first(s.rows)) &&
                s.content_end == RunAdapter.row_time(g, last(s.rows) + 1) for s in spans
        )
        @test isempty(by_class("blackout")) && isempty(by_class("recovery"))
        # Post-processing regenerates the table only when it is absent (runs before 2.6.0).
        rm(joinpath(run_dir, "label_spans.csv"))
        with_logger(NullLogger()) do
            Supervisor.post_process!(
                Supervisor.post_processing_plan(TelemetryCore.load_run_config(run_dir)),
                run_dir;
                orig_stdout = devnull,
            )
        end
        @test RunAdapter.label_spans(run) == spans
        # The producer's feed holds every hole of the gap table, each with its
        # declaration instant.
        table = Masks.gap_table(run_dir)
        declared = RunAdapter.declared_holes(run)
        @test any(h -> h.cause === :scheduled && ismissing(h.batch), declared)
        @test all(h -> h.content_end > h.content_start, declared)
        @test Set(
            (h.cause, coalesce(h.batch, ""), first(h.rows), last(h.rows)) for h in declared
        ) == Set(
            (Symbol(r.Cause), coalesce(r.Batch, ""), r.RowFirst, r.RowLast) for
            r in eachrow(table)
        )
        @test all(h.declared_at isa DateTime for h in declared)
        for r in eachrow(rx[rx.Event .== "lost", :])
            hole = only(d for d in declared if d.cause === :lost && d.batch == r.Batch)
            @test hole.declared_at == r.SimTime
        end
        @test length(RunAdapter.declared_holes(run; after = length(declared) - 2)) == 2
        @test isempty(RunAdapter.declared_holes(run; after = length(declared)))
        # Feed cursors read each feed once, by byte offset, and leave a line
        # still being written for the next call.
        arrivals = RunAdapter.FeedCursor(run, :arrivals)
        @test RunAdapter.arrival_events(arrivals) == events
        @test isempty(RunAdapter.arrival_events(arrivals)) &&
              arrivals.rows == length(events)
        hole_cursor = RunAdapter.FeedCursor(run, :holes)
        @test isequal(RunAdapter.declared_holes(hole_cursor), declared)
        @test isempty(RunAdapter.declared_holes(hole_cursor))
        @test_throws ArgumentError RunAdapter.FeedCursor(run, :metrics)
        @test_throws ArgumentError RunAdapter.declared_holes(arrivals)
        # Delivered rows: the stamped rows of every ingested batch, pruned ones
        # included, merged; disjoint from every hole a delivered batch cannot
        # have, the scheduled generation gap among them.
        delivered = RunAdapter.delivered_rows(run)
        @test !isempty(delivered) && issorted(delivered; by = first)
        @test all(last(a) + 1 < first(b) for (a, b) in zip(delivered, delivered[2:end]))
        expected = RunAdapter.merge_intervals([
            b.rows for b in batches if b.state in (:ground, :pruned)
        ])
        @test delivered == expected
        covered = Set(Iterators.flatten(delivered))
        @test all(isdisjoint(covered, h.rows) for h in declared if h.cause !== :pruned)
        @test any(h -> h.cause === :scheduled, declared)
        ingested = [e for e in events if e.event === :ingested]
        @test isempty(RunAdapter.delivered_rows(run; at = ingested[1].sim_time - Second(1)))
        first_batch = only(b for b in batches if b.name == ingested[1].batch)
        at_first = RunAdapter.delivered_rows(run; at = ingested[1].sim_time)
        @test first_batch.rows ⊆ Set(Iterators.flatten(at_first))
        mktempdir() do tmp
            feed = joinpath(tmp, "events_rx.csv")
            partial = RunAdapter.FeedCursor(feed, :arrivals, "", 0, 0)
            @test isempty(RunAdapter.arrival_events(partial)) && partial.offset == 0
            text = read(joinpath(run_dir, "events_rx.csv"))
            line_ends = findall(==(UInt8('\n')), text)
            cut = line_ends[4] + 5 # header and three rows, then part of the fourth
            write(feed, text[1:cut])
            @test RunAdapter.arrival_events(partial) == events[1:3]
            write(feed, text)
            @test RunAdapter.arrival_events(partial) == events[4:end]
            @test partial.offset == length(text) && partial.rows == length(events)
        end
        # Before the first hole is declared there is no feed file, and no hole.
        mktempdir() do tmp
            bare_dir = joinpath(tmp, basename(run_dir))
            cp(run_dir, bare_dir)
            rm(joinpath(bare_dir, "holes.csv"))
            bare = RunAdapter.open_run(bare_dir)
            @test isempty(RunAdapter.declared_holes(bare))
            @test isempty(RunAdapter.declared_holes(RunAdapter.FeedCursor(bare, :holes)))
        end
        # A last line still being written, cut inside any field, is left out
        # by the whole-file readers as by the cursors.
        mktempdir() do tmp
            torn_dir = joinpath(tmp, basename(run_dir))
            cp(run_dir, torn_dir)
            # The copy is an active run: its last line is being written.
            rm(joinpath(torn_dir, "RUN_COMPLETE"); force = true)
            rm(joinpath(torn_dir, "RUN_ABORTED"); force = true)
            touch(joinpath(torn_dir, "RUN_ACTIVE"))
            torn = RunAdapter.open_run(torn_dir)
            last_row = split(readlines(joinpath(torn_dir, "events_rx.csv"))[end], ',')
            for fragment in (
                join(last_row[1:2], ',') * ",inges",
                last_row[1] * ",LIVE_bat",
                "2035-01-0",
            )
                rx = read(joinpath(run_dir, "events_rx.csv"), String)
                write(joinpath(torn_dir, "events_rx.csv"), rx * fragment)
                @test RunAdapter.arrival_events(torn) == events
                @test RunAdapter.arrival_events(torn; after = length(events) - 3) ==
                      events[(end-2):end]
                @test RunAdapter.delivered_rows(torn) == delivered
            end
            feed = read(joinpath(run_dir, "holes.csv"), String)
            write(joinpath(torn_dir, "holes.csv"), feed * "lost,ARCH_bat")
            @test isequal(RunAdapter.declared_holes(torn), declared)
            # A feed that holds its header alone has no rows; one with CRLF
            # line ends reads as the original.
            rx = read(joinpath(run_dir, "events_rx.csv"), String)
            write(joinpath(torn_dir, "events_rx.csv"), first(split(rx, '\n')) * "\n")
            @test RunAdapter.arrival_events(torn) == RunAdapter.ArrivalEvent[]
            write(joinpath(torn_dir, "events_rx.csv"), replace(rx, "\n" => "\r\n"))
            @test RunAdapter.arrival_events(torn) == events
        end
        # Once the run has ended no line is being written: a last line without
        # newline is read when it is a complete row and left out with a warning
        # when it is not.
        mktempdir() do tmp
            feed_dir = joinpath(tmp, basename(run_dir))
            cp(run_dir, feed_dir)
            rx_path = joinpath(feed_dir, "events_rx.csv")
            holes_path = joinpath(feed_dir, "holes.csv")
            function open_with(sentinel)
                for s in ("RUN_ACTIVE", "RUN_COMPLETE", "RUN_ABORTED", "RUN_POSTPROCESSING")
                    rm(joinpath(feed_dir, s); force = true)
                end
                touch(joinpath(feed_dir, sentinel))
                return RunAdapter.open_run(feed_dir)
            end
            header = "SimTime,Batch,Event,Attempt"
            row1 = "2035-01-01T06:05:00.0,LIVE_batch_1,ingested,0"
            row2 = "2035-01-01T06:08:00.0,LIVE_batch_2,ingested,0"
            # Active run: the last row is read once its newline is written.
            live = open_with("RUN_ACTIVE")
            write(rx_path, header * "\n" * row1 * "\n" * row2)
            @test length(RunAdapter.arrival_events(live)) == 1
            cursor = RunAdapter.FeedCursor(live, :arrivals)
            @test length(RunAdapter.arrival_events(cursor)) == 1
            open(io -> write(io, "\n"), rx_path, "a")
            rest = RunAdapter.arrival_events(cursor)
            @test length(rest) == 1 && rest[1].batch == "LIVE_batch_2"
            @test cursor.offset == filesize(rx_path)
            # Ended run: a complete last row is read, without a warning.
            quiet(x) = @test_logs min_level = Logging.Warn RunAdapter.arrival_events(x)
            warned(x) = @test_logs (:warn, r"incomplete row") RunAdapter.arrival_events(x)
            for sentinel in ("RUN_COMPLETE", "RUN_ABORTED")
                ended = open_with(sentinel)
                write(rx_path, header * "\n" * row1 * "\n" * row2)
                kept = quiet(ended)
                @test length(kept) == 2
                @test kept[2].batch == "LIVE_batch_2" &&
                      kept[2].event === :ingested &&
                      kept[2].sim_time == DateTime(2035, 1, 1, 6, 8)
            end
            ended = open_with("RUN_COMPLETE")
            cursor = RunAdapter.FeedCursor(ended, :arrivals)
            @test length(quiet(cursor)) == 2
            @test cursor.offset == filesize(rx_path) && cursor.rows == 2
            @test isempty(quiet(cursor))
            # Ended run: a last row whose instant lies after the year 9999, or
            # before the year 0000, is complete in the form the tables write.
            for (text, instant) in (
                ("10020-07-25T10:00:00.0", DateTime(10020, 7, 25, 10)),
                ("-0005-01-01T00:00:00.0", DateTime(-5)),
            )
                write(
                    rx_path,
                    header * "\n" * row1 * "\n" * text * ",LIVE_batch_2,ingested,0",
                )
                kept = quiet(ended)
                @test length(kept) == 2 && kept[2].sim_time == instant
            end
            # Ended run: a last row cut inside a field is left out, once.
            for tail in (
                "2035-01-01T06:08:00.0",
                "2035-01-01T06:08:00.0,LIVE_batch_2",
                "2035-01-01T06:08:00.0,LIVE_batch_2,ingested",
                "2035-01-01T06:08:00.0,LIVE_batch_2,ingested,",
                "2035-01-01T06:08",
            )
                write(rx_path, header * "\n" * row1 * "\n" * tail)
                @test length(warned(ended)) == 1
                cursor = RunAdapter.FeedCursor(ended, :arrivals)
                @test length(warned(cursor)) == 1
                @test cursor.offset == filesize(rx_path) - ncodeunits(tail)
                @test isempty(quiet(cursor))
            end
            # Ended run: a last line with every field but the batch name is
            # left out as well.
            tail = "2035-01-01T06:08:00.0,,ingested,0"
            write(rx_path, header * "\n" * row1 * "\n" * tail)
            @test length(warned(ended)) == 1
            cursor = RunAdapter.FeedCursor(ended, :arrivals)
            @test length(warned(cursor)) == 1
            @test cursor.offset == filesize(rx_path) - ncodeunits(tail)
            @test isempty(quiet(cursor))
            # Ended run: so is one whose event is empty, the batch named.
            tail = "2035-01-01T06:08:00.0,LIVE_batch_2,,0"
            write(rx_path, header * "\n" * row1 * "\n" * tail)
            @test length(warned(ended)) == 1
            cursor = RunAdapter.FeedCursor(ended, :arrivals)
            @test length(warned(cursor)) == 1
            @test cursor.offset == filesize(rx_path) - ncodeunits(tail)
            @test isempty(quiet(cursor))
            # Ended run: a header alone, without newline, holds no row.
            write(rx_path, header)
            @test isempty(quiet(ended))
            # Holes feed: a complete last row with an empty Batch is read.
            hole_header = "DeclaredAt,Cause,Batch,RowFirst,RowLast,ContentStart,ContentEnd"
            hole_row = "2035-01-01T06:10:00.0,scheduled,,1,720,2035-01-01T06:00:00.0,"
            write(holes_path, hole_header * "\n" * hole_row * "2035-01-01T06:03:00.0")
            holes = RunAdapter.declared_holes(ended)
            @test length(holes) == 1
            @test holes[1].cause === :scheduled && ismissing(holes[1].batch)
            @test holes[1].rows == 1:720
            @test holes[1].content_end == DateTime(2035, 1, 1, 6, 3)
            write(holes_path, hole_header * "\n" * hole_row * "2035-01-01T06:03")
            holes = @test_logs (:warn, r"incomplete row") RunAdapter.declared_holes(ended)
            @test isempty(holes)
            # Holes feed: only the batch may be empty. A complete last line
            # without its cause is left out.
            causeless = "2035-01-01T06:10:00.0,,LIVE_batch_3,1,720,2035-01-01T06:00:00.0,2035-01-01T06:03:00.0"
            write(holes_path, hole_header * "\n" * causeless)
            holes = @test_logs (:warn, r"incomplete row") RunAdapter.declared_holes(ended)
            @test isempty(holes)
            # Sentinel between two calls: the unterminated last row of an
            # active run is read once the run has ended.
            live = open_with("RUN_ACTIVE")
            write(rx_path, header * "\n" * row1 * "\n" * row2)
            cursor = RunAdapter.FeedCursor(live, :arrivals)
            @test length(quiet(cursor)) == 1
            ended = open_with("RUN_COMPLETE")
            late = quiet(cursor)
            @test length(late) == 1 && late[1].batch == "LIVE_batch_2"
            @test cursor.offset == filesize(rx_path)
            # Ended run: CRLF line ends, last row without line end.
            write(rx_path, header * "\r\n" * row1 * "\r\n" * row2)
            crlf = quiet(ended)
            @test length(crlf) == 2
            @test crlf[2].batch == "LIVE_batch_2" && crlf[2].attempt == 0
            # Ended run: a malformed instant in the first column is incomplete.
            malformed = "2035-01-01T06:0,LIVE_batch_2,ingested,0"
            write(rx_path, header * "\n" * row1 * "\n" * malformed)
            @test length(warned(ended)) == 1
            # A row completed after the sentinel is read by the cursor that
            # left it out.
            write(rx_path, header * "\n" * row1 * "\n" * "2035-01-01T06:08:00.0,LIVE_ba")
            cursor = RunAdapter.FeedCursor(ended, :arrivals)
            @test length(warned(cursor)) == 1
            open(io -> write(io, "tch_2,ingested,0\n"), rx_path, "a")
            completed = quiet(cursor)
            @test length(completed) == 1
            @test completed[1].batch == "LIVE_batch_2" &&
                  completed[1].event === :ingested &&
                  completed[1].sim_time == DateTime(2035, 1, 1, 6, 8) &&
                  completed[1].attempt == 0
            @test cursor.offset == filesize(rx_path)
            # Ended run: a lone line without newline that is not yet the whole
            # header stays ahead of the cursor, with one warning, and is adopted
            # as the header once the line is complete.
            ended = open_with("RUN_COMPLETE")
            write(rx_path, "SimTime,Batch,Ev")
            cursor = RunAdapter.FeedCursor(ended, :arrivals)
            @test isempty(warned(cursor))
            open(io -> write(io, "ent,Attempt\n" * row1 * "\n"), rx_path, "a")
            adopted = quiet(cursor)
            @test length(adopted) == 1 && adopted[1].batch == "LIVE_batch_1"
            # The five-argument constructor converts its arguments.
            c = RunAdapter.FeedCursor(
                rx_path,
                :arrivals,
                SubString("SimTime,Batch,Event,Attempt"),
                Int32(0),
                0,
            )
            @test c isa RunAdapter.FeedCursor
        end
        # The descriptor names the run, the producer, and the products with
        # their hashes.
        descriptor = TOML.parsefile(joinpath(run_dir, "descriptor.toml"))
        @test descriptor["run_id"] == run_id && descriptor["mode"] == "tick"
        @test descriptor["schema"] == "deepspacetelemetry-run/2"
        @test descriptor["points_per_batch"] == 2400 && descriptor["rng_seed"] == 1
        # The source identity of the snapshot, never without a tree hash.
        identity = TelemetryCore.source_identity()
        @test all(descriptor[String(key)] == value for (key, value) in pairs(identity))
        @test occursin(r"^[0-9a-f]{40}$", descriptor["git_tree_sha1"])
        @test TOML.parsefile(joinpath(run_dir, "descriptor.toml"))["payload_columns"] ==
              ["Amplitude"]
        @test haskey(descriptor["products"], "events_rx.csv") &&
              haskey(descriptor["products"], "masks/gaps.csv")
        @test haskey(descriptor["products"], "label_spans.csv")
        @test haskey(descriptor["products"], "holes.csv")
        @test descriptor["products"]["events_rx.csv"]["sha256"] ==
              bytes2hex(open(TelemetryCore.sha256, joinpath(run_dir, "events_rx.csv")))
        # The adapter returns the descriptor as written; absent, it is empty, and
        # a schema the adapter does not know is refused.
        @test RunAdapter.run_descriptor(run) == descriptor
        @test !isfile(joinpath(run_dir, "descriptor.toml.partial"))
        mktempdir() do tmp
            copy_dir = joinpath(tmp, basename(run_dir))
            cp(run_dir, copy_dir)
            copied = RunAdapter.open_run(copy_dir)
            path = joinpath(copy_dir, "descriptor.toml")
            text = read(path, String)
            write(
                path,
                replace(text, "deepspacetelemetry-run/2" => "deepspacetelemetry-run/1"),
            )
            @test RunAdapter.run_descriptor(copied)["schema"] == "deepspacetelemetry-run/1"
            write(
                path,
                replace(text, "deepspacetelemetry-run/2" => "deepspacetelemetry-run/9"),
            )
            @test_throws ArgumentError RunAdapter.run_descriptor(copied)
            write(path, replace(text, r"schema = \"[^\"]*\"\n" => ""))
            @test_throws ArgumentError RunAdapter.run_descriptor(copied)
            rm(path)
            @test RunAdapter.run_descriptor(copied) == Dict{String,Any}()
            # The producer renames a staged descriptor into place, rotating the
            # one it replaces; the products are those of the original.
            # (The regeneration above already rotated one descriptor of the run.)
            write(path, text)
            backups() = filter(startswith("descriptor#"), readdir(copy_dir))
            before = backups()
            TelemetryCore.write_run_descriptor(copy_dir)
            @test !isfile(path * ".partial")
            rotated = only(setdiff(backups(), before))
            @test read(joinpath(copy_dir, rotated), String) == text
            @test RunAdapter.run_descriptor(copied)["products"] == descriptor["products"]
            # A batch missing a segment file is refused: its samples would be
            # misaligned with its rows.
            other = first(
                b.name for b in batches if b.state === :ground && b.name != ground_name
            )
            other_dir = joinpath(copy_dir, "ground", other)
            rm(joinpath(other_dir, first(filter(startswith("seg_"), readdir(other_dir)))))
            @test_throws ArgumentError RunAdapter.read_batch_matrix(copied, other)
            # A rotated namesake (`<name>#k`) is a backup, not a batch.
            cp(
                joinpath(copy_dir, "ground", ground_name),
                joinpath(copy_dir, "ground", ground_name * "#1"),
            )
            listed = RunAdapter.list_batches(copied)
            @test count(b -> b.name == ground_name, listed) == 1
            @test all(b -> b.index > 0, listed)
            # A pruned batch, as the custodian leaves it: metadata and marker,
            # no payload. batch_record names its state; neither read serves it.
            pruned_dir = joinpath(copy_dir, "ground", ground_name)
            touch(joinpath(pruned_dir, "PRUNED"))
            for f in readdir(pruned_dir)
                startswith(f, "seg_") && rm(joinpath(pruned_dir, f))
            end
            record = RunAdapter.batch_record(copied, ground_name)
            @test record.state === :pruned &&
                  record.rows == only(b.rows for b in batches if b.name == ground_name)
            @test only(
                b for b in RunAdapter.list_batches(copied) if b.name == ground_name
            ) == record
            @test_throws ArgumentError RunAdapter.read_batch_matrix(copied, ground_name)
            @test_throws ArgumentError RunAdapter.read_batch_matrix(
                copied,
                ground_name;
                delivered = true,
            )
        end
        # A run of a producer before the declared-hole feed (2.6.0) is refused
        # by default; one without a recorded version is opened with a warning.
        old = joinpath(TelemetryCore.runs_root(), run_id * "_old")
        cp(run_dir, old)
        snapshot = joinpath(old, "config_snapshot.toml")
        text = read(snapshot, String)
        write(
            snapshot,
            replace(text, r"package_version = \"[^\"]*\"" => "package_version = \"2.5.0\""),
        )
        @test_throws ArgumentError RunAdapter.open_run(old)
        @test RunAdapter.MINIMUM_PRODUCER_VERSION == v"2.6.0"
        @test RunAdapter.open_run(old; minimum_version = v"2.5.0").geometry.package_version ==
              "2.5.0"
        write(snapshot, replace(text, r"\s*package_version = \"[^\"]*\"\n" => "\n"))
        @test (@test_logs (:warn, r"no producer version") RunAdapter.open_run(old)) isa
              RunAdapter.RunHandle
        rm(old; recursive = true, force = true)
        @test_throws ArgumentError RunAdapter.open_run(
            joinpath(TelemetryCore.runs_root(), "absent"),
        )
    finally
        rm(run_dir; recursive = true, force = true)
    end
end

@testset "Run adapter: payload columns" begin
    mktempdir() do tmp
        ramp = joinpath(tmp, "ramp3.csv")
        n = 40_000
        CSV.write(
            ramp,
            DataFrame(
                A = Float32.(1:n),
                E = Float32.(2 .* (1:n)),
                T = Float32.(3 .* (1:n)),
            ),
        )
        cfg = TelemetryCore.load_config(
            joinpath(TelemetryCore.PROJECT_ROOT[], "scenarios", "deterministic_1d.toml"),
        )
        cfg["simulation"]["mission_days"] = 0.1
        cfg["simulation"]["initial_downtime_days"] = 0.02
        cfg["physics"]["data_source"] = "external"
        cfg["physics"]["external_data_path"] = ramp
        cfg["physics"]["external_data_columns"] = ["T", "A"]
        for key in (
            "session_figures",
            "state_raster",
            "alert_latency",
            "delivery_delay",
            "generate_mask_timeline",
        )
            cfg["post_processing"][key] = false
        end
        run_id = "TEST_RUN_columns_pid$(getpid())"
        run_dir = with_logger(NullLogger()) do
            Supervisor.run_mission(cfg; run_id = run_id, orig_stdout = devnull)
        end
        try
            snapshot = TOML.parsefile(joinpath(run_dir, "config_snapshot.toml"))
            @test snapshot["provenance"]["external_data_columns"] == ["T", "A"]
            @test TOML.parsefile(joinpath(run_dir, "descriptor.toml"))["payload_columns"] ==
                  ["T", "A"]
            run = RunAdapter.open_run(run_dir)
            g = RunAdapter.run_geometry(run)
            @test g.columns == ["T", "A"]
            batches = RunAdapter.list_batches(run)
            name = first(b.name for b in batches if b.state === :ground)
            rows = only(b.rows for b in batches if b.name == name)
            matrix = RunAdapter.read_batch_matrix(run, name)
            @test size(matrix) == (g.points_per_batch, 2)
            @test matrix[:, 1] == Float32.(3 .* rows) && matrix[:, 2] == Float32.(rows)
            @test RunAdapter.read_batch(run, name) == Float32.(3 .* rows)
            @test RunAdapter.read_batch(run, name; column = "A") == Float32.(rows)
            @test RunAdapter.read_batch(run, name; column = 2) == Float32.(rows)
            @test_throws ArgumentError RunAdapter.read_batch(run, name; column = "E")
            @test_throws ArgumentError RunAdapter.read_batch(run, name; column = 3)
            segment = first(
                filter(
                    f -> startswith(f, "seg_"),
                    readdir(joinpath(run_dir, "ground", name)),
                ),
            )
            @test readline(joinpath(run_dir, "ground", name, segment)) == "T,A"
            # A segment whose columns differ from the run's is refused.
            path = joinpath(run_dir, "ground", name, segment)
            text = read(path, String)
            write(path, replace(text, "T,A" => "T,E"; count = 1))
            @test_throws ArgumentError RunAdapter.read_batch_matrix(run, name)
        finally
            rm(run_dir; recursive = true, force = true)
        end
    end
end

# The adapter is the versioned interface: its names are public for qualified
# use, and a consumer that runs ExplicitImports' public-access check over its
# own source needs no ignore list for them.
@testset "Run adapter: public surface" begin
    surface = (
        :RunHandle,
        :RunGeometry,
        :BatchRecord,
        :ArrivalEvent,
        :Hole,
        :FeedCursor,
        :MINIMUM_PRODUCER_VERSION,
        :open_run,
        :run_geometry,
        :run_state,
        :record_final,
        :run_descriptor,
        :list_batches,
        :batch_record,
        :batch_rows,
        :read_batch,
        :read_batch_matrix,
        :arrival_events,
        :delivered_rows,
        :markers,
        :label_spans,
        :declared_holes,
        :row_time,
        :time_row,
    )
    @test Base.ispublic(DeepSpaceTelemetry, :RunAdapter)
    @test all(name -> isdefined(RunAdapter, name), surface)
    @test all(name -> Base.ispublic(RunAdapter, name), surface)
    @test !any(name -> Base.isexported(RunAdapter, name), surface)
    function consumer_module(names)
        file = joinpath(mktempdir(), "RunAdapterConsumer.jl")
        accesses = join(("DeepSpaceTelemetry.RunAdapter.$name" for name in names), ", ")
        write(
            file,
            """
            module RunAdapterConsumer
            using DeepSpaceTelemetry: DeepSpaceTelemetry
            surface() = ($accesses,)
            end
            """,
        )
        host = Module(:RunAdapterConsumerHost)
        Base.include(host, file)
        # The binding is newer than this function's world: read it in the
        # latest world (a plain access warns on 1.12 and errors later).
        return Base.invokelatest(getglobal, host, :RunAdapterConsumer), file
    end
    consumer, file = consumer_module(surface)
    @test ExplicitImports.check_all_qualified_accesses_are_public(consumer, file) ===
          nothing
    # The check is not vacuous: an internal helper still fails it.
    consumer, file = consumer_module((:segment_files,))
    @test_throws ExplicitImports.NonPublicQualifiedAccessException ExplicitImports.check_all_qualified_accesses_are_public(
        consumer,
        file,
    )
end

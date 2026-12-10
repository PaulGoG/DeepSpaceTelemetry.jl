# VirtualInstrument: the flag payload and external ingestion.

@testset "VirtualInstrument flag series" begin
    start_t = DateTime(2030, 1, 1)
    # One marker inside the third segment, one on the boundary opening the
    # fifth, one before the stream starts.
    markers = [
        TelemetryCore.EventMarker(start_t + Second(150), "inside"),
        TelemetryCore.EventMarker(start_t + Second(240), "boundary"),
        TelemetryCore.EventMarker(start_t - Second(1), "before"),
    ]
    vi = VirtualInstrument.InstrumentState(start_t, 4.0, 60.0, "synthetic", ""; markers)
    segments = [VirtualInstrument.next_segment!(vi) for _ in 1:6]
    @test [s.id for s in segments] == 1:6
    @test [s.timestamp for s in segments] == [start_t + Second(60 * k) for k in 0:5]
    @test all(s -> length(s.data) == 240, segments)
    @test all(s -> eltype(s.data) == Float32, segments)
    # A segment is 1 throughout when its span [epoch, epoch + 60 s) holds a
    # marker and 0 throughout otherwise; a marker on a boundary belongs to the
    # segment it opens.
    @test [unique(s.data) for s in segments] == [[0.0f0], [0.0f0], [1.0f0], [0.0f0], [1.0f0], [0.0f0]]
    @test vi.last_t == start_t + Second(360)

    quiet = VirtualInstrument.InstrumentState(start_t, 4.0, 60.0, "synthetic", "")
    @test all(iszero, VirtualInstrument.next_segment!(quiet).data)

    # The series depends on the content clock alone: an instrument started
    # later, or one whose clock jumped a generation gap, flags the same instants.
    late = VirtualInstrument.InstrumentState(
        start_t + Second(120),
        4.0,
        60.0,
        "synthetic",
        "";
        markers,
    )
    @test VirtualInstrument.next_segment!(late).data == segments[3].data
    jumped = VirtualInstrument.InstrumentState(start_t, 4.0, 60.0, "synthetic", ""; markers)
    @test VirtualInstrument.advance_to!(jumped, start_t + Second(200)) ==
          start_t + Second(240)
    @test all(isone, VirtualInstrument.next_segment!(jumped).data)

    # Sub-second segments advance the content clock exactly.
    fast = VirtualInstrument.InstrumentState(start_t, 10.0, 0.5, "synthetic", "")
    foreach(_ -> VirtualInstrument.next_segment!(fast), 1:3)
    @test fast.last_t == start_t + Millisecond(1500)
    @test TelemetryCore.segment_period(0.07) == Millisecond(70)

    # Not a whole number of milliseconds; less than one sample per segment;
    # unknown source; non-positive rate.
    for (rate, duration, source) in (
        (4.0, 0.0005, "synthetic"),
        (0.01, 60.0, "synthetic"),
        (4.0, 60.0, "analytic"),
        (0.0, 60.0, "synthetic"),
    )
        @test_throws ArgumentError VirtualInstrument.InstrumentState(
            start_t,
            rate,
            duration,
            source,
            "",
        )
    end
end

@testset "VirtualInstrument External" begin
    # Relative external paths resolve against PROJECT_ROOT[], not the CWD
    # (the test process runs from test/, not from the package root).
    # The fixture lives in a temporary directory and is passed as a path
    # relative to PROJECT_ROOT[], so the real data/ tree stays untouched.
    fixture_dir = mktempdir()
    abs_name = joinpath(fixture_dir, "ext.csv")
    rel_name = relpath(abs_name, TelemetryCore.PROJECT_ROOT[])
    try
        CSV.write(abs_name, DataFrame(Amplitude = Float32[1.0, 2.0, 3.0, 4.0]))
        vi_rel = VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            rel_name,
        )
        @test vec(vi_rel.source.samples) == Float32[1.0, 2.0, 3.0, 4.0]
    finally
        rm(fixture_dir; recursive = true, force = true)
    end

    # Corner cases: non-numeric / empty external data abort with clean
    # [CONFIG] errors; mid-stream exhaustion pads with zeros and warns once
    mktempdir() do tmp
        txt_csv = joinpath(tmp, "text.csv")
        CSV.write(txt_csv, DataFrame(Amplitude = ["a", "b"]))
        @test_throws ArgumentError VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            txt_csv,
        )

        empty_csv = joinpath(tmp, "empty.csv")
        CSV.write(empty_csv, DataFrame(Amplitude = Float32[]))
        @test_throws ArgumentError VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            empty_csv,
        )

        short_csv = joinpath(tmp, "short.csv")
        CSV.write(short_csv, DataFrame(Amplitude = Float32[1, 2, 3, 4, 5, 6]))
        vi_s = VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            short_csv,
        )
        VirtualInstrument.next_segment!(vi_s)                     # samples 1–4: silent
        seg_pad = @test_logs (:warn,) match_mode=:any VirtualInstrument.next_segment!(vi_s)
        @test vec(seg_pad.data) == Float32[5.0, 6.0, 0.0, 0.0]         # 5–6 + zero padding

        # Several columns, ingested in the configured order; an absent column is a [CONFIG] error.
        wide_csv = joinpath(tmp, "wide.csv")
        CSV.write(
            wide_csv,
            DataFrame(
                A = Float32[1, 2, 3, 4, 5],
                E = Float32[10, 20, 30, 40, 50],
                T = Float32[-1, -2, -3, -4, -5],
            ),
        )
        vi_w = VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            wide_csv;
            columns = ["T", "A"],
        )
        @test vi_w.columns == ["T", "A"] && size(vi_w.source.samples) == (5, 2)
        seg_w = VirtualInstrument.next_segment!(vi_w)
        @test seg_w.columns == ["T", "A"] && seg_w.data == Float32[-1 1; -2 2; -3 3; -4 4]
        seg_w2 = @test_logs (:warn,) match_mode = :any VirtualInstrument.next_segment!(vi_w)
        @test seg_w2.data == Float32[-5 5; 0 0; 0 0; 0 0]
        @test_throws ArgumentError VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            wide_csv;
            columns = ["A", "Q"],
        )
        @test_throws ArgumentError VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "synthetic",
            "";
            columns = ["A"],
        )
        # Without a list the Amplitude column, or else the first column, is ingested under the name Amplitude.
        vi_first = VirtualInstrument.InstrumentState(
            DateTime(2030, 1, 1),
            2.0,
            2.0,
            "external",
            wide_csv,
        )
        @test vi_first.columns == ["Amplitude"] &&
              vec(vi_first.source.samples) == Float32[1, 2, 3, 4, 5]
        @test VirtualInstrument.resumed(vi_w, DateTime(2030, 1, 1) + Second(3)).columns ==
              ["T", "A"]
    end

    mktempdir() do tmp
        csv_path = joinpath(tmp, "ext.csv")
        df = DataFrame(Amplitude = Float32[0.1, 0.2, 0.3, 0.4, 0.5])
        CSV.write(csv_path, df)

        start_t = DateTime(2030, 1, 1)
        vi = VirtualInstrument.InstrumentState(start_t, 2.0, 2.0, "external", csv_path)

        seg1 = VirtualInstrument.next_segment!(vi)
        # Needs 4 samples (2.0 * 2.0). 0.1, 0.2, 0.3, 0.4
        @test length(seg1.data) == 4
        @test vec(seg1.data) == Float32[0.1, 0.2, 0.3, 0.4]

        seg2 = VirtualInstrument.next_segment!(vi)
        # Needs 4 samples. 0.5, then 0.0, 0.0, 0.0
        @test length(seg2.data) == 4
        @test vec(seg2.data) == Float32[0.5, 0.0, 0.0, 0.0]
    end

    # The header of the series is compared as the validation compares it:
    # padding, a no-break space and surrounding quotes do not count. The rows
    # hold a time and an amplitude, so that a reader that missed the column
    # `Amplitude` and fell back on the first one would return the times.
    mktempdir() do tmp
        rows = join(("$(k),$(k + 5)" for k in 0:7), "\n") * "\n"
        for (i, header) in enumerate((
            "Time,Amplitude",
            "Time, Amplitude",
            "Time,Amplitude" * Char(0xa0),
            "Time,\"\"\"Amplitude\"\"\"",
            "\"Time\",\"Amplitude\"",
        ))
            path = joinpath(tmp, "header_$i.csv")
            write(path, header * "\n" * rows)
            for columns in (String[], ["Amplitude"])
                samples, names = VirtualInstrument.read_external_series(path, columns)
                @test names == ["Amplitude"]
                @test vec(samples) == Float32.(5:12)
            end
            cfg = valid_test_cfg()
            cfg["physics"]["data_source"] = "external"
            cfg["physics"]["external_data_path"] = path
            cfg["physics"]["external_data_columns"] = ["Amplitude"]
            cfg["physics"]["sample_rate"] = 1.0
            cfg["physics"]["segment_duration_sec"] = 2.0
            @test with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger()) isa
                  AbstractDict
        end
        # A row with more fields than the header is refused: a decimal comma
        # would enter the payload as its integer part.
        comma = joinpath(tmp, "comma.csv")
        write(comma, "Amplitude\n1,5\n2,5\n3,5\n")
        @test_logs min_level = Logging.Warn (@test_throws "[CONFIG] Failed to parse external data CSV" VirtualInstrument.read_external_series(
            comma,
        ))
        # A row with fewer fields than the header is refused as well.
        short = joinpath(tmp, "short.csv")
        write(short, "Time,Amplitude\n1\n2,3\n4,5\n")
        @test_logs min_level = Logging.Warn (@test_throws "[CONFIG] Failed to parse external data CSV" VirtualInstrument.read_external_series(
            short,
            ["Amplitude"],
        ))
        # A file in an encoding the parser cannot take (UTF-16 with a
        # byte-order mark) is reported as a fault of the file.
        utf16 = joinpath(tmp, "utf16.csv")
        open(utf16, "w") do io
            write(io, 0xff, 0xfe)
            for c in "Time,Amplitude\n" * rows
                write(io, htol(UInt16(c)))
            end
        end
        @test_throws "[CONFIG] Failed to parse external data CSV" VirtualInstrument.read_external_series(
            utf16,
        )
        # A header that names a column to be read more than once, padding and
        # quotes apart, is refused by the validation and by the reader:
        # `Amplitude` under the default list and when it is listed. Which of
        # the two columns is meant is not for the reader to choose.
        triples = join(("$(k),$(k + 5),$(k + 9)" for k in 0:7), "\n") * "\n"
        for (i, (header, repeated)) in enumerate((
            ("Amplitude ,Amplitude,Other", "Amplitude"),
            ("\"\"\"Amplitude\"\"\",Amplitude,Other", "Amplitude"),
            ("Amplitude,Amplitude,Other", "Amplitude"),
        ))
            path = joinpath(tmp, "twin_$i.csv")
            write(path, header * "\n" * triples)
            message = "names a column more than once, padding and quotes apart: $repeated"
            for columns in (String[], [repeated])
                @test_throws message VirtualInstrument.read_external_series(path, columns)
                cfg = valid_test_cfg()
                cfg["physics"]["data_source"] = "external"
                cfg["physics"]["external_data_path"] = path
                isempty(columns) || (cfg["physics"]["external_data_columns"] = columns)
                cfg["physics"]["sample_rate"] = 1.0
                cfg["physics"]["segment_duration_sec"] = 2.0
                @test_throws message with_logger(
                    () -> TelemetryCore.validate_config(cfg),
                    NullLogger(),
                )
            end
        end
        # Columns without a name are not repeated names: the parser numbers
        # them, and the series is read.
        unnamed = joinpath(tmp, "unnamed.csv")
        write(unnamed, "Amplitude,,\n" * triples)
        samples, names = VirtualInstrument.read_external_series(unnamed)
        @test names == [TelemetryCore.PAYLOAD_COLUMN_DEFAULT]
        @test vec(samples) == Float32.(0:7)
        # A column without a name is not asked for by name: an empty name in
        # the list is an absent column, also over two columns without one.
        @test_throws "[CONFIG] External data CSV at $unnamed lacks the column" VirtualInstrument.read_external_series(
            unnamed,
            [""],
        )
        # The header is the one the parser reads: empty lines before it are
        # passed over, the delimiter is detected, a line may end in a
        # carriage return alone, and a quoted name may hold a line break. A
        # repeated name is refused in each of these forms, by the validation
        # and by the reader.
        for (i, text) in enumerate((
            "\nAmplitude,Amplitude,Other\n" * triples,
            "\r\n\r\nAmplitude,Amplitude,Other\r\n" * replace(triples, "\n" => "\r\n"),
            replace("Amplitude,Amplitude,Other\n" * triples, "," => ";"),
            replace("Amplitude,Amplitude,Other\n" * triples, "," => "\t"),
            replace("Amplitude,Amplitude,Other\n" * triples, "\n" => "\r"),
            "\"Amplitude\n\",Amplitude,Other\n" * triples,
        ))
            path = joinpath(tmp, "form_$i.csv")
            write(path, text)
            message = "names a column more than once, padding and quotes apart: Amplitude"
            for columns in (String[], ["Amplitude"])
                @test_throws message VirtualInstrument.read_external_series(path, columns)
                cfg = valid_test_cfg()
                cfg["physics"]["data_source"] = "external"
                cfg["physics"]["external_data_path"] = path
                isempty(columns) || (cfg["physics"]["external_data_columns"] = columns)
                cfg["physics"]["sample_rate"] = 1.0
                cfg["physics"]["segment_duration_sec"] = 2.0
                @test_throws message with_logger(
                    () -> TelemetryCore.validate_config(cfg),
                    NullLogger(),
                )
            end
        end
        # The same forms without a repeated name are read, and the validation
        # finds the column named in the list. The last header holds a comma
        # inside a quoted name: two columns, not three.
        for (i, text) in enumerate((
            "\nTime,Amplitude\n" * rows,
            replace("Time,Amplitude\n" * rows, "," => ";"),
            replace("Time,Amplitude\n" * rows, "," => "\t"),
            replace("Time,Amplitude\n" * rows, "\n" => "\r"),
            "\"Amplitude, raw\",Amplitude\n" * rows,
        ))
            path = joinpath(tmp, "read_$i.csv")
            write(path, text)
            for columns in (String[], ["Amplitude"])
                samples, names = VirtualInstrument.read_external_series(path, columns)
                @test names == ["Amplitude"]
                @test vec(samples) == Float32.(5:12)
            end
            cfg = valid_test_cfg()
            cfg["physics"]["data_source"] = "external"
            cfg["physics"]["external_data_path"] = path
            cfg["physics"]["external_data_columns"] = ["Amplitude"]
            cfg["physics"]["sample_rate"] = 1.0
            cfg["physics"]["segment_duration_sec"] = 2.0
            @test with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger()) isa
                  AbstractDict
        end
        samples, names = VirtualInstrument.read_external_series(
            joinpath(tmp, "read_5.csv"),
            ["Amplitude, raw"],
        )
        @test names == ["Amplitude, raw"]
        @test vec(samples) == Float32.(0:7)
        # A column is taken at the place of its name in the header row. The
        # parser names a column without a name by its place (`Column2` for
        # the second) and numbers a name it then finds repeated, so the names
        # of its table are not those of the header. A name is refused only
        # where it is to be read and the header holds it more than once: a
        # repeated name among the other columns leaves the series readable.
        # Each case is a list of columns and the first column it reads, as
        # the range of its eight values (rows k, k + 5, k + 9), or `nothing`
        # for a refusal.
        for (i, (header, cases)) in enumerate((
            ("Time,,Column2", ((["Column2"], 9:16), (String[], 0:7), (["Time"], 0:7))),
            (",Column1,Other", ((["Column1"], 5:12), (String[], 0:7), (["Other"], 9:16))),
            (
                "\"\"\"Column2\"\"\",,Other",
                ((["Column2"], 0:7), (String[], 0:7), (["Other"], 9:16)),
            ),
            (
                "Time,Time,Amplitude",
                ((String[], 9:16), (["Amplitude"], 9:16), (["Time"], nothing)),
            ),
            (
                "Flag,Amplitude,Flag",
                ((String[], 5:12), (["Amplitude"], 5:12), (["Flag"], nothing)),
            ),
            ("N,N,\"\"\"N_1\"\"\"", ((String[], 0:7), (["N_1"], 9:16), (["N"], nothing))),
            ("Amplitude,Amplitude,Other", ((["Other"], 9:16),)),
        ))
            path = joinpath(tmp, "place_$i.csv")
            write(path, header * "\n" * triples)
            for (columns, expected) in cases
                cfg = valid_test_cfg()
                cfg["physics"]["data_source"] = "external"
                cfg["physics"]["external_data_path"] = path
                isempty(columns) || (cfg["physics"]["external_data_columns"] = columns)
                cfg["physics"]["sample_rate"] = 1.0
                cfg["physics"]["segment_duration_sec"] = 2.0
                validated() =
                    with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger())
                if expected === nothing
                    message = "names a column more than once, padding and quotes apart: $(only(columns))"
                    @test_throws message VirtualInstrument.read_external_series(
                        path,
                        columns,
                    )
                    @test_throws message validated()
                else
                    samples, names = VirtualInstrument.read_external_series(path, columns)
                    @test vec(samples) == Float32.(expected)
                    @test names == (isempty(columns) ? ["Amplitude"] : columns)
                    @test validated() isa AbstractDict
                end
            end
        end
        # Malformed quoting in the header row (a quote left open, text after
        # a closing quote) is a fault of the file for the validation and for
        # the reader.
        for (i, header) in enumerate(("\"Time,Amplitude", "Time,\"Ampli\"tude"))
            path = joinpath(tmp, "quoting_$i.csv")
            write(path, header * "\n" * rows)
            @test_throws "[CONFIG] Failed to parse external data CSV" VirtualInstrument.read_external_series(
                path,
            )
            cfg = valid_test_cfg()
            cfg["physics"]["data_source"] = "external"
            cfg["physics"]["external_data_path"] = path
            cfg["physics"]["sample_rate"] = 1.0
            cfg["physics"]["segment_duration_sec"] = 2.0
            @test_throws "[CONFIG] physics.external_data_path cannot be read" with_logger(
                () -> TelemetryCore.validate_config(cfg),
                NullLogger(),
            )
        end
        # Names of padding or quotes alone are no names: the header holds
        # three of them without a repeated name, and the series is read by
        # the names it has.
        blank = joinpath(tmp, "blank_names.csv")
        write(
            blank,
            "Time," *
            Char(0xa0) *
            ",\"\"\"\"\"\"," *
            Char(0xa0)^2 *
            ",Amplitude\n" *
            join(("$(k),1,2,3,$(k + 5)" for k in 0:7), "\n") *
            "\n",
        )
        @test TelemetryCore.csv_header(blank) == ["Time", "", "", "", "Amplitude"]
        for columns in (String[], ["Amplitude"])
            samples, names = VirtualInstrument.read_external_series(blank, columns)
            @test names == ["Amplitude"]
            @test vec(samples) == Float32.(5:12)
        end
        samples, names =
            VirtualInstrument.read_external_series(blank, ["Time", "Amplitude"])
        @test names == ["Time", "Amplitude"]
        @test samples == Float32[k + 5j for k in 0:7, j in 0:1]
        @test_throws "[CONFIG] External data CSV at $blank lacks the column Other" VirtualInstrument.read_external_series(
            blank,
            ["Other"],
        )
        cfg = valid_test_cfg()
        cfg["physics"]["data_source"] = "external"
        cfg["physics"]["external_data_path"] = blank
        cfg["physics"]["external_data_columns"] = ["Time", "Amplitude"]
        cfg["physics"]["sample_rate"] = 1.0
        cfg["physics"]["segment_duration_sec"] = 2.0
        @test with_logger(() -> TelemetryCore.validate_config(cfg), NullLogger()) isa
              AbstractDict
    end
end

@testset "VirtualInstrument payload grid" begin
    # Ramp payload (row r holds r) at 2 Hz in 2 s segments: n = 4 samples,
    # segment k opens at origin + 2(k − 1) s and starts at row 4(k − 1) + 1.
    origin = DateTime(2035, 3, 7)
    mktempdir() do tmp
        ramp = joinpath(tmp, "ramp.csv")
        CSV.write(ramp, DataFrame(Amplitude = Float32.(1:100)))
        first_start = VirtualInstrument.InstrumentState(origin, 2.0, 2.0, "external", ramp)
        @test first_start.last_t == origin
        # A restart at +7 s resumes on the grid at +8 s: segment 5, rows 17–20,
        # from the series already read.
        vi = VirtualInstrument.resumed(first_start, origin + Second(7))
        @test vi.origin == origin && vi.last_t == origin + Second(8)
        @test vi.source === first_start.source
        seg = VirtualInstrument.next_segment!(vi)
        @test seg.id == 5 && seg.timestamp == origin + Second(8)
        @test vec(seg.data) == Float32.(17:20)
        # A generation gap ending at +15 s resumes at +16 s: segment 9, rows 33–36.
        @test VirtualInstrument.advance_to!(vi, origin + Second(15)) == origin + Second(16)
        @test VirtualInstrument.advance_to!(vi, origin + Second(3)) == origin + Second(16)
        seg = VirtualInstrument.next_segment!(vi)
        @test seg.id == 9 && vec(seg.data) == Float32.(33:36)
        # Row and identifier follow from the epoch alone.
        for k in 1:30
            epoch = origin + Second(2 * (k - 1))
            @test VirtualInstrument.segment_id(vi, epoch) == k
            @test VirtualInstrument.payload_row(vi, k) ==
                  round(Int, (epoch - origin).value / 1000 * 2.0) + 1
        end
        @test_throws ArgumentError VirtualInstrument.segment_id(vi, origin + Second(3))
        @test_throws ArgumentError VirtualInstrument.segment_id(vi, origin - Second(2))
        # Rows past the end read as zeros, with one warning.
        @test VirtualInstrument.advance_to!(vi, origin + Second(49)) == origin + Second(50)
        seg = @test_logs (:warn,) match_mode = :any VirtualInstrument.next_segment!(vi)
        @test seg.id == 26 && length(seg.data) == 4 && all(iszero, seg.data)
        # A replacement never resumes behind its predecessor's content clock.
        @test VirtualInstrument.resumed(vi, origin + Second(10)).last_t == vi.last_t
    end
    # A non-integer sample count per segment (1.5, rounded to 2) still reads
    # consecutive, disjoint rows.
    coarse = VirtualInstrument.InstrumentState(origin, 0.3, 5.0, "synthetic", "")
    @test [VirtualInstrument.payload_row(coarse, k) for k in 1:4] == [1, 3, 5, 7]
end

@testset "External series: range, listed names, encoding" begin
    mktempdir() do dir
        # The error of a read, or `nothing`.
        refusal(path, columns = String[]) =
            try
                with_logger(
                    () -> VirtualInstrument.read_external_series(path, columns),
                    NullLogger(),
                )
                nothing
            catch e
                e
            end
        column(path) = vec(first(VirtualInstrument.read_external_series(path)))
        function written(name, text)
            path = joinpath(dir, name)
            write(path, text)
            return path
        end
        function refused_with(path, prefix, columns = String[])
            err = refusal(path, columns)
            @test err isa ArgumentError
            @test startswith(err.msg, prefix)
            return err
        end

        # A finite value that Float32 does not hold is refused, with its row.
        path = written("beyond_1.csv", "Amplitude\n1.0\n1e39\n")
        err = refused_with(
            path,
            "[CONFIG] External data column Amplitude in $path holds a value beyond the range of Float32 at data row 2 (1.0e39)",
        )
        @test endswith(
            err.msg,
            "the largest Float32 is 3.4028235$(Char(0x00b7))10$(Char(0x00b3))$(Char(0x2078)).",
        )
        path = written("beyond_2.csv", "Amplitude\n-1e39\n1.0\n")
        refused_with(
            path,
            "[CONFIG] External data column Amplitude in $path holds a value beyond the range of Float32 at data row 1 (-1.0e39)",
        )
        path = written("beyond_3.csv", "A,B\n1,2\n3,3.5e38\n")
        refused_with(
            path,
            "[CONFIG] External data column B in $path holds a value beyond the range of Float32 at data row 2 (3.5e38)",
            ["A", "B"],
        )
        # Of two values beyond the range the first is named.
        path = written("beyond_twice.csv", "Amplitude\n1.0\n2e39\n3.0\n-4e39\n")
        refused_with(
            path,
            "[CONFIG] External data column Amplitude in $path holds a value beyond the range of Float32 at data row 2 (2.0e39)",
        )
        # Integers of 20 to 38 digits, which the parser reads as 128-bit
        # integers, lie within the range of Float32: 2^100 and -(2^126).
        path = written(
            "wide_integers.csv",
            "Amplitude\n1267650600228229401496703205376\n-85070591730234615865843651857942052864\n7\n",
        )
        @test column(path) == Float32[2.0f0^100, -(2.0f0^126), 7.0f0]
        path = written("beyond_4.csv", "Amplitude\n1\n" * "1" * "0"^40 * "\n")
        refused_with(
            path,
            "[CONFIG] External data column Amplitude in $path holds a value beyond the range of Float32 at data row 2 (",
        )
        # Without a column Amplitude the first column is read, and the message
        # names it as the header does; an unnamed column is not named.
        path = written("beyond_5.csv", "Flux\n1.0\n1e39\n")
        refused_with(
            path,
            "[CONFIG] External data column Flux in $path holds a value beyond the range of Float32 at data row 2 (1.0e39)",
        )
        path = written("beyond_6.csv", ",B\n1e39,2\n")
        refused_with(
            path,
            "[CONFIG] External data column in $path holds a value beyond the range of Float32 at data row 1 (1.0e39)",
        )
        # Just beyond the largest Float32.
        path = written("beyond_7.csv", "Amplitude\n1.0\n3.4028236e38\n")
        refused_with(
            path,
            "[CONFIG] External data column Amplitude in $path holds a value beyond the range of Float32 at data row 2 (3.4028236e38)",
        )

        # Values that are read.
        path = written("read_1.csv", "Amplitude\n3.4e38\n-3.4e38\n")
        @test column(path) == Float32[3.4e38, -3.4e38]
        # The ends of the range: the largest Float32 is kept.
        path = written("read_1b.csv", "Amplitude\n3.4028235e38\n-3.4028235e38\n")
        @test column(path) == Float32[floatmax(Float32), -floatmax(Float32)]
        # A subnormal is kept; half the least Float32 and less rounds to zero.
        path = written("read_1c.csv", "Amplitude\n1e-40\n7.1e-46\n7.0e-46\n")
        @test column(path) == Float32[Float32(1e-40), nextfloat(0.0f0), 0.0f0]
        # A value below half the least Float32 rounds to zero.
        path = written("read_2.csv", "Amplitude\n1.0\n1e-50\n")
        @test column(path) == Float32[1.0, 0.0]
        # 2^24 + 1 rounds to 2^24.
        path = written("read_3.csv", "Amplitude\n1\n16777217\n")
        @test column(path) == Float32[1.0, 1.6777216f7]
        # Non-finite values written out are passed on.
        path = written("read_4.csv", "Amplitude\n1.0\nNaN\nInf\n-Inf\n")
        samples = column(path)
        @test length(samples) == 4
        @test samples[1] == 1.0f0
        @test isnan(samples[2])
        @test samples[3] == Inf32
        @test samples[4] == -Inf32
        # The parser reads a literal beyond Float64 as infinite.
        path = written("read_5.csv", "Amplitude\n1.0\n1e400\n")
        @test column(path)[2] == Inf32
        # A column of true and false gives ones and zeros.
        path = written("read_6.csv", "Time,Amplitude\n0,true\n1,false\n2,true\n")
        @test column(path) == Float32[1.0, 0.0, 1.0]
        # A NUL in a cell of text that is not read is no sign of another encoding.
        path = written("note.csv", "Time,Note,Amplitude\n0,\0,1.0\n1,a,2.0\n")
        @test column(path) == Float32[1.0, 2.0]
        # A gzipped series is read after decompression.
        path = joinpath(dir, "packed.csv.gz")
        write(
            path,
            hex2bytes(
                "1f8b08000000000002ff0bc9cc4dd571cc2dc8c92c294d49e532d031e432d431e202007b450da517000000",
            ),
        )
        @test column(path) == Float32[1.0, 2.0]

        # A name listed twice.
        path = written("listed.csv", "A,B\n1,2\n3,4\n")
        @test_throws "[CONFIG] The columns to read from the external data CSV at $path must be unique" VirtualInstrument.read_external_series(
            path,
            ["A", "A"],
        )
        samples, names = VirtualInstrument.read_external_series(path, ["B", "A"])
        @test samples == Float32[2 1; 4 3]
        @test names == ["B", "A"]

        # A series in UTF-16.
        text = "Time,Amplitude\n0,5\n1,6\n"
        path = written(
            "utf16.csv",
            vcat(UInt8[0xff, 0xfe], reinterpret(UInt8, htol.(transcode(UInt16, text)))),
        )
        err = refused_with(path, "[CONFIG] Failed to parse external data CSV at $path")
        @test occursin("not UTF-8 text", err.msg)
        # A name listed twice is refused before the file is read.
        @test_throws "must be unique" VirtualInstrument.read_external_series(
            path,
            ["A", "A"],
        )
    end
end

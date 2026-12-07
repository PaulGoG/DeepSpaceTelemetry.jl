# Figures: the standard layout helpers, the figure-product registry, the publication export, tick spacing.

@testset "Full-day session is always visible" begin
    model = TelemetryCore.VisibilityModel(Time(0), Second(24 * 3600), "flat")
    @test all(TelemetryCore.is_visible(model, DateTime(2035, 1, 1, h)) for h in 0:23)
    @test TelemetryCore.get_bandwidth_factor(model, DateTime(2035, 1, 1, 12)) == 1.0
    partial = TelemetryCore.VisibilityModel(Time(20), Second(8 * 3600), "flat")
    @test TelemetryCore.is_visible(partial, DateTime(2035, 1, 1, 2))
    @test !TelemetryCore.is_visible(partial, DateTime(2035, 1, 1, 12))
end

@testset "Figure-product registry and [post_processing] accessor" begin
    flags = map(product -> product.flag, TelemetryCore.FIGURE_PRODUCTS)
    @test allunique(flags)
    # Every registered product is a known key and has a renderer.
    for product in TelemetryCore.FIGURE_PRODUCTS
        @test String(product.flag) in TelemetryCore.KNOWN_CONFIG_KEYS["post_processing"]
        @test hasmethod(
            TelemetryCore.render_figure_product,
            Tuple{Val{product.flag},String,NamedTuple,NamedTuple},
        )
    end

    pp = TelemetryCore.post_processing_settings(valid_test_cfg())
    @test keys(pp.figures) == flags
    @test all(
        getproperty(pp.figures, product.flag) == product.default for
        product in TelemetryCore.FIGURE_PRODUCTS
    )

    # The flag contract holds for every product; the estimator counts one
    # figure (two files: PNG and PDF twin) per enabled product.
    all_on = valid_test_cfg()
    all_on["post_processing"] = Dict{String,Any}(String(flag) => true for flag in flags)
    n_on = TelemetryCore.estimate_artifacts(all_on).file_count
    for flag in flags
        bad = valid_test_cfg()
        bad["post_processing"] = Dict{String,Any}(String(flag) => "yes")
        @test_throws ArgumentError TelemetryCore.post_processing_settings(bad)
        @test_throws ArgumentError TelemetryCore.validate_config(bad)
        off = deepcopy(all_on)
        off["post_processing"][String(flag)] = false
        @test !getproperty(TelemetryCore.post_processing_settings(off).figures, flag)
        @test TelemetryCore.estimate_artifacts(off).file_count == n_on - 2
    end

    # Bounds of the numeric keys.
    for key in ("alert_lookback_hours", "delivery_requirement_hours")
        bad = valid_test_cfg()
        bad["post_processing"] = Dict{String,Any}(key => 0.0)
        @test_throws ArgumentError TelemetryCore.post_processing_settings(bad)
    end

    # A raster without its mask timeline is announced at validation.
    cfg = valid_test_cfg()
    cfg["post_processing"] = Dict{String,Any}("generate_mask_timeline" => false)
    @test_logs (:warn, r"state_raster") match_mode = :any TelemetryCore.validate_config(cfg)
    cfg["post_processing"]["state_raster"] = false
    logs, _ = Test.collect_test_logs(; min_level = Logging.Warn) do
        TelemetryCore.validate_config(cfg)
    end
    @test !any(occursin("state_raster", string(record.message)) for record in logs)

    # The plan carries every section parsed once.
    plan = Supervisor.mission_plan(valid_test_cfg(); run_id = "PLAN_SETTINGS")
    @test plan.post_processing == TelemetryCore.post_processing_settings(plan.cfg)
    @test plan.publication == TelemetryCore.publication_settings(plan.cfg)
    @test plan.ground == TelemetryCore.ground_settings(plan.cfg)
    @test plan.dashboard == TelemetryCore.dashboard_settings(plan.cfg)
    @test plan.contacts isa TelemetryCore.ContactsSettings
end

@testset "Standard layout helpers" begin
    full = PlotTheme.PlotStyle()
    @test full.scale == 1.0 && full.width == PlotTheme.FIGURE_WIDTH
    @test full.fontsize == PlotTheme.FONTSIZE && full.linewidth == PlotTheme.LINEWIDTH_DATA
    # A narrower figure is a miniature of the standard layout: every length
    # of the style carries the same factor.
    narrow = PlotTheme.style_for_width(100.0)
    @test narrow.scale ≈ 100.0 / 25.4 * 96 / PlotTheme.FIGURE_WIDTH
    for field in (
        :panel_height,
        :strip_height,
        :fontsize,
        :fontsize_tick,
        :fontsize_annotation,
        :linewidth,
        :linewidth_guide,
        :linewidth_edge,
        :markersize,
    )
        @test getfield(narrow, field) ≈ narrow.scale * getfield(full, field)
    end
    @test narrow.width == round(Int, narrow.scale * full.width)
    @test PlotTheme.scaled(narrow, 70) ≈ 70 * narrow.scale
    @test_throws ArgumentError PlotTheme.PlotStyle(0.0)

    # The legend comes in families and lists only what the figure draws.
    groups = MissionFigures.figure_legend_entries(;
        degraded = true,
        blackout = true,
        ramp = true,
        outage = false,
        scheduled_gap = true,
        recorder = false,
        low_latency = true,
        marker = true,
        lost = :strip,
    )
    @test [first(group) for group in groups] == ["Link", "Received", "Events"]
    @test all(length(group[2]) == length(group[3]) for group in groups)
    @test groups[1][3] == ["Nominal capacity", "Effective capacity", "Onboard buffer"]
    @test groups[2][3] == ["Total (live + archive)", "Archive (LIFO)", "Lost"]
    @test groups[3][3] == [
        "Blackout",
        "Recovery ramp",
        "Generation gap",
        "Low-latency period",
        "Event marker",
    ]
    quiet = MissionFigures.figure_legend_entries(;
        degraded = false,
        blackout = false,
        ramp = false,
        lost = :none,
    )
    @test quiet[1][3] == ["Link capacity", "Onboard buffer"] && isempty(quiet[3][3])
    # The recorder-full window and the guide of the recorder capacity have
    # their own gates, and the end of the run is the last entry of the events.
    with_window = MissionFigures.figure_legend_entries(;
        degraded = false,
        blackout = false,
        ramp = false,
        lost = :none,
        recorder = true,
    )
    @test with_window[1][3] == ["Link capacity", "Onboard buffer"]
    @test with_window[3][3] == ["Recorder full"]
    with_guide = MissionFigures.figure_legend_entries(;
        degraded = false,
        blackout = false,
        ramp = false,
        lost = :none,
        recorder = true,
        recorder_capacity = true,
        marker = true,
        run_end = true,
    )
    @test with_guide[1][3] == ["Link capacity", "Onboard buffer", "Recorder capacity"]
    @test with_guide[3][3] == ["Recorder full", "Event marker", "End of run"]
    @test all(length(group[2]) == length(group[3]) for group in with_guide)

    # The legend takes the row count at which Makie measures it inside the
    # figure width, the figure the height its fixed panels require, and both
    # follow the scale of the style.
    Makie = PlotTheme.CairoMakie
    measured = map((full, narrow)) do style
        Makie.with_theme(PlotTheme.telemetry_theme(style)) do
            fig = Makie.Figure(size = (style.width, style.width))
            Makie.Axis(fig[1, 1])
            Makie.Axis(fig[2, 1])
            legend = PlotTheme.figure_legend!(fig, style, groups)
            PlotTheme.size_to_panels!(fig, 1 => style.panel_height, 2 => style.strip_height)
            (
                rows = legend.nbanks[],
                legend_width = legend.layoutobservables.autosize[][1],
                size = size(fig.scene),
            )
        end
    end
    @test measured[1].rows == measured[2].rows
    @test measured[1].legend_width <= full.width && measured[2].legend_width <= narrow.width
    @test measured[1].size[1] == full.width && measured[2].size[1] == narrow.width
    @test measured[1].size[2] > full.panel_height + full.strip_height
    @test measured[2].size[2] ≈ narrow.scale * measured[1].size[2] rtol = 0.02

    # The anchor takes a free end, else the widest interval between the
    # rules that holds the block; positions outside the axis do not count.
    @test PlotTheme.annotation_anchor(Float64[], 0.0, 10.0, 0.2) == (0.985, :right)
    @test PlotTheme.annotation_anchor([0.1], 0.0, 10.0, 0.2) == (0.985, :right)
    @test PlotTheme.annotation_anchor([9.5], 0.0, 10.0, 0.2) == (0.015, :left)
    @test PlotTheme.annotation_anchor([0.5, 9.5], 0.0, 10.0, 0.2) == (0.5, :center)
    crowded = PlotTheme.annotation_anchor([0.5, 4.0, 5.0, 9.5], 0.0, 10.0, 0.2)
    @test crowded[1] ≈ 0.725 atol = 1e-12
    @test crowded[2] === :center
    @test PlotTheme.annotation_anchor(collect(0.5:1.0:9.5), 0.0, 10.0, 0.2) ==
          (0.985, :right)
    @test PlotTheme.annotation_anchor([-5.0, 20.0], 0.0, 10.0, 0.2) == (0.985, :right)
    @test PlotTheme.annotation_anchor([1.0], 0.0, 0.0, 0.2) == (0.985, :right)
    # The block needs its width and two insets of 0.015: 0.23 of the axis for a
    # width of 0.2.
    @test PlotTheme.annotation_anchor([7.8], 0.0, 10.0, 0.2) == (0.015, :left)
    @test PlotTheme.annotation_anchor([7.6], 0.0, 10.0, 0.2) == (0.985, :right)
    @test PlotTheme.annotation_anchor([-5.0, 9.5], 0.0, 10.0, 0.2) == (0.015, :left)
    @test PlotTheme.annotation_anchor([30.0], 0.0, 10.0, 0.2) == (0.985, :right)
    # With the left 40 % of the axis held by another block, the block keeps
    # the right end while it is free; a rule at 95 % sends it to the middle
    # of the interval from 40 % to that rule, whatever stands under the
    # other block; the widest interval counts, and the right end is kept
    # where none holds the 0.23 the block needs.
    @test PlotTheme.annotation_anchor(Float64[], 0.0, 10.0, 0.2; reserved_left = 0.4) ==
          (0.985, :right)
    @test PlotTheme.annotation_anchor([2.0], 0.0, 10.0, 0.2; reserved_left = 0.4) ==
          (0.985, :right)
    for rules in ([9.5], [1.0, 9.5])
        position, side =
            PlotTheme.annotation_anchor(rules, 0.0, 10.0, 0.2; reserved_left = 0.4)
        @test side === :center && position ≈ 0.675
    end
    position, side =
        PlotTheme.annotation_anchor([6.0, 9.5], 0.0, 10.0, 0.2; reserved_left = 0.4)
    @test side === :center && position ≈ 0.775
    @test PlotTheme.annotation_anchor(
        [6.0, 8.0, 9.5],
        0.0,
        10.0,
        0.2;
        reserved_left = 0.4,
    ) == (0.985, :right)
    # A slot is the anchor wherever a place holds the block, and `nothing`
    # where the anchor falls back to the right end. A reserved width that
    # reaches into the 0.23 the block needs at the right end leaves no place.
    @test PlotTheme.annotation_slot(Float64[], 0.0, 10.0, 0.2) == (0.985, :right)
    @test PlotTheme.annotation_slot([9.5], 0.0, 10.0, 0.2) == (0.015, :left)
    @test PlotTheme.annotation_slot([0.5, 9.5], 0.0, 10.0, 0.2) == (0.5, :center)
    @test PlotTheme.annotation_slot(collect(0.5:1.0:9.5), 0.0, 10.0, 0.2) === nothing
    @test PlotTheme.annotation_slot(
        [6.0, 8.0, 9.5],
        0.0,
        10.0,
        0.2;
        reserved_left = 0.4,
    ) === nothing
    @test PlotTheme.annotation_slot([1.0], 0.0, 0.0, 0.2) == (0.985, :right)
    @test PlotTheme.annotation_slot(Float64[], 0.0, 10.0, 0.2; reserved_left = 0.76) ==
          (0.985, :right)
    @test PlotTheme.annotation_slot(Float64[], 0.0, 10.0, 0.2; reserved_left = 0.78) ===
          nothing
    @test PlotTheme.annotation_anchor(Float64[], 0.0, 10.0, 0.2; reserved_left = 0.78) ==
          (0.985, :right)
    # The rightmost place: an inset inside the right end while it is free,
    # else an inset left of the last rule whose interval to the position
    # before it holds the 0.23; the reserved width is the first position, and
    # what stands under it does not count.
    @test PlotTheme.rightmost_slot(Float64[], 0.0, 10.0, 0.2) ≈ 0.985
    @test PlotTheme.rightmost_slot([2.0], 0.0, 10.0, 0.2) ≈ 0.985
    @test PlotTheme.rightmost_slot([9.5], 0.0, 10.0, 0.2) ≈ 0.935
    @test PlotTheme.rightmost_slot([9.5], 0.0, 10.0, 0.2; reserved_left = 0.4) ≈ 0.935
    @test PlotTheme.rightmost_slot([2.0, 9.5], 0.0, 10.0, 0.2; reserved_left = 0.4) ≈ 0.935
    @test PlotTheme.rightmost_slot([6.0, 9.5], 0.0, 10.0, 0.2; reserved_left = 0.4) ≈ 0.935
    @test PlotTheme.rightmost_slot([6.0, 8.0, 9.5], 0.0, 10.0, 0.2; reserved_left = 0.3) ≈
          0.585
    @test PlotTheme.rightmost_slot([6.0, 8.0, 9.5], 0.0, 10.0, 0.2; reserved_left = 0.4) ===
          nothing
    @test PlotTheme.rightmost_slot(Float64[], 0.0, 10.0, 0.2; reserved_left = 0.8) ===
          nothing
    @test PlotTheme.rightmost_slot([-5.0, 20.0], 0.0, 10.0, 0.2) ≈ 0.985
    @test PlotTheme.rightmost_slot([1.0], 0.0, 0.0, 0.2) ≈ 0.985
    # A rule under the reserved width opens no interval: counted, the rule at
    # 30 % would give the block the interval up to the rule at 55 %, over the
    # other block that ends at 40 %.
    @test PlotTheme.rightmost_slot(
        [3.0, 5.5, 7.0, 8.5],
        0.0,
        10.0,
        0.2;
        reserved_left = 0.4,
    ) === nothing
    # Widths are measured in the face of the theme, not counted. The
    # reference widths were read from rendered figures at the annotation
    # size of the standard layout, 21 units: against half an em a character
    # the note in capitals is 8 % wider, the texts in lower case 8 to 20 %
    # narrower.
    PlotTheme.figure_scope() do
        size = full.fontsize_annotation
        @test size == 21
        @test PlotTheme.text_width("", size) == 0.0
        for (text, width) in (
            ("2 lost this session", 160.31),
            ("Low-latency period, capacity 50 %", 317.58),
            ("Low-latency period (transient candidate A), capacity 50 %", 541.13),
            ("Low-latency period (MBHB MERGER WINDOW A), capacity 50 %", 636.45),
        )
            @test PlotTheme.text_width(text, size) ≈ width rtol = 0.01
            @test PlotTheme.text_width(text, narrow.fontsize_annotation) ≈
                  narrow.scale * width rtol = 0.01
        end
        # The width laid out is the width drawn: the box of the glyphs of a
        # text in an axis of a rendered figure.
        fig = Makie.Figure(size = (900, 300))
        ax = Makie.Axis(fig[1, 1])
        sample = "Low-latency period (MBHB MERGER WINDOW A), capacity 50 %"
        plot = Makie.text!(ax, 0.02, 0.5; text = sample, space = :relative, fontsize = size)
        Makie.colorbuffer(fig)
        box = Makie.boundingbox(plot, :pixel)
        drawn = maximum(box)[1] - minimum(box)[1]
        @test PlotTheme.text_width(sample, size) ≈ drawn atol = 0.01
        @test PlotTheme.annotation_share(ax, sample, size) ≈
              drawn / ax.scene.viewport[].widths[1] atol = 1e-5
    end
    # The lower panel of a stacked pair prunes the tick at its upper limit.
    pruned = PlotTheme.UpperPrunedTicks()
    @test PlotTheme.Makie.get_tickvalues(pruned, 0.0, 150.0) == [0.0, 50.0, 100.0]
    @test PlotTheme.Makie.get_tickvalues(pruned, 0.0, 30.0) == [0.0, 10.0, 20.0]
    @test PlotTheme.Makie.get_tickvalues(pruned, 0.0, 108.0) == [0.0, 50.0, 100.0]
    # Count-axis tick steps and recorder-span coalescing of the summary figure.
    @test MissionFigures.count_tick_step(4.0) == 2
    @test MissionFigures.count_tick_step(5.4) == 2
    @test MissionFigures.count_tick_step(31.05) == 20
    @test MissionFigures.count_tick_step(108.0) == 50
    @test MissionFigures.count_tick_step(1350.0) == 500
    spans = [(5.0, 6.0), (0.0, 1.0), (1.2, 2.0)]
    @test MissionFigures.coalesce_spans(spans, 0.5) == [(0.0, 2.0), (5.0, 6.0)]
    @test MissionFigures.coalesce_spans(spans, 0.1) == [(0.0, 1.0), (1.2, 2.0), (5.0, 6.0)]
    @test isempty(MissionFigures.coalesce_spans(NTuple{2,Float64}[], 1.0))
    # The fill of a cumulative count is bounded by the staircase itself.
    @test MissionFigures.step_vertices([0.0, 1.0, 3.0], [5.0, 6.0, 8.0]) ==
          ([0.0, 0.0, 1.0, 1.0, 3.0], [5.0, 6.0, 6.0, 8.0, 8.0])
    @test MissionFigures.step_vertices([2.0], [7.0]) == ([2.0], [7.0])
    @test MissionFigures.step_vertices(Float64[], Float64[]) == (Float64[], Float64[])
    @test_throws DimensionMismatch MissionFigures.step_vertices([0.0, 1.0], [1.0])
    # Capacity curves come from the models on a uniform grid: an 8 h pass
    # from 08:00 on an axis starting at 06:00, no disruption.
    pass = TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "flat")
    link = ChannelEffects.LinkModel(pass, ChannelEffects.DisruptionTimeline())
    curves =
        MissionFigures.capacity_curves(pass, link, DateTime(2035, 1, 1, 6), 0.0, 24.0, 25)
    @test curves.hours == collect(0.0:1.0:24.0)
    @test curves.nominal[2] == 0.0 &&
          curves.nominal[7] == 100.0 &&
          curves.nominal[13] == 0.0
    @test curves.effective == curves.nominal
    @test_throws ArgumentError MissionFigures.capacity_curves(
        pass,
        link,
        DateTime(2035, 1, 1, 6),
        0.0,
        24.0,
        1,
    )
    @test MissionFigures.SESSION_PIN_HEIGHT < 1 / 1.2 + 0.1 &&
          MissionFigures.SESSION_PIN_HEIGHT > 1 / 1.2

    # Count axes from 10⁴ on: one common power of ten, 1×10ⁿ written 10ⁿ.
    @test PlotTheme.power_of_ten_labels([0, 10_000, 20_000, 30_000]) ==
          ["0", "10⁴", "2×10⁴", "3×10⁴"]
    @test PlotTheme.power_of_ten_labels([0, 5_000, 10_000, 15_000]) ==
          ["0", "0.5×10⁴", "10⁴", "1.5×10⁴"]
    @test PlotTheme.power_of_ten_labels([0.0, 250_000.0, 500_000.0]) ==
          ["0", "2.5×10⁵", "5×10⁵"]
    @test PlotTheme.power_of_ten_labels([-20_000, 0, 20_000]) == ["−2×10⁴", "0", "2×10⁴"]
    @test PlotTheme.power_of_ten_labels(Float64[]) == String[]
    @test PlotTheme.power_of_ten_labels([0, 0]) == ["0", "0"]
    @test PlotTheme.count_tickformat(9_999.0) === PlotTheme.Makie.automatic
    @test PlotTheme.count_tickformat(10_000.0) === PlotTheme.power_of_ten_labels
    # Daily-mean capacity: an 8 h pass per mission day is a third of the day.
    daily_pass = TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "flat")
    daily_link = ChannelEffects.LinkModel(daily_pass, ChannelEffects.DisruptionTimeline())
    daily = MissionFigures.daily_mean_capacity(
        daily_pass,
        daily_link,
        DateTime(2035, 1, 1, 6),
        72.0,
    )
    @test daily.hours == [0.0, 24.0, 48.0, 72.0]
    @test length(daily.effective) == 4 && daily.effective[end] == daily.effective[end-1]
    @test all(v -> isapprox(v, 100 / 3; atol = 1.5), daily.effective)
    @test daily.nominal == daily.effective
    partial = MissionFigures.daily_mean_capacity(
        daily_pass,
        daily_link,
        DateTime(2035, 1, 1, 6),
        60.0,
    )
    @test partial.hours == [0.0, 24.0, 48.0, 60.0]
    @test isapprox(partial.effective[3], 200 / 3; atol = 3.0)
    @test_throws ArgumentError MissionFigures.daily_mean_capacity(
        daily_pass,
        daily_link,
        DateTime(2035, 1, 1, 6),
        0.0,
    )
    daily_legend = MissionFigures.figure_legend_entries(;
        degraded = false,
        blackout = false,
        ramp = false,
        lost = :none,
        daily_mean = true,
    )
    @test "Link capacity, daily mean" in daily_legend[1][3]

    # Session figures under a cap: evenly spaced, both ends included.
    @test MissionFigures.evenly_spaced(5, 0) == 1:5
    @test MissionFigures.evenly_spaced(5, 9) == 1:5
    @test MissionFigures.evenly_spaced(10, 1) == [1]
    @test MissionFigures.evenly_spaced(10, 4) == [1, 4, 7, 10]
    spread = MissionFigures.evenly_spaced(365, 12)
    @test length(spread) == 12 && first(spread) == 1 && last(spread) == 365
    @test issorted(spread) && allunique(spread)
    @test isempty(MissionFigures.evenly_spaced(0, 3))
    @test_throws ArgumentError MissionFigures.evenly_spaced(10, -1)
    @test MissionFigures.session_figure_selection(Dict{String,Any}()) ==
          (enabled = true, cap = 0)
    @test MissionFigures.session_figure_selection(
        Dict{String,Any}(
            "post_processing" =>
                Dict{String,Any}("session_figures" => false, "session_figures_max" => 7),
        ),
    ) == (enabled = false, cap = 7)
    # A saved figure is released, and a figure scope returns its value.
    mktempdir() do dir
        saved = PlotTheme.figure_scope() do
            fig = PlotTheme.Makie.Figure(size = (200, 150))
            PlotTheme.Makie.Axis(fig[1, 1])
            path = PlotTheme.save_figure(fig, dir, "released"; formats = ("png",))
            (path, isempty(fig.content))
        end
        @test isfile(saved[1]) && saved[2]
    end

    # The raster is skipped, not failed, when the run carries no timeline.
    @test MissionFigures.plot_state_raster(mktempdir()) === nothing
end

@testset "Session annotations and ticks" begin
    t(h, m, s = 0) = DateTime(2035, 1, 1, h, m, s)
    ticks(a, b) = MissionFigures.session_time_ticks(a, b)
    # Whole hours from the hour of the start while two of them lie in the
    # window; otherwise the coarsest of 30, 20, 15, 10, 5, 2, 1 min and of the
    # same seconds that puts three ticks into it.
    @test ticks(t(6, 0), t(14, 0)) == (collect(t(6, 0):Hour(1):t(14, 0)), "HH:MM")
    @test ticks(t(6, 5), t(8, 0)) == ([t(6, 0), t(7, 0), t(8, 0)], "HH:MM")
    @test ticks(t(6, 0), t(7, 0)) == ([t(6, 0), t(7, 0)], "HH:MM")
    @test ticks(t(6, 1), t(7, 59)) == ([t(6, 30), t(7, 0), t(7, 30)], "HH:MM")
    @test ticks(t(6, 20), t(7, 50)) == ([t(6, 30), t(7, 0), t(7, 30)], "HH:MM")
    @test ticks(t(6, 5), t(6, 55)) == ([t(6, 15), t(6, 30), t(6, 45)], "HH:MM")
    @test ticks(t(6, 5), t(6, 25)) ==
          ([t(6, 5), t(6, 10), t(6, 15), t(6, 20), t(6, 25)], "HH:MM")
    @test ticks(t(23, 50), t(23, 50) + Minute(30)) == (
        [t(23, 50), t(23, 50) + Minute(10), t(23, 50) + Minute(20), t(23, 50) + Minute(30)],
        "HH:MM",
    )
    @test ticks(t(6, 5, 10), t(6, 5, 50)) ==
          ([t(6, 5, 15), t(6, 5, 30), t(6, 5, 45)], "HH:MM:SS")
    @test ticks(t(6, 0), t(6, 0, 2)) == ([t(6, 0), t(6, 0, 1), t(6, 0, 2)], "HH:MM:SS")
    # A window that no step fills keeps the whole hours.
    @test ticks(t(6, 0) + Millisecond(500), t(6, 0) + Millisecond(1500)) ==
          ([t(6, 0)], "HH:MM")

    # The note of a low-latency period. `fits` here counts characters.
    period(label; capacity = 0.5) =
        TelemetryCore.ContactWindow(t(6, 5), t(6, 25), capacity, true, label)
    bare = "Low-latency period, capacity 50 %"
    note(window, limit) =
        MissionFigures.period_note(window; fits = text -> length(text) <= limit)
    @test MissionFigures.period_note(period("probe")) ==
          "Low-latency period (probe), capacity 50 %"
    @test MissionFigures.period_note(period("probe"; capacity = 0.25)) ==
          "Low-latency period (probe), capacity 25 %"
    @test MissionFigures.period_note(period("")) == bare
    @test MissionFigures.period_note(period(""); fits = Returns(false)) == bare
    @test MissionFigures.period_note(period("probe"); fits = Returns(false)) == bare
    # The whole note of this label has 57 characters; a note that keeps k
    # characters of the label has 37 + k with its ellipsis.
    candidate = period("transient candidate A")
    @test note(candidate, 57) == "Low-latency period (transient candidate A), capacity 50 %"
    @test note(candidate, 56) == "Low-latency period (transient candidate…), capacity 50 %"
    @test note(candidate, 47) == "Low-latency period (transient…), capacity 50 %"
    @test note(candidate, 45) == "Low-latency period (transien…), capacity 50 %"
    @test note(candidate, 38) == "Low-latency period (t…), capacity 50 %"
    @test note(candidate, 37) == bare
    # A label is cut between graphemes: three letters with a combining
    # accent are six characters, and a room of 40 holds one of them (39),
    # not one and the bare letter of the next (40).
    @test note(period("e\u0301e\u0301e\u0301"), 40) ==
          "Low-latency period (e\u0301…), capacity 50 %"
    # No note is left with an empty parenthesis: where the room holds the
    # ellipsis alone, after a label that begins with a space, the label goes.
    @test note(period(" x"), 38) == "Low-latency period ( x), capacity 50 %"
    @test note(period(" x"), 37) == bare

    # The texts of the lower session panel, with every character one
    # hundredth of the axis wide: the loss label 0.19, the note of "probe"
    # 0.41, the note without label 0.33; the inset is 0.015.
    share(text) = length(text) / 100
    digits(n) = join(k % 10 for k in 1:n)
    cut(label, k) = "Low-latency period ($(first(label, k))…), capacity 50 %"
    lost = "2 lost this session"
    pass = TelemetryCore.ContactWindow(t(6, 5), t(6, 25))
    place(rules, window, n_lost; width = share) =
        MissionFigures.session_annotations(rules, 0.0, 10.0, window, n_lost, width)
    # A regular pass: no note; the label as on any axis.
    @test place(Float64[], pass, 0) == (; note = "", label = nothing)
    @test place([9.0], pass, 2) ==
          (; note = "", label = (; text = lost, x = 0.015, align = :left))
    # A period whose note leaves the right end free.
    whole = "Low-latency period (probe), capacity 50 %"
    @test place(Float64[], period("probe"), 0) == (; note = whole, label = nothing)
    @test place(Float64[], period("probe"), 2) ==
          (; note = whole, label = (; text = lost, x = 0.985, align = :right))
    # A rule at 90 %: the middle between the note (to 0.425) and the rule.
    placed = place([9.0], period("probe"), 2)
    @test placed.note == whole
    @test placed.label.align === :center && placed.label.x ≈ 0.6625
    # Without label the note ends at 0.345.
    placed = place([9.0], period(""), 2)
    @test placed.note == bare
    @test placed.label.align === :center && placed.label.x ≈ 0.6225
    # A label of 45 characters: the whole note would end at 0.825, inside
    # the 0.22 the loss label needs at the right end, and gives way. The
    # loss label keeps the right end, and the note the 39 characters that
    # end an inset before it (at 0.775 of 0.78).
    placed = place(Float64[], period(digits(45)), 2)
    @test placed.label == (; text = lost, x = 0.985, align = :right)
    @test placed.note == cut(digits(45), 39)
    # With a rule at 85 % the loss label stands an inset left of the rule
    # and the note keeps 24 characters.
    placed = place([8.5], period(digits(45)), 2)
    @test placed.label.align === :right && placed.label.x ≈ 0.835
    @test placed.note == cut(digits(45), 24)
    # Rules at 58, 75 and 90 %: the only interval that holds the loss label
    # is the one from the note without its label to the first rule, and the
    # room left of the loss label holds no part of the label.
    placed = place([5.8, 7.5, 9.0], period(digits(45)), 2)
    @test placed.label.align === :right && placed.label.x ≈ 0.565
    @test placed.note == bare
    # No interval holds the loss label: it stands at the right end, across
    # the rule, and the note stays whole.
    @test place([4.0, 5.5, 7.0, 8.5], period("probe"), 2) ==
          (; note = whole, label = (; text = lost, x = 0.985, align = :right))
    # The same with one more rule at 10 %, under the note: it opens no
    # interval, and the loss label is not set on the note.
    @test place([1.0, 4.0, 5.5, 7.0, 8.5], period("probe"), 2) ==
          (; note = whole, label = (; text = lost, x = 0.985, align = :right))
    # Without losses the note is cut to the axis: with characters of 1/120
    # of the axis, 79 of the 90 of this label.
    placed = place(Float64[], period(digits(90)), 0; width = text -> length(text) / 120)
    @test placed.label === nothing
    @test placed.note == cut(digits(90), 79)
end

@testset "Publication figure export" begin
    base = valid_test_cfg()
    @test !TelemetryCore.publication_settings(base).enabled
    cfg = deepcopy(base)
    cfg["post_processing"] = Dict{String,Any}(
        "publication" => Dict{String,Any}(
            "enabled" => true,
            "format" => "svg",
            "column_width_mm" => 120.0,
        ),
    )
    settings = TelemetryCore.publication_settings(cfg)
    @test settings.enabled && settings.format == "svg" && settings.column_width_mm == 120.0
    @test TelemetryCore.validate_config(cfg) isa AbstractDict
    for (key, value) in (("format", "eps"), ("column_width_mm", 99.0), ("enabled", "yes"))
        bad = deepcopy(base)
        bad["post_processing"] =
            Dict{String,Any}("publication" => Dict{String,Any}(key => value))
        @test_throws ArgumentError TelemetryCore.publication_settings(bad)
    end

    # A synthetic run with a metrics profile and delivered batches: the
    # summary and the two metrology figures export at a 120 mm width
    # as SVG with the run-ID suffix and a provenance sidecar; the run's
    # metrology tables are left untouched.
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
                max_batches_per_hour = 20.0
                [physics]
                data_source = "synthetic"
                sample_rate = 4.0
                segment_duration_sec = 60.0
                batch_size = 3
                [provenance.platform]
                package_version = "0.9.0"
                git_commit = "abc123"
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
        TelemetryCore.log_rx_event(dir, t0 + Minute(5), "LIVE_batch_2", "ingested", 0)
        TelemetryCore.log_rx_event(dir, t0 + Minute(6), "ARCH_batch_1", "ingested", 0)
        write(
            joinpath(dir, "mission_profile.csv"),
            "SimTime,WallTime,Mission_Day,Hours_Elapsed,Bandwidth_Pct,Onboard_Buffer,Link_Buffer,Ground_Total,Ground_Live,Ground_Arch,Nominal_Bandwidth_Pct,Lost_Count,Retry_Count,Disruption_Active\n" *
            "2035-01-01T06:00:00,2026-01-01T00:00:00,0.0,0.0,50.0,2,0,0,0,0,50.0,0,0,false\n" *
            "2035-01-01T06:06:00,2026-01-01T00:00:06,0.0,0.1,60.0,0,0,2,1,1,60.0,0,0,false\n",
        )
        paths = with_logger(NullLogger()) do
            DeepSpaceTelemetry.Publication.export_publication_figures(
                dir;
                format = "svg",
                column_width_mm = 120.0,
            )
        end
        run_id = basename(dir)
        @test sort(basename.(paths)) == sort([
            "mission_summary_global__$run_id.svg",
            "alert_latency__$run_id.svg",
            "delivery_delay__$run_id.svg",
        ])
        @test all(isfile, paths) && all(startswith(joinpath(dir, "publication")), paths)
        @test !isfile(joinpath(dir, "alert_latency.csv"))
        @test !isfile(joinpath(dir, "delivery_delay.csv"))
        record = TOML.parsefile(joinpath(dir, "publication", "PROVENANCE.toml"))["export"]
        @test record["run_id"] == run_id &&
              record["git_commit"] == "abc123" &&
              record["column_width_mm"] == 120.0 &&
              record["format"] == "svg" &&
              length(record["figures"]) == 3 &&
              length(record["config_snapshot_sha256"]) == 64
        @test_throws ArgumentError DeepSpaceTelemetry.Publication.export_publication_figures(
            dir;
            format = "eps",
        )
    end
end

@testset "Mission figures to the end of the run" begin
    # The metrics profile is written on change, so its last row can precede
    # the end of the run; the figures draw to the end of the run, with the
    # counters held to the end of the receiver's record.
    t0 = DateTime(2035, 1, 1, 6)
    m(k) = t0 + Minute(k)
    function fixture(
        dir,
        rows;
        extra = "",
        wall_seconds = 30.0,
        lost::Dict{Int,Int} = Dict{Int,Int}(),
    )
        open(joinpath(dir, "config_snapshot.toml"), "w") do io
            write(io, """
                      [simulation]
                      speed_up = 60.0
                      start_sim_time = "2035-01-01T06:00:00"
                      mission_wall_seconds = $wall_seconds
                      [physics]
                      data_source = "synthetic"
                      sample_rate = 4.0
                      segment_duration_sec = 60.0
                      batch_size = 3
                      """ * extra)
        end
        for (k, onboard) in rows
            TelemetryCore.save_metrics(
                dir,
                TelemetryCore.MissionMetrics(
                    m(k),
                    now(),
                    k / 60,
                    0.0,
                    onboard,
                    0,
                    0,
                    0,
                    0,
                    0.0,
                    get(lost, k, 0),
                    0,
                    false,
                ),
            )
        end
        return dir
    end
    component_event(dir, k, component, event) = TelemetryCore.write_table(
        joinpath(dir, "component_events.csv"),
        DataFrame(SimTime = [m(k)], Component = [component], Event = [event]);
        append = isfile(joinpath(dir, "component_events.csv")),
    )
    function context(dir)
        df = TelemetryCore.read_table(joinpath(dir, "mission_profile.csv"))
        ctx = with_logger(NullLogger()) do
            MissionFigures.plot_context(dir, df, TelemetryCore.load_run_config(dir))
        end
        return ctx, df
    end
    halted(dir; extra = "") = begin
        fixture(dir, [(0, 5), (10, 7)]; extra = extra)
        TelemetryCore.log_tx_event(dir, m(8), "RECORDER", "gap_start")
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        dir
    end

    # Halted run: the hold row carries the last counters to the stop, and the
    # open recorder overflow closes there.
    mktempdir() do dir
        ctx, df = context(halted(dir))
        @test ctx.x_end ≈ 20 / 60
        @test ctx.df.SimTime[end] == m(20)
        @test ctx.df.Onboard_Buffer[end] == 7
        @test size(ctx.df, 1) == 3
        @test length(ctx.recorder_spans) == 1
        @test all(only(ctx.recorder_spans) .≈ (8 / 60, 20 / 60))
        @test size(df, 1) == 2
    end

    # Complete run without a component record: the end is the mission end.
    mktempdir() do dir
        ctx, _ = context(fixture(dir, [(0, 5), (10, 7)]))
        @test ctx.x_end ≈ 0.5
        @test ctx.df.SimTime[end] == m(30)
        @test size(ctx.df, 1) == 3
    end

    # Receiver down without restart while the emitter goes on.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 12, "receiver", "down")
        ctx, _ = context(dir)
        @test ctx.df.SimTime[end] == m(12)
        @test ctx.x_end ≈ 0.5
        @test length(ctx.outage_spans) == 1
        @test all(only(ctx.outage_spans) .≈ (12 / 60, 0.5))
    end

    # A profile that already reaches the end gains no hold row.
    mktempdir() do dir
        ctx, _ = context(fixture(dir, [(0, 5), (10, 7), (30, 7)]))
        @test size(ctx.df, 1) == 3
        @test ctx.x_end ≈ 0.5
    end

    # Interrupted run: the end is the last instant the record reached; a
    # content instant ahead of the clock (a gap end) does not count.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        touch(joinpath(dir, "RUN_ACTIVE"))
        TelemetryCore.log_tx_event(dir, m(12), "LIVE_batch_1", "gen")
        TelemetryCore.log_rx_event(dir, m(11), "ARCH_batch_0", "ingested", 0)
        TelemetryCore.log_tx_event(dir, m(25), "SCHEDULED", "gap_end")
        @test Metrology.record_end(dir) == m(12)
        @test Metrology.run_end(dir) == m(12)
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 12 / 60
        @test ctx.df.SimTime[end] == m(12)
        rm(joinpath(dir, "RUN_ACTIVE"))
        touch(joinpath(dir, "RUN_ABORTED"))
        @test Metrology.run_end(dir) == m(12)
        rm(joinpath(dir, "RUN_ABORTED"))
        touch(joinpath(dir, "RUN_ACTIVE"))
        touch(joinpath(dir, "RUN_POSTPROCESSING"))
        @test Metrology.run_end(dir) == m(30)
    end

    # Settlement declares the batch hole at the nominal end; the record end
    # of the interrupted run stays where the clock stopped.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        touch(joinpath(dir, "RUN_ACTIVE"))
        TelemetryCore.log_tx_event(dir, m(12), "LIVE_batch_1", "gen")
        TelemetryCore.declare_hole!(
            TelemetryCore.hole_feed(dir),
            m(30),
            "undelivered",
            "LIVE_batch_1",
            1:720,
        )
        @test Metrology.run_end(dir) == m(12)
        @test Metrology.record_end(dir) == m(12)
    end

    # Killed in an overflow: the recorder rows count at the end of their
    # batch (B = 3 min), and the discarded batch is counted whether or not
    # the profile has caught up.
    mktempdir() do dir
        fixture(dir, [(0, 5)])
        touch(joinpath(dir, "RUN_ACTIVE"))
        TelemetryCore.log_tx_event(dir, m(9), "LIVE_batch_3", "gen")
        TelemetryCore.log_tx_event(dir, m(9), "RECORDER", "gap_start")
        @test Metrology.record_end(dir) == m(12)
        @test Metrology.discarded_batches(dir) == 1
        TelemetryCore.save_metrics(
            dir,
            TelemetryCore.MissionMetrics(
                m(12),
                now(),
                12 / 60,
                0.0,
                7,
                0,
                0,
                0,
                0,
                0.0,
                0,
                0,
                false,
            ),
        )
        @test Metrology.discarded_batches(dir) == 1
    end

    # A line being written in the logs of an active run is ignored: a row cut
    # before its last field, which a whole-file read takes with missing fields.
    mktempdir() do dir
        fixture(dir, [(0, 5)])
        touch(joinpath(dir, "RUN_ACTIVE"))
        TelemetryCore.log_rx_event(dir, m(11), "ARCH_batch_0", "ingested", 0)
        open(joinpath(dir, "events_rx.csv"), "a") do io
            write(io, "2035-01-01T06:20:00.0,ARCH_batch_1,ingested")
        end
        @test Metrology.record_end(dir) == m(11)
        TelemetryCore.log_tx_event(dir, m(8), "RECORDER", "gap_start")
        open(joinpath(dir, "events_tx.csv"), "a") do io
            write(io, "2035-01-01T06:20:00.0,RECORDER,gap_end")
        end
        open(joinpath(dir, "component_events.csv"), "w") do io
            write(io, "SimTime,Component,Event\n2035-01-01T06:2")
        end
        @test Metrology.recorder_spans(dir) == [(m(8), m(11))]
        @test Metrology.discarded_batches(dir) == 1
        @test Metrology.run_end(dir) == m(11)
    end

    # A run killed in the pre-population ends at the content instant its record
    # reached, before the epoch: a batch generated at 05:50 and a recorder gap
    # from 05:51, logged once that batch was complete at 05:54. One batch
    # discarded.
    mktempdir() do dir
        fixture(dir, Tuple{Int,Int}[])
        touch(joinpath(dir, "RUN_ACTIVE"))
        TelemetryCore.log_tx_event(dir, m(-10), "ARCH_batch_1", "gen")
        TelemetryCore.log_tx_event(dir, m(-9), "RECORDER", "gap_start")
        @test Metrology.record_end(dir) == m(-6)
        @test Metrology.recorder_spans(dir) == [(m(-9), m(-6))]
        @test Metrology.discarded_batches(dir) == 1
    end

    # Killed between the pre-population and the mission phase: the last batch
    # of the pre-population can end up to a segment past the epoch.
    mktempdir() do dir
        fixture(dir, Tuple{Int,Int}[])
        touch(joinpath(dir, "RUN_ACTIVE"))
        TelemetryCore.log_tx_event(dir, m(1), "ARCH_batch_7", "gen")
        @test Metrology.record_end(dir) == m(1)
    end

    # A stop row is a clean end also on a run settled as RUN_ABORTED: gap from
    # 06:08, stops at 06:20, 12 min of 3 min batches, the batch ending at the
    # stop not generated.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        TelemetryCore.log_tx_event(dir, m(8), "RECORDER", "gap_start")
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        @test Metrology.discarded_batches(dir) == 3
        touch(joinpath(dir, "RUN_ABORTED"))
        @test Metrology.discarded_batches(dir) == 3
    end

    # Producer before 3.4.0: no stop rows exist, the axis ends at the last
    # profile row.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)]; extra = """
                                        [provenance.platform]
                                        package_version = "3.3.2"
                                        """)
        touch(joinpath(dir, "RUN_COMPLETE"))
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 10 / 60
        @test size(ctx.df, 1) == 2
    end

    # A recorder overflow opening after the stop is no span.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        TelemetryCore.log_tx_event(dir, m(20), "RECORDER", "gap_start")
        for component in ("emitter", "receiver")
            component_event(dir, 15, component, "stop")
        end
        ctx, _ = context(dir)
        @test isempty(ctx.recorder_spans)
    end

    # A one-row profile still gains its hold row.
    mktempdir() do dir
        fixture(dir, [(0, 5)])
        for component in ("emitter", "receiver")
            component_event(dir, 5, component, "stop")
        end
        ctx, _ = context(dir)
        @test size(ctx.df, 1) == 2
        @test ctx.df.SimTime[end] == m(5)
    end

    # A receiver that restarted ends with the run.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 8, "receiver", "down")
        component_event(dir, 9, "receiver", "restart")
        @test Metrology.receiver_end(dir) == Metrology.run_end(dir) == m(30)
    end

    # Session figures: the axis spans the contact window, the capacity and
    # the event layers end at the end of the run, the received counts at the
    # end of the receiver's record.
    window(a, b) = TelemetryCore.ContactWindow(m(a), m(b))
    mktempdir() do dir
        # Halted at 06:20 inside a window from 06:05 to 06:25.
        ctx, _ = context(halted(dir))
        extent = MissionFigures.session_extent(ctx, window(5, 25))
        @test extent.lo ≈ 5 / 60 && extent.hi ≈ 25 / 60
        @test extent.stop ≈ 20 / 60 && extent.hold ≈ 20 / 60
        # A window the run covers in full: the three upper bounds coincide.
        full = MissionFigures.session_extent(ctx, window(5, 15))
        @test full.hi ≈ 15 / 60 && full.stop == full.hi && full.hold == full.hi
        # No figure for a window that starts at the end of the run or ends
        # at the epoch.
        @test MissionFigures.session_extent(ctx, window(20, 25)) === nothing
        @test MissionFigures.session_extent(ctx, window(-10, 0)) === nothing
        @test MissionFigures.plot_session(ctx, window(20, 25), "after") === nothing
        path = with_logger(NullLogger()) do
            PlotTheme.figure_scope() do
                MissionFigures.plot_session(
                    ctx,
                    window(5, 25),
                    "halted";
                    plots_dir = dir,
                    formats = ("png",),
                )
            end
        end
        @test path == joinpath(dir, "session_halted_detail.png") && isfile(path)
    end

    # Receiver down at 06:12 without restart while the run goes on to 06:30:
    # the counts stop with the receiver's record, the rest with the window.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 12, "receiver", "down")
        ctx, _ = context(dir)
        extent = MissionFigures.session_extent(ctx, window(5, 25))
        @test extent.stop ≈ 25 / 60 && extent.hold ≈ 12 / 60
    end

    # The abort policy stops the clock at the failure: an outage of zero
    # length at the end of the run. Its band is drawn at the minimum width,
    # so the legend lists it; a strict overlap test would not.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 20, "emitter", "down")
        component_event(dir, 20, "receiver", "stop")
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 20 / 60
        @test all(only(ctx.outage_spans) .≈ (20 / 60, 20 / 60))
        @test !MissionFigures.spans_overlap(ctx.outage_spans, 0.0, ctx.x_end, 1, 2)
        @test MissionFigures.spans_visible(ctx.outage_spans, 0.0, ctx.x_end)
    end

    # Bands as drawn on the range [0, 10]: a span narrower than 0.6 % of the
    # range takes that width, 0.06, about its center, and is listed when the
    # clamped band is not empty.
    @test MissionFigures.widened_span((2.0, 6.0), 0.0, 10.0) == (2.0, 6.0)
    band = MissionFigures.widened_span((5.0, 5.0), 0.0, 10.0)
    @test band[1] ≈ 4.97 && band[2] ≈ 5.03
    @test MissionFigures.spans_visible([(10.0, 10.0)], 0.0, 10.0)
    @test MissionFigures.spans_visible([(0.0, 0.0)], 0.0, 10.0)
    @test MissionFigures.spans_visible([(10.02, 10.02)], 0.0, 10.0)
    @test !MissionFigures.spans_visible([(10.04, 10.04)], 0.0, 10.0)
    @test !MissionFigures.spans_visible([(10.0, 12.0)], 0.0, 10.0)
    @test MissionFigures.spans_visible([(10.0, 12.0), (3.0, 4.0)], 0.0, 10.0)
    @test !MissionFigures.spans_visible(NTuple{2,Float64}[], 0.0, 10.0)

    # The end of the run cannot be determined, here from a snapshot without
    # its mission span: the figures end at the last metrics row, with a
    # warning, and the frame gains no hold row.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        snapshot = joinpath(dir, "config_snapshot.toml")
        text = read(snapshot, String)
        @test occursin("mission_wall_seconds = 30.0\n", text)
        write(snapshot, replace(text, "mission_wall_seconds = 30.0\n" => ""))
        df = TelemetryCore.read_table(joinpath(dir, "mission_profile.csv"))
        cfg = TelemetryCore.load_run_config(dir)
        ctx =
            @test_logs (:warn, r"end of the run could not be determined") match_mode = :any MissionFigures.plot_context(
                dir,
                df,
                cfg,
            )
        @test ctx.x_end ≈ 10 / 60
        @test size(ctx.df, 1) == 2
    end

    # A record that ends inside the axis: nothing is drawn beyond `clip`, and
    # the minimum width stays 0.6 % of the axis [0, 10], so the band of a
    # span of zero length at 4.04 is [4.01, 4.07] whatever the clip.
    @test MissionFigures.spans_visible([(4.0, 4.0)], 0.0, 10.0; clip = 4.0)
    @test !MissionFigures.spans_visible([(4.04, 4.04)], 0.0, 10.0; clip = 4.0)
    @test MissionFigures.spans_visible([(4.04, 4.04)], 0.0, 10.0; clip = 4.02)
    @test !MissionFigures.spans_visible([(6.0, 7.0)], 0.0, 10.0; clip = 4.0)
    @test MissionFigures.spans_visible([(3.0, 7.0)], 0.0, 10.0; clip = 4.0)

    # The figures as built: the labels of the legend, and the largest
    # abscissa of the plots of one kind over all axes.
    Makie = PlotTheme.Makie
    legend_labels(fig) = String[
        string(entry.label[]) for block in fig.content if block isa Makie.Legend for
        (_, entries) in block.entrygroups[] for entry in entries
    ]
    drawn_to(fig, kind = Makie.Plot) = maximum(
        maximum(Makie.data_limits(plot))[1] for
        block in fig.content if block isa Makie.Axis for
        plot in block.scene.plots if plot isa kind && !(plot isa Makie.HLines)
    )
    band_start(fig) = minimum(
        minimum(Makie.data_limits(plot))[1] for
        block in fig.content if block isa Makie.Axis for
        plot in block.scene.plots if plot isa Makie.VSpan
    )
    # The end-of-run rules of a figure, by abscissa: the upright rules with a
    # dash pattern of their own (every other rule carries a named style).
    run_end_rules(fig) = Float64[
        maximum(Makie.data_limits(plot))[1] for
        block in fig.content if block isa Makie.Axis for plot in block.scene.plots if
        plot isa Makie.VLines && plot.linestyle[] isa Makie.Linestyle
    ]
    # Whether a figure draws a level guide (the recorder capacity).
    has_guide(fig) = any(
        plot isa Makie.HLines for block in fig.content if block isa Makie.Axis for
        plot in block.scene.plots
    )
    # The end of the axis at which the loss label of a session figure sits.
    lost_label_side(fig) = only(
        plot.align[][1] for block in fig.content if block isa Makie.Axis for
        plot in block.scene.plots if
        plot isa Makie.Text && occursin("lost this session", string(plot.text[]))
    )
    # The window edges (upright rules with a named line style) at the
    # abscissa `x`, over all panels; event markers carry no line style and
    # are not counted.
    named_rules_at(fig, x) = count(
        plot ->
            plot isa Makie.VLines &&
            plot.linestyle[] isa Symbol &&
            isapprox(maximum(Makie.data_limits(plot))[1], x; atol = 1e-9),
        [
            plot for block in fig.content if block isa Makie.Axis for
            plot in block.scene.plots
        ],
    )
    # The end of the axis at which the loss label of the summary strip sits.
    strip_label_side(fig) = only(
        plot.align[][1] for block in fig.content if block isa Makie.Axis for
        plot in block.scene.plots if
        plot isa Makie.Text && occursin("lost (", string(plot.text[]))
    )
    # The relative abscissa of the loss label of a session figure.
    lost_label_x(fig) = only(
        Float64(first(plot[1][])[1]) for block in fig.content if block isa Makie.Axis
        for plot in block.scene.plots if
        plot isa Makie.Text && occursin("lost this session", string(plot.text[]))
    )
    # The lower panel of a session figure, and the strip of a summary.
    lower_panel(fig) = only(
        block for block in fig.content if
        block isa Makie.Axis && block.ylabel[] == "Received data batches"
    )
    text_string(plot) =
        plot.text[] isa AbstractString ? String(plot.text[]) : String(only(plot.text[]))
    # The in-axis texts of the lower panel as drawn: the figure is rendered,
    # and the horizontal extent of the glyphs of each text is read as shares
    # of the axis width. `half_pixel` is the tolerance of a comparison.
    function drawn_texts(fig)
        Makie.colorbuffer(fig)
        axis = lower_panel(fig)
        width = axis.scene.viewport[].widths[1]
        boxes = Dict{Symbol,Tuple{Float64,Float64}}()
        strings = Dict{Symbol,String}()
        for plot in axis.scene.plots
            plot isa Makie.Text || continue
            key = occursin("lost this session", text_string(plot)) ? :label : :note
            box = Makie.boundingbox(plot, :pixel)
            boxes[key] = (minimum(box)[1] / width, maximum(box)[1] / width)
            strings[key] = text_string(plot)
        end
        return (; boxes, strings, half_pixel = 0.5 / width)
    end
    labelled_period(k, label) = TelemetryCore.ContactWindow(m(5), m(k), 0.5, true, label)
    # The beginning of the period label that a cut note keeps.
    kept_label(note) =
        String(chopsuffix(chopprefix(note, "Low-latency period ("), "…), capacity 50 %"))
    # The ink of the loss label: the columns of the figure rendered at twice
    # its size that hold pixels of the loss colour in the band of the in-axis
    # texts of the lower panel, as shares of the axis width. The pins of the
    # lost batches stand below that band.
    function label_ink(fig)
        scale = 2
        image = Makie.colorbuffer(fig; px_per_unit = scale)
        viewport = lower_panel(fig).scene.viewport[]
        ox, oy = viewport.origin
        w, h = viewport.widths
        top = size(image, 1)
        rows = (top-round(Int, scale*(oy+0.995*h))+1):(top-round(Int, scale*(oy+0.91*h)))
        cols = (round(Int, scale*ox)+1):round(Int, scale*(ox+w))
        target = Makie.RGBf(Makie.to_color(PlotTheme.COLOR_LOST))
        near(pixel) = begin
            q = Makie.RGBf(pixel)
            abs(q.r - target.r) + abs(q.g - target.g) + abs(q.b - target.b) < 0.45
        end
        inked = [c for c in cols if any(r -> near(image[r, c]), rows)]
        return (
            (first(inked) - 1 - scale * ox) / (scale * w),
            (last(inked) - scale * ox) / (scale * w),
        )
    end

    # Halted at 06:20, with three things declared for after the stop: a
    # marker at 06:22, a blackout from 06:22, and the end, at 06:24, of a
    # scheduled generation gap that opened at 06:15. Every plot of the
    # session figure ends at the stop on an axis that runs to 06:25: the gap
    # is drawn and listed up to there, the marker and the blackout are
    # neither. The summary of the same run, on its axis of one hour, ends at
    # the stop as well. On a window the run covers in full the series reach
    # its end. The end of the run is marked by a rule on every panel and
    # listed, and closes the recorder overflow in place of an edge of its
    # own; the guide of the recorder capacity, a level far above the buffer
    # of this run, is neither drawn nor listed.
    blackout_after_stop = """
        [[disruption.events]]
        start_day = $(22 / 1440)
        duration_hours = 0.1
        """
    mktempdir() do dir
        halted(dir; extra = blackout_after_stop)
        TelemetryCore.log_tx_event(dir, m(15), "SCHEDULED", "gap_start")
        TelemetryCore.log_tx_event(dir, m(24), "SCHEDULED", "gap_end")
        write(
            joinpath(dir, "markers.csv"),
            "SimTime,Label,PayloadRow\n2035-01-01T06:22:00,probe,1\n",
        )
        ctx, _ = context(dir)
        @test all(only(ctx.disruption_spans) .≈ (22 / 60, 28 / 60, 28 / 60))
        @test all(only(ctx.scheduled_gap_spans) .≈ (15 / 60, 24 / 60))
        PlotTheme.figure_scope() do
            # The axes keep their spans: the window, and the one-hour floor.
            session = MissionFigures.session_figure(ctx, window(5, 25))
            summary = MissionFigures.summary_figure(ctx)
            for (fig, axis_end) in ((session, 25 / 60), (summary, 1.0))
                @test all(
                    block.limits[][1][2] ≈ axis_end for
                    block in fig.content if block isa Makie.Axis
                )
                @test drawn_to(fig) ≈ 20 / 60
                labels = legend_labels(fig)
                @test "Recorder full" in labels && "Generation gap" in labels
                @test !("Event marker" in labels) && !("Blackout" in labels)
                @test "End of run" in labels
                # One rule per panel, at the stop.
                rules = run_end_rules(fig)
                @test length(rules) >= 2 && all(≈(20 / 60), rules)
                @test ("Recorder capacity" in labels) == has_guide(fig)
            end
            @test length(run_end_rules(session)) == 2  # two panels
            # A session figure draws no guide of the recorder capacity, with a
            # recorder-full band or without.
            @test !("Recorder capacity" in legend_labels(session)) && !has_guide(session)
            # The level, 6720 batches, lies far above the buffer axis of this
            # run (top 10), so the summary neither draws nor lists it.
            @test !("Recorder capacity" in legend_labels(summary)) && !has_guide(summary)
            # The closing edge of the overflow is left to the end-of-run rule;
            # its opening edge stands on both panels.
            @test named_rules_at(session, 20 / 60) == 0
            @test named_rules_at(session, 8 / 60) == 2
            full = MissionFigures.session_figure(ctx, window(-5, 15))
            @test drawn_to(full) ≈ 15 / 60
            @test isempty(run_end_rules(full))
            @test !("End of run" in legend_labels(full))
        end
    end

    # The receiver down from 06:10 to 06:15 on a run halted at 06:20: the
    # outage closed before the stop, and both of its edges stand on both
    # panels beside the end-of-run rule.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 10, "receiver", "down")
        component_event(dir, 15, "receiver", "restart")
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 20 / 60
        PlotTheme.figure_scope() do
            session = MissionFigures.session_figure(ctx, window(5, 25))
            @test named_rules_at(session, 10 / 60) == 2
            @test named_rules_at(session, 15 / 60) == 2
            @test named_rules_at(session, 20 / 60) == 0
            @test length(run_end_rules(session)) == 2
            @test "Component outage" in legend_labels(session)
        end
    end

    # The recorder full at its capacity of 6720 batches from 06:08: the summary
    # draws the level inside its buffer axis and lists it; the session figure
    # of the same run lists the window alone.
    mktempdir() do dir
        fixture(dir, [(0, 5), (8, 6720), (10, 6720)])
        TelemetryCore.log_tx_event(dir, m(8), "RECORDER", "gap_start")
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        ctx, _ = context(dir)
        @test ctx.recorder_capacity == 6720
        PlotTheme.figure_scope() do
            summary = MissionFigures.summary_figure(ctx)
            @test has_guide(summary)
            @test "Recorder capacity" in legend_labels(summary)
            @test "Recorder full" in legend_labels(summary)
            session = MissionFigures.session_figure(ctx, window(5, 25))
            @test !has_guide(session)
            @test !("Recorder capacity" in legend_labels(session))
            @test "Recorder full" in legend_labels(session)
        end
    end

    # The guide is drawn up to 95 % of the buffer axis, whose top is 1.3
    # times the largest buffer: with the buffer at 5500 batches the level of
    # 6720 lies at 94 % of the axis and is drawn; with the buffer at 5200 it
    # lies at 99 %, on the frame, and is neither drawn nor listed.
    for (buffer, drawn) in ((5500, true), (5200, false))
        mktempdir() do dir
            fixture(dir, [(0, 5), (8, buffer), (10, buffer)])
            TelemetryCore.log_tx_event(dir, m(8), "RECORDER", "gap_start")
            for component in ("emitter", "receiver")
                component_event(dir, 20, component, "stop")
            end
            ctx, _ = context(dir)
            PlotTheme.figure_scope() do
                summary = MissionFigures.summary_figure(ctx)
                @test has_guide(summary) == drawn
                @test ("Recorder capacity" in legend_labels(summary)) == drawn
                @test "Recorder full" in legend_labels(summary)
            end
        end
    end

    # A low-latency period from 06:15 to 06:24 on the run halted at 06:20:
    # the summary, the figure that shades these periods, draws the band up to
    # the stop and lists it.
    mktempdir() do dir
        halted(dir; extra = """
                            [[contacts.low_latency_periods]]
                            start = "2035-01-01T06:15:00"
                            duration_hours = 0.15
                            """)
        ctx, _ = context(dir)
        @test all(only(ctx.low_latency_spans) .≈ (15 / 60, 24 / 60))
        PlotTheme.figure_scope() do
            fig = MissionFigures.summary_figure(ctx)
            @test drawn_to(fig) ≈ 20 / 60
            @test "Low-latency period" in legend_labels(fig)
        end
    end

    # A blackout from 06:07:12 to 06:13:12 without a recovery ramp, the
    # default: the blackout is listed, the ramp of zero length, which is not
    # drawn, is not; with a ramp of six minutes both are.
    for (recovery, ramp_listed) in (("", false), ("recovery_hours = 0.1", true))
        mktempdir() do dir
            fixture(dir, [(0, 5), (10, 7)]; extra = """
                                            [[disruption.events]]
                                            start_day = 0.005
                                            duration_hours = 0.1
                                            $recovery
                                            """)
            ctx, _ = context(dir)
            PlotTheme.figure_scope() do
                labels = legend_labels(MissionFigures.summary_figure(ctx))
                @test "Blackout" in labels
                @test ("Recovery ramp" in labels) == ramp_listed
            end
        end
    end

    # Receiver down at 06:12 while the run goes on: the staircases end there,
    # the capacity line at the end of the window, and the outage is listed.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 12, "receiver", "down")
        ctx, _ = context(dir)
        PlotTheme.figure_scope() do
            fig = MissionFigures.session_figure(ctx, window(5, 25))
            @test drawn_to(fig, Makie.Stairs) ≈ 12 / 60
            @test drawn_to(fig, Makie.Band) ≈ 12 / 60
            @test drawn_to(fig, Makie.Lines) ≈ 25 / 60
            @test "Component outage" in legend_labels(fig)
        end
    end

    # The abort policy inside the window: the outage of zero length at the
    # stop is listed, and its band has half the minimum width of the axis,
    # 0.3 % of 20 min, before the stop, not that of the 15 min drawn.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)])
        component_event(dir, 20, "emitter", "down")
        component_event(dir, 20, "receiver", "stop")
        ctx, _ = context(dir)
        PlotTheme.figure_scope() do
            fig = MissionFigures.session_figure(ctx, window(5, 25))
            @test "Component outage" in legend_labels(fig)
            @test drawn_to(fig) ≈ 20 / 60
            @test band_start(fig) ≈ 20 / 60 - 0.003 * 20 / 60 atol = 1e-6
        end
    end

    # The abort policy on a run longer than the one-hour floor of the summary
    # axis: emitter down and clock stopped at 07:30, the right end of the
    # axis. The legend of the summary lists the outage.
    mktempdir() do dir
        fixture(dir, [(0, 5), (60, 7)]; wall_seconds = 180.0)
        component_event(dir, 90, "emitter", "down")
        component_event(dir, 90, "receiver", "stop")
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 1.5
        flags = MissionFigures.event_legend_flags(ctx, 0.0, 1.5; low_latency = true)
        @test flags.outage
        @test !any((flags.blackout, flags.ramp, flags.scheduled_gap, flags.recorder))
        @test !flags.low_latency && !flags.marker
        # A record that ends with its axis has no end-of-run rule.
        @test !flags.run_end
        gate(clip) =
            MissionFigures.event_legend_flags(ctx, 0.0, 2.0; low_latency = true, clip).run_end
        @test gate(1.5) && !gate(0.0) && !gate(2.0)
        PlotTheme.figure_scope() do
            fig = MissionFigures.summary_figure(ctx)
            @test "Component outage" in legend_labels(fig)
            @test drawn_to(fig) ≈ 1.5
            @test isempty(run_end_rules(fig)) && !("End of run" in legend_labels(fig))
        end
    end

    # The receiver lost at 06:30 on a run halted at 07:30, the end of its
    # summary axis: no end-of-run rule stands there, and the outage keeps its
    # closing edge on the frame, on both panels.
    mktempdir() do dir
        fixture(dir, [(0, 5), (20, 7)]; wall_seconds = 180.0)
        component_event(dir, 30, "receiver", "down")
        component_event(dir, 90, "emitter", "stop")
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 1.5
        PlotTheme.figure_scope() do
            fig = MissionFigures.summary_figure(ctx)
            @test isempty(run_end_rules(fig))
            @test named_rules_at(fig, 1.5) == 2 && named_rules_at(fig, 0.5) == 2
        end
    end

    # A disruption that only touches an end of the plotted range leaves
    # nothing, neither band nor rule; one that reaches into it leaves its band
    # and the rule of the end that lies inside.
    PlotTheme.figure_scope() do
        fig = Makie.Figure()
        rules(ax) = Float64[
            maximum(Makie.data_limits(plot))[1] for
            plot in ax.scene.plots if plot isa Makie.VLines
        ]
        bands(ax) = count(plot -> plot isa Makie.VSpan, ax.scene.plots)
        touching = Makie.Axis(fig[1, 1])
        MissionFigures.shade_disruptions!(touching, 0.0, 10.0, [(10.0, 12.0, 13.0)])
        MissionFigures.shade_disruptions!(touching, 0.0, 10.0, [(-3.0, -1.0, 0.0)])
        @test isempty(touching.scene.plots)
        late = Makie.Axis(fig[2, 1])
        MissionFigures.shade_disruptions!(late, 0.0, 10.0, [(9.0, 12.0, 13.0)])
        @test bands(late) == 1 && rules(late) ≈ [9.0]
        early = Makie.Axis(fig[3, 1])
        MissionFigures.shade_disruptions!(early, 0.0, 10.0, [(-2.0, 1.0, 1.0)])
        @test bands(early) == 1 && rules(early) ≈ [1.0]
        # Where the end-of-run rule stands at the end of the range, it is
        # the closing edge of a recovery that ends there: the opening edge
        # alone is drawn. Without that rule both edges are.
        closed = Makie.Axis(fig[4, 1])
        MissionFigures.shade_disruptions!(
            closed,
            0.0,
            10.0,
            [(2.0, 4.0, 10.0)];
            run_end_rule = true,
        )
        @test bands(closed) > 0 && rules(closed) ≈ [2.0]
        open_end = Makie.Axis(fig[5, 1])
        MissionFigures.shade_disruptions!(open_end, 0.0, 10.0, [(2.0, 4.0, 10.0)])
        @test sort(rules(open_end)) ≈ [2.0, 10.0]
        # The rules drawn on an axis, as the annotations read them: the
        # markers inside the range and the end of the run, no level guide
        # and no curve.
        marked = Makie.Axis(fig[6, 1])
        @test isempty(MissionFigures.drawn_rules(marked))
        MissionFigures.mark_events!(marked, 0.0, 10.0, [2.0, 12.0])
        MissionFigures.mark_run_end!(marked, 7.0)
        Makie.hlines!(marked, [1.0])
        Makie.lines!(marked, [0.0, 1.0], [0.0, 1.0])
        @test MissionFigures.drawn_rules(marked) == [2.0, 7.0]
        # The end-of-run rule carries the pattern named for it, and its
        # legend entry the pattern, colour and width of the rule as drawn.
        run_end_rule = last(filter(plot -> plot isa Makie.VLines, marked.scene.plots))
        @test run_end_rule.linestyle[] === MissionFigures.RUN_END_LINESTYLE
        entry = last(
            MissionFigures.figure_legend_entries(;
                degraded = false,
                blackout = false,
                ramp = false,
                lost = :none,
                run_end = true,
            )[3][2],
        )
        @test entry isa Makie.LineElement
        @test entry.attributes[:linestyle][] === run_end_rule.linestyle[]
        @test entry.attributes[:linecolor][] == run_end_rule.color[]
        @test entry.attributes[:linewidth][] == run_end_rule.linewidth[]
    end

    # Two batches lost at 06:15 on a run halted at 06:20, no other rule in the
    # figure. The label, 160 of the 969 units of its axis, needs 0.195 of the
    # axis with its two insets, and takes the right end unless a rule stands
    # in that share and none in the same share at the left: the end of the
    # run does, at 88 % of the window to 06:22 and at 83 % of the window to
    # 06:23, and does not at 79 % of the window to 06:24 or at 75 % of the
    # window to 06:25; a window the run covers has no such rule. A marker at
    # 06:06 takes the left end as well, and the label goes to the middle of
    # the gap. The summary has three panels, so three rules at the stop, and
    # the rule at a third of its axis leaves the right end free.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7), (15, 7)]; lost = Dict(15 => 2))
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 20 / 60
        PlotTheme.figure_scope() do
            left = MissionFigures.session_figure(ctx, window(5, 22))
            @test lost_label_side(left) === :left
            @test lost_label_x(left) ≈ 0.015
            right = MissionFigures.session_figure(ctx, window(5, 25))
            @test lost_label_side(right) === :right
            @test lost_label_x(right) ≈ 0.985
            @test lost_label_side(MissionFigures.session_figure(ctx, window(-5, 15))) ===
                  :right
            @test lost_label_side(MissionFigures.session_figure(ctx, window(5, 23))) ===
                  :left
            beside = MissionFigures.session_figure(ctx, window(5, 24))
            @test lost_label_side(beside) === :right
            # As drawn: the label ends an inset inside the frame and begins
            # more than an inset right of the rule at 15/19 of the axis.
            drawn = drawn_texts(beside)
            @test drawn.boxes[:label][2] ≈ 0.985 atol = 0.002
            @test drawn.boxes[:label][1] > 15 / 19 + 0.015
            summary = MissionFigures.summary_figure(ctx)
            @test length(run_end_rules(summary)) == 3
            @test all(≈(20 / 60), run_end_rules(summary))
            @test strip_label_side(summary) === :right
        end
        write(
            joinpath(dir, "markers.csv"),
            "SimTime,Label,PayloadRow\n2035-01-01T06:06:00,probe,1\n",
        )
        ctx, _ = context(dir)
        PlotTheme.figure_scope() do
            centred = MissionFigures.session_figure(ctx, window(5, 22))
            @test lost_label_side(centred) === :center
            # Centred on the middle of the gap between the marker (1/17 of
            # the axis) and the end of the run (15/17).
            @test lost_label_x(centred) ≈ 8 / 17 atol = 1e-6
        end
    end

    # The loss label gives way only to rules drawn on its axis. On a run
    # halted at 06:12 with losses at 06:10, a marker declared for 06:22 is
    # not drawn, and the label keeps the right end of the window to 06:25.
    mktempdir() do dir
        fixture(dir, [(0, 5), (8, 6), (10, 7)]; lost = Dict(10 => 2))
        for component in ("emitter", "receiver")
            component_event(dir, 12, component, "stop")
        end
        write(
            joinpath(dir, "markers.csv"),
            "SimTime,Label,PayloadRow\n2035-01-01T06:22:00,probe,1\n",
        )
        ctx, _ = context(dir)
        PlotTheme.figure_scope() do
            fig = MissionFigures.session_figure(ctx, window(5, 25))
            @test lost_label_side(fig) === :right
            @test lost_label_x(fig) ≈ 0.985
        end
    end
    # Stopped at 06:28, after the window to 06:25, with losses at 06:15: a
    # low-latency period from 06:21 to 06:24, which the session figure of a
    # regular pass does not shade, and a blackout that begins at 06:25, on
    # the frame, leave no rule in the window, and the label keeps the right
    # end.
    for extra in (
        """
        [[contacts.low_latency_periods]]
        start = "2035-01-01T06:21:00"
        duration_hours = 0.05
        """,
        """
        [[disruption.events]]
        start_day = $(25 / 1440)
        duration_hours = 0.02
        """,
    )
        mktempdir() do dir
            fixture(dir, [(0, 5), (10, 7), (15, 7)]; lost = Dict(15 => 2), extra = extra)
            for component in ("emitter", "receiver")
                component_event(dir, 28, component, "stop")
            end
            ctx, _ = context(dir)
            PlotTheme.figure_scope() do
                fig = MissionFigures.session_figure(ctx, window(5, 25))
                @test lost_label_side(fig) === :right
                @test lost_label_x(fig) ≈ 0.985
            end
        end
    end
    # In a low-latency window the note of the period holds the left end, up
    # to 42 % of the axis for the note of this period. Halted at 06:20 in a
    # period to 06:22, the end-of-run rule stands at 88 % of the axis, where
    # the label would sit: the label, 0.195 of the axis with its insets, goes
    # to the middle between the note and the rule, at 65 %. In a period to
    # 06:40 the rule stands at 43 % and the label keeps the right end.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7), (15, 7)]; lost = Dict(15 => 2), wall_seconds = 60.0)
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        ctx, _ = context(dir)
        PlotTheme.figure_scope() do
            period(k) = TelemetryCore.ContactWindow(m(5), m(k), 0.5, true, "probe")
            between = MissionFigures.session_figure(ctx, period(22))
            @test lost_label_side(between) === :center
            @test lost_label_x(between) ≈ 0.651 atol = 0.01
            free = MissionFigures.session_figure(ctx, period(40))
            @test lost_label_side(free) === :right
            @test lost_label_x(free) ≈ 0.985
        end
    end
    # A period with a long label, halted at 06:22 in a period to 06:25: the
    # end-of-run rule stands at 85 % of the axis. The note takes 56 % of the
    # axis, and the loss label goes into the middle of what is left between
    # the whole note and the rule, with 2 lost batches and with 128. The
    # boxes are those of the drawn glyphs: the label keeps an inset from the
    # note and from the rule.
    for (lost, label_box) in ((2, (0.6290, 0.7944)), (128, (0.6182, 0.8053)))
        mktempdir() do dir
            fixture(dir, [(0, 5), (10, 7), (15, 7)]; lost = Dict(15 => lost))
            for component in ("emitter", "receiver")
                component_event(dir, 22, component, "stop")
            end
            ctx, _ = context(dir)
            PlotTheme.figure_scope() do
                fig = MissionFigures.session_figure(
                    ctx,
                    labelled_period(25, "transient candidate A"),
                )
                @test lost_label_side(fig) === :center
                drawn = drawn_texts(fig)
                @test drawn.strings[:note] ==
                      "Low-latency period (transient candidate A), capacity 50 %"
                note, label = drawn.boxes[:note], drawn.boxes[:label]
                @test note[1] ≈ 0.015 atol = 0.002
                @test note[2] ≈ 0.5734 atol = 0.005
                @test note[2] - note[1] > 0.45
                @test label[1] ≈ label_box[1] atol = 0.005
                @test label[2] ≈ label_box[2] atol = 0.005
                @test label[1] - note[2] >= 0.015 - drawn.half_pixel
                @test 17 / 20 - label[2] >= 0.015 - drawn.half_pixel
                # The ink lies in the box the layout reports: within one unit
                # outside it and four inside, the side bearings of the glyphs.
                ink = label_ink(fig)
                unit = 2 * drawn.half_pixel
                @test -unit <= ink[1] - label[1] <= 4 * unit
                @test -unit <= label[2] - ink[2] <= 4 * unit
            end
        end
    end
    # The same halt with a label in capitals: its note would take 66 % of
    # the axis and leave the loss label no room before the rule, so the note
    # gives way. The loss label stands an inset left of the rule, and the
    # period label is cut to what the room left of it holds: all but its
    # last three characters with 2 lost batches, 14 to 18 of its 20 with 128.
    for (lost, kept) in ((2, 17:17), (128, 14:18))
        mktempdir() do dir
            fixture(dir, [(0, 5), (10, 7), (15, 7)]; lost = Dict(15 => lost))
            for component in ("emitter", "receiver")
                component_event(dir, 22, component, "stop")
            end
            ctx, _ = context(dir)
            PlotTheme.figure_scope() do
                fig = MissionFigures.session_figure(
                    ctx,
                    labelled_period(25, "MBHB MERGER WINDOW A"),
                )
                @test lost_label_side(fig) === :right
                @test lost_label_x(fig) ≈ 17 / 20 - 0.015
                drawn = drawn_texts(fig)
                text = drawn.strings[:note]
                @test endswith(text, "…), capacity 50 %")
                @test startswith("MBHB MERGER WINDOW A", kept_label(text))
                @test length(kept_label(text)) in kept
                lost == 2 &&
                    @test text == "Low-latency period (MBHB MERGER WINDO…), capacity 50 %"
                note, label = drawn.boxes[:note], drawn.boxes[:label]
                @test note[1] ≈ 0.015 atol = 0.002
                @test label[2] ≈ 0.835 atol = 0.002
                @test label[1] - note[2] >= 0.015 - drawn.half_pixel
                ink = label_ink(fig)
                unit = 2 * drawn.half_pixel
                @test -unit <= ink[1] - label[1] <= 4 * unit
                @test -unit <= label[2] - ink[2] <= 4 * unit
                # No ink of the loss colour at the rule or right of it.
                @test ink[2] <= 17 / 20 - 0.015 + unit
            end
        end
    end
    # Period labels of 40, 60 and 79 characters on a run that covers the
    # period, so no rule stands in it. With 2 lost batches the loss label
    # holds the right end: the note of 40 characters stays whole beside it,
    # the one of 60 is cut to the room left of it (44 characters kept, 40 to
    # 48 admitted), also on a figure 100 mm wide. Halted at 06:22, the label
    # of 60 gives way to the loss label left of the rule (27 kept, 23 to 31
    # admitted). Without losses the note of 79 characters is cut to the axis
    # (63 kept, 58 to 68 admitted).
    long = "massive black hole binary merger alert 7, protected interval of the second pass"
    @test length(long) == 79
    narrow_style = PlotTheme.style_for_width(100.0)
    for (label, lost, halt, style, kept, right_edge) in (
        (first(long, 40), 2, nothing, PlotTheme.PlotStyle(), 40:40, 0.985),
        (first(long, 60), 2, nothing, PlotTheme.PlotStyle(), 40:48, 0.985),
        (first(long, 60), 2, nothing, narrow_style, 40:48, 0.985),
        (first(long, 60), 2, 22, PlotTheme.PlotStyle(), 23:31, 0.835),
        (long, 0, nothing, PlotTheme.PlotStyle(), 58:68, nothing),
    )
        mktempdir() do dir
            fixture(
                dir,
                [(0, 5), (10, 7), (15, 7)];
                lost = lost > 0 ? Dict(15 => lost) : Dict{Int,Int}(),
            )
            if halt !== nothing
                for component in ("emitter", "receiver")
                    component_event(dir, halt, component, "stop")
                end
            end
            ctx, _ = context(dir)
            PlotTheme.figure_scope(style) do
                fig = MissionFigures.session_figure(ctx, labelled_period(25, label); style)
                drawn = drawn_texts(fig)
                text = drawn.strings[:note]
                note = drawn.boxes[:note]
                @test note[1] ≈ 0.015 atol = 0.004
                if length(label) == 40
                    @test text == "Low-latency period ($(label)), capacity 50 %"
                else
                    @test endswith(text, "…), capacity 50 %")
                    @test startswith(label, kept_label(text))
                end
                length(label) == 40 || @test length(kept_label(text)) in kept
                if right_edge === nothing
                    @test !haskey(drawn.boxes, :label)
                    @test note[2] <= 0.985 + drawn.half_pixel
                else
                    @test lost_label_side(fig) === :right
                    box = drawn.boxes[:label]
                    @test box[2] ≈ right_edge atol = 0.004
                    @test box[1] - note[2] >= 0.015 - drawn.half_pixel
                end
            end
        end
    end
    # The time axis of a session figure carries whole hours while two of them
    # lie in the window, and a finer step otherwise: five minutes in a window
    # of 20 min, a quarter of an hour in one of 50 min.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7), (15, 7), (50, 9), (120, 11)]; wall_seconds = 180.0)
        ctx, _ = context(dir)
        PlotTheme.figure_scope() do
            for (stop_minute, labels, minutes, in_view) in (
                (25, ["06:05", "06:10", "06:15", "06:20", "06:25"], [5, 10, 15, 20, 25], 5),
                (55, ["06:15", "06:30", "06:45"], [15, 30, 45], 3),
                (125, ["06:00", "07:00", "08:00"], [0, 60, 120], 2),
            )
                fig = MissionFigures.session_figure(ctx, window(5, stop_minute))
                values, shown = lower_panel(fig).xticks[]
                @test shown == labels
                @test values ≈ minutes ./ 60
                # The ticks that lie on the axis: the whole hours of the last
                # window begin before it.
                limits = lower_panel(fig).finallimits[]
                lo, hi = limits.origin[1], limits.origin[1] + limits.widths[1]
                @test count(v -> lo - 1e-9 <= v <= hi + 1e-9, values) == in_view
            end
        end
    end
    # A disruption whose recovery ends at the stop, 06:20: the end-of-run
    # rule is its closing edge on every panel, and its opening edge at 06:10
    # stands on every panel.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7)]; extra = """
                                        [[disruption.events]]
                                        start_day = $(10 / 1440)
                                        duration_hours = $(5 / 60)
                                        recovery_hours = $(5 / 60)
                                        """)
        for component in ("emitter", "receiver")
            component_event(dir, 20, component, "stop")
        end
        ctx, _ = context(dir)
        @test only(ctx.disruption_spans)[3] == ctx.x_end
        PlotTheme.figure_scope() do
            fig = MissionFigures.summary_figure(ctx)
            @test !isempty(run_end_rules(fig)) && all(≈(20 / 60), run_end_rules(fig))
            @test named_rules_at(fig, 20 / 60) == 0
            @test named_rules_at(fig, 10 / 60) == length(run_end_rules(fig))
        end
    end

    # The same losses on a run halted at 06:54, nine tenths of the one-hour
    # axis of its summary: the end-of-run rule stands where the strip label
    # would sit, and the label takes the left end.
    mktempdir() do dir
        fixture(dir, [(0, 5), (10, 7), (15, 7)]; lost = Dict(15 => 2), wall_seconds = 60.0)
        for component in ("emitter", "receiver")
            component_event(dir, 54, component, "stop")
        end
        ctx, _ = context(dir)
        @test ctx.x_end ≈ 54 / 60
        PlotTheme.figure_scope() do
            @test strip_label_side(MissionFigures.summary_figure(ctx)) === :left
        end
    end

    # A run stopped at its epoch: one metrics row, the record of zero length.
    # The summary keeps its floor of one hour, draws no end-of-run rule at the
    # left frame, and renders.
    mktempdir() do dir
        fixture(dir, [(0, 5)])
        for component in ("emitter", "receiver")
            component_event(dir, 0, component, "stop")
        end
        ctx, _ = context(dir)
        @test ctx.x_end == 0.0
        PlotTheme.figure_scope() do
            fig = MissionFigures.summary_figure(ctx)
            @test all(
                block.limits[][1][2] ≈ 1.0 for block in fig.content if block isa Makie.Axis
            )
            @test isempty(run_end_rules(fig)) && !("End of run" in legend_labels(fig))
        end
        paths = with_logger(NullLogger()) do
            MissionFigures.generate_mission_plots(dir)
        end
        @test any(endswith("mission_summary_global.png"), paths) && all(isfile, paths)
    end

    # The summary renders from the extended frame.
    mktempdir() do dir
        halted(dir)
        paths = with_logger(NullLogger()) do
            MissionFigures.generate_mission_plots(dir)
        end
        @test any(endswith("mission_summary_global.png"), paths) && all(isfile, paths)
    end
end

@testset "Mission summary tick spacing" begin
    # At most eleven day labels: daily up to 10 days, then 2, 5, 10, 20, 30,
    # 60-day steps, 120 days beyond 600.
    step_days(d) = MissionFigures.summary_tick_step_hours(Float64(d)) / 24
    @test step_days(7) == 1 && step_days(10) == 1
    @test step_days(12) == 2 && step_days(30) == 5 && step_days(45) == 5
    @test step_days(60) == 10 && step_days(200) == 20 && step_days(365) == 60
    @test step_days(1000) == 120
    @test all(d / step_days(d) <= 10 for d in 1:600)
end

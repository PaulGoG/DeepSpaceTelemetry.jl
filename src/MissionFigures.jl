"""
    MissionFigures

The figure products of a run: the mission summary, the per-contact session
figures, and the batch-state raster, composed at the standard layout of
[`PlotTheme`](@ref) from the metrics profile, the event logs, and the
batch-state timeline of the run directory.
"""
module MissionFigures

using ..TelemetryCore: TelemetryCore
using ..ChannelEffects: ChannelEffects
using ..Metrology: Metrology
using ..PlotTheme
using CairoMakie:
    Axis,
    Figure,
    LineElement,
    Linestyle,
    MarkerElement,
    PolyElement,
    VLines,
    band!,
    cgrad,
    heatmap!,
    hidespines!,
    hidexdecorations!,
    lines!,
    linkxaxes!,
    scatter!,
    stairs!,
    text!,
    translate!,
    hlines!,
    vlines!,
    vspan!,
    with_theme,
    xlims!,
    ylims!
using DataFrames: DataFrames, DataFrame, nrow
using Dates: Dates, DateTime, Hour, Millisecond, Minute, Second
using Unicode: graphemes

"""
    hours_since(t::DateTime, t0::DateTime) -> Float64

Elapsed mission hours from `t0` to `t`, the time coordinate of the figures.
"""
hours_since(t::DateTime, t0::DateTime) = Float64((t - t0).value) / TelemetryCore.MS_PER_HOUR

"""
    PlotContext

Per-run inputs shared by the mission summary and the session figures: the
metrics frame with its elapsed-hour axis, the mission epoch, the end of the
run on that axis, the visibility and link models, the disruption, component-outage,
low-latency and event-marker spans in plot coordinates, and the loss-panel
policy. Built once by [`plot_context`](@ref).
"""
struct PlotContext
    run_dir::String
    df::DataFrame
    df_x::Vector{Float64}
    t_start::DateTime
    x_end::Float64                              # end of the run [h since t_start]
    vis_model::TelemetryCore.VisibilityModel
    link_model::ChannelEffects.LinkModel
    disruption_spans::Vector{NTuple{3,Float64}} # (blackout start, blackout end, recovery end)
    outage_spans::Vector{NTuple{2,Float64}}     # component down → restart (or run end)
    scheduled_gap_spans::Vector{NTuple{2,Float64}} # SCHEDULED gap_start → gap_end
    recorder_spans::Vector{NTuple{2,Float64}}   # RECORDER gap_start → gap_end (or generation end)
    recorder_capacity::Float64                  # batches; NaN when never reached
    low_latency_spans::Vector{NTuple{2,Float64}} # low-latency periods, scheduled and triggered
    marker_times::Vector{Float64}               # declared event markers [h since t_start]
    has_loss_cols::Bool
    show_lost_panel::Bool
end

"""
Fraction of the plotted time range below which two recorder-full spans are
drawn as one band ([`coalesce_spans`](@ref)).
"""
const SPAN_COALESCE_FRACTION = 0.005

"""
Fraction of the plotted time range below which a shaded span is widened about its center
to that width ([`shade_spans!`](@ref)): a 15-minute generation gap on a seven-day axis
would otherwise collapse to a line, unlike the band its legend entry shows.
"""
const SPAN_MIN_VISIBLE_FRACTION = 0.006

"""
Line style of the end-of-run rule ([`mark_run_end!`](@ref)): a long dash, which no
event marker (solid) and no edge of a shaded window (dashed, dotted, dash-dotted,
dash-dot-dotted) carries.
"""
const RUN_END_LINESTYLE = Linestyle([0.0, 8.0, 11.0])

"""
Share of the buffer axis of the mission summary up to which the guide of the
recorder capacity is drawn ([`summary_figure`](@ref)): a level above it would
lie on the frame or beyond it.
"""
const CAPACITY_GUIDE_REACH = 0.95

"""
    coalesce_spans(spans, min_gap::Real) -> Vector{NTuple{2,Float64}}

`spans` (`(start, stop)` pairs in hours, any order) sorted by start and
merged wherever the interval from one span's stop to the next span's start
is below `min_gap`. A recorder toggling at capacity on a weak link opens a
gap per transmitted batch; at mission scale the boundary lines of those
gaps would tile the panel.
"""
function coalesce_spans(spans, min_gap::Real)
    merged = NTuple{2,Float64}[]
    for (a, b) in sort(collect(NTuple{2,Float64}, spans); by = first)
        if !isempty(merged) && a - merged[end][2] < min_gap
            merged[end] = (merged[end][1], max(merged[end][2], b))
        else
            push!(merged, (a, b))
        end
    end
    return merged
end

"""
    generation_gap_spans(run_dir, t_start, x_end, tag) -> Vector{NTuple{2,Float64}}

Generation-gap windows from the emitter's `events_tx.csv`: `gap_start` /
`gap_end` pairs whose `Batch` column equals `tag` (`SCHEDULED` for planned
gaps, `RECORDER` for recorder overflows, `STREAM` for outages recorded by
the supervisor), in hours since `t_start`; an unclosed gap ends at `x_end`.
"""
function generation_gap_spans(
    run_dir::String,
    t_start::DateTime,
    x_end::Float64,
    tag::String,
)
    spans = NTuple{2,Float64}[]
    path = joinpath(run_dir, "events_tx.csv")
    isfile(path) || return spans
    events = TelemetryCore.read_table(path)
    isempty(events) && return spans
    open_start = nothing
    for r in eachrow(events)
        String(r.Batch) == tag || continue
        if r.Event == "gap_start"
            open_start = DateTime(r.SimTime)
        elseif r.Event == "gap_end" && open_start !== nothing
            push!(
                spans,
                (
                    hours_since(open_start, t_start),
                    hours_since(DateTime(r.SimTime), t_start),
                ),
            )
            open_start = nothing
        end
    end
    open_start === nothing || push!(spans, (hours_since(open_start, t_start), x_end))
    return spans
end

"""
    component_outage_spans(run_dir, t_start, x_end) -> Vector{NTuple{2,Float64}}

Component-outage windows from the supervisor's `component_events.csv`: each
`down` opens a window closed by the next `restart` of the same component,
or by the end of the run `x_end` [h]. Empty when the record is absent.
"""
function component_outage_spans(run_dir::String, t_start::DateTime, x_end::Float64)
    spans = NTuple{2,Float64}[]
    path = joinpath(run_dir, "component_events.csv")
    isfile(path) || return spans
    events = TelemetryCore.read_table(path)
    open_down = Dict{String,DateTime}()
    for r in eachrow(events)
        comp = String(r.Component)
        if r.Event == "down"
            open_down[comp] = r.SimTime
        elseif r.Event == "restart" && haskey(open_down, comp)
            push!(
                spans,
                (
                    hours_since(pop!(open_down, comp), t_start),
                    hours_since(r.SimTime, t_start),
                ),
            )
        end
    end
    for (_, t_down) in open_down
        push!(spans, (hours_since(t_down, t_start), x_end))
    end
    return spans
end

"""
    plot_context(run_dir::String, df::DataFrame, cfg::AbstractDict) -> PlotContext

Assembles the [`PlotContext`](@ref) of a run from its metrics frame and its
configuration snapshot. The time axis is anchored at `start_sim_time`, so
day ticks and disruption shading sit on mission-day boundaries; a snapshot
without a parsable `start_sim_time` falls back to the first metrics row. A
malformed disruption section warns and yields an empty timeline, and the
post-processing continues.

The axis ends at the end of the run ([`Metrology.run_end`](@ref)), not at the
last metrics row. The profile is written on change, so its last values stand
until the receiver's record ends ([`Metrology.receiver_end`](@ref)): when that
instant follows the last row, the frame of the figures carries a copy of the
last row at it, never beyond the end of the run. Open recorder overflows close
at the end of generation ([`Metrology.generation_end`](@ref)), the other open
spans at the end of the run. The profile on disk is not changed. When the end
of the run cannot be determined from the run directory, the figures end at the
last metrics row, with a warning. A run whose snapshot records a producer
version below 3.4.0 (`provenance.platform.package_version`), which writes no
`stop` rows, ends at the last metrics row without a warning, as in 3.4.0.
"""
function plot_context(run_dir::String, df::DataFrame, cfg::AbstractDict)
    vis_model = TelemetryCore.visibility_model(cfg)
    sim = get(cfg, "simulation", Dict{String,Any}())
    disruptions = try
        haskey(sim, "start_sim_time") ?
        ChannelEffects.build_disruption_timeline(cfg, DateTime(sim["start_sim_time"])) :
        ChannelEffects.DisruptionTimeline()
    catch e
        @warn "[POST] Could not parse disruption events from the run snapshot; plotting without disruption shading." exception =
            e
        ChannelEffects.DisruptionTimeline()
    end
    start_text = string(get(sim, "start_sim_time", ""))
    sim_start = tryparse(DateTime, start_text)
    sim_start === nothing &&
        @warn "[POST] start_sim_time \"$start_text\" of the run snapshot is not an ISO-8601 datetime; anchoring the time axis at the first metrics row."
    t_start = something(sim_start, df.SimTime[1])
    provenance = get(cfg, "provenance", Dict{String,Any}())
    platform = get(provenance, "platform", Dict{String,Any}())
    producer = tryparse(VersionNumber, string(get(platform, "package_version", "")))
    t_last = DateTime(df.SimTime[end])
    t_run, t_gen, t_rec = if producer !== nothing && producer < v"3.4.0"
        # No stop rows before 3.4.0: the axis ends at the last metrics row.
        (t_last, t_last, t_last)
    else
        try
            (
                Metrology.run_end(run_dir),
                Metrology.generation_end(run_dir),
                Metrology.receiver_end(run_dir),
            )
        catch e
            e isa InterruptException && rethrow()
            @warn "[POST] The end of the run could not be determined from the run directory; the figures end at the last metrics row." exception =
                e
            (t_last, t_last, t_last)
        end
    end
    # Hold row: the last recorded values stand until the receiver's record ends.
    frame = df
    if t_rec > df.SimTime[end]
        hold = df[end:end, :]
        hold.SimTime[1] = min(t_rec, t_run)
        frame = vcat(df, hold)
    end
    df_x = [hours_since(t, t_start) for t in frame.SimTime]
    x_end = max(hours_since(t_run, t_start), df_x[end])
    disruption_spans = [
        (
            hours_since(ev.start_time, t_start),
            hours_since(ev.blackout_end, t_start),
            hours_since(ev.recovery_end, t_start),
        ) for ev in disruptions.events
    ]
    has_loss_cols = hasproperty(df, :Lost_Count)
    any_lost = has_loss_cols && maximum(df.Lost_Count) > 0
    # The Lost strip is drawn whenever the loss channel was enabled, empty or
    # not, and for legacy runs that recorded losses without a config snapshot.
    loss_enabled = Bool(get(get(cfg, "packet_loss", Dict{String,Any}()), "enabled", false))
    recorder_spans = generation_gap_spans(
        run_dir,
        t_start,
        min(hours_since(t_gen, t_start), x_end),
        "RECORDER",
    )
    filter!(s -> s[1] < s[2], recorder_spans)
    recorder_capacity =
        isempty(recorder_spans) ? NaN :
        try
            Float64(TelemetryCore.onboard_capacity(cfg).batches)
        catch e
            @warn "[POST] Could not derive the recorder capacity from the run snapshot." exception =
                e
            NaN
        end
    return PlotContext(
        run_dir,
        frame,
        df_x,
        t_start,
        x_end,
        vis_model,
        ChannelEffects.LinkModel(vis_model, disruptions),
        disruption_spans,
        component_outage_spans(run_dir, t_start, x_end),
        generation_gap_spans(run_dir, t_start, x_end, "SCHEDULED"),
        recorder_spans,
        recorder_capacity,
        low_latency_spans(vis_model, t_start, x_end),
        marker_times(run_dir, t_start),
        has_loss_cols,
        (loss_enabled && has_loss_cols) || any_lost,
    )
end

"""
    low_latency_spans(model::TelemetryCore.VisibilityModel, t_start, x_end) -> Vector{NTuple{2,Float64}}

Low-latency periods of the run, scheduled ones and those triggered by an
event marker, as `(start, stop)` pairs in hours since `t_start` for the
periods overlapping `[0, x_end]`, unclipped (the shading clamps them).
Empty when `contacts.low_latency_enabled` is unset.
"""
function low_latency_spans(
    model::TelemetryCore.VisibilityModel,
    t_start::DateTime,
    x_end::Float64,
)
    t_end = t_start + Second(round(Int, 3600 * max(x_end, 0.0)))
    return [
        (hours_since(w.start, t_start), hours_since(w.stop, t_start)) for
        w in TelemetryCore.contact_windows(model, t_start, t_end) if w.low_latency
    ]
end

"""
    marker_times(run_dir::String, t_start::DateTime) -> Vector{Float64}

Declared event markers of the run, in hours since `t_start`, from its
`markers.csv` ([`TelemetryCore.load_markers`](@ref)). Empty when the run
declared none or predates the marker record.
"""
function marker_times(run_dir::String, t_start::DateTime)
    return [hours_since(m.time, t_start) for m in TelemetryCore.load_markers(run_dir)]
end

"""
    mark_events!(ax, x_lo, x_hi, times; style)

Draws one upright rule per declared event marker within the plotted range
onto `ax`, in [`PlotTheme.COLOR_MARKER`](@ref) at the guide line width of
`style`, behind the data. The rule is solid, a style no shaded window uses
for its edges, so a marker does not read as an event boundary.
"""
function mark_events!(
    ax,
    x_lo::Float64,
    x_hi::Float64,
    times;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
)
    for x_marker in times
        x_lo <= x_marker <= x_hi || continue
        l = vlines!(
            ax,
            [x_marker],
            color = (PlotTheme.COLOR_MARKER, 0.6),
            linewidth = style.linewidth_guide,
        )
        translate!(l, 0, 0, -97)
    end
    return ax
end

"""
    mark_run_end!(ax, x_end; style)

Draws the end of the run onto `ax`: one upright rule at `x_end` [h since the
mission epoch] in [`PlotTheme.COLOR_RUN_END`](@ref), long-dashed
([`RUN_END_LINESTYLE`](@ref)), at the guide line width of `style`, behind
the data. [`decorate_axis!`](@ref) draws it on an axis that runs on past
the end of the record.
"""
function mark_run_end!(
    ax,
    x_end::Float64;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
)
    l = vlines!(
        ax,
        [x_end],
        color = (PlotTheme.COLOR_RUN_END, 0.7),
        linestyle = RUN_END_LINESTYLE,
        linewidth = style.linewidth_guide,
    )
    translate!(l, 0, 0, -97)
    return ax
end

"""
    run_end_inside(x_lo, x_hi, clip) -> Bool

Whether the end of the record `clip` lies strictly inside the axis
`[x_lo, x_hi]`. On this one condition [`decorate_axis!`](@ref) draws the
end-of-run rule, [`event_legend_flags`](@ref) lists it,
[`shade_spans!`](@ref) leaves it the closing edge of a window, and the
figures count it among the positions that an in-axis label avoids.
"""
run_end_inside(x_lo::Real, x_hi::Real, clip::Real) = x_lo < clip < x_hi

"""
    spans_overlap(spans, x_lo, x_hi, lo, hi) -> Bool

`true` when the phase `[s[lo], s[hi]]` of any span has a part of positive
length inside the plotted window `[x_lo, x_hi]`, the condition under which
[`shade_disruptions!`](@ref) draws it. Legends must only advertise what
their own figure draws, so blackout (`lo = 1, hi = 2`) and recovery-ramp
(`lo = 2, hi = 3`) phases are gated independently, and a ramp of zero
length (`recovery_hours = 0`) is not listed.
"""
spans_overlap(spans, x_lo::Float64, x_hi::Float64, lo::Int, hi::Int) =
    any(s -> max(s[lo], x_lo) < min(s[hi], x_hi), spans)

"""
    widened_span(span, x_lo, x_hi) -> NTuple{2,Float64}

The band [`shade_spans!`](@ref) draws for the `(start, stop)` pair `span` on
the plotted range `[x_lo, x_hi]`, before clamping: the span itself, or, when
it is narrower than [`SPAN_MIN_VISIBLE_FRACTION`](@ref) of the range, that
width about its center.
"""
function widened_span(span, x_lo::Float64, x_hi::Float64)
    o0, o1 = span
    min_width = SPAN_MIN_VISIBLE_FRACTION * (x_hi - x_lo)
    o1 - o0 < min_width || return (o0, o1)
    center = (o0 + o1) / 2
    return (center - min_width / 2, center + min_width / 2)
end

"""
    spans_visible(spans, x_lo, x_hi; clip = x_hi) -> Bool

`true` when [`shade_spans!`](@ref) with the same arguments draws a band for
any of `spans`: the widened span ([`widened_span`](@ref)), clamped to the
axis `[x_lo, x_hi]` and to `clip`, is not empty. It gates the legend entries
of the windows that function shades, so that a legend lists exactly the
bands of its figure. A span of zero length at the edge of the range, such
as the failure at which the `abort` policy stops the clock, is drawn and
therefore listed; [`spans_overlap`](@ref) would leave it out.
"""
function spans_visible(spans, x_lo::Float64, x_hi::Float64; clip::Float64 = x_hi)
    x_stop = min(x_hi, clip)
    return any(spans) do span
        o0, o1 = widened_span(span, x_lo, x_hi)
        max(o0, x_lo) < min(o1, x_stop)
    end
end

"""
    shade_spans!(ax, x_lo, x_hi, spans; color, edgecolor, linestyle, style, clip = x_hi)

Shades `(start, stop)` spans onto `ax`, clamped to the plotted range: a wash
of `color` with same-hue edge lines (`edgecolor`, `linestyle`) at the guide
line width of `style`, pushed behind the data. A span narrower than
[`SPAN_MIN_VISIBLE_FRACTION`](@ref) of the plotted range is widened about its
center to that width so it remains a visible band ([`widened_span`](@ref)).
Nothing is drawn beyond `clip`: a figure whose record ends inside its axis
passes the end of the record, and the minimum width stays that of the axis.
An edge at `clip` itself, where `clip` lies inside the axis
([`run_end_inside`](@ref)), is left to the end-of-run rule that
[`decorate_axis!`](@ref) draws there; a caller that shades on its own draws
that rule itself ([`mark_run_end!`](@ref)).
The defaults are the component-outage styling
([`PlotTheme.COLOR_OUTAGE`](@ref), dotted edges); the generation-gap,
recorder-full, and low-latency washes pass their own.
"""
function shade_spans!(
    ax,
    x_lo::Float64,
    x_hi::Float64,
    spans;
    color = (PlotTheme.COLOR_OUTAGE, 0.10),
    edgecolor = (PlotTheme.COLOR_OUTAGE, 0.5),
    linestyle = :dot,
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    clip::Float64 = x_hi,
)
    x_stop = min(x_hi, clip)
    # Where the end-of-run rule stands (`decorate_axis!`), it is the closing
    # edge of the windows that end with the record.
    run_end_rule = run_end_inside(x_lo, x_hi, clip)
    for span in spans
        o0, o1 = widened_span(span, x_lo, x_hi)
        o0c, o1c = max(o0, x_lo), min(o1, x_stop)
        o0c < o1c || continue
        v = vspan!(ax, o0c, o1c, color = color)
        translate!(v, 0, 0, -99)
        for x_edge in (o0, o1)
            run_end_rule && x_edge == x_stop && continue
            if x_lo <= x_edge <= x_stop
                l = vlines!(
                    ax,
                    [x_edge],
                    color = edgecolor,
                    linestyle = linestyle,
                    linewidth = style.linewidth_guide,
                )
                translate!(l, 0, 0, -98)
            end
        end
    end
    return ax
end

"""
    drawn_recorder_spans(ctx::PlotContext, x_lo, x_hi) -> Vector{NTuple{2,Float64}}

The recorder overflows of `ctx` as drawn on the plotted range
`[x_lo, x_hi]`: spans closer than [`SPAN_COALESCE_FRACTION`](@ref) of the
range merged into one band ([`coalesce_spans`](@ref)).
"""
drawn_recorder_spans(ctx::PlotContext, x_lo::Float64, x_hi::Float64) =
    coalesce_spans(ctx.recorder_spans, SPAN_COALESCE_FRACTION * (x_hi - x_lo))

"""
    shade_generation_gaps!(ax, x_lo, x_hi, ctx::PlotContext; style, clip = x_hi)

Scheduled generation gaps (onboard-family color, dash-dot edges) and
recorder overflows (loss color, dash-dot edges) behind the data of `ax`,
edge lines at the guide line width of `style`. Recorder overflows closer
than [`SPAN_COALESCE_FRACTION`](@ref) of the plotted range are drawn as one
band ([`drawn_recorder_spans`](@ref)). The windows are clipped at `clip` as
[`shade_spans!`](@ref) clips them, the closing edge at the end of the record
included.
"""
function shade_generation_gaps!(
    ax,
    x_lo::Float64,
    x_hi::Float64,
    ctx::PlotContext;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    clip::Float64 = x_hi,
)
    shade_spans!(
        ax,
        x_lo,
        x_hi,
        ctx.scheduled_gap_spans;
        color = (PlotTheme.COLOR_ONBOARD, 0.25),
        edgecolor = (PlotTheme.COLOR_ONBOARD, 0.9),
        linestyle = :dashdot,
        style = style,
        clip = clip,
    )
    shade_spans!(
        ax,
        x_lo,
        x_hi,
        drawn_recorder_spans(ctx, x_lo, x_hi);
        color = (PlotTheme.COLOR_LOST, 0.12),
        edgecolor = (PlotTheme.COLOR_LOST, 0.9),
        linestyle = :dashdot,
        style = style,
        clip = clip,
    )
    return ax
end

"""
    shade_low_latency!(ax, x_lo, x_hi, ctx::PlotContext; style, clip = x_hi)

Low-latency periods behind the data of `ax`: a low-alpha wash in the
capacity color with dash-dot-dot edges of the same hue. A period is a
contact at a fraction of peak capacity, so the wash sits under the capacity
curve. The windows are clipped at `clip` as [`shade_spans!`](@ref) clips them,
the closing edge at the end of the record included.
"""
function shade_low_latency!(
    ax,
    x_lo::Float64,
    x_hi::Float64,
    ctx::PlotContext;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    clip::Float64 = x_hi,
)
    shade_spans!(
        ax,
        x_lo,
        x_hi,
        ctx.low_latency_spans;
        color = (PlotTheme.COLOR_BANDWIDTH, 0.12),
        edgecolor = (PlotTheme.COLOR_BANDWIDTH, 0.7),
        linestyle = :dashdotdot,
        style = style,
        clip = clip,
    )
    return ax
end

"""
    shade_disruptions!(ax, x_lo, x_hi, disruption_spans; style, run_end_rule = false)

Shades every disruption event onto `ax`, clamped to the plotted range: a
uniform wash over the blackout, fading linearly to zero alpha across the
recovery ramp as the capacity does, and dashed same-hue lines at the guide
line width of `style` at event start and full recovery, for an event with a
part of positive length inside the range: one that only touches an end of it
leaves no rule. With `run_end_rule` the end-of-run rule stands at `x_hi`
([`decorate_axis!`](@ref)) and is the closing edge of a recovery that ends
there. The shading lies behind the data on every panel but above z = -100,
where the white background of a twin axis would cover it.
"""
function shade_disruptions!(
    ax,
    x_lo::Float64,
    x_hi::Float64,
    disruption_spans;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    run_end_rule::Bool = false,
)
    for (b0, b1, r1) in disruption_spans
        b0c, b1c = max(b0, x_lo), min(b1, x_hi)
        if b0c < b1c
            v = vspan!(ax, b0c, b1c, color = (PlotTheme.COLOR_DISRUPTION, 0.18))
            translate!(v, 0, 0, -99)
        end
        r0c, r1c = max(b1, x_lo), min(r1, x_hi)
        if r0c < r1c
            edges = collect(range(r0c, r1c, length = 25))
            for k in 1:(length(edges)-1)
                mid = (edges[k] + edges[k+1]) / 2
                fade = 0.18 * (1.0 - (mid - b1) / (r1 - b1))
                v = vspan!(
                    ax,
                    edges[k],
                    edges[k+1],
                    color = (PlotTheme.COLOR_DISRUPTION, fade),
                )
                translate!(v, 0, 0, -99)
            end
        end
        # No rule for an event that only touches an end of the range, and
        # none under the end-of-run rule, which closes a recovery that ends
        # with the record.
        max(b0, x_lo) < min(r1, x_hi) || continue
        for x_edge in (b0, r1)
            run_end_rule && x_edge == x_hi && continue
            if x_lo <= x_edge <= x_hi
                l = vlines!(
                    ax,
                    [x_edge],
                    color = (PlotTheme.COLOR_DISRUPTION, 0.55),
                    linestyle = :dash,
                    linewidth = style.linewidth_guide,
                )
                translate!(l, 0, 0, -98)
            end
        end
    end
    return ax
end

"""
    decorate_axis!(ax, x_lo, x_hi, ctx::PlotContext; style, low_latency::Bool, clip = x_hi)

The event layers of a time axis over `[x_lo, x_hi]`, in drawing order: the
disruptions ([`shade_disruptions!`](@ref)), the component outages
([`shade_spans!`](@ref)), the generation gaps
([`shade_generation_gaps!`](@ref)), with `low_latency` the low-latency
periods ([`shade_low_latency!`](@ref)), the event markers
([`mark_events!`](@ref)), and, where `clip` lies inside the axis, the
end-of-run rule at `clip` ([`mark_run_end!`](@ref)). Nothing else is drawn
beyond `clip`, the end of the record on an axis that runs on past it; the
minimum band width is that of the axis. [`event_legend_flags`](@ref) gates
the legend with the same arguments.
"""
function decorate_axis!(
    ax,
    x_lo::Float64,
    x_hi::Float64,
    ctx::PlotContext;
    style::PlotTheme.PlotStyle,
    low_latency::Bool,
    clip::Float64 = x_hi,
)
    x_stop = min(x_hi, clip)
    shade_disruptions!(
        ax,
        x_lo,
        x_stop,
        ctx.disruption_spans;
        style,
        run_end_rule = run_end_inside(x_lo, x_hi, clip),
    )
    shade_spans!(ax, x_lo, x_hi, ctx.outage_spans; style, clip)
    shade_generation_gaps!(ax, x_lo, x_hi, ctx; style, clip)
    low_latency && shade_low_latency!(ax, x_lo, x_hi, ctx; style, clip)
    mark_events!(ax, x_lo, x_stop, ctx.marker_times; style)
    run_end_inside(x_lo, x_hi, clip) && mark_run_end!(ax, clip; style)
    return ax
end

"""
    event_legend_flags(ctx::PlotContext, x_lo, x_hi; low_latency::Bool, clip = x_hi) -> NamedTuple

The gates of the event entries of a figure's legend
([`figure_legend_entries`](@ref)) for an axis decorated by
[`decorate_axis!`](@ref) with the same arguments: `blackout`, `ramp`,
`outage`, `scheduled_gap`, `recorder`, `low_latency`, `marker` and `run_end`, each
`true` when that function draws the window or a marker. The blackout and
the recovery ramp are drawn as they stand ([`spans_overlap`](@ref) up to
`clip`), the other windows at their minimum width
([`spans_visible`](@ref)). `run_end` holds where `clip` lies inside the axis, the
condition of the end-of-run rule.
"""
function event_legend_flags(
    ctx::PlotContext,
    x_lo::Float64,
    x_hi::Float64;
    low_latency::Bool,
    clip::Float64 = x_hi,
)
    x_stop = min(x_hi, clip)
    return (
        blackout = spans_overlap(ctx.disruption_spans, x_lo, x_stop, 1, 2),
        ramp = spans_overlap(ctx.disruption_spans, x_lo, x_stop, 2, 3),
        outage = spans_visible(ctx.outage_spans, x_lo, x_hi; clip),
        scheduled_gap = spans_visible(ctx.scheduled_gap_spans, x_lo, x_hi; clip),
        recorder = spans_visible(drawn_recorder_spans(ctx, x_lo, x_hi), x_lo, x_hi; clip),
        low_latency = low_latency && spans_visible(ctx.low_latency_spans, x_lo, x_hi; clip),
        marker = any(x -> x_lo <= x <= x_stop, ctx.marker_times),
        run_end = run_end_inside(x_lo, x_hi, clip),
    )
end

# Legend rows of the shaded windows, in legend order: the gating keyword of
# figure_legend_entries, the hue, the fill and edge alphas, and the line style of
# the window's edge lines, which keeps blackout, ramp, and outage apart in
# grayscale.
const EVENT_WINDOWS = (
    (:blackout, PlotTheme.COLOR_DISRUPTION, 0.18, 0.55, :dash, "Blackout"),
    (:ramp, PlotTheme.COLOR_DISRUPTION, 0.08, 0.55, :dash, "Recovery ramp"),
    (:outage, PlotTheme.COLOR_OUTAGE, 0.10, 0.5, :dot, "Component outage"),
    (:scheduled_gap, PlotTheme.COLOR_ONBOARD, 0.25, 0.9, :dashdot, "Generation gap"),
    (:recorder, PlotTheme.COLOR_LOST, 0.12, 0.9, :dashdot, "Recorder full"),
    (:low_latency, PlotTheme.COLOR_BANDWIDTH, 0.12, 0.7, :dashdotdot, "Low-latency period"),
)

"""
    figure_legend_entries(; degraded, blackout, ramp, lost, outage = false, …) -> Vector{Tuple{String,Vector{Any},Vector{String}}}

The `Link`, `Received`, and `Events` families of a figure's legend, each a
`(title, elements, labels)` tuple for [`PlotTheme.figure_legend!`](@ref),
holding only what the figure draws. `degraded` swaps the capacity entry for
the nominal/effective pair; `blackout`, `ramp`, `outage`, `scheduled_gap`,
`recorder`, `low_latency`, `marker`, and `run_end` gate their entries;
`recorder_capacity` gates the guide of the recorder capacity, which only the
mission summary draws; `daily_mean`
marks the capacity labels as daily means; `lost` is `:strip` (summary
stairs and marks), `:marks` (session ✕ pins), or `:none`. Band+stair series
get composite fill+edge patches, and labels name the series only
(`Total (live + archive)` under `Received`).
"""
function figure_legend_entries(;
    degraded::Bool,
    blackout::Bool,
    ramp::Bool,
    lost::Symbol,
    outage::Bool = false,
    scheduled_gap::Bool = false,
    recorder::Bool = false,
    low_latency::Bool = false,
    marker::Bool = false,
    recorder_capacity::Bool = false,
    run_end::Bool = false,
    daily_mean::Bool = false,
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
)
    capacity_suffix = daily_mean ? ", daily mean" : ""
    link_elems = Any[]
    link_labels = String[]
    received_elems = Any[]
    received_labels = String[]
    event_elems = Any[]
    event_labels = String[]
    if degraded
        push!(
            link_elems,
            LineElement(
                color = (PlotTheme.COLOR_BANDWIDTH, 0.5),
                linewidth = style.linewidth,
                linestyle = :dot,
            ),
        )
        push!(link_labels, "Nominal capacity" * capacity_suffix)
        push!(
            link_elems,
            LineElement(color = PlotTheme.COLOR_BANDWIDTH, linewidth = style.linewidth),
        )
        push!(link_labels, "Effective capacity" * capacity_suffix)
    else
        push!(
            link_elems,
            LineElement(color = PlotTheme.COLOR_BANDWIDTH, linewidth = style.linewidth),
        )
        push!(link_labels, "Link capacity" * capacity_suffix)
    end
    push!(
        link_elems,
        LineElement(
            color = PlotTheme.COLOR_ONBOARD,
            linewidth = style.linewidth,
            linestyle = :dash,
        ),
    )
    push!(link_labels, "Onboard buffer")
    if recorder_capacity
        push!(
            link_elems,
            LineElement(
                color = PlotTheme.COLOR_ONBOARD,
                linewidth = style.linewidth_guide,
                linestyle = :dot,
            ),
        )
        push!(link_labels, "Recorder capacity")
    end
    push!(
        received_elems,
        PolyElement(
            color = (PlotTheme.COLOR_LIVE, PlotTheme.FILL_ALPHA),
            strokecolor = PlotTheme.COLOR_LIVE,
            strokewidth = style.linewidth_edge,
        ),
    )
    push!(received_labels, "Total (live + archive)")
    push!(
        received_elems,
        PolyElement(
            color = (PlotTheme.COLOR_ARCHIVE, PlotTheme.FILL_ALPHA),
            strokecolor = PlotTheme.COLOR_ARCHIVE,
            strokewidth = style.linewidth_edge,
        ),
    )
    push!(received_labels, "Archive (LIFO)")
    lost_mark = MarkerElement(
        marker = :xcross,
        color = PlotTheme.COLOR_LOST,
        markersize = style.markersize,
        strokewidth = 0,
    )
    if lost === :strip
        push!(
            received_elems,
            [
                LineElement(color = PlotTheme.COLOR_LOST, linewidth = style.linewidth),
                lost_mark,
            ],
        )
        push!(received_labels, "Lost")
    elseif lost === :marks
        push!(received_elems, lost_mark)
        push!(received_labels, "Lost")
    end
    flags = (; blackout, ramp, outage, scheduled_gap, recorder, low_latency)
    for (key, color, fill_alpha, edge_alpha, linestyle, label) in EVENT_WINDOWS
        getfield(flags, key) || continue
        push!(
            event_elems,
            shading_patch((color, fill_alpha), (color, edge_alpha), linestyle, style),
        )
        push!(event_labels, label)
    end
    if marker
        push!(
            event_elems,
            LineElement(
                color = (PlotTheme.COLOR_MARKER, 0.6),
                linewidth = style.linewidth_guide,
            ),
        )
        push!(event_labels, "Event marker")
    end
    if run_end
        push!(
            event_elems,
            LineElement(
                color = (PlotTheme.COLOR_RUN_END, 0.7),
                linestyle = RUN_END_LINESTYLE,
                linewidth = style.linewidth_guide,
            ),
        )
        push!(event_labels, "End of run")
    end
    return [
        ("Link", link_elems, link_labels),
        ("Received", received_elems, received_labels),
        ("Events", event_elems, event_labels),
    ]
end

"""
    add_figure_legend!(fig; degraded, blackout, ramp, lost, outage = false, …) -> fig

One frameless horizontal legend strip above the panels of `fig`, carrying the
entry families [`figure_legend_entries`](@ref) builds from the same keywords,
placed and fitted to the figure width by [`PlotTheme.figure_legend!`](@ref).
"""
function add_figure_legend!(
    fig;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    kwargs...,
)
    PlotTheme.figure_legend!(fig, style, figure_legend_entries(; style = style, kwargs...))
    return fig
end

"""
    shading_patch(fill, edge, linestyle::Symbol, style::PlotTheme.PlotStyle) -> Vector

Legend entry of a shaded event window: the fill patch under a line in the
color and line style of the window's edge lines, at the guide line width
of `style`.
"""
shading_patch(fill, edge, linestyle::Symbol, style::PlotTheme.PlotStyle) = [
    PolyElement(color = fill),
    LineElement(color = edge, linestyle = linestyle, linewidth = style.linewidth_guide),
]

"""
    drawn_rules(ax) -> Vector{Float64}

The x positions [h since the mission epoch] of the upright rules drawn on
`ax`: the edges of the event windows, the event markers and the end-of-run
rule that [`decorate_axis!`](@ref) left there. In-axis annotations are
placed against these positions ([`PlotTheme.annotation_slot`](@ref)), so
that a text keeps clear of the rules of its own axis and gives way to no
rule that the axis does not show.
"""
drawn_rules(ax) =
    Float64[x for plot in ax.scene.plots if plot isa VLines for x in plot[1][]]

"""
Width reserved for the y tick labels of every stacked panel at the standard layout
[Makie units], four digits at the tick size, so the y-labels of stacked panels align.
"""
const TICK_LABEL_SPACE = 70

"""
    summary_tick_step_hours(total_days) -> Float64

Day-tick spacing of the mission summary [h]: the smallest step of 1, 2, 5,
10, 20, 30, or 60 days that places at most eleven `Day n` labels on the
axis (the labels touch beyond that at the design width), 120 days beyond.
"""
function summary_tick_step_hours(total_days::Float64)
    for step in (1, 2, 5, 10, 20, 30, 60)
        total_days / step <= 10 && return 24.0 * step
    end
    return 24.0 * 120
end

"""
    mission_time_ticks(span_hours::Float64) -> (values, labels, axis_label)

Tick positions [h], tick labels, and axis label of a mission-time axis
spanning `span_hours`: `Day n` labels at the spacing of
[`summary_tick_step_hours`](@ref) from two days on; below that, where a
day axis would carry one or two labels, whole hours at a step of 6 h (3 h
up to one day, 1 h up to 8 h) with the unit in the axis label.
"""
function mission_time_ticks(span_hours::Float64)
    if span_hours >= 48.0
        values = collect(0.0:summary_tick_step_hours(span_hours/24.0):span_hours)
        return values, ["Day $(Int(floor(v / 24)))" for v in values], "Mission time"
    end
    step = span_hours > 24.0 ? 6.0 : span_hours > 8.0 ? 3.0 : 1.0
    values = collect(0.0:step:span_hours)
    return values, [string(Int(v)) for v in values], "Mission time [h]"
end

"""
    count_tick_step(y_top::Real) -> Int

Tick step of a batch-count axis reaching `y_top`: the smallest of 1, 2 and 5
times a power of ten that fits at most three steps below `y_top`, so the
labels read as counts (0, 50, 100 rather than 0, 36, 72).
"""
function count_tick_step(y_top::Real)
    for k in 0:12, m in (1, 2, 5)
        step = m * 10^k
        y_top / step <= 3 && return step
    end
    return 5 * 10^12
end

"""
Number of equidistant instants on which the mission summary evaluates the
capacity curves ([`capacity_curves`](@ref)): about one per raster column of
the standard PNG, so a contact edge is drawn within a pixel of its instant.
"""
const SUMMARY_CAPACITY_SAMPLES = 4000

"""
Number of equidistant instants on which a session figure evaluates the
capacity curves ([`capacity_curves`](@ref)).
"""
const SESSION_CAPACITY_SAMPLES = 200

"""
    capacity_curves(vis_model, link_model, t_start, x_lo, x_hi, samples) -> NamedTuple

Nominal and effective link capacity [%] on `samples` equidistant instants
spanning `[x_lo, x_hi]` hours since `t_start`, as
`(hours, nominal, effective)`: the visibility model alone
([`TelemetryCore.get_bandwidth_factor`](@ref)) and the link model with its
disruptions ([`ChannelEffects.effective_bandwidth`](@ref)). The
`Bandwidth_Pct` column of the metrics profile is written on change only;
joined row to row, it would slope across intervals without a row, such as
the start-up before the first pass or a contact gap with the recorder full.
Throws an `ArgumentError` for fewer than two samples.
"""
function capacity_curves(
    vis_model::TelemetryCore.VisibilityModel,
    link_model::ChannelEffects.LinkModel,
    t_start::DateTime,
    x_lo::Real,
    x_hi::Real,
    samples::Integer,
)
    samples >= 2 ||
        throw(ArgumentError("capacity_curves needs at least two samples, got $samples."))
    hours = collect(range(Float64(x_lo), Float64(x_hi), length = samples))
    instants =
        [t_start + Millisecond(round(Int, TelemetryCore.MS_PER_HOUR * h)) for h in hours]
    nominal =
        Float64[100.0 * TelemetryCore.get_bandwidth_factor(vis_model, t) for t in instants]
    effective =
        Float64[100.0 * ChannelEffects.effective_bandwidth(link_model, t) for t in instants]
    return (; hours, nominal, effective)
end

"""
Mission span [days] above which the mission summary draws the capacity as
its mean over each mission day ([`daily_mean_capacity`](@ref)). At the
standard layout a day is then narrower than three line widths, and the
passes drawn one by one merge into a solid block.
"""
const SUMMARY_DAILY_MEAN_DAYS = 120

"""
Instants per mission day on which [`daily_mean_capacity`](@ref) evaluates
the capacity: one per minute, so that a pass whose length drifts by minutes
from day to day gives a mean that drifts with it instead of jumping by
quarter hours.
"""
const DAILY_MEAN_SAMPLES = 1440

"""
    daily_mean_capacity(vis_model, link_model, t_start, x_hi) -> NamedTuple

Nominal and effective link capacity [%] averaged over each mission day of
`[0, x_hi]` hours since `t_start`, as `(hours, nominal, effective)` for a
staircase with `step = :post`: `hours` are the day boundaries `0, 24, …`
closed by `x_hi`, and the value at a boundary is the mean over the day that
begins there (the last value repeats the one before it). A day's mean times
24 h is the contact time of that day at full capacity, which sets the daily
balance against production.
"""
function daily_mean_capacity(
    vis_model::TelemetryCore.VisibilityModel,
    link_model::ChannelEffects.LinkModel,
    t_start::DateTime,
    x_hi::Real,
)
    x_hi > 0 ||
        throw(ArgumentError("daily_mean_capacity needs a positive span, got $x_hi."))
    hours = collect(0.0:24.0:Float64(x_hi))
    hours[end] < x_hi && push!(hours, Float64(x_hi))
    nominal = Float64[]
    effective = Float64[]
    for k in 1:(length(hours)-1)
        samples = max(2, round(Int, DAILY_MEAN_SAMPLES * (hours[k+1] - hours[k]) / 24) + 1)
        day = capacity_curves(vis_model, link_model, t_start, hours[k], hours[k+1], samples)
        push!(nominal, sum(@view day.nominal[1:(end-1)]) / (samples - 1))
        push!(effective, sum(@view day.effective[1:(end-1)]) / (samples - 1))
    end
    push!(nominal, nominal[end])
    push!(effective, effective[end])
    return (; hours, nominal, effective)
end

"""
    step_vertices(x, y) -> Tuple{Vector{Float64},Vector{Float64}}

Vertices of the staircase `stairs!` draws through `(x, y)` with
`step = :pre`, each value holding on the interval that ends at its abscissa:
`(x₁, y₁), (x₁, y₂), (x₂, y₂), (x₂, y₃), …, (xₙ, yₙ)`. A metrics row written
at an ingestion carries the count before it, so this is the convention under
which the cumulative counts step at the ingestion instants. Throws a
`DimensionMismatch` when the lengths differ.

```jldoctest
julia> DeepSpaceTelemetry.MissionFigures.step_vertices([0.0, 1.0, 3.0], [5.0, 6.0, 8.0])
([0.0, 0.0, 1.0, 1.0, 3.0], [5.0, 6.0, 6.0, 8.0, 8.0])
```
"""
function step_vertices(x::AbstractVector{<:Real}, y::AbstractVector{<:Real})
    n = length(x)
    n == length(y) || throw(
        DimensionMismatch("step_vertices: $n abscissae against $(length(y)) ordinates."),
    )
    xs = Vector{Float64}(undef, max(2n - 1, 0))
    ys = similar(xs)
    n == 0 && return xs, ys
    xs[1], ys[1] = x[1], y[1]
    for i in 2:n
        xs[2i-2], ys[2i-2] = x[i-1], y[i]
        xs[2i-1], ys[2i-1] = x[i], y[i]
    end
    return xs, ys
end

"""
    filled_stairs!(ax, x, y; color, style)

Draws the cumulative count `y` over `x` onto `ax` as a staircase
(`step = :pre`) at the edge line width of `style` over an area fill of the
same hue at [`PlotTheme.FILL_ALPHA`](@ref). The fill is bounded by the
vertices of the staircase ([`step_vertices`](@ref)), not by the straight
segments between the samples, so the edge is the boundary of the area at
every sampling density.
"""
function filled_stairs!(
    ax,
    x::AbstractVector{<:Real},
    y::AbstractVector{<:Real};
    color,
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
)
    xs, ys = step_vertices(x, y)
    band!(ax, xs, zeros(length(xs)), ys, color = (color, PlotTheme.FILL_ALPHA))
    stairs!(ax, x, y, step = :pre, color = color, linewidth = style.linewidth_edge)
    return ax
end

"""
Relative height of the lost-batch pins on the received panel of the session
figure: below the top row, which the loss count and the low-latency note
occupy, and above the data, whose maximum sits at 1/1.2 of the axis.
"""
const SESSION_PIN_HEIGHT = 0.88

"""
    summary_figure(ctx::PlotContext; style) -> Figure

Builds the mission summary: capacity with the onboard buffer on a twin axis,
cumulative received batches (total and archive share), and, when the loss
channel was active, the Lost strip. Above [`SUMMARY_DAILY_MEAN_DAYS`](@ref)
days the capacity is drawn as its mean over each mission day
([`daily_mean_capacity`](@ref)). Count axes that reach 10⁴ carry
power-of-ten tick labels ([`PlotTheme.count_tickformat`](@ref)). The axis
has a floor of one hour; on a shorter run the link-capacity curves and the
event layers end at the end of the run, which a long-dashed rule marks
([`mark_run_end!`](@ref)), while the guide of the recorder capacity, a level
drawn when it lies inside the buffer axis
([`CAPACITY_GUIDE_REACH`](@ref)), spans the time axis. Must run
inside the telemetry theme. [`plot_mission_summary`](@ref) saves it.
"""
function summary_figure(
    ctx::PlotContext;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
)
    df, df_x = ctx.df, ctx.df_x
    # Floor at one hour: a single-row (or sub-hour) profile would otherwise
    # produce degenerate axis limits and crash the renderer.
    max_x_h = max(ctx.x_end, 1.0)
    tick_vals_h, tick_labels, time_label = mission_time_ticks(max_x_h)
    daily_mean = max_x_h / 24 > SUMMARY_DAILY_MEAN_DAYS
    capacity =
        daily_mean ?
        daily_mean_capacity(ctx.vis_model, ctx.link_model, ctx.t_start, max_x_h) :
        capacity_curves(
            ctx.vis_model,
            ctx.link_model,
            ctx.t_start,
            0.0,
            ctx.x_end,
            SUMMARY_CAPACITY_SAMPLES,
        )

    # Nominal (visibility-only) capacity is drawn behind the effective curve
    # when a disruption degraded the link somewhere in the run; the legend
    # needs to know before it is built.
    show_nominal = maximum(abs.(capacity.nominal .- capacity.effective)) > 0.1
    # Top of the buffer axis. The guide of the recorder capacity is drawn,
    # and listed, when it lies inside that axis, clear of the frame: a run
    # whose profile never shows the full recorder (the receiver lost before
    # the overflow) has the level far above its buffer.
    buffer_top = max(10.0, 1.3 * maximum(df.Onboard_Buffer))
    capacity_guide =
        !isnan(ctx.recorder_capacity) &&
        ctx.recorder_capacity <= CAPACITY_GUIDE_REACH * buffer_top
    legend_flags = (
        degraded = show_nominal,
        event_legend_flags(ctx, 0.0, max_x_h; low_latency = true, clip = ctx.x_end)...,
        recorder_capacity = capacity_guide,
        lost = ctx.show_lost_panel ? :strip : :none,
        daily_mean = daily_mean,
    )

    # Provisional height: size_to_panels! sets it once the layout is complete.
    fig = Figure(size = (style.width, style.width))

    ax1 = Axis(
        fig[1, 1],
        xlabel = "",
        ylabel = "Bandwidth [%]",
        xticks = (tick_vals_h, tick_labels),
    )
    xlims!(ax1, 0, max_x_h)
    ylims!(ax1, 0, 105)

    ax1_twin = Axis(
        fig[1, 1],
        yaxisposition = :right,
        ylabel = "Buffered data batches",
        yticklabelcolor = PlotTheme.COLOR_ONBOARD,
        # One grid per panel: the buffer ticks do not align with the
        # capacity ticks, and two interleaved grids read as clutter.
        ygridvisible = false,
        ytickformat = PlotTheme.count_tickformat(buffer_top),
    )
    hidespines!(ax1_twin)
    hidexdecorations!(ax1_twin)
    xlims!(ax1_twin, 0, max_x_h)
    ylims!(ax1_twin, 0, buffer_top)

    decorate_axis!(ax1, 0.0, max_x_h, ctx; style, low_latency = true, clip = ctx.x_end)
    if capacity_guide
        hlines!(
            ax1_twin,
            [ctx.recorder_capacity],
            color = PlotTheme.COLOR_ONBOARD,
            linestyle = :dot,
            linewidth = style.linewidth_guide,
        )
    end

    if show_nominal
        if daily_mean
            stairs!(
                ax1,
                capacity.hours,
                capacity.nominal;
                step = :post,
                color = (PlotTheme.COLOR_BANDWIDTH, 0.35),
                linestyle = :dot,
            )
        else
            lines!(
                ax1,
                capacity.hours,
                capacity.nominal,
                color = (PlotTheme.COLOR_BANDWIDTH, 0.35),
                linestyle = :dot,
            )
        end
    end
    if daily_mean
        stairs!(
            ax1,
            capacity.hours,
            capacity.effective;
            step = :post,
            color = PlotTheme.COLOR_BANDWIDTH,
        )
    else
        lines!(ax1, capacity.hours, capacity.effective, color = PlotTheme.COLOR_BANDWIDTH)
    end
    lines!(
        ax1_twin,
        df_x,
        Float64.(df.Onboard_Buffer),
        color = PlotTheme.COLOR_ONBOARD,
        linestyle = :dash,
    )

    ax2 = Axis(
        fig[2, 1],
        xlabel = ctx.show_lost_panel ? "" : time_label,
        ylabel = "Received data batches",
        xticks = (tick_vals_h, tick_labels),
        yticks = PlotTheme.UpperPrunedTicks(),
        ytickformat = PlotTheme.count_tickformat(max(10.0, 1.2 * maximum(df.Ground_Total))),
    )
    xlims!(ax2, 0, max_x_h)
    ylims!(ax2, 0, max(10.0, 1.2 * maximum(df.Ground_Total)))

    decorate_axis!(ax2, 0.0, max_x_h, ctx; style, low_latency = true, clip = ctx.x_end)

    filled_stairs!(
        ax2,
        df_x,
        Float64.(df.Ground_Total);
        color = PlotTheme.COLOR_LIVE,
        style,
    )
    filled_stairs!(
        ax2,
        df_x,
        Float64.(df.Ground_Arch);
        color = PlotTheme.COLOR_ARCHIVE,
        style,
    )

    # Lost strip: rare discrete events get a small linear axis of their own;
    # under the received bands they would be a flat line.
    strip_label = nothing
    axes_to_link = [ax1, ax2]
    if ctx.show_lost_panel
        lost_curve = ctx.has_loss_cols ? Float64.(df.Lost_Count) : zeros(length(df_x))
        # Batches are counted, so the strip carries integer ticks at a 1–2–5
        # step that keeps at most three steps on the short strip; a lossless
        # run still gets the full 0…4 frame.
        y_top = max(4.0, 1.35 * maximum(lost_curve))
        tick_step = count_tick_step(y_top)
        ax3 = Axis(
            fig[3, 1],
            xlabel = time_label,
            ylabel = "Lost batches",
            xticks = (tick_vals_h, tick_labels),
            yticks = 0:tick_step:floor(Int, y_top),
            ytickformat = PlotTheme.count_tickformat(y_top),
        )
        xlims!(ax3, 0, max_x_h)
        # A lossless run draws a flat zero stair, which would otherwise
        # coincide with the axis frame and read as an unplotted panel.
        # Headroom above the top tick: a label on the frame would meet the
        # `0` of the panel above.
        ylims!(ax3, -0.06 * y_top, 1.15 * y_top)
        decorate_axis!(ax3, 0.0, max_x_h, ctx; style, low_latency = true, clip = ctx.x_end)
        stairs!(ax3, df_x, lost_curve, color = PlotTheme.COLOR_LOST)
        inc = [i for i in 2:length(lost_curve) if lost_curve[i] > lost_curve[i-1]]
        # No stroke: under a drop policy the marks come by the dozen per
        # pass, and stroked marks that close merge into a dark band in
        # which the loss color is no longer visible.
        scatter!(
            ax3,
            df_x[inc],
            lost_curve[inc],
            marker = :xcross,
            color = PlotTheme.COLOR_LOST,
            markersize = style.markersize,
            strokewidth = 0,
        )
        # A lossless run reads "0 lost (0 %)". The text is drawn once the figure
        # has its final size.
        lost_final = Int(lost_curve[end])
        pct = 100 * lost_final / max(1.0, Float64(df.Ground_Total[end]) + lost_final)
        lost_text =
            lost_final == 0 ? "0 lost (0 %)" :
            "$lost_final lost ($(round(pct, sigdigits = 3)) %)"
        strip_label = (ax3, lost_text)
        push!(axes_to_link, ax3)
        hidexdecorations!(ax2, grid = false, ticks = false)
    end
    hidexdecorations!(ax1, grid = false, ticks = false)

    # One aligned label column: reserve equal tick-label width on all
    # stacked axes (the Lost strip's 1-digit ticks would otherwise pull
    # its ylabel inward relative to the 4-digit panels above).
    foreach(
        ax -> ax.yticklabelspace = PlotTheme.scaled(style, TICK_LABEL_SPACE),
        axes_to_link,
    )

    add_figure_legend!(fig; style = style, legend_flags...)
    linkxaxes!(axes_to_link...)

    rows = [1 => style.panel_height, 2 => style.panel_height]
    ctx.show_lost_panel && push!(rows, 3 => style.strip_height)
    PlotTheme.size_to_panels!(fig, rows...)

    # The loss count takes a free end of its axis or a gap between the upright
    # rules drawn on it, by its measured width against the axis as laid out.
    if strip_label !== nothing
        strip, lost_text = strip_label
        anchor, halign = PlotTheme.annotation_anchor(
            drawn_rules(strip),
            0.0,
            max_x_h,
            PlotTheme.annotation_share(strip, lost_text, style.fontsize_annotation),
        )
        text!(
            strip,
            anchor,
            0.88,
            text = lost_text,
            space = :relative,
            align = (halign, :top),
            fontsize = style.fontsize_annotation,
            color = PlotTheme.COLOR_LOST,
        )
    end

    return fig
end

"""
    plot_mission_summary(ctx::PlotContext; style, plots_dir, formats, suffix) -> String

Renders the mission summary ([`summary_figure`](@ref)) to
`<run_dir>/plots/mission_summary_global.png` with a vector PDF twin. Must
run inside the telemetry theme. Returns the PNG path.
"""
function plot_mission_summary(
    ctx::PlotContext;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    plots_dir::String = joinpath(ctx.run_dir, "plots"),
    formats = ("png", "pdf"),
    suffix::String = "",
)
    fig = summary_figure(ctx; style)
    return PlotTheme.save_figure(fig, plots_dir, "mission_summary_global"; formats, suffix)
end

"""
    session_extent(ctx::PlotContext, window::TelemetryCore.ContactWindow) -> Union{Nothing,NamedTuple}

The abscissae of the session figure of `window` [h since `ctx.t_start`], as
`(lo, hi, stop, hold)`. The axis spans the contact window `[lo, hi]`. The
capacity curves, the event layers and the legend end at
`stop = min(hi, ctx.x_end)`, the end of the run; the received counts are
held to `hold = min(hi, ctx.df_x[end])`, the last instant of the frame,
which is the end of the receiver's record when that precedes the end of the
run ([`plot_context`](@ref)). On a window the run covers in full the three
upper bounds coincide. `nothing` for a window that ends at or before the
mission epoch or starts at or after the end of the run.
"""
function session_extent(ctx::PlotContext, window::TelemetryCore.ContactWindow)
    lo = hours_since(window.start, ctx.t_start)
    hi = hours_since(window.stop, ctx.t_start)
    (hi <= 0.0 || lo >= ctx.x_end) && return nothing
    return (; lo, hi, stop = min(hi, ctx.x_end), hold = min(hi, ctx.df_x[end]))
end

"""
Tick steps of a session axis that holds fewer than two whole hours, coarsest
first ([`session_time_ticks`](@ref)).
"""
const SESSION_TICK_STEPS = (
    Minute(30),
    Minute(20),
    Minute(15),
    Minute(10),
    Minute(5),
    Minute(2),
    Minute(1),
    Second(30),
    Second(20),
    Second(15),
    Second(10),
    Second(5),
    Second(2),
    Second(1),
)

"""
    session_time_ticks(start::DateTime, stop::DateTime) -> Tuple{Vector{DateTime},String}

Tick instants of the time axis of a session figure spanning `[start, stop]`
and the format of their labels. Whole hours from the hour of `start`
(`"HH:MM"`) while at least two of them lie in the window; otherwise the
coarsest step of [`SESSION_TICK_STEPS`](@ref) that puts at least three ticks
into the window, on the grid of that step (`"HH:MM"`, and `"HH:MM:SS"` for a
step below one minute). A window that no step fills, shorter than about three
seconds, keeps the whole hours.
"""
function session_time_ticks(start::DateTime, stop::DateTime)
    hourly = collect(floor(start, Hour(1)):Hour(1):stop)
    count(>=(start), hourly) >= 2 && return (hourly, "HH:MM")
    for step in SESSION_TICK_STEPS
        ticks = collect(ceil(start, step):step:stop)
        length(ticks) >= 3 && return (ticks, step < Minute(1) ? "HH:MM:SS" : "HH:MM")
    end
    return (hourly, "HH:MM")
end

"""
    period_note(window::TelemetryCore.ContactWindow; fits = Returns(true)) -> String

The note of the low-latency period `window` in its session figure,
`Low-latency period (<label>), capacity <c> %`, without the parenthesis for
a period without label. `fits(text)` states whether a text has room. When
the whole note has none, the label is cut to its longest beginning, by
grapheme and without trailing whitespace, whose note fits, and closed by an
ellipsis; when no beginning fits, the note is written without the label,
whether or not that fits. `fits` is taken to be monotone: where a note does
not fit, no longer one does.
"""
function period_note(window::TelemetryCore.ContactWindow; fits = Returns(true))
    capacity = ", capacity $(round(Int, 100 * window.capacity)) %"
    bare = "Low-latency period" * capacity
    isempty(window.label) && return bare
    note(label) = "Low-latency period ($(label))" * capacity
    whole = note(window.label)
    fits(whole) && return whole
    clusters = collect(graphemes(window.label))
    cut(k) = rstrip(join(clusters[1:k]))
    # Bisection on the number of graphemes kept: the note of `kept` fits, or
    # `kept` is zero.
    kept, upper = 0, length(clusters) - 1
    while kept < upper
        middle = (kept + upper + 1) ÷ 2
        if fits(note(cut(middle) * "…"))
            kept = middle
        else
            upper = middle - 1
        end
    end
    (kept == 0 || isempty(cut(kept))) && return bare
    return note(cut(kept) * "…")
end

# Left edge of a block of relative width `fraction` anchored at `x`.
block_left(x::Real, align::Symbol, fraction::Real) =
    align === :right ? x - fraction : align === :center ? x - fraction / 2 : x

# The loss count of a session and its place (session_annotations).
function session_loss_label(
    rules,
    x_lo::Real,
    x_hi::Real,
    window::TelemetryCore.ContactWindow,
    n_lost::Integer,
    share,
)
    inset = PlotTheme.ANNOTATION_EDGE_INSET
    text = "$n_lost lost this session"
    fraction = share(text)
    if !window.low_latency
        x, align = PlotTheme.annotation_anchor(rules, x_lo, x_hi, fraction)
        return (; text, x, align)
    end
    slot = PlotTheme.annotation_slot(
        rules,
        x_lo,
        x_hi,
        fraction;
        reserved_left = inset + share(period_note(window)),
    )
    if slot === nothing
        # The note gives way: the label stands as far right as a place holds
        # it beside the note without its period label.
        bare = period_note(window; fits = Returns(false))
        edge = PlotTheme.rightmost_slot(
            rules,
            x_lo,
            x_hi,
            fraction;
            reserved_left = inset + share(bare),
        )
        slot = (something(edge, 1 - inset), :right)
    end
    x, align = slot
    return (; text, x, align)
end

"""
    session_annotations(rules, x_lo, x_hi, window, n_lost, share) -> NamedTuple

The in-axis texts of the lower panel of a session figure, as
`(; note, label)`. `note` is the note of a low-latency period
([`period_note`](@ref)), which holds the left end of the axis, and is empty
for a regular pass. `label` is the loss count as `(; text, x, align)`, with
the relative position and the horizontal alignment of its anchor, or
`nothing` for a session without losses. `rules` are the x positions of the
upright rules drawn on the axis spanning `[x_lo, x_hi]`
([`drawn_rules`](@ref)), and `share(text)` is the width of a text as a
fraction of the axis ([`PlotTheme.annotation_share`](@ref)).

The label takes a free end of the axis or the middle of a gap between the
rules ([`PlotTheme.annotation_anchor`](@ref)); in a low-latency window, the
right end or a gap between the whole note and the rules to its right
([`PlotTheme.annotation_slot`](@ref)). Where neither holds it, the note
gives way: the label takes the rightmost place that holds it beside the note
without its period label ([`PlotTheme.rightmost_slot`](@ref)), or the right
end when there is none, and the note keeps as much of the period label as
the room to the left of the loss label holds. Without losses the note is cut
to the axis.
"""
function session_annotations(
    rules,
    x_lo::Real,
    x_hi::Real,
    window::TelemetryCore.ContactWindow,
    n_lost::Integer,
    share,
)
    inset = PlotTheme.ANNOTATION_EDGE_INSET
    label =
        n_lost > 0 ? session_loss_label(rules, x_lo, x_hi, window, n_lost, share) : nothing
    window.low_latency || return (; note = "", label)
    # The note ends an inset before the loss label, or before the frame.
    room =
        label === nothing ? 1 - inset :
        block_left(label.x, label.align, share(label.text)) - inset
    note = period_note(window; fits = text -> inset + share(text) <= room)
    return (; note, label)
end

"""
    annotate_session!(ax, window, n_lost, x_lo, x_hi; style) -> ax

Draws the in-axis texts of the lower panel `ax` of a session figure
([`session_annotations`](@ref)) by their measured widths. The axis is read
as laid out: called last, after [`PlotTheme.size_to_panels!`](@ref).
"""
function annotate_session!(
    ax,
    window::TelemetryCore.ContactWindow,
    n_lost::Integer,
    x_lo::Real,
    x_hi::Real;
    style::PlotTheme.PlotStyle,
)
    share(text) = PlotTheme.annotation_share(ax, text, style.fontsize_annotation)
    placed = session_annotations(drawn_rules(ax), x_lo, x_hi, window, n_lost, share)
    if placed.label !== nothing
        text!(
            ax,
            placed.label.x,
            0.985,
            text = placed.label.text,
            space = :relative,
            align = (placed.label.align, :top),
            fontsize = style.fontsize_annotation,
            color = PlotTheme.COLOR_LOST,
        )
    end
    if !isempty(placed.note)
        text!(
            ax,
            PlotTheme.ANNOTATION_EDGE_INSET,
            0.985,
            text = placed.note,
            space = :relative,
            align = (:left, :top),
            fontsize = style.fontsize_annotation,
        )
    end
    return ax
end

"""
    session_figure(ctx::PlotContext, window::TelemetryCore.ContactWindow; style) -> Union{Nothing,Figure}

Builds the session figure of one contact `window`, a nominal pass or a
low-latency period: smooth nominal and effective capacity with the onboard
buffer on a twin axis, and the batches received within the window (total
and archive share) with ✕ pins and a count badge for any losses. The axis
spans the window; on a run whose record ends inside it the capacity curves,
the event layers and the legend end at the end of the run, which a long-dashed
rule marks ([`mark_run_end!`](@ref)), and the received counts at the end of the
receiver's record ([`session_extent`](@ref)).
The loss count and the note of a low-latency period are placed by their
measured widths ([`session_annotations`](@ref)); the time axis carries whole
hours, or a finer step where the window holds fewer than two
([`session_time_ticks`](@ref)).
Returns `nothing` when the window lies outside the run or holds fewer than
two metrics rows. Must run inside the telemetry theme.
[`plot_session`](@ref) saves it.
"""
function session_figure(
    ctx::PlotContext,
    window::TelemetryCore.ContactWindow;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
)
    df = ctx.df
    # A window outside the run produces nothing.
    extent = session_extent(ctx, window)
    extent === nothing && return nothing
    min_sess_dt = window.start
    max_sess_dt = window.stop
    min_sess_h, max_sess_h = extent.lo, extent.hi

    in_window = (df.SimTime .>= min_sess_dt) .& (df.SimTime .<= max_sess_dt)
    session_df = df[in_window, :]
    length(session_df.SimTime) < 2 && return nothing

    capacity = capacity_curves(
        ctx.vis_model,
        ctx.link_model,
        ctx.t_start,
        min_sess_h,
        extent.stop,
        SESSION_CAPACITY_SAMPLES,
    )
    sess_degraded = maximum(abs.(capacity.nominal .- capacity.effective)) > 0.1

    session_tick_vals_dt, tick_format = session_time_ticks(min_sess_dt, max_sess_dt)
    session_tick_vals_h = [hours_since(t, ctx.t_start) for t in session_tick_vals_dt]
    session_tick_labels = [Dates.format(t, tick_format) for t in session_tick_vals_dt]

    session_hours = [hours_since(t, ctx.t_start) for t in session_df.SimTime]
    plot_x = Float64[min_sess_h; session_hours; extent.hold]
    plot_gnd = Float64[
        0.0;
        session_df.Ground_Total .- session_df.Ground_Total[1];
        session_df.Ground_Total[end] - session_df.Ground_Total[1]
    ]
    plot_ground_archive = Float64[
        0.0;
        session_df.Ground_Arch .- session_df.Ground_Arch[1];
        session_df.Ground_Arch[end] - session_df.Ground_Arch[1]
    ]

    # Provisional height: size_to_panels! sets it once the layout is complete.
    fig = Figure(size = (style.width, style.width))

    ax_s1 = Axis(
        fig[1, 1],
        xlabel = "",
        ylabel = "Bandwidth [%]",
        xticks = (session_tick_vals_h, session_tick_labels),
    )::Axis
    xlims!(ax_s1, min_sess_h, max_sess_h)
    ylims!(ax_s1, 0, 105)

    ax_s1_twin = Axis(
        fig[1, 1],
        yaxisposition = :right,
        ylabel = "Buffered data batches",
        yticklabelcolor = PlotTheme.COLOR_ONBOARD,
        ygridvisible = false,
    )
    hidespines!(ax_s1_twin)
    hidexdecorations!(ax_s1_twin)
    xlims!(ax_s1_twin, min_sess_h, max_sess_h)
    ylims!(ax_s1_twin, 0, max(10.0, 1.3 * maximum(session_df.Onboard_Buffer)))

    decorate_axis!(
        ax_s1,
        min_sess_h,
        max_sess_h,
        ctx;
        style,
        low_latency = false,
        clip = extent.stop,
    )
    if sess_degraded
        lines!(
            ax_s1,
            capacity.hours,
            capacity.nominal,
            color = (PlotTheme.COLOR_BANDWIDTH, 0.35),
            linestyle = :dot,
        )
    end
    lines!(ax_s1, capacity.hours, capacity.effective, color = PlotTheme.COLOR_BANDWIDTH)
    lines!(
        ax_s1_twin,
        session_hours,
        Float64.(session_df.Onboard_Buffer),
        color = PlotTheme.COLOR_ONBOARD,
        linestyle = :dash,
    )

    ax_s2 = Axis(
        fig[2, 1],
        xlabel = "Mission time",
        ylabel = "Received data batches",
        xticks = (session_tick_vals_h, session_tick_labels),
        yticks = PlotTheme.UpperPrunedTicks(),
        # HH:MM labels crowd at session resolution; the theme rotates none.
        xticklabelrotation = π / 4,
    )::Axis
    xlims!(ax_s2, min_sess_h, max_sess_h)
    y_max_s2 = max(10.0, 1.2 * maximum(plot_gnd))
    ylims!(ax_s2, 0, y_max_s2)

    decorate_axis!(
        ax_s2,
        min_sess_h,
        max_sess_h,
        ctx;
        style,
        low_latency = false,
        clip = extent.stop,
    )

    filled_stairs!(ax_s2, plot_x, plot_gnd; color = PlotTheme.COLOR_LIVE, style)
    filled_stairs!(
        ax_s2,
        plot_x,
        plot_ground_archive;
        color = PlotTheme.COLOR_ARCHIVE,
        style,
    )

    # Session losses get no strip, which would sit empty on loss-free days:
    # ✕ pins near the top at the loss instants and a corner count, both
    # omitted when the session lost nothing.
    n_lost_sess =
        ctx.has_loss_cols ? Int(session_df.Lost_Count[end] - session_df.Lost_Count[1]) : 0
    if n_lost_sess > 0
        inc = [
            j for j in 2:nrow(session_df) if
            session_df.Lost_Count[j] > session_df.Lost_Count[j-1]
        ]
        scatter!(
            ax_s2,
            session_hours[inc],
            fill(SESSION_PIN_HEIGHT * y_max_s2, length(inc)),
            marker = :xcross,
            color = PlotTheme.COLOR_LOST,
            markersize = style.markersize,
            strokewidth = 0,
        )
    end

    hidexdecorations!(ax_s1, grid = false, ticks = false)
    foreach(
        ax -> ax.yticklabelspace = PlotTheme.scaled(style, TICK_LABEL_SPACE),
        (ax_s1, ax_s2),
    )

    add_figure_legend!(
        fig;
        style = style,
        degraded = sess_degraded,
        event_legend_flags(
            ctx,
            min_sess_h,
            max_sess_h;
            low_latency = false,
            clip = extent.stop,
        )...,
        lost = n_lost_sess > 0 ? :marks : :none,
    )
    linkxaxes!(ax_s1, ax_s2)

    PlotTheme.size_to_panels!(fig, 1 => style.panel_height, 2 => style.panel_height)

    # The loss count and the note of a low-latency period are placed by their
    # measured widths against the axis as laid out.
    annotate_session!(ax_s2, window, n_lost_sess, min_sess_h, max_sess_h; style)

    return fig
end

"""
    plot_session(ctx::PlotContext, window::TelemetryCore.ContactWindow, stem::String; style, plots_dir, formats, suffix) -> Union{Nothing,String}

Renders the session figure of `window` ([`session_figure`](@ref)) to
`<run_dir>/plots/session_<stem>_detail.png` with a vector PDF twin
([`session_figure_stems`](@ref) names the stems). Returns the PNG path, or
`nothing` when the window has no figure. Must run inside the telemetry
theme.
"""
function plot_session(
    ctx::PlotContext,
    window::TelemetryCore.ContactWindow,
    stem::String;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    plots_dir::String = joinpath(ctx.run_dir, "plots"),
    formats = ("png", "pdf"),
    suffix::String = "",
)
    fig = session_figure(ctx, window; style)
    fig === nothing && return nothing
    return PlotTheme.save_figure(fig, plots_dir, "session_$(stem)_detail"; formats, suffix)
end

"Pixel density of the batch-state raster in a vector export, equal to the PNG twin's."
const RASTER_PX_PER_UNIT = 4

"""
Cell states of the batch-state raster in legend order: the code drawn, the
legend label, and the color. Codes 0–4 are those of
`masks/telemetry_mask_timeline.csv`; [`plot_state_raster`](@ref) redraws the
ground state of a blind-spot archive batch as code 5, so delivered batches
carry the live and archive colors of every other figure.
"""
const RASTER_STATES = (
    (code = 0x00, label = "Future", color = PlotTheme.COLOR_FUTURE),
    (code = 0x01, label = "Onboard", color = PlotTheme.COLOR_ONBOARD),
    (code = 0x02, label = "Link", color = PlotTheme.COLOR_BANDWIDTH),
    (code = 0x03, label = "Ground (live)", color = PlotTheme.COLOR_LIVE),
    (code = 0x05, label = "Ground (archive)", color = PlotTheme.COLOR_ARCHIVE),
    (code = 0x04, label = "Lost", color = PlotTheme.COLOR_LOST),
)

"""
    archive_batch_ids(run_dir::String) -> Set{Int}

IDs of the batches generated as blind-spot archive, from the `gen` rows of
`events_tx.csv` ([`TelemetryCore.is_archive_batch`](@ref)). Empty when the
run carries no emitter log.
"""
function archive_batch_ids(run_dir::String)
    path = joinpath(run_dir, "events_tx.csv")
    isfile(path) || return Set{Int}()
    events = TelemetryCore.read_table(path)
    return Set{Int}(
        TelemetryCore.batch_id(String(row.Batch)) for row in eachrow(events) if
        row.Event == "gen" && TelemetryCore.is_archive_batch(String(row.Batch))
    )
end

"""
    plot_state_raster(run_dir::String; style, plots_dir, formats, suffix) -> Union{Nothing,String}

Renders `masks/telemetry_mask_timeline.csv` as a raster, one column per
batch, one row per recorded event, and one color per state, to
`<plots_dir>/state_raster.png` with a vector twin, and returns its path;
`nothing` when the timeline is absent, so a run that skipped
[`DeepSpaceTelemetryHeadless.Masks.generate_telemetry_masks`](@ref) is not an error.
Delivered batches take the live or the archive color by the batch family
recorded in `events_tx.csv`. Opens its own telemetry theme scope.
"""
function plot_state_raster(
    run_dir::String;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    plots_dir::String = joinpath(run_dir, "plots"),
    formats = ("png", "pdf"),
    suffix::String = "",
)
    if !isfile(TelemetryCore.mask_timeline_path(run_dir))
        @info "[POST] Batch-state raster skipped: the run has no mask timeline (post_processing.generate_mask_timeline)."
        return nothing
    end
    mask = TelemetryCore.read_mask_timeline(run_dir)
    (nrow(mask) == 0 || DataFrames.ncol(mask) < 2) && return nothing
    cfg = TelemetryCore.load_run_config(run_dir)
    sim = get(cfg, "simulation", Dict{String,Any}())
    t_start = something(
        tryparse(DateTime, string(get(sim, "start_sim_time", ""))),
        DateTime(mask.SimTime[1]),
    )
    hours = [hours_since(DateTime(t), t_start) for t in mask.SimTime]
    states = Matrix{UInt8}(mask[:, 2:end])
    # Delivered archive batches take their own display code (RASTER_STATES).
    archive = archive_batch_ids(run_dir)
    for (j, name) in enumerate(names(mask)[2:end])
        TelemetryCore.batch_id(name) in archive || continue
        column = view(states, :, j)
        column[column .== 0x03] .= 0x05
    end

    return with_theme(PlotTheme.telemetry_theme(style)) do
        raster_figure(states, hours, style, plots_dir, formats, suffix)
    end
end

# Figure-product method (TelemetryCore.FIGURE_PRODUCTS).
function TelemetryCore.render_figure_product(
    ::Val{:state_raster},
    run_dir::String,
    post_processing::NamedTuple,
    ground::NamedTuple;
    kwargs...,
)
    return plot_state_raster(run_dir; kwargs...)
end

"""
    raster_figure(states, hours, style, plots_dir, formats, suffix) -> String

The raster itself, once [`plot_state_raster`](@ref) has read the timeline:
`states` is one row per recorded event and one column per batch, `hours` the
mission hour of each row. `states` carries the display codes of
[`RASTER_STATES`](@ref); the legend lists the states present. Must run inside
the telemetry theme.
"""
function raster_figure(
    states::Matrix{UInt8},
    hours::Vector{Float64},
    style::PlotTheme.PlotStyle,
    plots_dir::String,
    formats,
    suffix::String,
)
    # Provisional height: size_to_panels! sets it once the layout is complete.
    fig = Figure(size = (style.width, style.width))
    tick_values, tick_labels, time_label = mission_time_ticks(max(maximum(hours), 1.0))
    ax = Axis(
        fig[1, 1],
        xlabel = "Batch ID",
        ylabel = time_label,
        yticks = (tick_values, tick_labels),
        xtickformat = PlotTheme.count_tickformat(size(states, 2)),
    )
    by_code = sort(collect(RASTER_STATES); by = s -> s.code)
    # `rasterize` embeds the cells as one image in a vector export. Drawn as
    # paths, one rectangle per cell, a week-long run gives a PDF of over 10 MB.
    heatmap!(
        ax,
        1:size(states, 2),
        hours,
        permutedims(states);
        colormap = cgrad([s.color for s in by_code]; categorical = true),
        colorrange = (-0.5, 5.5),
        rasterize = RASTER_PX_PER_UNIT,
    )
    # The stroke keeps the near-white Future patch visible.
    shown = [s for s in RASTER_STATES if s.code in states]
    PlotTheme.figure_legend!(
        fig,
        style,
        [
            PolyElement(
                color = s.color,
                strokecolor = PlotTheme.COLOR_GUIDE,
                strokewidth = PlotTheme.scaled(style, 1),
            ) for s in shown
        ],
        [s.label for s in shown],
    )
    PlotTheme.size_to_panels!(fig, 1 => 2 * style.panel_height)
    return PlotTheme.save_figure(fig, plots_dir, "state_raster"; formats, suffix)
end

"""
    session_figure_stems(model, t_start::DateTime, t_end::DateTime) -> Vector{Tuple{String,ContactWindow}}

File-name stems of the session figures of every contact window of `model`
overlapping `[t_start, t_end]` ([`TelemetryCore.contact_windows`](@ref)):
`day<kk>` from the 0-based mission day of the window start, `_low_latency`
appended for low-latency periods, and a letter suffix (`b`, `c`, …) when
several windows of the same kind start on the same day.
"""
function session_figure_stems(
    model::TelemetryCore.VisibilityModel,
    t_start::DateTime,
    t_end::DateTime,
)
    stems = Tuple{String,TelemetryCore.ContactWindow}[]
    seen = Dict{String,Int}()
    for w in TelemetryCore.contact_windows(model, t_start, t_end)
        day_k = max(0, floor(Int, (w.start - t_start).value / TelemetryCore.MS_PER_DAY))
        base = "day$(lpad(day_k, 2, '0'))" * (w.low_latency ? "_low_latency" : "")
        n = get(seen, base, 0)
        seen[base] = n + 1
        push!(stems, (n == 0 ? base : base * ('a' + n), w))
    end
    return stems
end

"""
    evenly_spaced(n::Integer, cap::Integer) -> Vector{Int}

Indices of at most `cap` of `n` items, evenly spaced with the first and the
last included; all of them when `cap` is zero (no cap) or not below `n`.
Throws an `ArgumentError` for a negative cap.

```jldoctest
julia> DeepSpaceTelemetry.MissionFigures.evenly_spaced(10, 4)
4-element Vector{Int64}:
  1
  4
  7
 10
```
"""
function evenly_spaced(n::Integer, cap::Integer)
    cap >= 0 || throw(ArgumentError("evenly_spaced: negative cap $cap."))
    (cap == 0 || cap >= n) && return collect(1:n)
    cap == 1 && return [1]
    return unique(round.(Int, range(1, n; length = cap)))
end

"""
    session_figure_selection(cfg::AbstractDict) -> (enabled::Bool, cap::Int)

The `post_processing.session_figures` flag and the
`post_processing.session_figures_max` cap of a run configuration
([`TelemetryCore.post_processing_settings`](@ref)). A snapshot whose
`[post_processing]` section cannot be read, as that of a run made by an
earlier version may be, warns and yields every session figure.
"""
function session_figure_selection(cfg::AbstractDict)
    try
        settings = TelemetryCore.post_processing_settings(cfg)
        return (enabled = settings.session_figures, cap = settings.session_figures_max)
    catch e
        @warn "[POST] Could not read [post_processing] from the run snapshot; rendering every session figure." exception =
            e
        return (enabled = true, cap = 0)
    end
end

"""
    generate_mission_plots(run_dir::String; style, plots_dir, formats, suffix) -> Vector{String}

Reads `mission_profile.csv` and renders the mission summary
([`plot_mission_summary`](@ref)) and one session figure per contact window
([`plot_session`](@ref)) into `plots_dir` (default `<run_dir>/plots`) in
`formats` (default PNG + PDF) with the file-name `suffix`, under the
telemetry theme of `style` ([`PlotTheme.PlotStyle`](@ref)); returns the
paths written. Windows come from the contact model (nominal daily passes,
scheduled or generated, and low-latency periods), not from the effective
bandwidth, so a blacked-out day still gets its zero-throughput figure and
file names follow the summary's 0-based days. Each figure is drawn in its
own [`PlotTheme.figure_scope`](@ref).
`post_processing.session_figures` switches the session figures off and
`post_processing.session_figures_max` caps them at that many windows,
evenly spaced over the mission ([`evenly_spaced`](@ref)).
"""
function generate_mission_plots(
    run_dir::String;
    style::PlotTheme.PlotStyle = PlotTheme.PlotStyle(),
    plots_dir::String = joinpath(run_dir, "plots"),
    formats = ("png", "pdf"),
    suffix::String = "",
)
    @info "[POST] Generating mission and session plots..."
    paths = String[]
    log_path = joinpath(run_dir, "mission_profile.csv")
    if !isfile(log_path)
        @warn "[POST] mission_profile.csv missing in $run_dir: the receiver wrote no metrics. Mission figures skipped."
        return paths
    end
    df = TelemetryCore.read_table(log_path)
    isempty(df) && return paths

    cfg = TelemetryCore.load_run_config(run_dir)
    ctx = plot_context(run_dir, df, cfg)
    global_path = PlotTheme.figure_scope(style) do
        plot_mission_summary(ctx; style, plots_dir, formats, suffix)
    end
    push!(paths, global_path)
    @info "[POST] Saved mission summary figure: $(relpath(global_path, run_dir))"
    selection = session_figure_selection(cfg)
    if !selection.enabled
        @info "[POST] Session figures are switched off (post_processing.session_figures)."
        return paths
    end
    t_end =
        ctx.t_start +
        Millisecond(round(Int, TelemetryCore.MS_PER_HOUR * max(ctx.x_end, 1.0)))
    stems = session_figure_stems(ctx.vis_model, ctx.t_start, t_end)
    chosen = stems[evenly_spaced(length(stems), selection.cap)]
    for (stem, window) in chosen
        p = PlotTheme.figure_scope(style) do
            plot_session(ctx, window, stem; style, plots_dir, formats, suffix)
        end
        p === nothing || push!(paths, p)
    end
    @info "[POST] Saved session figures: $(length(chosen)) of $(length(stems)) contact windows."
    return paths
end

# The mission summary and session figures, drawn by `Supervisor.post_process!`.
function TelemetryCore.render_figure_product(
    ::Val{:mission_summary},
    run_dir::String,
    post_processing::NamedTuple,
    ground::NamedTuple;
    kwargs...,
)
    return generate_mission_plots(run_dir; kwargs...)
end

end # module MissionFigures

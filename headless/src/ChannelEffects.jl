"""
    ChannelEffects

Downlink channel models: stochastic packet loss (`NoLoss`, `BernoulliLoss`,
two-state `GilbertElliottLoss` with its analytic stationary rate), scheduled
disruption events (blackout, linear recovery ramp, elevated loss), and the
composite `LinkModel` (visibility × disruption) gating both pipeline loops.
"""
module ChannelEffects

using ..TelemetryCore: TelemetryCore
using Dates: Dates, DateTime, Day, Millisecond
using Random: Random, Xoshiro
using QuadGK: quadgk

# --- Stochastic Packet-Loss Models ---
"""
    LossModel

Abstract supertype for stochastic downlink packet-loss models. Concrete models
implement [`sample_loss!`](@ref), which is drawn once per batch transfer
attempt on the receiver side. The random models carry their own RNG, a
`Xoshiro` seeded by [`build_loss_model`](@ref): the variates of the `k`-th
attempt depend on the seed alone.
"""
abstract type LossModel end

"""
    NoLoss()

The trivial loss model: every transfer attempt succeeds. Used when
`[packet_loss] enabled = false`.
"""
struct NoLoss <: LossModel end

"""
    BernoulliLoss(p, rng)

Memoryless i.i.d. packet loss: each batch transfer attempt fails independently
with probability `p ∈ [0, 1]`.
"""
struct BernoulliLoss{R<:Random.AbstractRNG} <: LossModel
    p::Float64
    rng::R
end

"""
    GilbertElliottLoss(p_good_to_bad, p_bad_to_good, p_loss_good, p_loss_bad, in_bad_state, rng)

Two-state Markov (Gilbert–Elliott) bursty-channel model of correlated packet
loss (Gilbert 1960, doi:10.1002/j.1538-7305.1960.tb03959.x; Elliott 1963,
doi:10.1002/j.1538-7305.1963.tb00955.x). The channel alternates between a
GOOD state with loss probability `p_loss_good` and a BAD state with loss
probability `p_loss_bad`; state transitions occur once per transfer attempt
with probabilities `p_good_to_bad` / `p_bad_to_good`. All four parameters
must lie in `[0, 1]`.
"""
mutable struct GilbertElliottLoss{R<:Random.AbstractRNG} <: LossModel
    p_good_to_bad::Float64
    p_bad_to_good::Float64
    p_loss_good::Float64
    p_loss_bad::Float64
    in_bad_state::Bool
    rng::R
end

"""
    sample_loss!(model::LossModel; multiplier::Float64=1.0) -> Bool

Draws one loss realization for a single batch transfer attempt. Returns `true`
if the transfer is lost. `multiplier` scales the instantaneous loss
probability (clamped to `[0, 1]`) and is used to elevate loss rates during
disruption events (see [`disruption_loss_multiplier`](@ref)). Mutates internal
channel state for stateful models (Gilbert–Elliott).
"""
sample_loss!(::NoLoss; multiplier::Float64 = 1.0) = false

function sample_loss!(m::BernoulliLoss; multiplier::Float64 = 1.0)
    return rand(m.rng) < clamp(m.p * multiplier, 0.0, 1.0)
end

function sample_loss!(m::GilbertElliottLoss; multiplier::Float64 = 1.0)
    # Advance the channel state once per transfer attempt.
    if m.in_bad_state
        if rand(m.rng) < m.p_bad_to_good
            m.in_bad_state = false
        end
    else
        if rand(m.rng) < m.p_good_to_bad
            m.in_bad_state = true
        end
    end
    p = m.in_bad_state ? m.p_loss_bad : m.p_loss_good
    return rand(m.rng) < clamp(p * multiplier, 0.0, 1.0)
end

"""
    stationary_loss_rate(model::LossModel) -> Float64

Analytic long-run loss probability of the model (used for physics-style
validation of the sampled stream). For Gilbert–Elliott this is
`π_bad·p_loss_bad + π_good·p_loss_good` with the stationary state occupancies
`π_bad = p_good_to_bad / (p_good_to_bad + p_bad_to_good)`.

# Examples
```jldoctest
julia> ChannelEffects.stationary_loss_rate(ChannelEffects.BernoulliLoss(0.1, Xoshiro(1)))
0.1

julia> ge = ChannelEffects.GilbertElliottLoss(0.03, 0.25, 0.01, 0.5, false, Xoshiro(1));

julia> round(ChannelEffects.stationary_loss_rate(ge); digits = 4)
0.0625
```
"""
stationary_loss_rate(::NoLoss) = 0.0
stationary_loss_rate(m::BernoulliLoss) = m.p

stationary_loss_rate(m::GilbertElliottLoss) = TelemetryCore.gilbert_elliott_loss_rate(
    m.p_good_to_bad,
    m.p_bad_to_good,
    m.p_loss_good,
    m.p_loss_bad;
    in_bad_state = m.in_bad_state,
)

# --- Disruption Events ---
"""
    DisruptionEvent

A scheduled link-degrading event (a spacecraft safe mode after a solar
particle event, a ground-station outage, …). Between `start_time` and `blackout_end` the link
capacity is multiplied by `1 - severity` (`severity = 1` is a full blackout);
between `blackout_end` and `recovery_end` capacity ramps linearly back to
nominal. Throughout the whole event (blackout + recovery) the stochastic loss
probability is scaled by `loss_multiplier`. `label` is an optional free-text
display name shown on the dashboard while the event is active.
"""
struct DisruptionEvent
    type::String
    label::String
    start_time::DateTime
    blackout_end::DateTime
    recovery_end::DateTime
    severity::Float64
    loss_multiplier::Float64
end

"""
    DisruptionTimeline(events::Vector{DisruptionEvent})

Chronologically sorted collection of [`DisruptionEvent`](@ref)s. Overlapping
events compose conservatively: the *minimum* capacity factor and the *maximum*
loss multiplier apply. `DisruptionTimeline()` builds the empty timeline of a
disruption-free link.
"""
struct DisruptionTimeline
    events::Vector{DisruptionEvent}
end

DisruptionTimeline() = DisruptionTimeline(DisruptionEvent[])

"""
    disruption_factor(tl::DisruptionTimeline, t::DateTime) -> Float64

Multiplicative link-capacity factor in `[0, 1]` at simulation time `t`:
`1.0` outside all events, `1 - severity` during a blackout, and a linear ramp
from `1 - severity` back to `1.0` during the recovery phase.
"""
function disruption_factor(tl::DisruptionTimeline, t::DateTime)
    f = 1.0
    for ev in tl.events
        if ev.start_time <= t < ev.blackout_end
            f = min(f, 1.0 - ev.severity)
        elseif ev.blackout_end <= t < ev.recovery_end
            total_ms = (ev.recovery_end - ev.blackout_end).value
            progress = total_ms == 0 ? 1.0 : (t - ev.blackout_end).value / total_ms
            f = min(f, (1.0 - ev.severity) + ev.severity * clamp(progress, 0.0, 1.0))
        end
    end
    return f
end

"""
    disruption_loss_multiplier(tl::DisruptionTimeline, t::DateTime) -> Float64

Multiplier (≥ 1) applied to the stochastic loss probability at time `t`.
Active from event start through the end of the recovery ramp.

# Examples
```jldoctest
julia> cfg = Dict{String,Any}(
           "disruption" => Dict{String,Any}(
               "events" => [Dict{String,Any}(
                   "start_day" => 2.0,
                   "duration_hours" => 12.0,
                   "recovery_hours" => 6.0,
                   "severity" => 1.0,
                   "loss_multiplier" => 4.0,
               )],
           ),
       );

julia> tl = ChannelEffects.build_disruption_timeline(cfg, DateTime(2035, 1, 1));

julia> ChannelEffects.disruption_loss_multiplier(tl, DateTime(2035, 1, 3, 6))
4.0

julia> ChannelEffects.disruption_loss_multiplier(tl, DateTime(2035, 1, 4))
1.0
```
"""
function disruption_loss_multiplier(tl::DisruptionTimeline, t::DateTime)
    m = 1.0
    for ev in tl.events
        if ev.start_time <= t < ev.recovery_end
            m = max(m, ev.loss_multiplier)
        end
    end
    return m
end

"""
    disruption_loss_multiplier(tl::DisruptionTimeline, segments::AbstractVector{Tuple{DateTime,DateTime}}) -> Float64

The largest loss multiplier (≥ 1) of the events active at some instant of
the intervals `[a, b)` in `segments`: the multiplier of a transfer that
transmitted during them ([`transfer_completion`](@ref) records them). An
event confined to an interruption of the transfer, when no frame is sent,
does not count.
"""
function disruption_loss_multiplier(
    tl::DisruptionTimeline,
    segments::AbstractVector{Tuple{DateTime,DateTime}},
)
    m = 1.0
    for ev in tl.events, (a, b) in segments
        if ev.start_time < b && a < ev.recovery_end
            m = max(m, ev.loss_multiplier)
        end
    end
    return m
end

"""
    active_disruption_label(tl::DisruptionTimeline, t::DateTime) -> String

The `label` of the earliest-starting disruption event active at time `t` that
carries a non-empty label, or `""` when no active event is labeled. Used by
the dashboard status line to name the ongoing event.
"""
function active_disruption_label(tl::DisruptionTimeline, t::DateTime)
    for ev in tl.events
        if ev.start_time <= t < ev.recovery_end && !isempty(ev.label)
            return ev.label
        end
    end
    return ""
end

# --- Composite Link Model ---
"""
    LinkModel(visibility::TelemetryCore.VisibilityModel, disruptions::DisruptionTimeline)

The complete downlink channel: daily DSN visibility windows composed with the
disruption timeline. `LinkModel(vis)` builds a disruption-free link.
"""
struct LinkModel
    visibility::TelemetryCore.VisibilityModel
    disruptions::DisruptionTimeline
end

LinkModel(vis::TelemetryCore.VisibilityModel) = LinkModel(vis, DisruptionTimeline())

"""
    effective_bandwidth(link::LinkModel, t::DateTime) -> Float64

Effective link capacity in `[0, 1]` at simulation time `t`: the visibility
bandwidth profile multiplied by the disruption capacity factor.
"""
function effective_bandwidth(link::LinkModel, t::DateTime)
    return TelemetryCore.get_bandwidth_factor(link.visibility, t) *
           disruption_factor(link.disruptions, t)
end

"""
    is_transmittable(link::LinkModel, t::DateTime) -> Bool

Whether the satellite can place batches on the downlink at time `t`:
geometrically visible *and* not inside a full blackout.
"""
function is_transmittable(link::LinkModel, t::DateTime)
    return TelemetryCore.is_visible(link.visibility, t) &&
           disruption_factor(link.disruptions, t) > 0.0
end

"""
    WORK_TOLERANCE_SEC

Work below which a transfer counts as complete in
[`transfer_completion`](@ref): 1 ns of full-capacity transfer. The remaining
work accumulates rounding of the order of 10⁻¹³ s over the steps of a
transfer, and the completion instants live on the millisecond grid. The
work it leaves undone lasts at most 10⁻⁹/c seconds at capacity `c`, below
the millisecond above `c = 10⁻⁶`; under a disruption of severity above
1 − 10⁻⁶ a transfer can complete that much earlier. When the work left
exceeds the capacity of a step by less than the tolerance, the transfer
completes in that step and not in the next one, at the instant of the
linear interpolant: the end of the step, or before it by a term of third
order in the step (8 ms at 60 s steps on the wing of an 8-hour sine pass).
"""
const WORK_TOLERANCE_SEC = 1e-9

"""
    DECISION_MARGIN

Fraction of the work of a transfer below which the margin of the midpoint
decision at the end of a transmitting stretch is verified by
[`capacity_integral`](@ref) in [`transfer_completion`](@ref). The completion
instant is discontinuous in the work at the capacity a stretch holds, to the
end of a contact or the onset of a full blackout, and the midpoint rule has a
work error of second order in the step, so that close to the discontinuity it
can decide the wrong side of it. A margin of 5 % of the work exceeds that
error on the resolved profiles.
"""
const DECISION_MARGIN = 0.05

"""
    capacity_integral(link::LinkModel, a::DateTime, b::DateTime) -> Float64

The integral ∫ₐᵇ c(t) dt of the effective capacity `c`, in seconds of
full-capacity transfer, by adaptive Gauss–Kronrod quadrature
(`QuadGK.quadgk`) on the capacity in continuous time. `[a, b]` is cut at the
starts and stops of the contact windows and at the breakpoints of the
disruption timeline; on each piece the window and the phase of each event
are those at its midpoint, the capacity is smooth, and the quadrature meets
an absolute tolerance of `WORK_TOLERANCE_SEC / 10` (10⁻¹⁰ s). The continuous
capacity agrees with [`effective_bandwidth`](@ref) at every instant of the
millisecond grid inside a piece. `0.0` for `b <= a`.
"""
function capacity_integral(link::LinkModel, a::DateTime, b::DateTime)
    b <= a && return 0.0
    cuts = capacity_cuts(link, a, b)
    total = 0.0
    for i in 1:(length(cuts)-1)
        p0, p1 = cuts[i], cuts[i+1]
        mid = p0 + Millisecond(div((p1 - p0).value, 2))
        w = TelemetryCore.active_window(link.visibility, mid)
        w === nothing && continue
        total += piece_integral(link, w, p0, mid, (p1 - p0).value / 1000)
    end
    return total
end

"""
    transfer_completion(link::LinkModel, t0::DateTime, work_sec::Real,
                        horizon::DateTime; step_sec::Real = 60.0, segments = nothing)
        -> Union{DateTime,Nothing}

The instant at which a transfer that starts at `t0` and needs `work_sec`
seconds at full capacity completes: the first `τ` with
`∫_{t0}^{τ} c(t) dt = work_sec`, `c` the effective capacity
([`effective_bandwidth`](@ref)), which is zero outside the contact windows.
A transfer interrupted by the end of a contact or by a blackout resumes at
the next contact. The integral is evaluated by the midpoint rule on
sub-intervals of at most `step_sec` seconds, split at the window boundaries
and at the breakpoints of the disruption timeline so that the capacity is
smooth on each; within the sub-interval that completes the transfer the
capacity is interpolated linearly between its ends and the integral solved
for `τ` ([`linear_fill_time`](@ref)). Exact for a capacity that is
piecewise linear between the breakpoints, second order in `step_sec`
otherwise. The order is that of the integral. The completion instant is
discontinuous in the work at the capacity a transmitting stretch holds, to
the end of a contact or the onset of a full blackout: where the march
decides within [`DECISION_MARGIN`](@ref) of the work at the end of a
stretch, the capacity of the stretch is integrated by
[`capacity_integral`](@ref), and when that integral contradicts the march
the transfer completes inside the stretch at the instant of the accurate
integral, or is carried past it with the work the accurate integral leaves.
A step of positive capacity completes the transfer when the work left after
it is within [`WORK_TOLERANCE_SEC`](@ref), so a transfer whose work equals
the capacity left in a contact window completes at the end of that window
and not, on a rounding residual, at the opening of the next.
Returns `nothing` when the
transfer does not complete before `horizon`; the result is rounded to the
millisecond. With a vector `segments`, the intervals during which the
transfer transmitted (positive capacity) are appended to it, abutting ones
joined, for [`disruption_loss_multiplier`](@ref).
"""
function transfer_completion(
    link::LinkModel,
    t0::DateTime,
    work_sec::Real,
    horizon::DateTime;
    step_sec::Real = 60.0,
    segments::Union{Nothing,Vector{Tuple{DateTime,DateTime}}} = nothing,
)
    work_sec > 0 ||
        throw(ArgumentError("[LINK] A transfer needs work_sec > 0 (got $work_sec)."))
    step_sec >= 0.001 || throw(
        ArgumentError("[LINK] The integration step must be >= 0.001 s (got $step_sec)."),
    )
    remaining = Float64(work_sec)
    margin = DECISION_MARGIN * Float64(work_sec)
    # The open transmitting stretch: its start, the work left there, and the
    # length and last interval of `segments` at that moment.
    stretch_open = false
    stretch_start = t0
    stretch_work = 0.0
    saved_length = 0
    saved_last = (t0, t0)
    breaks = disruption_breakpoints(link.disruptions)
    t = t0
    lookahead = Day(2)
    while t < horizon
        chunk_end = min(horizon, t + lookahead)
        windows = TelemetryCore.contact_windows(link.visibility, t, chunk_end)
        # The capacity also changes form at the edges of a window merged
        # into another (a pass inside a low-latency period).
        edges = sort!(vcat(breaks, DateTime[x for w in windows for x in (w.start, w.stop)]))
        for (a, b) in merged_intervals(windows)
            b <= t && continue
            a >= chunk_end && break
            lo = max(a, t)
            hi = min(b, chunk_end)
            while lo < hi
                next_break = first_break_after(edges, lo)
                stop = min(hi, lo + Millisecond(round(Int, step_sec * 1000)), next_break)
                h = (stop - lo).value / 1000
                c = effective_bandwidth(link, lo + Millisecond(round(Int, 500 * h)))
                if c > 0 && !stretch_open
                    stretch_open = true
                    stretch_start = lo
                    stretch_work = remaining
                    saved_length = segments === nothing ? 0 : length(segments)
                    saved_last =
                        segments === nothing || isempty(segments) ? (t0, t0) : segments[end]
                elseif c <= 0 && stretch_open
                    # The stretch ends at `lo` without completion by the march.
                    stretch_open = false
                    if remaining <= margin
                        τ = stretch_decision!(
                            segments,
                            saved_length,
                            saved_last,
                            link,
                            stretch_start,
                            lo,
                            stretch_work,
                        )
                        τ === nothing || return τ < horizon ? τ : nothing
                    end
                end
                if c > 0 && c * h >= remaining - WORK_TOLERANCE_SEC
                    # The capacity at both ends of the completing step, the
                    # far end extrapolated from 1 ms inside it (the window
                    # or the event phase may end there).
                    c0 = effective_bandwidth(link, lo)
                    inner = effective_bandwidth(link, stop - Millisecond(1))
                    c1 = h > 0.001 ? c0 + (inner - c0) * h / (h - 0.001) : c
                    x = linear_fill_time(c0, c1, h, remaining)
                    done = lo + Millisecond(round(Int, 1000 * x))
                    if c * h - remaining <= margin
                        # A close decision: the transfer may not complete in
                        # the stretch on the accurate integral.
                        s1 = stretch_end(link, lo, b)
                        if s1 < horizon
                            C = capacity_integral(link, stretch_start, s1)
                            if stretch_work > C + WORK_TOLERANCE_SEC
                                restore_segments!(segments, saved_length, saved_last)
                                record_segment!(segments, stretch_start, s1)
                                return transfer_completion(
                                    link,
                                    s1,
                                    stretch_work - C,
                                    horizon;
                                    step_sec = step_sec,
                                    segments = segments,
                                )
                            end
                        end
                    end
                    record_segment!(segments, lo, done)
                    return done < horizon ? done : nothing
                end
                c > 0 && record_segment!(segments, lo, stop)
                remaining -= c * h
                lo = stop
            end
            if hi == b && stretch_open
                # The stretch ends with the merged interval.
                stretch_open = false
                if remaining <= margin
                    τ = stretch_decision!(
                        segments,
                        saved_length,
                        saved_last,
                        link,
                        stretch_start,
                        b,
                        stretch_work,
                    )
                    τ === nothing || return τ < horizon ? τ : nothing
                end
            end
        end
        t = chunk_end
    end
    # The horizon cuts an open stretch: the same decision over the part of
    # the stretch before it.
    if stretch_open && remaining <= margin
        τ = stretch_decision!(
            segments,
            saved_length,
            saved_last,
            link,
            stretch_start,
            horizon,
            stretch_work,
        )
        τ === nothing || return τ < horizon ? τ : nothing
    end
    return nothing
end

"""
    linear_fill_time(c0::Float64, c1::Float64, h::Float64, r::Float64) -> Float64

The time `x ∈ (0, h]` at which a capacity interpolated linearly from `c0`
at the start of a step of `h` seconds to `c1` at its end has delivered `r`
seconds of full-capacity transfer: `c0·x + (c1 − c0)·x²/(2h) = r`, solved
as `x = 2r / (c0 + √(c0² + 2r(c1 − c0)/h))`, which stays accurate when
`c1 ≈ c0` and is exact for a linear capacity. `h` when the interpolant does
not reach `r` within the step.
"""
function linear_fill_time(c0::Float64, c1::Float64, h::Float64, r::Float64)
    discriminant = c0^2 + 2r * (c1 - c0) / h
    discriminant < 0 && return h
    denominator = c0 + sqrt(discriminant)
    denominator > 0 || return h
    return min(h, 2r / denominator)
end

# Appends the transmitting interval [a, b) to `segments`, extending the last
# one when they abut; nothing without a vector.
record_segment!(::Nothing, a::DateTime, b::DateTime) = nothing
function record_segment!(
    segments::Vector{Tuple{DateTime,DateTime}},
    a::DateTime,
    b::DateTime,
)
    if !isempty(segments) && segments[end][2] == a
        segments[end] = (segments[end][1], b)
    else
        push!(segments, (a, b))
    end
    return nothing
end

# The contact windows as disjoint intervals [start, stop), overlapping or
# abutting windows merged; `windows` is sorted by start.
function merged_intervals(windows)
    merged = Tuple{DateTime,DateTime}[]
    for w in windows
        w.stop > w.start || continue
        if !isempty(merged) && w.start <= merged[end][2]
            merged[end] = (merged[end][1], max(merged[end][2], w.stop))
        else
            push!(merged, (w.start, w.stop))
        end
    end
    return merged
end

# The instants at which the disruption factor changes form: event starts,
# blackout ends, recovery ends; sorted and unique.
disruption_breakpoints(tl::DisruptionTimeline) = sort!(
    unique!(
        DateTime[
            t for ev in tl.events for t in (ev.start_time, ev.blackout_end, ev.recovery_end)
        ],
    ),
)

# The first breakpoint strictly after `t`, or `typemax(DateTime)`.
function first_break_after(breaks::Vector{DateTime}, t::DateTime)
    i = searchsortedfirst(breaks, t + Millisecond(1))
    return i <= length(breaks) ? breaks[i] : typemax(DateTime)
end

# The cut points of [a, b]: `a`, `b`, and the window starts and stops and the
# disruption breakpoints strictly inside; sorted and unique. The capacity is
# smooth between consecutive cut points.
function capacity_cuts(link::LinkModel, a::DateTime, b::DateTime)
    cuts = DateTime[a, b]
    for w in TelemetryCore.contact_windows(link.visibility, a, b), s in (w.start, w.stop)
        a < s < b && push!(cuts, s)
    end
    for s in disruption_breakpoints(link.disruptions)
        a < s < b && push!(cuts, s)
    end
    return sort!(unique!(cuts))
end

# The effective capacity `x` seconds after the start `p0` of a piece, in
# continuous time. The window `w` and the phase of each event are those at the
# midpoint `mid` of the piece; the formulas are those of
# `TelemetryCore.get_bandwidth_factor` and `disruption_factor`.
function continuous_capacity(
    link::LinkModel,
    w::TelemetryCore.ContactWindow,
    p0::DateTime,
    mid::DateTime,
    x::Float64,
)
    v = if w.low_latency
        w.capacity
    else
        total = (w.stop - w.start).value / 1000
        Δ = (p0 - w.start).value / 1000
        w.capacity *
        TelemetryCore.profile_factor(link.visibility, clamp((Δ + x) / total, 0.0, 1.0))
    end
    f = 1.0
    for ev in link.disruptions.events
        if ev.start_time <= mid < ev.blackout_end
            f = min(f, 1.0 - ev.severity)
        elseif ev.blackout_end <= mid < ev.recovery_end
            recovery = (ev.recovery_end - ev.blackout_end).value / 1000
            Δₑ = (p0 - ev.blackout_end).value / 1000
            progress = recovery == 0 ? 1.0 : (Δₑ + x) / recovery
            f = min(f, (1.0 - ev.severity) + ev.severity * clamp(progress, 0.0, 1.0))
        end
    end
    return v * f
end

# ∫₀ˣ of the continuous capacity of the piece that starts at `p0`, window `w`
# and event phases at `mid`, to the absolute tolerance of `capacity_integral`.
function piece_integral(
    link::LinkModel,
    w::TelemetryCore.ContactWindow,
    p0::DateTime,
    mid::DateTime,
    x::Float64,
)
    return quadgk(
        y -> continuous_capacity(link, w, p0, mid, y),
        0.0,
        x;
        atol = WORK_TOLERANCE_SEC / 10,
        rtol = 0.0,
        maxevals = 10_000,
    )[1]
end

# The first instant τ ∈ (a, b] with ∫ₐ^τ c = work on the accurate integral:
# the pieces of [a, b] in order; in the piece that completes the transfer,
# bisection on the offset until the bracket is below 10⁻⁴ s, or the piece
# length when its integral falls short of the work left by no more than
# WORK_TOLERANCE_SEC. On the millisecond grid; `b` when no piece completes it.
function stretch_completion(link::LinkModel, a::DateTime, b::DateTime, work::Float64)
    b <= a && return b
    left = work
    cuts = capacity_cuts(link, a, b)
    for i in 1:(length(cuts)-1)
        p0, p1 = cuts[i], cuts[i+1]
        mid = p0 + Millisecond(div((p1 - p0).value, 2))
        w = TelemetryCore.active_window(link.visibility, mid)
        w === nothing && continue
        len = (p1 - p0).value / 1000
        piece = piece_integral(link, w, p0, mid, len)
        if left <= piece + WORK_TOLERANCE_SEC
            x = len
            if piece >= left
                x_lo = 0.0
                while x - x_lo >= 1e-4
                    x_mid = (x_lo + x) / 2
                    if piece_integral(link, w, p0, mid, x_mid) >= left
                        x = x_mid
                    else
                        x_lo = x_mid
                    end
                end
            end
            return p0 + Millisecond(round(Int, 1000 * x))
        end
        left -= piece
    end
    return b
end

# The completion instant inside the stretch [stretch_start, s1] that the
# march left without completing the transfer, when the accurate integral of
# the stretch holds the work left at its start; `segments` then records the
# stretch up to that instant. `nothing` when the integral confirms the march.
function stretch_decision!(
    segments::Union{Nothing,Vector{Tuple{DateTime,DateTime}}},
    saved_length::Int,
    saved_last::Tuple{DateTime,DateTime},
    link::LinkModel,
    stretch_start::DateTime,
    s1::DateTime,
    stretch_work::Float64,
)
    C = capacity_integral(link, stretch_start, s1)
    stretch_work <= C + WORK_TOLERANCE_SEC || return nothing
    restore_segments!(segments, saved_length, saved_last)
    τ = stretch_completion(link, stretch_start, s1, stretch_work)
    record_segment!(segments, stretch_start, τ)
    return τ
end

# Restores `segments` to the length and last interval saved at the start of
# a stretch; nothing without a vector.
restore_segments!(::Nothing, n::Int, last::Tuple{DateTime,DateTime}) = nothing
function restore_segments!(
    segments::Vector{Tuple{DateTime,DateTime}},
    n::Int,
    last::Tuple{DateTime,DateTime},
)
    resize!(segments, n)
    n > 0 && (segments[n] = last)
    return nothing
end

# The end of the transmitting stretch ahead of a step that starts at `lo`
# inside the merged interval ending at `b`: the earlier of `b` and the onset
# of the first full blackout (capacity factor 0) that starts in (lo, b).
function stretch_end(link::LinkModel, lo::DateTime, b::DateTime)
    s1 = b
    for ev in link.disruptions.events
        if 1.0 - ev.severity <= 0.0 &&
           lo < ev.start_time < b &&
           ev.blackout_end > ev.start_time
            s1 = min(s1, ev.start_time)
        end
    end
    return s1
end

# --- Config Builders ---
"""
    build_loss_model(cfg::AbstractDict, seed::Integer) -> LossModel

Constructs the stochastic loss model declared in the `[packet_loss]` config
section, with its own RNG seeded from `seed`. Returns [`NoLoss`](@ref) when
the section is absent or `enabled = false`. An unknown `model` string or a
probability outside `[0, 1]` raises the `[CONFIG]` error of
`TelemetryCore.loss_channel_settings` (validated upstream by
`TelemetryCore.validate_config` as well).
"""
function build_loss_model(cfg::AbstractDict, seed::Integer)
    loss = TelemetryCore.loss_channel_settings(cfg)
    loss.enabled || return NoLoss()
    rng = Xoshiro(seed)
    loss.model == "bernoulli" && return BernoulliLoss(loss.p_loss, rng)
    return GilbertElliottLoss(
        loss.p_good_to_bad,
        loss.p_bad_to_good,
        loss.p_loss_good,
        loss.p_loss_bad,
        false,
        rng,
    )
end

"""
    loss_retry_limit(cfg::AbstractDict) -> Int

Resolves the retry policy from `[packet_loss]`: `on_loss = "drop"` maps to 0
retries (immediate loss), `"retransmit"` (default) to `max_retries`
(default 3).
"""
function loss_retry_limit(cfg::AbstractDict)
    loss = TelemetryCore.loss_channel_settings(cfg)
    return loss.on_loss == "drop" ? 0 : loss.max_retries
end

"""
    build_disruption_timeline(cfg::AbstractDict, start_sim::DateTime) -> DisruptionTimeline

Constructs the link-disruption timeline from the validated
[`TelemetryCore.disruption_event_settings`](@ref); events with
`affects = "generation"` belong to [`generation_gaps`](@ref) instead. Event
`start_day` values are mission days relative to `start_sim`.
"""
function build_disruption_timeline(cfg::AbstractDict, start_sim::DateTime)
    events = DisruptionEvent[]
    for ev in TelemetryCore.disruption_event_settings(cfg)
        ev.affects == "link" || continue
        t0 = start_sim + Millisecond(round(Int, ev.start_day * TelemetryCore.MS_PER_DAY))
        t1 = t0 + Millisecond(round(Int, ev.duration_hours * TelemetryCore.MS_PER_HOUR))
        t2 = t1 + Millisecond(round(Int, ev.recovery_hours * TelemetryCore.MS_PER_HOUR))
        push!(
            events,
            DisruptionEvent(ev.type, ev.label, t0, t1, t2, ev.severity, ev.loss_multiplier),
        )
    end
    sort!(events, by = ev -> ev.start_time)
    return DisruptionTimeline(events)
end

"""
    generation_gaps(cfg::AbstractDict, start_sim::DateTime) -> Vector{Tuple{DateTime,DateTime}}

The scheduled generation gaps — `[[disruption.events]]` with
`affects = "generation"` — as `(start, stop)` intervals of `duration_hours`
from `start_day`, sorted by start. The emitter produces no data inside
them (`Emitter.skip_generation_gaps!`).
"""
function generation_gaps(cfg::AbstractDict, start_sim::DateTime)
    gaps = Tuple{DateTime,DateTime}[]
    for ev in TelemetryCore.disruption_event_settings(cfg)
        ev.affects == "generation" || continue
        t0 = start_sim + Millisecond(round(Int, ev.start_day * TelemetryCore.MS_PER_DAY))
        push!(
            gaps,
            (
                t0,
                t0 + Millisecond(round(Int, ev.duration_hours * TelemetryCore.MS_PER_HOUR)),
            ),
        )
    end
    return sort!(gaps; by = first)
end

"""
    build_link_model(cfg::AbstractDict) -> LinkModel

Constructs the full [`LinkModel`](@ref) from a parsed configuration:
visibility from [`TelemetryCore.visibility_model`](@ref), disruptions from
`[disruption]` anchored at `simulation.start_sim_time`.
"""
function build_link_model(cfg::AbstractDict)
    return LinkModel(
        TelemetryCore.visibility_model(cfg),
        build_disruption_timeline(cfg, TelemetryCore.mission_epoch(cfg)),
    )
end

end # module ChannelEffects

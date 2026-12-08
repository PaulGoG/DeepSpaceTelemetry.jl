"""
    ChannelEffects

Downlink channel models: stochastic packet loss (`NoLoss`, `BernoulliLoss`,
two-state `GilbertElliottLoss` with its analytic stationary rate), scheduled
disruption events (blackout, linear recovery ramp, elevated loss), and the
composite `LinkModel` (visibility × disruption) gating both pipeline loops.
"""
module ChannelEffects

using ..TelemetryCore: TelemetryCore
using Dates: Dates, Date, DateTime, Day, Millisecond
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

Tolerance on the work of a transfer in [`transfer_completion`](@ref), 1 ns
of full-capacity transfer: a transfer whose work lies within it of the
capacity a piece holds completes in that piece. The quadrature errors are
held an order of magnitude below it. A work error ε moves the completion
instant by ε/c(τ), and near a quadratic zero of the capacity (the edges of
a `sine` pass, c ≈ κ(t − t₀)²) by up to (3ε/κ)^{1/3}. The work is a
Float64, and one unit in its last place moves the instant in the same way:
1.8·10⁻¹² s for four hours of work, which is 0.15 ms at 1 s before the end of
an 8-hour `sine` pass and 1.7 ms at 0.3 s. Measured against references in
extended precision, over 22 starts across such a pass and completions from
10 s to 0.1 s before its end, the instant returned is the exact one, on the
millisecond grid, of a work within 2·10⁻¹³ s plus six units in its last place
of the work asked; the largest difference found was 4·10⁻¹² s, for four hours
of work. For a transfer that starts in that pass the instants lie within 1 ms
of the exact ones up to 1 s before its end; in the last second the largest
errors found for hours of work were 3.2 ms down to 0.3 s and 20 ms down to
0.1 s, and 0.46 ms down to 0.3 s for a minute of work. In the last 0.3 s the
capacity left in the pass lies below the quadrature tolerance of 10⁻¹⁰ s per
piece. The instants do not increase with the work at the level of its last
place: two works a few units apart can complete one millisecond apart in the
reverse order.
"""
const WORK_TOLERANCE_SEC = 1e-9

"""
    QUADRATURE_MAXEVALS

Cap on the integrand evaluations of one `quadgk` call in
[`capacity_integral`](@ref) and [`transfer_completion`](@ref).
"""
const QUADRATURE_MAXEVALS = 10_000

"""
    FILL_TIME_RESOLUTION_SEC

Bracket width, 10⁻⁴ s, at which the root search for the completion instant
of a transfer stops in [`transfer_completion`](@ref); below the millisecond
grid of the instants.
"""
const FILL_TIME_RESOLUTION_SEC = 1e-4

"""
    FILL_TIME_TOLERANCE_SEC

Newton correction, 10⁻⁵ s, below which the root search for the completion
instant of a transfer in [`transfer_completion`](@ref) stops.
"""
const FILL_TIME_TOLERANCE_SEC = 1e-5

"""
    FILL_TIME_MAX_ITERATIONS

Cap on the iterations of the root search for the completion instant of a
transfer in [`transfer_completion`](@ref).
"""
const FILL_TIME_MAX_ITERATIONS = 100

"""
    capacity_integral(link::LinkModel, a::DateTime, b::DateTime) -> Float64

The integral ∫ₐᵇ c(t) dt of the effective capacity `c`, in seconds of
full-capacity transfer, by adaptive Gauss–Kronrod quadrature
(`QuadGK.quadgk`) on the capacity in continuous time. `[a, b]` is cut at the
starts and stops of the contact windows, at the breakpoints of the
disruption timeline and, under the daily generator, at midnight, where the
precedence of overlapping windows of adjacent dates changes. On each piece
the window and the phase of each event are those at its midpoint, the
capacity is smooth, except where the factors of two overlapping disruption
events cross, where it is continuous with a kink that the adaptive quadrature
resolves, and the quadrature meets an absolute tolerance of
`WORK_TOLERANCE_SEC / 10` (10⁻¹⁰ s) and a relative tolerance of `4eps()`,
the roundoff floor of a long piece. The narrow features of the `gaussian`
and `sigmoid` profiles (the peak, of width σ of the pass, and the edges, of
width 1/k) are passed to the quadrature as interior points, so that a piece
much longer than them is integrated as accurately as a short one. The
continuous capacity agrees with [`effective_bandwidth`](@ref) at every
instant of the millisecond grid inside a piece. `0.0` for `b <= a`.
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
        total += piece_integral(link, w, p0, mid, 0.0, (p1 - p0).value / 1000)
    end
    return total
end

"""
    transfer_completion(link::LinkModel, t0::DateTime, work_sec::Real,
                        horizon::DateTime; segments = nothing)
        -> Union{DateTime,Nothing}

The instant at which a transfer that starts at `t0` and needs `work_sec`
seconds at full capacity completes: the first `τ` with
`∫_{t0}^{τ} c(t) dt = work_sec`, `c` the effective capacity in continuous
time ([`effective_bandwidth`](@ref)), which is zero out of contact. A
transfer interrupted by the end of a contact or by a blackout resumes at
the next contact. The integral is taken piecewise between the window edges,
the breakpoints of the disruption timeline and, under the daily generator,
midnight, by adaptive Gauss–Kronrod quadrature to `WORK_TOLERANCE_SEC / 10`
per piece ([`capacity_integral`](@ref)); the narrow features of the
`gaussian` and `sigmoid` profiles (the peak, of width σ of the pass, and the
edges, of width 1/k) are passed to the quadrature as interior points, so
that a piece much longer than them is integrated as accurately as a short
one. The piece that completes the transfer is solved for `τ` by a
safeguarded Newton iteration. A transfer
whose work equals the capacity left in a contact window, within
[`WORK_TOLERANCE_SEC`](@ref), completes at the end of that window. Returns
`nothing` when the transfer does not complete before `horizon`; the result
lies on the millisecond grid. With a vector `segments`, the intervals
during which the transfer transmitted (positive capacity) are appended to
it, abutting ones joined, for [`disruption_loss_multiplier`](@ref).
"""
function transfer_completion(
    link::LinkModel,
    t0::DateTime,
    work_sec::Real,
    horizon::DateTime;
    segments::Union{Nothing,Vector{Tuple{DateTime,DateTime}}} = nothing,
)
    work_sec > 0 ||
        throw(ArgumentError("[LINK] A transfer needs work_sec > 0 (got $work_sec)."))
    remaining = Float64(work_sec)
    t = t0
    lookahead = Day(2)
    while t < horizon
        chunk_end = min(horizon, t + lookahead)
        windows = TelemetryCore.contact_windows(link.visibility, t, chunk_end)
        for (a, b) in merged_intervals(windows)
            b <= t && continue
            a >= chunk_end && break
            lo = max(a, t)
            hi = min(b, chunk_end)
            cuts = capacity_cuts(link, lo, hi)
            for i in 1:(length(cuts)-1)
                p0, p1 = cuts[i], cuts[i+1]
                mid = p0 + Millisecond(div((p1 - p0).value, 2))
                w = TelemetryCore.active_window(link.visibility, mid)
                w === nothing && continue
                len = (p1 - p0).value / 1000
                I = piece_integral(link, w, p0, mid, 0.0, len)
                if I > 0 && I >= remaining - WORK_TOLERANCE_SEC
                    x = fill_offset(link, w, p0, mid, len, I, remaining)
                    done = p0 + Millisecond(round(Int, 1000 * x))
                    record_segment!(segments, p0, done)
                    return done < horizon ? done : nothing
                end
                I > 0 && record_segment!(segments, p0, p1)
                remaining -= I
            end
        end
        t = chunk_end
    end
    return nothing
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

# The cut points of [a, b]: `a`, `b`, and the window starts and stops, the
# disruption breakpoints and, under the daily generator, the midnights strictly
# inside; sorted and unique. The capacity is smooth between consecutive cut points,
# except where the factors of two overlapping disruption events cross: it is
# continuous there, with a kink.
function capacity_cuts(link::LinkModel, a::DateTime, b::DateTime)
    cuts = DateTime[a, b]
    for w in TelemetryCore.contact_windows(link.visibility, a, b), s in (w.start, w.stop)
        a < s < b && push!(cuts, s)
    end
    for s in disruption_breakpoints(link.disruptions)
        a < s < b && push!(cuts, s)
    end
    if isempty(link.visibility.schedule)
        # `active_window` gives precedence by calendar date, so overlapping
        # windows of adjacent dates change precedence at midnight.
        s = DateTime(Date(a)) + Day(1)
        while s < b
            push!(cuts, s)
            s += Day(1)
        end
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

# The narrow features of the pass profile of `w`, the peak of a `gaussian`
# pass (progress ½ + jσ, j = −10 … 10) and the edges of a `sigmoid` pass
# (progress j/k and 1 − j/k, j = 1 … 20), as offsets in seconds from the start
# `p0` of a piece, strictly inside (x0, x1); sorted and unique. Empty for a
# low-latency window and for the `sine` and `flat` profiles.
function profile_points(
    link::LinkModel,
    w::TelemetryCore.ContactWindow,
    p0::DateTime,
    x0::Float64,
    x1::Float64,
)
    points = Float64[]
    w.low_latency && return points
    vis = link.visibility
    progress = if vis.profile == "gaussian"
        σ = vis.gaussian_sigma
        Float64[0.5 + j * σ for j in -10:10]
    elseif vis.profile == "sigmoid"
        k = vis.sigmoid_steepness
        Float64[p for j in 1:20 for p in (j / k, 1 - j / k)]
    else
        return points
    end
    total = (w.stop - w.start).value / 1000
    Δ = (p0 - w.start).value / 1000
    for p in progress
        0 < p < 1 || continue
        s = p * total - Δ
        x0 < s < x1 && push!(points, s)
    end
    return sort!(unique!(points))
end

# ∫ from `x0` to `x1` of the continuous capacity of the piece that starts at
# `p0`, window `w` and event phases at `mid`; offsets in seconds from `p0`,
# to the tolerances of `capacity_integral`, the narrow features of the profile
# (`profile_points`) as interior points. One warning when the error estimate
# exceeds the tolerance.
function piece_integral(
    link::LinkModel,
    w::TelemetryCore.ContactWindow,
    p0::DateTime,
    mid::DateTime,
    x0::Float64,
    x1::Float64,
)
    f = y -> continuous_capacity(link, w, p0, mid, y)
    points = profile_points(link, w, p0, min(x0, x1), max(x0, x1))
    atol = WORK_TOLERANCE_SEC / 10
    rtol = 4eps()
    lo, hi = minmax(x0, x1)
    # Without interior points the call has a fixed arity.
    I₊, E = if isempty(points)
        quadgk(f, lo, hi; atol, rtol, maxevals = QUADRATURE_MAXEVALS)
    else
        quadgk(f, lo, points..., hi; atol, rtol, maxevals = QUADRATURE_MAXEVALS)
    end
    I = x0 <= x1 ? I₊ : -I₊
    if E > max(atol, rtol * abs(I))
        @warn(
            "[LINK] The capacity integral over a piece of $(x1 - x0) s from $p0 " *
            "did not reach its tolerance (error estimate $E s).",
            maxlog = 1,
        )
    end
    return I
end

# The offset x ∈ (0, len] at which G(x) = ∫₀ˣ c = r in the piece of length
# `len` that starts at `p0` (window `w`, event phases at `mid`, integral `I`).
# Safeguarded Newton iteration, rtsafe of Press et al., Numerical Recipes,
# 3rd ed., §9.4: on the bracket [a, b] = [0, len] the Newton point
# x + (r − G)/c(x) where it lies strictly inside the bracket and its step is
# at most half the step before the last one, the midpoint of the bracket
# otherwise; G at each new point y by one quadrature from 0, so that no
# increments accumulate. Stops when the Newton correction (r − G)/c from y is
# within FILL_TIME_TOLERANCE_SEC (result: y plus that correction, clamped to
# the bracket of the iteration), when the bracket is within
# FILL_TIME_RESOLUTION_SEC (result: its upper end), when the step falls
# within FILL_TIME_TOLERANCE_SEC (result: the last iterate), or after
# FILL_TIME_MAX_ITERATIONS iterations (one warning; result: the upper end of
# the bracket). `len` when the piece holds the work only within
# WORK_TOLERANCE_SEC.
function fill_offset(
    link::LinkModel,
    w::TelemetryCore.ContactWindow,
    p0::DateTime,
    mid::DateTime,
    len::Float64,
    I::Float64,
    r::Float64,
)
    I < r && return len
    a, b = 0.0, len
    x, G = 0.0, 0.0
    cx = continuous_capacity(link, w, p0, mid, x)
    dx = len     # the last step
    dxold = len  # the step before it
    for _ in 1:FILL_TIME_MAX_ITERATIONS
        newton = cx > 0 ? x + (r - G) / cx : NaN
        bisect = !(a < newton < b) || abs(newton - x) > abs(dxold) / 2
        y = bisect ? (a + b) / 2 : newton
        Gy = piece_integral(link, w, p0, mid, 0.0, y)
        cy = continuous_capacity(link, w, p0, mid, y)
        # Converged: the Newton correction from y is within the tolerance; the
        # bracket of this iteration bounds the result.
        if cy > 0 && abs(Gy - r) <= cy * FILL_TIME_TOLERANCE_SEC
            return clamp(y + (r - Gy) / cy, a, b)
        end
        Gy < r ? (a = y) : (b = y)
        dxold, dx = dx, abs(y - x)
        x, G, cx = y, Gy, cy
        b - a <= FILL_TIME_RESOLUTION_SEC && return b
        dx <= FILL_TIME_TOLERANCE_SEC && return x
    end
    @warn(
        "[LINK] The completion search in a piece from $p0 stopped after " *
        "$FILL_TIME_MAX_ITERATIONS iterations (bracket $(b - a) s).",
        maxlog = 1,
    )
    return b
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

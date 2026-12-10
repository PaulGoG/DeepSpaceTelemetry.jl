# ChannelEffects: loss models, disruption timeline, composite link model, config builders.

@testset "ChannelEffects: loss models" begin
    # NoLoss never loses
    @test !any(ChannelEffects.sample_loss!(ChannelEffects.NoLoss()) for _ in 1:100)
    @test ChannelEffects.stationary_loss_rate(ChannelEffects.NoLoss()) == 0.0

    # Bernoulli: empirical rate matches p (seeded)
    m = ChannelEffects.BernoulliLoss(0.2, StableRNG(7))
    n = 200_000
    rate = count(_ -> ChannelEffects.sample_loss!(m), 1:n) / n
    @test isapprox(rate, 0.2, rtol = 0.05)
    @test ChannelEffects.stationary_loss_rate(m) == 0.2

    # Multiplier scaling and clamping
    m_hi = ChannelEffects.BernoulliLoss(0.5, StableRNG(1))
    @test all(ChannelEffects.sample_loss!(m_hi; multiplier = 10.0) for _ in 1:200) # 0.5×10 → 1
    m_lo = ChannelEffects.BernoulliLoss(0.5, StableRNG(1))
    @test !any(ChannelEffects.sample_loss!(m_lo; multiplier = 0.0) for _ in 1:200)

    # Gilbert–Elliott: sampled long-run rate matches the analytic stationary rate
    gilbert_elliott =
        ChannelEffects.GilbertElliottLoss(0.05, 0.25, 0.01, 0.5, false, StableRNG(11))
    expected = ChannelEffects.stationary_loss_rate(gilbert_elliott)
    @test isapprox(expected, (0.05 / 0.30) * 0.5 + (0.25 / 0.30) * 0.01; rtol = 1e-12)
    n = 400_000
    rate = count(_ -> ChannelEffects.sample_loss!(gilbert_elliott), 1:n) / n
    @test isapprox(rate, expected, rtol = 0.05)

    # Determinism: identical seeds → identical realizations
    a = ChannelEffects.GilbertElliottLoss(0.1, 0.3, 0.01, 0.6, false, StableRNG(3))
    b = ChannelEffects.GilbertElliottLoss(0.1, 0.3, 0.01, 0.6, false, StableRNG(3))
    @test [ChannelEffects.sample_loss!(a) for _ in 1:1000] == [ChannelEffects.sample_loss!(b) for _ in 1:1000]

    # Burstiness: loss events must cluster (conditional loss probability after
    # a loss far exceeds the marginal rate for a strongly two-sided channel)
    gb = ChannelEffects.GilbertElliottLoss(0.02, 0.2, 0.001, 0.8, false, StableRNG(21))
    draws = [ChannelEffects.sample_loss!(gb) for _ in 1:200_000]
    marginal = mean(draws)
    after_loss = mean(draws[i+1] for i in 1:(length(draws)-1) if draws[i])
    @test after_loss > 2 * marginal
end

@testset "ChannelEffects: disruption timeline" begin
    start = DateTime(2035, 1, 1)
    cfg = Dict{String,Any}(
        "disruption" => Dict{String,Any}(
            "events" => [
                Dict{String,Any}(
                    "type" => "link_disruption",
                    "label" => "solar flare",
                    "start_day" => 1.0,
                    "duration_hours" => 24.0,
                    "recovery_hours" => 12.0,
                    "severity" => 1.0,
                    "loss_multiplier" => 5.0,
                ),
            ],
        ),
    )
    tl = ChannelEffects.build_disruption_timeline(cfg, start)

    @test ChannelEffects.disruption_factor(tl, start) == 1.0                          # before
    @test ChannelEffects.disruption_factor(tl, start + Day(1)) == 0.0                 # blackout onset
    @test ChannelEffects.disruption_factor(tl, start + Day(1) + Hour(23)) == 0.0      # deep blackout
    @test isapprox(
        ChannelEffects.disruption_factor(tl, start + Day(2) + Hour(6)),
        0.5,
        atol = 1e-9,
    ) # mid-ramp
    @test ChannelEffects.disruption_factor(tl, start + Day(2) + Hour(12)) == 1.0      # recovered

    # Ramp is monotone non-decreasing
    ts = [start + Day(2) + Minute(m) for m in 0:30:720]
    @test issorted([ChannelEffects.disruption_factor(tl, t) for t in ts])

    # Loss multiplier active through blackout AND recovery, off outside
    @test ChannelEffects.disruption_loss_multiplier(tl, start + Day(1) + Hour(5)) == 5.0
    @test ChannelEffects.disruption_loss_multiplier(tl, start + Day(2) + Hour(6)) == 5.0
    @test ChannelEffects.disruption_loss_multiplier(tl, start + Day(3)) == 1.0
    @test ChannelEffects.disruption_loss_multiplier(tl, start) == 1.0

    # Optional display label: set while active, "" outside / when unlabeled
    @test ChannelEffects.active_disruption_label(tl, start + Day(1) + Hour(5)) ==
          "solar flare"
    @test ChannelEffects.active_disruption_label(tl, start) == ""

    # Partial severity degrades instead of blacking out
    cfg2 = Dict{String,Any}(
        "disruption" => Dict{String,Any}(
            "events" => [
                Dict{String,Any}(
                    "start_day" => 0.0,
                    "duration_hours" => 12.0,
                    "severity" => 0.4,
                ),
            ],
        ),
    )
    tl2 = ChannelEffects.build_disruption_timeline(cfg2, start)
    @test isapprox(ChannelEffects.disruption_factor(tl2, start + Hour(6)), 0.6, atol = 1e-9)
    @test ChannelEffects.active_disruption_label(tl2, start + Hour(6)) == ""

    # Empty timeline is a no-op
    @test ChannelEffects.disruption_factor(ChannelEffects.DisruptionTimeline(), start) ==
          1.0

    # Malformed events abort
    bad = Dict{String,Any}(
        "disruption" =>
            Dict{String,Any}("events" => [Dict{String,Any}("start_day" => -1.0)]),
    )
    @test_throws ArgumentError ChannelEffects.build_disruption_timeline(bad, start)
end

@testset "ChannelEffects: LinkModel composition" begin
    cfg = valid_test_cfg()
    cfg["disruption"] = Dict{String,Any}(
        "events" => [
            Dict{String,Any}(
                "start_day" => 0.0,
                "duration_hours" => 4.0,
                "severity" => 1.0,
            ),
        ],
    ) # 06:00–10:00 blackout
    cfg["telemetry"]["bandwidth_profile"] = "flat"
    link = ChannelEffects.build_link_model(cfg)

    # 09:00 — inside session (08–16) but inside blackout: dead link
    @test ChannelEffects.effective_bandwidth(link, DateTime(2035, 1, 1, 9, 0, 0)) == 0.0
    @test !ChannelEffects.is_transmittable(link, DateTime(2035, 1, 1, 9, 0, 0))
    # 12:00 — inside session, after blackout: full link
    @test ChannelEffects.effective_bandwidth(link, DateTime(2035, 1, 1, 12, 0, 0)) == 1.0
    @test ChannelEffects.is_transmittable(link, DateTime(2035, 1, 1, 12, 0, 0))
    # 07:00 — outside session: geometrically invisible
    @test ChannelEffects.effective_bandwidth(link, DateTime(2035, 1, 1, 7, 0, 0)) == 0.0
    @test !ChannelEffects.is_transmittable(link, DateTime(2035, 1, 1, 7, 0, 0))

    # Disruption-free convenience constructor
    plain = ChannelEffects.LinkModel(link.visibility)
    @test ChannelEffects.effective_bandwidth(plain, DateTime(2035, 1, 1, 9, 0, 0)) == 1.0
end

@testset "ChannelEffects: config builders" begin
    # Disabled / absent → NoLoss
    @test ChannelEffects.build_loss_model(Dict{String,Any}(), 1) isa ChannelEffects.NoLoss
    cfg = Dict{String,Any}(
        "packet_loss" => Dict{String,Any}("enabled" => false, "p_loss" => 0.9),
    )
    @test ChannelEffects.build_loss_model(cfg, 1) isa ChannelEffects.NoLoss

    cfg = Dict{String,Any}(
        "packet_loss" => Dict{String,Any}(
            "enabled" => true,
            "model" => "bernoulli",
            "p_loss" => 0.3,
        ),
    )
    m = ChannelEffects.build_loss_model(cfg, 1)
    @test m isa ChannelEffects.BernoulliLoss && m.p == 0.3

    cfg = Dict{String,Any}(
        "packet_loss" => Dict{String,Any}(
            "enabled" => true,
            "model" => "gilbert_elliott",
            "p_good_to_bad" => 0.1,
            "p_bad_to_good" => 0.4,
            "p_loss_good" => 0.01,
            "p_loss_bad" => 0.5,
        ),
    )
    gilbert_elliott = ChannelEffects.build_loss_model(cfg, 1)
    @test gilbert_elliott isa ChannelEffects.GilbertElliottLoss &&
          gilbert_elliott.p_loss_bad == 0.5 &&
          !gilbert_elliott.in_bad_state

    @test_throws ArgumentError ChannelEffects.build_loss_model(
        Dict{String,Any}(
            "packet_loss" =>
                Dict{String,Any}("enabled" => true, "model" => "unsupported_model"),
        ),
        1,
    )
    @test_throws ArgumentError ChannelEffects.build_loss_model(
        Dict{String,Any}(
            "packet_loss" => Dict{String,Any}("enabled" => true, "p_loss" => 1.5),
        ),
        1,
    )

    # Retry policy resolution
    @test ChannelEffects.loss_retry_limit(Dict{String,Any}()) == 3
    @test ChannelEffects.loss_retry_limit(
        Dict{String,Any}(
            "packet_loss" => Dict{String,Any}("on_loss" => "drop", "max_retries" => 7),
        ),
    ) == 0
    @test ChannelEffects.loss_retry_limit(
        Dict{String,Any}("packet_loss" => Dict{String,Any}("max_retries" => 7)),
    ) == 7
    @test_throws ArgumentError ChannelEffects.loss_retry_limit(
        Dict{String,Any}(
            "packet_loss" => Dict{String,Any}("on_loss" => "unsupported_policy"),
        ),
    )
end

@testset "Transfer completion: integrated capacity" begin
    flat = TelemetryCore.VisibilityModel(Time(8, 0, 0), Second(8 * 3600), "flat")
    link = ChannelEffects.LinkModel(flat)
    far = DateTime(2035, 2, 1)
    day = DateTime(2035, 1, 1)
    # Full capacity inside a pass: one full-capacity transfer time, to the ms.
    work = 600 * 75 / 230 # 195.652… s, a 600 s batch at 75 / 230 kbit/s
    t0 = day + Hour(9)
    @test ChannelEffects.transfer_completion(link, t0, work, far) ==
          t0 + Millisecond(round(Int, 1000 * work))
    # Interrupted by the end of the pass (16:00) after 120 s, resumed at the
    # next pass (08:00) for the remaining 180 s.
    t0 = day + Hour(15) + Minute(58)
    resumed = day + Day(1) + Hour(8)
    @test ChannelEffects.transfer_completion(link, t0, 300.0, far) == resumed + Second(180)
    # A transfer that does not complete strictly before the horizon has no
    # completion instant.
    @test ChannelEffects.transfer_completion(link, t0, 300.0, resumed + Second(120)) ===
          nothing
    @test ChannelEffects.transfer_completion(link, t0, 300.0, resumed + Second(180)) ===
          nothing
    @test ChannelEffects.transfer_completion(
        link,
        t0,
        300.0,
        resumed + Second(180) + Millisecond(1),
    ) == resumed + Second(180)
    # A full blackout from 10:00 to 11:00 inside the pass suspends the
    # transfer: 60 s before it, 60 s after.
    blackout = ChannelEffects.DisruptionEvent(
        "test",
        "",
        day + Hour(10),
        day + Hour(11),
        day + Hour(11),
        1.0,
        5.0,
    )
    link_b = ChannelEffects.LinkModel(flat, ChannelEffects.DisruptionTimeline([blackout]))
    @test ChannelEffects.transfer_completion(
        link_b,
        day + Hour(9) + Minute(59),
        120.0,
        far,
    ) == day + Hour(11) + Minute(1)
    # A linear recovery ramp from 0 at 11:00 to 1 at 13:00 (R = 7200 s): from
    # the start of the ramp, ∫₀^τ s/R ds = τ²/(2R) = W, so τ = √(2RW). The
    # completing step is solved exactly for a linear capacity: the error is
    # the millisecond rounding.
    ramp = ChannelEffects.DisruptionEvent(
        "test",
        "",
        day + Hour(10),
        day + Hour(11),
        day + Hour(13),
        1.0,
        1.0,
    )
    link_r = ChannelEffects.LinkModel(flat, ChannelEffects.DisruptionTimeline([ramp]))
    exact = day + Hour(11) + Millisecond(round(Int, 1000 * sqrt(2 * 7200 * 600.0)))
    got = ChannelEffects.transfer_completion(link_r, day + Hour(11), 600.0, far)
    @test abs((got - exact).value) <= 2
    # A ramp shorter than one integration step (R = 120 s, W = 5 s): τ =
    # √1200 s ≈ 34.6 s, where a capacity held at the step's midpoint value
    # would give 20 s.
    short = ChannelEffects.DisruptionEvent(
        "test",
        "",
        day + Hour(10),
        day + Hour(11),
        day + Hour(11) + Second(120),
        1.0,
        1.0,
    )
    link_s = ChannelEffects.LinkModel(flat, ChannelEffects.DisruptionTimeline([short]))
    exact = day + Hour(11) + Millisecond(round(Int, 1000 * sqrt(1200.0)))
    got = ChannelEffects.transfer_completion(link_s, day + Hour(11), 5.0, far)
    @test abs((got - exact).value) <= 2
    # Completion a few steps into the 7200 s ramp (W = 10 s): τ = √144000 s,
    # inside the seventh 60 s step.
    exact = day + Hour(11) + Millisecond(round(Int, 1000 * sqrt(2 * 7200 * 10.0)))
    got = ChannelEffects.transfer_completion(link_r, day + Hour(11), 10.0, far)
    @test abs((got - exact).value) <= 2
    # The transmitting intervals of a transfer interrupted by the end of the
    # pass: the last 120 s of one pass and the first 180 s of the next.
    segments = Tuple{DateTime,DateTime}[]
    t0 = day + Hour(15) + Minute(58)
    ChannelEffects.transfer_completion(link, t0, 300.0, far; segments)
    @test segments == [
        (t0, day + Hour(16)),
        (day + Day(1) + Hour(8), day + Day(1) + Hour(8) + Minute(3)),
    ]
    # The sine profile over a pass of T = 8 h: F(s) = s/2 − T/(4π) sin(2πs/T)
    # is the integrated capacity from the start of the pass. The completion
    # of a 1800 s transfer started 1800 s into the pass solves
    # F(s) − F(1800) = 1800, by bisection here.
    sine = TelemetryCore.VisibilityModel(Time(8, 0, 0), Second(8 * 3600), "sine")
    T = 8 * 3600.0
    F(s) = s / 2 - T / (4π) * sin(2π * s / T)
    lo, hi = 1800.0, T
    for _ in 1:200
        mid = (lo + hi) / 2
        F(mid) - F(1800.0) < 1800.0 ? (lo = mid) : (hi = mid)
    end
    exact = day + Hour(8) + Millisecond(round(Int, 1000 * lo))
    got = ChannelEffects.transfer_completion(
        ChannelEffects.LinkModel(sine),
        day + Hour(8) + Second(1800),
        1800.0,
        far,
    )
    @test abs((got - exact).value) <= 2
    # One-hour pass, where the capacity curves more: the transfer of 60 s of
    # work that starts 300 s after the opening completes 354.813 s later. The
    # integral is taken to 1e-10 s of work, so the instant is the closed-form
    # instant on the millisecond grid; works of 30, 120 and 600 s likewise.
    hour = TelemetryCore.VisibilityModel(Time(8, 0, 0), Second(3600), "sine")
    G(s) = s / 2 - 3600 / (4π) * sin(2π * s / 3600)
    for work in (60.0, 30.0, 120.0, 600.0)
        lo, hi = 300.0, 3600.0
        for _ in 1:200
            mid = (lo + hi) / 2
            G(mid) - G(300.0) < work ? (lo = mid) : (hi = mid)
        end
        done = ChannelEffects.transfer_completion(
            ChannelEffects.LinkModel(hour),
            day + Hour(8) + Second(300),
            work,
            far,
        )
        @test abs((done - (day + Hour(8))).value / 1000 - lo) <= 0.001
    end
    @test_throws ArgumentError ChannelEffects.transfer_completion(link, day, 0.0, far)
    # Work equal to the capacity left in the pass completes at the end of the
    # pass. A partial outage holds the capacity at 1 − 0.86 = 0.14 over the
    # last four minutes of the pass: 240 s × 0.14 = 33.6 s of work. In
    # floating point the four steps leave a residual of about 4e-15 s, which
    # must not send the completion to the opening of the next pass.
    outage(severity) = ChannelEffects.LinkModel(
        flat,
        ChannelEffects.DisruptionTimeline([
            ChannelEffects.DisruptionEvent(
                "test",
                "",
                day + Hour(6),
                day + Hour(20),
                day + Hour(20),
                severity,
                3.0,
            ),
        ]),
    )
    t0 = day + Hour(15) + Minute(56)
    segments = Tuple{DateTime,DateTime}[]
    @test ChannelEffects.transfer_completion(outage(0.86), t0, 33.6, far; segments) ==
          day + Hour(16)
    @test segments == [(t0, day + Hour(16))]
    @test ChannelEffects.transfer_completion(outage(0.9), t0, 24.0, far) == day + Hour(16)
    # 0.1 s of work beyond the capacity of the pass waits for the next one,
    # at full capacity after the outage.
    @test ChannelEffects.transfer_completion(outage(0.86), t0, 33.7, far) ==
          day + Day(1) + Hour(8) + Millisecond(100)
    # Work below the tolerance still needs capacity. Started at the opening
    # of a pass that a full outage holds at zero, it completes at the
    # opening of the next pass, and no interval of the first is recorded as
    # transmitting.
    segments = Tuple{DateTime,DateTime}[]
    @test ChannelEffects.transfer_completion(
        outage(1.0),
        day + Hour(8),
        1e-10,
        far;
        segments,
    ) == day + Day(1) + Hour(8)
    @test all(s -> s[1] >= day + Day(1) + Hour(8), segments)
end

@testset "Transfer completion: merged windows" begin
    day = DateTime(2035, 1, 1)
    far = DateTime(2035, 2, 1)
    vis(schedule, low_latency) = TelemetryCore.VisibilityModel(
        Time(8),
        Second(8 * 3600),
        "flat",
        10.0,
        0.15,
        Second(0),
        365.25,
        172.0,
        Dict{Date,Tuple{Time,Second}}(),
        schedule,
        low_latency,
    )
    # Two abutting passes of an explicit schedule are one contact: a transfer
    # across their common edge runs on without a gap.
    abutting = vis(
        [
            TelemetryCore.ContactWindow(day + Hour(8), day + Hour(12)),
            TelemetryCore.ContactWindow(day + Hour(12), day + Hour(16)),
        ],
        TelemetryCore.ContactWindow[],
    )
    link = ChannelEffects.LinkModel(abutting)
    # Half-open windows: the common edge belongs to the second pass, the end
    # of the second to neither.
    @test TelemetryCore.active_window(abutting, day + Hour(12)).start == day + Hour(12)
    @test TelemetryCore.active_window(abutting, day + Hour(16)) === nothing
    @test ChannelEffects.transfer_completion(
        link,
        day + Hour(11) + Minute(59),
        120.0,
        far,
    ) == day + Hour(12) + Minute(1)
    # A daily 08:00–16:00 pass inside a low-latency period of half capacity,
    # 06:00–18:00: 30 s before the pass at 0.5 give 15 s, the remaining 30 s
    # run at full capacity; after the pass, the reverse.
    period = TelemetryCore.ContactWindow(day + Hour(6), day + Hour(18), 0.5, true, "test")
    link = ChannelEffects.LinkModel(vis(TelemetryCore.ContactWindow[], [period]))
    @test ChannelEffects.transfer_completion(
        link,
        day + Hour(7) + Minute(59) + Second(30),
        45.0,
        far,
    ) == day + Hour(8) + Second(30)
    @test ChannelEffects.transfer_completion(
        link,
        day + Hour(15) + Minute(59) + Second(30),
        45.0,
        far,
    ) == day + Hour(16) + Second(30)
end

@testset "Loss multiplier of a transfer" begin
    day = DateTime(2035, 1, 1)
    event = ChannelEffects.DisruptionEvent(
        "test",
        "",
        day + Hour(10),
        day + Hour(11),
        day + Hour(12),
        0.5,
        5.0,
    )
    tl = ChannelEffects.DisruptionTimeline([event])
    m(t0, t1) = ChannelEffects.disruption_loss_multiplier(tl, [(t0, t1)])
    @test m(day + Hour(9) + Minute(59), day + Hour(10) + Minute(1)) == 5.0
    @test m(day + Hour(11) + Minute(59), day + Hour(12) + Minute(5)) == 5.0
    @test m(day + Hour(9), day + Hour(9) + Minute(59)) == 1.0
    @test m(day + Hour(12), day + Hour(12) + Minute(5)) == 1.0
    # A transfer that completes as the event starts never ran under it.
    @test m(day + Hour(9), day + Hour(10)) == 1.0
    # An event confined to an interruption of the transfer, when it sent
    # nothing, does not count.
    @test ChannelEffects.disruption_loss_multiplier(
        tl,
        [
            (day + Hour(9), day + Hour(9) + Minute(30)),
            (day + Hour(13), day + Hour(13) + Minute(5)),
        ],
    ) == 1.0
end

@testset "Transfer completion against closed forms at the edges of a contact" begin
    day = DateTime(2035, 1, 1)
    far = DateTime(2035, 2, 1)
    T = 28800.0
    opening = day + Hour(8)
    at(s) = opening + Millisecond(round(Int, 1000 * s))
    # ∫₀ˢ sin²(π u / T) du and ∫ u sin²(π u / T) du on the 8 h sine pass.
    F(s) = s / 2 - T / (4π) * sin(2π * s / T)
    G(s) = s^2 / 4 - T * s / (4π) * sin(2π * s / T) - T^2 / (8π^2) * cos(2π * s / T)
    sine = TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "sine")
    link = ChannelEffects.LinkModel(sine)
    # The root s of F(s) − F(s0) = W on [s0, T], by bisection.
    function exact_offset(s0, W)
        lo, hi = s0, T
        for _ in 1:200
            mid = (lo + hi) / 2
            F(mid) - F(s0) < W ? (lo = mid) : (hi = mid)
        end
        return hi
    end

    # The exact integral completes the transfer δ before the end of the pass; the
    # tolerance is 1e-10 s of work over the capacity sin²(πδ/T) at that instant,
    # plus the millisecond grid.
    for (δ, tol_ms) in ((10.0, 1), (5.0, 2), (2.0, 8))
        W = F(T - δ) - F(T - 2520)
        segments = Tuple{DateTime,DateTime}[]
        done = ChannelEffects.transfer_completion(link, at(T - 2520), W, far; segments)
        @test done !== nothing
        @test abs((done - at(T - δ)).value) <= tol_ms
        @test segments == [(at(T - 2520), done)]
    end

    # A work content above what the rest of the pass holds completes in the next
    # pass, at the offset u (≈ 6.32 s) where F(u) = 1e-6.
    W = F(T) - F(T - 2520) + 1e-6
    done = ChannelEffects.transfer_completion(link, at(T - 2520), W, far)
    @test done !== nothing && Date(done) == Date(2035, 1, 2) && done >= opening + Day(1)
    u = exact_offset(0.0, 1e-6)
    @test abs((done - (opening + Day(1) + Millisecond(round(Int, 1000 * u)))).value) <= 2

    # Blackout onset at 11:30: a work content just above the integral up to the
    # onset completes after the blackout, just below it before.
    timeline = ChannelEffects.build_disruption_timeline(
        Dict{String,Any}(
            "disruption" => Dict{String,Any}(
                "events" => [
                    Dict{String,Any}(
                        "start_day" => 11.5 / 24,
                        "duration_hours" => 1.0,
                        "recovery_hours" => 0.0,
                        "severity" => 1.0,
                    ),
                ],
            ),
        ),
        day,
    )
    blackout = ChannelEffects.LinkModel(sine, timeline)
    K = F(12600.0) - F(12510.0)
    onset = day + Hour(11) + Minute(30)
    resumed = day + Hour(12) + Minute(30)
    @test K ≈ 86.40284870011419 rtol = 1e-12
    for ε in (1e-6, 1e-5, 1e-4)
        segments = Tuple{DateTime,DateTime}[]
        done =
            ChannelEffects.transfer_completion(blackout, at(12510.0), K + ε, far; segments)
        @test done !== nothing && resumed <= done <= resumed + Millisecond(1)
        @test first(segments) == (at(12510.0), onset)
    end
    # The capacity at 11:30 is sin²(0.4375π) = 0.96194.
    for ε in (1e-5, 1e-3)
        done = ChannelEffects.transfer_completion(blackout, at(12510.0), K - ε, far)
        @test done !== nothing &&
              abs((done - onset).value + round(Int, 1000 * ε / 0.96194)) <= 1
    end

    # Capacity integral on the sine pass against the closed form; zero outside the
    # pass and for an empty or reversed interval.
    for (a, b) in ((0.0, T), (1000.0, 20000.0), (26280.0, 28800.0))
        @test ChannelEffects.capacity_integral(link, at(a), at(b)) ≈ F(b) - F(a) atol = 1e-9
    end
    @test ChannelEffects.capacity_integral(link, at(T - 100), at(T) + Hour(1)) ≈
          F(T) - F(T - 100) atol = 1e-9
    @test ChannelEffects.capacity_integral(link, day, opening) == 0.0
    @test ChannelEffects.capacity_integral(link, at(200.0), at(100.0)) == 0.0

    # Partial blackout (severity 0.6) from 10:00 for 1 h with a 2 h recovery: the
    # factor is 0.4 from 10:00 to 11:00 and rises linearly to 1 at 13:00, α + βs
    # with s the seconds from the opening.
    ramp_timeline = ChannelEffects.build_disruption_timeline(
        Dict{String,Any}(
            "disruption" => Dict{String,Any}(
                "events" => [
                    Dict{String,Any}(
                        "start_day" => 10 / 24,
                        "duration_hours" => 1.0,
                        "recovery_hours" => 2.0,
                        "severity" => 0.6,
                    ),
                ],
            ),
        ),
        day,
    )
    ramp = ChannelEffects.LinkModel(sine, ramp_timeline)
    α, β = -0.5, 0.6 / 7200
    expected =
        F(7200.0) - F(3600.0) +
        0.4 * (F(10800.0) - F(7200.0)) +
        α * (F(18000.0) - F(10800.0)) +
        β * (G(18000.0) - G(10800.0)) +
        F(21600.0) - F(18000.0)
    @test ChannelEffects.capacity_integral(ramp, at(3600.0), at(21600.0)) ≈ expected atol =
        1e-8

    # Sigmoid pass of steepness 10: T ln(cosh 10) / 10 over the whole pass; flat
    # pass: the interval length.
    sigmoid = ChannelEffects.LinkModel(
        TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "sigmoid", 10.0, 0.15),
    )
    @test ChannelEffects.capacity_integral(sigmoid, opening, opening + Hour(8)) ≈
          T * log(cosh(10.0)) / 10 atol = 1e-8
    flat = ChannelEffects.LinkModel(
        TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "flat"),
    )
    @test ChannelEffects.capacity_integral(flat, at(100.0), at(5000.0)) ≈ 4900.0 atol = 1e-9

    # A completion at 16:00 - 10 s lies before a horizon 5 s from the end of the
    # pass and after one 20 s from it.
    W = F(T - 10) - F(T - 2520)
    done = ChannelEffects.transfer_completion(link, at(T - 2520), W, at(T - 5))
    @test done !== nothing && abs((done - at(T - 10)).value) <= 1
    @test ChannelEffects.transfer_completion(link, at(T - 2520), W, at(T - 20)) === nothing

    # Monotone in the work: a larger δ is less work and an earlier completion. The
    # march of fixed step returned instants up to 82 s late here, and later for
    # less work.
    for scan in (120:2:140, 40:2:60)
        instants = DateTime[]
        for δ in scan
            W = F(T - δ) - F(T - 2520)
            done = ChannelEffects.transfer_completion(link, at(T - 2520), W, far)
            @test abs((done - at(T - δ)).value) <= 2
            push!(instants, done)
        end
        @test issorted(instants; rev = true)
    end

    # A transfer across a pass end: the rest of the pass, then F(T - 10) of the
    # next one, completes at 15:59:50 of the next day.
    W = (F(T) - F(T - 2520)) + F(T - 10)
    done = ChannelEffects.transfer_completion(link, at(T - 2520), W, far)
    exact_day2 = opening + Day(1) + Hour(7) + Minute(59) + Second(50)
    @test abs((done - exact_day2).value) <= 2

    # The same before a blackout from 08:30 of the next day: 1799.9 s of the
    # capacity of the next pass ends 0.1 s before its onset.
    next_day = ChannelEffects.build_disruption_timeline(
        Dict{String,Any}(
            "disruption" => Dict{String,Any}(
                "events" => [
                    Dict{String,Any}(
                        "start_day" => 1 + 8.5 / 24,
                        "duration_hours" => 1.0,
                        "recovery_hours" => 0.0,
                        "severity" => 1.0,
                    ),
                ],
            ),
        ),
        day,
    )
    W = (F(T) - F(T - 2520)) + F(1799.9)
    done = ChannelEffects.transfer_completion(
        ChannelEffects.LinkModel(sine, next_day),
        at(T - 2520),
        W,
        far,
    )
    exact_onset = opening + Day(1) + Minute(29) + Second(59) + Millisecond(900)
    @test abs((done - exact_onset).value) <= 2

    # A short stretch at the end of a pass: the last 120 s hold F(T) − F(T − 120),
    # and 1e-9 s less of work completes u (≈ 0.63 s) before the end, where
    # F(T) − F(T − u) = 1e-9.
    lo, hi = 0.0, 120.0
    for _ in 1:200
        mid = (lo + hi) / 2
        F(T) - F(T - mid) < 1e-9 ? (lo = mid) : (hi = mid)
    end
    u = hi
    W = F(T) - F(T - 120) - 1e-9
    done = ChannelEffects.transfer_completion(link, at(T - 120), W, far)
    @test abs((done - at(T - u)).value) <= 5

    # A convex approach to a blackout from 15:00: 1e-3 s of work short of the
    # capacity up to the onset, the completion lies just before it.
    convex = ChannelEffects.build_disruption_timeline(
        Dict{String,Any}(
            "disruption" => Dict{String,Any}(
                "events" => [
                    Dict{String,Any}(
                        "start_day" => 15 / 24,
                        "duration_hours" => 1.0,
                        "recovery_hours" => 0.0,
                        "severity" => 1.0,
                    ),
                ],
            ),
        ),
        day,
    )
    W = F(25200.0) - F(22680.0) - 1e-3
    done = ChannelEffects.transfer_completion(
        ChannelEffects.LinkModel(sine, convex),
        at(22680.0),
        W,
        far,
    )
    @test abs((done - at(exact_offset(22680.0, W))).value) <= 2
    @test done < day + Hour(15)

    # Segments of a transfer across a pass end: the rest of the pass, then
    # 1800 s of the next.
    W = (F(T) - F(T - 2520)) + F(1800.0)
    segments = Tuple{DateTime,DateTime}[]
    done = ChannelEffects.transfer_completion(link, at(T - 2520), W, far; segments)
    @test segments == [(at(T - 2520), opening + Hour(8)), (opening + Day(1), done)]
    @test abs((done - (opening + Day(1) + Second(1800))).value) <= 2

    # Exact references near the end of the pass: F in BigFloat (256 bits),
    # the work rounded to Float64 once, and the root of F for that work by
    # bisection. The instant the routine returns is, on the millisecond grid,
    # the exact one of a work that differs from the work asked by what the
    # quadrature and the root search round. Over 22 starts across the pass
    # and 400 instants a range of the distance u from its end that
    # difference stayed below 4.0·10⁻¹² s, and at every instant below 0.78 of
    # 2·10⁻¹³ s plus six units in the last place of the work. The instants
    # are held here to half a millisecond of the grid and that bound over
    # the capacity at the instant, down to 0.1 s before the end, for a
    # transfer that starts in the pass 42 min, 4 h or 8 h before its end; and
    # to 1 ms from 1 s before the end on.
    setprecision(BigFloat, 256) do
        Fb(s) = big(s) / 2 - big(T) / (4 * big(π)) * sin(2 * big(π) * big(s) / big(T))
        # The exact completion [ms after the opening] of the work W from s0.
        function exact_ms(s0, W)
            target = Fb(s0) + big(W)
            lo, hi = big(s0), big(T)
            for _ in 1:300
                mid = (lo + hi) / 2
                Fb(mid) < target ? (lo = mid) : (hi = mid)
            end
            return 1000 * hi
        end
        # The error of the instant [ms], and the bound on the difference of
        # the work over the capacity at the instant [ms].
        function error_ms(s0, u)
            W = Float64(Fb(big(T) - big(u)) - Fb(s0))
            done = ChannelEffects.transfer_completion(link, at(s0), W, far)
            err = Float64(abs(big((done - opening).value) - exact_ms(s0, W)))
            return err, 1000 * (2e-13 + 6 * eps(W)) / sin(π * u / T)^2
        end
        for s0 in (T - 2520, T / 2, 0.0),
            u in (10.0, 5.0, 3.0, 2.0, 1.5, 1.2, 1.0, 0.7, 0.5, 0.4, 0.3, 0.2, 0.1)

            err, allowed = error_ms(s0, u)
            @test err <= 0.5 + allowed
            u >= 1.0 && @test err <= 1.0
        end
    end

    # Two overlapping disruption events on a flat pass: A from 10:00, full
    # effect of severity 0.5 for one hour, recovery to 13:00; B from 10:30,
    # blackout to 11:00, recovery to 12:00. From 11:00 the capacity is the
    # lower of s (B) and 0.5 + s/4 (A), s in hours: they cross at 11:40,
    # inside a piece. The integral over the hour is 2/9 + 1/6 + 5/72 h =
    # 1650 s; 450 s complete at 11:30, 800 s at the kink, 1128 s at 11:48
    # and 1650 s at 12:00. The integral holds the tolerance of the quadrature,
    # 10⁻¹⁰ s, across the kink, without a warning.
    flat = TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "flat")
    crossing = ChannelEffects.LinkModel(
        flat,
        ChannelEffects.DisruptionTimeline([
            ChannelEffects.DisruptionEvent(
                "probe",
                "A",
                day + Hour(10),
                day + Hour(11),
                day + Hour(13),
                0.5,
                1.0,
            ),
            ChannelEffects.DisruptionEvent(
                "probe",
                "B",
                day + Hour(10) + Minute(30),
                day + Hour(11),
                day + Hour(12),
                1.0,
                1.0,
            ),
        ]),
    )
    @test_logs min_level = Logging.Warn begin
        @test ChannelEffects.capacity_integral(crossing, day + Hour(11), day + Hour(12)) ≈
              1650.0 atol = 1e-10
        for (work, minutes) in ((450.0, 30), (800.0, 40), (1128.0, 48), (1650.0, 60))
            done = ChannelEffects.transfer_completion(crossing, day + Hour(11), work, far)
            @test abs((done - (day + Hour(11) + Minute(minutes))).value) <= 1
        end
    end
end

@testset "Narrow profile features and window precedence at midnight" begin
    T = 28800.0

    # Composite Simpson rule on n (even) intervals: the reference integral.
    function simpson(f, a, b; n = 2_000_000)
        h = (b - a) / n
        s = f(a) + f(b)
        for i in 1:(n-1)
            s += (isodd(i) ? 4 : 2) * f(a + i * h)
        end
        return s * h / 3
    end

    # Gaussian of σ = 0.005 (σT = 144 s): a piece much longer than the peak once
    # integrated to zero between the nodes of the quadrature.
    g(p) = exp(-((p - 0.5)^2) / (2 * 0.005^2))
    function narrow(start)
        return ChannelEffects.LinkModel(
            TelemetryCore.VisibilityModel(start, Second(28800), "gaussian", 10.0, 0.005),
        )
    end
    link = narrow(Time(23, 14, 30))
    @test ChannelEffects.capacity_integral(
        link,
        DateTime(2035, 1, 1, 23, 14, 30),
        DateTime(2035, 1, 2, 7, 14, 30),
    ) ≈ simpson(s -> g(s / T), 0.0, T) atol = 1e-8

    # A 10 s transfer from 23:00 completes at the root of the integrated profile
    # measured from the opening of the pass.
    lo, hi = 0.0, T
    for _ in 1:50
        mid = (lo + hi) / 2
        simpson(s -> g(s / T), 0.0, mid; n = 200_000) < 10.0 ? (lo = mid) : (hi = mid)
    end
    s_ref = (lo + hi) / 2
    done = ChannelEffects.transfer_completion(
        link,
        DateTime(2035, 1, 1, 23),
        10.0,
        DateTime(2035, 2, 1),
    )
    @test done !== nothing &&
          abs(
        (done - (DateTime(2035, 1, 1, 23, 14, 30) + Millisecond(round(Int, 1000 * s_ref)))).value,
    ) <= 1

    link8 = narrow(Time(8))
    @test ChannelEffects.capacity_integral(
        link8,
        DateTime(2035, 1, 1, 8, 45, 11),
        DateTime(2035, 1, 1, 16),
    ) ≈ simpson(s -> g(s / T), 2711.0, T) atol = 1e-8

    # Sigmoid of steepness 5000: the closed form T ln(cosh k) / k.
    sig = ChannelEffects.LinkModel(
        TelemetryCore.VisibilityModel(Time(8), Second(28800), "sigmoid", 5000.0, 0.15),
    )
    @test ChannelEffects.capacity_integral(
        sig,
        DateTime(2035, 1, 1, 8),
        DateTime(2035, 1, 1, 16),
    ) ≈ T * (5000 - log(2) + log1p(exp(-10000.0))) / 5000 atol = 1e-9

    # Gaussian of σ = 0.15: 600 s of work from 10:00 (offset 7200 s).
    wide = ChannelEffects.LinkModel(
        TelemetryCore.VisibilityModel(Time(8), Second(28800), "gaussian", 10.0, 0.15),
    )
    # Not named h: the Simpson helper assigns its step to a local of that name.
    g_wide(p) = exp(-((p - 0.5)^2) / (2 * 0.15^2))
    lo, hi = 7200.0, T
    for _ in 1:50
        mid = (lo + hi) / 2
        simpson(s -> g_wide(s / T), 7200.0, mid; n = 200_000) < 600.0 ? (lo = mid) :
        (hi = mid)
    end
    s_ref = (lo + hi) / 2
    done = ChannelEffects.transfer_completion(
        wide,
        DateTime(2035, 1, 1, 10),
        600.0,
        DateTime(2035, 2, 1),
    )
    @test abs(
        (done - (DateTime(2035, 1, 1, 8) + Millisecond(round(Int, 1000 * s_ref)))).value,
    ) <= 1

    # The exception of 1 January is a 24 h pass from 20:00; the pass of 2 January,
    # extended by 10 h at its seasonal peak, opens at 23:00 the day before;
    # `active_window` takes the window of the calendar date first, so the exception
    # holds the capacity until midnight and the pass of 2 January after it.
    vis = TelemetryCore.VisibilityModel(
        Time(4),
        Second(8 * 3600),
        "sine",
        10.0,
        0.15,
        Second(10 * 3600),
        365.25,
        2.0,
        Dict{Date,Tuple{Time,Second}}(Date(2035, 1, 1) => (Time(20), Second(24 * 3600))),
        TelemetryCore.ContactWindow[],
        TelemetryCore.ContactWindow[],
    )
    FT(s, P) = s / 2 - P / (4π) * sin(2π * s / P)
    expected =
        (FT(4 * 3600.0, 86400.0) - FT(3 * 3600.0, 86400.0)) +
        (FT(2 * 3600.0, 64800.0) - FT(3600.0, 64800.0))
    @test ChannelEffects.capacity_integral(
        ChannelEffects.LinkModel(vis),
        DateTime(2035, 1, 1, 23),
        DateTime(2035, 1, 2, 1),
    ) ≈ expected atol = 1e-9
    @test TelemetryCore.active_window(vis, DateTime(2035, 1, 1, 23, 30)).start ==
          DateTime(2035, 1, 1, 20)
    @test TelemetryCore.active_window(vis, DateTime(2035, 1, 2, 0, 30)).start ==
          DateTime(2035, 1, 1, 23)

    # In order for works a millisecond of time apart, 3 to 4 s before the end
    # of a sine pass, from one start. Works a few units in their last place
    # apart are another matter, anywhere in a pass: the block after this one
    # holds what the routine keeps at the rounding to the millisecond.
    link = ChannelEffects.LinkModel(
        TelemetryCore.VisibilityModel(Time(8), Second(8 * 3600), "sine"),
    )
    F(s) = s / 2 - T / (4π) * sin(2π * s / T)
    start = DateTime(2035, 1, 1, 8) + Second(round(Int, T - 2520))
    instants = DateTime[]
    for δ in 4.0:-0.001:3.0
        W = F(T - δ) - F(T - 2520)
        push!(
            instants,
            ChannelEffects.transfer_completion(link, start, W, DateTime(2035, 2, 1)),
        )
    end
    @test issorted(instants)

    # The order at the rounding to the millisecond: works whose exact
    # instants lie 1 µs apart on both sides of a half millisecond complete in
    # order, each on one of the two grid instants around it. The step is 170
    # units in the last place of the work for a transfer of a minute of work
    # 10 s before the end of the pass, and 65 for one of 4 h of work 100 s
    # before it. Works a few such units apart can complete one millisecond
    # apart in the reverse order, anywhere in a pass.
    setprecision(BigFloat, 256) do
        Fb(s) = big(s) / 2 - big(T) / (4 * big(π)) * sin(2 * big(π) * big(s) / big(T))
        opening = DateTime(2035, 1, 1, 8)
        for (s0, before_end) in ((T - 2520, 10.0005), (0.0, 100.0005))
            from = opening + Millisecond(round(Int, 1000 * s0))
            ordered = Int[]
            for j in 200:-1:-200
                δ = big(before_end) + j / big(10)^6
                W = Float64(Fb(big(T) - δ) - Fb(s0))
                done =
                    ChannelEffects.transfer_completion(link, from, W, DateTime(2035, 2, 1))
                push!(ordered, (done - opening).value)
            end
            @test issorted(ordered)
            lower = floor(Int, 1000 * (T - before_end) + 0.25)
            @test extrema(ordered) == (lower, lower + 1)
        end
    end
end

@testset "Transfer completion: look-ahead chunks, low-latency periods, interior points" begin
    day = DateTime(2035, 1, 1)
    far = DateTime(2035, 3, 1)
    T = 28800.0
    opening = day + Hour(8)
    # The root of an increasing function on (lo, hi).
    function root(f, lo, hi)
        for _ in 1:200
            mid = (lo + hi) / 2
            f(mid) < 0 ? (lo = mid) : (hi = mid)
        end
        return lo
    end
    offset_ms(done, from) = (done - from).value
    function daily(
        profile;
        steepness = 10.0,
        sigma = 0.15,
        low_latency = TelemetryCore.ContactWindow[],
    )
        return TelemetryCore.VisibilityModel(
            Time(8),
            Second(28800),
            profile,
            steepness,
            sigma,
            Second(0),
            365.25,
            172.0,
            Dict{Date,Tuple{Time,Second}}(),
            TelemetryCore.ContactWindow[],
            low_latency,
        )
    end
    # Integrated sin^2 profile of a pass of T seconds, from its opening.
    F(s) = s / 2 - T / (4 * pi) * sin(2 * pi * s / T)

    # The windows are looked up two days at a time from the start of a
    # transfer. From 10:00, the six hours left of that pass, the pass of the
    # next day and two hours and ten minutes of the third: the first chunk
    # ends at 10:00 of the third day, inside its pass.
    link = ChannelEffects.LinkModel(daily("flat"))
    t0 = day + Hour(10)
    work = 6 * 3600.0 + 8 * 3600.0 + 2 * 3600.0 + 600.0
    exact = day + Day(2) + Hour(10) + Minute(10)
    segments = Tuple{DateTime,DateTime}[]
    @test ChannelEffects.transfer_completion(link, t0, work, far; segments) == exact
    # The pass of the third day is one transmitting interval across the edge
    # of the chunk.
    @test segments == [
        (t0, day + Hour(16)),
        (day + Day(1) + Hour(8), day + Day(1) + Hour(16)),
        (day + Day(2) + Hour(8), exact),
    ]
    @test ChannelEffects.transfer_completion(link, t0, work, exact) === nothing
    @test ChannelEffects.transfer_completion(link, t0, work, exact + Millisecond(1)) ==
          exact
    @test ChannelEffects.transfer_completion(link, t0, work, day + Day(2) + Hour(10)) ===
          nothing
    # Five whole passes and 100 s from an hour before the first: three chunks.
    @test ChannelEffects.transfer_completion(
        link,
        day + Hour(7),
        5 * 28800.0 + 100.0,
        far,
    ) == day + Day(5) + Hour(8) + Second(100)
    # From 10:00, the six hours left, two whole passes and 100 s: the pass of
    # the third day, which holds the edge of the first chunk, is counted once.
    @test ChannelEffects.transfer_completion(
        link,
        t0,
        6 * 3600.0 + 2 * 28800.0 + 100.0,
        far,
    ) == day + Day(3) + Hour(8) + Second(100)
    # The same start under a sine pass: the rest of the first pass, the
    # second, the first two hours of the third, and 600 s of work beyond the
    # edge of the chunk.
    link = ChannelEffects.LinkModel(daily("sine"))
    work = (F(T) - F(7200.0)) + F(T) + F(7200.0) + 600.0
    s = root(x -> F(x) - F(7200.0) - 600.0, 7200.0, T)
    done = ChannelEffects.transfer_completion(link, t0, work, far)
    @test abs(offset_ms(done, opening + Day(2)) - 1000 * s) <= 1

    # A sine pass inside a low-latency period of half capacity, 06:00 to
    # 18:00: the pass takes precedence where they overlap.
    period = TelemetryCore.ContactWindow(day + Hour(6), day + Hour(18), 0.5, true, "test")
    link = ChannelEffects.LinkModel(daily("sine"; low_latency = [period]))
    @test isapprox(
        ChannelEffects.capacity_integral(link, day + Hour(6), day + Hour(18)),
        0.5 * 4 * 3600 + T / 2;
        atol = 1e-8,
    )
    # 45 s of work from 07:59:30: 15 s by the period, 30 s by the pass from
    # its opening, where F(s) = 30.
    start = day + Hour(7) + Minute(59) + Second(30)
    s = root(x -> F(x) - 30.0, 0.0, T)
    segments = Tuple{DateTime,DateTime}[]
    done = ChannelEffects.transfer_completion(link, start, 45.0, far; segments)
    @test abs(offset_ms(done, opening) - 1000 * s) <= 1
    @test segments == [(start, done)]
    # From 15:50, the capacity left in the pass (0.856 s of work) and 20 s
    # more, which the period carries at half capacity after 16:00.
    left = F(T) - F(T - 600.0)
    done = ChannelEffects.transfer_completion(
        link,
        day + Hour(15) + Minute(50),
        left + 20.0,
        far,
    )
    @test abs(offset_ms(done, day + Hour(16) + Second(40))) <= 1

    # Sigmoid of steepness k = 5000: edges of T/k = 5.76 s, given to the
    # quadrature as interior points. Integrated profile from the opening:
    # G(s) = T/(2k) [ln cosh(k s/T) - ln cosh(k (1 - s/T)) + ln cosh k],
    # with ln cosh x = |x| + log1p(exp(-2|x|)) - ln 2.
    k = 5000.0
    lncosh(x) = abs(x) + log1p(exp(-2 * abs(x))) - log(2)
    G(s) = T / (2 * k) * (lncosh(k * s / T) - lncosh(k * (1 - s / T)) + lncosh(k))
    link = ChannelEffects.LinkModel(daily("sigmoid"; steepness = k))
    # From the opening: in the first edge, across four interior points, and
    # on the plateau.
    for work in (1.0, 20.0, 600.0)
        s = root(x -> G(x) - work, 0.0, T)
        done = ChannelEffects.transfer_completion(link, opening, work, far)
        @test abs(offset_ms(done, opening) - 1000 * s) <= 1
    end
    # The capacity of the whole pass less 5 s of work, from the opening:
    # completion in the closing edge, after an integral over both edges.
    work = G(T) - 5.0
    s = root(x -> G(x) - work, 0.0, T)
    done = ChannelEffects.transfer_completion(link, opening, work, far)
    @test abs(offset_ms(done, opening) - 1000 * s) <= 1
    # The capacity of the whole pass and 100 s more: the pass of the next
    # day completes it where G(s) = 100.
    s = root(x -> G(x) - 100.0, 0.0, T)
    done = ChannelEffects.transfer_completion(link, opening, G(T) + 100.0, far)
    @test abs(offset_ms(done, opening + Day(1)) - 1000 * s) <= 1
    # From 60 s before the end, short of the capacity left by 10, 2 and
    # 0.5 s of work: completion in the closing edge.
    for short in (10.0, 2.0, 0.5)
        work = G(T) - G(T - 60.0) - short
        s = root(x -> G(x) - G(T - 60.0) - work, T - 60.0, T)
        done = ChannelEffects.transfer_completion(
            link,
            opening + Second(28800 - 60),
            work,
            far,
        )
        @test abs(offset_ms(done, opening) - 1000 * s) <= 1
    end

    # Gaussian of sigma = 0.005 (144 s) under an outage of severity 0.5 from
    # 11:00 to the peak at 12:00: the piece after the peak starts inside the
    # pass and holds interior points. Reference by the composite Simpson
    # rule on the profile.
    function simpson(f, a, b; n = 200_000)
        h = (b - a) / n
        total = f(a) + f(b)
        for i in 1:(n-1)
            total += (isodd(i) ? 4 : 2) * f(a + i * h)
        end
        return total * h / 3
    end
    g(u) = exp(-((u / T - 0.5)^2) / (2 * 0.005^2))
    outage = ChannelEffects.DisruptionEvent(
        "test",
        "",
        day + Hour(11),
        day + Hour(12),
        day + Hour(12),
        0.5,
        1.0,
    )
    link = ChannelEffects.LinkModel(
        daily("gaussian"; sigma = 0.005),
        ChannelEffects.DisruptionTimeline([outage]),
    )
    before = 0.5 * simpson(g, 10800.0, 14400.0; n = 2_000_000)
    s = root(x -> simpson(g, 14400.0, x) - 100.0, 14400.0, T)
    done = ChannelEffects.transfer_completion(link, day + Hour(11), before + 100.0, far)
    @test abs(offset_ms(done, opening) - 1000 * s) <= 1
end

@testset "Transfer completion: a piece the quadrature does not resolve" begin
    # Sixty link events end their blackout at 10:00 and recover along sixty
    # different ramps: over the hour that follows the capacity is their lower
    # envelope, piecewise linear with a kink where two ramps cross. The
    # quadrature of that one piece stops at its cap on evaluations, warns
    # once, and returns its estimate.
    day = DateTime(2035, 1, 1)
    far = DateTime(2035, 3, 1)
    L = 3600.0
    N = 60
    events = ChannelEffects.DisruptionEvent[]
    lines = Tuple{Float64,Float64}[]
    for i in 1:N
        # Tangents of 0.2 + 0.3 (2u - u^2), u = x/L, at u from 0.05 to 0.95.
        u = 0.05 + 0.9 * (i - 1) / (N - 1)
        severity = 0.8 - 0.3 * u^2
        recovery = Millisecond(round(Int, 1000 * severity * L / (0.6 * (1 - u))))
        push!(
            events,
            ChannelEffects.DisruptionEvent(
                "test",
                "",
                day + Hour(9),
                day + Hour(10),
                day + Hour(10) + recovery,
                severity,
                1.0,
            ),
        )
        # Factor of the event x seconds after 10:00: intercept and slope.
        push!(lines, (1 - severity, severity / (recovery.value / 1000)))
    end
    link = ChannelEffects.LinkModel(
        TelemetryCore.VisibilityModel(Time(8), Second(28800), "flat"),
        ChannelEffects.DisruptionTimeline(events),
    )
    envelope(x) = minimum(a + b * x for (a, b) in lines)
    # The envelope is linear between consecutive crossings of two lines: the
    # trapezoid rule on the partition by every crossing in (0, L) is exact.
    knots = Float64[0.0, L]
    for i in 1:N, j in (i+1):N
        (a1, b1), (a2, b2) = lines[i], lines[j]
        b1 == b2 && continue
        x = (a2 - a1) / (b1 - b2)
        0 < x < L && push!(knots, x)
    end
    sort!(unique!(knots))
    area = Float64[0.0]
    for n in 2:length(knots)
        push!(
            area,
            area[end] +
            (envelope(knots[n-1]) + envelope(knots[n])) / 2 * (knots[n] - knots[n-1]),
        )
    end
    unresolved = (:warn, r"capacity integral over a piece .* did not reach its tolerance")
    got = @test_logs unresolved ChannelEffects.capacity_integral(
        link,
        day + Hour(10),
        day + Hour(11),
    )
    @test isapprox(got, area[end]; atol = 1e-5)
    # A transfer that completes in that piece: on the linear segment that
    # holds the work, the offset solves a quadratic.
    for fraction in (0.3, 0.6, 0.9)
        work = fraction * area[end]
        n = findlast(<(work), area)
        c0 = envelope(knots[n])
        slope = (envelope(knots[n+1]) - c0) / (knots[n+1] - knots[n])
        rest = work - area[n]
        x = knots[n] + (sqrt(c0^2 + 2 * slope * rest) - c0) / slope
        done = @test_logs unresolved ChannelEffects.transfer_completion(
            link,
            day + Hour(10),
            work,
            far,
        )
        @test abs((done - (day + Hour(10))).value - 1000 * x) <= 1
    end
end
